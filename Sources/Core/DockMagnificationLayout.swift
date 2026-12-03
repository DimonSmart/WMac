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
