import Foundation
import CryptoKit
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
            try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4, retryPolicy: RetryPolicy(baseDelay: 0.05), receivedBytes: { network.add($0) }, engine: engine) { _, _ in }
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
    try await Transfer.run(item: item, cache: suite.root.appendingPathComponent("cache"), connections: 4) { _, _ in }
    let seconds = ProcessInfo.processInfo.systemUptime - started
    let output = try Data(contentsOf: item.destination)
    precondition(SHA256.hash(data: output) == SHA256.hash(data: suite.tailExpected))
    let log = try String(contentsOf: suite.root.appendingPathComponent("requests.log"), encoding: .utf8)
    print(String(data: try JSONSerialization.data(withJSONObject: ["scenario": "9 MiB file; first request for final range dribbles 64 KiB every 180 ms; other requests unthrottled", "seconds": seconds, "sha256_verified": true, "requests": log.split(separator: "\n").map(String.init)], options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)!)
}
