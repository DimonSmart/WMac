import Foundation

@MainActor func testDockMagnification(_ check: (Bool, String) -> Void) {
    let base: CGFloat = 36, pitch: CGFloat = 44
    let origins = (0..<13).map { CGFloat($0) * pitch }
    let pointer = origins[6] + base / 2
    func layout(_ p: CGFloat?, _ maximum: CGFloat = 128, _ strength: CGFloat = 1,
                _ corridor: ClosedRange<CGFloat>? = nil) -> [DockMagnificationLayout.Item] {
        DockMagnificationLayout.calculate(origins: origins, baseSize: base, maximumSize: maximum,
            pitch: pitch, pointer: p, strength: strength, corridor: corridor)
    }
    let wave = layout(pointer)
    check(abs(wave[6].size - 128) < 0.000001, "dock wave reaches absolute maximum at original center")
    check(abs(wave[5].size - wave[7].size) < 0.000001 && wave[5].size < wave[6].size &&
          wave[4].size < wave[5].size, "dock wave falls symmetrically with distance")
    check(abs(wave[0].size - base) < 0.000001 && abs(wave[12].size - base) < 0.000001,
          "dock icons beyond influence radius retain base size")
    check(zip(wave, wave.dropFirst()).allSatisfy { $0.x + $0.size <= $1.x },
          "dock edge transform preserves ordering and positive gaps")
    check(layout(pointer) == wave && layout(pointer) == layout(pointer),
          "stationary dock pointer always produces identical original-based geometry")
    let original = origins.map { DockMagnificationLayout.Item(x: $0, size: base) }
    check(layout(nil) == original && layout(pointer, 128, 0) == original,
          "dock exit and zero animation strength restore exact original geometry")
    check(layout(pointer, 0) == original && layout(pointer, base) == original,
          "dock Off and non-enlarging maximum completely disable transform")
    check(layout(pointer, 128, 1, -500...1100) == wave,
          "unconstrained dock corridor preserves full requested magnification")
    let tight = layout(pointer, 128, 1, 0...(origins.last! + base))
    check(tight == original, "dock gracefully reduces amplitude to zero without horizontal headroom")
    var bounded = true
    for p in stride(from: CGFloat(-100), through: 700, by: 3.5) {
        let constrained = layout(p, 128, 1, -40...(origins.last! + base + 40))
        bounded = bounded && constrained.first!.x >= -40.000001 &&
            constrained.last!.x + constrained.last!.size <= origins.last! + base + 40.000001 &&
            zip(constrained, constrained.dropFirst()).allSatisfy { $0.x + $0.size <= $1.x + 0.000001 }
    }
    check(bounded, "bounded dock wave stays within corridor and ordered across a continuous pointer sweep")
    check(DockMagnificationLayout.calculate(origins: [], baseSize: base, maximumSize: 128, pitch: pitch, pointer: 0).isEmpty,
          "empty dock row has no synthetic icons")
    let regions = PanelRegions(width: 1200, contentWidth: 220)
    func services(_ pointer: CGFloat?, _ maximum: CGFloat = 128, _ strength: CGFloat = 1,
                  leftLimit: CGFloat = 400, rightLimit: CGFloat = 800) -> ServiceMagnificationLayout {
        ServiceMagnificationLayout.calculate(regions: regions, baseSize: base, maximumSize: maximum,
            pitch: pitch, pointer: pointer, strength: strength,
            launcherLimit: leftLimit, utilitiesLimit: rightLimit)
    }
    let rest = services(nil)
    check(rest.launcher == regions.launcher && rest.clock == regions.clock && rest.controls == regions.controls,
          "service items restore their original geometry")
    let start = services(regions.launcher.midX)
    check(start.launcher.width > rest.launcher.width && start.launcher.minX == rest.launcher.minX &&
          start.launcher.minY == rest.launcher.minY && start.utilities == rest.utilities,
          "launcher grows inward and upward using the local wave")
    let w = services(regions.controls.midX)
    check(w.controls.width > rest.controls.width && w.controls.maxX == rest.controls.maxX &&
          w.clock.width > rest.clock.width && w.clock.maxX < w.controls.minX &&
          w.utilities.minX >= 800 - 0.000001,
          "W and nearby clock grow together within the right space budget")
    let time = services(regions.clock.midX)
    check(time.clockScale > 1 && time.clockScale > time.controlsScale &&
          time.launcher == rest.launcher, "clock uses the same distance-dependent wave")
    check(services(600).utilities == rest.utilities && services(600).launcher == rest.launcher &&
          services(regions.launcher.midX, 0).launcher == rest.launcher &&
          services(regions.clock.midX, 128, 0).utilities == rest.utilities,
          "distant hover, Off, and zero strength preserve service geometry")
    let crowded = services(regions.controls.midX, leftLimit: regions.launcher.maxX,
                           rightLimit: regions.utilities.minX)
    check(crowded.utilities == rest.utilities, "crowded service geometry does not overlap adjacent targets")
    for p in stride(from: CGFloat(0), through: 1200, by: 4) {
        let service = services(p)
        check(service.launcher.maxX <= 400.000001 && service.utilities.minX >= 799.999999 &&
              service.clock.maxX <= service.controls.minX && service.controls.maxX <= 1192.000001,
              "service wave respects horizontal bounds at \(p)")
    }
    for height in [40.0, 52, 64] {
        let size = CGFloat(DockMagnificationLayout.baseSize(panelHeight: height))
        let item = DockMagnificationLayout.calculate(origins: [0], baseSize: size, maximumSize: 128,
                                                     pitch: size + 8, pointer: size / 2)
        check(abs(item[0].size - 128) < 0.000001, "absolute dock maximum is independent of panel height \(height)")
    }
}
