import Foundation
import DownloadCore

// The check harness runs its tests sequentially from a single task, so the
// mutable fixture state never crosses isolation boundaries in practice.
final class DownloadCoreTests: @unchecked Sendable {
    var server: Process!
    var root: URL!
    var base: URL!
    // The engine under test; set DOWNLOADJET_ENGINE=python to run the suite
    // against the Python subprocess engine instead of URLSession.
    static let engine: DownloadEngine = ProcessInfo.processInfo.environment["DOWNLOADJET_ENGINE"] == "python" ? .python : .urlSession
    func setUpWithError(benchmark: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = Process(); server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("server.py").path, root.appendingPathComponent("requests.log").path]
        if benchmark { var environment = ProcessInfo.processInfo.environment; environment["DOWNLOADJET_BENCHMARK"] = "1"; server.environment = environment }
        let pipe = Pipe(); server.standardOutput = pipe; server.standardError = FileHandle.nullDevice
        try server.run()
        let data = pipe.fileHandleForReading.availableData
        let port = try XCTUnwrap(String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines))
        base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
    }
    func tearDownWithError() throws { server?.terminate(); try? FileManager.default.removeItem(at: root) }
    var expected: Data { Data((0..<(9 * 1024 * 1024)).map { UInt8($0 % 256) }) }
    func item(_ path: String) -> DownloadItem { DownloadItem(url: base.appendingPathComponent(path), directory: root.appendingPathComponent("output")) }
    func testFreshStorage() throws {
        let applicationSupport = root.appendingPathComponent("Application Support")
        let directory = try AppStorage.prepare(in: applicationSupport)
        XCTAssertEqual(directory.lastPathComponent, "DownloadJet")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(try AppStorage.prepare(in: applicationSupport), directory)
    }
    func testStorageMigrationAndResume() async throws {
        let applicationSupport = root.appendingPathComponent("Application Support")
        let legacy = applicationSupport.appendingPathComponent("Current")
        var item = item("range"); item.status = .paused
        let parts = legacy.appendingPathComponent("Parts").appendingPathComponent(item.id.uuidString)
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        let queue = try JSONEncoder().encode([item])
        let preferences = Data(#"{"connections":8,"maxRetries":5,"hostRules":[]}"#.utf8)
        try queue.write(to: legacy.appendingPathComponent("queue.json"))
        try preferences.write(to: legacy.appendingPathComponent("preferences.json"))
        let manifest: [String: Any] = ["url": item.url.absoluteString, "length": expected.count, "validator": "\"version-1\"", "chunkSize": 4 * 1024 * 1024]
        try JSONSerialization.data(withJSONObject: manifest).write(to: parts.appendingPathComponent("manifest.json"))
        try expected.prefix(4 * 1024 * 1024).write(to: parts.appendingPathComponent("0.part"))

        let directory = try AppStorage.prepare(in: applicationSupport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("queue.json")), queue)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("preferences.json")), preferences)
        let restored = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: directory.appendingPathComponent("queue.json")))
        XCTAssertEqual(restored.first?.id, item.id)
        XCTAssertEqual(restored.first?.status, .paused)
        XCTAssertEqual(restored.first?.directory, item.directory)
        XCTAssertEqual(try AppStorage.prepare(in: applicationSupport), directory)
        let cache = directory.appendingPathComponent("Parts").appendingPathComponent(item.id.uuidString)
        try await Transfer.run(item: item, cache: cache, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        XCTAssertFalse(log.contains("bytes=0-4194303"))
    }
    func testExistingStorageIsNotOverwritten() throws {
        let legacy = root.appendingPathComponent("Current")
        let destination = AppStorage.directory(in: root)
        for directory in [legacy, destination] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Data("older queue".utf8).write(to: legacy.appendingPathComponent("queue.json"))
        try Data("new queue".utf8).write(to: destination.appendingPathComponent("queue.json"))
        try Data("legacy only".utf8).write(to: legacy.appendingPathComponent("preferences.json"))
        XCTAssertEqual(try AppStorage.prepare(in: root), destination)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("queue.json"), encoding: .utf8), "new queue")
        XCTAssertEqual(try String(contentsOf: legacy.appendingPathComponent("queue.json"), encoding: .utf8), "older queue")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("preferences.json").path))
    }
    func testBlockedStorageMigrationRetainsData() throws {
        let legacy = root.appendingPathComponent("Current")
        let destination = AppStorage.directory(in: root)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("keep queue".utf8).write(to: legacy.appendingPathComponent("queue.json"))
        try Data("blocking file".utf8).write(to: destination)
        XCTAssertThrowsError(try AppStorage.prepare(in: root))
        XCTAssertEqual(try String(contentsOf: legacy.appendingPathComponent("queue.json"), encoding: .utf8), "keep queue")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "blocking file")
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.removeItem(at: legacy)
        try Data("invalid store".utf8).write(to: legacy)
        XCTAssertThrowsError(try AppStorage.prepare(in: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), "invalid store")
    }
    func testSpeedHistory() {
        let first = UUID(), second = UUID()
        var history = DownloadSpeedHistory(now: 0)
        XCTAssertEqual(history.samples.count, 151)
        XCTAssertEqual(history.samples.first?.time, -30)
        history.record(1024, for: first, at: 0.0); history.record(2048, for: second, at: 0.0)
        history.record(-100, for: first, at: 0.0)
        history.sample(at: 0.2)
        // Rolling half-second window: a burst contributes bytes / window.
        XCTAssertEqual(history.totalSpeed, 6144)
        XCTAssertEqual(history.speeds[first], 2048)
        XCTAssertEqual(history.speeds[second], 4096)
        XCTAssertTrue(history.smoothTotalSpeed > 0 && history.smoothTotalSpeed < 6144)
        XCTAssertTrue((history.smoothSpeeds[first] ?? 0) > 0)
        XCTAssertEqual(history.samples.last?.bytesPerSecond, history.smoothTotalSpeed)
        history.sample(at: 0.4)
        XCTAssertEqual(history.totalSpeed, 6144) // burst still inside the window
        let smoothAfterBurst = history.smoothTotalSpeed
        history.sample(at: 0.6)
        XCTAssertEqual(history.totalSpeed, 0) // window slid past the burst
        XCTAssertTrue(history.speeds.isEmpty)
        XCTAssertTrue(history.smoothTotalSpeed < smoothAfterBurst)
        history.record(1024, for: first, at: 0.6)
        history.sample(at: 0.8)
        XCTAssertEqual(history.totalSpeed, 2048) // window rate, not elapsed-divided
        for tick in 8...185 { history.sample(at: Double(tick) / 5) }
        XCTAssertEqual(history.samples.count, 151)
        XCTAssertEqual(history.samples.first?.time, 7)
        XCTAssertEqual(history.samples.last?.time, 37)
        XCTAssertTrue(history.samples.allSatisfy { $0.bytesPerSecond == 0 })
        history.sample(at: 200) // A long idle gap expires all old measurements.
        XCTAssertTrue(history.samples.allSatisfy { $0.time >= 170 })
        history.record(1000, for: first, at: 200.0)
        history.sample(at: 200.2)
        XCTAssertEqual(history.totalSpeed, 2000)
        XCTAssertTrue(history.smoothTotalSpeed > 0 && history.smoothTotalSpeed < 2000)
    }
    func testRangeBoundaries() {
        XCTAssertEqual(Transfer.ranges(length: 10, chunkSize: 4), [0...3, 4...7, 8...9])
        XCTAssertTrue(Transfer.ranges(length: 0, chunkSize: 4).isEmpty)
    }
    func testURLValidationAndFilenames() throws {
        XCTAssertEqual(try DownloadItem.parseURLs("https://example.com/a\nhttp://example.com/b").count, 2)
        for text in ["file:///etc/passwd", "https://user:pass@example.com", "", "a string"] { XCTAssertThrowsError(try DownloadItem.parseURLs(text)) }
        XCTAssertEqual(DownloadItem.safeFilename("../file:bad"), ".._file_bad")
        XCTAssertEqual(DownloadItem.safeFilename(".."), "download")
        // Multi-byte names truncate on UTF-8 boundaries and stay within the limit.
        let multibyte = String(repeating: "下", count: 300)
        let shortened = DownloadItem.safeFilename(multibyte)
        XCTAssertTrue(shortened.utf8.count <= 180)
        XCTAssertTrue(shortened.unicodeScalars.allSatisfy { $0.value != 0xFFFD })
        XCTAssertEqual(shortened, String(repeating: "下", count: 60))
    }
    func testParallelDownloadIsByteExact() async throws {
        let item = item("range")
        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        XCTAssertEqual(network.total, Int64(expected.count))
    }
    func testOrdinaryAndUnsupportedHEADDownloads() async throws {
        for path in ["plain", "nohead"] {
            let item = item(path)
            let network = NetworkByteCounter()
            try await Transfer.run(item: item, cache: root.appendingPathComponent(path), receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTAssertEqual(try Data(contentsOf: item.destination), expected)
            XCTAssertEqual(network.total, Int64(expected.count))
        }
    }
    func testInvalidRangeDoesNotPublishFile() async throws {
        let item = item("bad")
        do { try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), progress: { _, _ in }, engine: DownloadCoreTests.engine); XCTFail("Expected rejection") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
    }
    func testDestinationIsNeverOverwritten() async throws {
        let item = item("range")
        try FileManager.default.createDirectory(at: item.directory, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: item.destination)
        do { try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), progress: { _, _ in }, engine: DownloadCoreTests.engine); XCTFail("Expected collision") } catch {}
        XCTAssertEqual(try String(contentsOf: item.destination, encoding: .utf8), "keep me")
    }
    func testResumeFromCompletedChunk() async throws {
        let item = item("range"), cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["url": item.url.absoluteString, "length": 9 * 1024 * 1024, "validator": "\"version-1\"", "chunkSize": 4 * 1024 * 1024]
        try JSONSerialization.data(withJSONObject: manifest).write(to: cache.appendingPathComponent("manifest.json"))
        try expected.prefix(4 * 1024 * 1024).write(to: cache.appendingPathComponent("0.part"))
        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        XCTAssertEqual(network.total, Int64(expected.count - 4 * 1024 * 1024))
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        XCTAssertFalse(log.contains("bytes=0-4194303"))
    }
    func testPythonPartialRangeSurvivesRelaunch() async throws {
        let item = item("benchmark/interrupted-relaunch")
        let cache = root.appendingPathComponent("cache")
        do {
            try await Transfer.run(item: item, cache: cache, connections: 1,
                                   retryPolicy: RetryPolicy(maxRetries: 0),
                                   progress: { _, _ in }, engine: .python)
            XCTFail("Expected the first connection to drop")
        } catch is PythonTransferError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        let partial = try Data(contentsOf: cache.appendingPathComponent("0.partial"))
        XCTAssertEqual(partial, Data(expected.prefix(3 * 1024 * 1024)))
        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, connections: 1,
                               retryPolicy: RetryPolicy(baseDelay: 0.01),
                               receivedBytes: { network.add($0) },
                               progress: { _, _ in }, engine: .python)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        XCTAssertEqual(network.total, Int64(expected.count - partial.count))
    }
    func testPythonLargeFileResume() async throws {
        let item = item("benchmark/resume-128-file")
        let cache = root.appendingPathComponent("cache")
        do {
            try await Transfer.run(item: item, cache: cache, connections: 1,
                                   retryPolicy: RetryPolicy(maxRetries: 0),
                                   progress: { _, _ in }, engine: .python)
            XCTFail("Expected connection drop")
        } catch is PythonTransferError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))

        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, connections: 1,
                               receivedBytes: { network.add($0) },
                               progress: { _, _ in }, engine: .python)
        let received = try Data(contentsOf: item.destination, options: .mappedIfSafe)
        let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertEqual(received.count, 128 * block.count)
        for offset in stride(from: 0, to: received.count, by: block.count) {
            XCTAssertEqual(received[offset..<(offset + block.count)], block)
        }
        XCTAssertEqual(network.total, Int64(127 * block.count))
    }
    func testPythonLegacyCheckpointMigratesToDestinationStaging() async throws {
        // A checkpoint written before destination-volume staging stored the
        // resumable file in the cache. Updating must adopt it, not re-download.
        // A distinct path keeps the fixture's per-(path, range) request counters
        // independent of the large-file resume test that ran before this one.
        let item = item("benchmark/resume-128-legacy")
        let cache = root.appendingPathComponent("cache")
        let directory = item.directory
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        // Simulate an interrupted legacy run: the resumable file is pre-allocated
        // to the full length (as the engine's ftruncate does) with 16 MiB written.
        let legacyData = cache.appendingPathComponent("large.data")
        let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        var legacy = Data()
        for _ in 0..<16 { legacy.append(block) }
        // Pad to the full 128 MiB length the engine expects
        legacy.append(Data(count: 112 * 1024 * 1024))
        try legacy.write(to: legacyData)
        // The checkpoint must carry the file's real inode/device so the engine
        // accepts it after migrating the file to the destination volume.
        var stats = stat()
        XCTAssertEqual(stat(legacyData.path, &stats), 0)
        let checkpoint: [String: Any] = ["identity": ["url": item.url.absoluteString, "resolvedURL": item.url.absoluteString,
                                                       "validator": "\"version-1\"", "length": 128 * 1024 * 1024, "width": 16 * 1024 * 1024],
                                          "inode": Int(stats.st_ino), "device": Int(stats.st_dev),
                                          "offsets": [16 * 1024 * 1024] + Array(repeating: 0, count: 7)]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: cache.appendingPathComponent("large.json"))
        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, connections: 1,
                               receivedBytes: { network.add($0) },
                               progress: { _, _ in }, engine: .python)
        let received = try Data(contentsOf: item.destination, options: .mappedIfSafe)
        XCTAssertEqual(received.count, 128 * block.count)
        for offset in stride(from: 0, to: received.count, by: block.count) {
            XCTAssertEqual(received[offset..<(offset + block.count)], block)
        }
        // Only the 112 MiB beyond the saved 16 MiB was fetched.
        XCTAssertEqual(network.total, Int64(112 * block.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyData.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".downloadjet-\(item.id.uuidString).data").path))
    }
    func testRedirectedDownloadRecordsResolvedURLForResume() async throws {
        let item = item("redirect")
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let resolved = base.appendingPathComponent("range")
        let length = Int64(expected.count)
        let chunkSize: Int64 = 4 * 1024 * 1024
        let saved = Manifest(url: item.url, length: length, validator: "\"version-1\"",
                             chunkSize: chunkSize, resolvedURL: resolved)
        try JSONEncoder().encode(saved).write(to: cache.appendingPathComponent("manifest.json"))
        try expected.prefix(Int(chunkSize)).write(to: cache.appendingPathComponent("0.part"))
        let bytes = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, receivedBytes: { bytes.add($0) },
                               progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        XCTAssertEqual(bytes.total, length - chunkSize)
    }

    func testRedirectTargetMismatchRejected() async throws {
        let item = item("redirect-mismatch")
        let cache = root.appendingPathComponent("cache")
        do {
            try await Transfer.run(item: item, cache: cache, progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTFail("A mismatched redirect target must be rejected")
        } catch { XCTAssertTrue(error is DownloadError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: cache.appendingPathComponent("manifest.json")))
        XCTAssertEqual(manifest.resolvedURL, base.appendingPathComponent("range"))
    }
    func testPythonEngineHonorsProxyEnvironment() async throws {
        // The engine must route plain HTTP through the configured proxy,
        // resolve same-host redirects through it, and honor no_proxy exclusions.
        let log = root.appendingPathComponent("proxy.log")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let engineScript = fixture.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DownloadCore/download_engine.py")
        guard let interpreter = Transfer.pythonInterpreter else { throw DownloadError.invalidResponse }

        // no_proxy=* excludes every host; CIDR, host:port, trailing-dot, and
        // malformed proxy values follow the same ignore-or-exclude rules.
        var excludeEnv = ProcessInfo.processInfo.environment
        excludeEnv["no_proxy"] = "*"
        excludeEnv["PYTHONPATH"] = engineScript.deletingLastPathComponent().path
        // Importing the engine from its source directory would otherwise drop
        // a __pycache__ next to it, which SwiftPM reports as an unhandled file.
        excludeEnv["PYTHONDONTWRITEBYTECODE"] = "1"
        let exclusion = Process()
        exclusion.executableURL = interpreter
        exclusion.arguments = ["-c", """
        import os, download_engine as de
        os.environ['no_proxy'] = ''
        os.environ['http_proxy'] = 'http://proxy:8080'
        assert de.proxy_for_url('http://example.com/a') == ('proxy', 8080, False)
        os.environ['no_proxy'] = '*'
        assert de.proxy_for_url('http://example.com/a') is None
        os.environ['no_proxy'] = '10.0.0.0/8'
        assert de.proxy_for_url('http://10.1.2.3/a') is None
        assert de.proxy_for_url('http://11.1.2.3/a') == ('proxy', 8080, False)
        os.environ['no_proxy'] = '::1'
        assert de.proxy_for_url('http://[::1]:80/a') is None
        os.environ['no_proxy'] = '[::1]:80'
        assert de.proxy_for_url('http://[::1]:80/a') is None
        os.environ['no_proxy'] = '[::1]:8080'
        assert de.proxy_for_url('http://[::1]:80/a') is not None
        os.environ['no_proxy'] = 'fd00::/8'
        assert de.proxy_for_url('http://[fd00::1]/a') is None
        os.environ['no_proxy'] = 'example.com:80'
        assert de.proxy_for_url('http://example.com/a') is None
        os.environ['no_proxy'] = 'example.com.'
        assert de.proxy_for_url('http://example.com/a') is None
        os.environ['no_proxy'] = ''
        os.environ['https_proxy'] = 'https://proxy:8443'
        assert de.proxy_for_url('https://example.com/a') == ('proxy', 8443, True)
        os.environ['https_proxy'] = 'http://proxy:8443'
        assert de.proxy_for_url('https://example.com/a') == ('proxy', 8443, False)
        os.environ['https_proxy'] = 'https://proxy'
        assert de.proxy_for_url('https://example.com/a') == ('proxy', 443, True)
        del os.environ['https_proxy']
        os.environ['http_proxy'] = 'http://proxy'
        assert de.proxy_for_url('http://example.com/a') == ('proxy', 80, False)
        os.environ['http_proxy'] = 'http://proxy:99999'
        assert de.proxy_for_url('http://example.com/a') is None
        os.environ['http_proxy'] = 'http://proxy:notaport'
        assert de.proxy_for_url('http://example.com/a') is None
        os.environ['http_proxy'] = 'socks5://proxy:1080'
        assert de.proxy_for_url('http://example.com/a') is None
        """]
        exclusion.environment = excludeEnv
        exclusion.standardError = FileHandle.nullDevice
        try exclusion.run()
        exclusion.waitUntilExit()
        XCTAssertEqual(exclusion.terminationStatus, 0)

        let proxy = Process()
        proxy.executableURL = interpreter
        proxy.arguments = [fixture.appendingPathComponent("proxy.py").path, log.path]
        let proxyPipe = Pipe()
        proxy.standardOutput = proxyPipe
        proxy.standardError = FileHandle.nullDevice
        try proxy.run()
        defer { proxy.terminate() }
        let port = String(decoding: proxyPipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !port.isEmpty else { fatalError("Proxy fixture did not start") }
        func runEngine(_ spec: [String: Any]) throws -> Int32 {
            let engine = Process()
            engine.executableURL = interpreter
            engine.arguments = ["-u", engineScript.path, "-"]
            var environment = ProcessInfo.processInfo.environment
            environment["HTTP_PROXY"] = "http://127.0.0.1:\(port)"
            engine.environment = environment
            let input = Pipe(), events = Pipe(), problems = Pipe()
            engine.standardInput = input
            engine.standardOutput = events
            engine.standardError = problems
            try engine.run()
            try input.fileHandleForWriting.write(contentsOf: try JSONSerialization.data(withJSONObject: spec))
            try? input.fileHandleForWriting.close()
            engine.waitUntilExit()
            _ = try? events.fileHandleForReading.readToEnd()
            _ = try? problems.fileHandleForReading.readToEnd()
            return engine.terminationStatus
        }
        let item = item("range")
        let spec: [String: Any] = ["id": item.id.uuidString, "url": item.url.absoluteString, "filename": item.filename,
                                   "directory": item.directory.path, "cache": root.appendingPathComponent("cache").path,
                                   "connections": 2,
                                   "retryPolicy": ["maxRetries": 0, "baseDelay": 0.01, "maxDelay": 0.02],
                                   "tailRecovery": ["enabled": true, "gracePeriod": 2]]
        XCTAssertEqual(try runEngine(spec), 0)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)

        // A same-host redirect must resolve through the pooled proxy connection
        // without re-requesting the stale connection URL.
        let redirected = DownloadItem(url: base.appendingPathComponent("redirect"), directory: root.appendingPathComponent("output-redirect"))
        let redirectSpec: [String: Any] = ["id": redirected.id.uuidString, "url": redirected.url.absoluteString, "filename": redirected.filename,
                                           "directory": redirected.directory.path, "cache": root.appendingPathComponent("cache-redirect").path,
                                           "connections": 2,
                                           "retryPolicy": ["maxRetries": 0, "baseDelay": 0.01, "maxDelay": 0.02],
                                           "tailRecovery": ["enabled": true, "gracePeriod": 2]]
        XCTAssertEqual(try runEngine(redirectSpec), 0)
        XCTAssertEqual(try Data(contentsOf: redirected.destination), expected)

        let proxyLog = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(proxyLog.contains("/range"))
    }
    func testPythonLargeFileCancellationUnblocksStalledWorker() async throws {
        // A worker stalled waiting for response headers holds no Response and
        // no watchdog; the engine's cancellation monitor must abort its socket
        // promptly instead of waiting out the server's 6-second stall.
        guard Transfer.pythonRuntimeAvailable else { throw DownloadError.invalidResponse }
        let item = item("benchmark/stall-128-file")
        let task = Task {
            try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), connections: 1,
                                   retryPolicy: RetryPolicy(maxRetries: 0),
                                   progress: { _, _ in }, engine: .python)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let start = ProcessInfo.processInfo.systemUptime
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") } catch {}
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertTrue(elapsed < 3.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
    }
    func testPythonEngineSpeedLimitIsCombinedAcrossDownloads() async throws {
        // Two concurrent engine processes share one token file: 2 x 9 MiB at
        // 8 MiB/s combined cannot finish faster than ~2.25 s, while per-process
        // limiters would finish each download in ~1.2 s.
        guard let interpreter = Transfer.pythonInterpreter else { throw DownloadError.invalidResponse }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let engineScript = fixture.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DownloadCore/download_engine.py")
        let tokenFile = root.appendingPathComponent("bandwidth.token")
        var engines: [Process] = []
        let start = ProcessInfo.processInfo.systemUptime
        for index in 0..<2 {
            let directory = root.appendingPathComponent("limited-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let spec: [String: Any] = ["id": "shared-\(index)", "url": base.appendingPathComponent("range").absoluteString,
                                       "filename": "file.bin", "directory": directory.path,
                                       "cache": root.appendingPathComponent("cache-\(index)").path,
                                       "connections": 1, "bytesPerSecond": 8 * 1024 * 1024,
                                       "bandwidthTokenFile": tokenFile.path,
                                       "retryPolicy": ["maxRetries": 0, "baseDelay": 0.01, "maxDelay": 0.02],
                                       "tailRecovery": ["enabled": true, "gracePeriod": 2]]
            let engine = Process()
            engine.executableURL = interpreter
            engine.arguments = ["-u", engineScript.path, "-"]
            let input = Pipe()
            engine.standardInput = input
            engine.standardOutput = FileHandle.nullDevice
            engine.standardError = FileHandle.nullDevice
            try engine.run()
            try input.fileHandleForWriting.write(contentsOf: try JSONSerialization.data(withJSONObject: spec))
            try? input.fileHandleForWriting.close()
            engines.append(engine)
        }
        for engine in engines { engine.waitUntilExit() }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        for engine in engines { XCTAssertEqual(engine.terminationStatus, 0) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("limited-0/file.bin")), expected)
        XCTAssertTrue(elapsed >= 2.0)
    }
    func testPythonEngineHonorsBandwidthLimit() async throws {
        // The engine paces aggregate reads to the configured byte rate.
        let item = item("range")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let engineScript = fixture.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DownloadCore/download_engine.py")
        guard let interpreter = Transfer.pythonInterpreter else { throw DownloadError.invalidResponse }
        let spec: [String: Any] = ["id": item.id.uuidString, "url": item.url.absoluteString, "filename": item.filename,
                                   "directory": item.directory.path, "cache": root.appendingPathComponent("cache").path,
                                   "connections": 1, "bytesPerSecond": 8 * 1024 * 1024,
                                   "retryPolicy": ["maxRetries": 0, "baseDelay": 0.01, "maxDelay": 0.02],
                                   "tailRecovery": ["enabled": true, "gracePeriod": 2]]
        let engine = Process()
        engine.executableURL = interpreter
        engine.arguments = ["-u", engineScript.path, "-"]
        let input = Pipe(), events = Pipe(), problems = Pipe()
        engine.standardInput = input
        engine.standardOutput = events
        engine.standardError = problems
        try engine.run()
        try input.fileHandleForWriting.write(contentsOf: try JSONSerialization.data(withJSONObject: spec))
        try? input.fileHandleForWriting.close()
        let start = ProcessInfo.processInfo.systemUptime
        engine.waitUntilExit()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(engine.terminationStatus, 0)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        // 9 MiB at 8 MiB/s needs at least ~1.1 s; allow scheduling slack below.
        XCTAssertTrue(elapsed >= 0.9)
    }
    func testPythonEngineDownloadsWithEncryptedProxy() async throws {
        // HTTPS through a TLS-speaking proxy endpoint: the engine handshakes
        // with the proxy, CONNECTs through it, then runs a second TLS session
        // to the origin through the tunnel.
        guard let interpreter = Transfer.pythonInterpreter else { throw DownloadError.invalidResponse }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let engineScript = fixture.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DownloadCore/download_engine.py")
        let cert = root.appendingPathComponent("cert.pem")
        let key = root.appendingPathComponent("key.pem")
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-keyout", key.path, "-out", cert.path,
                             "-days", "1", "-nodes", "-subj", "/CN=localhost",
                             "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"]
        openssl.standardError = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        XCTAssertEqual(openssl.terminationStatus, 0)
        let server = Process()
        server.executableURL = interpreter
        server.arguments = [fixture.appendingPathComponent("tlsproxy.py").path, cert.path, key.path, "tls"]
        let pipe = Pipe()
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        let ports = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        guard ports.count == 2 else { fatalError("TLS fixture did not start") }
        guard let url = URL(string: "https://127.0.0.1:\(ports[0])/file") else { throw DownloadError.invalidURL }
        func download(_ url: URL, proxyPort: String, name: String, expected: Data) throws {
            let item = DownloadItem(url: url, directory: root.appendingPathComponent("output-\(name)"))
            let spec: [String: Any] = ["id": item.id.uuidString, "url": item.url.absoluteString, "filename": item.filename,
                                       "directory": item.directory.path, "cache": root.appendingPathComponent("cache-\(name)").path,
                                       "connections": 2,
                                       "retryPolicy": ["maxRetries": 2, "baseDelay": 0.05, "maxDelay": 0.1],
                                       "tailRecovery": ["enabled": true, "gracePeriod": 2]]
            let engine = Process()
            engine.executableURL = interpreter
            engine.arguments = ["-u", engineScript.path, "-"]
            var environment = ProcessInfo.processInfo.environment
            environment["https_proxy"] = "https://127.0.0.1:\(proxyPort)"
            environment["http_proxy"] = "https://127.0.0.1:\(proxyPort)"
            environment.removeValue(forKey: "no_proxy")
            environment.removeValue(forKey: "NO_PROXY")
            environment["SSL_CERT_FILE"] = cert.path
            engine.environment = environment
            let input = Pipe()
            engine.standardInput = input
            engine.standardOutput = FileHandle.nullDevice
            engine.standardError = FileHandle.nullDevice
            try engine.run()
            try input.fileHandleForWriting.write(contentsOf: try JSONSerialization.data(withJSONObject: spec))
            try? input.fileHandleForWriting.close()
            engine.waitUntilExit()
            XCTAssertEqual(engine.terminationStatus, 0)
            XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        }
        let tlsExpected = Data((0..<(2 * 1024 * 1024)).map { UInt8($0 % 256) })
        try download(url, proxyPort: ports[1], name: "tls", expected: tlsExpected)

        // An ordinary HTTP target still requires TLS to the proxy itself.
        let proxy = Process()
        proxy.executableURL = interpreter
        let proxyLog = root.appendingPathComponent("tls-forward.log")
        proxy.arguments = [fixture.appendingPathComponent("proxy.py").path, proxyLog.path, cert.path, key.path]
        let proxyPipe = Pipe()
        proxy.standardOutput = proxyPipe
        proxy.standardError = FileHandle.nullDevice
        try proxy.run()
        defer { proxy.terminate() }
        let proxyPort = String(decoding: proxyPipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(!proxyPort.isEmpty)
        try download(base.appendingPathComponent("range"), proxyPort: proxyPort, name: "http-via-tls", expected: expected)
        XCTAssertTrue(try String(contentsOf: proxyLog, encoding: .utf8).contains("GET http://"))
    }
    func testChangedValidatorDiscardsCachedChunks() async throws {
        let item = item("range"), cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["url": item.url.absoluteString, "length": 9 * 1024 * 1024, "validator": "old-version", "chunkSize": 4 * 1024 * 1024]
        try JSONSerialization.data(withJSONObject: manifest).write(to: cache.appendingPathComponent("manifest.json"))
        try Data(repeating: 42, count: 4 * 1024 * 1024).write(to: cache.appendingPathComponent("0.part"))
        try await Transfer.run(item: item, cache: cache, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("bytes=0-"))
    }
    func testHTTPFailureDoesNotPublishFile() async throws {
        let item = item("missing")
        do { try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), progress: { _, _ in }, engine: DownloadCoreTests.engine); XCTFail("Expected HTTP error") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
    }
    func testRecoveryPolicy() throws {
        let policy = RetryPolicy(maxRetries: 3, baseDelay: 1, maxDelay: 300)
        XCTAssertEqual(policy.delay(for: HTTPStatusError(status: 503), retry: 1), 1)
        XCTAssertEqual(policy.delay(for: URLError(.timedOut), retry: 3), 4)
        XCTAssertEqual(policy.delay(for: HTTPStatusError(status: 429, retryAfter: "12"), retry: 1), 12)
        XCTAssertEqual(policy.delay(for: HTTPStatusError(status: 503, retryAfter: "9999"), retry: 1), 300)
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(policy.delay(for: HTTPStatusError(status: 503, retryAfter: "Thu, 01 Jan 1970 00:01:00 GMT"), retry: 1, now: now), 60)
        XCTAssertTrue(policy.delay(for: HTTPStatusError(status: 404), retry: 1) == nil)
        XCTAssertTrue(policy.delay(for: URLError(.cancelled), retry: 1) == nil)
        XCTAssertTrue(policy.delay(for: URLError(.serverCertificateUntrusted), retry: 1) == nil)
        XCTAssertTrue(policy.delay(for: URLError(.timedOut), retry: 4) == nil)
    }
    func testPythonInterpreterDiscovery() {
        // The suite's fixtures already require Python 3, so discovery must find
        // a working interpreter instead of failing cryptically at spawn time.
        XCTAssertTrue(Transfer.pythonInterpreter != nil)
    }
    func testAutomaticEngineSelectionRules() {
        // Automatic mode routes only large, range-capable files with a working
        // Python runtime; everything else stays on the native engine.
        XCTAssertTrue(Transfer.automaticRoutesToPython(ranged: true, length: 65 * 1024 * 1024, pythonAvailable: true))
        XCTAssertTrue(Transfer.automaticRoutesToPython(ranged: true, length: 128 * 1024 * 1024, pythonAvailable: true))
        XCTAssertFalse(Transfer.automaticRoutesToPython(ranged: false, length: 128 * 1024 * 1024, pythonAvailable: true))
        XCTAssertFalse(Transfer.automaticRoutesToPython(ranged: true, length: 64 * 1024 * 1024, pythonAvailable: true))
        XCTAssertFalse(Transfer.automaticRoutesToPython(ranged: true, length: 128 * 1024 * 1024, pythonAvailable: false))
    }
    func testAutomaticEngineSelectsPythonForLargeFiles() async throws {
        // Automatic mode routes the 128 MiB range-capable fixture to the Python
        // engine: the interrupted fixture drops the first connection, and the
        // Python engine's error type proves the route. The resumed run then
        // completes byte-exactly through Python's durable staging.
        let item = item("benchmark/resume-128-auto")
        let cache = root.appendingPathComponent("cache")
        do {
            try await Transfer.run(item: item, cache: cache, connections: 1,
                                   retryPolicy: RetryPolicy(maxRetries: 0),
                                   progress: { _, _ in }, engine: .automatic)
            XCTFail("Expected connection drop")
        } catch is PythonTransferError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        let network = NetworkByteCounter()
        try await Transfer.run(item: item, cache: cache, connections: 1,
                               receivedBytes: { network.add($0) },
                               progress: { _, _ in }, engine: .automatic)
        let received = try Data(contentsOf: item.destination, options: .mappedIfSafe)
        let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertEqual(received.count, 128 * block.count)
        for offset in stride(from: 0, to: received.count, by: block.count) {
            XCTAssertEqual(received[offset..<(offset + block.count)], block)
        }
        XCTAssertEqual(network.total, Int64(127 * block.count))
    }
    func testHostConnectionRules() throws {
        let rule = try HostConnectionRule(host: " DOWNLOADS.Example.com ", connections: 2)
        XCTAssertEqual(HostConnectionRule.resolve(url: URL(string: "https://downloads.example.com/a")!, defaultConnections: 8, rules: [rule]), 2)
        XCTAssertEqual(HostConnectionRule.resolve(url: URL(string: "https://other.example.com/a")!, defaultConnections: 8, rules: [rule]), 8)
        XCTAssertEqual(HostConnectionRule.resolve(url: URL(string: "https://sub.downloads.example.com/a")!, defaultConnections: 4, rules: [rule]), 4)
        for host in ["https://example.com", "example.com/path", "example.com:443", "", "user@example.com"] { XCTAssertThrowsError(try HostConnectionRule(host: host, connections: 2)) }
    }
    func testTemporaryFailuresRecover() async throws {
        for path in ["retry", "retry-chunks"] {
            let item = item(path)
            try await Transfer.run(item: item, cache: root.appendingPathComponent(path), retryPolicy: RetryPolicy(maxRetries: 3, baseDelay: 0.01, maxDelay: 0.02), progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTAssertEqual(try Data(contentsOf: item.destination), expected)
        }
    }
    func testRetryBudgetAndCancellation() async throws {
        let item = item("alwaysbusy")
        do {
            try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), retryPolicy: RetryPolicy(maxRetries: 2, baseDelay: 0.01, maxDelay: 0.02), progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTFail("Expected exhausted retry budget")
        } catch { XCTAssertEqual((error as? HTTPStatusError)?.status, 503) }
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "/alwaysbusy full").count - 1, 3)
        let cancelling = self.item("cancel-retry")
        let cancelCache = root.appendingPathComponent("cancel")
        let task = Task {
            try await Transfer.run(item: cancelling, cache: cancelCache, retryPolicy: RetryPolicy(baseDelay: 10), progress: { _, _ in }, engine: DownloadCoreTests.engine)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        do { try await task.value; XCTFail("Expected immediate cancellation") } catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelling.destination.path))
    }
    func testAdaptiveRangesAndSmallFiles() async throws {
        XCTAssertEqual(Transfer.chunkSize(length: 2 * 1024 * 1024, connections: 4), 512 * 1024)
        XCTAssertEqual(Transfer.chunkSize(length: 64 * 1024 * 1024, connections: 4), 4 * 1024 * 1024)
        XCTAssertEqual(Transfer.chunkSize(length: 1, connections: 8), 256 * 1024)
        XCTAssertTrue(Transfer.chunkSize(length: Int64.max, connections: 8) <= 4 * 1024 * 1024)
        let item = item("small")
        try await Transfer.run(item: item, cache: root.appendingPathComponent("small-cache"), connections: 4, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), Data(expected.prefix(2 * 1024 * 1024)))
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").filter { $0.hasPrefix("/small bytes=") }.count, 4)
    }
    func testConnectionLimitsAndReuse() async throws {
        for workers in [1, 2, 4, 8] {
            let item = item("workers-\(workers)")
            try await Transfer.run(item: item, cache: root.appendingPathComponent("workers-cache"), connections: workers, progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTAssertEqual(try Data(contentsOf: item.destination), expected)
            let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
            let rows = log.split(separator: "\n").filter { $0.hasPrefix("/workers-\(workers) bytes=") }
            let active = rows.compactMap { row -> Int? in
                guard let suffix = row.components(separatedBy: "active=").last else { return nil }
                return Int(suffix.components(separatedBy: " ")[0])
            }
            XCTAssertTrue((active.max() ?? 0) <= workers)
            XCTAssertTrue((active.max() ?? 0) >= min(2, workers))
            if workers == 1 {
                let ports = Set(rows.compactMap { $0.components(separatedBy: "connection=").last })
                XCTAssertTrue(rows.count >= 3)
                XCTAssertEqual(ports.count, 1) // Multiple ranges reused the same TCP socket.
            }
        }
    }
    func testSlowTailRecoveryAndProgress() async throws {
        let item = item("tail-straggler"), recorder = TransferRecorder()
        let start = ProcessInfo.processInfo.systemUptime
        try await Transfer.run(item: item, cache: root.appendingPathComponent("cache"), connections: 4, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.1), phase: { await recorder.phase($0) }, progress: { received, total in await recorder.progress(received, total) }, engine: DownloadCoreTests.engine)
        XCTAssertTrue(ProcessInfo.processInfo.systemUptime - start < 2)
        XCTAssertEqual(try Data(contentsOf: item.destination), tailExpected)
        let events = await recorder.snapshot()
        XCTAssertTrue(events.phases.contains(.recoveringSlowRange))
        XCTAssertEqual(events.phases.last, .assembling)
        XCTAssertTrue(events.progress.allSatisfy { $0.0 <= $0.1 })
        XCTAssertEqual(events.progress.last?.0, Int64(tailExpected.count))
        let rows = try requestRows("tail-straggler")
        let final = rows.filter { $0.contains("-9437183 ") }
        XCTAssertEqual(final.count, 2)
        XCTAssertTrue(rows.allSatisfy { activeCount($0) <= 4 })
    }
    func testResumedTailRecovery() async throws {
        let item = item("tail-resumed"), cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["url": item.url.absoluteString, "length": 9 * 1024 * 1024, "validator": "\"version-1\"", "chunkSize": 4 * 1024 * 1024]
        try JSONSerialization.data(withJSONObject: manifest).write(to: cache.appendingPathComponent("manifest.json"))
        let source = tailExpected
        try source.prefix(4 * 1024 * 1024).write(to: cache.appendingPathComponent("0.part"))
        try source.subdata(in: (4 * 1024 * 1024)..<(8 * 1024 * 1024)).write(to: cache.appendingPathComponent("1.part"))
        try await Transfer.run(item: item, cache: cache, connections: 2, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.1), progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: item.destination), source)
        let rows = try requestRows("tail-resumed")
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.contains("bytes=8388608-9437183") && activeCount($0) <= 2 })
    }
    func testTailCancellationAndCleanup() async throws {
        let item = item("tail-cancel"), cache = root.appendingPathComponent("cache")
        let (events, continuation) = AsyncStream<TransferPhase>.makeStream()
        let task = Task {
            defer { continuation.finish() }
            try await Transfer.run(item: item, cache: cache, connections: 4, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.1), phase: { continuation.yield($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        }
        for await phase in events {
            if phase == .recoveringSlowRange { task.cancel(); break }
        }
        let start = ProcessInfo.processInfo.systemUptime
        do { try await task.value; XCTFail("Expected cancellation of both copies") } catch {}
        XCTAssertTrue(ProcessInfo.processInfo.systemUptime - start < 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        let retained = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(retained.allSatisfy { $0.pathExtension == "part" || $0.lastPathComponent == "manifest.json" || (DownloadCoreTests.engine == .python && $0.pathExtension == "partial" && !$0.lastPathComponent.hasPrefix(".")) })
        XCTAssertTrue(retained.contains { $0.pathExtension == "part" })
    }
    func testInvalidTailBackupRejected() async throws {
        let item = item("tail-invalid-backup"), cache = root.appendingPathComponent("cache")
        do {
            try await Transfer.run(item: item, cache: cache, connections: 4, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.1), progress: { _, _ in }, engine: DownloadCoreTests.engine)
            XCTFail("Malformed backup must not be accepted")
        } catch { XCTAssertTrue(error is DownloadError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        let retained = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(retained.allSatisfy { $0.pathExtension == "part" || $0.lastPathComponent == "manifest.json" || (DownloadCoreTests.engine == .python && $0.pathExtension == "partial" && !$0.lastPathComponent.hasPrefix(".")) })
    }
    func testSingleConnectionAndRetryAfterRespected() async throws {
        let serial = item("tail-serial")
        try await Transfer.run(item: serial, cache: root.appendingPathComponent("serial"), connections: 1, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.05), progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertEqual(try Data(contentsOf: serial.destination), tailExpected)
        let rows = try requestRows("tail-serial")
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { activeCount($0) == 1 })
        let limited = item("tail-backoff"), recorder = TransferRecorder()
        let start = ProcessInfo.processInfo.systemUptime
        try await Transfer.run(item: limited, cache: root.appendingPathComponent("backoff"), connections: 4, tailRecovery: TailRecoveryPolicy(gracePeriod: 0.05), phase: { await recorder.phase($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
        XCTAssertTrue(ProcessInfo.processInfo.systemUptime - start >= 1)
        XCTAssertEqual(try Data(contentsOf: limited.destination), tailExpected)
        let limitedRows = try requestRows("tail-backoff").filter { $0.contains("-9437183 ") }
        XCTAssertEqual(limitedRows.count, 2) // One 503 and its allowed retry, no speculative copy.
        let events = await recorder.snapshot()
        XCTAssertFalse(events.phases.contains(.recoveringSlowRange))
    }
    private func requestRows(_ path: String) throws -> [String] {
        let log = try String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)
        return log.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/\(path) bytes=") }
    }
    private func activeCount(_ row: String) -> Int {
        Int(row.components(separatedBy: "active=").last?.components(separatedBy: " ").first ?? "0") ?? 0
    }
    func testCancellationDoesNotPublishFile() async throws {
        let item = item("slow"), cache = root.appendingPathComponent("cache")
        let task = Task { try await Transfer.run(item: item, cache: cache, progress: { _, _ in }, engine: DownloadCoreTests.engine) }
        try await Task.sleep(nanoseconds: 120_000_000); task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
    }
    func testCancellationUnblocksStalledResponseBody() async throws {
        // A worker stalled mid-body (256 KiB sent, then silence) must unblock
        // promptly on cancellation instead of waiting out the server stall.
        // Runs against both engines: the Python cancellation monitor and
        // URLSession task cancellation must each abort within seconds.
        for path in ["bodystall-9", "benchmark/bodystall-128-close"] {
            let item = item(path)
            let network = NetworkByteCounter()
            let task = Task {
                try await Transfer.run(item: item, cache: root.appendingPathComponent(item.id.uuidString), connections: 1,
                                       retryPolicy: RetryPolicy(maxRetries: 0),
                                       receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: DownloadCoreTests.engine)
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while network.total == 0 && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertTrue(network.total > 0)
            let start = ProcessInfo.processInfo.systemUptime
            task.cancel()
            do { try await task.value; XCTFail("Expected cancellation") } catch {}
            XCTAssertTrue(ProcessInfo.processInfo.systemUptime - start < 3.0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.destination.path))
        }
    }
}

private func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b, "Equality check failed") }
private func XCTAssertTrue(_ value: Bool) { precondition(value, "Expected true") }
private func XCTAssertFalse(_ value: Bool) { precondition(!value, "Expected false") }
private func XCTFail(_ message: String) { fatalError(message) }
private func XCTUnwrap<T>(_ value: T?) throws -> T { guard let value else { throw DownloadError.invalidResponse }; return value }
private func XCTAssertThrowsError<T>(_ expression: @autoclosure () throws -> T) { do { _ = try expression(); fatalError("Expected error") } catch {} }
@main struct CoreChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--tail-benchmark") { try await runTailBenchmark(); return }
        if CommandLine.arguments.contains("--soak") { try await runSoakBenchmark(); return }
        if CommandLine.arguments.contains("--benchmark") { try await runPerformanceBenchmark(); return }
        let suite = DownloadCoreTests()
        try suite.setUpWithError()
        defer { try? suite.tearDownWithError() }
        suite.testRangeBoundaries(); print("PASS range boundaries")
        suite.testSpeedHistory(); print("PASS 200-millisecond speed sampling over a rolling half-second window, aggregation, smoothing, idle decay, and 30-second history")
        try suite.testURLValidationAndFilenames(); print("PASS URL and filename validation")
        try await suite.testParallelDownloadIsByteExact(); print("PASS parallel byte integrity")
        // Give each test a fresh destination/cache while retaining the fixture server.
        func reset() throws {
            try FileManager.default.removeItem(at: suite.root)
            try FileManager.default.createDirectory(at: suite.root, withIntermediateDirectories: true)
        }
        try reset(); try suite.testFreshStorage(); print("PASS fresh DownloadJet storage and repeated startup")
        try reset(); try await suite.testStorageMigrationAndResume(); print("PASS storage migration preserves queue, settings, and resumable chunks")
        try reset(); try suite.testExistingStorageIsNotOverwritten(); print("PASS existing DownloadJet data is never merged or overwritten")
        try reset(); try suite.testBlockedStorageMigrationRetainsData(); print("PASS blocked storage migration retains original data")
        try reset(); try await suite.testOrdinaryAndUnsupportedHEADDownloads(); print("PASS fallback and unsupported HEAD")
        try reset(); try await suite.testInvalidRangeDoesNotPublishFile(); print("PASS malformed range rejected")
        try reset(); try await suite.testDestinationIsNeverOverwritten(); print("PASS destination collision")
        try reset(); try await suite.testResumeFromCompletedChunk(); print("PASS saved chunk resume")
        try reset(); try await suite.testCancellationDoesNotPublishFile(); print("PASS cancellation")
        try reset(); try await suite.testCancellationUnblocksStalledResponseBody(); print("PASS cancellation unblocks a mid-body stalled response promptly")
        try reset(); try await suite.testChangedValidatorDiscardsCachedChunks(); print("PASS changed validator invalidates chunks")
        try reset(); try await suite.testHTTPFailureDoesNotPublishFile(); print("PASS HTTP failure")
        try suite.testRecoveryPolicy(); print("PASS retry policy, Retry-After, and permanent failures")
        try suite.testHostConnectionRules(); print("PASS exact-host connection rules")
        suite.testPythonInterpreterDiscovery(); print("PASS Python interpreter discovery finds a working Python 3")
        suite.testAutomaticEngineSelectionRules(); print("PASS automatic engine selection rules")
        try reset(); try await suite.testRedirectedDownloadRecordsResolvedURLForResume(); print("PASS redirected download retains compatible chunks")
        try reset(); try await suite.testRedirectTargetMismatchRejected(); print("PASS inconsistent redirect targets rejected")
        try reset(); try await suite.testAutomaticEngineSelectsPythonForLargeFiles(); print("PASS automatic engine selection routes large files to Python and resumes")
        try reset(); try await suite.testTemporaryFailuresRecover(); print("PASS automatic recovery for files and chunks")
        try reset(); try await suite.testRetryBudgetAndCancellation(); print("PASS retry budget and cancellation during backoff")
        try reset(); try await suite.testAdaptiveRangesAndSmallFiles(); print("PASS adaptive ranges and small-file integrity")
        try reset(); try await suite.testConnectionLimitsAndReuse(); print("PASS 1/2/4/8 worker limits and TCP connection reuse")
        try reset(); try await suite.testSlowTailRecoveryAndProgress(); print("PASS slow-tail rescue, bounded progress, and losing-copy cancellation")
        try reset(); try await suite.testResumedTailRecovery(); print("PASS rescue of a resumed tail without redownloading saved chunks")
        try reset(); try await suite.testTailCancellationAndCleanup(); print("PASS cancellation and cleanup of both tail attempts")
        try reset(); try await suite.testInvalidTailBackupRejected(); print("PASS malformed tail backup rejection")
        try reset(); try await suite.testSingleConnectionAndRetryAfterRespected(); print("PASS single-connection limits and Retry-After during tail recovery")
        if DownloadCoreTests.engine == .python {
            try reset()
            try await suite.testPythonPartialRangeSurvivesRelaunch()
            print("PASS Python resumes partial ranges after a subprocess restart")
            try reset()
            try await suite.testPythonLargeFileResume()
            print("PASS Python resumes direct-write offsets for large files")
            try reset()
            try await suite.testPythonLegacyCheckpointMigratesToDestinationStaging()
            print("PASS Python adopts legacy cache checkpoints after the staging move")
            try reset()
            try await suite.testPythonEngineHonorsProxyEnvironment()
            print("PASS Python engine routes HTTP through the configured proxy")
            try reset()
            try await suite.testPythonEngineHonorsBandwidthLimit()
            print("PASS Python engine paces downloads to the configured speed limit")
            try reset()
            try await suite.testPythonEngineSpeedLimitIsCombinedAcrossDownloads()
            print("PASS Python speed limit is combined across concurrent downloads")
            try reset()
            try await suite.testPythonLargeFileCancellationUnblocksStalledWorker()
            print("PASS Python large-file cancellation unblocks a header-stalled worker promptly")
            try reset()
            try await suite.testPythonEngineDownloadsWithEncryptedProxy()
            print("PASS Python engine downloads HTTPS through a TLS-speaking proxy")
        }
        print("All core checks passed.")
    }
}

private actor TransferRecorder {
    var phases: [TransferPhase] = []
    var progress: [(Int64, Int64)] = []
    func phase(_ value: TransferPhase) { phases.append(value) }
    func progress(_ received: Int64, _ total: Int64) { progress.append((received, total)) }
    func snapshot() -> (phases: [TransferPhase], progress: [(Int64, Int64)]) { (phases, progress) }
}

final class NetworkByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    func add(_ count: Int64) { lock.lock(); bytes += count; lock.unlock() }
    var total: Int64 { lock.lock(); defer { lock.unlock() }; return bytes }
}
