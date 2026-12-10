import AppKit

@MainActor final class TaskbarPanel: NSPanel {
    let bar: TaskbarView
    init(runtime: TaskbarDelegate) {
        bar = TaskbarView(runtime: runtime)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false; isFloatingPanel = true; level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenNone, .stationary, .ignoresCycle]
        hidesOnDeactivate = false; isOpaque = false; backgroundColor = .clear; hasShadow = true
        acceptsMouseMovedEvents = true
        contentView = bar; setAccessibilityLabel("WMac!")
    }
    override func close() { bar.stopMonitoring(); super.close() }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
@MainActor final class TaskbarView: NSView {
    unowned let runtime: TaskbarDelegate
    let scroll = NSScrollView()
    let content = NSView()
    let clock = NSTextField(labelWithString: "")
    let applications = NSButton(title: "", target: nil, action: nil)
    let controls = NSButton(title: "W", target: nil, action: nil)
    let previous = NSButton(title: "‹", target: nil, action: nil)
    let next = NSButton(title: "›", target: nil, action: nil)
    private let backdrop = NSVisualEffectView()
    let launcherTile = NSView()
    let utilitiesTile = NSView()
    private let utilityDivider = NSView()
    private lazy var launcherSymbol = NSImage(systemSymbolName: "square.grid.2x2",
        accessibilityDescription: tr("Applications", "Приложения"))
    private var launcherImages: [CGFloat: NSImage] = [:]
    private var displayedLauncherSymbolSize: CGFloat = 0
    private var buttons: [TaskbarButtonID: ProcessButton] = [:]
    private let insertionMarker = NSView()
    private var applicationItemPitch: CGFloat = 44
    private var orderedIDs: [TaskbarButtonID] = []
    private var pointerX: CGFloat?
    private var strength: CGFloat = 0
    private var animation: Task<Void, Never>?
    private var tracking: NSTrackingArea?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var scrollObserver: NSObjectProtocol?
    private weak var hovered: ProcessButton?
    private var suspended = false
    private var menuDepth = 0
    private var panelHeight: CGFloat { CGFloat(runtime.settings.value.effectivePanelHeight) }
    private var baseHeight: CGFloat { CGFloat(runtime.settings.value.height) }
    private var baseSize: CGFloat { CGFloat(DockMagnificationLayout.baseSize(panelHeight: Double(baseHeight))) }
    private var enabled: Bool { runtime.settings.value.magnificationEnabled }
    private var textButtons: Bool { runtime.settings.value.buttonStyle != .iconsOnly }
    private var itemWidth: CGFloat {
        let normal = textButtons ? CGFloat(runtime.settings.value.maximumButtonWidth) : max(36, baseSize + 4)
        return normal
    }
    private var barRect: NSRect { NSRect(x: 0, y: 0, width: bounds.width, height: panelHeight) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(tracking!)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        guard window != nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged]) { [weak self] event in
            self?.pointerMoved(); return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged]) { [weak self] _ in
            // AppKit delivers event monitor handlers on the main thread.
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
    }
    override func mouseMoved(with event: NSEvent) { pointerMoved() }
    override func mouseEntered(with event: NSEvent) { pointerMoved() }
    override func mouseExited(with event: NSEvent) { pointerMoved() }
    private func pointerMoved() {
        guard let window, window.isVisible else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        updateClickThrough()
        updateMagnification(at: point)
    }
    /// Accepts coordinates in the original panel space, independent of button frames.
    func updateMagnification(at point: NSPoint) {
        guard menuDepth == 0, !suspended else { return }
        let icon = orderedIDs.compactMap { buttons[$0] }.first { !$0.isHidden && $0.convert($0.bounds, to: self).contains(point) }
        let inApps = scroll.frame.contains(point) || (enabled && icon != nil)
        if inApps || serviceContains(point) {
            pointerX = point.x
            setStrength(1)
            updateGeometry()
        } else if !runtime.previews.holdsMagnification(in: self) {
            setStrength(0)
        }
        if hovered !== icon {
            if let hovered { runtime.previews.exited(hovered) }
            hovered = icon
            icon?.previewEntered()
        }
    }
    func previewClosed() { pointerMoved() }
    func beginMenu() { menuDepth += 1; animation?.cancel(); animation = nil }
    func endMenu() { menuDepth = max(0, menuDepth - 1); pointerMoved() }
    func suspendMagnification(_ value: Bool) {
        suspended = value
        if value { animation?.cancel(); animation = nil; strength = 0; pointerX = nil; updateGeometry() }
        else { pointerMoved() }
    }
    private func setStrength(_ target: CGFloat) {
        guard enabled else { animation?.cancel(); animation = nil; strength = 0; return }
        // Do not restart the same transition, but always cancel an opposite one,
        // including a rapid reversal before its first animation frame.
        if animationTarget == target, animation != nil { return }
        animation?.cancel(); animation = nil; animationTarget = target
        guard strength != target else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            strength = target; updateGeometry(); animation = nil; return
        }
        let start = strength
        animation = Task { @MainActor [weak self] in
            let began = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled, let self {
                let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.12)
                let eased = t * t * (3 - 2 * t)
                self.strength = start + (target - start) * eased
                self.updateGeometry()
                if t >= 1 { self.animation = nil; break }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
    private var animationTarget: CGFloat = 0
    private var documentPadding: CGFloat {
        enabled && !previous.isHidden ? min(96, scroll.frame.width / 4) : 0
    }
    func stopMonitoring() {
        animation?.cancel(); animation = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver); self.scrollObserver = nil }
    }
    private func updateClickThrough() {
        guard let window else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        window.ignoresMouseEvents = !acceptsPointer(at: point)
    }
    private func serviceContains(_ point: NSPoint) -> Bool {
        applications.frame.contains(point) || controls.frame.contains(point) ||
            clock.frame.contains(point) || (barRect.contains(point) && utilitiesTile.frame.contains(point))
    }
    func acceptsPointer(at point: NSPoint) -> Bool {
        !enabled || barRect.contains(point) || serviceContains(point) || buttons.values.contains {
            !$0.isHidden && $0.convert($0.bounds, to: self).contains(point)
        }
    }
    func applyOpacity(_ opacity: Double) {
        // Tint the backing material only; text, icons and hit targets stay opaque.
        backdrop.alphaValue = opacity
    }
    init(runtime: TaskbarDelegate) {
        self.runtime = runtime; super.init(frame: .zero)
        registerForDraggedTypes([.fileURL, buttonDragType])
        backdrop.frame = barRect
        backdrop.wantsLayer = true; backdrop.layer?.cornerRadius = 12; backdrop.layer?.masksToBounds = true
        backdrop.material = .hudWindow; backdrop.blendingMode = .behindWindow; backdrop.state = .active
        addSubview(backdrop)
        wantsLayer = true; layer?.cornerRadius = 12; layer?.masksToBounds = false
        scroll.drawsBackground = false; scroll.documentView = content; scroll.hasHorizontalScroller = false; scroll.horizontalScrollElasticity = .allowed
        addSubview(scroll)
        for tile in [launcherTile, utilitiesTile, utilityDivider] {
            tile.wantsLayer = true; addSubview(tile)
        }
        addSubview(clock)
        insertionMarker.wantsLayer = true
        insertionMarker.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        insertionMarker.isHidden = true
        addSubview(insertionMarker)
        for button in [applications, controls, previous, next] { button.bezelStyle = .texturedRounded; button.target = self; addSubview(button) }
        for button in [applications, controls] { button.isBordered = false }
        applications.imagePosition = .imageOnly
        applications.imageScaling = .scaleProportionallyDown
        applications.action = #selector(showApplications); applications.toolTip = tr("Applications", "Приложения")
        applications.setAccessibilityLabel(tr("Applications", "Приложения"))
        controls.action = #selector(showControls); controls.setAccessibilityLabel(tr("WMac controls", "Управление WMac"))
        previous.action = #selector(back); previous.setAccessibilityLabel(tr("Scroll applications left", "Прокрутить приложения влево"))
        next.action = #selector(forward); next.setAccessibilityLabel(tr("Scroll applications right", "Прокрутить приложения вправо"))
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGeometry() }
        }
        clock.alignment = .center; clock.maximumNumberOfLines = 2
        updateServiceAppearance()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); place(); updateGeometry() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateServiceAppearance()
    }
    private func updateServiceAppearance() {
        // Resolve against the panel, not the HUD material (which can use a different appearance).
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        // A light wash over the existing HUD backdrop, not a second opaque surface.
        let fill = NSColor(calibratedWhite: 1, alpha: dark ? 0.12 : 0.16)
        let foreground = NSColor(calibratedWhite: dark ? 0.96 : 0.13, alpha: 1)
        let divider = foreground.withAlphaComponent(0.18)
        for tile in [launcherTile, utilitiesTile] {
            tile.layer?.backgroundColor = fill.cgColor
            tile.layer?.borderWidth = 0
        }
        utilityDivider.layer?.backgroundColor = divider.cgColor
        applications.contentTintColor = foreground
        controls.contentTintColor = foreground
        controls.attributedTitle = NSAttributedString(string: "W", attributes: [
            .font: controls.font ?? NSFont.systemFont(ofSize: 22, weight: .semibold),
            .foregroundColor: foreground
        ])
        clock.textColor = foreground
    }
    func render(_ snapshot: TaskbarSnapshot) {
        let ids = Set(snapshot.buttons.map(\.id))
        for (id, button) in buttons where !ids.contains(id) { button.removeFromSuperview(); buttons[id] = nil }
        orderedIDs = snapshot.buttons.map(\.id)
        for value in snapshot.buttons {
            let button = buttons[value.id] ?? ProcessButton(runtime: runtime)
            buttons[value.id] = button
            let parent = enabled ? self : content
            if button.superview !== parent { button.removeFromSuperview(); parent.addSubview(button) }
            button.update(value)
        }
        let now = Date()
        let format = DateFormatter(); format.timeStyle = .short
        let time = format.string(from: now)
        format.timeStyle = .none; format.dateStyle = .short
        clock.stringValue = time + "\n" + format.string(from: now)
        place(); updateGeometry()
    }
    func updateResourceIndicators() { for button in buttons.values { button.updateResources() } }
    func anchor(for capture: ButtonCapture) -> NSView? { buttons[capture.button] }
    private func place() {
        backdrop.frame = barRect
        applicationItemPitch = max(44, itemWidth + 4)
        let width = CGFloat(orderedIDs.count) * applicationItemPitch
        let regions = PanelRegions(width: bounds.width, contentWidth: width, height: panelHeight, baseHeight: baseHeight)
        scroll.frame = regions.apps; previous.frame = regions.previous; next.frame = regions.next
        previous.isHidden = !regions.overflow; next.isHidden = !regions.overflow
        // Give overflow rows room for a useful wave while retaining scroll access
        // to the very first and last item.
        let padding: CGFloat = enabled && regions.overflow ? min(96, scroll.frame.width / 4) : 0
        scroll.horizontalScrollElasticity = enabled ? .none : .allowed
        content.setFrameSize(NSSize(width: width + padding * 2, height: max(36, panelHeight - 4)))
        let limit = max(0, content.frame.width - scroll.contentSize.width)
        if scroll.contentView.bounds.minX > limit { scroll.contentView.scroll(to: NSPoint(x: limit, y: 0)) }
        if !enabled {
            animation?.cancel(); animation = nil; strength = 0; pointerX = nil
            window?.ignoresMouseEvents = false
        }
    }
    private func updateServiceGeometry(_ geometry: ServiceMagnificationLayout, regions: PanelRegions) {
        launcherTile.frame = geometry.launcher
        utilitiesTile.frame = geometry.utilities
        for tile in [launcherTile, utilitiesTile] { tile.layer?.cornerRadius = tile.bounds.height / 4 }
        applications.frame = geometry.launcher
        controls.frame = geometry.controls
        let dividerHeight = min(geometry.clock.height, geometry.controls.height) - 14
        utilityDivider.frame = NSRect(x: geometry.controls.minX - 2, y: geometry.controls.minY + 7,
                                      width: 1, height: max(0, dividerHeight))

        let launcherSize = (regions.symbolSize * geometry.launcherScale).rounded()
        if displayedLauncherSymbolSize != launcherSize {
            if launcherImages[launcherSize] == nil {
                launcherImages[launcherSize] = launcherSymbol?.withSymbolConfiguration(
                    .init(pointSize: launcherSize, weight: .semibold))
            }
            applications.image = launcherImages[launcherSize]
            displayedLauncherSymbolSize = launcherSize
        }
        let controlsSize = regions.symbolSize * geometry.controlsScale
        if controls.font?.pointSize != controlsSize {
            controls.font = .systemFont(ofSize: controlsSize, weight: .semibold)
            updateServiceAppearance()
        }
        let clockSize = regions.clockFontSize * geometry.clockScale
        if clock.font?.pointSize != clockSize {
            clock.font = .monospacedDigitSystemFont(ofSize: clockSize, weight: .medium)
        }
        let clockHeight = min(geometry.clock.height, clock.fittingSize.height)
        clock.frame = NSRect(x: geometry.clock.minX, y: geometry.clock.midY - clockHeight / 2,
                             width: geometry.clock.width, height: clockHeight)
    }
    private func updateGeometry() {
        guard menuDepth == 0 else { return }
        let baseTargetHeight = max(36, baseHeight - 8)
        let targetHeight = baseTargetHeight
        let buttonY = max(0, (panelHeight - 4 - targetHeight) / 2) + (enabled ? scroll.frame.minY : 0)
        let iconOffset = (baseTargetHeight - baseSize) / 2
        let iconBottom = buttonY + iconOffset
        let cellSize = baseSize
        let rawWidth = CGFloat(orderedIDs.count) * applicationItemPitch
        let regions = PanelRegions(width: bounds.width, contentWidth: rawWidth, height: panelHeight, baseHeight: baseHeight)
        let padding: CGFloat = enabled && regions.overflow ? min(96, scroll.frame.width / 4) : 0
        let offset = scroll.contentView.bounds.minX
        let buttonWidth = itemWidth
        var visible: [(ProcessButton, CGFloat)] = []
        for (index, id) in orderedIDs.enumerated() {
            guard let button = buttons[id] else { continue }
            let x = CGFloat(index) * applicationItemPitch + padding
            if !enabled {
                button.isHidden = false
                button.frame = NSRect(x: x, y: buttonY, width: buttonWidth, height: targetHeight)
                button.setGeometry(iconSize: baseSize, bottom: iconOffset)
            } else {
                let left = scroll.frame.minX + x - offset + (buttonWidth - cellSize) / 2
                // Whole base icons only: no clip view may cut off enlarged images.
                let corridorLeft = regions.overflow ? scroll.frame.minX + padding / 2 : regions.appCorridor.lowerBound
                let corridorRight = regions.overflow ? scroll.frame.maxX - padding / 2 : regions.appCorridor.upperBound
                button.isHidden = left < corridorLeft || left + cellSize > corridorRight
                if !button.isHidden { visible.append((button, left)) }
            }
        }
        let pointer = enabled && !suspended ? pointerX : nil
        let maximum = CGFloat(runtime.settings.value.maximumIconSize)
        // Keep the overflow arrows fixed. On an uncongested panel, use the
        // free space before the first and after the last original app target.
        let leftLimit = regions.overflow ? regions.previous.minX - 4 :
            (visible.first.map { $0.1 - 4 } ?? bounds.midX - 2)
        let rightLimit = regions.overflow ? regions.next.maxX + 4 :
            (visible.last.map { $0.1 + cellSize + 4 } ?? bounds.midX + 2)
        let service = ServiceMagnificationLayout.calculate(regions: regions, baseSize: baseSize,
            maximumSize: maximum, pitch: applicationItemPitch, pointer: pointer, strength: strength,
            launcherLimit: leftLimit, utilitiesLimit: rightLimit)
        updateServiceGeometry(service, regions: regions)
        guard enabled else { return }
        let lower = max(regions.appCorridor.lowerBound, service.launcher.maxX + 4)
        let upper = max(lower, min(regions.appCorridor.upperBound, service.utilities.minX - 4))
        let geometry = DockMagnificationLayout.calculate(origins: visible.map { $0.1 }, baseSize: cellSize,
            maximumSize: maximum, pitch: applicationItemPitch,
            pointer: pointer, strength: strength, corridor: lower...upper)
        for ((button, _), item) in zip(visible, geometry) {
            // Base target is at least 36pt; expanded target follows actual pixels.
            let width = max(36, item.size + 4)
            let iconSize = baseSize + item.size - cellSize
            button.frame = NSRect(x: item.x - (width - item.size) / 2, y: buttonY,
                                  width: width, height: max(targetHeight, iconBottom - buttonY + iconSize + 2))
            button.setGeometry(iconSize: iconSize, bottom: iconBottom - buttonY)
        }
        updateClickThrough()
    }
    override func scrollWheel(with event: NSEvent) {
        if enabled { move(abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? -event.scrollingDeltaX : -event.scrollingDeltaY) }
        else { super.scrollWheel(with: event) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        suspendMagnification(true)
        runtime.previews.close()
        return draggingUpdated(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        suspendMagnification(true)
        let operation = dragOperation(sender)
        insertionMarker.isHidden = true
        if operation == .move {
            let point = convert(sender.draggingLocation, from: nil)
            if scroll.frame.contains(point) {
                if point.x < scroll.frame.minX + 20 { move(-applicationItemPitch) }
                if point.x > scroll.frame.maxX - 20 { move(applicationItemPitch) }
                let target = content.convert(sender.draggingLocation, from: nil)
                let slot = min(runtime.coordinator.snapshot.buttons.count,
                               max(0, Int(floor((target.x - documentPadding + applicationItemPitch / 2) / applicationItemPitch))))
                let edge = content.convert(NSPoint(x: documentPadding + CGFloat(slot) * applicationItemPitch, y: 0), to: self).x
                if edge >= scroll.frame.minX && edge <= scroll.frame.maxX {
                    insertionMarker.frame = NSRect(x: edge - 1.5, y: 6, width: 3, height: max(0, panelHeight - 12))
                    insertionMarker.isHidden = false
                }
            }
        }
        return operation
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { insertionMarker.isHidden = true; suspendMagnification(false) }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) { insertionMarker.isHidden = true; suspendMagnification(false) }
    private func dragOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        if let source = sender.draggingSource as? ProcessButton, source.runtime === runtime,
           let capture = source.draggedButton, runtime.valid(capture) { return .move }
        return droppedURLs(sender).isEmpty ? [] : .copy
    }
    private func droppedURLs(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return !urls.isEmpty && urls.allSatisfy { $0.isFileURL && $0.pathExtension.lowercased() == "app" } ? urls : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        insertionMarker.isHidden = true
        defer { suspendMagnification(false) }
        runtime.previews.close()
        if dragOperation(sender) == .move, let source = sender.draggingSource as? ProcessButton,
           let capture = source.draggedButton {
            let point = content.convert(sender.draggingLocation, from: nil)
            let index = Int(floor((max(0, point.x - documentPadding) + applicationItemPitch / 2) / applicationItemPitch))
            runtime.moveButton(capture, to: index)
            return true
        }
        let urls = droppedURLs(sender)
        guard !urls.isEmpty else { return false }
        runtime.dropApplications(urls); return true
    }
    @objc private func back() { move(-applicationItemPitch * 4) }
    @objc private func forward() { move(applicationItemPitch * 4) }
    private func move(_ distance: CGFloat) {
        // Immediate scrolling respects Reduce Motion without an animation branch.
        let x = min(max(0, content.frame.width - scroll.contentSize.width), max(0, scroll.contentView.bounds.minX + distance))
        scroll.contentView.scroll(to: NSPoint(x: x, y: 0)); scroll.reflectScrolledClipView(scroll.contentView)
        updateGeometry()
    }
    @objc private func showApplications() { runtime.showApplications(from: applications) }
    @objc private func showControls() { beginMenu(); defer { endMenu() }; runtime.previews.menuOpening(); runtime.controlsMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: controls.bounds.maxY), in: controls) }
}
private let buttonDragType = NSPasteboard.PasteboardType("app.wmac.button")

@MainActor private final class ProcessButton: NSButton, NSDraggingSource {
    unowned let runtime: TaskbarDelegate
    private var capture: ButtonCapture?
    private var iconSource: NSImage?
    private var displayedIconSize: CGFloat = 0
    private var displayTitle: String?
    private var memberCount = 0
    private var resourceSummary: ProcessResourceAggregate?
    private var baseHint = ""
    private(set) var draggedButton: ButtonCapture?
    init(runtime: TaskbarDelegate) {
        self.runtime = runtime; super.init(frame: .zero)
        target = self; action = #selector(pressed); imagePosition = .imageOnly; imageScaling = .scaleProportionallyDown
        bezelStyle = .regularSquare; isBordered = false; wantsLayer = true; layer?.cornerRadius = 7
        setAccessibilityRole(.button)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: tr("Show actions", "Показать действия"), handler: { [weak self] in self?.accessibilityPerformShowMenu() ?? false })])
    }
    required init?(coder: NSCoder) { fatalError() }
    private var bar: TaskbarView? {
        var parent = superview
        while let view = parent { if let bar = view as? TaskbarView { return bar }; parent = view.superview }
        return nil
    }
    private var iconBottom: CGFloat = 0
    func previewEntered() { if let capture { runtime.previews.entered(self, capture: capture) } }
    func setGeometry(iconSize: CGFloat, bottom: CGFloat) {
        displayedIconSize = iconSize; iconBottom = bottom; needsDisplay = true
    }
    func update(_ value: TaskbarButton) {
        capture = ButtonCapture(value)
        memberCount = value.memberIDs.count
        let source = runtime.image(value)
        if source !== iconSource { image = source; iconSource = source }
        let pending = runtime.pendingCount(value.application)
        displayTitle = value.displayTitle(style: runtime.settings.value.buttonStyle, windowTitle: runtime.windowTitle(value.instance?.id))
        let label = (value.availability == .missing ? tr("Application not found: ", "Приложение не найдено: ") : "") + (value.customName.map { $0 + " — " } ?? "") + value.name + (memberCount > 1 ? tr(" — \(memberCount) instances", " — экземпляров: \(memberCount)") : "") + (value.ordinal.map { tr(" — instance \($0)", " — экземпляр \($0)") } ?? "") + (value.instance.map { " — PID \($0.id.pid)" } ?? "")
        let hint = label + ((value.window?.title ?? runtime.windowTitle(value.instance?.id)).map { " — " + $0 } ?? "") + (pending > 0 ? tr(" — pending: \(pending)", " — ожидание: \(pending)") : "")
        baseHint = hint
        setAccessibilityLabel(displayTitle.map { $0 + " — " + label } ?? label)
        updateResources()
        setAccessibilityValue(value.isActive ? tr("Active", "Активен") : (pending > 0 ? tr("Pending", "Ожидание") : ""))
        layer?.backgroundColor = (value.isActive ? NSColor.controlAccentColor.withAlphaComponent(0.30) : NSColor.clear).cgColor
        title = !value.memberIDs.isEmpty ? "•" : ""; needsDisplay = true
    }
    func updateResources() {
        guard let capture else { return }
        resourceSummary = runtime.resourceSummary(capture.memberIDs)
        let hint = baseHint + (resourceSummary.map { "\n" + runtime.resourceHint($0) } ?? "")
        toolTip = runtime.previews.isShowing(capture) ? nil : hint
        setAccessibilityHelp(hint)
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let textMode = runtime.settings.value.buttonStyle != .iconsOnly
        let iconX = textMode ? 4 : (bounds.width - displayedIconSize) / 2
        iconSource?.draw(in: NSRect(x: iconX,
                                  y: isFlipped ? bounds.height - iconBottom - displayedIconSize : iconBottom,
                                  width: displayedIconSize, height: displayedIconSize),
                         from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5,
                         respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        if textMode, let displayTitle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let lineHeight = ceil(font.ascender - font.descender + font.leading)
            let left = iconX + displayedIconSize + 6
            (displayTitle as NSString).draw(in: NSRect(x: left, y: isFlipped ? bounds.height - iconBottom - (displayedIconSize + lineHeight) / 2 : iconBottom + (displayedIconSize - lineHeight) / 2,
                width: max(0, bounds.width - left - 6), height: lineHeight),
                withAttributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        }
        if memberCount > 1 {
            let count = String(memberCount)
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white]
            let size = (count as NSString).size(withAttributes: attributes)
            let badge = NSRect(x: iconX + displayedIconSize - max(14, size.width + 6), y: isFlipped ? bounds.height - iconBottom - displayedIconSize : iconBottom + displayedIconSize - 14,
                               width: max(14, size.width + 6), height: 14)
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
            (count as NSString).draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attributes)
        }
        if let capture {
            let pending = runtime.pendingCount(capture.application)
            if !capture.memberIDs.isEmpty || pending > 0 {
                (pending > 0 ? NSColor.systemOrange : NSColor.controlAccentColor).setFill()
                NSBezierPath(roundedRect: NSRect(x: iconX + displayedIconSize / 2 - 5, y: isFlipped ? bounds.maxY - 4 : 1, width: 10, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
    }
    @objc private func pressed() {
        guard let capture else { return }
        let event = NSApp.currentEvent
        if event?.buttonNumber == 2 && !runtime.preferences.middleClickNewInstance { return }
        runtime.click(capture, new: event?.modifierFlags.contains(.shift) == true || event?.buttonNumber == 2)
    }
    override func mouseDown(with event: NSEvent) {
        runtime.previews.close()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        // Track explicitly so NSButton never dispatches a press after starting a drag.
        guard let captured = capture, let window else { return }
        var dragEvent: NSEvent?
        var released = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { released = true; break }
            if hypot(next.locationInWindow.x - event.locationInWindow.x, next.locationInWindow.y - event.locationInWindow.y) >= 5 { dragEvent = next; break }
        }
        if dragEvent != nil {
            runtime.previews.close()
            guard runtime.valid(captured) else { return }
            bar?.suspendMagnification(true)
            draggedButton = captured
            let writer = NSPasteboardItem(); writer.setString(String(describing: captured.button), forType: buttonDragType)
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(bounds, contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        } else if released { runtime.click(captured, new: event.modifierFlags.contains(.shift)) }
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { context == .withinApplication ? .move : [] }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { draggedButton = nil; bar?.suspendMagnification(false) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 109 && event.modifierFlags.contains(.shift) { _ = accessibilityPerformShowMenu() }
        else { super.keyDown(with: event) }
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let capture else { return false }
        bar?.beginMenu(); defer { bar?.endMenu() }
        runtime.previews.menuOpening(from: self, capture: capture)
        runtime.contextMenu(capture).popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2, runtime.preferences.middleClickNewInstance, let capture { runtime.click(capture, new: true) }
    }
    override func otherMouseUp(with event: NSEvent) {}
    override func menu(for event: NSEvent) -> NSMenu? {
        runtime.previews.menuOpening(from: self, capture: capture)
        return capture.map { runtime.contextMenu($0) }
    }
    override func rightMouseDown(with event: NSEvent) { bar?.beginMenu(); defer { bar?.endMenu() }; if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) } }
}

// Both card styles share metric formatting, scale, and drawing.
@MainActor enum ResourceCardRenderer {
    static func draw(_ summary: ProcessResourceAggregate, style: ResourceCardStyle, in rect: NSRect, flipped: Bool) {
        guard rect.width >= 70 else { return }
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        NSColor.controlBackgroundColor.withAlphaComponent(0.65).setFill(); path.fill()
        NSColor.labelColor.withAlphaComponent(0.20).setStroke(); path.lineWidth = 0.6; path.stroke()
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let physical = ProcessInfo.processInfo.physicalMemory
        let cpu = summary.cpuFraction(logicalCores: cores)
        let memory = summary.memoryFraction(physicalMemory: physical)
        let memoryText = summary.rssBytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory) } ?? "—"
        func area(_ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: rect.minX + x, y: flipped ? rect.minY + top : rect.maxY - top - height,
                   width: width, height: height)
        }
        func line(_ label: String, _ value: String, top: CGFloat, primary: Bool = false) {
            let size: CGFloat = primary ? 10 : 9
            let font = NSFont.systemFont(ofSize: size, weight: primary ? .medium : .regular)
            let numberFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: primary ? .semibold : .regular)
            let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: NSColor.labelColor]
            let valueWidth = min(rect.width - 12, ceil((value as NSString).size(withAttributes: attrs).width))
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
            (label as NSString).draw(in: area(6, top, max(0, rect.width - valueWidth - 15), 13),
                withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph])
            (value as NSString).draw(in: area(rect.width - valueWidth - 6, top, valueWidth, 13), withAttributes: attrs)
        }
        func bar(_ fraction: Double?, top: CGFloat, color: NSColor) {
            guard let fraction else { return }
            let width = rect.width - 12
            NSColor.labelColor.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: area(6, top, width, 4), xRadius: 2, yRadius: 2).fill()
            let filled = width * CGFloat(fraction)
            guard filled > 0 else { return }
            color.setFill()
            NSBezierPath(roundedRect: area(6, top, filled, 4), xRadius: min(2, filled / 2), yRadius: 2).fill()
        }
        line("CPU", cpu.map { String(format: "%.1f%%", $0 * 100) } ?? "—", top: 3, primary: true)
        bar(cpu, top: 16, color: .systemBlue)
        let ramTop: CGFloat = style == .compact ? 24 : 53
        if style == .structured {
            line(tr("Cores", "Ядра"), summary.cpuPercent.map { String(format: "%.1f/%d", $0 / 100, cores) } ?? "—", top: 23)
            line(tr("Threads", "Потоки"), summary.threadCount.map { String($0) } ?? "—", top: 35)
            NSColor.separatorColor.setFill(); NSBezierPath(rect: area(6, 49, rect.width - 12, 1)).fill()
        }
        line("RAM", memoryText, top: ramTop, primary: true)
        bar(memory, top: ramTop + 13, color: .systemPurple)
        if style == .structured {
            line(tr("Processes", "Процессы"), String(summary.instanceCount), top: 73)
            line(tr("RAM share", "Доля ОЗУ"), summary.rssBytes.flatMap { physical > 0 ? String(format: "%.1f%%", Double($0) / Double(physical) * 100) : nil } ?? "—", top: 85)
        }
    }
}
