import CoreGraphics
import Foundation

enum WindowArrangement: UInt32, CaseIterable, Equatable, Sendable {
    case left, right, top, bottom
    case topLeft, topRight, bottomLeft, bottomRight
    case firstThird, centerThird, lastThird
    case firstTwoThirds, centerTwoThirds, lastTwoThirds
    case maximize, maximizeHeight, larger, smaller, center, restore

    func targetFrame(current: CGRect, workArea: CGRect) -> CGRect? {
        guard Self.valid(current), Self.valid(workArea) else { return nil }
        let halfWidth = workArea.width / 2
        let halfHeight = workArea.height / 2
        switch self {
        case .left: return CGRect(x: workArea.minX, y: workArea.minY, width: halfWidth, height: workArea.height)
        case .right: return CGRect(x: workArea.midX, y: workArea.minY, width: halfWidth, height: workArea.height)
        case .top: return CGRect(x: workArea.minX, y: workArea.minY, width: workArea.width, height: halfHeight)
        case .bottom: return CGRect(x: workArea.minX, y: workArea.midY, width: workArea.width, height: halfHeight)
        case .topLeft: return CGRect(x: workArea.minX, y: workArea.minY, width: halfWidth, height: halfHeight)
        case .topRight: return CGRect(x: workArea.midX, y: workArea.minY, width: halfWidth, height: halfHeight)
        case .bottomLeft: return CGRect(x: workArea.minX, y: workArea.midY, width: halfWidth, height: halfHeight)
        case .bottomRight: return CGRect(x: workArea.midX, y: workArea.midY, width: halfWidth, height: halfHeight)
        case .firstThird: return column(0, width: 1.0 / 3, area: workArea)
        case .centerThird: return column(1.0 / 3, width: 1.0 / 3, area: workArea)
        case .lastThird: return column(2.0 / 3, width: 1.0 / 3, area: workArea)
        case .firstTwoThirds: return column(0, width: 2.0 / 3, area: workArea)
        case .centerTwoThirds: return column(1.0 / 6, width: 2.0 / 3, area: workArea)
        case .lastTwoThirds: return column(1.0 / 3, width: 2.0 / 3, area: workArea)
        case .maximize: return workArea
        case .maximizeHeight:
            return CGRect(x: current.minX, y: workArea.minY, width: current.width, height: workArea.height)
        case .larger, .smaller:
            let factor: CGFloat = self == .larger ? 1.1 : 0.9
            let width = min(workArea.width, max(1, current.width * factor))
            let height = min(workArea.height, max(1, current.height * factor))
            return centered(size: CGSize(width: width, height: height), workArea: workArea)
        case .center:
            return CGRect(x: workArea.midX - current.width / 2, y: workArea.midY - current.height / 2,
                          width: current.width, height: current.height)
        case .restore:
            return nil
        }
    }

    private func column(_ offset: CGFloat, width: CGFloat, area: CGRect) -> CGRect {
        CGRect(x: area.minX + area.width * offset, y: area.minY,
               width: area.width * width, height: area.height)
    }

    private func centered(size: CGSize, workArea: CGRect) -> CGRect {
        let width = min(workArea.width, size.width)
        let height = min(workArea.height, size.height)
        return CGRect(x: workArea.midX - width / 2, y: workArea.midY - height / 2,
                      width: width, height: height)
    }

    static func clampedFrame(_ current: CGRect, to workArea: CGRect) -> CGRect? {
        guard valid(current), valid(workArea) else { return nil }
        let width = min(current.width, workArea.width), height = min(current.height, workArea.height)
        return CGRect(x: min(max(current.minX, workArea.minX), workArea.maxX - width),
                      y: min(max(current.minY, workArea.minY), workArea.maxY - height),
                      width: width, height: height)
    }

    /// Keep a window's relative position within the available travel range.
    static func movedFrame(_ current: CGRect, from source: CGRect, to target: CGRect) -> CGRect? {
        guard valid(current), valid(source), valid(target) else { return nil }
        let width = min(current.width, target.width), height = min(current.height, target.height)
        func fraction(_ offset: CGFloat, _ travel: CGFloat) -> CGFloat {
            travel > 0 ? min(1, max(0, offset / travel)) : 0.5
        }
        let x = target.minX + fraction(current.minX - source.minX, source.width - current.width) * (target.width - width)
        let y = target.minY + fraction(current.minY - source.minY, source.height - current.height) * (target.height - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite &&
            rect.width > 0 && rect.height > 0
    }
}


/// Pure geometry policy for ordinary zoomed and system-tiled windows.
/// All coordinates have the Accessibility top-left origin.
enum WindowReservationGeometry {
    static func approximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    static func bestDisplay(for window: CGRect, in displays: [WindowReservationDisplay]) -> WindowReservationDisplay? {
        displays.compactMap { display -> (WindowReservationDisplay, CGFloat)? in
            let intersection = window.intersection(display.frame)
            guard !intersection.isNull, !intersection.isEmpty else { return nil }
            return (display, intersection.width * intersection.height)
        }.max(by: { $0.1 < $1.1 })?.0
    }

    static func adjustedFrame(_ window: CGRect, visible: CGRect, full: CGRect, available: CGRect) -> CGRect? {
        let tolerance: CGFloat = 16
        guard window.width > 0, window.height > 0, visible.width > 0, visible.height > 0,
              available.height > 0, !approximatelyEqual(window, full),
              window.maxY > available.maxY + 2,
              abs(window.maxY - visible.maxY) <= tolerance,
              window.minX >= visible.minX - tolerance,
              window.maxX <= visible.maxX + tolerance,
              abs(window.minY - visible.minY) <= tolerance ||
                  abs(window.minY - visible.midY) <= tolerance else { return nil }
        let grid: [CGFloat] = [0, 0.25, 1.0 / 3, 0.5, 2.0 / 3, 0.75, 1]
        func onGrid(_ edge: CGFloat) -> Bool {
            grid.contains { abs(edge - (visible.minX + visible.width * $0)) <= tolerance }
        }
        guard onGrid(window.minX), onGrid(window.maxX) else { return nil }
        let height = available.maxY - window.minY
        guard height > 0 else { return nil }
        return CGRect(x: window.minX, y: window.minY, width: window.width, height: height)
    }
}

/// A virtual work area. macOS does not let third-party panels change NSScreen.visibleFrame.
struct WindowReservationDisplay: Equatable {
    let id: UInt32
    let frame: CGRect          // Accessibility coordinates (top-left origin).
    let visible: CGRect
    let available: CGRect
    let appKitAvailable: CGRect

}

// Coordinates have a top-left origin, like the AX arrangement geometry.
// The dashed boundaries and hit targets share the same dimensions.
enum ScreenPositionSelector {
    static func arrangement(at point: CGPoint, in bounds: CGRect) -> WindowArrangement? {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              point.x.isFinite, point.y.isFinite, bounds.contains(point) else { return nil }
        let dx = point.x - bounds.midX, dy = point.y - bounds.midY
        let radius = centerRadius(in: bounds)
        let halfBand = halfBandWidth(in: bounds)
        if hypot(dx, dy) <= radius { return .maximize }
        // Compare with the same absolute coordinates used to draw the guides.
        // Subtracting the midpoint again can round an exact boundary outside the band.
        if point.y >= bounds.midY - halfBand && point.y <= bounds.midY + halfBand {
            return dx < 0 ? .left : .right
        }
        if point.x >= bounds.midX - halfBand && point.x <= bounds.midX + halfBand {
            return dy < 0 ? .top : .bottom
        }
        if dy < 0 { return dx < 0 ? .topLeft : .topRight }
        return dx < 0 ? .bottomLeft : .bottomRight
    }

    static func centerRadius(in bounds: CGRect) -> CGFloat {
        min(20, min(bounds.width, bounds.height) * 0.26)
    }

    static func halfBandWidth(in bounds: CGRect) -> CGFloat {
        min(8, centerRadius(in: bounds) * 0.45)
    }

    /// The visible portion of the actual window in the monitor's arrangement work area.
    /// Both rectangles use global AX (top-left) coordinates.
    static func normalizedPlacement(window: CGRect, workArea: CGRect) -> CGRect? {
        guard [window, workArea].allSatisfy({
            !$0.isNull && !$0.isInfinite && $0.minX.isFinite && $0.minY.isFinite &&
                $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 &&
                $0.maxX.isFinite && $0.maxY.isFinite
        }) else { return nil }
        let visible = window.intersection(workArea)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        return CGRect(x: (visible.minX - workArea.minX) / workArea.width,
                      y: (visible.minY - workArea.minY) / workArea.height,
                      width: visible.width / workArea.width, height: visible.height / workArea.height)
    }

    /// Keep the entire stroke (including its contrast outline) inside the rounded viewport.
    /// An inset mapping preserves the relative geometry, including edge-aligned windows.
    static func placementOutline(_ normalized: CGRect, in bounds: CGRect, inset: CGFloat = 3) -> CGRect? {
        guard !normalized.isNull, !normalized.isInfinite, !normalized.isEmpty,
              normalized.minX >= 0, normalized.minY >= 0,
              normalized.maxX <= 1 + 1e-9, normalized.maxY <= 1 + 1e-9,
              inset.isFinite, inset >= 0,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 2 * inset, bounds.height > 2 * inset else { return nil }
        let inner = bounds.insetBy(dx: inset, dy: inset)
        return CGRect(x: inner.minX + normalized.minX * inner.width,
                      y: inner.minY + normalized.minY * inner.height,
                      width: min(normalized.width, 1 - normalized.minX) * inner.width,
                      height: min(normalized.height, 1 - normalized.minY) * inner.height)
    }
}
