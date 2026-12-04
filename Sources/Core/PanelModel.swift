import AppKit

enum PanelIconSource: Hashable, Sendable {
    case application(AppDefinition)
    case instance(InstanceID)

    init?(_ button: TaskbarButton) {
        if let application = button.application { self = .application(application) }
        else if let instance = button.instance { self = .instance(instance.id) }
        else { return nil }
    }
}

/// System icon lookup and bounded rasterization stay off the UI actor.
actor PanelIcons {
    @MainActor static let fallback = NSImage(systemSymbolName: "app", accessibilityDescription: nil)
        ?? NSImage(size: NSSize(width: 32, height: 32))

    func icon(_ source: PanelIconSource) -> Data? {
        let image: NSImage
        switch source {
        case .application(let definition):
            image = NSWorkspace.shared.icon(forFile: definition.url.path)
        case .instance(let id):
            guard let app = NSRunningApplication(processIdentifier: id.pid), !app.isTerminated,
                  ProcessLifetime.startDate(for: app) == id.startDate,
                  let icon = app.icon else { return nil }
            image = icon
        }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: 256, height: 256))
        return bitmap.representation(using: .png, properties: [:])
    }
}

struct DisplayLayout: Equatable {
    let id: UInt32
    let frame: CGRect
    var panelFrame: CGRect { panelFrame(height: 52) }
    func panelFrame(height: Double) -> CGRect { CGRect(x: frame.minX + 8, y: frame.minY + 8, width: max(0, frame.width - 16), height: min(64, max(40, height.isFinite ? height : 52))) }
    static func selected(_ screens: [DisplayLayout], all: Bool, primary: UInt32) -> [DisplayLayout] { all ? screens : screens.filter { $0.id == primary } }
    static func reconcile(owned: Set<UInt32>, screens: [DisplayLayout]) -> (added: Set<UInt32>, removed: Set<UInt32>) {
        let current = Set(screens.map(\.id))
        return (current.subtracting(owned), owned.subtracting(current))
    }
}
struct ButtonCapture: Sendable {
    let button: TaskbarButtonID
    let instance: InstanceID?
    let application: AppDefinition?
    let pinID: UUID?
    let memberIDs: [InstanceID]
    let window: WindowReference?
    let grouping: TaskbarGrouping
    init(_ value: TaskbarButton) { button = value.id; instance = value.instance?.id; application = value.application; pinID = value.pinID; memberIDs = value.memberIDs; window = value.window; grouping = value.grouping }
    func matches(_ snapshot: TaskbarSnapshot) -> Bool {
        snapshot.buttons.contains { $0.id == button && $0.instance?.id == instance && $0.application == application && $0.pinID == pinID && $0.grouping == grouping && Set($0.memberIDs) == Set(memberIDs) && $0.window?.identity == window?.identity }
    }
}
struct PanelPreferences {
    var middleClickNewInstance = true
}

struct PanelRegions {
    let launcher: CGRect
    let apps: CGRect
    let previous: CGRect
    let next: CGRect
    let clock: CGRect
    let controls: CGRect
    let utilities: CGRect
    let overflow: Bool
    let appCorridor: ClosedRange<CGFloat>
    let symbolSize: CGFloat
    let clockFontSize: CGFloat

    init(width: CGFloat, contentWidth: CGFloat, height: CGFloat = 52, baseHeight: CGFloat? = nil) {
        let controlHeight = baseHeight ?? height
        let base = CGFloat(DockMagnificationLayout.baseSize(panelHeight: Double(controlHeight)))
        let size = max(36, base)
        let y = (height - size) / 2
        let arrowSize: CGFloat = 36
        let arrowY = (height - arrowSize) / 2
        symbolSize = (base * 0.75).rounded()
        clockFontSize = max(10, (controlHeight * 11 / 52).rounded())
        let clockWidth = max(100, (clockFontSize * 9.5).rounded(.up))
        controls = CGRect(x: max(0, width - 8 - size), y: y, width: size, height: size)
        clock = CGRect(x: max(0, controls.minX - 4 - clockWidth), y: y, width: clockWidth, height: size)
        utilities = clock.union(controls)
        launcher = CGRect(x: 8, y: y, width: size, height: size)
        // Reserve both overflow arrows and a gap before either service tile.
        let left = launcher.maxX + 44
        let right = max(left + 36, utilities.minX - 44)
        appCorridor = left...right
        let available = right - left
        overflow = contentWidth > available
        let actual = min(available, max(36, contentWidth))
        let x = left + (available - actual) / 2
        apps = CGRect(x: x, y: 2, width: actual, height: height - 4)
        previous = CGRect(x: x - 40, y: arrowY, width: arrowSize, height: arrowSize)
        next = CGRect(x: x + actual + 4, y: arrowY, width: arrowSize, height: arrowSize)
    }
}
