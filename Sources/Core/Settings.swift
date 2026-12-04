import Foundation

enum HoverPreviewMode: String, Codable, CaseIterable, Sendable {
    case automatic, always, disabled

    // Keep decoding the previous global Always value while omitting this now
    // redundant choice from settings. Per-app Always overrides remain available.
    static var selectableCases: [Self] { [.automatic, .disabled] }
}
enum AppHoverPreviewMode: String, Codable, CaseIterable, Sendable { case always, disabled }
struct AppPreviewPreference: Codable, Equatable, Sendable {
    var application: AppDefinition
    var mode: AppHoverPreviewMode
}
enum TaskbarButtonStyle: String, Codable, CaseIterable, Sendable {
    case iconsOnly, instanceNumbers, applicationNames, windowTitles
}

enum ProcessResourceIndicators: String, Codable, CaseIterable, Sendable {
    case disabled, onDemand, alwaysVisible
}
enum ResourceCardStyle: String, Codable, CaseIterable, Sendable {
    case compact, structured
    var cardHeight: Double { self == .compact ? 46 : 100 }
    static let minimumWidth: Double = 112
}
enum PreviewLayout: String, Codable, CaseIterable, Sendable {
    case thumbnails, list, automatic
    func usesList(windowCount: Int) -> Bool { self == .list || (self == .automatic && windowCount > 4) }
}
enum TaskbarGrouping: String, Codable, CaseIterable, Sendable {
    case byProcess, byApplication, byWindow
}
struct AppGroupingPreference: Codable, Equatable, Sendable {
    let application: AppDefinition
    let mode: TaskbarGrouping
}
struct WMacSettings: Codable, Equatable, Sendable {
    enum Theme: String, Codable, CaseIterable, Sendable { case system, light, dark }
    var resourceIndicators: ProcessResourceIndicators = .onDemand
    var resourceCardStyle: ResourceCardStyle = .compact
    var effectivePanelHeight: Double { height }
    var showsHoverResources: Bool { resourceIndicators == .alwaysVisible }
    func shouldOpenHoverCard(_ windowCount: Int, app: AppDefinition?) -> Bool {
        showsHoverResources || shouldPreview(windowCount, app: app)
    }
    var previewLayout: PreviewLayout = .thumbnails
    var taskbarGrouping: TaskbarGrouping = .byProcess
    var appGroupingPreferences: [AppGroupingPreference] = []
    func grouping(for app: AppDefinition?) -> TaskbarGrouping {
        app.flatMap { definition in appGroupingPreferences.first { $0.application == definition }?.mode } ?? taskbarGrouping
    }
    mutating func setGroupingOverride(_ mode: TaskbarGrouping?, for app: AppDefinition) {
        appGroupingPreferences.removeAll { $0.application == app }
        if let mode { appGroupingPreferences.append(.init(application: app, mode: mode)) }
    }
    var buttonStyle: TaskbarButtonStyle = .iconsOnly
    var maximumButtonWidth: Double = 180
    var magnificationEnabled: Bool { magnification > 0 && buttonStyle == .iconsOnly }
    var allDisplays = true
    var height: Double = 52
    /// Zero disables magnification; positive values are absolute points.
    var magnification: Double = 0
    var maximumIconSize: Double { magnification == 0 ? 0 : max(DockMagnificationLayout.baseSize(panelHeight: height) + 1, magnification) }
    /// Background opacity only; controls remain fully opaque.
    var opacity: Double = 0.85
    var theme: Theme = .system
    var middleClick = true
    var dockGuidanceSeen = false
    var hideSystemDock = false
    var hoverPreviews: HoverPreviewMode = .automatic
    var showWindowThumbnails = true
    var appPreviewPreferences: [AppPreviewPreference] = []
    var windowArrangementShortcuts = false
    var reserveTaskbarSpace = false

    func hoverMode(for app: AppDefinition?) -> HoverPreviewMode {
        guard let app, let mode = appPreviewPreferences.first(where: { $0.application == app })?.mode else { return hoverPreviews }
        return mode == .always ? .always : .disabled
    }
    func shouldPreview(_ windowCount: Int, app: AppDefinition?) -> Bool {
        switch hoverMode(for: app) {
        case .automatic: return windowCount >= 1
        case .always: return windowCount >= 1
        case .disabled: return false
        }
    }
    mutating func setHoverOverride(_ mode: AppHoverPreviewMode?, for app: AppDefinition) {
        appPreviewPreferences.removeAll { $0.application == app }
        if let mode { appPreviewPreferences.append(AppPreviewPreference(application: app, mode: mode)) }
    }

    init() {}
    enum CodingKeys: String, CodingKey {
        case resourceIndicators, resourceCardStyle, previewLayout, taskbarGrouping, appGroupingPreferences, buttonStyle, maximumButtonWidth, allDisplays, height, magnification, opacity, theme, middleClick, dockGuidanceSeen, hideSystemDock, hoverPreviews, showWindowThumbnails, appPreviewPreferences, windowArrangementShortcuts, reserveTaskbarSpace
    }
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resourceIndicators = try c.decodeIfPresent(ProcessResourceIndicators.self, forKey: .resourceIndicators) ?? .onDemand
        resourceCardStyle = try c.decodeIfPresent(ResourceCardStyle.self, forKey: .resourceCardStyle) ?? .compact
        previewLayout = try c.decodeIfPresent(PreviewLayout.self, forKey: .previewLayout) ?? .thumbnails
        taskbarGrouping = try c.decodeIfPresent(TaskbarGrouping.self, forKey: .taskbarGrouping) ?? .byProcess
        appGroupingPreferences = try c.decodeIfPresent([AppGroupingPreference].self, forKey: .appGroupingPreferences) ?? []
        buttonStyle = try c.decodeIfPresent(TaskbarButtonStyle.self, forKey: .buttonStyle) ?? .iconsOnly
        maximumButtonWidth = try c.decodeIfPresent(Double.self, forKey: .maximumButtonWidth) ?? 180
        allDisplays = try c.decodeIfPresent(Bool.self, forKey: .allDisplays) ?? allDisplays
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? height
        magnification = try c.decodeIfPresent(Double.self, forKey: .magnification) ?? 0
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? opacity
        theme = try c.decodeIfPresent(Theme.self, forKey: .theme) ?? theme
        middleClick = try c.decodeIfPresent(Bool.self, forKey: .middleClick) ?? middleClick
        dockGuidanceSeen = try c.decodeIfPresent(Bool.self, forKey: .dockGuidanceSeen) ?? dockGuidanceSeen
        hideSystemDock = try c.decodeIfPresent(Bool.self, forKey: .hideSystemDock) ?? false
        hoverPreviews = try c.decodeIfPresent(HoverPreviewMode.self, forKey: .hoverPreviews) ?? .automatic
        showWindowThumbnails = try c.decodeIfPresent(Bool.self, forKey: .showWindowThumbnails) ?? true
        appPreviewPreferences = try c.decodeIfPresent([AppPreviewPreference].self, forKey: .appPreviewPreferences) ?? []
        windowArrangementShortcuts = try c.decodeIfPresent(Bool.self, forKey: .windowArrangementShortcuts) ?? false
        reserveTaskbarSpace = try c.decodeIfPresent(Bool.self, forKey: .reserveTaskbarSpace) ?? false
    }
    func validated() throws -> Self {
        guard Set(appGroupingPreferences.map(\.application)).count == appGroupingPreferences.count,
              appGroupingPreferences.allSatisfy({ $0.application.url.isFileURL && !$0.application.bundleID.isEmpty }),
              maximumButtonWidth.isFinite, (80...320).contains(maximumButtonWidth),
              magnification.isFinite, (magnification == 0 || (29...128).contains(magnification)),
              height.isFinite, (40...64).contains(height), opacity.isFinite, (0.35...1).contains(opacity),
              appPreviewPreferences.allSatisfy({ $0.application.url.isFileURL && !$0.application.bundleID.isEmpty }),
              Set(appPreviewPreferences.map(\.application)).count == appPreviewPreferences.count else { throw SettingsError.invalid }
        return self
    }
}
enum SettingsError: LocalizedError {
    case invalid, unsupported(Int)
    var errorDescription: String? {
        let ru = Locale.preferredLanguages.first?.hasPrefix("ru") == true
        switch self {
        case .invalid: return ru ? "Некорректный файл настроек. Исходный файл сохранён." : "Invalid settings file. The original file is preserved."
        case .unsupported(let v): return ru ? "Версия настроек \(v) не поддерживается. Исходный файл сохранён." : "Settings version \(v) is unsupported. The original file is preserved."
        }
    }
}
actor SettingsStore {
    static var defaultURL: URL { PinStore.defaultURL.deletingLastPathComponent().appendingPathComponent("settings.json") }
    struct Document: Codable { let version: Int; let settings: WMacSettings }
    struct Legacy: Codable { let version: Int; let allDisplays: Bool; let height: Double; let middleClick: Bool }
    private let url: URL
    private let io: PinStorageIO
    init(url: URL = SettingsStore.defaultURL, io: PinStorageIO = PinStorageIO()) { self.url = url; self.io = io }
    func load() throws -> WMacSettings {
        guard io.exists(url) else { return WMacSettings() }
        let data = try io.read(url)
        struct Header: Decodable { let version: Int }
        let version = try JSONDecoder().decode(Header.self, from: data).version
        let result: WMacSettings
        switch version {
        case 2, 3, 4, 5: result = try JSONDecoder().decode(Document.self, from: data).settings
        case 1:
            let old = try JSONDecoder().decode(Legacy.self, from: data)
            var migrated = WMacSettings(); migrated.allDisplays = old.allDisplays; migrated.height = old.height; migrated.middleClick = old.middleClick
            result = migrated
        default: throw SettingsError.unsupported(version)
        }
        let valid = try result.validated()
        if version != 5 { try save(valid) }
        return valid
    }
    func save(_ value: WMacSettings) throws {
        let valid = try value.validated()
        try io.write(JSONEncoder().encode(Document(version: 5, settings: valid)), url)
    }
    /// Explicit recovery preserves the exact damaged/future file before replacement.
    func recover() throws -> WMacSettings {
        if io.exists(url) {
            let backup = url.deletingLastPathComponent().appendingPathComponent("settings-recovery-\(UUID().uuidString).json")
            try io.write(io.read(url), backup)
        }
        let value = WMacSettings(); try save(value); return value
    }
}
@MainActor final class SettingsController {
    let store: SettingsStore
    private(set) var value = WMacSettings()
    private(set) var ready = false
    private(set) var failure: String?
    private var tail: Task<Void, Never>?
    var changed: (() -> Void)?
    init(store: SettingsStore = SettingsStore()) { self.store = store }
    private func enqueue(_ action: @escaping @MainActor (SettingsController) async throws -> WMacSettings) {
        let previous = tail
        tail = Task { [self] in
            await previous?.value
            do { value = try await action(self); ready = true; failure = nil }
            catch { failure = error.localizedDescription }
            changed?()
        }
    }
    func load() { enqueue { owner in owner.ready = false; return try await owner.store.load() } }
    func edit(_ transform: @escaping @MainActor (inout WMacSettings) -> Void) {
        enqueue { owner in
            guard owner.ready else { throw SettingsError.invalid }
            var next = owner.value; transform(&next); try await owner.store.save(next); return next
        }
    }
    func recover() { enqueue { try await $0.store.recover() } }
    func settled() async { await tail?.value }
}
