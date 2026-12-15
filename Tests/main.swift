import AppKit
@preconcurrency import ApplicationServices

var failures = 0
@MainActor func check(_ condition: Bool, _ message: String) {
    print("\(condition ? "PASS" : "FAIL") UNIT \(message)")
    if !condition { failures += 1 }
}
let thumbnailInstance = InstanceID(pid: 42, startDate: Date(timeIntervalSince1970: 1))
let thumbnailID = WindowIdentity(instance: thumbnailInstance, axID: UUID(), lifecycle: 1)
let otherThumbnailID = WindowIdentity(instance: thumbnailInstance, axID: UUID(), lifecycle: 2)
let recycledThumbnailID = WindowIdentity(instance: InstanceID(pid: 42, startDate: Date(timeIntervalSince1970: 2)), axID: thumbnailID.axID, lifecycle: 1)
let thumbnailDate = Date(timeIntervalSince1970: 100)
var thumbnailCache = WindowThumbnailCache<String, Int>(byteLimit: 8)
thumbnailCache.store("first", identity: thumbnailID, key: 1, date: thumbnailDate, bytes: 4)
check(thumbnailCache.fresh(thumbnailID, key: 1, now: thumbnailDate.addingTimeInterval(9))?.frame == "first", "fresh thumbnail within TTL")
check(thumbnailCache.fresh(thumbnailID, key: 2, now: thumbnailDate) == nil &&
      thumbnailCache.fresh(thumbnailID, key: 1, now: thumbnailDate.addingTimeInterval(11)) == nil &&
      thumbnailCache.last(thumbnailID)?.frame == "first", "historical frame survives revision changes and freshness expiry")
check(thumbnailCache.last(recycledThumbnailID) == nil && thumbnailCache.last(otherThumbnailID) == nil, "thumbnail never crosses process lifetime or window identity")
thumbnailCache.store("second", identity: thumbnailID, key: 2, date: thumbnailDate.addingTimeInterval(1), bytes: 4)
check(thumbnailCache.bytes == 4 && thumbnailCache.last(thumbnailID)?.frame == "second", "successful capture replaces history without duplicating pixels")
thumbnailCache.store("other", identity: otherThumbnailID, key: 1, date: thumbnailDate.addingTimeInterval(2), bytes: 4)
thumbnailCache.store("new", identity: recycledThumbnailID, key: 1, date: thumbnailDate.addingTimeInterval(3), bytes: 4)
check(thumbnailCache.bytes == 8 && thumbnailCache.last(thumbnailID) == nil, "cache evicts oldest frame at combined budget")
thumbnailCache.reconcile(instance: thumbnailInstance, windows: [])
check(thumbnailCache.last(otherThumbnailID) == nil && thumbnailCache.last(recycledThumbnailID) != nil, "complete inventory purges closed windows only in its instance")
thumbnailCache.purge(live: [])
check(thumbnailCache.bytes == 0, "process exit removes history")
thumbnailCache.store("last", identity: thumbnailID, key: 1, bytes: 4)
thumbnailCache.clear()
check(thumbnailCache.last(thumbnailID) == nil && thumbnailCache.bytes == 0, "permission or settings clear drops history")

let original = InstanceID(pid: 123, startDate: Date(timeIntervalSince1970: 100))
let reused = InstanceID(pid: 123, startDate: Date(timeIntervalSince1970: 200))
check(Set([original, original, reused]).count == 2, "PID reuse produces a different lifetime identity")
let a = AppDefinition(url: URL(fileURLWithPath: "/Applications/A.app"), bundleID: "test.app")
let b = AppDefinition(url: URL(fileURLWithPath: "/Applications/B.app"), bundleID: "test.app")
check(a != b, "same bundle identifier at different paths remains distinct")
let normalized = AppDefinition(url: URL(fileURLWithPath: "/Applications/folder/../A.app"), bundleID: "test.app")
check(a == normalized, "application URL is canonicalized")
let monitor = ProcessMonitor()
check(monitor.running(original) == nil, "nonexistent or recycled process is not actionable")
monitor.stop()

func fixture(_ pid: pid_t, _ time: Double, _ definition: AppDefinition? = a, name: String = "A") -> Instance {
    Instance(id: InstanceID(pid: pid, startDate: Date(timeIntervalSince1970: time)), name: name,
             url: definition?.url, bundleID: definition?.bundleID ?? "")
}
func resolved(_ definition: AppDefinition, id: UUID = UUID()) -> ResolvedPin {
    ResolvedPin(pin: Pin(id: id, application: definition, name: "Pinned"), availability: .available, recoveryNote: nil)
}
let state = TaskbarCoordinator()
let one = fixture(11, 1), two = fixture(12, 2), three = fixture(13, 3)
let elsewhere = fixture(14, 4, b)
let incomplete = fixture(15, 5, nil)
@MainActor func represented(_ state: TaskbarCoordinator) -> [InstanceID] { state.snapshot.buttons.compactMap { $0.instance?.id } }
state.apply([three, one, two, elsewhere, incomplete, one], active: two.id)
check(represented(state) == [one.id, two.id, three.id, elsewhere.id, incomplete.id], "initial snapshot sorts lifetimes, deduplicates and preserves incomplete metadata")
let initialIDs = state.snapshot.buttons.map(\.id)
state.apply([incomplete, elsewhere, two, one, three], active: three.id)
check(state.snapshot.buttons.map(\.id) == initialIDs, "repeated reordered snapshots and focus changes preserve temporary order")
let pinned = resolved(a)
check(state.add(pinned) && !state.add(resolved(a)), "adding a pin rejects duplicate application identity")
check(state.snapshot.buttons.first?.instance?.id == three.id && represented(state).count == 5, "pin takes active matching third process with exactly one button per lifetime")
state.apply([one, two, three, elsewhere, incomplete], active: one.id)
check(state.snapshot.buttons.first?.instance?.id == three.id && state.snapshot.buttons.filter(\.isActive).map { $0.instance?.id } == [one.id], "focus highlights exact process without reassigning pin")
check(state.snapshot.buttons.first?.ordinal == 3 && state.snapshot.buttons.first?.tooltip.contains("3") == true, "instance tooltips have distinct ordinal")
state.apply([one, two, elsewhere], active: two.id)
check(state.snapshot.buttons.first?.instance?.id == one.id && Set(represented(state)).count == 3, "assigned process termination transfers to earliest survivor regardless of focus")
state.apply([two, elsewhere], active: three.id)
check(state.snapshot.buttons.first?.instance?.id == two.id && state.snapshot.activeInstance == nil, "successive termination transfers pin and clears vanished active lifetime")
state.apply([elsewhere], active: nil)
check(state.snapshot.buttons.first?.instance == nil && state.snapshot.buttons.count == 2, "idle pin remains and other path with same bundle ID stays separate")
let reusedOne = fixture(11, 99)
state.apply([reusedOne], active: one.id)
check(represented(state) == [reusedOne.id] && state.instance(for: .instance(one.id)) == nil && state.snapshot.activeInstance == nil, "PID reuse removes stale button action and highlight")
let secondPin = resolved(b)
_ = state.add(secondPin); state.move(secondPin.pin.id, to: 0)
check(state.pins.map { $0.pin.id } == [secondPin.pin.id, pinned.pin.id], "pin order can be changed")
check(!state.relink(secondPin.pin.id, to: resolved(a)), "relink rejects duplicate identity")
let c = AppDefinition(url: URL(fileURLWithPath: "/Applications/C.app"), bundleID: "test.c")
check(state.relink(secondPin.pin.id, to: resolved(c)) && state.pins.first?.pin.id == secondPin.pin.id, "relink retains stable pin identity")
state.remove(pinned.pin.id)
check(state.snapshot.buttons.contains { $0.id == .instance(reusedOne.id) }, "unpin returns live instance to temporary order")

let presentation = TaskbarCoordinator()
presentation.apply([one, two, three], active: two.id)
let stableButton = presentation.snapshot.buttons.first { $0.instance?.id == two.id }!
check(stableButton.ordinal == 2, "initial ordinal is deterministic")
presentation.apply([two, three], active: two.id)
check(presentation.snapshot.buttons.first { $0.instance?.id == two.id }?.ordinal == 2 &&
      presentation.snapshot.buttons.first { $0.instance?.id == three.id }?.ordinal == 3, "termination does not renumber survivors")
check(presentation.renameInstance(two.id, to: " Work "), "rename accepts a live lifetime")
let renamed = presentation.snapshot.buttons.first { $0.instance?.id == two.id }!
check(renamed.id == stableButton.id && renamed.displayTitle(style: .windowTitles, windowTitle: "Document") == "Work",
      "custom name wins over window title without changing button identity")
check(renamed.displayTitle(style: .iconsOnly, windowTitle: nil) == nil, "icons-only stays icon-only")
check(presentation.renameInstance(two.id, to: nil), "reset accepts a live lifetime")
let reset = presentation.snapshot.buttons.first { $0.instance?.id == two.id }!
check(reset.displayTitle(style: .windowTitles, windowTitle: "Document") == "Document" &&
      reset.displayTitle(style: .windowTitles, windowTitle: "") == "A" &&
      reset.displayTitle(style: .instanceNumbers, windowTitle: nil) == "#2", "automatic labels and fallback")
_ = presentation.renameInstance(two.id, to: "Old")
let recycled = fixture(12, 100)
presentation.apply([three, recycled], active: nil)
check(presentation.instanceName(two.id) == nil && presentation.instanceName(recycled.id) == nil &&
      !presentation.renameInstance(two.id, to: "Stale"), "rename cannot leak across PID reuse")

let oldResource = ProcessResourceSample(timestamp: 10, cpuSeconds: 20, rssBytes: 100, uptime: 10, status: .running)
let newResource = ProcessResourceSample(timestamp: 12, cpuSeconds: 23, rssBytes: 200, uptime: 12, status: .running)
check(newResource.cpuPercent(since: oldResource) == 150 && oldResource.cpuPercent(since: nil) == nil,
      "CPU is delta-based and can exceed one logical core")
check(oldResource.cpuPercent(since: newResource) == nil, "invalid elapsed time and counter reset do not produce CPU data")
let readings = [
    one.id: ProcessResourceReading(cpuPercent: 150, rssBytes: 200, uptime: 12, status: .running, threadCount: 7),
    two.id: ProcessResourceReading(cpuPercent: 25, rssBytes: 300, uptime: 12, status: .running, threadCount: 12)
]
let aggregate = ProcessResourceAggregate.calculate(ids: [one.id, one.id, two.id], readings: readings)
check(aggregate.cpuPercent == 175 && aggregate.rssBytes == 500 && aggregate.instanceCount == 2,
      "resource aggregation deduplicates processes represented by several windows")
check(aggregate.threadCount == 19, "threads deduplicate processes represented by multiple windows")
check(aggregate.cpuFraction(logicalCores: 8) == 0.21875, "CPU card uses all logical cores")
check(aggregate.cpuFraction(logicalCores: 1) == 1, "CPU card clamps normalized utilization")
check(aggregate.memoryFraction(physicalMemory: 0) == nil, "missing RAM capacity is unknown")
let partialResources = ProcessResourceAggregate.calculate(ids: [one.id, three.id], readings: readings)
check(partialResources.cpuPercent == nil && partialResources.rssBytes == nil && partialResources.threadCount == nil, "unknown samples are not silently counted as zero")
let sourceArea = CGRect(x: 0, y: 0, width: 1200, height: 800)
let negativeArea = CGRect(x: -1000, y: 20, width: 1000, height: 700)
let movedWindow = WindowArrangement.movedFrame(CGRect(x: 800, y: 400, width: 400, height: 400),
                                                from: sourceArea, to: negativeArea)
check(movedWindow == CGRect(x: -400, y: 320, width: 400, height: 400),
      "move window preserves relative position and size on negative-coordinate display")
check(WindowArrangement.movedFrame(CGRect(x: 0, y: 0, width: 1400, height: 900),
                                   from: sourceArea, to: negativeArea) == negativeArea,
      "move to smaller display clamps oversized windows")
let groupingState = TaskbarCoordinator()
groupingState.apply([one, two, elsewhere], active: two.id)
let originalLayout = groupingState.savedLayout
var groupingSettings = WMacSettings(); groupingSettings.taskbarGrouping = .byApplication
groupingState.configureGrouping(groupingSettings)
let group = groupingState.snapshot.buttons.first { $0.application == a }!
check(group.memberIDs.count == 2 && group.isActive && groupingState.snapshot.buttons.count == 2 &&
      group.instance == nil, "application grouping is a projection with no ambiguous process action")
groupingSettings.setGroupingOverride(.byWindow, for: a)
groupingState.configureGrouping(groupingSettings)
check(groupingState.snapshot.buttons.count == 3, "window grouping falls back to process before enumeration")
let firstWindow = WindowReference(id: UUID(), instance: one.id, title: "First", isMinimized: false, isFocused: true, canMinimize: true)
let secondWindow = WindowReference(id: UUID(), instance: one.id, title: "Second", isMinimized: true, isFocused: false, canMinimize: true)
groupingState.setWindowProjection([one.id: [firstWindow, secondWindow]])
check(groupingState.snapshot.buttons.contains { $0.id == .window(secondWindow.identity) } &&
      groupingState.snapshot.buttons.count == 4, "window projection includes minimized windows and no-window process fallback")
let windowButton = groupingState.snapshot.buttons.first { $0.id == .window(firstWindow.identity) }!
check(windowButton.displayTitle(style: .windowTitles, windowTitle: "Other") == "First", "window button uses its own title")
groupingState.setWindowProjection([:])
check(!ButtonCapture(windowButton).matches(groupingState.snapshot), "vanished window rejects captured actions")
groupingState.configureGrouping(WMacSettings())
check(groupingState.savedLayout == originalLayout && groupingState.snapshot.buttons.count == 3, "grouping preserves saved slots and default process mode")

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wmac-model-\(UUID())")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
let idleState = TaskbarCoordinator()
_ = idleState.add(resolved(a))
idleState.apply([three, one, two], active: three.id)
check(idleState.snapshot.buttons.first?.instance?.id == one.id, "existing idle pin acquires earliest arrival even if later process is active")
let storeURL = directory.appendingPathComponent("pins.json")
var io = PinStorageIO()
io.bundleID = { url in url.path == a.url.path || url.path == b.url.path ? "test.app" : nil }
io.bookmark = { Data($0.path.utf8) }
io.resolve = { data in BookmarkResolution(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), stale: false) }
let store = PinStore(url: storeURL, io: io)
check(try await store.load().pins.isEmpty, "missing persistence file starts empty")
let savedPins = [secondPin.pin, pinned.pin]
try await store.save(savedPins)
let restart = try await PinStore(url: storeURL, io: io).load()
check(restart.pins.map(\.pin) == savedPins, "restart preserves pin identity and reorder without transient process state")
let savedData = try Data(contentsOf: storeURL)
let json = String(decoding: savedData, as: UTF8.self)
check(!json.contains("pid") && !json.contains("launchDate") && !json.contains("window"), "saved schema contains no process/window identities")
var failingIO = io
failingIO.write = { _, _ in throw CocoaError(.fileWriteNoPermission) }
do { try await PinStore(url: storeURL, io: failingIO).save([]); check(false, "atomic write failure is surfaced") }
catch { check(try Data(contentsOf: storeURL) == savedData, "failed atomic persistence preserves prior committed bytes") }
let legacy = """
{"version":1,"pins":[{"path":"/Applications/B.app","bundleID":"test.app","name":"B"},{"path":"/Applications/A.app","bundleID":"test.app","name":"A"}]}
"""
try Data(legacy.utf8).write(to: storeURL)
let migrated = try await store.load()
check(migrated.migrated && migrated.pins.map { $0.pin.application } == [b, a], "version 1 migration preserves application order")
let migratedAgain = try await store.load()
check(!migratedAgain.migrated && migratedAgain.pins.map(\.pin) == migrated.pins.map(\.pin), "migration commits stable UUIDs and is idempotent")
try Data(legacy.utf8).write(to: storeURL)
do { _ = try await PinStore(url: storeURL, io: failingIO).load(); check(false, "failed migration surfaced") }
catch { check(try Data(contentsOf: storeURL) == Data(legacy.utf8), "failed migration preserves original schema for recovery") }
for invalid in ["broken", "{\"version\":99,\"pins\":[]}", "{\"version\":2,\"pins\":[{}]}"] {
    try Data(invalid.utf8).write(to: storeURL)
    do { _ = try await store.load(); check(false, "bad state must be rejected") }
    catch { check(try Data(contentsOf: storeURL) == Data(invalid.utf8), "corrupt or unsupported state remains intact for explicit recovery") }
}
var recoveryIO = io
recoveryIO.resolve = { _ in BookmarkResolution(url: b.url, stale: true) }
let bookmarked = Pin(application: a, name: "Moved", bookmark: Data([1]))
try await store.save([bookmarked])
let recovered = try await PinStore(url: storeURL, io: recoveryIO).load()
check(recovered.pins.first?.pin.application == b && recovered.pins.first?.recoveryNote != nil && recovered.pins.first?.pin.bookmark == Data(b.url.path.utf8), "stale moved bookmark recovers exact identity and refreshes data")
var invalidBookmarkIO = io
invalidBookmarkIO.resolve = { _ in throw CocoaError(.fileReadCorruptFile) }
let missingPin = Pin(application: c, name: "Missing", bookmark: Data([0]))
try await store.save([missingPin])
let missing = try await PinStore(url: storeURL, io: invalidBookmarkIO).load()
check(missing.pins.first?.availability == .missing && missing.pins.first?.pin.id == missingPin.id && missing.pins.first?.recoveryNote != nil, "invalid bookmark retains recoverable missing application pin")
let missingState = TaskbarCoordinator(); missingState.restore(missing.pins)
check(missingState.snapshot.buttons.first?.availability == .missing, "missing application state reaches immutable button snapshot")
try await store.save([bookmarked])
let fallback = try await PinStore(url: storeURL, io: invalidBookmarkIO).load()
check(fallback.pins.first?.availability == .available && fallback.pins.first?.pin.application == a, "invalid bookmark falls back safely to valid original path")
let distinctPins = TaskbarCoordinator()
_ = distinctPins.add(resolved(a)); _ = distinctPins.add(resolved(b))
distinctPins.apply([one, elsewhere], active: nil)
check(represented(distinctPins) == [one.id, elsewhere.id] && distinctPins.snapshot.buttons.count == 2, "pins at different paths never merge despite equal bundle identifiers")
let duplicatePin = resolved(a).pin
do { try await store.save([duplicatePin, duplicatePin]); check(false, "duplicate persistent pin must be rejected") }
catch { check(true, "duplicate persistent identities are rejected before writing") }
var mismatchIO = recoveryIO
mismatchIO.bundleID = { url in url == a.url ? "test.app" : "different.app" }
try await store.save([bookmarked])
let mismatch = try await PinStore(url: storeURL, io: mismatchIO).load()
check(mismatch.pins.first?.pin.application == a && mismatch.pins.first?.availability == .available, "bookmark pointing to different bundle identity cannot hijack pin")
// Controlled AX boundary. No remote AX call or permission mutation occurs here.
final class WindowUpdateCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    func increment() { lock.withLock { total += 1 } }
    var value: Int { lock.withLock { total } }
}
final class ControlledAX: @unchecked Sendable {
    let lock = NSLock()
    let first = AXUIElementCreateApplication(900001)
    let second = AXUIElementCreateApplication(900002)
    var allowed = true
    var alive = true
    var activation = true
    var foreground = true
    var delayedReads = 0
    var pendingValues: [AXWindowValue]?
    var values: [AXWindowValue] = []
    var reportOverride: AXEnumerationDiagnostics?
    var actions: [WindowAction] = []
    var actionError: String?
    var ignoredActions = 0
    var readError: String?
    var reads = 0
    var activationRequests = 0
    var arrangementWrites: [CGRect] = []
    var ignoredArrangementWrites = 0
    var allCallsOffMain = true
    func edit(_ body: (ControlledAX) -> Void) { lock.lock(); defer { lock.unlock() }; body(self) }
    func boundary() -> AccessibilityBoundary {
        var boundary = AccessibilityBoundary()
        boundary.observesWindows = false
        boundary.trusted = { self.lock.withLock { self.allowed } }
        boundary.live = { _ in self.lock.withLock { self.alive } }
        boundary.read = { _ in self.lock.withLock {
            self.reads += 1; self.allCallsOffMain = self.allCallsOffMain && !Thread.isMainThread
            if let error = self.readError {
                let report = AXEnumerationDiagnostics(status: .unavailable, listedElements: nil,
                                                      inspectedElements: 0, confirmedElements: 0, skippedElements: 0,
                                                      issues: [], failureReason: error,
                                                      failedAttribute: "kAXWindowsAttribute", axError: nil)
                return .failure(AXFailure(message: error, diagnostics: report))
            }
            if let pending = self.pendingValues {
                if self.delayedReads == 0 { self.values = pending; self.pendingValues = nil }
                else { self.delayedReads -= 1 }
            }
            let status: AXEnumerationStatus = self.values.isEmpty ? .empty : .complete
            let diagnostics = self.reportOverride ?? AXEnumerationDiagnostics(status: status,
                                                                               listedElements: self.values.count,
                                                                               inspectedElements: self.values.count,
                                                                               confirmedElements: self.values.count,
                                                                               skippedElements: 0, issues: [],
                                                                               failureReason: nil, failedAttribute: nil,
                                                                               axError: nil)
            return .success(AXWindowRead(windows: self.values, diagnostics: diagnostics))
        } }
        boundary.perform = { _, element, action in self.lock.withLock {
            self.allCallsOffMain = self.allCallsOffMain && !Thread.isMainThread
            self.actions.append(action)
            if let error = self.actionError { return error }
            if self.ignoredActions > 0 { self.ignoredActions -= 1; return nil }
            let updated = self.values.map { value in
                let target = CFEqual(value.element, element)
                return AXWindowValue(element: value.element, title: value.title,
                                     minimized: target ? action == .minimize : value.minimized,
                                     focused: target && action == .restore, canMinimize: value.canMinimize,
                                     frame: value.frame, role: value.role, subrole: value.subrole, canClose: value.canClose)
            }
            if self.delayedReads > 0 { self.pendingValues = updated }
            else { self.values = updated }
            return nil
        } }
        boundary.displayActive = { _ in true }
        boundary.writeArrangement = { element, _, target, valid in
            guard valid() else { return false }
            return self.lock.withLock {
                self.allCallsOffMain = self.allCallsOffMain && !Thread.isMainThread
                self.arrangementWrites.append(target)
                if self.ignoredArrangementWrites > 0 { self.ignoredArrangementWrites -= 1; return true }
                self.values = self.values.map { value in
                    var updated = value
                    if CFEqual(value.element, element) { updated.frame = target }
                    return updated
                }
                return true
            }
        }
        boundary.activate = { _ in self.lock.withLock { self.activationRequests += 1; return self.alive && self.activation } }
        boundary.isForeground = { _ in self.lock.withLock { self.alive && self.activation && self.foreground } }
        return boundary
    }
}
let arrangementAX = ControlledAX()
let arrangementInstance = fixture(900001, 1).id
let arrangementArea = CGRect(x: 0, y: 0, width: 1600, height: 900)
let arrangementHalf = CGRect(x: 800, y: 0, width: 800, height: 900)
let arrangementDisplay = WindowReservationDisplay(id: 1, frame: arrangementArea, visible: arrangementArea,
                                                 available: arrangementArea, appKitAvailable: arrangementArea)
arrangementAX.edit {
    $0.values = [
        AXWindowValue(element: $0.first, title: "Same", minimized: true, focused: false, canMinimize: true,
                      frame: arrangementHalf, role: kAXWindowRole as String),
        AXWindowValue(element: $0.second, title: "Same", minimized: false, focused: true, canMinimize: true,
                      frame: arrangementHalf, role: kAXWindowRole as String)
    ]
    $0.ignoredArrangementWrites = 1
}
let arrangementService = AccessibilityService(boundary: arrangementAX.boundary())
if case .windows(let windows, _) = await arrangementService.windows(for: arrangementInstance) {
    let maximized = await arrangementService.arrangeSelected(windows[0], operation: .maximize, displays: { [arrangementDisplay] })
    check(maximized.outcome == .arranged && arrangementAX.lock.withLock {
        !arrangementAX.values[0].minimized && arrangementAX.values[0].focused &&
            arrangementAX.values[0].frame == arrangementArea && arrangementAX.values[1].frame == arrangementHalf &&
            arrangementAX.arrangementWrites == [arrangementArea, arrangementArea] && arrangementAX.activationRequests == 1
    }, "minimized exact window is restored, activated and maximized after one ineffective AX write")
    let ordinary = await arrangementService.arrangeSelected(windows[1], operation: .left, displays: { [arrangementDisplay] })
    check(ordinary.outcome == .arranged && arrangementAX.lock.withLock {
        arrangementAX.values[1].focused && arrangementAX.values[1].frame == CGRect(x: 0, y: 0, width: 800, height: 900) &&
            arrangementAX.values[0].frame == arrangementArea && arrangementAX.activationRequests == 2
    }, "ordinary background window is activated and arranged without moving its sibling")
    arrangementAX.edit { $0.ignoredArrangementWrites = 2 }
    let ineffective = await arrangementService.arrangeSelected(windows[1], operation: .maximize, displays: { [arrangementDisplay] })
    check(ineffective.outcome == .unavailable && arrangementAX.lock.withLock { arrangementAX.arrangementWrites.count == 5 },
          "two ineffective writes never report successful placement or retry indefinitely")
    arrangementAX.edit { $0.values.removeFirst() }
    let vanished = await arrangementService.arrangeSelected(windows[0], operation: .maximize, displays: { [arrangementDisplay] })
    check(vanished.outcome == .unavailable && arrangementAX.lock.withLock { arrangementAX.arrangementWrites.count == 5 },
          "vanished exact window is never replaced by its sibling")
} else { check(false, "arrangement fixture enumerates") }
let controlled = ControlledAX()
let confirmedUnknownSubrole = AXWindowElementFacts(index: 3, element: controlled.first,
                                                  role: kAXWindowRole as String, roleError: 0,
                                                  subrole: nil, subroleError: -25212,
                                                  title: "Folder", titleError: 0, minimized: false, minimizedError: 0,
                                                  frame: CGRect(x: 20, y: 30, width: 640, height: 480),
                                                  positionError: 0, sizeError: 0, canMinimize: true, canMinimizeError: 0)
switch AccessibilityBoundary.classify(confirmedUnknownSubrole, focused: false) {
case .included(let window, let issue):
    check(window.role == (kAXWindowRole as String) && window.subrole == nil &&
          issue?.included == true && issue?.failures.contains(where: { $0.attribute == "kAXSubroleAttribute" && $0.code == -25212 }) == true,
          "subrole -25212 is recoverable only when independent public window attributes confirm it")
case .excluded:
    check(false, "publicly confirmed AX window can survive a local subrole failure")
}
let unconfirmedUnknownSubrole = AXWindowElementFacts(index: 4, element: controlled.second,
                                                     role: kAXWindowRole as String, roleError: 0,
                                                     subrole: nil, subroleError: -25212,
                                                     title: nil, titleError: -25212, minimized: false, minimizedError: 0,
                                                     frame: nil, positionError: -25212, sizeError: -25212,
                                                     canMinimize: false, canMinimizeError: 0)
if case .excluded(let issue) = AccessibilityBoundary.classify(unconfirmedUnknownSubrole, focused: false) {
    check(!issue.included && issue.reason == "windowSubroleUnavailableWithoutConfirmation",
          "AX subrole failure without independent public signs is excluded")
} else { check(false, "unconfirmed AX element is never promoted to a manageable window") }
let unsupportedSubrole = AXWindowElementFacts(index: 5, element: controlled.second,
                                              role: kAXWindowRole as String, roleError: 0,
                                              subrole: "AXPopover", subroleError: 0,
                                              title: "Popover", titleError: 0, minimized: false, minimizedError: 0,
                                              frame: CGRect(x: 0, y: 0, width: 100, height: 80),
                                              positionError: 0, sizeError: 0, canMinimize: true, canMinimizeError: 0)
if case .excluded(let issue) = AccessibilityBoundary.classify(unsupportedSubrole, focused: false) {
    check(issue.reason == "unsupportedSubrole" && issue.affectsCompleteness,
          "an unsupported subrole on an AXWindow stays out and withholds thumbnail confirmation")
} else { check(false, "unsupported AX subrole is not manageable") }
let finderNonWindow = AXWindowElementFacts(index: 6, element: controlled.second,
                                          role: "AXScrollArea", roleError: 0,
                                          subrole: nil, subroleError: -25212,
                                          title: nil, titleError: -25212, minimized: false, minimizedError: 0,
                                          frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                                          positionError: 0, sizeError: 0, canMinimize: false, canMinimizeError: 0)
if case .excluded(let issue) = AccessibilityBoundary.classify(finderNonWindow, focused: false) {
    check(issue.reason == "unsupportedRole" && !issue.affectsCompleteness &&
          issue.failures.contains(where: { $0.attribute == "kAXSubroleAttribute" && $0.code == -25212 }),
          "a readable non-window role with transient subrole failure is excluded without discarding confirmed windows")
} else { check(false, "AXScrollArea is never promoted to a manageable window") }
controlled.edit { value in
    value.values = [AXWindowValue(element: value.first, title: "Same title", minimized: false, focused: false, canMinimize: true),
                    AXWindowValue(element: value.second, title: "Same title", minimized: false, focused: true, canMinimize: true)]
}
let windowService = AccessibilityService(boundary: controlled.boundary())
let windowInstance = fixture(900001, 1).id
if case .windows(let initial, let initialDiagnostics) = await windowService.windows(for: windowInstance) {
    check(initial.count == 2 && initial[0].id != initial[1].id, "equal titles retain distinct actual AX identities")
    check(initialDiagnostics.status == .complete, "successful non-empty AX snapshot is reported complete")
    if case .windows(let repeated, _) = await windowService.windows(for: windowInstance) {
        check(initial.map(\.id) == repeated.map(\.id), "reconciliation preserves window UUIDs by AX equality")
        check(initial.map(\.identity) == repeated.map(\.identity) &&
              initial.map(\.stateRevision) == repeated.map(\.stateRevision),
              "unchanged observations preserve both lifecycle and revision")
    }
    let eventCounter = WindowUpdateCounter()
    let listener = await windowService.listen(windowInstance) { eventCounter.increment() }
    controlled.edit { $0.readError = "Controlled timeout" }
    let unavailableSnapshot = await windowService.windows(for: windowInstance)
    if case .unavailable = unavailableSnapshot { check(true, "transient AX read has explicit unknown status") }
    else { check(false, "transient AX read must not be reported as zero windows") }
    let timedOut = await windowService.switchTo(windowInstance)
    check(timedOut.outcome == .activatedOnly && timedOut.message.contains("Controlled timeout"), "transient read failure reports process fallback with its reason")
    check(eventCounter.value == 1, "transient AX unavailability emits one change event, not an empty window list")
    controlled.edit { $0.readError = nil }
    if case .windows(let recovered, _) = await windowService.windows(for: windowInstance) {
        check(recovered.map(\.id) == initial.map(\.id), "transient unreadability does not fabricate closure or change known AX identities")
        check(eventCounter.value == 2, "AX recovery notifies subscribers without changing semantic window IDs")
    } else { check(false, "controlled timeout recovery") }
    let minimizeResult = await windowService.switchTo(windowInstance, minimizeIfActive: true, isActive: true)
    check(minimizeResult.outcome == .minimized, "toggle minimizes focused window")
    let toggleRestore = await windowService.switchTo(windowInstance, minimizeIfActive: true, isActive: true)
    check(toggleRestore.outcome == .restored && controlled.lock.withLock { controlled.values[1].focused && !controlled.values[1].minimized }, "next toggle restores the same AX identity")
    // An acknowledged but ineffective action must be retried, not reported restored.
    controlled.edit {
        $0.values = $0.values.map { value in
            AXWindowValue(element: value.element, title: value.title, minimized: true,
                          focused: false, canMinimize: value.canMinimize)
        }
        $0.ignoredActions = 1
    }
    let beforeRetry = controlled.lock.withLock { controlled.actions.count }
    let recoveredRestore = await windowService.switchTo(windowInstance)
    check(recoveredRestore.outcome == .restored && controlled.lock.withLock { controlled.actions.count == beforeRetry + 2 },
          "an acknowledged but ineffective restore is retried and verified")
    controlled.edit {
        $0.values = $0.values.map { value in
            AXWindowValue(element: value.element, title: value.title, minimized: true,
                          focused: false, canMinimize: value.canMinimize)
        }
        $0.ignoredActions = 2
    }
    let unconfirmedRestore = await windowService.switchTo(windowInstance)
    check(unconfirmedRestore.outcome == .activatedOnly, "two ineffective restore requests never report restored")
    controlled.edit { $0.delayedReads = 2 }
    let beforeDelayed = controlled.lock.withLock { controlled.actions.count }
    let delayedRestore = await windowService.switchTo(windowInstance)
    check(delayedRestore.outcome == .restored && controlled.lock.withLock { controlled.actions.count == beforeDelayed + 1 },
          "delayed AX state is observed without repeating a successful request")
    controlled.edit { $0.foreground = false }
    let notForeground = await windowService.switchTo(windowInstance)
    check(notForeground.outcome == .activatedOnly && notForeground.activationAccepted,
          "accepted activation without foreground confirmation is not restored")
    controlled.edit { $0.foreground = true; $0.actionError = "AXMain unsupported" }
    let partialSuccess = await windowService.switchTo(windowInstance)
    check(partialSuccess.outcome == .restored, "observed exact foreground window wins over a partial AX error")
    controlled.edit { $0.actionError = nil }
    _ = await windowService.select(initial[1])
    _ = await windowService.switchTo(windowInstance, minimizeIfActive: true, isActive: true)
    // User restores the previously minimized window and focuses another.
    controlled.edit {
        $0.values = $0.values.enumerated().map { index, value in
            AXWindowValue(element: value.element, title: value.title, minimized: false,
                          focused: index == 0, canMinimize: value.canMinimize)
        }
    }
    let externalToggle = await windowService.switchTo(windowInstance, minimizeIfActive: true, isActive: true)
    check(externalToggle.outcome == .minimized && controlled.lock.withLock { controlled.values[0].minimized && !controlled.values[1].minimized },
          "manual restoration clears toggle history and respects newly focused window")
    _ = await windowService.select(initial[0])
    let lastActive = await windowService.switchTo(windowInstance)
    check(lastActive.outcome == .restored && controlled.lock.withLock { controlled.values[0].focused }, "selection updates ordinary-switch last-active choice")
    controlled.edit { $0.values.removeFirst() }
    let vanished = await windowService.select(initial[0])
    check(vanished.outcome == .unavailable && !vanished.activationAccepted, "vanished explicitly selected window never activates an arbitrary app window")
    controlled.edit { $0.values.insert(AXWindowValue(element: $0.first, title: "Same title", minimized: false, focused: false, canMinimize: true), at: 0) }
    if case .windows(let recreated, _) = await windowService.windows(for: windowInstance) {
        check(recreated[0].identity != initial[0].identity && recreated[0].lifecycle > initial[0].lifecycle,
              "recreated identical AX window receives a new lifecycle identity")
    } else { check(false, "recreated window must be observable") }
    controlled.edit { $0.actionError = "Controlled AX action failure" }
    let failed = await windowService.switchTo(windowInstance)
    check(failed.outcome == .activatedOnly && failed.message.contains("Controlled AX action failure"), "AX failures are explanatory process fallbacks rather than success")
    controlled.edit { $0.actionError = nil; $0.values = [AXWindowValue(element: $0.second, title: "Renamed", minimized: false, focused: true, canMinimize: false)] }
    let unmanageable = await windowService.switchTo(windowInstance, minimizeIfActive: true, isActive: true)
    check(unmanageable.outcome == .activatedOnly, "unmanageable focused window does not minimize entire application")
    controlled.edit { $0.allowed = false }
    let beforeReads = controlled.lock.withLock { controlled.reads }
    let noAccess = await windowService.switchTo(windowInstance)
    check(noAccess.outcome == .activatedOnly && noAccess.activationAccepted && controlled.lock.withLock { controlled.reads == beforeReads }, "controlled unavailable permission skips AX and retains process activation")
    controlled.edit { $0.allowed = true }
    var afterPermissionIdentity: WindowIdentity?
    if case .windows(let afterPermissionReturn, _) = await windowService.windows(for: windowInstance) {
        afterPermissionIdentity = afterPermissionReturn.first?.identity
        check(afterPermissionReturn.first?.identity == initial[1].identity,
              "temporary Accessibility permission loss preserves the known semantic window")
    } else { check(false, "Accessibility permission recovery must resume enumeration") }

    let partialIssue = AXElementDiagnostic(index: 0, included: false, affectsCompleteness: true,
                                           reason: "windowSubroleUnavailableWithoutConfirmation",
                                           role: kAXWindowRole as String, subrole: nil, titleReadable: false,
                                           minimized: nil, positionReadable: false, sizeReadable: false,
                                           canMinimize: nil,
                                           failures: [AXAttributeFailure(attribute: "kAXSubroleAttribute", code: -25212)])
    let partialReport = AXEnumerationDiagnostics(status: .partial, listedElements: 2, inspectedElements: 2,
                                                 confirmedElements: 1, skippedElements: 1, issues: [partialIssue],
                                                 failureReason: nil, failedAttribute: nil, axError: nil)
    controlled.edit {
        $0.values = [AXWindowValue(element: $0.second, title: "Renamed", minimized: false,
                                    focused: true, canMinimize: false)]
        $0.reportOverride = partialReport
    }
    if case .windows(let partial, let diagnostics) = await windowService.windows(for: windowInstance) {
        check(partial.count == 1 && partial[0].identity == afterPermissionIdentity &&
              diagnostics.status == .partial && diagnostics.confirmedElements == 1 && diagnostics.skippedElements == 1,
              "partial AX failure preserves only freshly confirmed windows and reports skipped element")
    } else { check(false, "partial AX snapshot remains available") }
    let activationsBeforeSkippedSelection = controlled.lock.withLock { controlled.activationRequests }
    let skippedSelection = await windowService.select(initial[0])
    check(skippedSelection.outcome == .unavailable && !skippedSelection.activationAccepted &&
          controlled.lock.withLock { controlled.activationRequests == activationsBeforeSkippedSelection },
          "a skipped AX element cannot be selected or fall back to process activation")
    controlled.edit {
        $0.values = []
        $0.reportOverride = AXEnumerationDiagnostics(status: .partial, listedElements: 1, inspectedElements: 1,
            confirmedElements: 0, skippedElements: 1, issues: [partialIssue],
            failureReason: nil, failedAttribute: nil, axError: nil)
    }
    // Use a separate service so the intentionally missing window does not
    // invalidate the identity used by the remaining lifecycle tests.
    let partialService = AccessibilityService(boundary: controlled.boundary())
    let partialEmpty = await partialService.switchTo(windowInstance)
    check(partialEmpty.outcome == .activatedOnly, "empty partial enumeration never requests reopening")
    controlled.edit {
        $0.values = [AXWindowValue(element: $0.second, title: "Renamed", minimized: false, focused: true, canMinimize: false)]
        $0.reportOverride = nil; $0.readError = "Controlled root enumeration failure"
    }
    if case .unavailable(let message, let diagnostics) = await windowService.windows(for: windowInstance) {
        check(message.contains("Controlled root enumeration failure") && diagnostics?.status == .unavailable,
              "root AX enumeration failure remains unavailable rather than an empty window list")
    } else { check(false, "root enumeration failure is not reported as a window list") }
    controlled.edit { $0.readError = nil }
    if case .windows(let recovered, let diagnostics) = await windowService.windows(for: windowInstance) {
        check(diagnostics.status == .complete && recovered.count == 1 && recovered[0].identity == afterPermissionIdentity,
              "a complete AX read recovers the retained confirmed window identity")
    } else { check(false, "complete enumeration recovers after total failure") }

    controlled.edit { $0.alive = false }
    let terminated = await windowService.select(initial[1])
    check(terminated.outcome == .unavailable && !terminated.activationAccepted, "terminated lifetime rejects both AX and process actions")
    controlled.edit { $0.alive = true; $0.activation = false }
    let rejected = await windowService.switchTo(windowInstance)
    check(rejected.outcome == .unavailable && !rejected.activationAccepted, "activation rejection is observable even after AX action")
    await windowService.stopListening(windowInstance, token: listener)
    check(controlled.lock.withLock { controlled.allCallsOffMain }, "all controlled enumeration/action calls execute off the main thread")
} else { check(false, "controlled window snapshot must be available") }

let emptyAX = ControlledAX()
let emptyInstance = fixture(900099, 1).id
if case .windows(let empty, let diagnostics) = await AccessibilityService(boundary: emptyAX.boundary()).windows(for: emptyInstance) {
    check(empty.isEmpty && diagnostics.status == .empty, "zero AX elements are distinguished from partial and unavailable enumeration")
} else { check(false, "empty AX snapshot remains an available result") }
let previewOne = WindowReference(id: UUID(), instance: windowInstance, title: "Same", isMinimized: false, isFocused: true, canMinimize: true,
                                 frame: CGRect(x: -1100, y: 50, width: 700, height: 420))
let previewTwo = WindowReference(id: UUID(), instance: windowInstance, title: "Same", isMinimized: false, isFocused: false, canMinimize: true,
                                 frame: CGRect(x: 100, y: 50, width: 700, height: 420))
let graphics = [GraphicalWindow(id: 42, title: "Same", frame: previewOne.frame!),
                GraphicalWindow(id: 43, title: "Same", frame: previewTwo.frame!)]
let matches = WindowMatcher.match([previewOne, previewTwo], to: graphics)
check(matches[previewOne.id] == .matched(42) && matches[previewTwo.id] == .matched(43),
      "same-title AX windows match only when public geometry makes identities unique, including negative coordinates")
let collision = WindowMatcher.match([previewOne, previewTwo], to: [GraphicalWindow(id: 42, title: "Same", frame: previewOne.frame!)])
check(collision[previewTwo.id] == .unmatched, "unmatched AX window never borrows another screenshot")
let duplicate = WindowMatcher.match([previewOne, previewOne], to: [graphics[0], graphics[1]])
check(duplicate[previewOne.id] == .matched(42), "repeated identical AX reference retains a stable match")
let ambiguous = WindowMatcher.match([previewOne], to: [graphics[0], GraphicalWindow(id: 45, title: "Same", frame: previewOne.frame!)])
check(ambiguous[previewOne.id] == .ambiguous, "ambiguous graphical candidates never select a thumbnail")
let identicalAX = WindowReference(id: UUID(), instance: windowInstance, title: "Same", isMinimized: false,
                                  isFocused: false, canMinimize: true, frame: previewOne.frame)
let conflict = WindowMatcher.resolve([previewOne, identicalAX], to: [graphics[0]])
check(conflict[previewOne.id]?.status == .ambiguous &&
      conflict[identicalAX.id]?.reason == .sharedGraphicsCandidate,
      "two AX identities cannot claim the same graphics ID")
let sameFrame = WindowMatcher.resolve([previewOne], to: [graphics[0],
    GraphicalWindow(id: 45, title: "Same", frame: previewOne.frame!)])
check(sameFrame[previewOne.id]?.reason == .multipleGraphicsCandidates,
      "equal title and frame are explicitly ambiguous")
let resolved = WindowMatcher.resolve([previewOne, previewTwo], to: graphics)
check(resolved[previewOne.id]?.reason == .uniqueTitleAndGeometry &&
      resolved[previewOne.id]?.identity == previewOne.identity &&
      resolved[previewOne.id]?.observedRevision == previewOne.stateRevision,
      "resolutions retain structured reasons and AX state identity")
check(WindowMatcher.resolve([previewOne], to: graphics, sourcesAvailable: false)[previewOne.id]?.status == .unavailable,
      "missing source data differs from a missing graphical candidate")
let foreign = GraphicalWindow(id: 99, title: "Same", frame: previewOne.frame!, processID: windowInstance.pid + 1)
check(WindowMatcher.match([previewOne], to: [foreign])[previewOne.id] == .unmatched,
      "graphical windows from another PID cannot be used")
let edgeFrame = CGRect(x: 350, y: 120, width: 900, height: 650)
let edgeAX = WindowReference(id: UUID(), instance: windowInstance, title: "Release notes — Microsoft Edge",
                             isMinimized: false, isFocused: true, canMinimize: true, frame: edgeFrame)
let edgeSC = GraphicalWindow(id: 142, title: "Release notes", frame: edgeFrame, processID: windowInstance.pid)
let edgeResolution = WindowMatcher.resolve([edgeAX], to: [edgeSC])[edgeAX.id]
check(edgeResolution?.status == .confirmedGraphicsMatch(142) &&
      edgeResolution?.reason == .uniqueTitlePrefixAndGeometry,
      "raw UTF-16 title prefix handles a browser-added title suffix")
let longAX = WindowReference(id: UUID(), instance: windowInstance,
                             title: String(repeating: "A", count: 40) + " page title " + String(repeating: "Z", count: 50),
                             isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
let truncatedSC = GraphicalWindow(id: 143, title: String(repeating: "A", count: 24) + "…" + String(repeating: "Z", count: 20),
                                  frame: edgeFrame, processID: windowInstance.pid)
check(WindowMatcher.resolve([longAX], to: [truncatedSC])[longAX.id]?.reason == .uniqueGeometry,
      "a uniquely exact frame handles a title truncated in the middle")
let missingTitle = WindowReference(id: UUID(), instance: windowInstance, title: "",
                                   isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
check(WindowMatcher.resolve([missingTitle], to: [truncatedSC])[missingTitle.id]?.reason == .uniqueGeometry,
      "a missing AX title can use globally unique exact geometry")
let nearFrame = CGRect(x: edgeFrame.minX + 1, y: edgeFrame.minY, width: edgeFrame.width, height: edgeFrame.height)
let nearImage = GraphicalWindow(id: 144, title: edgeAX.title, frame: nearFrame, processID: windowInstance.pid)
check(WindowMatcher.resolve([edgeAX], to: [nearImage])[edgeAX.id]?.reason == .geometryMismatch,
      "near geometry inside former tolerances is not treated as an exact identity")
let collocatedAXA = WindowReference(id: UUID(), instance: windowInstance, title: "Identical",
                                    isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
let collocatedAXB = WindowReference(id: UUID(), instance: windowInstance, title: "Identical",
                                    isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
let collocatedImages = [GraphicalWindow(id: 145, title: "Identical", frame: edgeFrame),
                        GraphicalWindow(id: 146, title: "Identical", frame: edgeFrame)]
let collocatedResults = WindowMatcher.resolve([collocatedAXA, collocatedAXB], to: collocatedImages)
check(collocatedResults[collocatedAXA.id]?.status == .ambiguous &&
      collocatedResults[collocatedAXB.id]?.status == .ambiguous,
      "identical titles and geometry remain ambiguous across multiple windows")
let composed = "é"
let decomposed = "e\u{301}"
let unicodeAX = WindowReference(id: UUID(), instance: windowInstance, title: composed,
                                isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
let unicodeResolution = WindowMatcher.resolve([unicodeAX], to: [
    GraphicalWindow(id: 147, title: decomposed, frame: edgeFrame),
    GraphicalWindow(id: 148, title: "Other", frame: edgeFrame)
])[unicodeAX.id]
check(unicodeResolution?.status == .ambiguous,
      "canonical Unicode equivalence is not silently normalized into a title match")
let duplicateIDResolution = WindowMatcher.resolve([edgeAX], to: [
    GraphicalWindow(id: 150, title: edgeAX.title, frame: edgeFrame),
    GraphicalWindow(id: 150, title: edgeAX.title, frame: edgeFrame)
])[edgeAX.id]
check(duplicateIDResolution?.status == .ambiguous && duplicateIDResolution?.reason == .duplicateGraphicsID,
      "duplicate public graphics IDs are withheld instead of being selected arbitrarily")

var matchHistory = WindowMatchHistory()
let historyImage = GraphicalWindow(id: 149, title: "Initial", frame: edgeFrame, processID: windowInstance.pid)
let historyInitial = matchHistory.resolve(instance: windowInstance, windows: [edgeAX], to: [historyImage], inventoryComplete: true)
check(historyInitial[edgeAX.id]?.status == .confirmedGraphicsMatch(149),
      "a complete inventory records an initially confirmed public graphics ID")
let unavailableHistory = matchHistory.resolve(instance: windowInstance, windows: [edgeAX], to: [], inventoryComplete: false)
check(unavailableHistory[edgeAX.id]?.status == .unavailable,
      "an incomplete inventory is reported unavailable without pruning matching history")
let changedIdentityState = WindowReference(id: edgeAX.id, instance: edgeAX.instance, title: "Completely changed",
                                           isMinimized: false, isFocused: false, canMinimize: true,
                                           frame: CGRect(x: 370, y: 135, width: 920, height: 680),
                                           lifecycle: edgeAX.lifecycle, stateRevision: edgeAX.stateRevision + 1)
let changedGraphicsState = GraphicalWindow(id: 149, title: "A third value", frame: changedIdentityState.frame!, processID: windowInstance.pid)
let retainedResolution = matchHistory.resolve(instance: windowInstance, windows: [changedIdentityState],
                                              to: [changedGraphicsState], inventoryComplete: true)[changedIdentityState.id]
check(retainedResolution?.status == .confirmedGraphicsMatch(149) &&
      retainedResolution?.reason == .retainedAssociation,
      "confirmed identity survives title and geometry changes while its public ID remains present")
_ = matchHistory.resolve(instance: windowInstance, windows: [], to: [], inventoryComplete: true)
let recreatedResolution = matchHistory.resolve(instance: windowInstance, windows: [changedIdentityState],
                                               to: [changedGraphicsState], inventoryComplete: true)[changedIdentityState.id]
check(recreatedResolution?.reason == .uniqueGeometry,
      "a complete snapshot that removes an AX window prunes its retained association")
var newLifetimeHistory = WindowMatchHistory()
let reusedProcessLifetime = InstanceID(pid: windowInstance.pid, startDate: windowInstance.startDate.addingTimeInterval(60))
let newLifetimeWindow = WindowReference(id: edgeAX.id, instance: reusedProcessLifetime, title: "Renamed window",
                                        isMinimized: false, isFocused: false, canMinimize: true, frame: edgeFrame)
let newLifetimeImage = GraphicalWindow(id: 149, title: "Different source title", frame: edgeFrame,
                                       processID: reusedProcessLifetime.pid)
let newLifetimeResolution = newLifetimeHistory.resolve(instance: reusedProcessLifetime, windows: [newLifetimeWindow],
                                                       to: [newLifetimeImage], inventoryComplete: true)[newLifetimeWindow.id]
check(newLifetimeResolution?.reason == .uniqueGeometry,
      "a process lifetime starts with fresh matching history even when its PID is reused")
let changedTitle = WindowReference(id: previewOne.id, instance: previewOne.instance, title: "Renamed",
                                   isMinimized: false, isFocused: true, canMinimize: true,
                                   frame: previewOne.frame, lifecycle: 7, stateRevision: 2)
let changedFrame = WindowReference(id: previewOne.id, instance: previewOne.instance, title: "Same",
                                   isMinimized: false, isFocused: true, canMinimize: true,
                                   frame: CGRect(x: -950, y: 50, width: 700, height: 420),
                                   lifecycle: 7, stateRevision: 2)
check(changedTitle.captureState != changedFrame.captureState &&
      changedTitle.captureState != previewOne.captureState,
      "async image tokens reject changed title, geometry or lifecycle")
let reusedPID = InstanceID(pid: windowInstance.pid, startDate: windowInstance.startDate.addingTimeInterval(60))
let reusedWindow = WindowReference(id: previewOne.id, instance: reusedPID, title: previewOne.title,
                                   isMinimized: false, isFocused: true, canMinimize: true,
                                   frame: previewOne.frame, lifecycle: previewOne.lifecycle,
                                   stateRevision: previewOne.stateRevision)
check(reusedWindow.identity != previewOne.identity,
      "PID reuse cannot preserve semantic or graphical window identity")
check(AccessibilityPermissionStatus(trusted: false).explanation.contains("Process switching"), "permission presentation explains retained process features")
try await testApplicationCatalog(check)
try await testCommandLineProcessIcon(check)
try await testPinMutations(check)
try await testWindowPlacement(check)
testDockMagnification(check)
try await testSettings(check)
try testSystemDockRecovery(check)
let primaryLayout = DisplayLayout(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
let leftLayout = DisplayLayout(id: 2, frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080))
check(primaryLayout.panelFrame == CGRect(x: 8, y: 8, width: 1424, height: 52), "default panel geometry is 52pt with screen-relative insets")
check(leftLayout.panelFrame.minX == -1912 && leftLayout.panelFrame.minY == -192, "secondary display geometry preserves negative origins")
let delta = DisplayLayout.reconcile(owned: [1, 3], screens: [primaryLayout, leftLayout])
check(delta.added == [2] && delta.removed == [3], "display reconciliation adds connected panels and removes disconnected ownership")
let captureState = TaskbarCoordinator()
captureState.apply([one, two], active: one.id)
let capture = ButtonCapture(captureState.snapshot.buttons[0])
check(capture.matches(captureState.snapshot), "input capture matches exact current instance")
captureState.apply([Instance(id: InstanceID(pid: one.id.pid, startDate: Date(timeIntervalSince1970: 999)), name: one.name, url: one.url, bundleID: one.bundleID), two], active: nil)
check(!capture.matches(captureState.snapshot), "stale captured button cannot target a reused PID")
let capturePin = resolved(a)
captureState.apply([one, two], active: nil); captureState.restore([capturePin])
let pinCapture = ButtonCapture(captureState.snapshot.buttons[0])
captureState.apply([two], active: nil)
check(!pinCapture.matches(captureState.snapshot), "stale pin menu cannot retarget a newly assigned surviving process")
check(PanelPreferences().middleClickNewInstance, "controller preferences default middle-click on")
for width: CGFloat in [480, 1440, 1920] {
    let regions = PanelRegions(width: width, contentWidth: 4000)
    check(regions.overflow && regions.apps.width >= 36 && regions.previous.width == 36 && regions.next.height == 36 && regions.controls.width == 36, "overflow retains minimum input targets at width \(width)")
    check(regions.launcher.maxX <= regions.previous.minX && regions.next.maxX <= regions.clock.minX && regions.clock.maxX <= regions.controls.minX && regions.controls.maxX <= width, "overflow never covers persistent clock or controls at width \(width)")
}
check(!PanelRegions(width: 1440, contentWidth: 88).overflow, "short process lists are centered without overflow controls")
for width: CGFloat in [400, 480, 1440, 1920] {
    for height: CGFloat in [40, 52, 64] {
        let regions = PanelRegions(width: width, contentWidth: 4000, height: height)
        let base = CGFloat(DockMagnificationLayout.baseSize(panelHeight: Double(height)))
        check(regions.launcher.width == max(36, base) && regions.controls.size == regions.launcher.size &&
              regions.symbolSize == (base * 0.75).rounded(), "service targets and glyphs scale with panel height \(height)")
        check(regions.utilities == regions.clock.union(regions.controls) &&
              regions.utilities.midY == height / 2 && regions.launcher.midY == height / 2,
              "grouped utility tile and launcher share vertical alignment at \(height)")
        check(regions.launcher.maxX <= regions.previous.minX && regions.previous.maxX <= regions.apps.minX &&
              regions.apps.maxX <= regions.next.minX && regions.next.maxX <= regions.utilities.minX &&
              regions.utilities.maxX <= width && regions.apps.width >= 36,
              "scaled service tiles and overflow do not overlap at \(width)x\(height)")
        check(regions.appCorridor.lowerBound == regions.apps.minX && regions.appCorridor.upperBound == regions.apps.maxX,
              "magnification uses the same reserved corridor as overflow")
    }
}
check(PanelRegions(width: 480, contentWidth: 400, height: 40).clockFontSize <
      PanelRegions(width: 480, contentWidth: 400, height: 64).clockFontSize, "clock font scales with height")
try testApplicationUpdates(check)
try await testUpdateDiskImage(check)
let selectorBounds = CGRect(x: 0, y: 0, width: 220, height: 126)
let zones: [(CGPoint, WindowArrangement)] = [
    (.init(x: 110, y: 63), .maximize), (.init(x: 110, y: 81), .maximize),
    (.init(x: 30, y: 65), .left), (.init(x: 190, y: 63), .right),
    (.init(x: 112, y: 10), .top), (.init(x: 110, y: 117), .bottom),
    (.init(x: 30, y: 10), .topLeft), (.init(x: 190, y: 10), .topRight),
    (.init(x: 30, y: 110), .bottomLeft), (.init(x: 190, y: 110), .bottomRight)
]
for (point, expected) in zones {
    check(ScreenPositionSelector.arrangement(at: point, in: selectorBounds) == expected, "hover selector resolves \(expected)")
}
check(ScreenPositionSelector.arrangement(at: CGPoint(x: -1, y: 63), in: selectorBounds) == nil, "outside selector has no action")
check(ScreenPositionSelector.arrangement(at: .zero, in: .zero) == nil, "empty selector has no action")
check(ScreenPositionSelector.arrangement(at: CGPoint(x: 54, y: 30), in: CGRect(x: 0, y: 0, width: 108, height: 60)) == .maximize, "compact selector retains central hit target")
// Actual placement projection uses AX coordinates, not the last arrangement command.
let placementArea = CGRect(x: -1600, y: -120, width: 1600, height: 900)
let placementQuarter = CGRect(x: -1600, y: -120, width: 800, height: 450)
check(ScreenPositionSelector.normalizedPlacement(window: placementQuarter, workArea: placementArea) ==
      CGRect(x: 0, y: 0, width: 0.5, height: 0.5), "placement projects upper-left quarter on negative-origin display")
check(ScreenPositionSelector.normalizedPlacement(window: CGRect(x: -1200, y: 60, width: 640, height: 360), workArea: placementArea) ==
      CGRect(x: 0.25, y: 0.2, width: 0.4, height: 0.4), "placement projects arbitrary position and size")
check(ScreenPositionSelector.normalizedPlacement(window: CGRect(x: -1800, y: -220, width: 600, height: 550), workArea: placementArea) ==
      CGRect(x: 0, y: 0, width: 0.25, height: 0.5), "placement clips to visible working area")
check(ScreenPositionSelector.normalizedPlacement(window: .zero, workArea: placementArea) == nil, "missing window geometry has no outline")
check(ScreenPositionSelector.normalizedPlacement(window: placementQuarter, workArea: .zero) == nil, "missing work area has no outline")
check(ScreenPositionSelector.normalizedPlacement(window: CGRect(x: 100, y: 100, width: 100, height: 100), workArea: placementArea) == nil, "outside window has no outline")
let fullPlacement = CGRect(x: 0, y: 0, width: 1, height: 1)
for viewport in [CGRect(x: 0, y: 0, width: 244, height: 140), CGRect(x: 0, y: 0, width: 108, height: 60)] {
    check(ScreenPositionSelector.placementOutline(fullPlacement, in: viewport, inset: 4) == viewport.insetBy(dx: 4, dy: 4),
          "full placement outline keeps its entire stroke inside viewport")
    check(ScreenPositionSelector.placementOutline(CGRect(x: 0, y: 0, width: 0.5, height: 0.5), in: viewport, inset: 4)?.origin == CGPoint(x: 4, y: 4),
          "edge-aligned quarter has an inset visible outline")
    let band = ScreenPositionSelector.halfBandWidth(in: viewport)
    let boundaries: [(CGPoint, CGPoint, WindowArrangement, WindowArrangement)] = [
        (CGPoint(x: 2, y: viewport.midY + band), CGPoint(x: 2, y: viewport.midY + band + 0.1), .left, .bottomLeft),
        (CGPoint(x: 2, y: viewport.midY - band), CGPoint(x: 2, y: viewport.midY - band - 0.1), .left, .topLeft),
        (CGPoint(x: viewport.maxX - 2, y: viewport.midY + band), CGPoint(x: viewport.maxX - 2, y: viewport.midY + band + 0.1), .right, .bottomRight),
        (CGPoint(x: viewport.maxX - 2, y: viewport.midY - band), CGPoint(x: viewport.maxX - 2, y: viewport.midY - band - 0.1), .right, .topRight),
        (CGPoint(x: viewport.midX + band, y: 2), CGPoint(x: viewport.midX + band + 0.1, y: 2), .top, .topRight),
        (CGPoint(x: viewport.midX - band, y: 2), CGPoint(x: viewport.midX - band - 0.1, y: 2), .top, .topLeft),
        (CGPoint(x: viewport.midX + band, y: viewport.maxY - 2), CGPoint(x: viewport.midX + band + 0.1, y: viewport.maxY - 2), .bottom, .bottomRight),
        (CGPoint(x: viewport.midX - band, y: viewport.maxY - 2), CGPoint(x: viewport.midX - band - 0.1, y: viewport.maxY - 2), .bottom, .bottomLeft)
    ]
    for (point, outside, half, quarter) in boundaries {
        check(ScreenPositionSelector.arrangement(at: point, in: viewport) == half &&
              ScreenPositionSelector.arrangement(at: outside, in: viewport) == quarter,
              "drawn band boundary matches hit testing for \(half) / \(quarter), width \(viewport.width)")
    }
}
print("UNIT RESULT failures=\(failures)")
exit(failures == 0 ? 0 : 1)
