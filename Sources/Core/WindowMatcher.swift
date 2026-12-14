import CoreGraphics
import Foundation

// AX windows and graphical capture IDs live in different namespaces.
// A graphics ID is never an actionable identifier and is only accepted
// after a unique, process-scoped comparison against the entire AX set.
struct GraphicalWindow: Sendable {
    let id: CGWindowID
    let title: String
    let frame: CGRect
    var processID: pid_t? = nil
}

enum WindowMatchResult: Equatable, Sendable {
    case matched(CGWindowID)
    case unmatched
    case ambiguous
}

enum GraphicsMatchStatus: Equatable, Sendable {
    case confirmedGraphicsMatch(CGWindowID)
    case ambiguous
    case semanticOnly
    case unavailable
}

enum GraphicsMatchReason: String, Sendable {
    case uniqueTitleAndGeometry
    case uniqueTitlePrefixAndGeometry
    case uniqueGeometry
    case retainedAssociation
    case unavailableSource
    case incompleteInventory
    case invalidAXGeometry
    case missingAXTitle
    case noGraphicsWindows
    case titleMismatch
    case geometryMismatch
    case multipleGraphicsCandidates
    case sharedGraphicsCandidate
    case duplicateGraphicsID
}

struct GraphicsResolution: Sendable {
    let identity: WindowIdentity
    let observedRevision: UInt64
    let associationGeneration: UUID
    let status: GraphicsMatchStatus
    let reason: GraphicsMatchReason
    let candidateIDs: [CGWindowID]
}

enum WindowMatcher {
    // Stateless entry point retained for small callers and tests. The preview
    // service uses WindowMatchHistory so a confirmed public ID survives title
    // and geometry changes while that source remains present.
    static func resolve(_ windows: [WindowReference], to images: [GraphicalWindow],
                        sourcesAvailable: Bool = true) -> [UUID: GraphicsResolution] {
        guard let instance = windows.first?.instance else { return [:] }
        var history = WindowMatchHistory()
        return history.resolve(instance: instance, windows: windows, to: images,
                               inventoryComplete: true, sourcesAvailable: sourcesAvailable)
    }

    // Preserve the existing small public test surface.
    static func match(_ windows: [WindowReference], to images: [GraphicalWindow]) -> [UUID: WindowMatchResult] {
        resolve(windows, to: images).mapValues { resolution in
            switch resolution.status {
            case .confirmedGraphicsMatch(let id): .matched(id)
            case .ambiguous: .ambiguous
            case .semanticOnly, .unavailable: .unmatched
            }
        }
    }

    fileprivate static func valid(_ frame: CGRect) -> Bool {
        frame.minX.isFinite && frame.minY.isFinite &&
        frame.width.isFinite && frame.height.isFinite &&
        frame.width > 0 && frame.height > 0
    }

    fileprivate static func sameRawString(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.elementsEqual(rhs.utf16)
    }

    fileprivate static func rawPrefix(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf16), right = Array(rhs.utf16)
        guard !left.isEmpty, !right.isEmpty, left != right else { return false }
        return left.starts(with: right) || right.starts(with: left)
    }
}

// A confirmed association belongs to the AX identity and process lifetime,
// not to the current title or rectangle. It is forgotten only when a complete
// AX inventory removes that identity or a complete graphics inventory removes
// the public source ID. Incomplete/failed reads never prune prior evidence.
struct WindowMatchHistory {
    private var associations: [WindowIdentity: CGWindowID] = [:]

    mutating func reconcile(instance: InstanceID, windows: [WindowReference]) {
        let live = Set(windows.filter { $0.instance == instance }.map(\.identity))
        associations = associations.filter { $0.key.instance != instance || live.contains($0.key) }
    }

    mutating func resolve(instance: InstanceID, windows: [WindowReference], to images: [GraphicalWindow],
                          inventoryComplete: Bool, sourcesAvailable: Bool = true) -> [UUID: GraphicsResolution] {
        let generation = UUID()
        guard inventoryComplete, sourcesAvailable else {
            let reason: GraphicsMatchReason = inventoryComplete ? .unavailableSource : .incompleteInventory
            var unavailable: [UUID: GraphicsResolution] = [:]
            for window in windows {
                unavailable[window.id] = resolution(window, generation: generation, status: .unavailable,
                                                    reason: reason, candidates: [])
            }
            return unavailable
        }

        let scopedWindows = windows.filter { $0.instance == instance }
        let scopedImages = images.filter { $0.processID == nil || $0.processID == instance.pid }
        let groupedImages = Dictionary(grouping: scopedImages, by: \.id)
        let duplicateIDs = Set(groupedImages.compactMap { $0.value.count > 1 ? $0.key : nil })
        let usableImages = scopedImages.filter { !duplicateIDs.contains($0.id) && WindowMatcher.valid($0.frame) }
        let imageByID = Dictionary(uniqueKeysWithValues: usableImages.map { ($0.id, $0) })

        // This is a complete pair of snapshots. Drop only evidence contradicted
        // by either inventory; preserve it across partial or failed reads above.
        let liveIdentities = Set(scopedWindows.map(\.identity))
        let liveGraphics = Set(imageByID.keys)
        associations = associations.filter {
            $0.key.instance != instance || (liveIdentities.contains($0.key) && liveGraphics.contains($0.value))
        }

        let uniqueWindows = Dictionary(grouping: scopedWindows, by: \.identity).compactMap { _, values in
            values.first
        }
        let identitiesBySavedID = Dictionary(grouping: uniqueWindows.compactMap { window -> (WindowIdentity, CGWindowID)? in
            guard let id = associations[window.identity], imageByID[id] != nil else { return nil }
            return (window.identity, id)
        }, by: { $0.1 })

        var matched: [WindowIdentity: (CGWindowID, GraphicsMatchReason)] = [:]
        var blockedIDs = Set<CGWindowID>()
        var retainedConflicts = Set<WindowIdentity>()
        for (id, owners) in identitiesBySavedID {
            blockedIDs.insert(id)
            guard owners.count == 1, let owner = owners.first else {
                retainedConflicts.formUnion(owners.map { $0.0 })
                continue
            }
            matched[owner.0] = (id, .retainedAssociation)
        }

        let availableWindows = uniqueWindows.filter { !matched.keys.contains($0.identity) }
        let availableImages = usableImages.filter { !blockedIDs.contains($0.id) }
        var candidates: [WindowIdentity: [CGWindowID]] = [:]
        var candidateReasons: [WindowIdentity: GraphicsMatchReason] = [:]

        for window in availableWindows {
            guard let frame = window.frame, WindowMatcher.valid(frame) else {
                candidates[window.identity] = []
                continue
            }
            let sameFrame = availableImages.filter { $0.frame == frame }
            let exact = sameFrame.filter {
                !$0.title.isEmpty && !window.title.isEmpty && WindowMatcher.sameRawString($0.title, window.title)
            }
            let prefix = sameFrame.filter { WindowMatcher.rawPrefix($0.title, window.title) }
            if !exact.isEmpty {
                candidates[window.identity] = exact.map(\.id)
                candidateReasons[window.identity] = .uniqueTitleAndGeometry
            } else if !prefix.isEmpty {
                candidates[window.identity] = prefix.map(\.id)
                candidateReasons[window.identity] = .uniqueTitlePrefixAndGeometry
            } else {
                // Title may be absent, truncated in the middle, or temporarily
                // stale. Geometry can stand alone only when unique on both sides.
                candidates[window.identity] = sameFrame.map(\.id)
                candidateReasons[window.identity] = .uniqueGeometry
            }
        }

        for window in availableWindows {
            let choices = candidates[window.identity] ?? []
            guard choices.count == 1, let id = choices.first else { continue }
            let claimants = candidates.filter { $0.key != window.identity && $0.value.contains(id) }
            guard claimants.isEmpty else { continue }
            matched[window.identity] = (id, candidateReasons[window.identity] ?? .uniqueGeometry)
            associations[window.identity] = id
        }

        var result: [UUID: GraphicsResolution] = [:]
        for window in windows {
            guard window.instance == instance else {
                result[window.id] = resolution(window, generation: generation, status: .semanticOnly,
                                               reason: .noGraphicsWindows, candidates: [])
                continue
            }
            if let (id, reason) = matched[window.identity] {
                result[window.id] = resolution(window, generation: generation,
                                               status: .confirmedGraphicsMatch(id), reason: reason,
                                               candidates: [id])
                continue
            }
            let choices = candidates[window.identity] ?? []
            let duplicateCandidate = duplicateIDs.contains { duplicateID in
                groupedImages[duplicateID, default: []].contains { $0.frame == window.frame }
            }
            let status: GraphicsMatchStatus
            let reason: GraphicsMatchReason
            if retainedConflicts.contains(window.identity) {
                status = .ambiguous; reason = .sharedGraphicsCandidate
            } else if window.frame.map(WindowMatcher.valid) != true {
                status = .semanticOnly; reason = .invalidAXGeometry
            } else if scopedImages.isEmpty {
                status = .semanticOnly; reason = .noGraphicsWindows
            } else if duplicateCandidate {
                status = .ambiguous; reason = .duplicateGraphicsID
            } else if choices.count > 1 {
                status = .ambiguous; reason = .multipleGraphicsCandidates
            } else if let id = choices.first,
                      candidates.contains(where: { $0.key != window.identity && $0.value.contains(id) }) {
                status = .ambiguous; reason = .sharedGraphicsCandidate
            } else if choices.isEmpty {
                status = .semanticOnly
                if window.title.isEmpty { reason = .missingAXTitle }
                else if scopedImages.contains(where: { WindowMatcher.sameRawString($0.title, window.title) || WindowMatcher.rawPrefix($0.title, window.title) }) {
                    reason = .geometryMismatch
                } else { reason = .titleMismatch }
            } else {
                status = .semanticOnly; reason = .geometryMismatch
            }
            result[window.id] = resolution(window, generation: generation, status: status,
                                           reason: reason, candidates: choices)
        }
        return result
    }

    private func resolution(_ window: WindowReference, generation: UUID, status: GraphicsMatchStatus,
                            reason: GraphicsMatchReason, candidates: [CGWindowID]) -> GraphicsResolution {
        GraphicsResolution(identity: window.identity, observedRevision: window.stateRevision,
                           associationGeneration: generation, status: status,
                           reason: reason, candidateIDs: candidates)
    }
}


// One stored image per semantic window. The capture key is only a freshness
// proof; a different revision never changes the ownership of a historical frame.
struct WindowThumbnailCache<Frame, CaptureKey: Equatable> {
    struct Entry {
        let frame: Frame
        let key: CaptureKey
        let date: Date
        let bytes: Int
    }
    private var entries: [WindowIdentity: Entry] = [:]
    let byteLimit: Int
    init(byteLimit: Int) { self.byteLimit = byteLimit }
    var bytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
    func last(_ identity: WindowIdentity) -> Entry? { entries[identity] }
    func fresh(_ identity: WindowIdentity, key: CaptureKey, now: Date = Date()) -> Entry? {
        guard let entry = entries[identity], entry.key == key,
              now.timeIntervalSince(entry.date) < 10 else { return nil }
        return entry
    }
    mutating func store(_ frame: Frame, identity: WindowIdentity, key: CaptureKey, date: Date = Date(), bytes: Int) {
        guard bytes > 0, bytes <= byteLimit else { return }
        entries[identity] = Entry(frame: frame, key: key, date: date, bytes: bytes)
        var remaining = self.bytes
        for (id, entry) in entries.sorted(by: { $0.value.date < $1.value.date }) where remaining > byteLimit {
            entries.removeValue(forKey: id)
            remaining -= entry.bytes
        }
    }
    mutating func purge(live: Set<InstanceID>) {
        entries = entries.filter { live.contains($0.key.instance) }
    }
    // Only call with a complete AX inventory, never a partial or failed read.
    mutating func reconcile(instance: InstanceID, windows: Set<WindowIdentity>) {
        entries = entries.filter { $0.key.instance != instance || windows.contains($0.key) }
    }
    mutating func clear() { entries.removeAll() }
}
