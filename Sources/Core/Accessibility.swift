import AppKit
import OSLog
@preconcurrency import ApplicationServices

struct WindowIdentity: Hashable, Sendable {
    let instance: InstanceID
    let axID: UUID
    let lifecycle: UInt64
}

struct WindowCaptureState: Equatable, Sendable {
    let identity: WindowIdentity
    let revision: UInt64
    let title: String
    let frame: CGRect?
    let minimized: Bool
}

struct WindowReference: Identifiable, Equatable, Sendable {
    let id: UUID
    let instance: InstanceID
    let title: String
    let isMinimized: Bool
    let isFocused: Bool
    let canMinimize: Bool
    var frame: CGRect? = nil
    var lifecycle: UInt64 = 0
    var stateRevision: UInt64 = 0
    var role: String? = nil
    var subrole: String? = nil
    var canClose: Bool = false

    var identity: WindowIdentity { WindowIdentity(instance: instance, axID: id, lifecycle: lifecycle) }
    var captureState: WindowCaptureState {
        WindowCaptureState(identity: identity, revision: stateRevision, title: title,
                           frame: frame, minimized: isMinimized)
    }
}
enum WindowResult: Sendable {
    case windows([WindowReference], AXEnumerationDiagnostics)
    case unavailable(String, AXEnumerationDiagnostics?)
}
enum WindowAction: Sendable { case restore, minimize, close }
struct WindowActionResult: Sendable {
    enum Outcome: Equatable, Sendable { case restored, minimized, arranged, closeRequested, noManageableWindows, activatedOnly, unavailable }
    let outcome: Outcome
    let message: String
    let activationAccepted: Bool
}
struct AccessibilityPermissionStatus: Sendable {
    let trusted: Bool
    var explanation: String {
        trusted ? "Accessibility is enabled. Individual window control is available where supported by the application."
        : "Window selection, restore and minimize need Accessibility access. Process switching, launches, pins and termination remain available."
    }
}
struct AccessibilityPermissionService: Sendable {
    var trusted: Bool { AXIsProcessTrusted() }
    var status: AccessibilityPermissionStatus { AccessibilityPermissionStatus(trusted: trusted) }
    // Only explicit user actions call these. Passive status/startup never prompts.
    @MainActor func requestAccessFromUserAction() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    @MainActor func openSettingsFromUserAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

// Controlled synchronous boundary: only the service's background queue calls it.
// Tests supply values without making claims about the host's actual permission.
struct AXWindowValue: @unchecked Sendable {
    let element: AXUIElement
    let title: String
    let minimized: Bool
    let focused: Bool
    let canMinimize: Bool
    var frame: CGRect? = nil
    var role: String? = nil
    var subrole: String? = nil
    var canClose: Bool = false
}
struct AXAttributeFailure: Equatable, Sendable {
    let attribute: String
    let code: Int32
}
struct AXElementDiagnostic: Equatable, Sendable {
    let index: Int
    let included: Bool
    let affectsCompleteness: Bool
    let reason: String
    let role: String?
    let subrole: String?
    let titleReadable: Bool
    let minimized: Bool?
    let positionReadable: Bool
    let sizeReadable: Bool
    let canMinimize: Bool?
    let failures: [AXAttributeFailure]
}
enum AXEnumerationStatus: String, Equatable, Sendable {
    case complete, empty, partial, unavailable
}
enum AXFocusedWindowStatus: Equatable, Sendable {
    case reported, notReported, unavailable
}
struct AXEnumerationDiagnostics: Equatable, Sendable {
    let status: AXEnumerationStatus
    let listedElements: Int?
    let inspectedElements: Int
    let confirmedElements: Int
    let skippedElements: Int
    let issues: [AXElementDiagnostic]
    let failureReason: String?
    let failedAttribute: String?
    let axError: Int32?

    let focusedWindowStatus: AXFocusedWindowStatus

    init(status: AXEnumerationStatus, listedElements: Int?, inspectedElements: Int,
         confirmedElements: Int, skippedElements: Int, issues: [AXElementDiagnostic],
         failureReason: String?, failedAttribute: String?, axError: Int32?,
         focusedWindowStatus: AXFocusedWindowStatus = .unavailable) {
        self.status = status
        self.listedElements = listedElements
        self.inspectedElements = inspectedElements
        self.confirmedElements = confirmedElements
        self.skippedElements = skippedElements
        self.issues = issues
        self.failureReason = failureReason
        self.failedAttribute = failedAttribute
        self.axError = axError
        self.focusedWindowStatus = focusedWindowStatus
    }
}
struct AXWindowRead: Sendable {
    let windows: [AXWindowValue]
    let diagnostics: AXEnumerationDiagnostics
}
struct AXWindowElementFacts: @unchecked Sendable {
    let index: Int
    let element: AXUIElement
    let role: String?
    let roleError: Int32
    let subrole: String?
    let subroleError: Int32
    let title: String?
    let titleError: Int32
    let minimized: Bool?
    let minimizedError: Int32
    let frame: CGRect?
    let positionError: Int32
    let sizeError: Int32
    let canMinimize: Bool?
    let canMinimizeError: Int32
}
enum AXElementClassification {
    case included(AXWindowValue, AXElementDiagnostic?)
    case excluded(AXElementDiagnostic)
}
private let windowActionLog = Logger(subsystem: "app.wmac", category: "WindowActivation")

struct AccessibilityBoundary: Sendable {
    var observesWindows = true
    var trusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
    var live: @Sendable (InstanceID) -> Bool = { id in
        guard let app = NSRunningApplication(processIdentifier: id.pid) else { return false }
        return !app.isTerminated && ProcessLifetime.startDate(for: app) == id.startDate
    }
    var read: @Sendable (InstanceID) -> Result<AXWindowRead, AXFailure> = { id in
        let app = AXUIElementCreateApplication(id.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard error == .success, let elements = value as? [AXUIElement] else {
            let report = AXEnumerationDiagnostics(status: .unavailable, listedElements: nil,
                                                  inspectedElements: 0, confirmedElements: 0, skippedElements: 0,
                                                  issues: [], failureReason: "Window list attribute is unavailable or has an invalid value.",
                                                  failedAttribute: "kAXWindowsAttribute", axError: error.rawValue)
            return .failure(AXFailure(message: "Window enumeration unavailable (AX \(error.rawValue)).", diagnostics: report))
        }
        guard elements.count <= 64 else {
            let report = AXEnumerationDiagnostics(status: .unavailable, listedElements: elements.count,
                                                  inspectedElements: 0, confirmedElements: 0, skippedElements: 0,
                                                  issues: [], failureReason: "Window enumeration exceeds the 64-window safety budget.",
                                                  failedAttribute: "kAXWindowsAttribute", axError: nil)
            return .failure(AXFailure(message: "Window enumeration exceeds the 64-window safety budget; process switching remains available.", diagnostics: report))
        }
        var focused: CFTypeRef?
        let focusedError = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused)
        let focusedWindowStatus: AXFocusedWindowStatus
        if focusedError == .noValue {
            focusedWindowStatus = .notReported
        } else if focusedError == .success, focused != nil {
            focusedWindowStatus = .reported
        } else {
            focusedWindowStatus = .unavailable
        }
        let deadline = Date().addingTimeInterval(3)
        var windows: [AXWindowValue] = []
        var issues: [AXElementDiagnostic] = []
        var inspected = 0
        var skipped = 0
        func timedOut() -> AXFailure {
            let report = AXEnumerationDiagnostics(status: .unavailable, listedElements: elements.count,
                                                  inspectedElements: inspected, confirmedElements: windows.count,
                                                  skippedElements: skipped, issues: issues,
                                                  failureReason: "Window enumeration exceeded its time budget.",
                                                  failedAttribute: "deadline", axError: nil)
            return AXFailure(message: "Window enumeration exceeded its time budget.", diagnostics: report)
        }
        for (index, element) in elements.enumerated() {
            guard Date() < deadline else { return .failure(timedOut()) }
            AXUIElementSetMessagingTimeout(element, 0.5)
            func read(_ attribute: String) -> (CFTypeRef?, AXError) {
                var result: CFTypeRef?
                let resultError = AXUIElementCopyAttributeValue(element, attribute as CFString, &result)
                return (result, resultError)
            }
            let (roleValue, roleError) = read(kAXRoleAttribute)
            let (subroleValue, subroleError) = read(kAXSubroleAttribute)
            let (titleValue, titleError) = read(kAXTitleAttribute)
            let (minimizedValue, minimizedError) = read(kAXMinimizedAttribute)
            let (positionValue, positionError) = read(kAXPositionAttribute)
            let (sizeValue, sizeError) = read(kAXSizeAttribute)
            var settable: DarwinBoolean = false
            let settableError = AXUIElementIsAttributeSettable(element, kAXMinimizedAttribute as CFString, &settable)
            var frame: CGRect?
            if positionError == .success, sizeError == .success,
               let originRaw = positionValue, let sizeRaw = sizeValue,
               CFGetTypeID(originRaw) == AXValueGetTypeID(), CFGetTypeID(sizeRaw) == AXValueGetTypeID() {
                let originAX = originRaw as! AXValue
                let sizeAX = sizeRaw as! AXValue
                var origin = CGPoint.zero
                var size = CGSize.zero
                if AXValueGetValue(originAX, .cgPoint, &origin), AXValueGetValue(sizeAX, .cgSize, &size),
                   origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
                   size.width > 0, size.height > 0 {
                    frame = CGRect(origin: origin, size: size)
                }
            }
            let facts = AXWindowElementFacts(index: index, element: element,
                                             role: roleValue as? String, roleError: roleError.rawValue,
                                             subrole: subroleValue as? String, subroleError: subroleError.rawValue,
                                             title: titleValue as? String, titleError: titleError.rawValue,
                                             minimized: minimizedValue as? Bool, minimizedError: minimizedError.rawValue,
                                             frame: frame, positionError: positionError.rawValue, sizeError: sizeError.rawValue,
                                             canMinimize: settableError == .success ? settable.boolValue : nil,
                                             canMinimizeError: settableError.rawValue)
            switch Self.classify(facts, focused: focused.map { CFEqual($0, element) } ?? false) {
            case .included(var window, let issue):
                var closeButton: CFTypeRef?
                let closeButtonResult = AXUIElementCopyAttributeValue(window.element, kAXCloseButtonAttribute as CFString, &closeButton)
                window.canClose = closeButtonResult == .success
                    && closeButton.map { CFGetTypeID($0) == AXUIElementGetTypeID() } == true
                windows.append(window)
                if let issue { issues.append(issue) }
            case .excluded(let issue):
                skipped += 1
                issues.append(issue)
            }
            inspected += 1
            if Date() >= deadline { return .failure(timedOut()) }
        }
        let status: AXEnumerationStatus = issues.contains(where: \.affectsCompleteness)
            ? .partial : (windows.isEmpty ? .empty : .complete)
        let report = AXEnumerationDiagnostics(status: status, listedElements: elements.count,
                                              inspectedElements: inspected, confirmedElements: windows.count,
                                              skippedElements: skipped, issues: issues, failureReason: nil,
                                              failedAttribute: nil, axError: nil,
                                              focusedWindowStatus: focusedWindowStatus)
        return .success(AXWindowRead(windows: windows, diagnostics: report))
    }
    var perform: @Sendable (InstanceID, AXUIElement, WindowAction) -> String? = { id, element, action in
        func valid() -> Bool {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == id.pid,
                  let app = NSRunningApplication(processIdentifier: pid) else { return false }
            return !app.isTerminated && ProcessLifetime.startDate(for: app) == id.startDate
        }
        guard valid() else { return "Window process lifetime no longer matches." }
        AXUIElementSetMessagingTimeout(element, 0.5)
        if case .close = action {
            var closeButtonValue: CFTypeRef?
            let closeButtonResult = AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &closeButtonValue)
            guard closeButtonResult == .success, let closeButtonValue,
                  CFGetTypeID(closeButtonValue) == AXUIElementGetTypeID() else {
                return "The selected window does not expose an Accessibility close button."
            }
            let closeButton = closeButtonValue as! AXUIElement
            var closeButtonPID: pid_t = 0
            guard AXUIElementGetPid(closeButton, &closeButtonPID) == .success,
                  closeButtonPID == id.pid, valid() else {
                return "The selected window close button no longer matches the process."
            }
            AXUIElementSetMessagingTimeout(closeButton, 0.5)
            let closeResult = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
            guard closeResult == .success else {
                return "The application rejected the window close request (AX \(closeResult.rawValue))."
            }
            return nil
        }
        var current: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &current)
        guard read == .success, let isMinimized = current as? Bool else {
            return "Cannot read window minimization (AX \(read.rawValue))."
        }
        let desired = action == .minimize
        if isMinimized != desired {
            let result = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString,
                                                       desired ? kCFBooleanTrue : kCFBooleanFalse)
            windowActionLog.debug("pid=\(id.pid) AXMinimized=\(desired) result=\(result.rawValue)")
            guard result == .success else { return "Cannot change window minimization (AX \(result.rawValue))." }
        }
        if action == .restore {
            guard valid() else { return "Process exited while restoring window." }
            // Main and raise are independent best-effort requests. Some apps
            // reject AXMain even though AXRaise succeeds. Observe the result.
            let main = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            guard valid() else { return "Process exited before raising window." }
            let raise = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            windowActionLog.debug("pid=\(id.pid) AXMain=\(main.rawValue) AXRaise=\(raise.rawValue)")
            if main != .success || raise != .success {
                return "Window main/raise was limited (AX \(main.rawValue)/\(raise.rawValue))."
            }
        }
        return nil
    }
    var displayActive: @Sendable (UInt32) -> Bool = { CGDisplayIsActive($0) != 0 }
    var writeArrangement: @Sendable (AXUIElement, CGRect, CGRect, () -> Bool) -> Bool = { element, current, target, valid in
        AXUIElementSetMessagingTimeout(element, 0.5)
        var canMove = DarwinBoolean(false), canResize = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &canMove) == .success,
              AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &canResize) == .success,
              canMove.boolValue, canResize.boolValue else { return false }
        var origin = target.origin, size = target.size
        guard let position = AXValueCreate(.cgPoint, &origin),
              let dimensions = AXValueCreate(.cgSize, &size), valid() else { return false }
        // Growing at the old origin can be clamped to the remaining monitor area.
        // Move first when growing, then resize and reassert the destination origin.
        if target.width > current.width || target.height > current.height {
            _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
        }
        guard valid(),
              AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, dimensions) == .success,
              valid() else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position) == .success
    }
    var isForeground: @MainActor @Sendable (InstanceID) -> Bool = { id in
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == id.pid && !app.isTerminated && !app.isHidden
            && ProcessLifetime.startDate(for: app) == id.startDate
    }
    var activate: @MainActor @Sendable (InstanceID) -> Bool = { id in
        guard let app = NSRunningApplication(processIdentifier: id.pid), !app.isTerminated,
              ProcessLifetime.startDate(for: app) == id.startDate else { return false }
        NSApplication.shared.yieldActivation(to: app)
        return app.activate(options: [])
    }
}
extension AccessibilityBoundary {
    static func classify(_ facts: AXWindowElementFacts, focused: Bool) -> AXElementClassification {
        var failures: [AXAttributeFailure] = []
        for (attribute, code) in [("kAXRoleAttribute", facts.roleError), ("kAXSubroleAttribute", facts.subroleError),
                                  ("kAXTitleAttribute", facts.titleError), ("kAXMinimizedAttribute", facts.minimizedError),
                                  ("kAXPositionAttribute", facts.positionError), ("kAXSizeAttribute", facts.sizeError),
                                  ("kAXMinimizedAttributeSettable", facts.canMinimizeError)] where code != AXError.success.rawValue {
            failures.append(AXAttributeFailure(attribute: attribute, code: code))
        }
        func diagnostic(included: Bool, reason: String, affectsCompleteness: Bool = true) -> AXElementDiagnostic {
            AXElementDiagnostic(index: facts.index, included: included, affectsCompleteness: affectsCompleteness, reason: reason,
                                role: facts.role, subrole: facts.subrole,
                                titleReadable: facts.titleError == AXError.success.rawValue && facts.title != nil,
                                minimized: facts.minimized, positionReadable: facts.positionError == AXError.success.rawValue,
                                sizeReadable: facts.sizeError == AXError.success.rawValue,
                                canMinimize: facts.canMinimize, failures: failures)
        }
        func exclude(_ reason: String, affectsCompleteness: Bool = true) -> AXElementClassification {
            .excluded(diagnostic(included: false, reason: reason, affectsCompleteness: affectsCompleteness))
        }

        guard facts.roleError == AXError.success.rawValue else { return exclude("roleUnavailable") }
        guard facts.role == (kAXWindowRole as String) else {
            // A readable non-window role, such as AXScrollArea in Finder's
            // window array, is conclusively excluded without making the
            // confirmed window inventory incomplete. Its failed attributes
            // remain visible in opt-in diagnostics.
            return exclude("unsupportedRole", affectsCompleteness: false)
        }
        guard facts.minimizedError == AXError.success.rawValue, let minimized = facts.minimized else {
            return exclude("minimizedStateUnavailable")
        }

        let subrole: String?
        let classificationReason: String?
        if facts.subroleError == AXError.success.rawValue {
            guard let knownSubrole = facts.subrole,
                  knownSubrole == (kAXStandardWindowSubrole as String) || knownSubrole == (kAXDialogSubrole as String) else {
                return exclude("unsupportedSubrole")
            }
            if knownSubrole == (kAXDialogSubrole as String), facts.canMinimize != true {
                return exclude("dialogNotMinimizable")
            }
            subrole = knownSubrole
            classificationReason = nil
        } else {
            // If subrole alone is unreadable, require independent public signs
            // of an actionable window. Unknown or stale AX elements fail closed.
            guard facts.titleError == AXError.success.rawValue, facts.title != nil,
                  facts.positionError == AXError.success.rawValue, facts.sizeError == AXError.success.rawValue,
                  facts.frame != nil, facts.canMinimizeError == AXError.success.rawValue,
                  facts.canMinimize == true else { return exclude("windowSubroleUnavailableWithoutConfirmation") }
            subrole = nil
            classificationReason = "subroleUnavailableWindowConfirmedByPublicAttributes"
        }

        var issue: AXElementDiagnostic?
        if !failures.isEmpty {
            issue = diagnostic(included: true, reason: classificationReason ?? "optionalWindowAttributeUnavailable")
        }
        let value = AXWindowValue(element: facts.element, title: facts.title ?? "Window", minimized: minimized,
                                  focused: focused, canMinimize: facts.canMinimize ?? false, frame: facts.frame,
                                  role: facts.role, subrole: subrole)
        return .included(value, issue)
    }
}
struct AXFailure: Error, Sendable {
    let message: String
    let diagnostics: AXEnumerationDiagnostics?
    init(message: String, diagnostics: AXEnumerationDiagnostics? = nil) {
        self.message = message
        self.diagnostics = diagnostics
    }
}

final class AccessibilityService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.wmac.accessibility")
    private let boundary: AccessibilityBoundary
    private struct Record { let snapshot: WindowReference; let element: AXUIElement }
    private struct State {
        var records: [Record] = []
        var lastActive: UUID?
        var minimizedByToggle: UUID?
    }
    // Access only on queue. A returned snapshot contains no actionable AX object.
    private var states: [InstanceID: State] = [:]
    // Queue-confined, monotonically allocated even after a process is invalidated.
    private var nextWindowLifecycle: UInt64 = 0
    private var nextObservedRevision: UInt64 = 0
    private var observations: [InstanceID: WindowObservation] = [:]
    // Subscribers observe changes through the existing AX observer; no second
    // independent AX window inventory or observer is created.
    private var listeners: [InstanceID: [UUID: @Sendable () -> Void]] = [:]
    private var unavailableInstances: Set<InstanceID> = []
    private var pendingObserverRefreshes: Set<InstanceID> = []
    private var processTokens: [NSObjectProtocol] = []
    var trusted: Bool { boundary.trusted() }
    init(boundary: AccessibilityBoundary = AccessibilityBoundary()) {
        self.boundary = boundary
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            processTokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                let terminated = note.name == NSWorkspace.didTerminateApplicationNotification
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    for id in Array(self.states.keys) where id.pid == pid {
                        if terminated || !self.boundary.live(id) { self.invalidate(id) }
                        else { _ = self.refresh(id) }
                    }
                }
            })
        }
    }
    deinit { for token in processTokens { NSWorkspace.shared.notificationCenter.removeObserver(token) } }
    // Move/resize notifications can arrive for every pixel. Coalesce them on the
    // existing AX queue so event-driven previews do not queue hundreds of reads.
    private func scheduleObserverRefresh(_ id: InstanceID) {
        guard pendingObserverRefreshes.insert(id).inserted else { return }
        queue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.pendingObserverRefreshes.remove(id)
            _ = self.refresh(id)
        }
    }
    private func publishChange(_ id: InstanceID) {
        guard let callbacks = listeners[id] else { return }
        for callback in callbacks.values { callback() }
    }
    func listen(_ instance: InstanceID, changed: @escaping @Sendable () -> Void) async -> UUID {
        let token = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.listeners[instance, default: [:]][token] = changed
                continuation.resume()
            }
        }
        return token
    }
    func stopListening(_ instance: InstanceID, token: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.listeners[instance]?.removeValue(forKey: token)
                if self.listeners[instance]?.isEmpty == true { self.listeners.removeValue(forKey: instance) }
                continuation.resume()
            }
        }
    }
    private func invalidate(_ id: InstanceID) {
        let existed = states.removeValue(forKey: id) != nil
        observations.removeValue(forKey: id)
        unavailableInstances.remove(id)
        if existed { publishChange(id) }
    }
    private func refresh(_ id: InstanceID) -> WindowResult {
        guard boundary.live(id) else { invalidate(id); return .unavailable("Process lifetime no longer matches.", nil) }
        guard boundary.trusted() else {
            // Missing permission is unknown state, not evidence that the AX windows closed.
            if unavailableInstances.insert(id).inserted { publishChange(id) }
            return .unavailable("Accessibility unavailable. Process activation remains available.", nil)
        }
        switch boundary.read(id) {
        case .failure(let error):
            // A transient timeout is unknown state; retain semantic identity but
            // make listeners discard images until a successful fresh read.
            if unavailableInstances.insert(id).inserted { publishChange(id) }
            return .unavailable(error.message, error.diagnostics)
        case .success(let read):
            guard boundary.live(id) else {
                invalidate(id)
                let report = AXEnumerationDiagnostics(status: .unavailable, listedElements: read.diagnostics.listedElements,
                                                      inspectedElements: read.diagnostics.inspectedElements,
                                                      confirmedElements: read.diagnostics.confirmedElements,
                                                      skippedElements: read.diagnostics.skippedElements,
                                                      issues: read.diagnostics.issues,
                                                      failureReason: "Process exited during enumeration.",
                                                      failedAttribute: nil, axError: nil,
                                                      focusedWindowStatus: read.diagnostics.focusedWindowStatus)
                return .unavailable("Process exited during enumeration.", report)
            }
            var state = states[id] ?? State()
            let previous = state.records
            let wasUnavailable = unavailableInstances.remove(id) != nil
            var refreshed: [Record] = []
            for value in read.windows {
                // Duplicate AX handles are one semantic window, never two competing cards.
                guard !refreshed.contains(where: { CFEqual($0.element, value.element) }) else { continue }
                let old = previous.first { CFEqual($0.element, value.element) }?.snapshot
                if old == nil { nextWindowLifecycle &+= 1 }
                let lifecycle = old?.lifecycle ?? nextWindowLifecycle
                let changed = old == nil || old?.title != value.title || old?.frame != value.frame ||
                    old?.isMinimized != value.minimized || old?.isFocused != value.focused ||
                    old?.canMinimize != value.canMinimize || old?.canClose != value.canClose ||
                    old?.role != value.role || old?.subrole != value.subrole
                if changed { nextObservedRevision &+= 1 }
                let snapshot = WindowReference(id: old?.id ?? UUID(), instance: id, title: value.title,
                                               isMinimized: value.minimized, isFocused: value.focused,
                                               canMinimize: value.canMinimize, frame: value.frame,
                                               lifecycle: lifecycle,
                                               stateRevision: changed ? nextObservedRevision : (old?.stateRevision ?? 0),
                                               role: value.role, subrole: value.subrole, canClose: value.canClose)
                refreshed.append(Record(snapshot: snapshot, element: value.element))
            }
            state.records = refreshed
            let keys = Set(state.records.map { $0.snapshot.id })
            if let last = state.lastActive, !keys.contains(last) { state.lastActive = nil }
            // A manual restore (or a different application action) invalidates
            // the toggle history. It must not override a newly focused window.
            if let toggled = state.minimizedByToggle,
               !state.records.contains(where: { $0.snapshot.id == toggled && $0.snapshot.isMinimized }) {
                state.minimizedByToggle = nil
            }
            if let focused = state.records.first(where: { $0.snapshot.isFocused && !$0.snapshot.isMinimized }) { state.lastActive = focused.snapshot.id }
            states[id] = state
            if wasUnavailable || previous.map(\.snapshot) != state.records.map(\.snapshot) { publishChange(id) }
            // Observer callbacks reconcile closure/focus/title/minimize changes. A fresh
            // read before every action also covers apps with incomplete notifications.
            if !boundary.observesWindows { return .windows(state.records.map(\.snapshot), read.diagnostics) }
            if observations[id] == nil {
                observations[id] = WindowObservation.create(pid: id.pid, windows: read.windows.map(\.element)) { [weak self] in
                    self?.queue.async { [weak self] in self?.scheduleObserverRefresh(id) }
                }
            } else { observations[id]?.update(windows: read.windows.map(\.element)) }
            return .windows(state.records.map(\.snapshot), read.diagnostics)
        }
    }
    func windows(for instance: InstanceID) async -> WindowResult {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: self.refresh(instance)) } }
    }
    func arrange(_ instance: InstanceID, windowID: UUID, frame: CGRect) async -> WindowActionResult {
        await withCheckedContinuation { continuation in
            queue.async {
                func result(_ outcome: WindowActionResult.Outcome, _ message: String) -> WindowActionResult {
                    WindowActionResult(outcome: outcome, message: message, activationAccepted: outcome == .arranged)
                }
                guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
                      frame.width > 0, frame.height > 0 else {
                    continuation.resume(returning: result(.unavailable, "The requested window geometry is invalid.")); return
                }
                guard self.boundary.trusted() else {
                    continuation.resume(returning: result(.unavailable, "Window arrangement needs Accessibility permission.")); return
                }
                guard case .windows = self.refresh(instance), let state = self.states[instance],
                      let record = state.records.first(where: { $0.snapshot.id == windowID && $0.snapshot.isFocused && !$0.snapshot.isMinimized }) else {
                    continuation.resume(returning: result(.unavailable, "The focused window changed or is no longer manageable.")); return
                }
                func stillFocused() -> Bool {
                    guard self.boundary.live(instance) else { return false }
                    let system = AXUIElementCreateSystemWide()
                    var appValue: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appValue) == .success,
                          let appValue, CFGetTypeID(appValue) == AXUIElementGetTypeID() else { return false }
                    let app = appValue as! AXUIElement
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(app, &pid) == .success, pid == instance.pid else { return false }
                    var windowValue: CFTypeRef?
                    return AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowValue) == .success
                        && windowValue.map { CFEqual($0, record.element) } == true
                }
                guard stillFocused() else {
                    continuation.resume(returning: result(.unavailable, "The focused window changed before arrangement.")); return
                }
                AXUIElementSetMessagingTimeout(record.element, 0.5)
                var positionSettable = DarwinBoolean(false), sizeSettable = DarwinBoolean(false)
                let positionCheck = AXUIElementIsAttributeSettable(record.element, kAXPositionAttribute as CFString, &positionSettable)
                let sizeCheck = AXUIElementIsAttributeSettable(record.element, kAXSizeAttribute as CFString, &sizeSettable)
                guard positionCheck == .success, sizeCheck == .success, positionSettable.boolValue, sizeSettable.boolValue else {
                    continuation.resume(returning: result(.unavailable, "This application does not allow the focused window to be moved and resized.")); return
                }
                var origin = frame.origin, size = frame.size
                guard let position = AXValueCreate(.cgPoint, &origin), let dimensions = AXValueCreate(.cgSize, &size) else {
                    continuation.resume(returning: result(.unavailable, "Could not encode the requested window geometry.")); return
                }
                let sizeResult = AXUIElementSetAttributeValue(record.element, kAXSizeAttribute as CFString, dimensions)
                guard sizeResult == .success else {
                    continuation.resume(returning: result(.unavailable, "The application rejected the requested window size (AX \(sizeResult.rawValue)).")); return
                }
                guard stillFocused() else {
                    continuation.resume(returning: result(.unavailable, "The focused window changed while its size was being updated.")); return
                }
                let positionResult = AXUIElementSetAttributeValue(record.element, kAXPositionAttribute as CFString, position)
                guard positionResult == .success else {
                    continuation.resume(returning: result(.unavailable, "The application accepted the size but rejected the position (AX \(positionResult.rawValue)).")); return
                }
                continuation.resume(returning: result(.arranged, "Window arranged."))
            }
        }
    }
    /// An explicit preview action first restores and focuses the exact window.
    /// The target is computed from restored AX geometry, never from a cached image.
    @MainActor func arrangeSelected(_ window: WindowReference, operation: WindowArrangement,
                                    displays: () -> [WindowReservationDisplay]) async -> WindowActionResult {
        let selection = await select(window)
        guard selection.outcome == .restored else { return selection }
        let identity = window.identity
        func result(_ outcome: WindowActionResult.Outcome, _ message: String) -> WindowActionResult {
            WindowActionResult(outcome: outcome, message: message, activationAccepted: selection.activationAccepted)
        }
        guard switching.insert(identity.instance).inserted else {
            return result(.unavailable, "A window action for this instance is already in progress.")
        }
        defer { switching.remove(identity.instance) }

        func focusedFrame() async -> CGRect? {
            guard boundary.isForeground(identity.instance),
                  case .windows(let windows, _) = await self.windows(for: identity.instance),
                  boundary.isForeground(identity.instance),
                  let exact = windows.first(where: { $0.identity == identity && $0.isFocused && !$0.isMinimized }),
                  let frame = exact.frame else { return nil }
            return frame
        }
        guard let current = await focusedFrame(),
              let display = WindowReservationGeometry.bestDisplay(for: current, in: displays()),
              let target = operation.targetFrame(current: current, workArea: display.available) else {
            return result(.unavailable, "The restored window or its display geometry is unavailable.")
        }
        func displayIsCurrent() -> Bool {
            displays().contains(display) && boundary.displayActive(display.id)
        }

        // AX acknowledgements are not geometry confirmation. Allow the application
        // to settle, then retry once with the same absolute target and fresh identity.
        for attempt in 0..<2 {
            guard displayIsCurrent(), boundary.isForeground(identity.instance) else { break }
            let written = await writeSelectedFrame(identity, target: target, displayID: display.id)
            for observation in 0..<4 {
                if observation > 0 { try? await Task.sleep(for: .milliseconds(100)) }
                guard !Task.isCancelled, displayIsCurrent(), let actual = await focusedFrame() else {
                    return result(.unavailable, "The selected window, focus or display changed during arrangement.")
                }
                if WindowReservationGeometry.approximatelyEqual(actual, target) {
                    return result(.arranged, "Confirmed the selected window geometry and focus.")
                }
            }
            windowActionLog.debug("pid=\(identity.instance.pid) arrangement attempt=\(attempt + 1) AX accepted=\(written) geometry unconfirmed")
        }
        return result(.unavailable, "The application did not reach the requested window geometry.")
    }

    private func writeSelectedFrame(_ identity: WindowIdentity, target: CGRect, displayID: UInt32) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                func valid() -> Bool {
                    self.boundary.trusted() && self.boundary.live(identity.instance) && self.boundary.displayActive(displayID)
                }
                guard valid(), case .windows = self.refresh(identity.instance),
                      let record = self.states[identity.instance]?.records.first(where: {
                          $0.snapshot.identity == identity && $0.snapshot.isFocused && !$0.snapshot.isMinimized &&
                          $0.snapshot.role == kAXWindowRole as String &&
                          ($0.snapshot.subrole == nil || $0.snapshot.subrole == kAXStandardWindowSubrole as String)
                      }), let current = record.snapshot.frame, valid() else {
                    continuation.resume(returning: false); return
                }
                if WindowReservationGeometry.approximatelyEqual(current, target) {
                    continuation.resume(returning: true); return
                }
                continuation.resume(returning: self.boundary.writeArrangement(record.element, current, target, valid))
            }
        }
    }

    /// Conditional geometry write for the automatic reservation feature. Unlike
    /// arrange(), this may restore a previously adjusted, now-unfocused window.
    /// The current AX identity, process lifetime and expected frame are rechecked
    /// on the serialized Accessibility queue before any write.
    func arrangeReservation(_ instance: InstanceID, windowID: UUID, expected: CGRect, target: CGRect,
                            identity: WindowIdentity? = nil, targetDisplayID: UInt32? = nil) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                func fail() { continuation.resume(returning: false) }
                func displayIsCurrent() -> Bool { targetDisplayID.map { CGDisplayIsActive($0) != 0 } ?? true }
                guard self.boundary.trusted(), self.boundary.live(instance), displayIsCurrent(),
                      target.minX.isFinite, target.minY.isFinite, target.width.isFinite,
                      target.height.isFinite, target.width > 0, target.height > 0,
                      case .windows = self.refresh(instance),
                      let record = self.states[instance]?.records.first(where: {
                          $0.snapshot.id == windowID && (identity == nil || $0.snapshot.identity == identity) && !$0.snapshot.isMinimized &&
                          $0.snapshot.role == kAXWindowRole as String &&
                          ($0.snapshot.subrole == nil || $0.snapshot.subrole == kAXStandardWindowSubrole as String)
                      }),
                      let current = record.snapshot.frame,
                      abs(current.minX - expected.minX) <= 2,
                      abs(current.minY - expected.minY) <= 2,
                      abs(current.width - expected.width) <= 2,
                      abs(current.height - expected.height) <= 2 else {
                    fail()
                    return
                }
                AXUIElementSetMessagingTimeout(record.element, 0.5)
                var canMove = DarwinBoolean(false), canResize = DarwinBoolean(false)
                guard AXUIElementIsAttributeSettable(record.element, kAXPositionAttribute as CFString, &canMove) == .success,
                      AXUIElementIsAttributeSettable(record.element, kAXSizeAttribute as CFString, &canResize) == .success,
                      canMove.boolValue, canResize.boolValue else {
                    fail()
                    return
                }
                var origin = target.origin, size = target.size
                guard let position = AXValueCreate(.cgPoint, &origin),
                      let dimensions = AXValueCreate(.cgSize, &size),
                      self.boundary.live(instance), displayIsCurrent() else {
                    fail()
                    return
                }
                let resized = AXUIElementSetAttributeValue(record.element, kAXSizeAttribute as CFString, dimensions)
                guard resized == .success, self.boundary.live(instance), displayIsCurrent() else {
                    fail()
                    return
                }
                let moved = AXUIElementSetAttributeValue(record.element, kAXPositionAttribute as CFString, position)
                guard moved == .success, case .windows = self.refresh(instance),
                      let actual = self.states[instance]?.records.first(where: { $0.snapshot.id == windowID })?.snapshot.frame,
                      abs(actual.minX - target.minX) <= 2,
                      abs(actual.minY - target.minY) <= 2,
                      abs(actual.width - target.width) <= 2,
                      abs(actual.height - target.height) <= 2 else {
                    fail()
                    return
                }
                continuation.resume(returning: true)
            }
        }
    }
    // Optional independent observer for diagnostics. Caller owns its lifetime.
    func observe(_ instance: InstanceID, changed: @escaping @Sendable () -> Void) async -> WindowObservation? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.boundary.trusted(), self.boundary.live(instance) else { continuation.resume(returning: nil); return }
                continuation.resume(returning: WindowObservation.create(pid: instance.pid, windows: [], callback: changed))
            }
        }
    }
    private struct Prepared: Sendable {
        let outcome: WindowActionResult.Outcome
        let message: String
        var target: WindowIdentity? = nil
        var action: WindowAction? = nil
    }
    @MainActor private var switching: Set<InstanceID> = []
    func select(_ window: WindowReference) async -> WindowActionResult {
        await act(window.instance, selected: window.identity, toggle: false, active: false)
    }
    func minimize(_ window: WindowReference) async -> WindowActionResult {
        await withCheckedContinuation { continuation in
            queue.async {
                func result(_ outcome: WindowActionResult.Outcome, _ message: String) -> WindowActionResult {
                    WindowActionResult(outcome: outcome, message: message, activationAccepted: false)
                }
                guard self.boundary.trusted(), case .windows = self.refresh(window.instance),
                      let record = self.states[window.instance]?.records.first(where: { $0.snapshot.identity == window.identity }),
                      record.snapshot.canMinimize, self.boundary.live(window.instance) else {
                    continuation.resume(returning: result(.unavailable, "The selected window cannot be minimized or is no longer available.")); return
                }
                if record.snapshot.isMinimized {
                    continuation.resume(returning: result(.minimized, "The selected window is already minimized.")); return
                }
                if let error = self.boundary.perform(window.instance, record.element, .minimize) {
                    continuation.resume(returning: result(.unavailable, error)); return
                }
                self.publishChange(window.instance)
                continuation.resume(returning: result(.minimized, "Minimized the selected window."))
            }
        }
    }
    func close(_ window: WindowReference) async -> WindowActionResult {
        await withCheckedContinuation { continuation in
            queue.async {
                func result(_ outcome: WindowActionResult.Outcome, _ message: String) -> WindowActionResult {
                    WindowActionResult(outcome: outcome, message: message, activationAccepted: false)
                }
                guard self.boundary.trusted() else {
                    continuation.resume(returning: result(.unavailable, "Closing a window needs Accessibility permission.")); return
                }
                guard case .windows = self.refresh(window.instance),
                      let state = self.states[window.instance],
                      let record = state.records.first(where: { $0.snapshot.identity == window.identity }) else {
                    continuation.resume(returning: result(.unavailable, "The selected window is no longer available.")); return
                }
                guard record.snapshot.canClose else {
                    continuation.resume(returning: result(.unavailable, "The selected window does not expose an Accessibility close button.")); return
                }
                guard let error = self.boundary.perform(window.instance, record.element, .close) else {
                    self.publishChange(window.instance)
                    continuation.resume(returning: result(.closeRequested, "Close request sent to the selected window.")); return
                }
                continuation.resume(returning: result(.unavailable, error))
            }
        }
    }
    func switchTo(_ instance: InstanceID, minimizeIfActive: Bool = false, isActive: Bool = false) async -> WindowActionResult {
        await act(instance, selected: nil, toggle: minimizeIfActive, active: isActive)
    }
    // Each attempt resolves the exact identity again; an old AX handle is
    // never reused after a failed enumeration or across an activation.
    private func retryRestore(_ target: WindowIdentity) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard case .windows = self.refresh(target.instance),
                      let record = self.states[target.instance]?.records.first(where: { $0.snapshot.identity == target }),
                      self.boundary.live(target.instance) else {
                    continuation.resume(returning: "The selected window is no longer available."); return
                }
                continuation.resume(returning: self.boundary.perform(target.instance, record.element, .restore))
            }
        }
    }

    @MainActor private func observeAction(_ target: WindowIdentity, action: WindowAction) async -> Bool {
        // AX operations may acknowledge a request before the animation or
        // activation finishes. Poll only after explicit user actions.
        let deadline = Date().addingTimeInterval(1)
        for attempt in 0..<6 {
            if attempt > 0 {
                guard Date() < deadline else { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard boundary.live(target.instance) else { return false }
            if case .windows(let windows, _) = await windows(for: target.instance),
               let window = windows.first(where: { $0.identity == target }) {
                if action == .minimize && window.isMinimized { return true }
                if action == .restore && !window.isMinimized && window.isFocused
                    && boundary.isForeground(target.instance) { return true }
            }
        }
        return false
    }

    private func rememberConfirmedAction(_ target: WindowIdentity, action: WindowAction) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if var state = self.states[target.instance],
                   let record = state.records.first(where: { $0.snapshot.identity == target }) {
                    if action == .minimize && record.snapshot.isMinimized {
                        state.lastActive = target.axID
                        state.minimizedByToggle = target.axID
                    } else if action == .restore && !record.snapshot.isMinimized {
                        state.lastActive = target.axID
                        state.minimizedByToggle = nil
                    }
                    self.states[target.instance] = state
                }
                continuation.resume()
            }
        }
    }

    @MainActor private func act(_ id: InstanceID, selected: WindowIdentity?, toggle: Bool, active: Bool) async -> WindowActionResult {
        func result(_ outcome: WindowActionResult.Outcome, _ message: String, _ accepted: Bool = false) -> WindowActionResult {
            if outcome == .unavailable || outcome == .activatedOnly {
                windowActionLog.notice("pid=\(id.pid) outcome=\(String(describing: outcome), privacy: .public) activationAccepted=\(accepted) detail=\(message, privacy: .public)")
            } else {
                windowActionLog.debug("pid=\(id.pid) outcome=\(String(describing: outcome), privacy: .public) activationAccepted=\(accepted) detail=\(message, privacy: .public)")
            }
            return WindowActionResult(outcome: outcome, message: message, activationAccepted: accepted)
        }
        guard switching.insert(id).inserted else {
            return result(.unavailable, "A window action for this instance is already in progress.")
        }
        defer { switching.remove(id) }
        let foreground = active && boundary.isForeground(id)
        let prepared: Prepared = await withCheckedContinuation { continuation in
            queue.async {
                let refreshed = self.refresh(id)
                guard case .windows(_, let diagnostics) = refreshed, let state = self.states[id] else {
                    let message: String
                    if case .unavailable(let reason, _) = refreshed { message = reason }
                    else { message = "Window state unavailable." }
                    continuation.resume(returning: Prepared(outcome: .activatedOnly, message: message)); return
                }
                let selectedRecord: Record?
                if let selected { selectedRecord = state.records.first { $0.snapshot.identity == selected } }
                else {
                    let preferred = state.minimizedByToggle ?? state.lastActive
                    selectedRecord = state.records.first { $0.snapshot.id == preferred }
                        ?? state.records.first { !$0.snapshot.isMinimized } ?? state.records.first
                }
                guard self.boundary.live(id) else {
                    continuation.resume(returning: Prepared(outcome: .unavailable, message: "Process lifetime no longer matches.")); return
                }
                guard let record = selectedRecord else {
                    let empty = selected == nil && state.records.isEmpty && diagnostics.status == .empty
                    continuation.resume(returning: Prepared(outcome: empty ? .noManageableWindows : .activatedOnly,
                        message: empty ? "No manageable window exists." : "No window could be confirmed by Accessibility.")); return
                }
                let minimize = selected == nil && toggle && foreground && state.minimizedByToggle == nil
                    && record.snapshot.isFocused && !record.snapshot.isMinimized
                if minimize && !record.snapshot.canMinimize {
                    continuation.resume(returning: Prepared(outcome: .activatedOnly, message: "Active window cannot be minimized.")); return
                }
                let action: WindowAction = minimize ? .minimize : .restore
                let error = self.boundary.perform(id, record.element, action)
                continuation.resume(returning: Prepared(outcome: error == nil ? (minimize ? .minimized : .restored) : .activatedOnly,
                    message: error ?? "Window action requested.", target: record.snapshot.identity, action: action))
            }
        }
        guard let target = prepared.target, let action = prepared.action else {
            // Explicit selections never degrade to activation of a different window.
            guard selected == nil, boundary.live(id) else { return result(.unavailable, prepared.message) }
            let accepted = boundary.activate(id)
            return result(accepted ? prepared.outcome : .unavailable,
                          prepared.message + (accepted ? " Process activation requested." : " Process activation was rejected."), accepted)
        }
        if action == .minimize {
            // Do not reactivate a process after minimizing its focused window.
            if await observeAction(target, action: .minimize) {
                await rememberConfirmedAction(target, action: .minimize)
                return result(.minimized, "Confirmed that the selected window was minimized.")
            }
            return result(.unavailable, prepared.message + " Minimization could not be confirmed.")
        }

        // For explicit selection, only activate after an accepted request or
        // an observed exact target, never as a fallback for a vanished window.
        var requestAccepted = prepared.outcome == .restored
        var detail = prepared.message
        if selected != nil && !requestAccepted {
            if let error = await retryRestore(target) { detail = error }
            else { requestAccepted = true }
            if !requestAccepted {
                if case .windows(let windows, _) = await windows(for: id),
                   windows.contains(where: { $0.identity == target && !$0.isMinimized && $0.isFocused }) {
                    requestAccepted = true
                }
            }
            guard requestAccepted else { return result(.unavailable, detail) }
        }
        if selected != nil {
            guard case .windows(let windows, _) = await windows(for: id),
                  windows.contains(where: { $0.identity == target }) else {
                return result(.unavailable, "The selected window is no longer available.")
            }
        }
        guard boundary.live(id) else { return result(.unavailable, "Process exited during window action.") }
        var accepted = boundary.activate(id)
        if await observeAction(target, action: .restore) {
            await rememberConfirmedAction(target, action: .restore)
            return result(.restored, "Confirmed restoration and focus of the selected window.", accepted)
        }
        // Activation can make a previously unresponsive window actionable.
        // Retry exactly once using fresh AX identity and observed state.
        windowActionLog.debug("pid=\(id.pid) initial restore unconfirmed; retrying exact window")
        if !boundary.isForeground(id) { accepted = boundary.activate(id) || accepted }
        if let error = await retryRestore(target) { detail = error }
        if await observeAction(target, action: .restore) {
            await rememberConfirmedAction(target, action: .restore)
            return result(.restored, "Confirmed restoration after retry.", accepted)
        }
        return result(selected == nil && accepted ? .activatedOnly : .unavailable,
                      detail + " Restoration and focus could not be confirmed.", accepted)
    }
}

// The callback context is independent from the observation. Removal and final
// context release are ordered on the callback's main run loop, avoiding a
// callback racing deinit or retaining the service through an ownership cycle.
private final class AXCallback: @unchecked Sendable {
    let callback: @Sendable () -> Void
    init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }
}
final class WindowObservation: @unchecked Sendable {
    private let observer: AXObserver
    private let context: UnsafeMutableRawPointer
    private var registrations: [(AXUIElement, String)] = []
    private let application: AXUIElement
    private init(observer: AXObserver, application: AXUIElement, context: UnsafeMutableRawPointer) {
        self.observer = observer; self.application = application; self.context = context
    }
    private func register(_ element: AXUIElement, _ name: String) {
        guard !registrations.contains(where: { CFEqual($0.0, element) && $0.1 == name }) else { return }
        AXUIElementSetMessagingTimeout(element, 0.5)
        if AXObserverAddNotification(observer, element, name as CFString, context) == .success { registrations.append((element, name)) }
    }
    // Only called from the service background queue.
    func update(windows: [AXUIElement]) {
        let deadline = Date().addingTimeInterval(2)
        for (element, name) in registrations where !CFEqual(element, application) && !windows.contains(where: { CFEqual($0, element) }) {
            guard Date() < deadline else { return }
            _ = AXObserverRemoveNotification(observer, element, name as CFString)
        }
        registrations = registrations.filter { record in CFEqual(record.0, application) || windows.contains { CFEqual($0, record.0) } }
        for window in windows.prefix(64) {
            guard Date() < deadline else { break }
            for name in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                         kAXTitleChangedNotification, kAXMovedNotification, kAXResizedNotification] {
                register(window, name)
            }
        }
    }
    static func create(pid: pid_t, windows: [AXUIElement], callback: @escaping @Sendable () -> Void) -> WindowObservation? {
        var observer: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<AXCallback>.fromOpaque(context).takeUnretainedValue().callback()
        }, &observer) == .success, let observer else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let context = Unmanaged.passRetained(AXCallback(callback)).toOpaque()
        let observation = WindowObservation(observer: observer, application: app, context: context)
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] { observation.register(app, name) }
        observation.update(windows: windows)
        guard !observation.registrations.isEmpty else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return observation
    }
    deinit {
        // Never perform remote removal here (deinit may run on the main actor).
        // Releasing the observer after detaching the source discards registrations.
        let retained = ObserverCleanup(observer: observer, context: context)
        DispatchQueue.main.async { retained.finish() }
    }
}
private final class ObserverCleanup: @unchecked Sendable {
    let observer: AXObserver
    let context: UnsafeMutableRawPointer
    init(observer: AXObserver, context: UnsafeMutableRawPointer) { self.observer = observer; self.context = context }
    func finish() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        Unmanaged<AXCallback>.fromOpaque(context).release()
    }
}
