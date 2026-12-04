import Foundation

struct SavedWindowPlacement: Codable, Equatable, Sendable {
    let displayUUID: UUID
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }
}

struct Pin: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let application: AppDefinition
    let name: String
    let bookmark: Data?
    let savedWindowPlacement: SavedWindowPlacement?
    init(id: UUID = UUID(), application: AppDefinition, name: String, bookmark: Data? = nil,
         savedWindowPlacement: SavedWindowPlacement? = nil) {
        self.id = id; self.application = application; self.name = name; self.bookmark = bookmark
        self.savedWindowPlacement = savedWindowPlacement
    }
    func withPlacement(_ placement: SavedWindowPlacement?) -> Pin {
        Pin(id: id, application: application, name: name, bookmark: bookmark, savedWindowPlacement: placement)
    }
}
enum PinAvailability: String, Sendable { case available, missing }
struct ResolvedPin: Equatable, Sendable {
    let pin: Pin
    let availability: PinAvailability
    let recoveryNote: String?
}
enum TaskbarButtonID: Hashable, Sendable { case pin(UUID), instance(InstanceID), application(AppDefinition), window(WindowIdentity) }
struct TaskbarButton: Identifiable, Sendable {
    let id: TaskbarButtonID
    let pinID: UUID?
    let application: AppDefinition?
    let instance: Instance?
    let name: String
    let ordinal: Int?
    let isActive: Bool
    let availability: PinAvailability
    var customName: String? = nil
    var grouping: TaskbarGrouping = .byProcess
    var groupedMembers: [InstanceID] = []
    var window: WindowReference? = nil
    var memberIDs: [InstanceID] { groupedMembers.isEmpty ? (instance.map { [$0.id] } ?? []) : groupedMembers }
    var tooltip: String { ordinal.map { "\(customName ?? name) — instance \($0)" } ?? (customName ?? name) }
    func displayTitle(style: TaskbarButtonStyle, windowTitle: String?) -> String? {
        guard style != .iconsOnly else { return nil }
        if let customName { return customName }
        switch style {
        case .iconsOnly: return nil
        case .instanceNumbers: return ordinal.map { "#\($0)" }
        case .applicationNames: return name
        case .windowTitles:
            if let windowTitle = window?.title ?? windowTitle, !windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return windowTitle }
            return name
        }
    }
}
struct TaskbarSnapshot: Sendable {
    let buttons: [TaskbarButton]
    let activeInstance: InstanceID?
}

/// Persistent positions never contain PIDs. An application may have several distinct
/// slots, allowing independent instances to occupy remembered positions.
enum TaskbarLayoutSlot: Codable, Hashable, Sendable {
    case pin(UUID)
    case application(AppDefinition, UUID)
}

/// A process without a usable application identity can move for this session, but
/// cannot be restored after WMac restarts.
enum TaskbarPlacement: Hashable, Sendable {
    case saved(TaskbarLayoutSlot)
    case temporary(InstanceID)

    var persistent: TaskbarLayoutSlot? {
        if case .saved(let value) = self { return value }
        return nil
    }
}

/// Sole composer. Panels only render its ordered snapshot and never assign a
/// process to a pin or choose a persistent slot.
@MainActor final class TaskbarCoordinator {
    private(set) var pins: [ResolvedPin] = []
    private var instances: [Instance] = []
    private var active: InstanceID?
    private var order: [InstanceID] = []
    private var instanceOrdinals: [InstanceID: Int] = [:]
    private var instanceNames: [InstanceID: String] = [:]
    private var assignments: [UUID: InstanceID] = [:]
    private var placements: [TaskbarPlacement] = []
    private var processPlacements: [InstanceID: TaskbarPlacement] = [:]
    private var buttonPlacements: [TaskbarButtonID: TaskbarPlacement] = [:]
    private var groupedPlacements: [TaskbarButtonID: Set<TaskbarPlacement>] = [:]
    private var groupingSettings = WMacSettings()
    private(set) var windowProjection: [InstanceID: [WindowReference]] = [:]
    private(set) var snapshot = TaskbarSnapshot(buttons: [], activeInstance: nil)
    var changed: ((TaskbarSnapshot) -> Void)?
    var discoveredLayout: (() -> Void)?

    var savedLayout: [TaskbarLayoutSlot] { placements.compactMap(\.persistent) }

    func restore(_ values: [ResolvedPin], layout: [TaskbarLayoutSlot]? = nil) {
        var ids = Set<UUID>(); var applications = Set<AppDefinition>()
        pins = values.filter { ids.insert($0.pin.id).inserted && applications.insert($0.pin.application).inserted }
        let pinIDs = Set(pins.map { $0.pin.id })
        var seen = Set<TaskbarLayoutSlot>()
        placements = (layout ?? pins.map { .pin($0.pin.id) }).filter { slot in
            guard seen.insert(slot).inserted else { return false }
            switch slot {
            case .pin(let id): return pinIDs.contains(id)
            case .application(let app, _): return app.url.isFileURL && !app.bundleID.isEmpty
            }
        }.map { .saved($0) }
        for pin in pins where !placements.contains(.saved(.pin(pin.pin.id))) {
            placements.append(.saved(.pin(pin.pin.id)))
        }
        processPlacements.removeAll()
        sortPinsByLayout()
        compose()
    }

    func apply(_ values: [Instance], active: InstanceID?) {
        var seen = Set<InstanceID>()
        instances = values.filter { seen.insert($0.id).inserted }
        windowProjection = windowProjection.filter { seen.contains($0.key) }
        instanceOrdinals = instanceOrdinals.filter { seen.contains($0.key) }
        instanceNames = instanceNames.filter { seen.contains($0.key) }
        var highest: [AppDefinition: Int] = [:]
        for instance in instances {
            if let app = instance.definition, let number = instanceOrdinals[instance.id] {
                highest[app] = max(highest[app] ?? 0, number)
            }
        }
        for instance in instances.sorted(by: Self.earlier) where instanceOrdinals[instance.id] == nil {
            if let app = instance.definition {
                let number = (highest[app] ?? 0) + 1
                instanceOrdinals[instance.id] = number
                highest[app] = number
            } else { instanceOrdinals[instance.id] = 1 }
        }
        self.active = active.flatMap { id in instances.contains(where: { $0.id == id }) ? id : nil }
        let live = Set(instances.map(\.id))
        order.removeAll { !live.contains($0) }
        let known = Set(order)
        order += instances.filter { !known.contains($0.id) }.sorted(by: Self.earlier).map(\.id)
        compose()
    }
    func configureGrouping(_ settings: WMacSettings) {
        guard groupingSettings.taskbarGrouping != settings.taskbarGrouping ||
            groupingSettings.appGroupingPreferences != settings.appGroupingPreferences else { return }
        groupingSettings = settings
        compose()
    }
    func setWindowProjection(_ value: [InstanceID: [WindowReference]]) {
        let ordered = Dictionary(uniqueKeysWithValues: value.map { instance, windows in
            let previous = windowProjection[instance] ?? []
            let ranks = Dictionary(uniqueKeysWithValues: previous.enumerated().map { ($0.element.identity, $0.offset) })
            let sorted = windows.enumerated().sorted {
                let left = ranks[$0.element.identity] ?? (previous.count + $0.offset)
                let right = ranks[$1.element.identity] ?? (previous.count + $1.offset)
                return left < right
            }.map(\.element)
            return (instance, sorted)
        })
        guard windowProjection != ordered else { return }
        windowProjection = ordered
        compose()
    }
    /// Used to persist the exact intended layout before publishing a pin addition.
    func layoutAddingPin(_ id: UUID, replacing button: TaskbarButtonID? = nil,
                         application: AppDefinition? = nil) -> [TaskbarPlacement] {
        var next = placements
        let newPlacement = TaskbarPlacement.saved(.pin(id))
        let existing = button.flatMap { buttonPlacements[$0] }
        let matching = application.flatMap { app in
            next.first { placement in
                if case .saved(.application(let definition, _)) = placement { return definition == app }
                return false
            }
        }
        if let old = existing ?? matching, let index = next.firstIndex(of: old) {
            next[index] = newPlacement
        } else {
            next.append(newPlacement)
        }
        return next
    }

    @discardableResult func add(_ pin: ResolvedPin, replacing button: TaskbarButtonID? = nil) -> Bool {
        guard !pins.contains(where: { $0.pin.application == pin.pin.application || $0.pin.id == pin.pin.id }) else { return false }
        let next = layoutAddingPin(pin.pin.id, replacing: button, application: pin.pin.application)
        pins.append(pin)
        placements = next
        // A formerly temporary process can now be represented by the new pin.
        if let button,
           let instance = snapshot.buttons.first(where: { $0.id == button })?.instance?.id ??
                processPlacements.first(where: { $0.value == buttonPlacements[button] })?.key {
            assignments[pin.pin.id] = instance
            processPlacements[instance] = nil
        }
        sortPinsByLayout()
        compose(preferActivePin: pin.pin.id)
        return true
    }

    func layoutRemovingPin(_ id: UUID) -> [TaskbarPlacement] {
        guard let pin = pins.first(where: { $0.pin.id == id }) else { return placements }
        let old = TaskbarPlacement.saved(.pin(id))
        let replacement = TaskbarPlacement.saved(.application(pin.pin.application, UUID()))
        return placements.map { $0 == old ? replacement : $0 }
    }

    func remove(_ id: UUID) {
        placements = layoutRemovingPin(id)
        pins.removeAll { $0.pin.id == id }
        compose()
    }

    /// Move a pin relative to the other pins, keeping intervening live buttons.
    func layoutMovingPin(_ id: UUID, to index: Int) -> [TaskbarPlacement] {
        let ids = pins.map { $0.pin.id }
        guard let old = ids.firstIndex(of: id) else { return placements }
        var reordered = ids
        let item = reordered.remove(at: old)
        reordered.insert(item, at: min(max(0, index), reordered.count))
        guard let targetIndex = reordered.firstIndex(of: id) else { return placements }
        var next = placements
        let moving = TaskbarPlacement.saved(.pin(id))
        next.removeAll { $0 == moving }
        if targetIndex + 1 < reordered.count,
           let destination = next.firstIndex(of: .saved(.pin(reordered[targetIndex + 1]))) {
            next.insert(moving, at: destination)
        } else if targetIndex > 0,
                  let destination = next.firstIndex(of: .saved(.pin(reordered[targetIndex - 1]))) {
            next.insert(moving, at: destination + 1)
        } else {
            next.insert(moving, at: 0)
        }
        return next
    }

    func move(_ id: UUID, to index: Int) { setLayout(layoutMovingPin(id, to: index)) }

    /// toIndex is a gap between visible buttons, before removing the source.
    /// Hidden application slots stay in their relative order.
    func layoutMovingButton(_ id: TaskbarButtonID, toVisibleIndex toIndex: Int) -> [TaskbarPlacement]? {
        guard let source = buttonPlacements[id],
              let oldVisible = snapshot.buttons.firstIndex(where: { $0.id == id }) else { return nil }
        var next = placements
        let moving = groupedPlacements[id] ?? [source]
        let movingSlots = next.filter { moving.contains($0) }
        guard !movingSlots.isEmpty else { return nil }
        next.removeAll { moving.contains($0) }
        let otherButtons = snapshot.buttons.filter { $0.id != id }
        var desired = min(max(0, toIndex), snapshot.buttons.count)
        if desired > oldVisible { desired -= 1 }
        desired = min(max(0, desired), otherButtons.count)
        if desired < otherButtons.count, let anchor = buttonPlacements[otherButtons[desired].id],
           moving.contains(anchor) { return placements }
        let following = otherButtons.dropFirst(desired).compactMap { buttonPlacements[$0.id] }
            .first { !moving.contains($0) }
        if let following, let destination = next.firstIndex(of: following) {
            next.insert(contentsOf: movingSlots, at: destination)
        } else if let preceding = otherButtons.prefix(desired).reversed().compactMap({ buttonPlacements[$0.id] })
                    .first(where: { !moving.contains($0) }), let destination = next.firstIndex(of: preceding) {
            let last = groupedPlacements[otherButtons.prefix(desired).last!.id] ?? [preceding]
            let after = next.lastIndex(where: { last.contains($0) }) ?? destination
            next.insert(contentsOf: movingSlots, at: after + 1)
        } else { next.insert(contentsOf: movingSlots, at: 0) }
        return next
    }

    func setLayout(_ value: [TaskbarPlacement]) {
        placements = value
        sortPinsByLayout()
        compose()
    }

    @discardableResult func relink(_ id: UUID, to replacement: ResolvedPin) -> Bool {
        guard let index = pins.firstIndex(where: { $0.pin.id == id }),
              !pins.contains(where: { $0.pin.id != id && $0.pin.application == replacement.pin.application }) else { return false }
        let pin = replacement.pin
        pins[index] = ResolvedPin(pin: Pin(id: id, application: pin.application, name: pin.name, bookmark: pin.bookmark),
                                  availability: replacement.availability, recoveryNote: replacement.recoveryNote)
        assignments[id] = nil; compose(); return true
    }
    func setSavedWindowPlacement(_ id: UUID, to placement: SavedWindowPlacement?) {
        guard let index = pins.firstIndex(where: { $0.pin.id == id }) else { return }
        let old = pins[index]
        pins[index] = ResolvedPin(pin: old.pin.withPlacement(placement),
                                  availability: old.availability, recoveryNote: old.recoveryNote)
        compose()
    }
    @discardableResult func renameInstance(_ id: InstanceID, to name: String?) -> Bool {
        guard instances.contains(where: { $0.id == id }) else { return false }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        instanceNames[id] = trimmed.flatMap { $0.isEmpty ? nil : $0 }
        compose()
        return true
    }
    func instanceName(_ id: InstanceID) -> String? { instanceNames[id] }
    func instance(for button: TaskbarButtonID) -> InstanceID? { snapshot.buttons.first { $0.id == button }?.instance?.id }
    private static func earlier(_ a: Instance, _ b: Instance) -> Bool {
        a.id.startDate == b.id.startDate ? a.id.pid < b.id.pid : a.id.startDate < b.id.startDate
    }

    private func sortPinsByLayout() {
        var ranks: [UUID: Int] = [:]
        for (index, placement) in placements.enumerated() {
            if case .saved(.pin(let id)) = placement { ranks[id] = index }
        }
        pins.sort { (ranks[$0.pin.id] ?? Int.max) < (ranks[$1.pin.id] ?? Int.max) }
    }

    private func compose(preferActivePin: UUID? = nil) {
        let oldSaved = savedLayout
        let byID = Dictionary(uniqueKeysWithValues: instances.map { ($0.id, $0) })
        let pinIDs = Set(pins.map { $0.pin.id })
        assignments = assignments.filter { pinIDs.contains($0.key) }
        var used = Set<InstanceID>()
        var buttons: [TaskbarButton] = []
        var buttonSlots: [TaskbarButtonID: TaskbarPlacement] = [:]
        func ordinal(_ instance: Instance) -> Int { instanceOrdinals[instance.id] ?? 1 }
        for resolved in pins {
            let pin = resolved.pin
            let matches = instances.filter { $0.definition == pin.application }.sorted(by: Self.earlier)
            let previous = assignments[pin.id].flatMap { byID[$0] }.flatMap { $0.definition == pin.application ? $0 : nil }
            let preferred = preferActivePin == pin.id ? matches.first(where: { $0.id == active }) : nil
            let instance = previous ?? preferred ?? matches.first
            assignments[pin.id] = instance?.id
            if let instance { used.insert(instance.id) }
            let button = TaskbarButton(id: .pin(pin.id), pinID: pin.id, application: pin.application,
                                       instance: instance, name: instance?.name ?? pin.name,
                                       ordinal: instance.map(ordinal), isActive: instance?.id == active && instance != nil,
                                       availability: resolved.availability, customName: instance.flatMap { instanceNames[$0.id] })
            buttons.append(button)
            let slot = TaskbarPlacement.saved(.pin(pin.id))
            buttonSlots[button.id] = slot
            if !placements.contains(slot) { placements.append(slot) }
        }
        let temporaryIDs = Set(order.filter { !used.contains($0) && byID[$0] != nil })
        processPlacements = processPlacements.filter { temporaryIDs.contains($0.key) }
        placements.removeAll { placement in
            if case .temporary(let instance) = placement { return !temporaryIDs.contains(instance) }
            return false
        }
        var taken = Set<TaskbarPlacement>(buttonSlots.values)
        // Keep exact live-process placements first, even when a process list is reordered.
        for id in order where temporaryIDs.contains(id) {
            guard let instance = byID[id], let slot = processPlacements[id] else { continue }
            let matches: Bool
            switch slot {
            case .saved(.application(let app, _)): matches = instance.definition == app
            case .temporary(let previousID): matches = instance.definition == nil && previousID == id
            default: matches = false
            }
            if !matches || !placements.contains(slot) || !taken.insert(slot).inserted { processPlacements[id] = nil }
        }
        for id in order where temporaryIDs.contains(id) {
            guard let instance = byID[id] else { continue }
            let slot: TaskbarPlacement
            if let existing = processPlacements[id] {
                slot = existing
            } else if let app = instance.definition {
                let available = placements.first { placement in
                    if case .saved(.application(let definition, _)) = placement {
                        return definition == app && !taken.contains(placement)
                    }
                    return false
                }
                slot = available ?? .saved(.application(app, UUID()))
            } else {
                slot = .temporary(id)
            }
            if !placements.contains(slot) { placements.append(slot) }
            processPlacements[id] = slot
            taken.insert(slot)
            let button = TaskbarButton(id: .instance(id), pinID: nil, application: instance.definition,
                                       instance: instance, name: instance.name, ordinal: ordinal(instance),
                                       isActive: id == active, availability: .available, customName: instanceNames[id])
            buttons.append(button); buttonSlots[button.id] = slot
        }
        let ranks = Dictionary(uniqueKeysWithValues: placements.enumerated().map { ($0.element, $0.offset) })
        buttons.sort { (ranks[buttonSlots[$0.id]!] ?? Int.max) < (ranks[buttonSlots[$1.id]!] ?? Int.max) }
        let canonical = buttons
        let groups = Dictionary(grouping: canonical.compactMap { button -> TaskbarButton? in
            guard let app = button.application, groupingSettings.grouping(for: app) == .byApplication else { return nil }
            return button
        }, by: { $0.application! })
        var projected: [TaskbarButton] = []
        var projectedSlots: [TaskbarButtonID: TaskbarPlacement] = [:]
        groupedPlacements = [:]
        for button in canonical {
            guard let slot = buttonSlots[button.id] else { continue }
            if let app = button.application, let group = groups[app] {
                let anchor = group.first(where: { $0.pinID != nil }) ?? group[0]
                guard button.id == anchor.id else { continue }
                let members = group.compactMap(\.instance)
                let single = members.count == 1 ? members[0] : nil
                let id: TaskbarButtonID = anchor.pinID.map(TaskbarButtonID.pin) ?? .application(app)
                let value = TaskbarButton(id: id, pinID: anchor.pinID, application: app,
                    instance: single, name: members.first?.name ?? anchor.name,
                    ordinal: single.flatMap { instanceOrdinals[$0.id] },
                    isActive: members.contains { $0.id == active }, availability: anchor.availability,
                    customName: single.flatMap { instanceNames[$0.id] }, grouping: .byApplication,
                    groupedMembers: members.map(\.id))
                projected.append(value); projectedSlots[id] = slot
                groupedPlacements[id] = Set(group.compactMap { buttonSlots[$0.id] })
            } else if let instance = button.instance, groupingSettings.grouping(for: button.application) == .byWindow,
                      let windows = windowProjection[instance.id], !windows.isEmpty {
                for window in windows {
                    let value = TaskbarButton(id: .window(window.identity), pinID: button.pinID,
                        application: button.application, instance: instance, name: button.name, ordinal: button.ordinal,
                        isActive: instance.id == active && window.isFocused, availability: button.availability,
                        customName: button.customName, grouping: .byWindow, window: window)
                    projected.append(value); projectedSlots[value.id] = slot
                }
            } else {
                projected.append(button); projectedSlots[button.id] = slot
            }
        }
        buttonPlacements = projectedSlots
        snapshot = TaskbarSnapshot(buttons: projected, activeInstance: active)
        changed?(snapshot)
        if savedLayout != oldSaved { discoveredLayout?() }
    }
}
