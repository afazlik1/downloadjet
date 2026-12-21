import SwiftUI
import AppKit
import CryptoKit
import UserNotifications
import DownloadCore

@MainActor final class DownloadStore: ObservableObject {
    @Published var items: [DownloadItem] = []
    @Published var message: String?
    @Published var queueRunning = true
    @Published var speeds: [UUID: Double] = [:]
    // Smoothed display speeds (EMA over the sampling window); the instantaneous
    // `speeds` are too spiky to show without jumping.
    @Published private(set) var smoothSpeeds: [UUID: Double] = [:]
    @Published private(set) var smoothTotalSpeed: Double = 0
    @Published private(set) var totalSpeed: Double = 0
    @Published private(set) var speedHistory: [DownloadSpeedSample] = []
    @Published var connections = 4 { didSet { savePreferences() } }
    @Published var engine = DownloadEngine.preferred { didSet { savePreferences() } }
    @Published var maxRetries = 3 { didSet { savePreferences() } }
    @Published var bandwidthLimit = 0 { didSet { savePreferences() } }
    @Published var hostRules: [HostConnectionRule] = [] { didSet { savePreferences() } }
    @Published var recoveryMessages: [UUID: String] = [:]
    @Published var phases: [UUID: TransferPhase] = [:]
    // bandwidthLimit is optional in the file so older saved preferences decode.
    private struct Preferences: Codable { var connections: Int; var maxRetries: Int; var hostRules: [HostConnectionRule]; var engine: DownloadEngine?; var bandwidthLimit: Int? }
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var tokens: [UUID: UUID] = [:]
    // Downloads the user removed while a cancelled transfer was still unwinding;
    // the task's cleanup finishes the removal once the slot is free.
    private var pendingRemove: Set<UUID> = []
    private let networkBytes = ReceivedByteCounter()
    private var speedMeter = DownloadSpeedHistory(now: ProcessInfo.processInfo.systemUptime)
    private var timer: Timer?
    private var storageReady = false
    let support: URL
    var defaultDirectory: URL { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] }
    init(applicationSupport: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], automaticallySchedule: Bool = true) {
        support = AppStorage.directory(in: applicationSupport)
        speedHistory = speedMeter.samples
        do {
            try AppStorage.prepare(in: applicationSupport)
            let settings = support.appendingPathComponent("preferences.json")
            if FileManager.default.fileExists(atPath: settings.path) {
                let saved = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: settings))
                connections = min(8, max(1, saved.connections)); maxRetries = min(5, max(0, saved.maxRetries)); hostRules = saved.hostRules
                if let limit = saved.bandwidthLimit { bandwidthLimit = max(0, limit) }
                if ProcessInfo.processInfo.environment["DOWNLOADJET_ENGINE"] == nil { engine = saved.engine ?? engine }
            }
            let file = support.appendingPathComponent("queue.json")
            if FileManager.default.fileExists(atPath: file.path) {
                items = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: file))
                for i in items.indices where items[i].status == .downloading { items[i].status = .paused }
            }
            storageReady = true
        } catch { message = "Could not load saved queue: \(error.localizedDescription)" }
        if automaticallySchedule {
            let timer = Timer(timeInterval: DownloadSpeedHistory.interval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sampleSpeed(); self?.pump() }
            }
            timer.tolerance = DownloadSpeedHistory.interval * 0.05
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
    func sampleSpeed() {
        for (id, chunks) in networkBytes.take() {
            for (time, bytes) in chunks { speedMeter.record(bytes, for: id, at: time) }
        }
        speedMeter.sample(at: ProcessInfo.processInfo.systemUptime)
        speeds = speedMeter.speeds
        smoothSpeeds = speedMeter.smoothSpeeds
        smoothTotalSpeed = speedMeter.smoothTotalSpeed
        totalSpeed = speedMeter.totalSpeed
        speedHistory = speedMeter.samples
    }
    private func savePreferences() {
        guard storageReady else { return }
        do { try JSONEncoder().encode(Preferences(connections: connections, maxRetries: maxRetries, hostRules: hostRules, engine: engine, bandwidthLimit: bandwidthLimit)).write(to: support.appendingPathComponent("preferences.json"), options: .atomic) }
        catch { message = "Could not save settings: \(error.localizedDescription)" }
    }
    func setHostRule(host: String, connections: Int) throws {
        let rule = try HostConnectionRule(host: host, connections: connections)
        hostRules = (hostRules.filter { $0.host != rule.host } + [rule]).sorted { $0.host < $1.host }
    }
    func save() {
        guard storageReady else { return }
        do { try JSONEncoder().encode(items).write(to: support.appendingPathComponent("queue.json"), options: .atomic) }
        catch { message = "Could not save queue: \(error.localizedDescription)" }
    }
    func add(text: String, directory: URL, scheduled: Date?, downloadLater: Bool = false) throws {
        guard storageReady else { throw StorageError.unavailable }
        let urls = try DownloadItem.parseURLs(text)
        for url in urls {
            var item = DownloadItem(url: url, directory: directory, scheduled: downloadLater ? nil : scheduled)
            if downloadLater { item.status = .waiting }
            let base = item.destination.deletingPathExtension().lastPathComponent
            let ext = item.destination.pathExtension
            var number = 2
            while FileManager.default.fileExists(atPath: item.destination.path) || items.contains(where: { $0.destination == item.destination }) {
                item.filename = "\(base) (\(number))" + (ext.isEmpty ? "" : ".\(ext)"); number += 1
            }
            items.append(item)
        }
        save(); pump()
    }
    func pump() {
        let now = Date()
        guard storageReady, queueRunning else { return }
        for item in items where tasks.count < 2 && item.status == .queued && (item.scheduled == nil || item.scheduled! <= now) { start(item.id) }
    }
    func start(_ id: UUID) {
        guard storageReady, tasks[id] == nil, let index = items.firstIndex(where: { $0.id == id }), items[index].status != .completed else { return }
        items[index].status = .downloading; items[index].error = nil; items[index].scheduled = nil
        let item = items[index], token = UUID()
        let connections = HostConnectionRule.resolve(url: item.url, defaultConnections: connections, rules: hostRules)
        let retryPolicy = RetryPolicy(maxRetries: maxRetries)
        let engine = engine
        let limit = bandwidthLimit
        speedMeter.clearSpeeds(for: id); smoothSpeeds[id] = nil
        networkBytes.activate(id, token: token)
        tokens[id] = token
        let networkBytes = networkBytes
        let cache = support.appendingPathComponent("Parts").appendingPathComponent(id.uuidString)
        tasks[id] = Task {
            do {
                try await Transfer.run(item: item, cache: cache, connections: connections, phase: { [self] phase in
                    await setPhase(id, token: token, phase: phase)
                }, retryPolicy: retryPolicy, receivedBytes: { count in
                    networkBytes.record(count, for: id, at: ProcessInfo.processInfo.systemUptime, token: token)
                }, retrying: { [self] attempt, delay in
                    await reportRecovery(id, token: token, attempt: attempt, delay: delay)
                }, progress: { [self] received, total in
                    await update(id, token: token, received: received, total: total)
                }, engine: engine, bytesPerSecond: limit > 0 ? Int64(limit) * 1024 * 1024 : nil,
                   bandwidthTokenFile: limit > 0 ? support.appendingPathComponent("bandwidth.token") : nil)
                if tokens[id] == token, let i = items.firstIndex(where: { $0.id == id }) {
                    items[i].status = .completed
                    let finished = items[i]
                    recordChecksum(for: id, destination: finished.destination)
                    notifyCompletion(finished)
                }
            } catch {
                if tokens[id] == token, let i = items.firstIndex(where: { $0.id == id }) {
                    if items[i].status == .downloading { items[i].status = .failed; items[i].error = error.localizedDescription }
                }
            }
            // Runs only after Transfer.run has fully returned: the native task
            // group has drained every child request, or the Python child has
            // exited and its pipes have reached end-of-file. Freeing the slot
            // here — rather than at pause time — is what guarantees a resumed
            // transfer never overlaps a cancelled one on the same files.
            if tokens[id] == token {
                tasks[id] = nil; tokens[id] = nil; speeds[id] = nil; recoveryMessages[id] = nil; phases[id] = nil
                speedMeter.clearSpeeds(for: id); smoothSpeeds[id] = nil; networkBytes.deactivate(id)
                save()
                if pendingRemove.remove(id) != nil { removeItem(id); return }
                pump()
            }
        }
        save()
    }
    private func setPhase(_ id: UUID, token: UUID, phase: TransferPhase) {
        guard tokens[id] == token, items.first(where: { $0.id == id })?.status == .downloading else { return }
        phases[id] = phase
        if phase == .assembling { speeds[id] = nil; recoveryMessages[id] = nil }
    }
    private func reportRecovery(_ id: UUID, token: UUID, attempt: Int, delay: TimeInterval) {
        guard tokens[id] == token, items.first(where: { $0.id == id })?.status == .downloading else { return }
        recoveryMessages[id] = "Retry \(attempt) in \(Int(ceil(delay)))s · temporary connection or server problem"
        speeds[id] = nil
    }
    private func update(_ id: UUID, token: UUID, received: Int64, total: Int64) {
        guard tokens[id] == token, let i = items.firstIndex(where: { $0.id == id }), items[i].status == .downloading else { return }
        if received > items[i].received { recoveryMessages[id] = nil }
        items[i].received = received; items[i].total = total
    }
    func pause(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = .paused
        tasks[id]?.cancel()
        // The task slot is held until the cancelled transfer has fully unwound:
        // URLSession cancellation and subprocess termination are asynchronous,
        // and a resumed transfer must never reopen the cache, staging, and
        // destination files while the old one is still running. The task's
        // cleanup frees the slot and starts a queued resume. Speed state clears
        // immediately so the UI stops reporting the paused transfer at once.
        speeds[id] = nil; recoveryMessages[id] = nil; phases[id] = nil
        speedMeter.clearSpeeds(for: id); smoothSpeeds[id] = nil; networkBytes.deactivate(id)
        save()
    }
    func resume(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].status != .completed else { return }
        // A paused download may still be draining its cancelled transfer. Queue
        // it and let the task's cleanup start it once the slot is free; starting
        // immediately would overlap two transfers on the same partial files.
        if tasks[id] != nil, items[i].status != .paused { return }
        items[i].status = .queued; items[i].scheduled = nil; queueRunning = true; save(); pump()
    }
    func pauseAll() { queueRunning = false; for item in items where item.status == .downloading || item.status == .queued { pause(item.id) } }
    func resumeAll() {
        for i in items.indices where items[i].status == .paused || items[i].status == .failed { items[i].status = .queued }
        queueRunning = true; save(); pump()
    }
    func remove(_ id: UUID) {
        // A transfer that is still unwinding must not have its files deleted
        // underneath it; pause it and finish the removal in the task cleanup.
        if tasks[id] != nil { pause(id); pendingRemove.insert(id); return }
        removeItem(id)
    }
    private func removeItem(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[index]
        let cache = support.appendingPathComponent("Parts").appendingPathComponent(id.uuidString)
        let staging = item.directory.appendingPathComponent(".downloadjet-\(id.uuidString).data")
        do {
            for file in [staging, cache] {
                do { try FileManager.default.removeItem(at: file) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            }
        } catch {
            message = "Could not remove download data: \(error.localizedDescription)"
            return
        }
        items.removeAll { $0.id == id }
        speedMeter.clearSpeeds(for: id); smoothSpeeds[id] = nil; networkBytes.deactivate(id)
        save()
    }
    // Records a SHA-256 of each completed file in the background so integrity
    // can be re-checked later without blocking the UI or the queue. Baseline
    // hashing re-reads the file; for very large files the first manual
    // verification records the checksum instead of paying that read now.
    static let autoChecksumLimit = 8 * 1024 * 1024 * 1024
    private func recordChecksum(for id: UUID, destination: URL) {
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        guard size >= 0, size <= Self.autoChecksumLimit else { return }
        Task.detached {
            let digest = DownloadStore.sha256File(destination)
            await MainActor.run {
                guard let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].status == .completed else { return }
                self.items[i].checksum = digest
                self.save()
            }
        }
    }
    nonisolated static func sha256File(_ url: URL) -> String? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                guard let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty else { break }
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
    func verifyIntegrity(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].status == .completed else { return }
        let expected = items[i].checksum
        let destination = items[i].destination
        Task.detached {
            let actual = DownloadStore.sha256File(destination)
            await MainActor.run {
                guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
                if actual == nil { self.message = "Could not read the file to verify its checksum." }
                else if let expected, actual == expected { self.message = "Integrity verified: \(self.items[i].filename) matches its recorded checksum." }
                else if expected != nil {
                    self.items[i].error = "Checksum mismatch — the file may be corrupted."
                    self.message = "Integrity check failed for \(self.items[i].filename)."
                } else {
                    // Downloads completed before checksums existed, or too large
                    // for automatic baselines: record one now for future checks.
                    self.items[i].checksum = actual
                    self.save()
                    self.message = "Checksum recorded for \(self.items[i].filename). Future checks verify against it."
                }
            }
        }
    }
    private func notifyCompletion(_ item: DownloadItem) {
        // Notifications require a bundled app; the isolated check harness has
        // no bundle identifier and skips them.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "Download complete"
        content.body = item.filename
        content.sound = .default
        let request = UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
    func shutdown() { queueRunning = false; for id in Array(tasks.keys) { pause(id) }; save() }
}
// Delegate callbacks add bytes without publishing UI updates for every packet.
// The counter is activated with the transfer's generation token, and a callback
// is only counted when it carries that token: bytes from a cancelled transfer
// that is still unwinding — or from a generation that has since been replaced
// by pause/resume — can never inflate the combined speed.
private final class ReceivedByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: [(TimeInterval, Double)]] = [:]
    private var tokens: [UUID: UUID] = [:]
    func activate(_ id: UUID, token: UUID) {
        lock.lock(); tokens[id] = token; lock.unlock()
    }
    func deactivate(_ id: UUID) {
        lock.lock(); tokens[id] = nil; pending[id] = nil; lock.unlock()
    }
    func record(_ bytes: Int64, for id: UUID, at time: TimeInterval, token: UUID) {
        guard bytes > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard tokens[id] == token else { return }
        pending[id, default: []].append((time, Double(bytes)))
    }
    func take() -> [UUID: [(TimeInterval, Double)]] {
        lock.lock(); defer { lock.unlock() }
        let result = pending
        pending.removeAll(keepingCapacity: true)
        return result
    }
}
private enum StorageError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Saved download data is unavailable. Resolve the startup error and reopen DownloadJet." }
}
func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
// Human-readable time-remaining label for in-flight downloads.
func remainingTimeLabel(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds > 0 else { return "" }
    let total = max(1, Int(seconds.rounded(.up)))
    if total < 60 { return "about \(total)s left" }
    let minutes = total / 60
    if minutes < 60 { return "about \(minutes) min left" }
    let hours = minutes / 60
    return "about \(hours) hr \(minutes % 60) min left"
}
