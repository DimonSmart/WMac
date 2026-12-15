import AppKit

@MainActor final class DockUITests: NSObject, NSApplicationDelegate {
    var runtime: TaskbarDelegate!
    var panels: [TaskbarPanel] = []
    var failures = 0
    func check(_ condition: Bool, _ message: String) {
        print("\(condition ? "PASS" : "FAIL") DOCK UI \(message)")
        if !condition { failures += 1 }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await run() }
    }
    func checkPreviewGeometry() {
        let reference = WindowReference(
            id: UUID(), instance: InstanceID(pid: 301, startDate: Date(timeIntervalSince1970: 1234)),
            title: "Preview geometry fixture", isMinimized: false, isFocused: true,
            canMinimize: true, frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lifecycle: 1, canClose: true)
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        for listMode in [false, true] {
            let mode = listMode ? "list" : "thumbnail"
            let card = WindowPreviewCard(reference, showInstance: false, listMode: listMode)
            card.setFrameOrigin(NSPoint(x: 13, y: 23))
            host.addSubview(card)
            defer { card.removeFromSuperview() }
            card.layoutSubtreeIfNeeded()
            let views = descendants(card)
            guard let picture = views.compactMap({ $0 as? NSImageView }).first,
                  let overlay = views.compactMap({ $0 as? WindowPositionOverlay }).first else {
                check(false, "\(mode): image and selector exist")
                continue
            }
            func rect(_ view: NSView) -> NSRect { view.convert(view.bounds, to: card) }
            let expected = listMode ? NSRect(x: 390, y: 6, width: 108, height: 60) :
                NSRect(x: 6, y: 50, width: 244, height: 140)
            check(rect(picture) == expected && rect(overlay) == expected,
                  "\(mode): selector and image occupy the same card coordinates")
            check(picture.superview === overlay.superview,
                  "\(mode): image and selector share a viewport")
            let labels = views.compactMap { $0 as? NSTextField }
            check(labels.count == 2 && labels.allSatisfy { !rect($0).intersects(rect(overlay)) },
                  "\(mode): title and active state stay outside selector")
            let buttons = views.compactMap { $0 as? NSButton }.filter { $0 !== card.focusTarget && !$0.isHidden }
            check(buttons.isEmpty, "\(mode): no separate window action buttons")
            func hit(_ point: NSPoint) -> NSView? {
                card.hitTest(card.convert(point, to: host))
            }
            let center = NSPoint(x: expected.midX, y: expected.midY)
            check(hit(center) === overlay, "\(mode): thumbnail receives placement clicks")
            if let title = labels.first(where: { $0.stringValue == reference.title }) {
                let frame = rect(title)
                check(hit(NSPoint(x: frame.midX, y: frame.midY)) === card.focusTarget,
                      "\(mode): clicking the title still selects the window")
            } else { check(false, "\(mode): title exists") }
            let area = CGRect(x: 0, y: 0, width: 2400, height: 1600)
            let display = WindowReservationDisplay(id: 1, frame: area, visible: area, available: area, appKitAvailable: area)
            card.updatePlacement(displays: [display])
            check(overlay.currentPlacement == CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
                  "\(mode): outline tracks the actual window independently of the thumbnail")
            card.updatePlacement(displays: [])
            check(overlay.currentPlacement == nil, "\(mode): unavailable display hides outline")
            card.updatePlacement(displays: [display])
            card.show(NSImage(size: NSSize(width: 1200, height: 800)), cached: false)
            check(overlay.currentPlacement == CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
                  "\(mode): replacing image does not change window placement")
            check(rect(picture) == expected && rect(overlay) == expected && !overlay.isInteractive &&
                  picture.layer?.borderWidth == 0,
                  "\(mode): idle preview is full-sized and has no placement frame")
            let pointer = CGPoint(x: overlay.bounds.midX, y: overlay.bounds.midY)
            overlay.setPointerLocation(pointer, animated: false)
            let topLeft = CGRect(x: 4, y: 4, width: (expected.width - 8) / 2, height: (expected.height - 8) / 2)
            let mappedTopLeft = overlay.convert(topLeft, to: card)
            check(overlay.isInteractive && rect(picture) == mappedTopLeft &&
                  picture.layer?.borderWidth == 1.5,
                  "\(mode): hover maps image and border to the top-left quarter")
            check(rect(overlay) == expected && hit(center) === overlay,
                  "\(mode): hover leaves all hit targets in the original viewport")
            let bottomRight = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
            overlay.currentPlacement = bottomRight
            let mappedBottomRight = overlay.convert(CGRect(x: expected.width / 2, y: expected.height / 2,
                width: (expected.width - 8) / 2, height: (expected.height - 8) / 2), to: card)
            check(rect(picture) == mappedBottomRight, "\(mode): live placement change moves image and frame together")
            card.show(NSImage(size: NSSize(width: 800, height: 1200)), cached: true)
            check(rect(picture) == mappedBottomRight && picture.imageScaling == .scaleProportionallyUpOrDown,
                  "\(mode): asynchronous image replacement preserves mapped bounds and aspect-fit scaling")
            card.clearImage()
            check(rect(picture) == mappedBottomRight, "\(mode): placeholder preserves mapped geometry")
            card.updatePlacement(displays: [])
            check(overlay.isInteractive && rect(picture) == expected && picture.layer?.borderWidth == 0,
                  "\(mode): unknown geometry keeps full preview but allows hover targets")
            card.updatePlacement(displays: [display])
            overlay.setPointerLocation(nil, animated: false)
            check(!overlay.isInteractive && rect(picture) == expected && picture.layer?.borderWidth == 0,
                  "\(mode): pointer exit restores clean full preview")
            overlay.setPointerLocation(pointer, animated: false)
            let minimized = WindowReference(
                id: reference.id, instance: reference.instance, title: reference.title,
                isMinimized: true, isFocused: false, canMinimize: true,
                frame: reference.frame, lifecycle: reference.lifecycle, canClose: true)
            card.update(minimized)
            check(overlay.currentPlacement == nil, "\(mode): minimized window has no current outline")
            card.updatePlacement(displays: [display])
            card.show(NSImage(size: NSSize(width: 1200, height: 800)), cached: true)
            check(overlay.enabled && hit(center) === overlay,
                  "\(mode): minimized cached preview retains placement hit targets")
            check(overlay.isInteractive && overlay.currentPlacement == nil && rect(picture) == expected &&
                  picture.layer?.borderWidth == 0,
                  "\(mode): minimized cached preview does not claim current window geometry")
            card.invalidatePlacement()
            check(!overlay.enabled && hit(center) === card.focusTarget && !overlay.isInteractive,
                  "\(mode): unavailable AX state disables placement")
        }
    }

    func checkPreviewLayout() {
        let reference = WindowReference(
            id: UUID(), instance: InstanceID(pid: 301, startDate: Date(timeIntervalSince1970: 1234)),
            title: "Preview layout fixture", isMinimized: false, isFocused: true,
            canMinimize: true, frame: CGRect(x: 0, y: 0, width: 1200, height: 800), lifecycle: 1, canClose: true)
        let resources = ProcessResourceAggregate(cpuPercent: 0, rssBytes: 261_700_000, instanceCount: 1)
        for listMode in [false, true] {
            for style in [ResourceCardStyle.compact, .structured] {
                let view = WindowPreviewView(name: "Fixture", windows: [reference], information: nil,
                    listMode: listMode, resources: resources, resourceStyle: style)
                guard let card = view.cards.first,
                      let resource = view.subviews.compactMap({ $0 as? HoverResourceCard }).first,
                      let scroll = view.subviews.compactMap({ $0 as? NSScrollView }).first else {
                    check(false, "popup contains resources and preview")
                    continue
                }
                check(resource.frame.minX == scroll.frame.minX && resource.frame.width == scroll.frame.width,
                    "resources and preview viewport share horizontal edges")
                check(card.frame.width == scroll.frame.width && card.frame.minX == 0,
                    "single preview fills the shared content width")
                check(scroll.frame.minY == 12 && resource.frame.minY - scroll.frame.maxY == 8,
                    "normal popup has consistent spacing and no empty footer")
                check(view.subviews.compactMap { $0 as? NSButton }.allSatisfy { $0.isHidden },
                    "no visible refresh button")
                let normal = view.preferredSize
                view.setDataUnavailable(true)
                view.setFrameSize(view.preferredSize); view.layoutContent()
                check(view.preferredSize.height > normal.height && scroll.frame.minY > 12,
                    "status footer reserves space only when needed")
                view.setDataUnavailable(false)
                view.setFrameSize(view.preferredSize); view.layoutContent()
                check(view.preferredSize == normal && scroll.frame.minY == 12,
                    "recovery collapses the status footer")
            }
        }
        let second = WindowReference(
            id: UUID(), instance: reference.instance, title: "Second window", isMinimized: false,
            isFocused: false, canMinimize: true, frame: reference.frame, lifecycle: 2, canClose: true)
        let view = WindowPreviewView(name: "Fixture", windows: [reference, second], information: nil, resources: resources)
        let wide = view.preferredSize
        view.reconcile([reference])
        view.setFrameSize(view.preferredSize); view.layoutContent()
        check(view.preferredSize.width < wide.width &&
              view.cards.first?.frame.width == view.preferredSize.width - 24,
              "closing one of two windows restores full-width single preview")
        let resourcesOnly = WindowPreviewView(name: "Fixture", windows: [], information: nil,
            showWindows: false, resources: resources)
        check(resourcesOnly.preferredSize.height == 46 + 8 + CGFloat(ResourceCardStyle.compact.cardHeight),
              "resources-only popup has no reserved preview or status area")
    }

    func run() async {
        checkPreviewGeometry()
        checkPreviewLayout()
        if CommandLine.arguments.contains("--preview-geometry-only") {
            print("DOCK UI PREVIEW GEOMETRY RESULT failures=\(failures)")
            exit(failures == 0 ? 0 : 1)
        }
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WMacDockUI-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = SettingsStore(url: directory.appendingPathComponent("settings.json"))
            var settings = WMacSettings(); settings.height = 52; settings.magnification = 128
            settings.hoverPreviews = .disabled
            try await store.save(settings)
            let controller = SettingsController(store: store)
            controller.load(); await controller.settled()
            runtime = TaskbarDelegate(settings: controller, pins: PinStore(url: directory.appendingPathComponent("pins.json")))
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleURL != nil }.prefix(9)
            let pins = apps.map { app in
                ResolvedPin(pin: Pin(application: AppDefinition(url: app.bundleURL!, bundleID: app.bundleIdentifier ?? "test"), name: app.localizedName ?? "Test"), availability: .available, recoveryNote: nil)
            }
            try await runtime.pins.save(pins.map(\.pin))
            runtime.pinMutations.load(); await runtime.pinMutations.wait()
            runtime.render()
            try await Task.sleep(for: .milliseconds(300))
            let snapshot = runtime.coordinator.snapshot
            let panel = TaskbarPanel(runtime: runtime); panels.append(panel)
            let screen = NSScreen.main!.frame
            panel.setFrame(NSRect(x: screen.midX - 600, y: screen.minY + 100, width: 1200, height: 180), display: true)
            panel.bar.render(snapshot); panel.orderFront(nil)
            panel.bar.layoutSubtreeIfNeeded()
            let bar = panel.bar
            let views = snapshot.buttons.compactMap { bar.anchor(for: ButtonCapture($0)) }
            check(views.count == pins.count && views.count >= 5, "real process buttons retain pin identities")
            // The same live panel must switch its service palette without recreation.
            panel.appearance = NSAppearance(named: .aqua)
            bar.layoutSubtreeIfNeeded()
            let lightFill = bar.launcherTile.layer?.backgroundColor
            let lightText = bar.clock.textColor
            check(lightFill != nil && abs((lightFill?.alpha ?? 0) - 0.16) < 0.001 &&
                  lightFill == bar.utilitiesTile.layer?.backgroundColor &&
                  bar.launcherTile.layer?.borderWidth == 0 && bar.utilitiesTile.layer?.borderWidth == 0,
                  "light service tiles share a subtle translucent wash without borders")
            panel.appearance = NSAppearance(named: .darkAqua)
            bar.layoutSubtreeIfNeeded()
            let darkFill = bar.launcherTile.layer?.backgroundColor
            check(darkFill != nil && abs((darkFill?.alpha ?? 0) - 0.12) < 0.001 && darkFill != lightFill &&
                  darkFill == bar.utilitiesTile.layer?.backgroundColor && bar.clock.textColor != lightText,
                  "dark appearance updates both backgrounds and clock foreground")
            bar.applyOpacity(0.35)
            check(bar.launcherTile.layer?.backgroundColor == darkFill &&
                  bar.utilitiesTile.alphaValue == 1 && bar.launcherTile.alphaValue == 1,
                  "panel opacity preserves the translucent service overlay and foreground views")
            bar.applyOpacity(1)
            panel.appearance = nil
            let launcher = ApplicationSearchController(runtime: runtime)
            launcher.loadViewIfNeeded()
            if let scroll = launcher.view.subviews.compactMap({ $0 as? NSScrollView }).first,
               let table = scroll.documentView as? NSTableView {
                check(!scroll.drawsBackground && !scroll.contentView.drawsBackground &&
                      scroll.backgroundColor == .clear && table.backgroundColor == .clear &&
                      !table.usesAlternatingRowBackgroundColors,
                      "launcher list and clip view reveal the native popover material")
                check(table.selectionHighlightStyle != .none, "launcher retains native selection feedback")
            } else { check(false, "launcher has a native scrollable results table") }
            let original = views.map(\.frame)
            let serviceFrames = [bar.applications, bar.controls, bar.previous, bar.next].map(\.frame) + [bar.clock.frame]
            let center = original[original.count / 2].midX
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            bar.updateMagnification(at: NSPoint(x: -100, y: 300))
            try await Task.sleep(for: .milliseconds(160))
            check(views.map(\.frame) == original, "rapid enter-exit cancels a wave before its first frame")
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            try await Task.sleep(for: .milliseconds(160))
            let expanded = views.map(\.frame)
            bar.updateMagnification(at: NSPoint(x: -100, y: 300))
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            try await Task.sleep(for: .milliseconds(160))
            check(views.map(\.frame) == expanded, "rapid re-entry cancels exit without losing magnification")
            check(expanded.map(\.height).max()! > 120, "icons extend above ordinary panel height without clipping")
            check(!bar.acceptsPointer(at: NSPoint(x: 10, y: 120)) &&
                  bar.acceptsPointer(at: NSPoint(x: expanded[expanded.count / 2].midX, y: 100)),
                  "transparent headroom passes clicks while expanded icons remain interactive")
            check(serviceFrames == [bar.applications, bar.controls, bar.previous, bar.next].map(\.frame) + [bar.clock.frame], "distant service elements and overflow controls remain stationary")
            bar.render(snapshot)
            check(views.map(\.frame) == expanded, "content and clock refresh preserve active magnification")
            bar.beginMenu()
            bar.updateMagnification(at: NSPoint(x: center + 70, y: 25))
            bar.render(snapshot)
            check(views.map(\.frame) == expanded, "native menu tracking freezes geometry across content refresh")
            bar.endMenu()
            bar.suspendMagnification(true)
            check(views.map(\.frame) == original, "drag suspension restores original geometry")
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            check(views.map(\.frame) == original, "drag suspension ignores pointer wave updates")
            bar.suspendMagnification(false)
            bar.updateMagnification(at: NSPoint(x: -100, y: 300))
            try await Task.sleep(for: .milliseconds(160))
            check(views.map(\.frame) == original, "pointer exit restores original geometry")
            let launcherBase = bar.applications.frame
            let clockBase = bar.clock.frame
            let controlsBase = bar.controls.frame
            let arrows = [bar.previous.frame, bar.next.frame]
            bar.updateMagnification(at: NSPoint(x: launcherBase.midX, y: launcherBase.midY))
            try await Task.sleep(for: .milliseconds(160))
            let launcherExpanded = bar.applications.frame
            check(launcherExpanded.width > launcherBase.width && launcherExpanded.minX == launcherBase.minX &&
                  launcherExpanded.maxY > launcherBase.maxY && bar.launcherTile.frame == launcherExpanded,
                  "Start grows inward and upward with its soft frost tile")
            check(bar.acceptsPointer(at: NSPoint(x: launcherExpanded.midX, y: launcherExpanded.maxY - 2)),
                  "expanded launcher remains interactive above the normal bar")
            bar.render(snapshot)
            check(bar.applications.frame == launcherExpanded, "refresh preserves the launcher wave")
            bar.beginMenu()
            bar.updateMagnification(at: NSPoint(x: -100, y: 300))
            bar.render(snapshot)
            check(bar.applications.frame == launcherExpanded, "launcher popup hold preserves its anchor")
            bar.endMenu()
            bar.updateMagnification(at: NSPoint(x: clockBase.midX, y: clockBase.midY))
            try await Task.sleep(for: .milliseconds(160))
            check(bar.clock.frame.width > clockBase.width && bar.controls.frame.width > controlsBase.width &&
                  bar.utilitiesTile.frame.contains(bar.clock.frame) && bar.utilitiesTile.frame.contains(bar.controls.frame),
                  "clock and W grow without splitting their shared tile")
            bar.updateMagnification(at: NSPoint(x: controlsBase.midX, y: controlsBase.midY))
            try await Task.sleep(for: .milliseconds(160))
            check(bar.controls.frame.width > controlsBase.width && bar.controls.frame.maxX == controlsBase.maxX &&
                  bar.clock.frame.maxX < bar.controls.frame.minX &&
                  [bar.previous.frame, bar.next.frame] == arrows,
                  "W grows inward; the clock and fixed overflow arrows remain separate")
            bar.updateMagnification(at: NSPoint(x: -100, y: 300))
            try await Task.sleep(for: .milliseconds(160))
            check(bar.applications.frame == launcherBase && bar.clock.frame == clockBase &&
                  bar.controls.frame == controlsBase, "all service elements return to their original frames")
            // A second panel must not inherit the first panel's wave.
            let second = TaskbarPanel(runtime: runtime); panels.append(second)
            second.setFrame(NSRect(x: 0, y: 400, width: 1200, height: 180), display: true)
            second.bar.render(snapshot); second.bar.layoutSubtreeIfNeeded()
            let secondFrames = snapshot.buttons.compactMap { second.bar.anchor(for: ButtonCapture($0))?.frame }
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            try await Task.sleep(for: .milliseconds(160))
            check(secondFrames == snapshot.buttons.compactMap { second.bar.anchor(for: ButtonCapture($0))?.frame }, "panels keep independent wave state")
            second.close(); panels.removeLast()
            // Overflow keeps every pin reachable through the existing scroll geometry.
            panel.setFrame(NSRect(x: screen.midX - 230, y: screen.minY + 100, width: 460, height: 180), display: true)
            bar.render(snapshot); bar.layoutSubtreeIfNeeded()
            check(!bar.previous.isHidden && !bar.next.isHidden, "overflow exposes both scroll controls")
            for index in snapshot.buttons.indices {
                let offset = min(max(0, bar.content.frame.width - bar.scroll.contentSize.width), max(0, CGFloat(index) * 44 - 20))
                bar.scroll.contentView.scroll(to: NSPoint(x: offset, y: 0))
                bar.render(snapshot)
                check(bar.anchor(for: ButtonCapture(snapshot.buttons[index]))?.isHidden == false, "overflow can reach icon \(index)")
            }
            // Off uses the existing scroll hierarchy and ordinary panel height.
            controller.edit { $0.magnification = 0 }; await controller.settled()
            panel.setFrame(NSRect(x: screen.midX - 600, y: screen.minY + 100, width: 1200, height: 52), display: true)
            bar.render(snapshot); bar.layoutSubtreeIfNeeded()
            check(views.allSatisfy { $0.superview === bar.content } && !panel.ignoresMouseEvents,
                  "Off restores scroll hierarchy and ordinary mouse handling")
            controller.edit { $0.magnification = 128 }; await controller.settled()
            panel.setFrame(NSRect(x: screen.midX - 600, y: screen.minY + 100, width: 1200, height: 180), display: true)
            bar.render(snapshot); bar.layoutSubtreeIfNeeded()
            // Exercise the real preview controller, including its no-AX degradation.
            runtime.coordinator.apply(runtime.monitor.snapshot, active: nil)
            let liveSnapshot = runtime.coordinator.snapshot
            bar.render(liveSnapshot)
            if let value = liveSnapshot.buttons.first(where: { $0.instance != nil }),
               let anchor = bar.anchor(for: ButtonCapture(value)), !anchor.isHidden {
                let point = anchor.convert(NSPoint(x: anchor.bounds.midX, y: 20), to: bar)
                bar.updateMagnification(at: point)
                try await Task.sleep(for: .milliseconds(160))
                let wave = liveSnapshot.buttons.compactMap { bar.anchor(for: ButtonCapture($0))?.frame }
                runtime.previews.menuOpening(from: anchor, capture: ButtonCapture(value))
                runtime.previews.openExplicit(ButtonCapture(value))
                let deadline = Date().addingTimeInterval(2)
                while !runtime.previews.isShowing(ButtonCapture(value)), Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                check(runtime.previews.holdsMagnification(in: bar), "real preview popup holds its source panel wave")
                bar.updateMagnification(at: NSPoint(x: -100, y: 300))
                try await Task.sleep(for: .milliseconds(160))
                check(wave == liveSnapshot.buttons.compactMap { bar.anchor(for: ButtonCapture($0))?.frame },
                      "moving from icon into preview preserves expanded geometry")
                runtime.previews.close()
                try await Task.sleep(for: .milliseconds(160))
                check(!runtime.previews.holdsMagnification(in: bar), "closing preview releases magnification hold")
            } else { check(false, "live process is available for preview geometry check") }
            runtime.coordinator.apply([], active: nil)
            bar.render(runtime.coordinator.snapshot)
            runtime.coordinator.changed = { [weak bar] snapshot in bar?.render(snapshot) }
            bar.updateMagnification(at: NSPoint(x: center, y: 25))
            try await Task.sleep(for: .milliseconds(160))
            if CommandLine.arguments.contains("--interactive") {
                // Leave the actual AppKit panel available to Computer Use for inspection.
                print("DOCK UI interactive pid=\(ProcessInfo.processInfo.processIdentifier)")
                fflush(stdout)
                return
            }
        } catch { check(false, error.localizedDescription) }
        panels.forEach { $0.close() }
        print("DOCK UI RESULT failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
let app = NSApplication.shared
let delegate = DockUITests()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
