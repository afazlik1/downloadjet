import Foundation
import CryptoKit
import Darwin
import DownloadCore

func runPerformanceBenchmark() async throws {
    let suite = DownloadCoreTests()
    try suite.setUpWithError(benchmark: true)
    defer { try? suite.tearDownWithError() }
    var rows: [[String: Any]] = []
    let engine: DownloadEngine = ProcessInfo.processInfo.environment["DOWNLOADJET_BENCHMARK_ENGINE"] == "python" ? .python : .urlSession
    let veryLarge = CommandLine.arguments.contains("--very-large-file")
    let largeFiles = veryLarge || CommandLine.arguments.contains("--large-files")
    let iterations = veryLarge ? 1 : 3
    let profile = CommandLine.arguments.contains("--range-latency") ? "latency" : "scale"
    let scenarios = largeFiles ? (veryLarge ? [52224] : [128, 512, 1024]).map { "\(profile)-\($0)" } : ["large", "small", "interrupted"]
    for kind in scenarios {
        let mib = largeFiles ? Int(kind.split(separator: "-").last!)! : kind == "large" ? 64 : kind == "interrupted" ? 9 : 2
        let size = mib * 1024 * 1024
        let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        var expected = SHA256()
        for _ in 0..<mib { expected.update(data: block) }
        let expectedHash = expected.finalize()
        for iteration in 0..<iterations {
            let item = suite.item("benchmark/\(kind)-\(iteration)")
            let network = NetworkByteCounter()
            let start = ProcessInfo.processInfo.systemUptime
            try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4, retryPolicy: RetryPolicy(baseDelay: 0.05), receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: engine)
            let duration = ProcessInfo.processInfo.systemUptime - start
            let file = try FileHandle(forReadingFrom: item.destination)
            var digest = SHA256()
            while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { digest.update(data: data) }
            try file.close()
            precondition(digest.finalize() == expectedHash, "Benchmark file integrity failed")
            try FileManager.default.removeItem(at: item.destination)
            let log = try String(contentsOf: suite.root.appendingPathComponent("requests.log"), encoding: .utf8)
            let requests = log.split(separator: "\n").filter { $0.contains("/benchmark/\(kind)-\(iteration) ") }
            let sockets = Set(requests.compactMap { $0.components(separatedBy: "connection=").last })
            rows.append(["tcp_connections": sockets.count, "http_requests": requests.count, "scenario": kind, "iteration": iteration, "bytes": size, "network_bytes": network.total, "seconds": duration, "MiB_per_second": Double(size) / 1048576 / duration])
        }
    }
    print(String(data: try JSONSerialization.data(withJSONObject: ["environment": largeFiles ? "Loopback HTTP/1.1, 80 ms per new TCP connection; \(profile == "latency" ? "25 ms per GET" : "no per-GET delay"); 4 workers; \(iterations) run(s) each; SHA-256 verified" : "Loopback HTTP/1.1, 80 ms per new TCP connection; 64 MiB at 128 MiB/s or 2 MiB at 8 MiB/s per connection; 9 MiB with a first-attempt TCP drop at 75% of each range; 4 requested workers; 3 runs each; SHA-256 verified", "engine": engine.rawValue, "results": rows], options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
}

extension DownloadCoreTests {
    var tailExpected: Data {
        var data = Data(capacity: 9 * 1024 * 1024)
        for index in 0..<144 {
            let block = Data(SHA256.hash(data: Data(String(index).utf8)))
            for _ in 0..<2048 { data.append(block) }
        }
        return data
    }
}
func runTailBenchmark() async throws {
    let suite = DownloadCoreTests()
    try suite.setUpWithError()
    defer { try? suite.tearDownWithError() }
    let item = suite.item("tail-straggler")
    let started = ProcessInfo.processInfo.systemUptime
    try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4, progress: { _, _ in })
    let seconds = ProcessInfo.processInfo.systemUptime - started
    let output = try Data(contentsOf: item.destination)
    precondition(SHA256.hash(data: output) == SHA256.hash(data: suite.tailExpected))
    let log = try String(contentsOf: suite.root.appendingPathComponent("requests.log"), encoding: .utf8)
    print(String(data: try JSONSerialization.data(withJSONObject: ["scenario": "9 MiB file; first request for final range dribbles 64 KiB every 180 ms; other requests unthrottled", "seconds": seconds, "sha256_verified": true, "requests": log.split(separator: "\n").map(String.init)], options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
}
// Sustained-operation benchmark: repeated mid-transfer connection drops with
// automatic recovery, then one large continuous transfer. Reports wall time,
// fetched bytes, and process CPU / peak memory so long-run cost is visible.
func runSoakBenchmark() async throws {
    let suite = DownloadCoreTests()
    try suite.setUpWithError(benchmark: true)
    defer { try? suite.tearDownWithError() }
    let engine: DownloadEngine = ProcessInfo.processInfo.environment["DOWNLOADJET_BENCHMARK_ENGINE"] == "python" ? .python : .urlSession
    func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }
    func peakMemoryMiB() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1024 / 1024
    }
    let cpuBefore = cpuSeconds()
    let memoryBefore = peakMemoryMiB()
    var rows: [[String: Any]] = []
    // Recovery cycles: every first-attempt range connection drops mid-transfer.
    for iteration in 0..<5 {
        let item = suite.item("benchmark/interrupted-soak-\(iteration)")
        let network = NetworkByteCounter()
        let start = ProcessInfo.processInfo.systemUptime
        try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 2,
                               retryPolicy: RetryPolicy(maxRetries: 5, baseDelay: 0.01, maxDelay: 0.05),
                               receivedBytes: { network.add($0) }, progress: { _, _ in }, engine: engine)
        let seconds = ProcessInfo.processInfo.systemUptime - start
        let output = try Data(contentsOf: item.destination)
        precondition(output == suite.expected, "Soak recovery cycle \(iteration) produced wrong bytes")
        let row: [String: Any] = ["scenario": "interrupted-soak-\(iteration)", "bytes": output.count, "network_bytes": network.total,
                     "seconds": seconds, "MiB_per_second": Double(output.count) / 1048576 / seconds, "sha256_verified": true]
        rows.append(row)
        try FileManager.default.removeItem(at: item.destination)
    }
    // Pause/resume cycles: cancel a slow transfer mid-flight, then resume
    // from saved chunk state and verify exact bytes.
    for cycle in 0..<3 {
        let item = suite.item("slow")
        let task = Task {
            try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4,
                                   retryPolicy: RetryPolicy(baseDelay: 0.01),
                                   progress: { _, _ in }, engine: engine)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do { try await task.value } catch {}
        try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4,
                               retryPolicy: RetryPolicy(baseDelay: 0.01),
                               progress: { _, _ in }, engine: engine)
        let output = try Data(contentsOf: item.destination)
        precondition(output == suite.expected, "Pause/resume cycle \(cycle) produced wrong bytes")
        try FileManager.default.removeItem(at: item.destination)
    }
    rows.append(["scenario": "pause-resume-cycles", "cycles": 3, "bytes_per_cycle": suite.expected.count, "bytes_verified": true])
    // Sustained throughput: one 128 MiB continuous transfer.
    let sustained = suite.item("benchmark/scale-128-soak")
    let sustainedNetwork = NetworkByteCounter()
    let sustainedStart = ProcessInfo.processInfo.systemUptime
    try await Transfer.run(item: sustained, cache: suite.root.appendingPathComponent("cache"), connections: 4,
                           retryPolicy: RetryPolicy(baseDelay: 0.05),
                           receivedBytes: { sustainedNetwork.add($0) }, progress: { _, _ in }, engine: engine)
    let sustainedSeconds = ProcessInfo.processInfo.systemUptime - sustainedStart
    let sustainedData = try Data(contentsOf: sustained.destination, options: .mappedIfSafe)
    let block = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
    precondition(sustainedData == Data((0..<(128 * block.count)).map { block[$0 % block.count] }), "Sustained transfer produced wrong bytes")
    let sustainedRow: [String: Any] = ["scenario": "sustained-128", "bytes": sustainedData.count, "network_bytes": sustainedNetwork.total,
                 "seconds": sustainedSeconds, "MiB_per_second": Double(sustainedData.count) / 1048576 / sustainedSeconds, "sha256_verified": true]
    rows.append(sustainedRow)
    // Sustained throughput at multi-gigabyte scale. Product scope caps
    // validation at 10 GB; no larger run is required before publishing.
    let gig = suite.item("benchmark/scale-1024-soak")
    let gigNetwork = NetworkByteCounter()
    let gigStart = ProcessInfo.processInfo.systemUptime
    try await Transfer.run(item: gig, cache: suite.root.appendingPathComponent("cache"), connections: 4,
                           retryPolicy: RetryPolicy(baseDelay: 0.05),
                           receivedBytes: { gigNetwork.add($0) }, progress: { _, _ in }, engine: engine)
    let gigSeconds = ProcessInfo.processInfo.systemUptime - gigStart
    // Streaming SHA-256 verification without holding a gigabyte in memory.
    var expectedDigest = SHA256()
    let gigBlock = Data((0..<(1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
    for _ in 0..<1024 { expectedDigest.update(data: gigBlock) }
    let gigFile = try FileHandle(forReadingFrom: gig.destination)
    var actualDigest = SHA256()
    var gigSize = 0
    while let data = try gigFile.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
        actualDigest.update(data: data)
        gigSize += data.count
    }
    try gigFile.close()
    precondition(gigSize == 1024 * 1024 * 1024, "Sustained 1 GiB transfer size wrong")
    precondition(actualDigest.finalize() == expectedDigest.finalize(), "Sustained 1 GiB transfer bytes wrong")
    let gigRow: [String: Any] = ["scenario": "sustained-1024", "bytes": gigSize, "network_bytes": gigNetwork.total,
                 "seconds": gigSeconds, "MiB_per_second": Double(gigSize) / 1048576 / gigSeconds, "sha256_verified": true]
    rows.append(gigRow)
    let totalBytes = rows.reduce(0) { $0 + ($1["bytes"] as? Int ?? 0) }
    let output: [String: Any] = ["environment": "Loopback HTTP/1.1, 80 ms per new TCP connection; 5 interrupted 9 MiB recovery cycles at 2 workers; 3 pause/resume cycles at 4 workers; sustained 128 MiB and 1 GiB transfers at 4 workers; exact-byte/SHA-256 verified; process CPU and peak memory reported for the whole run",
                  "engine": engine.rawValue,
                  "process_cpu_seconds": cpuSeconds() - cpuBefore,
                  "process_peak_memory_miB": max(0, peakMemoryMiB() - memoryBefore),
                  "total_bytes": totalBytes,
                  "results": rows]
    print(String(data: try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
}
