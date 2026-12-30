import Foundation
import os
import UIKit

/// Records which stage a pull has reached, on disk as it happens, so that a
/// process that dies mid-pull (memory termination, native crash, watchdog)
/// leaves something to read at the next launch (issue #520). Local to the
/// device: nothing here is sent anywhere.
enum PullBreadcrumbs {
    struct Record: Codable, Equatable, Sendable {
        let repositoryPath: String
        let stage: String
        /// When `stage` began.
        let date: Date
        /// The process while the pull ran, refreshed every few seconds. Nil in
        /// breadcrumbs written by builds before these fields existed.
        var vitals: Vitals?
    }

    /// What tells a memory termination, a crash on screen and an app ended in
    /// the background apart. Sizes and app state only, no repository data.
    struct Vitals: Codable, Equatable, Sendable {
        let date: Date
        let memoryMB: Int
        let peakMemoryMB: Int
        /// How much more the app could use before iOS ends it, if known.
        let availableMB: Int?
        let inBackground: Bool
    }

    private static let lock = NSLock()
    /// Guarded by `lock`.
    nonisolated(unsafe) private static var inBackground = false
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?
    private static let refreshInterval: TimeInterval = 2

    static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("syncmd-pull-breadcrumbs.json")
    }

    /// Notes that the pull of `repositoryPath` is now in `stage`.
    static func stage(_ stage: String, repositoryPath: String, fileURL: URL = defaultFileURL, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var records = load(fileURL)
        records[repositoryPath] = Record(repositoryPath: repositoryPath, stage: stage, date: now, vitals: currentVitals(now: now))
        save(records, to: fileURL)
        if fileURL == defaultFileURL { startTimer() }
        #if DEBUG
        // e2e tests simulate the system ending the app at a given stage
        // (`-UITestKillAtPullStage <stage>`): SIGKILL runs no handlers, like
        // a memory termination. The breadcrumb is already on disk.
        if fileURL == defaultFileURL, stage == debugKillStage {
            kill(getpid(), SIGKILL)
        }
        #endif
    }

    #if DEBUG
    private static let debugKillStage: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-UITestKillAtPullStage"), index + 1 < args.count else { return nil }
        return args[index + 1]
    }()
    #endif

    /// Moves an existing breadcrumb for `repositoryPath` to `stage`. Does
    /// nothing when no pull has started one, so LFS work that runs outside a
    /// pull (downloading a single file) never leaves a breadcrumb behind.
    static func advance(_ stage: String, repositoryPath: String, fileURL: URL = defaultFileURL, now: Date = Date()) {
        lock.lock()
        var records = load(fileURL)
        guard records[repositoryPath] != nil else { lock.unlock(); return }
        records[repositoryPath] = Record(repositoryPath: repositoryPath, stage: stage, date: now, vitals: currentVitals(now: now))
        save(records, to: fileURL)
        lock.unlock()
        #if DEBUG
        if fileURL == defaultFileURL, stage == debugKillStage {
            kill(getpid(), SIGKILL)
        }
        #endif
    }

    /// The pull finished (successfully or with an error it reported itself).
    static func end(repositoryPath: String, fileURL: URL = defaultFileURL) {
        lock.lock(); defer { lock.unlock() }
        var records = load(fileURL)
        guard records.removeValue(forKey: repositoryPath) != nil else { return }
        save(records, to: fileURL)
        if records.isEmpty, fileURL == defaultFileURL { stopTimer() }
    }

    /// Rewrites the vitals of every running pull. The last ones on disk are from
    /// at most `refreshInterval` before the process stopped running.
    static func refreshVitals(fileURL: URL = defaultFileURL, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var records = load(fileURL)
        guard !records.isEmpty else { return }
        let vitals = currentVitals(now: now)
        for path in records.keys { records[path]?.vitals = vitals }
        save(records, to: fileURL)
    }

    /// Records whether the app is on screen, straight away: once in the
    /// background the process can be suspended before the next refresh.
    static func setInBackground(_ value: Bool, fileURL: URL = defaultFileURL, now: Date = Date()) {
        lock.lock(); inBackground = value; lock.unlock()
        refreshVitals(fileURL: fileURL, now: now)
    }

    /// Follows the app in and out of the background. Call once at launch.
    @MainActor
    static func observeAppState() {
        setInBackground(UIApplication.shared.applicationState == .background)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            setInBackground(true)
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            setInBackground(false)
        }
    }

    /// The pulls currently recorded, without forgetting them.
    static func current(fileURL: URL = defaultFileURL) -> [Record] {
        lock.lock(); defer { lock.unlock() }
        return load(fileURL).values.sorted { $0.date < $1.date }
    }

    /// Returns the pulls a previous process never finished and forgets them.
    /// Call once at launch, before any pull starts.
    static func takeInterrupted(fileURL: URL = defaultFileURL) -> [Record] {
        lock.lock(); defer { lock.unlock() }
        let records = load(fileURL)
        guard !records.isEmpty else { return [] }
        save([:], to: fileURL)
        return records.values.sorted { $0.date < $1.date }
    }

    /// Writes one error entry per interrupted pull to the in-app log.
    @MainActor
    static func reportInterruptedPulls(fileURL: URL = defaultFileURL, logger: DebugLogger = .shared) {
        for record in takeInterrupted(fileURL: fileURL) {
            let name = URL(fileURLWithPath: record.repositoryPath).lastPathComponent
            logger.error(
                "pull",
                "The previous pull ended unexpectedly during: \(record.stage)",
                detail: detail(for: record),
                repo: name
            )
        }
    }

    static func detail(for record: Record) -> String {
        let time = { (date: Date) in date.formatted(date: .omitted, time: .standard) }
        var text = "The app was closed or terminated before the pull finished. Last stage reached at \(time(record.date))."
        guard let vitals = record.vitals else { return text }
        text += " Last running at \(time(vitals.date)), \(vitals.inBackground ? "in the background" : "on screen")."
        text += " Memory: \(vitals.memoryMB) MB, peak \(vitals.peakMemoryMB) MB"
        if let available = vitals.availableMB { text += ", \(available) MB left" }
        return text + "."
    }

    /// Call with `lock` held.
    private static func currentVitals(now: Date) -> Vitals {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let megabyte = 1_048_576
        let footprint = status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        let peak = status == KERN_SUCCESS ? Int(info.ledger_phys_footprint_peak) : 0
        // 0 where there is no limit to report, such as the simulator.
        let available = os_proc_available_memory()
        return Vitals(
            date: now,
            memoryMB: footprint / megabyte,
            peakMemoryMB: max(peak, footprint) / megabyte,
            availableMB: available > 0 ? available / megabyte : nil,
            inBackground: inBackground
        )
    }

    /// Call with `lock` held.
    private static func startTimer() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        source.schedule(deadline: .now() + refreshInterval, repeating: refreshInterval)
        source.setEventHandler { refreshVitals() }
        timer = source
        source.resume()
    }

    /// Call with `lock` held.
    private static func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private static func load(_ fileURL: URL) -> [String: Record] {
        guard let data = try? Data(contentsOf: fileURL),
              let records = try? JSONDecoder().decode([String: Record].self, from: data) else { return [:] }
        return records
    }

    private static func save(_ records: [String: Record], to fileURL: URL) {
        if records.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
