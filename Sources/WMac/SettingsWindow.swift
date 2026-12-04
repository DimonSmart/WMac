import AppKit
import ServiceManagement

/// Keep the active slider alive while settings updates rebuild other controls.
@MainActor private final class LiveSettingsSlider: NSSlider {
    var trackingChanged: ((Bool) -> Void)?
    override func mouseDown(with event: NSEvent) {
        trackingChanged?(true)
        super.mouseDown(with: event)
        trackingChanged?(false)
    }
}

/// Observes OS state; persistence never claims login registration succeeded.
@MainActor final class LoginItemService {
    private(set) var error: String?
    var explanation: String {
        let state: String
        switch SMAppService.mainApp.status {
        case .enabled: state = tr("Enabled", "Включён")
        case .notRegistered: state = tr("Not registered", "Не зарегистрирован")
        case .requiresApproval: state = tr("Approval required or access denied. Allow WMac in Login Items.", "Требуется одобрение или доступ запрещён. Разрешите WMac в объектах входа.")
        case .notFound: state = tr("App service not found. Install WMac in Applications.", "Сервис приложения не найден. Установите WMac в Программы.")
        @unknown default: state = tr("Unknown system status", "Неизвестное состояние системы")
        }
        return state + (error.map { "\n" + $0 } ?? "")
    }
    func enable() { do { try SMAppService.mainApp.register(); error = nil } catch { self.error = error.localizedDescription } }
    func disable() async { do { try await SMAppService.mainApp.unregister(); error = nil } catch { self.error = error.localizedDescription } }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}
@MainActor private final class SettingButton: NSButton {
    override var acceptsFirstResponder: Bool { true }
    var perform: (() -> Void)?
    convenience init(_ title: String, perform: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil); self.perform = perform; target = self; action = #selector(run)
        setAccessibilityLabel(title); identifier = NSUserInterfaceItemIdentifier(title)
    }
    @objc private func run() { perform?() }
}
@MainActor final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    unowned let runtime: TaskbarDelegate
    let login = LoginItemService()
    private let tabs = NSTabView()
    private var observer: NSObjectProtocol?
    init(runtime: TaskbarDelegate) {
        self.runtime = runtime
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 610), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = tr("WMac! Settings", "Настройки WMac!"); window.minSize = NSSize(width: 640, height: 550)
        window.isReleasedWhenClosed = false; window.delegate = self; window.setFrameAutosaveName("WMacSettings")
        tabs.frame = NSRect(x: 18, y: 18, width: 644, height: 574); tabs.autoresizingMask = [.width, .height]; window.contentView?.addSubview(tabs); window.initialFirstResponder = tabs
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        refresh(); window.center()
    }
    required init?(coder: NSCoder) { fatalError() }
    func show() { NSApp.setActivationPolicy(.regular); refresh(); showWindow(nil); NSApp.activate(); window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(tabs) }
    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }
    private func text(_ value: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: value); label.font = .systemFont(ofSize: 13); label.setAccessibilityLabel(value); return label
    }
    private func section(_ title: String) -> NSStackView {
        let item = NSTabViewItem(identifier: title); item.label = title
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 18, bottom: 20, right: 18); stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack; item.view = scroll; tabs.addTabViewItem(item)
        NSLayoutConstraint.activate([stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 450)])
        return stack
    }
    private func button(_ stack: NSStackView, _ title: String, _ action: @escaping () -> Void) { stack.addArrangedSubview(SettingButton(title, perform: action)) }
    private func toggle(_ stack: NSStackView, _ title: String, _ on: Bool, _ action: @escaping (Bool) -> Void) {
        let b = SettingButton(title, perform: {}); b.setButtonType(.switch); b.state = on ? .on : .off
        b.perform = { [weak b] in action(b?.state == .on) }; b.isEnabled = runtime.settings.ready
        stack.addArrangedSubview(b)
    }
    private var sliderTracking = false
    func refresh() {
        guard !sliderTracking else { return }
        let focused = (window?.firstResponder as? NSView)?.identifier
        let selected = tabs.selectedTabViewItem.map { tabs.indexOfTabViewItem($0) } ?? 0
        let scrollPositions = tabs.tabViewItems.map { ($0.view as? NSScrollView)?.contentView.bounds.origin ?? .zero }
        while let first = tabs.tabViewItems.first { tabs.removeTabViewItem(first) }
        let value = runtime.settings.value
        let general = section(tr("General", "Общие"))
        if let error = runtime.settings.failure {
            general.addArrangedSubview(text(error + tr("\nRetry after restoring a compatible file, or recover defaults with a preserved backup. Pins remain saved separately.", "\nВосстановите совместимый файл и повторите загрузку либо восстановите исходные настройки с резервной копией. Закрепления сохранены отдельно.")))
            button(general, tr("Retry settings", "Повторить загрузку")) { [weak self] in self?.runtime.settings.load() }
            button(general, tr("Recover settings…", "Восстановить настройки…")) { [weak self] in self?.confirmReset(recovery: true) }
        }
        toggle(general, tr("Panels on all displays (off: primary display only)", "Панели на всех экранах (выкл.: только основной)"), value.allDisplays) { [weak self] on in self?.runtime.settings.edit { $0.allDisplays = on } }
        general.addArrangedSubview(text(tr("Launch at login: ", "Запуск при входе: ") + login.explanation))
        let loginStatus = SMAppService.mainApp.status
        let launchAtLogin = SettingButton(tr("Launch at login", "Запускать при входе"), perform: {})
        launchAtLogin.setButtonType(.switch)
        switch loginStatus {
        case .enabled, .requiresApproval: launchAtLogin.state = .on
        case .notRegistered: launchAtLogin.state = .off
        case .notFound: launchAtLogin.state = .off; launchAtLogin.isEnabled = false
        @unknown default: launchAtLogin.state = .off; launchAtLogin.isEnabled = false
        }
        launchAtLogin.perform = { [weak self, weak launchAtLogin] in
            guard let self else { return }
            if launchAtLogin?.state == .on {
                self.login.enable()
                self.refresh()
            } else {
                Task { await self.login.disable(); self.refresh() }
            }
        }
        general.addArrangedSubview(launchAtLogin)
        if case .requiresApproval = loginStatus {
            button(general, tr("Open Login Items settings…", "Открыть настройки объектов входа…")) { [weak self] in self?.login.openSettings() }
        } else if login.error != nil {
            button(general, tr("Open Login Items settings…", "Открыть настройки объектов входа…")) { [weak self] in self?.login.openSettings() }
        }
        toggle(general, tr("Hide system Dock while WMac runs", "Скрывать системный Dock, пока работает WMac"), value.hideSystemDock) { [weak self] on in
            guard let self else { return }
            if on { self.confirmDockHiding() }
            else { self.runtime.settings.edit { $0.hideSystemDock = false } }
        }
        switch runtime.dockVisibility.status {
        case .active:
            general.addArrangedSubview(text(tr("System Dock hidden", "Системный Dock скрыт")))
        case .failed(let reason):
            general.addArrangedSubview(text(tr("Could not hide Dock: ", "Не удалось скрыть Dock: ") + reason))
        case .inactive:
            if value.hideSystemDock && runtime.displays.hidden {
                general.addArrangedSubview(text(tr("Paused: WMac taskbars are hidden", "Приостановлено: панели WMac скрыты")))
            }
        }
        if runtime.dockVisibility.needsRecovery {
            button(general, tr("Restore system Dock", "Восстановить системный Dock")) { [weak self] in self?.runtime.restoreSystemDock() }
        }
        button(general, tr("Dock settings…", "Настройки Dock…")) { [weak self] in self?.runtime.dockSettings() }
        button(general, tr("Reset settings…", "Сбросить настройки…")) { [weak self] in self?.confirmReset(recovery: false) }
        let appearance = section(tr("Appearance", "Вид"))
        appearance.addArrangedSubview(text(tr("Taskbar Button Style", "Стиль кнопок панели")))
        let style = NSPopUpButton()
        style.identifier = NSUserInterfaceItemIdentifier("buttonStyle")
        style.addItems(withTitles: [tr("Icons only", "Только иконки"), tr("Instance numbers", "Номера экземпляров"),
                                   tr("Application names", "Названия приложений"), tr("Window titles", "Заголовки окон")])
        style.selectItem(at: TaskbarButtonStyle.allCases.firstIndex(of: value.buttonStyle) ?? 0)
        style.target = self; style.action = #selector(buttonStyleChanged(_:))
        style.isEnabled = runtime.settings.ready
        style.setAccessibilityLabel(tr("Taskbar Button Style", "Стиль кнопок панели"))
        appearance.addArrangedSubview(style)
        appearance.addArrangedSubview(text(tr("Maximum Button Width: \(Int(value.maximumButtonWidth)) pt", "Максимальная ширина кнопки: \(Int(value.maximumButtonWidth)) пт")))
        let buttonWidth = NSSlider(value: value.maximumButtonWidth, minValue: 80, maxValue: 320, target: self, action: #selector(buttonWidthChanged(_:)))
        buttonWidth.identifier = NSUserInterfaceItemIdentifier("maximumButtonWidth")
        buttonWidth.isContinuous = false
        buttonWidth.isEnabled = runtime.settings.ready && value.buttonStyle != .iconsOnly
        buttonWidth.widthAnchor.constraint(equalToConstant: 380).isActive = true
        buttonWidth.setAccessibilityLabel(tr("Maximum Button Width", "Максимальная ширина кнопки"))
        appearance.addArrangedSubview(buttonWidth)
        appearance.addArrangedSubview(text(tr("Magnification is available in Icons only mode; your setting is preserved.", "Увеличение доступно в режиме «Только иконки»; настройка сохраняется.")))
        appearance.addArrangedSubview(text(tr("Panel height: \(Int(value.height)) pt", "Высота панели: \(Int(value.height)) пт")))
        let height = LiveSettingsSlider(value: value.height, minValue: 40, maxValue: 64, target: self, action: #selector(heightChanged(_:)))
        height.identifier = NSUserInterfaceItemIdentifier("height"); height.isContinuous = true; height.numberOfTickMarks = 25; height.allowsTickMarkValuesOnly = true; height.setAccessibilityLabel(tr("Panel height", "Высота панели")); height.widthAnchor.constraint(equalToConstant: 380).isActive = true; appearance.addArrangedSubview(height)
        appearance.addArrangedSubview(text(tr("Process Resource Monitoring", "Мониторинг ресурсов процессов")))
        let resourceMode = NSPopUpButton()
        resourceMode.identifier = NSUserInterfaceItemIdentifier("resourceIndicators")
        resourceMode.addItems(withTitles: [tr("Disabled", "Отключено"), tr("On demand", "По запросу"), tr("On hover (live)", "При наведении (в реальном времени)")])
        resourceMode.selectItem(at: ProcessResourceIndicators.allCases.firstIndex(of: value.resourceIndicators) ?? 1)
        resourceMode.target = self; resourceMode.action = #selector(resourceIndicatorsChanged(_:))
        resourceMode.isEnabled = runtime.settings.ready
        appearance.addArrangedSubview(resourceMode)
        appearance.addArrangedSubview(text(tr("Resource Card Style", "Стиль карточек ресурсов")))
        let styles = NSStackView()
        styles.orientation = .horizontal; styles.spacing = 12; styles.alignment = .top
        for (index, cardStyle) in ResourceCardStyle.allCases.enumerated() {
            let column = NSStackView(); column.orientation = .vertical; column.alignment = .centerX; column.spacing = 5
            let title = cardStyle == .compact ? tr("Compact", "Компактный") : tr("Structured", "Подробный")
            let choice = NSButton(radioButtonWithTitle: title, target: self, action: #selector(resourceCardStyleChanged(_:)))
            choice.tag = index; choice.identifier = NSUserInterfaceItemIdentifier("resourceCardStyle-\(cardStyle.rawValue)")
            choice.state = value.resourceCardStyle == cardStyle ? .on : .off
            choice.isEnabled = runtime.settings.ready
            let preview: NSView
            let name = cardStyle == .compact ? "ResourceCardCompact" : "ResourceCardStructured"
            if let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
               let image = NSImage(contentsOf: url) {
                let imageButton = NSButton(image: image, target: self, action: #selector(resourceCardStyleChanged(_:)))
                imageButton.tag = index; imageButton.isBordered = false
                imageButton.imageScaling = .scaleProportionallyUpOrDown
                imageButton.isEnabled = runtime.settings.ready
                imageButton.setAccessibilityLabel(title)
                preview = imageButton
            } else {
                preview = ResourceCardStylePreview(style: cardStyle)
            }
            preview.widthAnchor.constraint(equalToConstant: 136).isActive = true
            preview.heightAnchor.constraint(equalToConstant: 158).isActive = true
            column.addArrangedSubview(preview); column.addArrangedSubview(choice)
            styles.addArrangedSubview(column)
        }
        appearance.addArrangedSubview(styles)
        appearance.addArrangedSubview(text(tr("Concept previews; available metrics are shown in the live cards.", "Эскизы оформления; в карточках показываются доступные метрики.")))
        appearance.addArrangedSubview(text(tr("Cards appear in Always visible mode. CPU is a share of all logical cores; RAM is RSS with a logarithmic bar. Exact process data is in the process menu.",
            "Карточки видны в режиме «Всегда видны». CPU — доля всех логических ядер; RAM — RSS с логарифмической шкалой. Точные данные в меню процесса.")))
        let base = DockMagnificationLayout.baseSize(panelHeight: value.height)
        let magnificationLabel = value.magnification == 0 ? tr("Off", "Выкл.") : "\(Int(value.maximumIconSize)) pt"
        appearance.addArrangedSubview(text(tr("Magnification: \(magnificationLabel)", "Увеличение: \(magnificationLabel)")))
        let magnification = LiveSettingsSlider(value: value.magnification == 0 ? base : value.maximumIconSize, minValue: base, maxValue: 128, target: self, action: #selector(magnificationChanged(_:)))
        magnification.identifier = NSUserInterfaceItemIdentifier("magnification")
        magnification.isContinuous = true
        magnification.setAccessibilityLabel(tr("Magnification (Off to 128 pt)", "Увеличение (Выкл. — 128 пт)"))
        magnification.widthAnchor.constraint(equalToConstant: 380).isActive = true
        appearance.addArrangedSubview(magnification)
        let theme = NSPopUpButton(); theme.identifier = NSUserInterfaceItemIdentifier("theme"); theme.addItems(withTitles: [tr("System", "Системная"), tr("Light", "Светлая"), tr("Dark", "Тёмная")]); theme.selectItem(at: WMacSettings.Theme.allCases.firstIndex(of: value.theme) ?? 0); theme.target = self; theme.action = #selector(themeChanged(_:)); theme.setAccessibilityLabel(tr("Appearance", "Оформление")); appearance.addArrangedSubview(theme)
        appearance.addArrangedSubview(text(tr("Background opacity: \(Int(value.opacity * 100))% (35–100%). Full labels are available in tooltips.", "Непрозрачность фона: \(Int(value.opacity * 100))% (35–100%). Полные подписи доступны в подсказках.")))
        let opacity = NSSlider(value: value.opacity, minValue: 0.35, maxValue: 1, target: self, action: #selector(opacityChanged(_:))); opacity.identifier = NSUserInterfaceItemIdentifier("opacity"); opacity.isContinuous = false; opacity.widthAnchor.constraint(equalToConstant: 380).isActive = true; opacity.setAccessibilityLabel(tr("Background opacity", "Непрозрачность фона")); appearance.addArrangedSubview(opacity)
        for slider in [height, magnification] {
            slider.trackingChanged = { [weak self] tracking in
                self?.sliderTracking = tracking
                if !tracking { self?.refresh() }
            }
        }
        for control in [height as NSControl, magnification, theme, opacity] { control.isEnabled = runtime.settings.ready }
        magnification.isEnabled = runtime.settings.ready && value.buttonStyle == .iconsOnly
        let behavior = section(tr("Behavior", "Поведение"))
        behavior.addArrangedSubview(text(tr("Taskbar Grouping", "Группировка панели")))
        let grouping = NSPopUpButton()
        grouping.identifier = NSUserInterfaceItemIdentifier("taskbarGrouping")
        let groupingLabels = [tr("By Process", "По процессу"), tr("By Application", "По приложению"), tr("By Window", "По окну")]
        grouping.addItems(withTitles: groupingLabels)
        grouping.selectItem(at: TaskbarGrouping.allCases.firstIndex(of: value.taskbarGrouping) ?? 0)
        grouping.target = self; grouping.action = #selector(groupingChanged(_:))
        grouping.isEnabled = runtime.settings.ready
        behavior.addArrangedSubview(grouping)
        behavior.addArrangedSubview(text(tr("Per-Application Grouping", "Группировка отдельных приложений")))
        let groupingApps = Set(runtime.coordinator.pins.map { $0.pin.application } +
            runtime.coordinator.snapshot.buttons.compactMap(\.application) + value.appGroupingPreferences.map(\.application))
        for app in groupingApps.sorted(by: { $0.url.path < $1.url.path }) {
            behavior.addArrangedSubview(text(app.url.deletingPathExtension().lastPathComponent))
            let choice = NSPopUpButton()
            choice.addItems(withTitles: [tr("Use global setting", "Общая настройка")] + groupingLabels)
            for item in choice.itemArray { item.representedObject = app }
            let mode = value.appGroupingPreferences.first { $0.application == app }?.mode
            choice.selectItem(at: mode.flatMap { TaskbarGrouping.allCases.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
            choice.target = self; choice.action = #selector(appGroupingChanged(_:))
            choice.isEnabled = runtime.settings.ready
            behavior.addArrangedSubview(choice)
        }
        behavior.addArrangedSubview(text(tr("By Window falls back to By Process when Accessibility is unavailable.", "Без Универсального доступа режим «По окну» использует представление по процессам.")))
        behavior.addArrangedSubview(text(tr("Shift-click always requests a new independent instance.", "Shift + клик всегда запрашивает новый независимый экземпляр.")))
        toggle(behavior, tr("Middle-click requests a new instance", "Средний клик запрашивает новый экземпляр"), value.middleClick) { [weak self] on in self?.runtime.settings.edit { $0.middleClick = on } }
        behavior.addArrangedSubview(text(tr("Click an instance to switch to it; click the active instance again to minimize its window. Window control requires Accessibility. Without it, the exact process is activated.", "Нажмите на экземпляр, чтобы переключиться на него; повторное нажатие на активный экземпляр свернёт его окно. Для управления окнами нужен Универсальный доступ. Без него активируется точный процесс.")))
        toggle(behavior, tr("Keep maximized windows above WMac taskbar", "Не перекрывать развёрнутые окна панелью WMac"), value.reserveTaskbarSpace) { [weak self] on in
            self?.runtime.settings.edit { $0.reserveTaskbarSpace = on }
        }
        behavior.addArrangedSubview(text(tr("Uses Accessibility to adjust ordinary maximized and tiled windows. Fullscreen and manually positioned windows are excluded. Changes are best-effort and revert when the feature is disabled, unless the window was changed again.", "Использует Универсальный доступ для изменения обычных развёрнутых окон и окон в плиточной раскладке. Полноэкранные и вручную размещённые окна не затрагиваются. При отключении геометрия восстанавливается, если окно не изменяли после коррекции.")))
        toggle(behavior, tr("Enable window arrangement shortcuts", "Включить сочетания для расположения окон"), value.windowArrangementShortcuts) { [weak self] on in
            self?.runtime.settings.edit { $0.windowArrangementShortcuts = on }
        }
        behavior.addArrangedSubview(text(tr("Control+Option+arrows place the current window; U/I/J/K choose corners; D/F/G and E/R/T choose thirds; Enter maximizes; Shift+Up maximizes height; = and - resize; C centers; Delete restores. Requires Accessibility.", "Control+Option+стрелки размещают текущее окно; U/I/J/K выбирают углы; D/F/G и E/R/T — трети; Enter разворачивает; Shift+↑ растягивает по высоте; = и - меняют размер; C центрирует; Delete восстанавливает. Нужен Универсальный доступ.")))
        if let status = runtime.windowArrangementShortcuts.statusMessage { behavior.addArrangedSubview(text(status)) }
        let previews = section(tr("Window Previews", "Предпросмотр окон"))
        previews.addArrangedSubview(text(tr("Preview Layout", "Вид предпросмотра")))
        let layout = NSPopUpButton()
        layout.identifier = NSUserInterfaceItemIdentifier("previewLayout")
        layout.addItems(withTitles: [tr("Thumbnails", "Миниатюры"), tr("List", "Список"), tr("Automatic", "Автоматически")])
        layout.selectItem(at: PreviewLayout.allCases.firstIndex(of: value.previewLayout) ?? 0)
        layout.target = self; layout.action = #selector(previewLayoutChanged(_:))
        layout.isEnabled = runtime.settings.ready
        previews.addArrangedSubview(layout)
        previews.addArrangedSubview(text(tr("Automatic opens a list for more than four windows. List never captures thumbnails.", "Автоматический режим открывает список при числе окон больше четырёх. В списке снимки не создаются.")))
        previews.addArrangedSubview(text(tr("Show window cards after hovering over a running instance for 450 ms.", "Показывать карточки окон спустя 450 мс наведения на запущенный экземпляр.")))
        let hover = NSPopUpButton()
        hover.identifier = NSUserInterfaceItemIdentifier("hoverPreviews")
        hover.addItems(withTitles: [tr("Automatic (1+ windows)", "Автоматически (1+ окно)"), tr("Disabled", "Отключено")])
        hover.selectItem(at: HoverPreviewMode.selectableCases.firstIndex(of: value.hoverPreviews) ?? 0)
        hover.target = self; hover.action = #selector(hoverChanged(_:))
        hover.isEnabled = runtime.settings.ready
        hover.setAccessibilityLabel(tr("Hover previews", "Предпросмотр при наведении"))
        previews.addArrangedSubview(hover)
        toggle(previews, tr("Show real window thumbnails", "Показывать настоящие миниатюры окон"), value.showWindowThumbnails) { [weak self] on in
            self?.runtime.settings.edit { $0.showWindowThumbnails = on }
        }
        previews.addArrangedSubview(text(tr("Window thumbnails require optional Screen Recording permission. Window selection remains available without it.", "Для миниатюр необходимо дополнительное разрешение на запись экрана. Выбор окон работает и без него.")))
        previews.addArrangedSubview(text(CGPreflightScreenCaptureAccess() ? tr("Screen Recording: enabled", "Запись экрана: разрешена") : tr("Screen Recording: not granted", "Запись экрана: нет разрешения")))
        button(previews, tr("Allow window thumbnails…", "Разрешить миниатюры окон…")) { [weak self] in
            self?.runtime.requestScreenRecording()
        }
        previews.addArrangedSubview(text(tr("Per-application overrides (all its instances):", "Переопределения для приложений (все экземпляры):")))
        let definitions = Set(runtime.coordinator.pins.map { $0.pin.application } + runtime.coordinator.snapshot.buttons.compactMap(\.application) + value.appPreviewPreferences.map(\.application))
        for app in definitions.sorted(by: { $0.url.path < $1.url.path }) {
            let title = text(app.url.deletingPathExtension().lastPathComponent)
            previews.addArrangedSubview(title)
            let choice = NSPopUpButton()
            choice.addItems(withTitles: [tr("Use global setting", "Общая настройка"), tr("Always", "Всегда"), tr("Disabled", "Отключено")])
            for item in choice.itemArray { item.representedObject = app }
            switch value.appPreviewPreferences.first(where: { $0.application == app })?.mode {
            case .always: choice.selectItem(at: 1)
            case .disabled: choice.selectItem(at: 2)
            case nil: choice.selectItem(at: 0)
            }
            choice.target = self; choice.action = #selector(appHoverChanged(_:))
            choice.isEnabled = runtime.settings.ready
            choice.setAccessibilityLabel(tr("Hover preview for ", "Предпросмотр для ") + app.url.lastPathComponent)
            previews.addArrangedSubview(choice)
        }
        let permissions = section(tr("Permissions", "Разрешения"))
        permissions.addArrangedSubview(text(runtime.permissions.trusted ? tr("Accessibility: enabled", "Универсальный доступ: включён") : tr("Accessibility: unavailable", "Универсальный доступ: недоступен")))
        permissions.addArrangedSubview(text(tr("Accessibility enables window listing, selection, restore and minimization. Process discovery, pins, launching, switching by PID and termination work without it. Screen Recording is requested only when the user explicitly enables thumbnails.", "Универсальный доступ позволяет выбирать, восстанавливать и сворачивать окна. Процессы, закрепления, запуск, переключение по PID и завершение работают без него. Запись экрана запрашивается только после явного разрешения пользователя.")))
        if !runtime.permissions.trusted {
            button(permissions, tr("Configure Accessibility…", "Настроить Универсальный доступ…")) { [weak self] in self?.runtime.permissionSettings() }
        }
        tabs.selectTabViewItem(at: max(0, min(selected, tabs.numberOfTabViewItems - 1)))
        for (index, item) in tabs.tabViewItems.enumerated() where index < scrollPositions.count {
            guard let scroll = item.view as? NSScrollView else { continue }
            scroll.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: scrollPositions[index])
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if let focused {
            func matching(_ view: NSView) -> NSView? {
                if view.identifier == focused { return view }
                return view.subviews.lazy.compactMap { matching($0) }.first
            }
            if let root = tabs.selectedTabViewItem?.view, let next = matching(root) { window?.makeFirstResponder(next) }
        }
    }
    @objc private func resourceCardStyleChanged(_ sender: NSButton) {
        guard ResourceCardStyle.allCases.indices.contains(sender.tag) else { return }
        let style = ResourceCardStyle.allCases[sender.tag]
        runtime.settings.edit { $0.resourceCardStyle = style }
    }
    @objc private func resourceIndicatorsChanged(_ sender: NSPopUpButton) {
        guard ProcessResourceIndicators.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let mode = ProcessResourceIndicators.allCases[sender.indexOfSelectedItem]
        runtime.settings.edit { $0.resourceIndicators = mode }
    }
    @objc private func previewLayoutChanged(_ sender: NSPopUpButton) {
        guard PreviewLayout.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let layout = PreviewLayout.allCases[sender.indexOfSelectedItem]
        runtime.settings.edit { $0.previewLayout = layout }
    }
    @objc private func groupingChanged(_ sender: NSPopUpButton) {
        guard TaskbarGrouping.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let mode = TaskbarGrouping.allCases[sender.indexOfSelectedItem]
        runtime.settings.edit { $0.taskbarGrouping = mode }
    }
    @objc private func appGroupingChanged(_ sender: NSPopUpButton) {
        guard let app = sender.selectedItem?.representedObject as? AppDefinition else { return }
        let index = sender.indexOfSelectedItem - 1
        let mode = TaskbarGrouping.allCases.indices.contains(index) ? TaskbarGrouping.allCases[index] : nil
        runtime.settings.edit { $0.setGroupingOverride(mode, for: app) }
    }
    @objc private func buttonStyleChanged(_ sender: NSPopUpButton) {
        guard TaskbarButtonStyle.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let style = TaskbarButtonStyle.allCases[sender.indexOfSelectedItem]
        runtime.settings.edit { $0.buttonStyle = style }
    }
    @objc private func buttonWidthChanged(_ sender: NSSlider) {
        let width = sender.doubleValue.rounded()
        runtime.settings.edit { $0.maximumButtonWidth = width }
    }
    @objc private func hoverChanged(_ sender: NSPopUpButton) {
        guard HoverPreviewMode.selectableCases.indices.contains(sender.indexOfSelectedItem) else { return }
        let selected = HoverPreviewMode.selectableCases[sender.indexOfSelectedItem]
        runtime.settings.edit { $0.hoverPreviews = selected }
    }
    @objc private func appHoverChanged(_ sender: NSPopUpButton) {
        guard let app = sender.selectedItem?.representedObject as? AppDefinition else { return }
        let selection: AppHoverPreviewMode? = sender.indexOfSelectedItem == 1 ? .always :
            (sender.indexOfSelectedItem == 2 ? .disabled : nil)
        runtime.settings.edit { $0.setHoverOverride(selection, for: app) }
    }
    @objc private func magnificationChanged(_ sender: NSSlider) {
        let value = sender.doubleValue <= sender.minValue + 0.5 ? 0 : max(sender.minValue + 1, sender.doubleValue.rounded())
        runtime.settings.edit { $0.magnification = value }
    }
    @objc private func heightChanged(_ sender: NSSlider) { let v = sender.doubleValue; runtime.settings.edit { $0.height = v } }
    @objc private func themeChanged(_ sender: NSPopUpButton) { let v = WMacSettings.Theme.allCases[sender.indexOfSelectedItem]; runtime.settings.edit { $0.theme = v } }
    @objc private func opacityChanged(_ sender: NSSlider) { let v = sender.doubleValue; runtime.settings.edit { $0.opacity = v } }
    private func confirmDockHiding() {
        runtime.confirmDockHiding(sheetFor: window) { [weak self] in self?.refresh() }
    }
    private func confirmReset(recovery: Bool) {
        let alert = NSAlert(); alert.messageText = tr("Restore default settings?", "Восстановить исходные настройки?")
        alert.informativeText = tr("Pins and their order are preserved. Login registration is controlled separately. Recovery keeps a copy of the original settings file.", "Закрепления и порядок сохранятся. Запуск при входе управляется отдельно. Восстановление сохраняет копию исходного файла.")
        alert.addButton(withTitle: tr("Restore", "Восстановить")); alert.addButton(withTitle: tr("Cancel", "Отмена"))
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn, let self else { return }
            if recovery { runtime.settings.recover() }
            else { runtime.settings.edit { $0 = WMacSettings(); $0.dockGuidanceSeen = true } }
        }
    }
}


// Static examples do not start a resource sampling cycle.
@MainActor private final class ResourceCardStylePreview: NSView {
    let style: ResourceCardStyle
    init(style: ResourceCardStyle) {
        self.style = style
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityLabel(style == .compact ? tr("Compact resource card example", "Пример компактной карточки") : tr("Structured resource card example", "Пример подробной карточки"))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        NSColor.controlBackgroundColor.setFill(); path.fill()
        NSColor.separatorColor.setStroke(); path.stroke()
        let h = CGFloat(style.cardHeight)
        NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil)?.draw(in: NSRect(x: bounds.midX - 18, y: h + 13, width: 36, height: 36))
        ResourceCardRenderer.draw(.init(cpuPercent: Double(ProcessInfo.processInfo.activeProcessorCount) * 38,
            rssBytes: 2_061_584_302, instanceCount: 1, threadCount: 42),
            style: style, in: NSRect(x: bounds.midX - 56, y: 7, width: 112, height: h), flipped: false)
    }
}
