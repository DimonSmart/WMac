import AppKit
import CoreGraphics
import OSLog
import QuartzCore
@preconcurrency import ScreenCaptureKit

@MainActor
final class WindowPreviewController {
    private unowned let runtime: TaskbarDelegate
    private let thumbnails = WindowThumbnailService()
    private var panel: WindowPreviewPanel?
    private var content: WindowPreviewView?
    private weak var source: NSView?
    private weak var menuSource: NSView?
    private var menuCapture: ButtonCapture?
    private var oldTooltip: String?
    private var current: ButtonCapture?
    private var hoverTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?
    private var listenerTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    private var activationTask: Task<Void, Never>?
    private var lastActiveInstance: InstanceID?
    private var warmCursor = 0

    private var backgroundEnabled: Bool {
        runtime.settings.ready && runtime.settings.value.showWindowThumbnails &&
        runtime.settings.value.previewLayout != .list &&
        runtime.accessibility.trusted && CGPreflightScreenCaptureAccess()
    }

    func startBackgroundCapture() {
        guard backgroundTask == nil else { return }
        backgroundTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self { await self.backgroundTick() } else { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stopBackgroundCapture() {
        backgroundTask?.cancel(); backgroundTask = nil
        activationTask?.cancel(); activationTask = nil
        thumbnails.clear()
    }

    private func backgroundTick() async {
        guard backgroundEnabled else { thumbnails.clear(); return }
        let ids = runtime.monitor.snapshot.map(\.id)
        thumbnails.purge(live: Set(ids))
        guard panel == nil, !ids.isEmpty else { return }
        if let active = runtime.monitor.activeInstance, activationTask == nil {
            await captureInBackground(active, focused: true)
        }
        guard !Task.isCancelled, backgroundEnabled, panel == nil else { return }
        // Visit only one additional process per pass, including the active
        // process so that its other windows can be warmed as well.
        let id = ids[warmCursor % ids.count]
        warmCursor = (warmCursor + 1) % ids.count
        await captureInBackground(id, focused: false)
    }

    private func captureInBackground(_ id: InstanceID, focused: Bool, beforeMinimize: Bool = false) async {
        guard !Task.isCancelled, backgroundEnabled, panel == nil,
              runtime.monitor.running(id) != nil else { return }
        guard case .windows(let windows, let diagnostics) = await runtime.accessibility.windows(for: id),
              diagnostics.status != .partial, !Task.isCancelled, backgroundEnabled,
              panel == nil, runtime.monitor.running(id) != nil else { return }
        thumbnails.reconcile(instance: id, windows: windows)
        let candidates = windows.filter { !$0.isMinimized }
        let target = focused ? candidates.first(where: \.isFocused) : thumbnails.oldest(in: candidates)
        guard let target else { return }
        // Warm-up never repeatedly refreshes inactive windows that already have a
        // recent image. Focus refresh and pre-minimize are allowed to refresh it.
        if !focused && thumbnails.recentlyCaptured(target) { return }
        await thumbnails.load(windows, instance: id, accessibility: runtime.accessibility,
                              visibleIdentities: [target.identity], stillCurrent: { [weak self] in
            guard let self else { return false }
            return self.backgroundEnabled && self.panel == nil && self.runtime.monitor.running(id) != nil &&
                (!focused || beforeMinimize || self.runtime.monitor.activeInstance == id)
        }, onImage: { _, _, _ in }, onInvalidated: { _ in })
    }

    // Best effort only: an AX or graphics timeout must never hold up a click.
    func captureBeforeMinimize(_ id: InstanceID) async {
        guard backgroundEnabled, panel == nil else { return }
        let capture = Task { [weak self] in
            await self?.captureInBackground(id, focused: true, beforeMinimize: true)
        }
        try? await Task.sleep(for: .milliseconds(120))
        capture.cancel()
    }
    private var listening: (InstanceID, UUID)?
    private var refreshRequest: UInt64 = 0
    private var generation = UUID()
    private var pointerOnButton = false
    private var pointerOnPanel = false
    private var explicitOpen = false
    private var includesWindows = false
    private var axTemporarilyUnavailable = false
    private var axEnumerationIncomplete = false
    private var lastEnumerationDiagnostics: AXEnumerationDiagnostics?

    init(runtime: TaskbarDelegate) { self.runtime = runtime }

    func entered(_ button: NSView, capture: ButtonCapture) {
        pointerOnButton = true
        closeTask?.cancel()
        if current?.button == capture.button && current?.instance == capture.instance && panel != nil { return }
        hoverTask?.cancel()
        if panel != nil { close() }
        pointerOnButton = true
        generation = UUID()
        guard !capture.memberIDs.isEmpty, !runtime.displays.hidden,
              (runtime.settings.value.showsHoverResources || runtime.settings.value.hoverMode(for: capture.application) != .disabled) else { return }
        source = button
        hoverTask = Task { [weak self, weak button] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self, let button, self.pointerOnButton,
                  button.window != nil, !button.isHiddenOrHasHiddenAncestor else { return }
            await self.open(capture, source: button, explicit: false)
        }
    }

    func exited(_ button: NSView) {
        guard source === button else { return }
        pointerOnButton = false
        hoverTask?.cancel()
        scheduleClose()
    }

    func menuOpening(from source: NSView? = nil, capture: ButtonCapture? = nil) {
        close()
        menuSource = source; menuCapture = capture
    }

    func openExplicit(_ capture: ButtonCapture, source: NSView? = nil) {
        let preferredSource = source ?? (menuCapture?.button == capture.button && menuCapture?.instance == capture.instance ? menuSource : nil)
        menuSource = nil; menuCapture = nil
        close()
        // Defer until the native menu has stopped tracking.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            await self.open(capture, source: preferredSource ?? self.runtime.displays.anchor(for: capture), explicit: true)
        }
    }

    func reconcile() {
        let live = Set(runtime.monitor.snapshot.map(\.id))
        thumbnails.purge(live: live)
        if !backgroundEnabled {
            thumbnails.clear()
            activationTask?.cancel(); activationTask = nil
            lastActiveInstance = nil
        } else if lastActiveInstance != runtime.monitor.activeInstance {
            lastActiveInstance = runtime.monitor.activeInstance
            activationTask?.cancel()
            if let active = lastActiveInstance {
                activationTask = Task { [weak self] in
                    guard let self else { return }
                    await self.captureInBackground(active, focused: true)
                    if !Task.isCancelled { self.activationTask = nil }
                }
            } else { activationTask = nil }
        }
        guard let current else { return }
        if (runtime.displays.hidden && !explicitOpen) || !runtime.valid(current) ||
           (source != nil && (source?.window == nil || source?.isHiddenOrHasHiddenAncestor == true)) { close() }
    }

    func settingsChanged() {
        if !backgroundEnabled {
            thumbnails.clear()
            activationTask?.cancel(); activationTask = nil; lastActiveInstance = nil
        }
        close()
    }
    func updateResources() {
        guard let current, runtime.valid(current) else { return }
        content?.updateResources(runtime.resourceSummary(current.memberIDs))
    }
    func isShowing(_ capture: ButtonCapture) -> Bool {
        panel != nil && current?.button == capture.button && current?.instance == capture.instance
    }

    func holdsMagnification(in view: NSView) -> Bool {
        panel != nil && source?.isDescendant(of: view) == true
    }
    func close() {
        var ancestor = source
        while ancestor != nil && !(ancestor is TaskbarView) { ancestor = ancestor?.superview }
        let bar = ancestor as? TaskbarView

        hoverTask?.cancel(); closeTask?.cancel(); imageTask?.cancel(); snapshotTask?.cancel()
        listenerTask?.cancel()
        listenerTask = nil
        if let listening {
            Task { await runtime.accessibility.stopListening(listening.0, token: listening.1) }
        }
        listening = nil
        hoverTask = nil; closeTask = nil; imageTask = nil; snapshotTask = nil
        refreshRequest &+= 1
        generation = UUID()
        if let button = source as? NSButton, let oldTooltip { button.toolTip = oldTooltip }
        self.oldTooltip = nil
        panel?.orderOut(nil); panel?.close()
        panel = nil; content = nil; current = nil; source = nil
        explicitOpen = false
        includesWindows = false
        axTemporarilyUnavailable = false
        axEnumerationIncomplete = false
        lastEnumerationDiagnostics = nil
        pointerOnPanel = false; pointerOnButton = false
        bar?.previewClosed()
    }

    private func scheduleClose() {
        closeTask?.cancel()
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, !self.pointerOnButton, !self.pointerOnPanel else { return }
            self.close()
        }
    }

    private func open(_ capture: ButtonCapture, source button: NSView?, explicit: Bool) async {
        guard let id = capture.memberIDs.first, runtime.valid(capture),
              (explicit || !runtime.displays.hidden) else { return }
        let token = UUID()
        generation = token
        let settings = runtime.settings.value
        let wantsWindows = explicit || settings.hoverMode(for: capture.application) != .disabled
        let result: (windows: [WindowReference], allWindows: [WindowReference], available: Bool, complete: Bool)
        if wantsWindows { result = await enumerate(capture) }
        else { result = ([], [], true, true) }
        guard !Task.isCancelled, generation == token, runtime.valid(capture),
              (explicit || (pointerOnButton && self.source === button)) else { return }
        let windows = result.windows
        let enumerationComplete = result.complete
        let dataAvailable = result.available
        let information = !dataAvailable ? tr("Window list is unavailable.", "Список окон недоступен.") :
            (!enumerationComplete ? tr("Window list is incomplete.", "Список окон неполный.") :
                (windows.isEmpty ? tr("No manageable windows", "Нет управляемых окон") : nil))
        if !explicit && !settings.shouldOpenHoverCard(windows.count, app: capture.application) { return }
        let showWindows = wantsWindows && (explicit || !windows.isEmpty)

        let target = runtime.coordinator.snapshot.buttons.first(where: { $0.id == capture.button })
        let name = (target?.name ?? tr("Application", "Приложение")) +
            (target?.ordinal.map { tr(" — instance \($0)", " — экземпляр \($0)") } ?? "")
        let listMode = !settings.showWindowThumbnails || settings.previewLayout.usesList(windowCount: windows.count)
        let view = WindowPreviewView(name: name, windows: windows, information: showWindows ? information : nil,
                                     showInstances: capture.memberIDs.count > 1, listMode: listMode,
                                     showWindows: showWindows, resources: runtime.resourceSummary(capture.memberIDs),
                                     resourceStyle: settings.resourceCardStyle)
        view.updatePlacements(displays: connectedDisplays())
        view.onOperation = { [weak self] window, operation in self?.operate(window, operation: operation, capture: capture) }
        view.onSelect = { [weak self] window in self?.select(window, capture: capture) }
        view.onEnter = { [weak self] in self?.pointerOnPanel = true; self?.closeTask?.cancel() }
        view.onExit = { [weak self] in self?.pointerOnPanel = false; self?.scheduleClose() }
        view.onPermission = { [weak self] in
            guard let self else { return }
            if !self.runtime.permissions.trusted { self.runtime.requestPermission() }
            else { self.runtime.requestScreenRecording() }
        }
        if showWindows && !CGPreflightScreenCaptureAccess() { thumbnails.clear() }
        if showWindows && (listMode || information != nil || !runtime.settings.value.showWindowThumbnails || !CGPreflightScreenCaptureAccess()) {
            view.setPermissionHint(allowImages: !listMode && runtime.settings.value.showWindowThumbnails, axTrusted: runtime.permissions.trusted)
        }
        if showWindows && dataAvailable { view.setEnumerationIncomplete(!enumerationComplete) }

        let destination = place(size: view.preferredSize, near: button)
        let popup = WindowPreviewPanel(contentRect: destination)
        popup.contentView = view
        view.layoutContent()
        view.scrollToInitialPosition()
        popup.onEscape = { [weak self] in self?.close() }
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        popup.appearance = runtime.settings.value.theme == .system ? nil : NSAppearance(named: runtime.settings.value.theme == .dark ? .darkAqua : .aqua)
        source = button
        if let button = button as? NSButton {
            oldTooltip = button.toolTip
            button.toolTip = nil
        }
        current = capture
        axTemporarilyUnavailable = !dataAvailable
        axEnumerationIncomplete = dataAvailable && !enumerationComplete
        explicitOpen = explicit
        includesWindows = showWindows
        panel = popup; content = view
        popup.orderFront(nil)
        if explicit {
            NSApp.activate()
            popup.makeKey()
            if let first = view.cards.first { popup.makeFirstResponder(first.focusTarget) }
        }

        if showWindows && enumerationComplete { startImages(result.allWindows, instance: id, capture: capture, token: token) }
        if showWindows && panel != nil {
            if capture.memberIDs.count == 1 { listenerTask = Task { [weak self] in
                guard let self else { return }
                let listenerID = await self.runtime.accessibility.listen(id) { [weak self] in
                    Task { @MainActor [weak self] in self?.scheduleRefresh(instance: id, capture: capture) }
                }
                if Task.isCancelled || self.panel == nil || self.current?.button != capture.button {
                    await self.runtime.accessibility.stopListening(id, token: listenerID)
                    return
                }
                self.listening = (id, listenerID)
            } }
            snapshotTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let self, self.current?.button == capture.button,
                          self.runtime.valid(capture), self.panel != nil else { return }
                    self.scheduleRefresh(instance: id, capture: capture)
                }
            }
        }
    }

    private func scheduleRefresh(instance id: InstanceID, capture: ButtonCapture) {
        guard includesWindows, current?.button == capture.button, panel != nil, runtime.valid(capture) else { return }
        refreshRequest &+= 1
        let request = refreshRequest
        let token = generation
        Task { [weak self] in
            guard let self else { return }
            let latest = await self.enumerate(capture)
            guard !Task.isCancelled, self.refreshRequest == request, self.generation == token,
                  self.panel != nil, self.current?.button == capture.button, self.runtime.valid(capture) else { return }
            if !CGPreflightScreenCaptureAccess() {
                self.thumbnails.clear(); self.imageTask?.cancel(); self.content?.clearImages()
            }
            let recovered = self.axTemporarilyUnavailable || self.axEnumerationIncomplete
            let wasIncomplete = self.axEnumerationIncomplete
            self.axTemporarilyUnavailable = !latest.available
            self.axEnumerationIncomplete = !latest.complete
            guard let view = self.content else { return }
            if !latest.available {
                self.imageTask?.cancel(); view.clearImages()
                view.setDataUnavailable(true)
                view.setPermissionHint(allowImages: !view.listMode && self.runtime.settings.value.showWindowThumbnails,
                                       axTrusted: self.runtime.permissions.trusted)
                self.fitPreview(view)
                return
            }
            let changed = view.reconcile(latest.windows)
            view.updatePlacements(displays: self.connectedDisplays())
            view.setDataUnavailable(false)
            view.setEnumerationIncomplete(!latest.complete)
            view.setPermissionHint(allowImages: !view.listMode && self.runtime.settings.value.showWindowThumbnails,
                                   axTrusted: self.runtime.permissions.trusted)
            self.fitPreview(view)
            if (!latest.complete && (!wasIncomplete || changed)) || (latest.complete && (changed || recovered)) {
                self.generation = UUID(); self.imageTask?.cancel(); view.clearImages()
                if latest.complete { self.startImages(latest.allWindows, instance: id, capture: capture, token: self.generation) }
            }
        }
    }

    private func enumerate(_ capture: ButtonCapture) async -> (windows: [WindowReference], allWindows: [WindowReference], available: Bool, complete: Bool) {
        var all: [WindowReference] = []
        var available = false
        var complete = true
        for id in capture.memberIDs {
            switch await runtime.accessibility.windows(for: id) {
            case .windows(let values, let diagnostics):
                recordEnumeration(diagnostics, instance: id)
                all += values; available = true
                if diagnostics.status == .partial { complete = false }
            case .unavailable(let reason, let diagnostics):
                thumbnails.axUnavailable(instance: id, reason: reason, diagnostics: diagnostics)
                complete = false
            }
        }
        let visible = capture.window.map { target in all.filter { $0.identity == target.identity } } ?? all
        return (visible, all, available, complete)
    }

    private func recordEnumeration(_ diagnostics: AXEnumerationDiagnostics, instance: InstanceID) {
        guard diagnostics != lastEnumerationDiagnostics else { return }
        lastEnumerationDiagnostics = diagnostics
        thumbnails.axEnumeration(instance: instance, diagnostics: diagnostics)
    }

    private func startImages(_ windows: [WindowReference], instance: InstanceID, capture: ButtonCapture, token: UUID) {
        guard !windows.isEmpty, content?.listMode == false, runtime.settings.value.showWindowThumbnails else { return }
        imageTask?.cancel()
        imageTask = Task { [weak self] in
            guard let self else { return }
            for id in capture.memberIDs {
            let processWindows = windows.filter { $0.instance == id }
            guard !processWindows.isEmpty else { continue }
            await self.thumbnails.load(processWindows, instance: id, accessibility: self.runtime.accessibility,
                                       visibleIdentities: capture.window.map { [$0.identity] },
                                       stillCurrent: { [weak self] in
                guard let self else { return false }
                return self.generation == token && self.panel != nil && self.runtime.valid(capture)
            }, onImage: { [weak self] reference, image, cached in
                guard let self, self.generation == token else { return }
                self.content?.update(window: reference, image: image, cached: cached)
            }, onInvalidated: { [weak self] reference in
                guard let self, self.generation == token else { return }
                self.content?.clearImage(for: reference)
            })
            }
        }
    }

    private func select(_ window: WindowReference, capture: ButtonCapture) {
        close()
        Task { @MainActor [weak self] in
            guard let self, self.runtime.valid(capture), capture.memberIDs.contains(window.instance) && (capture.window == nil || capture.window?.identity == window.identity) else { return }
            let result = await self.runtime.accessibility.select(window)
            if result.outcome != .restored {
                self.runtime.notify(tr("Window unavailable", "Окно недоступно"), result.message)
            }
        }
    }

    private func operate(_ window: WindowReference, operation: WindowArrangement, capture: ButtonCapture) {
        Task { @MainActor [weak self] in
            guard let self, self.runtime.valid(capture), capture.memberIDs.contains(window.instance),
                  capture.window == nil || capture.window?.identity == window.identity else { return }
            guard case .windows(let windows, _) = await runtime.accessibility.windows(for: window.instance),
                  let latest = windows.first(where: { $0.identity == window.identity }), runtime.valid(capture) else {
                runtime.notify(tr("Window unavailable", "Окно недоступно")); return
            }
            guard let frame = latest.frame, !latest.isMinimized else {
                runtime.notify(tr("Restore the window before arranging it", "Восстановите окно перед размещением")); return
            }
            guard let display = WindowReservationGeometry.bestDisplay(for: frame, in: connectedDisplays()) else {
                runtime.notify(tr("Window display unavailable", "Монитор окна недоступен")); return
            }
            guard let target = operation.targetFrame(current: frame, workArea: display.available),
                  runtime.valid(capture), connectedDisplays().contains(where: { $0.id == display.id }) else { return }
            let changed = await runtime.accessibility.arrangeReservation(latest.instance, windowID: latest.id,
                expected: frame, target: target, identity: latest.identity, targetDisplayID: display.id)
            guard changed else {
                runtime.notify(tr("Could not arrange the selected window", "Не удалось разместить выбранное окно"),
                               tr("Its identity, geometry, display or available Accessibility actions changed.", "Изменилась идентичность, геометрия, монитор или доступные действия окна.")); return
            }
        }
    }

    private func fitPreview(_ view: WindowPreviewView) {
        guard let panel, content === view else { return }
        // Keep the popup anchored when the status footer or number of rows changes.
        var desired = place(size: view.preferredSize, near: source)
        if source == nil {
            let old = panel.frame
            let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? old
            desired.origin.x = max(visible.minX + 10, min(old.minX, visible.maxX - desired.width - 10))
            desired.origin.y = max(visible.minY + 8, min(old.minY, visible.maxY - desired.height - 8))
        }
        if panel.frame != desired { panel.setFrame(desired, display: true) }
        view.layoutContent()
    }

    private func connectedDisplays() -> [WindowReservationDisplay] {
        let screens = NSScreen.screens
        guard let primary = screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == CGMainDisplayID()
        }) else { return [] }
        let top = primary.frame.maxY
        func ax(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            let available = runtime.windowReservation.workArea(for: screen)
            return WindowReservationDisplay(id: id, frame: ax(screen.frame), visible: ax(screen.visibleFrame),
                                            available: ax(available), appKitAvailable: available)
        }
    }

    private func place(size: NSSize, near button: NSView?) -> NSRect {
        if let button, let window = button.window {
            let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
            let screen = window.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(buttonRect) }) ?? NSScreen.main
            let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
            let margin: CGFloat = 8
            let gap: CGFloat = 8
            let width = min(size.width, max(1, bounds.width - 20))
            let y = buttonRect.maxY + gap
            let height = min(size.height, max(0, bounds.maxY - margin - y))
            let x = max(bounds.minX + 10, min(buttonRect.midX - width / 2, bounds.maxX - width - 10))
            return NSRect(x: x, y: y, width: width, height: height)
        }
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let width = min(size.width, max(260, bounds.width - 20))
        let height = min(size.height, max(180, bounds.height - 20))
        let x = max(bounds.minX + 10, min(point.x - width / 2, bounds.maxX - width - 10))
        let above = point.y + 12
        let y = above + height < bounds.maxY - 8 ? above : max(bounds.minY + 8, point.y - height - 48)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

@MainActor
private final class WindowPreviewPanel: NSPanel {
    var onEscape: (() -> Void)?
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .popUpMenu
        isFloatingPanel = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        becomesKeyOnlyIfNeeded = true
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?(); return }
        if event.keyCode == 123 || event.keyCode == 126 {
            (contentView as? WindowPreviewView)?.focus(direction: -1, in: self)
            return
        }
        if event.keyCode == 124 || event.keyCode == 125 {
            (contentView as? WindowPreviewView)?.focus(direction: 1, in: self)
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class WindowPositionOverlay: NSView {
    var onArrange: ((WindowArrangement) -> Void)?
    var onPresentationChanged: ((Bool) -> Void)?
    var enabled = true {
        didSet {
            if !enabled {
                let wasInteractive = isInteractive
                selected = nil; pressed = nil
                if wasInteractive { onPresentationChanged?(false) }
            }
            needsDisplay = true
        }
    }
    var currentPlacement: CGRect? {
        didSet {
            guard oldValue != currentPlacement else { return }
            if isInteractive { onPresentationChanged?(false) }
            needsDisplay = true
        }
    }
    var isInteractive: Bool { selected != nil }
    private var selected: WindowArrangement?
    private var pressed: WindowArrangement?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        tracking = area; addTrackingArea(area)
    }
    // Keep the tracking and hit-test viewport stationary in both presentation modes.
    func setPointerLocation(_ point: CGPoint?, animated: Bool = true) {
        let wasInteractive = isInteractive
        selected = enabled ? point.flatMap { ScreenPositionSelector.arrangement(at: $0, in: bounds) } : nil
        if !isInteractive { pressed = nil }
        if wasInteractive != isInteractive { onPresentationChanged?(animated) }
        needsDisplay = true
    }
    private func pointerLocation(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) { setPointerLocation(pointerLocation(event)) }
    override func mouseExited(with event: NSEvent) { setPointerLocation(nil) }
    override func mouseDown(with event: NSEvent) {
        setPointerLocation(pointerLocation(event)); pressed = selected
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseUp(with event: NSEvent) {
        setPointerLocation(pointerLocation(event))
        defer { pressed = nil }
        if let target = selected, target == pressed { onArrange?(target) }
    }
    private func label(_ value: WindowArrangement) -> String {
        switch value {
        case .left: return tr("Left half", "Левая половина")
        case .right: return tr("Right half", "Правая половина")
        case .top: return tr("Top half", "Верхняя половина")
        case .bottom: return tr("Bottom half", "Нижняя половина")
        case .topLeft: return tr("Top left", "Верхняя левая")
        case .topRight: return tr("Top right", "Верхняя правая")
        case .bottomLeft: return tr("Bottom left", "Нижняя левая")
        case .bottomRight: return tr("Bottom right", "Нижняя правая")
        default: return tr("Maximize", "Развернуть")
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard enabled, isInteractive, bounds.width > 0, bounds.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).addClip()

        if let selected, let target = selected.targetFrame(current: bounds, workArea: bounds) {
            NSColor.black.withAlphaComponent(0.18).setFill(); NSBezierPath(rect: bounds).fill()
            NSColor.systemBlue.withAlphaComponent(0.50).setFill(); NSBezierPath(rect: target).fill()
        }

        let radius = ScreenPositionSelector.centerRadius(in: bounds)
        let halfBand = ScreenPositionSelector.halfBandWidth(in: bounds)
        // The two boundaries meet the circumference, never cross the center target.
        let reach = sqrt(max(0, radius * radius - halfBand * halfBand))
        let guides = NSBezierPath()
        for offset in [-halfBand, halfBand] {
            let y = bounds.midY + offset
            guides.move(to: NSPoint(x: bounds.minX, y: y))
            guides.line(to: NSPoint(x: bounds.midX - reach, y: y))
            guides.move(to: NSPoint(x: bounds.midX + reach, y: y))
            guides.line(to: NSPoint(x: bounds.maxX, y: y))
            let x = bounds.midX + offset
            guides.move(to: NSPoint(x: x, y: bounds.minY))
            guides.line(to: NSPoint(x: x, y: bounds.midY - reach))
            guides.move(to: NSPoint(x: x, y: bounds.midY + reach))
            guides.line(to: NSPoint(x: x, y: bounds.maxY))
        }
        let center = NSBezierPath(ovalIn: NSRect(x: bounds.midX-radius, y: bounds.midY-radius, width: radius*2, height: radius*2))
        NSColor.white.withAlphaComponent(selected == nil ? 0.08 : 0.28).setFill(); center.fill()
        // The center is a single click target with the same dashed boundary style.
        for path in [guides, center] {
            let pattern: [CGFloat] = [4, 3]
            pattern.withUnsafeBufferPointer { path.setLineDash($0.baseAddress, count: $0.count, phase: 0) }
            path.lineWidth = 2.5
            NSColor.black.withAlphaComponent(0.40).setStroke(); path.stroke()
            path.lineWidth = 1
            NSColor.white.withAlphaComponent(0.90).setStroke(); path.stroke()
        }

        guard let selected else { return }
        let title = label(selected) as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.white]
        let size = title.size(withAttributes: attrs)
        let badge = NSRect(x: max(0, (bounds.width-size.width-12)/2), y: bounds.height-18,
                           width: min(bounds.width,size.width+12), height: 17)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
        title.draw(at: NSPoint(x: badge.midX-size.width/2, y: badge.minY+2), withAttributes: attrs)
    }
}

@MainActor
private final class WindowPreviewContent: NSView {
    // The full-card selection button handles clicks on noninteractive decorations.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let overlay = super.hitTest(point) as? WindowPositionOverlay, overlay.enabled else { return nil }
        return overlay
    }
}

@MainActor
final class WindowPreviewCard: NSView {
    private(set) var windowReference: WindowReference
    private let selectControl = NSButton(frame: .zero)
    private let previewContent = WindowPreviewContent(frame: .zero)
    private let thumbnail = NSView(frame: .zero)
    private let picture = NSImageView()
    private let placement = WindowPositionOverlay(frame: .zero)
    private let titleField = NSTextField(labelWithString: "")
    private let stateField = NSTextField(labelWithString: "")
    private let showInstance: Bool
    private let listMode: Bool
    fileprivate var operation: ((WindowReference, WindowArrangement) -> Void)?
    var choose: ((WindowReference) -> Void)?
    var focusTarget: NSView { selectControl }
    static let thumbnailSize = NSSize(width: 256, height: 196)
    static let listSize = NSSize(width: 504, height: 72)
    init(_ reference: WindowReference, showInstance: Bool, listMode: Bool) {
        self.showInstance = showInstance; self.listMode = listMode
        windowReference = reference
        super.init(frame: NSRect(origin: .zero, size: listMode ? Self.listSize : Self.thumbnailSize))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = (reference.isFocused ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22) : NSColor.controlBackgroundColor).cgColor
        selectControl.frame = bounds
        selectControl.autoresizingMask = [.width, .height]
        selectControl.title = ""
        selectControl.isBordered = false
        selectControl.target = self
        selectControl.action = #selector(pick)
        selectControl.setAccessibilityRole(.button)
        addSubview(selectControl)
        // NSButton and NSView do not necessarily share the same vertical coordinate system.
        // Keep visual content out of the button and give the image and selector one viewport.
        previewContent.frame = bounds
        previewContent.autoresizingMask = [.width, .height]
        addSubview(previewContent)
        thumbnail.frame = listMode ? NSRect(x: 390, y: 6, width: 108, height: 60) :
            NSRect(x: 6, y: 50, width: 244, height: 140)
        previewContent.addSubview(thumbnail)
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 5
        thumbnail.layer?.masksToBounds = true
        picture.frame = thumbnail.bounds
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 2
        picture.layerContentsRedrawPolicy = .duringViewResize
        picture.image = NSRunningApplication(processIdentifier: windowReference.instance.pid)?.icon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.toolTip = tr("Thumbnail unavailable", "Миниатюра недоступна")
        titleField.frame = NSRect(x: 8, y: 27, width: 240, height: 20)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.stringValue = reference.title + (showInstance ? " — PID \(reference.instance.pid)" : "")
        stateField.frame = NSRect(x: 8, y: 7, width: 240, height: 17)
        stateField.font = .systemFont(ofSize: 11)
        stateField.textColor = .secondaryLabelColor
        stateField.stringValue = reference.isMinimized ? tr("Minimized", "Свёрнуто") : (reference.isFocused ? tr("Active", "Активно") : "")
        thumbnail.addSubview(picture)
        previewContent.addSubview(titleField)
        previewContent.addSubview(stateField)
        placement.frame = thumbnail.bounds
        placement.autoresizingMask = [.width, .height]
        placement.onArrange = { [weak self] value in
            guard let self else { return }
            self.operation?(self.windowReference, value)
        }
        thumbnail.addSubview(placement)
        placement.onPresentationChanged = { [weak self] animated in
            self?.updatePreviewPresentation(animated: animated)
        }
        if listMode {
            titleField.frame = NSRect(x: 8, y: 39, width: 374, height: 20)
            stateField.frame = NSRect(x: 8, y: 14, width: 374, height: 17)
        }
        updateControls(reference)
        selectControl.toolTip = reference.title
        selectControl.setAccessibilityLabel(reference.title + (reference.isMinimized ? tr(", minimized", ", свёрнуто") : "") + (reference.isFocused ? tr(", active", ", активно") : ""))
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func pick() { choose?(windowReference) }
    private func updatePreviewPresentation(animated: Bool) {
        let outline = placement.isInteractive
            ? placement.currentPlacement.flatMap {
                ScreenPositionSelector.placementOutline($0, in: placement.bounds, inset: 4)
            } : nil
        // AX and overlay coordinates start at the top; the containing AppKit view may not.
        let target = outline.map { placement.convert($0, to: thumbnail) } ?? thumbnail.bounds

        // The frame belongs to the image view itself, so it travels with the image during
        // animation. Its border is inset by Core Animation and cannot be clipped at an edge.
        thumbnail.effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbnail.layer?.backgroundColor = placement.isInteractive ? NSColor.controlBackgroundColor.cgColor : NSColor.clear.cgColor
            picture.layer?.borderColor = NSColor.systemGreen.cgColor
            picture.layer?.borderWidth = outline == nil ? 0 : 1.5
            CATransaction.commit()
        }

        guard picture.frame != target else { return }
        if animated && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                picture.animator().frame = target
            }
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                picture.animator().frame = target
            }
        }
    }
    private func updateControls(_ reference: WindowReference) {
        placement.enabled = reference.frame != nil && !reference.isMinimized
        if !placement.enabled { placement.currentPlacement = nil }
    }
    func updatePlacement(displays: [WindowReservationDisplay]) {
        guard placement.enabled, let frame = windowReference.frame,
              let display = WindowReservationGeometry.bestDisplay(for: frame, in: displays) else {
            placement.currentPlacement = nil
            return
        }
        placement.currentPlacement = ScreenPositionSelector.normalizedPlacement(window: frame, workArea: display.available)
    }
    func invalidatePlacement() {
        placement.enabled = false
        placement.currentPlacement = nil
    }
    func update(_ reference: WindowReference) {
        if reference.captureState != windowReference.captureState { clearImage() }
        windowReference = reference
        titleField.stringValue = reference.title + (showInstance ? " — PID \(reference.instance.pid)" : "")
        selectControl.toolTip = reference.title
        selectControl.setAccessibilityLabel(reference.title + (reference.isMinimized ? tr(", minimized", ", свёрнуто") : "") +
                                           (reference.isFocused ? tr(", active", ", активно") : ""))
        layer?.backgroundColor = (reference.isFocused ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22) : NSColor.controlBackgroundColor).cgColor
        stateField.stringValue = reference.isMinimized ? tr("Minimized", "Свёрнуто") : (reference.isFocused ? tr("Active", "Активно") : "")
        updateControls(reference)
    }
    func clearImage() {
        picture.image = NSRunningApplication(processIdentifier: windowReference.instance.pid)?.icon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        picture.toolTip = tr("Thumbnail unavailable", "Миниатюра недоступна")
        stateField.stringValue = windowReference.isMinimized ? tr("Minimized", "Свёрнуто") : (windowReference.isFocused ? tr("Active", "Активно") : "")
    }
    func show(_ image: NSImage, cached: Bool) {
        picture.image = image
        picture.toolTip = cached ? tr("Previously captured frame", "Предыдущий снимок") : nil
        if cached {
            stateField.stringValue = windowReference.isMinimized
                ? tr("Minimized · Previous frame", "Свёрнуто · Снимок")
                : tr("Previous frame", "Предыдущий кадр")
        }
        else { stateField.stringValue = windowReference.isMinimized ? tr("Minimized", "Свёрнуто") : (windowReference.isFocused ? tr("Active", "Активно") : "") }
    }
}

@MainActor
final class HoverResourceCard: NSView {
    var summary: ProcessResourceAggregate { didSet { updateAccessibility(); needsDisplay = true } }
    let style: ResourceCardStyle
    init(summary: ProcessResourceAggregate, style: ResourceCardStyle, frame: NSRect) {
        self.summary = summary; self.style = style
        super.init(frame: frame)
        setAccessibilityElement(true)
        updateAccessibility()
    }
    private func updateAccessibility() {
        let cpu = summary.cpuFraction(logicalCores: ProcessInfo.processInfo.activeProcessorCount).map { String(format: "%.1f%%", $0 * 100) } ?? "—"
        let ram = summary.rssBytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory) } ?? "—"
        setAccessibilityLabel("CPU: " + cpu + " · RAM (RSS): " + ram)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        ResourceCardRenderer.draw(summary, style: style, in: bounds, flipped: isFlipped)
    }
}

@MainActor
final class WindowPreviewView: NSView {
    private let header = NSTextField(labelWithString: "")
    private var resourceCard: HoverResourceCard?
    private let name: String
    private let showInstances: Bool
    let listMode: Bool
    private let showWindows: Bool
    private static let inset: CGFloat = 12
    private static let gap: CGFloat = 8
    var onOperation: ((WindowReference, WindowArrangement) -> Void)?
    private let info = NSTextField(labelWithString: "")
    private let permission = NSButton(title: "", target: nil, action: nil)
    private let scroll = NSScrollView()
    private let strip = NSView()
    private(set) var cards: [WindowPreviewCard] = []
    var onSelect: ((WindowReference) -> Void)?
    var onPermission: (() -> Void)?
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    init(name: String, windows: [WindowReference], information: String?, showInstances: Bool = false, listMode: Bool = false,
         showWindows: Bool = true, resources: ProcessResourceAggregate? = nil, resourceStyle: ResourceCardStyle = .compact) {
        self.name = name; self.showInstances = showInstances; self.listMode = listMode
        self.showWindows = showWindows
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 48))
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor
        let backdrop = NSVisualEffectView(frame: bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 12
        backdrop.layer?.masksToBounds = true
        backdrop.material = .popover
        backdrop.state = .active
        addSubview(backdrop)
        header.stringValue = showWindows ? name + " — " + String(windows.count) : name
        header.font = .boldSystemFont(ofSize: 13)
        header.lineBreakMode = .byTruncatingTail
        addSubview(header)
        if let resources {
            let card = HoverResourceCard(summary: resources, style: resourceStyle, frame: .zero)
            resourceCard = card; addSubview(card)
        }
        scroll.isHidden = !showWindows
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = !listMode
        scroll.hasVerticalScroller = listMode
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = strip
        addSubview(scroll)
        for window in windows { addCard(window) }
        info.font = .systemFont(ofSize: 12)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        info.stringValue = information ?? ""
        addSubview(info)
        permission.target = self; permission.action = #selector(permit)
        permission.isHidden = true
        addSubview(permission)
        setFrameSize(preferredSize)
        layoutContent()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var showsFooter: Bool { !permission.isHidden || !info.stringValue.isEmpty }
    private var showsCards: Bool { showWindows && !cards.isEmpty }
    private var cardAreaHeight: CGFloat {
        guard showsCards else { return 0 }
        if !listMode { return WindowPreviewCard.thumbnailSize.height }
        let count = CGFloat(min(6, cards.count))
        return count * WindowPreviewCard.listSize.height + (count - 1) * Self.gap
    }

    var preferredSize: NSSize {
        let count = CGFloat(min(3, max(1, cards.count)))
        let contentWidth = listMode ? WindowPreviewCard.listSize.width :
            count * WindowPreviewCard.thumbnailSize.width + (count - 1) * Self.gap
        let width = showsCards ? contentWidth + 2 * Self.inset : 280
        var height = 2 * Self.inset + 22
        if let resourceCard { height += Self.gap + CGFloat(resourceCard.style.cardHeight) }
        if showsCards { height += Self.gap + cardAreaHeight }
        if showsFooter { height += Self.gap + 28 }
        return NSSize(width: width, height: height)
    }

    func layoutContent() {
        let inset = Self.inset, gap = Self.gap
        let width = max(0, bounds.width - 2 * inset)
        var top = bounds.height - inset
        top -= 22
        header.frame = NSRect(x: inset, y: top, width: width, height: 22)
        if let resourceCard {
            let height = CGFloat(resourceCard.style.cardHeight)
            top -= gap + height
            resourceCard.frame = NSRect(x: inset, y: top, width: width, height: height)
        }
        let footerHeight: CGFloat = showsFooter ? 28 : 0
        let bottom = inset + (showsFooter ? footerHeight + gap : 0)
        info.isHidden = !permission.isHidden || info.stringValue.isEmpty
        info.frame = NSRect(x: inset, y: inset, width: width, height: footerHeight)
        permission.frame = info.frame
        scroll.isHidden = !showsCards
        scroll.frame = NSRect(x: inset, y: bottom, width: width, height: showsCards ? max(0, top - gap - bottom) : 0)
        layoutCards()
    }

    func scrollToInitialPosition() {
        if listMode {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, strip.frame.height - scroll.contentSize.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func updateResources(_ summary: ProcessResourceAggregate?) {
        if let summary { resourceCard?.summary = summary }
    }
    func setPermissionHint(allowImages: Bool, axTrusted: Bool) {
        permission.isHidden = true
        if !axTrusted {
            permission.title = tr("Enable Accessibility…", "Включить Универсальный доступ…")
        } else if allowImages && !CGPreflightScreenCaptureAccess() {
            permission.title = tr("Allow window thumbnails…", "Разрешить миниатюры окон…")
        } else { return }
        permission.isHidden = false
    }
    private func addCard(_ window: WindowReference) {
        let card = WindowPreviewCard(window, showInstance: showInstances, listMode: listMode)
        card.choose = { [weak self] value in self?.onSelect?(value) }
        card.operation = { [weak self] value, operation in self?.onOperation?(value, operation) }
        strip.addSubview(card); cards.append(card)
    }
    private func layoutCards() {
        let size = listMode ? WindowPreviewCard.listSize : WindowPreviewCard.thumbnailSize
        let count = CGFloat(max(1, cards.count)), gap = Self.gap
        strip.setFrameSize(listMode ? NSSize(width: size.width, height: count * size.height + (count - 1) * gap) :
            NSSize(width: count * size.width + (count - 1) * gap, height: size.height))
        for (index, card) in cards.enumerated() {
            card.frame.origin = listMode ? NSPoint(x: 0, y: CGFloat(cards.count - 1 - index) * (size.height + gap)) :
                NSPoint(x: CGFloat(index) * (size.width + gap), y: 0)
        }
    }
    /// Returns true when a fresh thumbnail association is required.
    @discardableResult func reconcile(_ windows: [WindowReference]) -> Bool {
        let oldIDs = Set(cards.map { $0.windowReference.id })
        let updatedByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        let updatedIDs = Set(windows.map(\.id))
        let staleAssociation = oldIDs != updatedIDs || cards.contains { card in
            guard let current = updatedByID[card.windowReference.id] else { return true }
            return current.captureState != card.windowReference.captureState
        }
        for card in cards where !updatedIDs.contains(card.windowReference.id) { card.removeFromSuperview() }
        cards.removeAll { !updatedIDs.contains($0.windowReference.id) }
        for card in cards {
            if let latest = updatedByID[card.windowReference.id] { card.update(latest) }
        }
        for window in windows where !cards.contains(where: { $0.windowReference.id == window.id }) { addCard(window) }
        layoutCards()
        header.stringValue = name + " — " + String(cards.count)
        info.stringValue = cards.isEmpty ? tr("No manageable windows", "Нет управляемых окон") : ""
        return staleAssociation
    }
    func focus(direction: Int, in panel: NSWindow) {
        guard !cards.isEmpty else { return }
        let index = cards.firstIndex(where: { $0.focusTarget === panel.firstResponder }) ?? (direction > 0 ? -1 : cards.count)
        let next = max(0, min(cards.count - 1, index + direction))
        let card = cards[next]
        panel.makeFirstResponder(card.focusTarget)
        card.scrollToVisible(card.bounds)
    }
    func clearImages() { for card in cards { card.clearImage() } }
    func clearImage(for reference: WindowReference) {
        cards.first(where: { $0.windowReference.captureState == reference.captureState })?.clearImage()
    }
    func updatePlacements(displays: [WindowReservationDisplay]) {
        for card in cards { card.updatePlacement(displays: displays) }
    }
    func setDataUnavailable(_ unavailable: Bool) {
        if unavailable { for card in cards { card.invalidatePlacement() } }
        info.stringValue = unavailable ? tr("Window data temporarily unavailable; retrying…", "Данные окон временно недоступны; повторяем…") :
            (cards.isEmpty ? tr("No manageable windows", "Нет управляемых окон") : "")
    }
    func setEnumerationIncomplete(_ incomplete: Bool) {
        info.stringValue = incomplete
            ? tr("Some windows are unavailable; thumbnails are withheld.", "Часть окон недоступна; миниатюры временно скрыты.")
            : (cards.isEmpty ? tr("No manageable windows", "Нет управляемых окон") : "")
    }
    func update(window reference: WindowReference, image: NSImage, cached: Bool) {
        guard let card = cards.first(where: { $0.windowReference.identity == reference.identity }),
              card.windowReference.captureState == reference.captureState else { return }
        card.show(image, cached: cached)
    }
    @objc private func permit() { onPermission?() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

@MainActor
private final class WindowThumbnailService {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "app.wmac.WMac", category: "WindowPreviews")
    private let diagnosticsEnabled = ProcessInfo.processInfo.arguments.contains("--window-diagnostics") ||
        ProcessInfo.processInfo.environment["WMAC_WINDOW_DIAGNOSTICS"] == "1"
    private let diagnosticTitlesEnabled = ProcessInfo.processInfo.environment["WMAC_WINDOW_DIAGNOSTICS_TITLES"] == "1"
    private struct Key: Hashable {
        let identity: WindowIdentity
        let revision: UInt64
        let graphics: CGWindowID
        let frame: [Int]
    }
    private struct GraphicsSnapshot {
        let windows: [GraphicalWindow]
        let available: Bool
    }
    private var cache = WindowThumbnailCache<NSImage, Key>(byteLimit: 64 * 1024 * 1024)
    private var matchHistories: [InstanceID: WindowMatchHistory] = [:]
    private var cacheEpoch: UInt64 = 0
    private var inFlight = Set<WindowIdentity>()
    private var activeCaptures = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func diagnose(_ code: String, window: WindowReference? = nil,
                          candidates: [CGWindowID] = [], detail: String = "") {
        guard diagnosticsEnabled else { return }
        let identity = window.map {
            let frame = $0.frame.map { "(\($0.minX),\($0.minY),\($0.width),\($0.height))" } ?? "unknown"
            let title = diagnosticTitlesEnabled ? $0.title : "<redacted>"
            return "pid=\($0.instance.pid) start=\($0.instance.startDate.timeIntervalSince1970) ax=\($0.id) lifecycle=\($0.lifecycle) revision=\($0.stateRevision) role=\($0.role ?? "?") subrole=\($0.subrole ?? "?") title=\(title) frame=\(frame) minimized=\($0.isMinimized)"
        } ?? ""
        logger.info("windowIdentity code=\(code, privacy: .public) \(identity, privacy: .public) candidates=\(String(describing: candidates), privacy: .public) \(detail, privacy: .public)")
    }

    func axEnumeration(instance: InstanceID, diagnostics: AXEnumerationDiagnostics) {
        let listed = diagnostics.listedElements.map { String($0) } ?? "unknown"
        let failedAttribute = diagnostics.failedAttribute ?? "none"
        let error = diagnostics.axError.map { String($0) } ?? "none"
        let reason = diagnostics.failureReason ?? "none"
        diagnose("axEnumeration", detail: "pid=\(instance.pid) start=\(instance.startDate.timeIntervalSince1970) status=\(diagnostics.status.rawValue) listed=\(listed) inspected=\(diagnostics.inspectedElements) confirmed=\(diagnostics.confirmedElements) skipped=\(diagnostics.skippedElements) failedAttribute=\(failedAttribute) axError=\(error) reason=\(reason)")
        for issue in diagnostics.issues {
            let failures = issue.failures.map { "\($0.attribute):AX \($0.code)" }.joined(separator: ",")
            let role = issue.role ?? "unavailable"
            let subrole = issue.subrole ?? "unavailable"
            let minimized = issue.minimized.map { String($0) } ?? "unavailable"
            let canMinimize = issue.canMinimize.map { String($0) } ?? "unavailable"
            diagnose("axElement", detail: "pid=\(instance.pid) start=\(instance.startDate.timeIntervalSince1970) index=\(issue.index) included=\(issue.included) reason=\(issue.reason) attributes=\(failures.isEmpty ? "none" : failures) role=\(role) subrole=\(subrole) titleReadable=\(issue.titleReadable) minimized=\(minimized) positionReadable=\(issue.positionReadable) sizeReadable=\(issue.sizeReadable) canMinimize=\(canMinimize)")
        }
    }

    func axUnavailable(instance: InstanceID, reason: String, diagnostics: AXEnumerationDiagnostics?) {
        if let diagnostics {
            axEnumeration(instance: instance, diagnostics: diagnostics)
            diagnose("axEnumerationUnavailable", detail: "pid=\(instance.pid) start=\(instance.startDate.timeIntervalSince1970) status=unavailable reason=\(reason)")
        } else {
            diagnose("axEnumerationUnavailable", detail: "pid=\(instance.pid) start=\(instance.startDate.timeIntervalSince1970) status=unavailable inspected=unknown confirmed=unknown skipped=unknown reason=\(reason)")
        }
    }

    private func acquire() async {
        if activeCaptures < 2 { activeCaptures += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func release() {
        if waiting.isEmpty { activeCaptures -= 1 }
        else { waiting.removeFirst().resume() }
    }
    func clear() {
        if cache.bytes > 0 { diagnose("cacheInvalidated", detail: "reason=explicitOrUnavailable") }
        cacheEpoch &+= 1
        cache.clear()
        matchHistories.removeAll()
    }
    func purge(live: Set<InstanceID>) {
        cache.purge(live: live)
        matchHistories = matchHistories.filter { live.contains($0.key) }
    }
    func reconcile(instance: InstanceID, windows: [WindowReference]) {
        cache.reconcile(instance: instance, windows: Set(windows.map(\.identity)))
        var history = matchHistories[instance, default: WindowMatchHistory()]
        history.reconcile(instance: instance, windows: windows)
        matchHistories[instance] = history
    }
    func oldest(in windows: [WindowReference]) -> WindowReference? {
        windows.min { (cache.last($0.identity)?.date ?? .distantPast) < (cache.last($1.identity)?.date ?? .distantPast) }
    }
    func recentlyCaptured(_ window: WindowReference) -> Bool {
        guard let entry = cache.last(window.identity) else { return false }
        return Date().timeIntervalSince(entry.date) < 10
    }

    private func processIsCurrent(_ instance: InstanceID) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: instance.pid), !app.isTerminated else { return false }
        return ProcessLifetime.startDate(for: app) == instance.startDate
    }

    private func graphics(for instance: InstanceID, from available: [SCWindow]) async -> GraphicsSnapshot {
        // AXPosition and kCGWindowBounds share global top-left screen coordinates;
        // SCWindow.frame is not used for matching (particularly on secondary displays).
        let bounds = await Task.detached(priority: .utility) {
            Self.globalWindowBounds(processID: instance.pid)
        }.value
        guard let bounds else { return GraphicsSnapshot(windows: [], available: false) }
        let windows: [GraphicalWindow] = available.compactMap { source -> GraphicalWindow? in
            guard let frame = bounds[source.windowID] else { return nil }
            return GraphicalWindow(id: source.windowID, title: source.title ?? "", frame: frame,
                                   processID: source.owningApplication?.processID)
        }
        return GraphicsSnapshot(windows: windows, available: true)
    }

    // Every asynchronous result, including a cache hit, requires a *fresh* AX
    // read and a fresh graphical candidate set. A timeout is NOT an empty set.
    // There is no suspension between the final check and publishing the image.
    private func currentlyConfirmed(_ resolution: GraphicsResolution, graphicsID: CGWindowID,
                                    baseline: [WindowReference], instance: InstanceID,
                                    accessibility: AccessibilityService,
                                    stillCurrent: @MainActor () -> Bool) async -> Bool {
        guard stillCurrent(), !Task.isCancelled, processIsCurrent(instance),
              CGPreflightScreenCaptureAccess() else { return false }
        let refreshed = await accessibility.windows(for: instance)
        if case .windows(_, let diagnostics) = refreshed, diagnostics.status == .partial {
            axEnumeration(instance: instance, diagnostics: diagnostics)
        }
        guard case .windows(let latest, let diagnostics) = refreshed,
              diagnostics.status != .partial, latest.count == baseline.count,
              Set(latest.map(\.identity)) == Set(baseline.map(\.identity)),
              let current = latest.first(where: { $0.identity == resolution.identity }),
              current.stateRevision == resolution.observedRevision else {
            diagnose("staleAXState", window: baseline.first(where: { $0.identity == resolution.identity }))
            return false
        }
        let updatedGraphics: [SCWindow]
        do {
            updatedGraphics = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                .windows.filter { $0.owningApplication?.processID == instance.pid }
        } catch {
            diagnose("graphicsEnumerationUnavailable", window: current)
            return false
        }
        guard stillCurrent(), !Task.isCancelled, processIsCurrent(instance) else { return false }
        let graphics = await graphics(for: instance, from: updatedGraphics)
        guard graphics.available else {
            diagnose("graphicsEnumerationUnavailable", window: current)
            return false
        }
        var history = matchHistories[instance, default: WindowMatchHistory()]
        let latestMatches = history.resolve(instance: instance, windows: latest, to: graphics.windows,
                                             inventoryComplete: true, sourcesAvailable: true)
        matchHistories[instance] = history
        guard let decision = latestMatches[current.id],
              decision.identity == resolution.identity,
              decision.observedRevision == resolution.observedRevision,
              decision.status == .confirmedGraphicsMatch(graphicsID),
              updatedGraphics.contains(where: { $0.windowID == graphicsID }),
              stillCurrent(), !Task.isCancelled, processIsCurrent(instance) else {
            diagnose("graphicsMatchChanged", window: current, candidates: [graphicsID])
            return false
        }
        return CGPreflightScreenCaptureAccess()
    }

    func load(_ windows: [WindowReference], instance: InstanceID,
              accessibility: AccessibilityService,
              visibleIdentities: Set<WindowIdentity>? = nil,
              stillCurrent: @escaping @MainActor () -> Bool,
              onImage: @escaping @MainActor (WindowReference, NSImage, Bool) -> Void,
              onInvalidated: @escaping @MainActor (WindowReference) -> Void) async {
        guard CGPreflightScreenCaptureAccess() else {
            for window in windows {
                diagnose("screenRecordingPermissionMissing", window: window)
                onInvalidated(window)
            }
            return
        }
        guard stillCurrent(), !Task.isCancelled, processIsCurrent(instance) else { return }
        let epoch = cacheEpoch
        reconcile(instance: instance, windows: windows)
        let targets = windows.filter { visibleIdentities?.contains($0.identity) ?? true }
        // The caller has just completed an AX inventory. Historical pixels were
        // independently confirmed at capture time; they are not a fresh CG match.
        for window in targets {
            if let saved = cache.last(window.identity) {
                onImage(window, saved.frame, true)
            }
        }
        let pending = targets.filter { !$0.isMinimized || cache.last($0.identity) == nil }
        guard !pending.isEmpty else { return }
        let started = Date()
        let available: [SCWindow]
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            available = content.windows.filter { $0.owningApplication?.processID == instance.pid }
        } catch {
            logger.error("ScreenCaptureKit window enumeration failed for process \(instance.pid): \(error.localizedDescription, privacy: .private)")
            for window in pending {
                diagnose("graphicsEnumerationUnavailable", window: window)
                if cache.last(window.identity) == nil { onInvalidated(window) }
            }
            return
        }
        guard stillCurrent(), processIsCurrent(instance) else { return }
        let graphics = await graphics(for: instance, from: available)
        guard graphics.available else {
            for window in pending {
                diagnose("graphicsEnumerationUnavailable", window: window, detail: "source=CoreGraphics")
                if cache.last(window.identity) == nil { onInvalidated(window) }
            }
            return
        }
        var history = matchHistories[instance, default: WindowMatchHistory()]
        let resolutions = history.resolve(instance: instance, windows: windows, to: graphics.windows,
                                           inventoryComplete: true, sourcesAvailable: true)
        matchHistories[instance] = history
        diagnose("resolutionCompleted", detail: "pid=\(instance.pid) windows=\(windows.count) graphics=\(graphics.windows.count) elapsedMs=\(Int(Date().timeIntervalSince(started) * 1000))")

        for window in pending {
            guard !Task.isCancelled, stillCurrent(), processIsCurrent(instance), epoch == cacheEpoch,
                  CGPreflightScreenCaptureAccess() else { return }
            guard let decision = resolutions[window.id],
                  decision.identity == window.identity,
                  decision.observedRevision == window.stateRevision else { continue }
            diagnose(decision.reason.rawValue, window: window, candidates: decision.candidateIDs,
                     detail: "outcome=\(String(describing: decision.status)) association=\(decision.associationGeneration)")
            guard case .confirmedGraphicsMatch(let graphicsID) = decision.status,
                  let source = available.first(where: { $0.windowID == graphicsID }) else {
                if cache.last(window.identity) == nil { onInvalidated(window) }
                continue
            }

            let frame = graphics.windows.first(where: { $0.id == graphicsID })?.frame ?? source.frame
            let key = Key(identity: window.identity, revision: window.stateRevision, graphics: graphicsID,
                          frame: [Int(frame.minX.rounded()), Int(frame.minY.rounded()),
                                  Int(frame.width.rounded()), Int(frame.height.rounded())])
            if let saved = cache.fresh(window.identity, key: key) {
                if await currentlyConfirmed(decision, graphicsID: graphicsID, baseline: windows,
                                            instance: instance, accessibility: accessibility, stillCurrent: stillCurrent) {
                    diagnose("captureCacheHit", window: window, candidates: [graphicsID])
                    onImage(window, saved.frame, true)
                } else {
                    onInvalidated(window)
                    continue
                }
            }
            guard stillCurrent(), !Task.isCancelled, processIsCurrent(instance),
                  epoch == cacheEpoch, CGPreflightScreenCaptureAccess() else { return }
            guard inFlight.insert(window.identity).inserted else { continue }
            defer { inFlight.remove(window.identity) }
            let config = SCStreamConfiguration()
            let scale = min(440 / max(source.frame.width, 1), 280 / max(source.frame.height, 1), 1)
            config.width = max(1, Int(source.frame.width * scale))
            config.height = max(1, Int(source.frame.height * scale))
            await acquire()
            guard stillCurrent(), !Task.isCancelled, processIsCurrent(instance),
                  epoch == cacheEpoch, CGPreflightScreenCaptureAccess() else { release(); return }
            let captureStarted = Date()
            diagnose("captureStarted", window: window, candidates: [graphicsID])
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config)
                release()
                guard await currentlyConfirmed(decision, graphicsID: graphicsID, baseline: windows,
                                               instance: instance, accessibility: accessibility, stillCurrent: stillCurrent) else {
                    diagnose("captureDiscardedStale", window: window, candidates: [graphicsID])
                    onInvalidated(window)
                    continue
                }
                guard epoch == cacheEpoch, CGPreflightScreenCaptureAccess(), stillCurrent(), !Task.isCancelled else { continue }
                guard Self.usable(image) else {
                    diagnose("captureEmpty", window: window, candidates: [graphicsID])
                    if cache.last(window.identity) == nil { onInvalidated(window) }
                    continue
                }
                let picture = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height)))
                let bytes = image.width * image.height * 4
                cache.store(picture, identity: window.identity, key: key, bytes: bytes)
                diagnose("captureSucceeded", window: window, candidates: [graphicsID],
                         detail: "elapsedMs=\(Int(Date().timeIntervalSince(captureStarted) * 1000))")
                onImage(window, picture, false)
            } catch {
                release()
                logger.error("ScreenCaptureKit capture failed for process \(instance.pid), AX window \(window.id.uuidString, privacy: .public), graphics window \(graphicsID): \(error.localizedDescription, privacy: .private)")
                diagnose("captureFailed", window: window, candidates: [graphicsID],
                         detail: "elapsedMs=\(Int(Date().timeIntervalSince(captureStarted) * 1000))")
                if cache.last(window.identity) == nil { onInvalidated(window) }
            }
        }
    }

    // Reject empty/transparent and entirely black frames, which can occur
    // during minimize animations. A genuinely black window may use its prior
    // frame instead; never infer identity from pixel contents.
    private nonisolated static func usable(_ image: CGImage) -> Bool {
        guard image.width > 1, image.height > 1 else { return false }
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        return pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: 8, height: 8,
                                          bitsPerComponent: 8, bytesPerRow: 32,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                              CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return stride(from: 0, to: raw.count, by: 4).contains {
                raw[$0 + 3] > 0 && (raw[$0] > 0 || raw[$0 + 1] > 0 || raw[$0 + 2] > 0)
            }
        }
    }

    private nonisolated static func globalWindowBounds(processID: pid_t) -> [CGWindowID: CGRect]? {
        guard let entries = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var boundsByID: [CGWindowID: CGRect] = [:]
        for entry in entries {
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  let number = entry[kCGWindowNumber as String] as? NSNumber,
                  let dictionary = entry[kCGWindowBounds as String] as? NSDictionary else { continue }
            var frame = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(dictionary as CFDictionary, &frame),
                  frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0 else { continue }
            boundsByID[CGWindowID(number.uint32Value)] = frame
        }
        return boundsByID
    }

}
