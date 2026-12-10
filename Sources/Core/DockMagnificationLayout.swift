import Foundation

/// Stateless mapping of original icon edges. No process or UI dependencies.
struct DockMagnificationLayout {
    struct Item: Equatable {
        let x: CGFloat
        let size: CGFloat
    }

    static func baseSize(panelHeight: Double) -> Double {
        min(44, max(28, 28 + (panelHeight - 40) * 2 / 3))
    }

    /// The optional corridor constrains the complete transformed row, reducing
    /// amplitude uniformly rather than clamping individual icons into overlap.
    static func calculate(origins: [CGFloat], baseSize: CGFloat, maximumSize: CGFloat,
                          pitch: CGFloat, pointer: CGFloat?, strength: CGFloat = 1,
                          corridor: ClosedRange<CGFloat>? = nil) -> [Item] {
        let original = origins.map { Item(x: $0, size: baseSize) }
        guard let pointer, pointer.isFinite, baseSize > 0, pitch > 0,
              maximumSize > baseSize, strength > 0, !origins.isEmpty else { return original }
        let radius = pitch * 3
        let amplitude = (maximumSize - baseSize) / (2 * sin(CGFloat.pi * baseSize / (4 * radius)))
            * min(1, strength)
        func displacement(_ x: CGFloat) -> CGFloat {
            amplitude * sin(CGFloat.pi / 2 * min(1, max(-1, (x - pointer) / radius)))
        }
        var scale: CGFloat = 1
        if let corridor, let first = origins.first, let last = origins.last {
            let left = displacement(first), right = displacement(last + baseSize)
            if left < 0 { scale = min(scale, max(0, first - corridor.lowerBound) / -left) }
            if right > 0 { scale = min(scale, max(0, corridor.upperBound - last - baseSize) / right) }
        }
        return origins.map { x in
            let left = x + displacement(x) * scale
            let right = x + baseSize + displacement(x + baseSize) * scale
            return Item(x: left, size: right - left)
        }
    }
}

/// Service items use the same local wave as app icons, but grow inward from
/// the panel edges. The wider clock and W share a horizontal space budget.
struct ServiceMagnificationLayout {
    let launcher: CGRect
    let clock: CGRect
    let controls: CGRect
    let launcherScale: CGFloat
    let clockScale: CGFloat
    let controlsScale: CGFloat

    var utilities: CGRect { clock.union(controls) }

    static func calculate(regions: PanelRegions, baseSize: CGFloat, maximumSize: CGFloat,
                          pitch: CGFloat, pointer: CGFloat?, strength: CGFloat,
                          launcherLimit: CGFloat, utilitiesLimit: CGFloat) -> Self {
        func scale(at center: CGFloat) -> CGFloat {
            guard baseSize > 0 else { return 1 }
            return DockMagnificationLayout.calculate(origins: [center - baseSize / 2],
                baseSize: baseSize, maximumSize: maximumSize, pitch: pitch,
                pointer: pointer, strength: strength)[0].size / baseSize
        }
        let launcher = regions.launcher
        let clock = regions.clock
        let controls = regions.controls
        let launcherGrowth = max(0, scale(at: launcher.midX) - 1)
        let clockGrowth = max(0, scale(at: clock.midX) - 1)
        let controlsGrowth = max(0, scale(at: controls.midX) - 1)
        let leftExtra = min(launcherGrowth * launcher.width, max(0, launcherLimit - launcher.maxX))
        let leftScale = 1 + leftExtra / launcher.width
        let requestedRightExtra = clockGrowth * clock.width + controlsGrowth * controls.width
        let rightBudget = max(0, regions.utilities.minX - utilitiesLimit)
        let factor = requestedRightExtra > 0 ? min(1, rightBudget / requestedRightExtra) : 0
        let clockScale = 1 + clockGrowth * factor
        let controlsScale = 1 + controlsGrowth * factor
        let gap = controls.minX - clock.maxX
        let controlsWidth = controls.width * controlsScale
        let controlsX = controls.maxX - controlsWidth
        let clockWidth = clock.width * clockScale
        return Self(
            launcher: CGRect(x: launcher.minX, y: launcher.minY,
                             width: launcher.width * leftScale, height: launcher.height * leftScale),
            clock: CGRect(x: controlsX - gap - clockWidth, y: clock.minY,
                          width: clockWidth, height: clock.height * clockScale),
            controls: CGRect(x: controlsX, y: controls.minY,
                             width: controlsWidth, height: controls.height * controlsScale),
            launcherScale: leftScale, clockScale: clockScale, controlsScale: controlsScale)
    }
}
