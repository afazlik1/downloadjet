import Foundation

/// A failure reported by the Python download engine subprocess. The optional
/// status preserves the server's HTTP code so retry classification survives
/// the subprocess boundary.
public struct PythonTransferError: LocalizedError {
    public let message: String
    public let status: Int?
    public init(message: String, status: Int? = nil) { self.message = message; self.status = status }
    public var errorDescription: String? { message }
}

/// The Python engine could not run at all (missing script, no interpreter, or
/// the process refused to start). Automatic engine selection treats this as
/// "use the native engine instead"; runtime and server failures are not this
/// type and never trigger a fallback.
public struct PythonEngineUnavailable: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// One decoded event line from the Python engine's stdout.
enum PythonEngineEvent {
    case phase(TransferPhase)
    case retrying(Int, TimeInterval)
    // network: bytes fetched this session; received/total: cumulative file progress.
    case progress(network: Int64, received: Int64, total: Int64)
    case failed(String, Int?)
}

// Decodes one JSON-line event from the Python engine's stdout. Progress events
// carry cumulative bytes; the caller converts them to per-session deltas.
enum PythonEventDecoder {
    static func decode(line: Data) -> PythonEngineEvent? {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let kind = event["kind"] as? String else { return nil }
        switch kind {
        case "phase":
            guard let value = event["phase"] as? String, let transfer = TransferPhase(rawValue: value) else { return nil }
            return .phase(transfer)
        case "retrying":
            return .retrying((event["attempt"] as? NSNumber)?.intValue ?? 1, (event["delay"] as? NSNumber)?.doubleValue ?? 1)
        case "progress":
            return .progress(network: (event["network"] as? NSNumber)?.int64Value ?? 0, received: (event["received"] as? NSNumber)?.int64Value ?? 0, total: (event["total"] as? NSNumber)?.int64Value ?? 0)
        case "failed":
            return .failed(event["error"] as? String ?? "The download engine failed.", (event["status"] as? NSNumber)?.intValue)
        default:
            return nil
        }
    }
}

// Collects the engine's stderr on a reader thread. Structured "failed" events
// are parsed into a message and status; anything else is kept as raw text.
private final class PythonTextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var failure: String?
    var failureStatus: Int?
    var invalidResponse = false
    func drain(_ handle: FileHandle) {
        var carried = Data()
        while case let data = handle.availableData, !data.isEmpty {
            carried.append(data)
            while let newline = carried.firstIndex(of: 0x0A) {
                let line = carried.subdata(in: carried.startIndex..<newline)
                carried.removeSubrange(carried.startIndex...newline)
                record(line: line)
            }
        }
        if !carried.isEmpty { record(line: carried) }
    }
    private func record(line: Data) {
        guard let text = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        lines.append(text)
        if let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], event["kind"] as? String == "failed" {
            failure = event["error"] as? String ?? "The download engine failed."
            failureStatus = (event["status"] as? NSNumber)?.intValue
            invalidResponse = event["invalidResponse"] as? Bool ?? false
        }
    }
}

extension Transfer {
    // Locates the Python engine: in the app bundle's Resources directory in a
    // shipped build, or next to the sources during development and testing.
    static func pythonScriptURL(file: String = #filePath) -> URL? {
        let name = "download_engine.py"
        if let resource = Bundle.main.resourceURL?.appendingPathComponent(name), FileManager.default.isExecutableFile(atPath: resource.path) { return resource }
        var directory = URL(fileURLWithPath: file).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = directory.appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }
    // Finds a working Python 3 interpreter. A GUI app receives a minimal PATH,
    // so common install locations are probed directly and the first candidate
    // that runs and reports Python 3.8+ wins. The result is verified once and
    // cached for the process lifetime. DOWNLOADJET_PYTHON overrides discovery.
    public static let pythonInterpreter: URL? = {
        var candidates: [String] = []
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["DOWNLOADJET_PYTHON"], !override.isEmpty { candidates.append(override) }
        candidates += ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        let framework = "/Library/Frameworks/Python.framework/Versions"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: framework) {
            candidates += versions.filter { $0 != "Current" }.sorted(by: >).map { "\(framework)/\($0)/bin/python3" }
        }
        // Fall back to a PATH search so development shells keep working.
        if let path = environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/python3" }
        }
        for candidate in candidates {
            guard FileManager.default.isExecutableFile(atPath: candidate) else { continue }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: candidate)
            process.arguments = ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus == 0 { return URL(fileURLWithPath: candidate) }
            } catch { continue }
        }
        return nil
    }()
    // Subprocess engine: the Python script streams JSON-line events on stdout and
    // reports failures on stderr. Exit 0 is success, 130 is cancellation.
    static func runPython(item: DownloadItem, cache: URL, connections: Int, tailRecovery: TailRecoveryPolicy, phase: @escaping @Sendable (TransferPhase) async -> Void, retryPolicy: RetryPolicy, receivedBytes: @escaping @Sendable (Int64) -> Void, retrying: @escaping @Sendable (Int, TimeInterval) async -> Void, progress: @escaping @Sendable (Int64, Int64) async -> Void, bytesPerSecond: Int64? = nil, bandwidthTokenFile: URL? = nil) async throws {
        guard let script = pythonScriptURL() else {
            throw PythonEngineUnavailable("The bundled Python engine script is missing. Reinstall DownloadJet or choose the native engine in Settings.")
        }
        guard let interpreter = pythonInterpreter else {
            throw PythonEngineUnavailable("Python 3 was not found. Install Python 3, or choose the native engine in Settings → Download engine.")
        }
        var spec: [String: Any] = [
            "id": item.id.uuidString, "url": item.url.absoluteString, "filename": item.filename,
            "directory": item.directory.path, "cache": cache.path, "connections": connections,
            "retryPolicy": ["maxRetries": retryPolicy.maxRetries, "baseDelay": retryPolicy.baseDelay, "maxDelay": retryPolicy.maxDelay],
            "tailRecovery": ["enabled": tailRecovery.enabled, "gracePeriod": tailRecovery.gracePeriod],
        ]
        if let bytesPerSecond, bytesPerSecond > 0 { spec["bytesPerSecond"] = bytesPerSecond }
        if let bandwidthTokenFile { spec["bandwidthTokenFile"] = bandwidthTokenFile.path }
        let specification = try JSONSerialization.data(withJSONObject: spec)
        let process = Process()
        process.executableURL = interpreter
        process.arguments = ["-u", script.path, "-"]
        let input = Pipe()
        process.standardInput = input
        let events = Pipe(), problems = Pipe()
        process.standardOutput = events
        process.standardError = problems
        // Events are delivered live so a phase callback (for example the tail
        // recovery signal) can cancel the transfer while the child is running.
        // The reader thread parses stdout line-by-line and yields into an
        // unbounded stream; the async consumer awaits it concurrently with the
        // process termination, and cancellation terminates the child so the
        // pipes reach end-of-file and the stream finishes.
        let (eventStream, eventContinuation) = AsyncStream<PythonEngineEvent>.makeStream()
        let problemsText = PythonTextBuffer()
        let readersDone = DispatchGroup()
        readersDone.enter()
        readersDone.enter()
        let stdoutReader = Thread {
            var carried = Data()
            let handle = events.fileHandleForReading
            while case let data = handle.availableData, !data.isEmpty {
                carried.append(data)
                while let newline = carried.firstIndex(of: 0x0A) {
                    let line = carried.subdata(in: carried.startIndex..<newline)
                    carried.removeSubrange(carried.startIndex...newline)
                    if let event = PythonEventDecoder.decode(line: line) { eventContinuation.yield(event) }
                }
            }
            if !carried.isEmpty, let event = PythonEventDecoder.decode(line: carried) { eventContinuation.yield(event) }
            eventContinuation.finish()
            readersDone.leave()
        }
        let stderrReader = Thread {
            problemsText.drain(problems.fileHandleForReading)
            readersDone.leave()
        }
        let (exitStatuses, exitContinuation) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { child in
            exitContinuation.yield(child.terminationStatus)
            exitContinuation.finish()
        }
        do { try process.run() }
        catch { throw PythonEngineUnavailable("The Python engine could not start: \(error.localizedDescription)") }
        for reader in [stdoutReader, stderrReader] { reader.qualityOfService = .userInitiated; reader.start() }
        do { try input.fileHandleForWriting.write(contentsOf: specification) }
        catch { if process.isRunning { process.terminate() } }
        try? input.fileHandleForWriting.close()
        // Consume live events while the process runs; cancellation terminates
        // the child, the reader hits EOF, and the stream completes below.
        // The consumer owns its mutable state and returns the engine's failure
        // so nothing shared with this context is mutated concurrently.
        let consumer = Task.detached {
            var lastNetwork: Int64 = 0
            var lastPhase: TransferPhase?
            var failure: String?
            var failureStatus: Int?
            for await event in eventStream {
                switch event {
                case let .phase(transfer):
                    if transfer != lastPhase { lastPhase = transfer; await phase(transfer) }
                case let .retrying(attempt, delay):
                    await retrying(attempt, delay)
                case let .progress(network, received, total):
                    // The engine reports cumulative session bytes; deliver deltas
                    // so byte counters sum to exactly the bytes fetched this run.
                    let delta = max(0, network - lastNetwork)
                    lastNetwork = network
                    if delta > 0 { receivedBytes(delta) }
                    await progress(received, total)
                case let .failed(message, code):
                    failure = message; failureStatus = code
                }
            }
            return (failure, failureStatus)
        }
        let exitWaiter = Task.detached {
            var iterator = exitStatuses.makeAsyncIterator()
            return await iterator.next() ?? 1
        }
        let status = await withTaskCancellationHandler {
            await exitWaiter.value
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        // The child exited; drain readers and finish live event delivery.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readersDone.notify(queue: .global()) { continuation.resume() }
        }
        let (engineFailure, engineFailureStatus) = await consumer.value
        let failure = problemsText.failure ?? engineFailure
        let failureStatus = problemsText.failureStatus ?? engineFailureStatus
        if status == 0 {
            // Completed chunks are engine-private; a clean run leaves nothing behind.
            try? FileManager.default.removeItem(at: cache)
        }
        if status == 130 || (status != 0 && Task.isCancelled) { throw CancellationError() }
        if status != 0 {
            if problemsText.invalidResponse { throw DownloadError.invalidResponse }
            // Surface the server's HTTP code so callers can classify the failure.
            if let code = failureStatus, [408, 429, 500, 502, 503, 504].contains(code) {
                throw HTTPStatusError(status: code)
            }
            throw PythonTransferError(message: failure ?? "The Python download engine failed.", status: failureStatus)
        }
    }
}