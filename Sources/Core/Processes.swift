import AppKit
import Darwin

enum ProcessLifetime {
    static func startDate(for app: NSRunningApplication) -> Date? {
        if let launchDate = app.launchDate { return launchDate }

        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(app.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(app.processIdentifier),
              info.pbi_start_tvsec > 0,
              info.pbi_start_tvusec < 1_000_000 else { return nil }

        let timestamp = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        guard timestamp.isFinite else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }
}

struct AppDefinition: Hashable, Codable, Sendable {
    let url: URL
    let bundleID: String
    init(url: URL, bundleID: String) {
        self.url = url.resolvingSymlinksInPath().standardizedFileURL
        self.bundleID = bundleID
    }
    func matches(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == bundleID && app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == url
    }
}
struct InstanceID: Hashable, Sendable {
    let pid: pid_t
    let startDate: Date
}
struct Instance: Identifiable, Sendable {
    let id: InstanceID
    let name: String
    let url: URL?
    let bundleID: String
    var definition: AppDefinition? {
        guard let url, !bundleID.isEmpty else { return nil }
        return AppDefinition(url: url, bundleID: bundleID)
    }
}
@MainActor
final class ProcessMonitor {
    private var tokens: [NSObjectProtocol] = []
    private var timer: Timer?
    private(set) var snapshot: [Instance] = []
    private(set) var activeInstance: InstanceID?
    var changed: (([Instance]) -> Void)?
    init(interval: TimeInterval = 10) {
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                      NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
                      NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                      NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            tokens.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: max(interval, 5), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }
    func refresh() {
        snapshot = NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.activationPolicy == .regular,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let startDate = ProcessLifetime.startDate(for: app) else { return nil }
            return Instance(id: InstanceID(pid: app.processIdentifier, startDate: startDate),
                            name: app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "Application \(app.processIdentifier)",
                            url: app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
                            bundleID: app.bundleIdentifier ?? "")
        }.sorted { $0.id.startDate < $1.id.startDate }
        activeInstance = snapshot.first { $0.id.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier }?.id
        changed?(snapshot)
    }
    func instances(of definition: AppDefinition) -> [Instance] {
        refresh()
        return snapshot.filter { $0.url == definition.url && $0.bundleID == definition.bundleID }
    }
    func running(_ id: InstanceID) -> NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: id.pid),
              !app.isTerminated, ProcessLifetime.startDate(for: app) == id.startDate,
              app.activationPolicy == .regular else { return nil }
        return app
    }
    func activate(_ id: InstanceID) -> Bool {
        guard let app = running(id) else { return false }
        NSApplication.shared.yieldActivation(to: app)
        return app.activate(options: [])
    }
    func terminate(_ id: InstanceID) -> Bool { running(id)?.terminate() ?? false }
    func stop() {
        timer?.invalidate()
        timer = nil
        for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        tokens.removeAll()
    }
}


// A sample uses monotonic elapsed time and CPU time converted from Mach ticks.
// 100% is one logical core; neither RSS nor CPU are attributed to individual windows.
enum ProcessResourceStatus: String, Sendable {
    case running, launching, unavailable
}
struct ProcessResourceSample: Sendable {
    let timestamp: TimeInterval
    let cpuSeconds: Double
    let rssBytes: UInt64
    let uptime: TimeInterval
    let status: ProcessResourceStatus

    var threadCount: Int? = nil

    func cpuPercent(since previous: Self?) -> Double? {
        guard let previous else { return nil }
        let elapsed = timestamp - previous.timestamp
        let consumed = cpuSeconds - previous.cpuSeconds
        guard elapsed > 0, elapsed <= 10, consumed >= 0,
              elapsed.isFinite, consumed.isFinite else { return nil }
        return consumed / elapsed * 100
    }
}
struct ProcessResourceReading: Equatable, Sendable {
    let cpuPercent: Double?
    let rssBytes: UInt64?
    let uptime: TimeInterval?
    let status: ProcessResourceStatus
    var threadCount: Int? = nil
    static let unavailable = Self(cpuPercent: nil, rssBytes: nil, uptime: nil, status: .unavailable)
}
struct ProcessResourceAggregate: Equatable, Sendable {
    let cpuPercent: Double?
    let rssBytes: UInt64?
    let instanceCount: Int

    var threadCount: Int? = nil

    func cpuFraction(logicalCores: Int) -> Double? {
        cpuPercent.map { min(1, max(0, $0 / (100 * Double(max(1, logicalCores))))) }
    }

    func memoryFraction(physicalMemory: UInt64) -> Double? {
        guard physicalMemory > 0 else { return nil }
        let unit = 100.0 * 1024 * 1024
        return rssBytes.map { min(1, log1p(Double($0) / unit) / log1p(Double(physicalMemory) / unit)) }
    }

    static func calculate(ids: [InstanceID], readings: [InstanceID: ProcessResourceReading]) -> Self {
        let unique = Set(ids)
        let values = unique.compactMap { readings[$0] }
        let cpu = values.compactMap(\.cpuPercent)
        let memory = values.compactMap(\.rssBytes)
        let cpuTotal = !unique.isEmpty && cpu.count == unique.count ? cpu.reduce(0, +) : nil
        var rss: UInt64? = !unique.isEmpty && memory.count == unique.count ? 0 : nil
        for bytes in memory {
            if let total = rss {
                let (sum, overflow) = total.addingReportingOverflow(bytes)
                rss = overflow ? nil : sum
            }
        }
        let threads = values.compactMap(\.threadCount)
        return Self(cpuPercent: cpuTotal, rssBytes: rss, instanceCount: unique.count,
                    threadCount: !unique.isEmpty && threads.count == unique.count ? threads.reduce(0, +) : nil)
    }
}

/// All libproc reads are serialized off the UI actor. The lifetime resolver is
/// the same one used by ProcessMonitor and Accessibility.
actor ProcessResourceSampler {
    private var previous: [InstanceID: ProcessResourceSample] = [:]
    private let secondsPerTick: Double

    init() {
        var timebase = mach_timebase_info_data_t()
        if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 {
            secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
        } else { secondsPerTick = 0 }
    }

    func prune(live: Set<InstanceID>) {
        previous = previous.filter { live.contains($0.key) }
    }
    func sample(_ ids: Set<InstanceID>, live: Set<InstanceID>) -> [InstanceID: ProcessResourceReading] {
        prune(live: live)
        var results: [InstanceID: ProcessResourceReading] = [:]
        for id in ids where live.contains(id) {
            guard let value = read(id) else {
                previous[id] = nil; results[id] = .unavailable; continue
            }
            results[id] = ProcessResourceReading(cpuPercent: value.cpuPercent(since: previous[id]),
                rssBytes: value.rssBytes, uptime: value.uptime, status: value.status, threadCount: value.threadCount)
            previous[id] = value
        }
        return results
    }
    private func read(_ id: InstanceID) -> ProcessResourceSample? {
        guard let app = NSRunningApplication(processIdentifier: id.pid), !app.isTerminated,
              ProcessLifetime.startDate(for: app) == id.startDate, secondsPerTick > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(id.pid, PROC_PIDTASKINFO, 0, &info, size) == size,
              let current = NSRunningApplication(processIdentifier: id.pid), !current.isTerminated,
              ProcessLifetime.startDate(for: current) == id.startDate else { return nil }
        let cpuSeconds = (Double(info.pti_total_user) + Double(info.pti_total_system)) * secondsPerTick
        return ProcessResourceSample(timestamp: ProcessInfo.processInfo.systemUptime,
            cpuSeconds: cpuSeconds, rssBytes: info.pti_resident_size,
            uptime: max(0, Date().timeIntervalSince(id.startDate)),
            status: current.isFinishedLaunching ? .running : .launching, threadCount: Int(info.pti_threadnum))
    }
}
