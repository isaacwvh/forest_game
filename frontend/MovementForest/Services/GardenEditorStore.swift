import Foundation
import Combine

struct GardenCandidate: Equatable {
    let plant: APIOwnedPlant
    let kind: GardenEditKind
    var x: Decimal
    var y: Decimal
    var rotation: Decimal
    var validity: PlacementValidity = .unavailable
}

enum GardenSaveState: Equatable {
    case ready, loading, saving, unknown, authenticationRequired, blocked
    var busy: Bool { self == .loading || self == .saving }
}

@MainActor
final class GardenEditorStore: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var profile: APIProfile
    let effects: GardenEffectsCoordinator
    func applyProfile(_ value: APIProfile) {
        guard value.userId == profile.userId, value.gameTimezone == profile.gameTimezone else { return }
        profile = value
    }
    private(set) var service: any GardenServing
    private let assets: any AssetCatalogProviding
    private let journal: any PendingEditPersisting
    private let cache: AccountDiskStore?
    @Published private(set) var confirmedAt: Date?
    @Published private(set) var showingCached = false
    @Published private(set) var activityBusy = false
    @Published private(set) var preparingMembership = false
    @Published var activityBlocked = false
    var prepareMembershipChange: (() async -> Bool)?
    var reconcileActivity: (() async -> Void)?
    @Published private(set) var catalogue: APICatalogue? { didSet { invalidateEditorRendering() } }
    @Published private(set) var confirmed: APIGarden? { didSet { invalidateEditorRendering() } }
    @Published private(set) var rendered: GardenSnapshot? { didSet { invalidateEditorRendering() } }
    @Published private(set) var inventory: [APIOwnedPlant] = []
    @Published private(set) var itemInventory: [APIOwnedItem] = []
    @Published private(set) var itemCapacity: APIItemCapacity?
    @Published private(set) var itemCursor: UUID?
    @Published private(set) var itemCandidate: ItemCandidate?
    @Published private(set) var capacity: APIInventoryCapacity?
    private var levelPlantLimit: Int?
    func applyLevelPlantLimit(_ limit: Int) {
        let confirmed = max(limit, capacity?.plantLimit ?? limit)
        guard confirmed > (levelPlantLimit ?? 0) else { return }
        levelPlantLimit = confirmed; capacity = capacity?.applyingPlantLimit(confirmed)
    }
    private func acceptCapacity(_ incoming: APIInventoryCapacity?) {
        if let known = levelPlantLimit, let incoming = incoming {
            levelPlantLimit = max(known, incoming.plantLimit)
        }
        capacity = incoming?.applyingPlantLimit(levelPlantLimit)
    }
    @Published private(set) var nextCursor: UUID?
    @Published private(set) var candidate: GardenCandidate?
    @Published private(set) var pending: PendingGardenEdit?
    @Published private(set) var state: GardenSaveState = .loading
    @Published private(set) var feedback: GardenFeedback?
    var message: String? { feedback?.text }
    var gardenMessage: String? { feedback?.visibleInGarden == true ? message : nil }
    private func report(_ text: String, kind: GardenFeedback.Kind = .failure, source: GardenFeedback.Source = .gardenEdit) {
        feedback = GardenFeedback(text: text, kind: kind, source: source)
    }
    @Published private(set) var inventoryLoading = false
    @Published private(set) var recoveryLocked = false
    @Published var selectedID: UUID?
    @Published var editing = false {
        didSet {
            if editing != oldValue { invalidateEditorRendering() }
            if editing && !oldValue { beginDraft() }
        }
    }
    @Published private(set) var draft: GardenDraftSession? { didSet { invalidateEditorRendering() } }
    @Published private(set) var draftConflict = false
    @Published private(set) var replacementID: UUID?
    @Published private(set) var draftPersistenceIssue: String?
    @Published var adultPreview = false
    private var needsRefresh = true
    @Published private var refreshInFlight = false
    private var inventoryGeneration = UUID()
    private var started = false
    private var supportsSnapshots = false
    private var supportsStrategyDigest = false
    private var inventoryStateVersion: Int64?
    private var lastReadIssue: UUID?
    private var editGeneration = UUID()
    private var strategyCache: [String: GardenStrategyEvaluation] = [:]
    private var unavailableStrategies = Set<String>()
    private var editorRenderingValid = false
    private var editorRenderingCache: GardenSnapshot?
    private(set) var editorRenderBuildCount = 0
    private func invalidateEditorRendering() { editorRenderingValid = false; editorRenderingCache = nil }
    var diagnosticScope: String { DiagnosticHistory.scope(server: service.serverID, user: profile.userId) }
    var canReadInventory: Bool {
        isActive && confirmed != nil && catalogue != nil && !refreshInFlight && pending == nil && !needsRefresh
    }
    var inventoryPrefetchCursor: UUID? {
        // Garden snapshots include 30 stored copies. Fill a standard page when a plant grid opens.
        guard canReadInventory, inventory.count < APIInventory.pageSize else { return nil }
        return nextCursor
    }
    func canSellFromStorage(_ id: UUID) -> Bool {
        guard editing, canReadInventory, canEdit, !showingCached, !connectionBusy,
              editCandidateID == nil, replacementID == nil, let garden = confirmed else { return false }
        // A copy moved to Storage in an unsaved draft is still placed on the server.
        return !garden.plants.contains { $0.id == id } && !(garden.items ?? []).contains { $0.id == id }
    }
    private(set) var isActive = true

    func deactivate() {
        effects.cancel()
        isActive = false; inventoryGeneration = UUID(); endEditing(); selectedID = nil
        prepareMembershipChange = nil; reconcileActivity = nil
        state = .blocked
    }

    init(profile: APIProfile, service: any GardenServing, assets: any AssetCatalogProviding,
         journal: any PendingEditPersisting = PendingGardenEditStore(), cache: AccountDiskStore? = nil,
         effectHistory: AccountDiskStore? = AccountDiskStore()) {
        self.profile = profile; self.service = service; self.assets = assets; self.journal = journal
        self.cache = cache
        effects = GardenEffectsCoordinator(server: service.serverID, user: profile.userId, disk: effectHistory)
    }

    var canStartEditing: Bool {
        isActive && confirmed != nil && catalogue != nil && !state.busy && pending == nil &&
        !recoveryLocked && state != .authenticationRequired
    }
    var canEdit: Bool {
        let cachedExperiment = editing && draft != nil && confirmed != nil && catalogue != nil &&
            !refreshInFlight && pending == nil && !recoveryLocked && !state.busy && state != .authenticationRequired
        return (readyForMutation || cachedExperiment) && !activityBusy && !preparingMembership && !activityBlocked && !draftConflict
    }
    var canPresentVisitors: Bool {
        isActive && !editing && !showingCached && !recoveryLocked && pending == nil && confirmed != nil &&
            (state == .ready || state == .loading)
    }
    private var readyForMutation: Bool {
        isActive && state == .ready && pending == nil && !needsRefresh && !recoveryLocked && confirmed != nil && catalogue != nil
    }
    var connectionBusy: Bool { state.busy || activityBusy || preparingMembership }
    var selectedPlanted: APIOwnedPlant? { editorGarden?.plants.first { $0.id == selectedID } }
    var selected: APIOwnedPlant? { selectedID.flatMap { ownedCopy($0) } }
    var pendingRequestID: String? {
        guard let pending = pending else { return nil }
        return (try? pending.request)?.requestId.uuidString
    }
    func render(_ plant: APIOwnedPlant) -> GardenPlant? {
        catalogue.map { plant.rendered(catalogue: $0, assets: assets) }
    }

    func start(refreshRemote: Bool = true, snapshot: APIGardenSnapshot? = nil) async {
        started = true
        restoreCached()
        restoreDraft()
        do {
            pending = try journal.load(server: service.serverID, user: profile.userId)
        } catch {
            recoveryLocked = true
            state = .blocked; report("The saved edit could not be read. Editing is paused to protect that operation.", kind: .locked)
            return
        }
        if !refreshRemote {
            state = pending == nil ? .blocked : .unknown
            return
        }
        if pending != nil { await retryPending() }
        else if let snapshot = snapshot {
            do { try acceptSnapshot(snapshot) }
            catch {
                state = .blocked; needsRefresh = true
                report(PlayerMessage.failure(error, fallback: "Your garden couldn’t load. Refresh to try again."), source: .gardenRead)
            }
        } else { await refresh() }
    }

    func restoreCached() {
        defer { if state == .loading { state = .blocked } }
        guard confirmed == nil, let cache = cache else { return }
        do {
            guard let value = try cache.load(ConfirmedGardenCache.self, kind: "garden", server: service.serverID, user: profile.userId),
                  value.serverID == service.serverID, value.profile.userId == profile.userId else { return }
            let snapshot = try value.garden.rendered(catalogue: value.catalogue, assets: assets)
            catalogue = value.catalogue; confirmed = value.garden; rendered = snapshot
            inventory = filtered(value.inventory, garden: value.garden); nextCursor = value.nextCursor
            itemInventory = value.itemInventory ?? []; itemCapacity = value.itemCapacity; itemCursor = value.itemCursor
            confirmedAt = value.confirmedAt; showingCached = true
        } catch {
            report("The cached garden could not be read. Reconnect to refresh it.", source: .gardenRead)
            lastReadIssue = feedback?.id
        }
    }

    private func persistConfirmed() throws {
        guard let cache = cache, let catalogue = catalogue, let confirmed = confirmed else { return }
        try cache.save(ConfirmedGardenCache(serverID: service.serverID, profile: profile,
                                           confirmedAt: confirmedAt ?? Date(), catalogue: catalogue,
                                           garden: confirmed, inventory: inventory, nextCursor: nextCursor,
                                           itemInventory: itemInventory, itemCapacity: itemCapacity, itemCursor: itemCursor),
                       kind: "garden", server: service.serverID, user: profile.userId)
    }

    /// All editor and activity receipts meet here. Historical receipts can never
    /// replace newer confirmed state, even when they arrive after a relaunch.
    func applyConfirmed(_ garden: APIGarden, at date: Date = Date(), updatedPlants: [APIOwnedPlant] = [],
                        activityRequestID: UUID? = nil, reconcileDraft: Bool = true,
                        confirmedCapacity: APIInventoryCapacity? = nil) throws {
        guard isActive else { throw CancellationError() }
        guard let catalogue = catalogue, garden.catalogVersion == catalogue.catalogVersion else { return }
        if let current = confirmed {
            guard current.gardenId == garden.gardenId else { throw ForestError.invalidData("Unexpected garden identity.") }
            guard garden.stateVersion >= current.stateVersion, garden.layoutVersion >= current.layoutVersion else { return }
        }
        let snapshot = try garden.rendered(catalogue: catalogue, assets: assets)
        if let requestID = activityRequestID { effects.recordActivity(requestID: requestID, before: confirmed, after: garden) }
        confirmed = garden; rendered = snapshot
        if reconcileDraft { updateDraftFacts(garden, plants: updatedPlants) }
        if let confirmedCapacity = confirmedCapacity { acceptCapacity(confirmedCapacity) }
        else if let old = capacity {
            capacity = APIInventoryCapacity(ownedPlants: old.ownedPlants, plantedPlants: garden.plants.count,
                storedPlants: max(0, old.ownedPlants - garden.plants.count), plantLimit: old.plantLimit,
                plantedLimit: old.plantedLimit, unopenedPacks: old.unopenedPacks, packLimit: old.packLimit)
        }
        inventory = filtered(inventory.filter { old in !updatedPlants.contains(where: { $0.id == old.id }) } + updatedPlants, garden: garden)
        itemInventory.removeAll { item in (garden.items ?? []).contains { $0.id == item.id } }
        confirmedAt = date; showingCached = false
        if selectedPlanted == nil && selectedItem == nil && (!editing || candidate == nil) { selectedID = nil }
        try persistConfirmed()
    }

    func applyActivityReceipt(_ garden: APIGarden, at date: Date, requestID: UUID?, inventoryBase: Int64?) throws -> Bool {
        let canReuseInventory = inventoryBase.map {
            $0 == inventoryStateVersion && $0 == confirmed?.stateVersion
        } == true && state == .ready && !showingCached && !needsRefresh &&
            garden.layoutVersion == confirmed?.layoutVersion && garden.catalogVersion == catalogue?.catalogVersion
        try applyConfirmed(garden, at: date, activityRequestID: requestID)
        guard canReuseInventory, confirmed?.stateVersion == garden.stateVersion else { return false }
        inventoryStateVersion = garden.stateVersion
        return true
    }

    func applyInventoryReceipt(_ receipt: APICollectionReceipt) async {
        guard isActive else { return }
        if receipt.saleId != nil {
            if let id = receipt.plantId { inventory.removeAll { $0.id == id } }
            if let id = receipt.ownedItemId { itemInventory.removeAll { $0.id == id } }
            if var value = draft {
                value.removeSoldCopy(plantID: receipt.plantId, itemID: receipt.ownedItemId)
                draft = value
                strategyCache = [:]; unavailableStrategies = []
                if selectedID == receipt.plantId || selectedID == receipt.ownedItemId { selectedID = nil }
                if let id = editCandidateID, id == receipt.plantId || id == receipt.ownedItemId { cancelCandidate() }
                persistDraft()
            }
            await refresh()
            return
        }
        if let version = receipt.gardenStateVersion, let known = inventoryStateVersion,
           version <= known { return } // Current inventory already includes any surviving copy.
        guard readyForMutation, !refreshInFlight, !activityBusy, var garden = confirmed,
              let base = receipt.inventoryBaseStateVersion, base == inventoryStateVersion,
              base == garden.stateVersion, base < Int64.max, receipt.gardenStateVersion == base + 1 else {
            await refresh(); return
        }

        if let plant = receipt.plant, receipt.openingId != nil, plant.placement == nil,
           nextCursor == nil, let updatedCapacity = receipt.capacity {
            var plants = inventory.filter { $0.id != plant.id }
            plants.append(plant)
            plants.sort { $0.id.uuidString < $1.id.uuidString }
            inventory = plants
            acceptCapacity(updatedCapacity)
            garden.stateVersion = base + 1
            garden.freshness = nil
            confirmed = garden
            updateDraftFacts(garden, plants: [plant])
        } else if receipt.purchaseId != nil, let rows = receipt.ownedItems, !rows.isEmpty,
                  let updatedCapacity = receipt.itemCapacity, itemCursor == nil,
                  Set(rows.map(\.id)) == Set(receipt.ownedItemIds ?? []),
                  rows.count == Set(rows.map(\.id)).count, rows.allSatisfy({ $0.placement == nil }) {
            let ids = Set(rows.map(\.id))
            itemInventory = (itemInventory.filter { !ids.contains($0.id) } + rows)
                .sorted { $0.id.uuidString < $1.id.uuidString }
            itemCapacity = updatedCapacity
            garden.stateVersion = base + 1
            garden.freshness = nil
            confirmed = garden
            updateDraftFacts(garden, items: rows)
        } else {
            await refresh(); return
        }
        inventoryStateVersion = garden.stateVersion
        confirmedAt = Date()
        do { try persistConfirmed() }
        catch { report("The current inventory couldn't be cached on this device.", source: .inventory) }
    }

    func beginActivityOperation() -> Bool {
        guard isActive, !activityBusy, !state.busy, pending == nil, !refreshInFlight, !recoveryLocked else { return false }
        activityBusy = true; cancelCandidate(invalidateSubmission: !preparingMembership)
        return true
    }
    func endActivityOperation() { activityBusy = false }

    func reconcile() async {
        if let reconcileActivity = reconcileActivity { await reconcileActivity() }
        else if pending != nil { await retryPending() }
        else { await refresh() }
    }

    func replaceService(_ replacement: any GardenServing) async {
        guard service.serverID == replacement.serverID, !state.busy else { return }
        service = replacement
        if !started { await start(); return }
        if pending != nil { await retryPending() } else { await refresh() }
    }

    var activityGardenBase: String? {
        guard readyForMutation, !showingCached, inventoryStateVersion == confirmed?.stateVersion else { return nil }
        return confirmed?.freshness
    }

    func applyActivityDelta(_ delta: APIActivityGardenDelta, at date: Date, requestID: UUID?) throws -> Bool {
        guard let baseline = confirmed, activityGardenBase == delta.baseFreshness,
              baseline.gardenId == delta.garden.gardenId, baseline.catalogVersion == delta.garden.catalogVersion,
              baseline.layoutVersion == delta.garden.layoutVersion, baseline.stateVersion <= delta.garden.stateVersion,
              delta.garden.freshness != nil else { return false }
        let changes = delta.garden.plants
        guard Set(changes.map(\.id)).count == changes.count else { return false }
        let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
        guard Set(byID.keys).isSubset(of: Set(baseline.plants.map(\.id))) else { return false }
        var updatedGarden = delta.garden
        updatedGarden.plants = baseline.plants.map { byID[$0.id] ?? $0 }
        updatedGarden.items = baseline.items
        guard try applyActivityReceipt(updatedGarden, at: date, requestID: requestID,
                                       inventoryBase: baseline.stateVersion) else { return false }
        acceptCapacity(delta.capacity)
        return true
    }

    func refresh(allowUnchanged: Bool = false) async {
        guard isActive, pending == nil, !refreshInFlight, !recoveryLocked else { return }
        let current = allowUnchanged ? activityGardenBase : nil
        refreshInFlight = true
        let previousState = state, previousNeedsRefresh = needsRefresh
        state = .loading; candidate = nil; itemCandidate = nil; needsRefresh = true
        inventoryGeneration = UUID()
        defer { refreshInFlight = false }
        // A swipe control can cancel its caller while the read is still useful.
        // Finish independently, retaining the existing account and version guards.
        let work = Task { @MainActor in
            await readCurrent(previousState: previousState, previousNeedsRefresh: previousNeedsRefresh, ifCurrent: current)
        }
        await work.value
    }

    private func readCurrent(previousState: GardenSaveState, previousNeedsRefresh: Bool, ifCurrent: String?) async {
        guard isActive, pending == nil, !recoveryLocked else { return }
        do {
            if let response = try await service.snapshot(catalogVersion: catalogue?.catalogVersion, ifCurrent: ifCurrent) {
                guard isActive else { return }
                switch response {
                case .unchanged:
                    guard let ifCurrent, confirmed?.freshness == ifCurrent else {
                        throw ForestError.invalidData("The garden changed while loading. Refresh to try again.")
                    }
                    needsRefresh = false; state = .ready
                    if feedback?.id == lastReadIssue { feedback = nil }
                    lastReadIssue = nil
                case .snapshot(let snapshot):
                    try acceptSnapshot(snapshot)
                }
                return
            }
            supportsSnapshots = false
            supportsStrategyDigest = false
            supportsSnapshots = false
            // Individual reads are coherent, but not an atomic bootstrap. Bound retries
            // if another client keeps changing the layout/catalogue during this read.
            for _ in 0..<3 {
                let catalog = try await service.catalogue()
                let before = try await service.garden()
                let page = try await service.inventory(after: nil)
                let itemPage = try await service.items(after: nil)
                let after = try await service.garden()
                guard isActive else { return }
                guard before.stateVersion == after.stateVersion, before.layoutVersion == after.layoutVersion, before.catalogVersion == after.catalogVersion,
                      catalog.catalogVersion == after.catalogVersion else { continue }
                if let current = confirmed {
                    guard after.gardenId == current.gardenId, after.stateVersion >= current.stateVersion,
                          after.layoutVersion >= current.layoutVersion else { continue }
                }
                let snapshot = try after.rendered(catalogue: catalog, assets: assets)
                _ = try PlacementGeometry.units(after.width)
                _ = try PlacementGeometry.units(after.depth)
                catalogue = catalog; confirmed = after; rendered = snapshot
                inventory = filtered(page.plants, garden: after); nextCursor = page.nextCursor
                itemInventory = itemPage.items.filter { $0.placement == nil }
                itemCapacity = itemPage.capacity; itemCursor = itemPage.nextCursor
                acceptCapacity(page.capacity)
                if draft == nil { restoreDraft() }
                updateDraftFacts(after, plants: page.plants, items: itemPage.items)
                confirmedAt = Date(); showingCached = false
                try persistConfirmed()
                needsRefresh = false; state = .ready
                if feedback?.id == lastReadIssue { feedback = nil }
                lastReadIssue = nil
                if selectedPlanted == nil && selectedItem == nil { selectedID = nil }
                return
            }
            throw ForestError.invalidData("Your garden changed while loading. Refresh to try again.")
        } catch {
            guard isActive else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                state = previousState == .loading ? .blocked : previousState
                needsRefresh = previousNeedsRefresh
                return
            }
            showingCached = confirmed != nil
            state = (error as? APIError)?.status == 401 ? .authenticationRequired : .blocked
            PlayerMessage.recordFailure("Garden", error, scope: diagnosticScope)
            report(PlayerMessage.failure(error, fallback: "Your garden couldn’t refresh. Try again when connected."), source: .gardenRead)
            lastReadIssue = feedback?.id
        }
    }

    private func acceptSnapshot(_ value: APIGardenSnapshot, reconcileDraft: Bool = true) throws {
        guard isActive else { throw CancellationError() }
        guard value.profile.userId == profile.userId,
              let catalog = value.catalogue ?? catalogue,
              catalog.catalogVersion == value.garden.catalogVersion else {
            throw ForestError.invalidData("The garden snapshot could not be verified.")
        }
        let after = value.garden
        if let current = confirmed {
            guard after.gardenId == current.gardenId, after.stateVersion >= current.stateVersion,
                  after.layoutVersion >= current.layoutVersion else {
                throw ForestError.invalidData("The garden snapshot is older than your confirmed garden.")
            }
        }
        let snapshot = try after.rendered(catalogue: catalog, assets: assets)
        _ = try PlacementGeometry.units(after.width)
        _ = try PlacementGeometry.units(after.depth)
        catalogue = catalog; confirmed = after; rendered = snapshot
        supportsSnapshots = true
        if reconcileDraft { supportsStrategyDigest = value.supportsStrategyDigest == true }
        inventoryStateVersion = after.stateVersion
        inventory = filtered(value.inventory.plants, garden: after); nextCursor = value.inventory.nextCursor
        itemInventory = value.itemInventory.items.filter { $0.placement == nil }
        itemCapacity = value.itemInventory.capacity; itemCursor = value.itemInventory.nextCursor
        acceptCapacity(value.inventory.capacity)
        if reconcileDraft {
            if draft == nil { restoreDraft() }
            updateDraftFacts(after, plants: value.inventory.plants, items: value.itemInventory.items)
        }
        confirmedAt = Date(); showingCached = false
        try persistConfirmed()
        needsRefresh = false; state = .ready
        if feedback?.id == lastReadIssue { feedback = nil }
        lastReadIssue = nil
        if selectedPlanted == nil && selectedItem == nil { selectedID = nil }
    }

    private func filtered(_ plants: [APIOwnedPlant], garden: APIGarden) -> [APIOwnedPlant] {
        let placed = Set(garden.plants.map(\.id))
        var seen = Set<UUID>()
        return plants.filter { $0.placement == nil && !placed.contains($0.id) && seen.insert($0.id).inserted }
    }

    func loadMore() async {
        guard canReadInventory, !inventoryLoading, let cursor = nextCursor else { return }
        inventoryLoading = true
        let generation = inventoryGeneration
        defer { inventoryLoading = false }
        do {
            let page = try await service.inventory(after: cursor)
            guard isActive, generation == inventoryGeneration, let garden = confirmed else { return }
            inventory = filtered(inventory + page.plants, garden: garden)
            updateDraftFacts(garden, plants: page.plants)
            nextCursor = page.nextCursor == cursor ? nil : page.nextCursor
            try persistConfirmed()
        } catch {
            guard isActive, generation == inventoryGeneration else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            PlayerMessage.recordFailure("Inventory", error, scope: diagnosticScope)
            report("Stored plants couldn’t load. Try Load more again when connected.", source: .inventory)
        }
    }

    func begin(_ plant: APIOwnedPlant, kind: GardenEditKind) {
        guard canEdit, let current = ownedCopy(plant.id),
              (kind == .plant ? current.placement == nil : current.placement != nil),
              let garden = editorGarden, let catalogue = catalogue else { return }
        let plant = current
        cancelCandidate()
        selectedID = plant.id; feedback = nil; adultPreview = false
        if kind != .rotate {
            do { _ = try catalogue.radius(for: plant) }
            catch {
                PlayerMessage.recordFailure("Placement", error, scope: diagnosticScope)
                report("This plant’s placement information is unavailable. Refresh your garden."); return
            }
        }
        let x = plant.placement?.x ?? garden.width / 2
        let y = plant.placement?.y ?? garden.depth / 2
        candidate = GardenCandidate(plant: plant, kind: kind, x: x, y: y,
                                    rotation: plant.placement?.rotationDegrees ?? 0)
        validateCandidate()
    }

    func updatePosition(x: Double, y: Double) {
        if itemCandidate != nil { updateItemPosition(x: x, y: y); return }
        guard canEdit, var candidate = candidate,
              let canonicalX = PlacementGeometry.canonical(x), let canonicalY = PlacementGeometry.canonical(y) else {
            invalidateCandidate(); return
        }
        candidate.x = canonicalX; candidate.y = canonicalY
        self.candidate = candidate; validateCandidate()
    }
    func updateRotation(_ angle: Double) {
        if var value = itemCandidate, canEdit, let rotation = PlacementGeometry.rotation(angle) {
            value.rotation = rotation; itemCandidate = value; validateItemCandidate(); return
        }
        guard canEdit, let angle = PlacementGeometry.rotation(angle), var candidate = candidate else { return }
        candidate.rotation = angle; self.candidate = candidate; validateCandidate()
    }
    func invalidateCandidate() {
        if var value = itemCandidate { value.validity = .outOfBounds; itemCandidate = value; return }
        guard var candidate = candidate else { return }
        candidate.validity = .outOfBounds; self.candidate = candidate
    }
    func ownedCopy(_ id: UUID) -> APIOwnedPlant? {
        if editing, let draft = draft, var plant = draft.plants.first(where: { $0.id == id }) {
            plant.placement = draft.layout.plants[id]; return plant
        }
        return confirmed?.plants.first { $0.id == id } ?? inventory.first { $0.id == id }
    }
    func cancelCandidate(invalidateSubmission: Bool = true) {
        if invalidateSubmission { editGeneration = UUID() }
        candidate = nil; itemCandidate = nil; adultPreview = false; replacementID = nil
    }
    func endEditing() {
        cancelCandidate(); editing = false
        if !((confirmed?.plants ?? []).contains { $0.id == selectedID }) { selectedID = nil }
    }

    private func validateCandidate() {
        guard var candidate = candidate, let garden = editorGarden, let catalogue = catalogue else { return }
        if candidate.kind == .rotate { candidate.validity = .valid; self.candidate = candidate; return }
        do {
            var circles = try garden.plants.filter { $0.id != candidate.plant.id && $0.id != replacementID }.map { plant -> PlacementCircle in
                guard let placement = plant.placement else { throw ForestError.invalidData("Missing placement.") }
                return PlacementCircle(id: plant.id, x: try PlacementGeometry.units(placement.x),
                                       y: try PlacementGeometry.units(placement.y), radius: try catalogue.radius(for: plant))
            }
            circles += try itemCircles(excluding: nil)
            // Negative candidates are visibly invalid, never clamped to a valid edge.
            guard candidate.x >= 0, candidate.y >= 0 else {
                candidate.validity = .outOfBounds; self.candidate = candidate; return
            }
            circles.append(PlacementCircle(id: candidate.plant.id, x: try PlacementGeometry.units(candidate.x),
                                            y: try PlacementGeometry.units(candidate.y), radius: try catalogue.radius(for: candidate.plant)))
            candidate.validity = PlacementGeometry.validate(width: try PlacementGeometry.units(garden.width),
                                                           depth: try PlacementGeometry.units(garden.depth), circles: circles)
        } catch { candidate.validity = .unavailable }
        self.candidate = candidate
    }

    func releaseCandidate() async {
        if editing, draft != nil { applyCandidateToDraft(); return }
        if let value = itemCandidate {
            guard value.validity == .valid else { report(value.validity.message); cancelCandidate(); return }
            await submit(itemAction: ItemEditAction(action: value.action, itemId: value.item.id,
                x: value.action == "rotate" ? nil : value.x, y: value.action == "rotate" ? nil : value.y,
                rotationDegrees: value.rotation))
            return
        }
        guard let candidate = candidate else { return }
        guard candidate.validity == .valid else { report(candidate.validity.message); cancelCandidate(); return }
        await submit(GardenEditAction(action: candidate.kind, plantId: candidate.plant.id,
                                     x: candidate.kind == .rotate ? nil : candidate.x,
                                     y: candidate.kind == .rotate ? nil : candidate.y,
                                     rotationDegrees: candidate.rotation))
    }

    func storeSelected() async {
        if editing, let plant = selected, var next = draft?.layout {
            next.plants.removeValue(forKey: plant.id); applyDraftLayout(next); selectedID = nil; return
        }
        guard let plant = selected, plant.placement != nil else { return }
        cancelCandidate()
        await submit(GardenEditAction(action: .store, plantId: plant.id))
    }

    var selectedItem: APIOwnedItem? {
        if editing, let draft = draft, var item = draft.items.first(where: { $0.id == selectedID }) {
            item.placement = draft.layout.items[item.id]; return item
        }
        return (confirmed?.items ?? []).first { $0.id == selectedID } ?? itemInventory.first { $0.id == selectedID }
    }

    var editCandidateID: UUID? { candidate?.plant.id ?? itemCandidate?.item.id }
    var editCandidateX: Decimal { candidate?.x ?? itemCandidate?.x ?? 0 }
    var editCandidateY: Decimal { candidate?.y ?? itemCandidate?.y ?? 0 }
    var editCandidateRotation: Decimal { candidate?.rotation ?? itemCandidate?.rotation ?? 0 }
    var editCandidateValidity: PlacementValidity? { candidate?.validity ?? itemCandidate?.validity }
    var editCandidateIsRotation: Bool { candidate?.kind == .rotate || itemCandidate?.action == "rotate" }
    var editCandidateTitle: String {
        if let item = itemCandidate?.item { return item.displayName }
        if let plant = candidate?.plant {
            let name = catalogue?.species.first { $0.speciesId == plant.speciesId }?.displayName ?? plant.speciesId
            return "\(name), \(plant.variantId.capitalized)"
        }
        return ""
    }

    func beginItem(_ item: APIOwnedItem, action: String) {
        guard canEdit, let garden = editorGarden,
              let current = ((garden.items ?? []) + storedItems).first(where: { $0.id == item.id }),
              ["place", "move", "rotate"].contains(action),
              (action == "place" ? current.placement == nil : current.placement != nil) else { return }
        cancelCandidate(); selectedID = current.id; editing = true
        itemCandidate = ItemCandidate(item: current, action: action,
            x: current.placement?.x ?? garden.width / 2, y: current.placement?.y ?? garden.depth / 2,
            rotation: current.placement?.rotationDegrees ?? 0)
        validateItemCandidate()
    }

    func storeItem(_ item: APIOwnedItem) async {
        if editing, var next = draft?.layout {
            next.items.removeValue(forKey: item.id); applyDraftLayout(next); selectedID = nil; return
        }
        guard (confirmed?.items ?? []).contains(where: { $0.id == item.id }) else { return }
        cancelCandidate()
        await submit(itemAction: ItemEditAction(action: "store", itemId: item.id))
    }

    private func itemCircles(excluding id: UUID?) throws -> [PlacementCircle] {
        try (editorGarden?.items ?? []).filter { $0.id != id && $0.id != replacementID }.map { item in
            guard let placement = item.placement else { throw ForestError.invalidData("Missing item placement.") }
            return PlacementCircle(id: item.id, x: try PlacementGeometry.units(placement.x),
                y: try PlacementGeometry.units(placement.y), radius: try PlacementGeometry.units(item.clearanceRadius))
        }
    }

    private func updateItemPosition(x: Double, y: Double) {
        guard canEdit, var value = itemCandidate,
              let x = PlacementGeometry.canonical(x), let y = PlacementGeometry.canonical(y) else {
            invalidateCandidate(); return
        }
        value.x = x; value.y = y; itemCandidate = value; validateItemCandidate()
    }

    private func validateItemCandidate() {
        guard var value = itemCandidate, let garden = editorGarden, let catalogue = catalogue else { return }
        do {
            var circles = try itemCircles(excluding: value.item.id)
            circles += try garden.plants.filter { $0.id != replacementID }.map { plant in
                guard let placement = plant.placement else { throw ForestError.invalidData("Missing placement.") }
                return PlacementCircle(id: plant.id, x: try PlacementGeometry.units(placement.x),
                    y: try PlacementGeometry.units(placement.y), radius: try catalogue.radius(for: plant))
            }
            circles.append(PlacementCircle(id: value.item.id, x: try PlacementGeometry.units(value.x),
                y: try PlacementGeometry.units(value.y), radius: try PlacementGeometry.units(value.item.clearanceRadius)))
            value.validity = PlacementGeometry.validate(width: try PlacementGeometry.units(garden.width),
                depth: try PlacementGeometry.units(garden.depth), circles: circles)
        } catch { value.validity = .outOfBounds }
        itemCandidate = value
    }

    func loadMoreItems() async {
        guard canReadInventory, !inventoryLoading, let cursor = itemCursor else { return }
        inventoryLoading = true
        let generation = inventoryGeneration
        defer { inventoryLoading = false }
        do {
            let page = try await service.items(after: cursor)
            guard isActive, generation == inventoryGeneration else { return }
            let known = Set(itemInventory.map(\.id))
            itemInventory += page.items.filter { $0.placement == nil && !known.contains($0.id) }
            itemCursor = page.nextCursor == cursor ? nil : page.nextCursor
            if let garden = confirmed { updateDraftFacts(garden, items: page.items) }
            try persistConfirmed()
        } catch { report("Items couldn’t load. Reconnect and try again.", source: .inventory) }
    }

    private func submit(_ action: GardenEditAction? = nil, itemAction: ItemEditAction? = nil) async {
        guard canEdit else { return }
        let generation = editGeneration
        preparingMembership = true
        defer { preparingMembership = false }
        if (action?.action == .plant || action?.action == .store), let prepare = prepareMembershipChange {
            guard await prepare() else {
                report("Activity could not be confirmed before changing planted plants. Retry sync, then try this edit again.")
                cancelCandidate(); return
            }
        }
        guard generation == editGeneration, readyForMutation, !activityBusy, !activityBlocked,
              let garden = confirmed else { return }
        let request = GardenEditRequest(requestId: UUID(), expectedLayoutVersion: garden.layoutVersion,
                                        catalogVersion: garden.catalogVersion, actions: action.map { [$0] } ?? [],
                                        itemActions: itemAction.map { [$0] })
        do {
            let edit = PendingGardenEdit(serverID: service.serverID, userID: profile.userId,
                                         gardenID: garden.gardenId, body: try request.encoded())
            try journal.save(edit) // Must succeed before any network transmission.
            pending = edit
            DiagnosticHistory.shared.record("Garden edit", "journalled \(action?.action.rawValue ?? itemAction?.action ?? "edit")",
                requestID: request.requestId.uuidString, scope: diagnosticScope)
        } catch { report("Your edit could not be saved on this device. Nothing was sent."); cancelCandidate(); return }
        cancelCandidate()
        await retryPending()
    }

    func retryPending() async {
        guard isActive, (!state.busy || state == .loading), !refreshInFlight, !recoveryLocked, let edit = pending else { return }
        guard state != .saving, edit.serverID == service.serverID, edit.userID == profile.userId else { return }
        state = .saving; report("Saving…", kind: .pending); inventoryGeneration = UUID()
        do {
            let request = try edit.request
            DiagnosticHistory.shared.record("Garden edit", "sending saved operation", requestID: request.requestId.uuidString, scope: diagnosticScope)
            let knownInventoryVersion = inventoryStateVersion == confirmed?.stateVersion ? inventoryStateVersion : nil
            let result = try await service.edit(body: edit.body, knownInventoryStateVersion: knownInventoryVersion)
            guard isActive else { return }
            guard result.requestId == request.requestId, result.garden.gardenId == edit.gardenID else {
                throw ForestError.invalidData("The server returned an unexpected edit receipt.")
            }
            // A replay may contain an older catalogue/snapshot: refresh current state
            // after acknowledging the durable receipt, rather than displaying it as current.
            var currentSnapshot = false
            if catalogue?.catalogVersion == result.garden.catalogVersion,
               result.garden.stateVersion >= (confirmed?.stateVersion ?? 0),
               result.garden.layoutVersion >= (confirmed?.layoutVersion ?? 0) {
                if result.replayed == false, let inventory = result.inventory, let items = result.itemInventory {
                    try acceptSnapshot(APIGardenSnapshot(profile: profile, garden: result.garden,
                        catalogue: nil, inventory: inventory, itemInventory: items), reconcileDraft: false)
                    currentSnapshot = true
                } else if result.replayed == false, let base = result.inventoryBaseStateVersion,
                          inventoryStateVersion == base, confirmed?.stateVersion == base,
                          let capacity = result.capacity {
                    try applyConfirmed(result.garden, reconcileDraft: false, confirmedCapacity: capacity)
                    inventoryStateVersion = result.garden.stateVersion
                    currentSnapshot = true
                } else if result.replayed != true {
                    try applyConfirmed(result.garden, updatedPlants: result.updatedPlants, reconcileDraft: false)
                }
            }
            discardDraft()
            try journal.remove(server: edit.serverID, user: edit.userID)
            pending = nil; needsRefresh = !currentSnapshot; state = .ready
            report("Saved.", kind: .success)
            DiagnosticHistory.shared.record("Garden edit", "confirmed", requestID: request.requestId.uuidString, scope: diagnosticScope)
            if !currentSnapshot { await refresh() }
        } catch let recovery as RequestRecovery {
            do {
                try recovery.validate(id: edit.request.requestId, operation: "garden_edits")
                guard isActive else { return }
                guard recovery.outcome.gardenId == edit.gardenID else { throw ForestError.invalidData("Unexpected recovered garden.") }
                discardDraft()
                try journal.remove(server: edit.serverID, user: edit.userID)
                pending = nil; needsRefresh = true; state = .ready
                await refresh()
            } catch {
                state = .unknown
                report("The saved edit completion needs another retry. Your request is retained.", kind: .uncertain)
            }
        } catch let error as APIError where (400..<500).contains(error.status) && ![408, 426, 429].contains(error.status) {
            PlayerMessage.recordFailure("Garden edit", error, requestID: pendingRequestID, scope: diagnosticScope)
            if error.status == 401 {
                state = .authenticationRequired; report("Sign in again to finish confirming this edit. Your saved request is retained.")
                return
            }
            if error.code == "idempotency_conflict" {
                recoveryLocked = true
                state = .blocked; report("Your saved edit couldn’t be matched to its confirmation. Editing is paused to protect it. Sign in again to reconnect; the saved edit will be retained.")
                return
            }
            do { try journal.remove(server: edit.serverID, user: edit.userID); pending = nil }
            catch { state = .blocked; report("The rejected edit could not be cleared on this device."); return }
            report(PlayerMessage.failure(error, fallback: "The edit wasn’t accepted. Refresh your garden and try again.")); state = .ready; needsRefresh = true
            await refresh()
        } catch {
            state = .unknown
            PlayerMessage.recordFailure("Garden edit", error, requestID: pendingRequestID, scope: diagnosticScope)
            DiagnosticHistory.shared.record("Garden edit", "confirmation unknown", requestID: pendingRequestID, scope: diagnosticScope)
            report("Save not confirmed. The server may have saved it. Retry this edit before making another change.", kind: .uncertain)
        }
    }
}


extension GardenEditorStore {
    var editorGarden: APIGarden? {
        guard editing, let draft = draft else { return confirmed }
        var garden = draft.baseline
        garden.plants = draft.placedPlants; garden.items = draft.placedItems
        return garden
    }
    var editorRendered: GardenSnapshot? {
        guard editing else { return rendered }
        if editorRenderingValid { return editorRenderingCache }
        if let garden = editorGarden, let catalogue = catalogue {
            editorRenderBuildCount += 1
            editorRenderingCache = (try? garden.rendered(catalogue: catalogue, assets: assets)) ?? rendered
        } else { editorRenderingCache = rendered }
        editorRenderingValid = true
        return editorRenderingCache
    }
    var storedPlants: [APIOwnedPlant] {
        guard editing, let draft = draft else { return inventory }
        return draft.plants.filter { draft.layout.plants[$0.id] == nil }.map { plant in
            var plant = plant; plant.placement = nil; return plant
        }
    }
    var storedItems: [APIOwnedItem] {
        guard editing, let draft = draft else { return itemInventory }
        return draft.items.filter { draft.layout.items[$0.id] == nil }.map { item in
            var item = item; item.placement = nil; return item
        }
    }
    var editorCapacity: APIInventoryCapacity? {
        guard let capacity = capacity, editing, let draft = draft else { return capacity }
        return APIInventoryCapacity(ownedPlants: capacity.ownedPlants, plantedPlants: draft.layout.plants.count,
            storedPlants: max(0, capacity.ownedPlants - draft.layout.plants.count), plantLimit: capacity.plantLimit,
            plantedLimit: capacity.plantedLimit, unopenedPacks: capacity.unopenedPacks, packLimit: capacity.packLimit)
    }
    var draftCapacityIssue: String? {
        guard let draft = draft, let capacity = capacity else { return nil }
        return draft.layout.plants.count > max(capacity.plantLimit, draft.baseline.plants.count) ?
            "Too many planted plants. Store a plant before saving." : nil
    }
    var hasDraftChanges: Bool { draft?.changed == true }
    var canUndoDraft: Bool { canEdit && draft?.undo.isEmpty == false }
    var canRedoDraft: Bool { canEdit && draft?.redo.isEmpty == false }
    var canSaveDraft: Bool {
        readyForMutation && !activityBusy && !preparingMembership && !activityBlocked && !draftConflict &&
        hasDraftChanges && editCandidateID == nil && draftValidity == .valid && draftCapacityIssue == nil
    }
    var draftValidity: PlacementValidity {
        guard let draft = draft, let catalogue = catalogue else { return .unavailable }
        do {
            var circles = try draft.placedPlants.map { plant -> PlacementCircle in
                guard let placement = plant.placement else { throw ForestError.invalidData("Missing placement.") }
                return PlacementCircle(id: plant.id, x: try PlacementGeometry.units(placement.x),
                    y: try PlacementGeometry.units(placement.y), radius: try catalogue.radius(for: plant))
            }
            circles += try draft.placedItems.map { item -> PlacementCircle in
                guard let placement = item.placement else { throw ForestError.invalidData("Missing placement.") }
                return PlacementCircle(id: item.id, x: try PlacementGeometry.units(placement.x),
                    y: try PlacementGeometry.units(placement.y), radius: try PlacementGeometry.units(item.clearanceRadius))
            }
            return PlacementGeometry.validate(width: try PlacementGeometry.units(draft.baseline.width),
                depth: try PlacementGeometry.units(draft.baseline.depth), circles: circles)
        } catch { return .unavailable }
    }
    var strategyPlants: [APIOwnedPlant] {
        guard var value = draft else { return editorGarden?.plants ?? [] }
        if let layout = candidateLayout { value.layout = layout }
        return value.placedPlants
    }
    var strategyItems: [APIOwnedItem] {
        guard var value = draft else { return editorGarden?.items ?? [] }
        if let layout = candidateLayout { value.layout = layout }
        return value.placedItems
    }
    var strategyPreview: GardenStrategyEvaluation? {
        guard let draft = draft else { return nil }
        return strategy(for: candidateLayout ?? draft.layout)
    }
    var draftStrategy: GardenStrategyEvaluation? { draft.flatMap { strategy(for: $0.layout) } }
    var savedStrategy: GardenStrategyEvaluation? {
        guard let garden = confirmed else { return nil }
        return strategy(for: GardenDraftLayout(garden))
    }
    private var candidateLayout: GardenDraftLayout? {
        guard var next = draft?.layout, let garden = editorGarden else { return nil }
        if let candidate = candidate {
            if let id = replacementID { next.plants.removeValue(forKey: id); next.items.removeValue(forKey: id) }
            next.plants[candidate.plant.id] = APIPlacement(gardenId: garden.gardenId, x: candidate.x, y: candidate.y, rotationDegrees: candidate.rotation)
        } else if let candidate = itemCandidate {
            if let id = replacementID { next.plants.removeValue(forKey: id); next.items.removeValue(forKey: id) }
            next.items[candidate.item.id] = APIPlacement(gardenId: garden.gardenId, x: candidate.x, y: candidate.y, rotationDegrees: candidate.rotation)
        } else { return nil }
        return next
    }
    private func strategy(for layout: GardenDraftLayout) -> GardenStrategyEvaluation? {
        guard let context = confirmed?.strategyContext else { return nil }
        // Skills currently depend on membership, stages and context, never yaw or
        // coordinates. Reuse predictions while dragging instead of resolving at 60 Hz.
        let key = layout.plants.keys.map { $0.uuidString }.sorted().joined(separator: ",") + "/" +
            layout.items.keys.map { $0.uuidString }.sorted().joined(separator: ",")
        if let result = strategyCache[key] { return result }
        if unavailableStrategies.contains(key) { return nil }
        if strategyCache.count + unavailableStrategies.count >= 64 { strategyCache = [:]; unavailableStrategies = [] }
        do {
            let result = try GardenStrategyEvaluator.evaluate(
                plants: (draft?.plants ?? confirmed?.plants ?? []).filter { layout.plants[$0.id] != nil },
                items: (draft?.items ?? confirmed?.items ?? []).filter { layout.items[$0.id] != nil }, context: context)
            strategyCache[key] = result; return result
        } catch { unavailableStrategies.insert(key); return nil }
    }
    func strategyIfStored(_ id: UUID) -> GardenStrategyEvaluation? {
        guard var layout = draft?.layout else { return nil }
        layout.plants.removeValue(forKey: id); layout.items.removeValue(forKey: id)
        return strategy(for: layout)
    }
    func strategyIfPlanted(_ plant: APIOwnedPlant) -> GardenStrategyEvaluation? {
        guard var layout = draft?.layout, let garden = confirmed else { return nil }
        if let id = replacementID { layout.plants.removeValue(forKey: id); layout.items.removeValue(forKey: id) }
        layout.plants[plant.id] = APIPlacement(gardenId: garden.gardenId, x: 0, y: 0, rotationDegrees: 0)
        return strategy(for: layout)
    }
    func strategyIfPlaced(_ item: APIOwnedItem) -> GardenStrategyEvaluation? {
        guard var layout = draft?.layout, let garden = confirmed else { return nil }
        if let id = replacementID { layout.plants.removeValue(forKey: id); layout.items.removeValue(forKey: id) }
        layout.items[item.id] = APIPlacement(gardenId: garden.gardenId, x: 0, y: 0, rotationDegrees: 0)
        return strategy(for: layout)
    }
    private func beginDraft() {
        guard let garden = confirmed else { return }
        if draft == nil {
            draft = GardenDraftSession(garden: garden, plants: garden.plants + inventory,
                items: (garden.items ?? []) + itemInventory)
        }
        updateDraftFacts(garden, plants: inventory, items: itemInventory)
    }
    private func updateDraftFacts(_ garden: APIGarden, plants: [APIOwnedPlant] = [], items: [APIOwnedItem] = []) {
        strategyCache = [:]; unavailableStrategies = []
        guard var value = draft else { return }
        draftConflict = value.baseline.layoutVersion != garden.layoutVersion || value.baseline.catalogVersion != garden.catalogVersion
        if !draftConflict { value.baseline = garden }
        func merge<T: Identifiable>(_ old: [T], _ new: [T]) -> [T] where T.ID == UUID {
            var rows = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
            for row in new { rows[row.id] = row }
            return rows.values.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        value.plants = merge(value.plants, plants + garden.plants)
        value.items = merge(value.items, items + (garden.items ?? []))
        draft = value
        persistDraft()
    }
    private func applyDraftLayout(_ next: GardenDraftLayout) {
        guard canEdit, var value = draft else { return }
        value.apply(next); draft = value; cancelCandidate(); persistDraft()
    }
    private func applyCandidateToDraft() {
        guard canEdit, editCandidateValidity == .valid, let layout = candidateLayout else { return }
        applyDraftLayout(layout)
    }
    func undoDraft() {
        guard canUndoDraft, var value = draft else { return }
        value.undoLastChange(); draft = value
        cancelCandidate(); selectedID = nil; persistDraft()
    }
    func redoDraft() {
        guard canRedoDraft, var value = draft else { return }
        value.redoLastChange(); draft = value
        cancelCandidate(); selectedID = nil; persistDraft()
    }
    func resetDraft() {
        guard pending == nil, !connectionBusy, let garden = confirmed else { return }
        let plants = draft?.plants ?? inventory, items = draft?.items ?? itemInventory
        draft = GardenDraftSession(garden: garden, plants: plants, items: items)
        updateDraftFacts(garden, plants: inventory, items: itemInventory)
        cancelCandidate(); selectedID = nil; draftConflict = false
    }
    func discardDraft() {
        draft = nil; draftConflict = false; strategyCache = [:]; unavailableStrategies = []
        cancelCandidate(); selectedID = nil
        do { try cache?.remove(kind: "garden-draft", server: service.serverID, user: profile.userId); draftPersistenceIssue = nil }
        catch { draftPersistenceIssue = "The draft could not be cleared on this device." }
    }
    private func persistDraft() {
        guard let cache = cache, let draft = draft else { return }
        do {
            try cache.save(draft, kind: "garden-draft", server: service.serverID, user: profile.userId)
            draftPersistenceIssue = nil
        } catch { draftPersistenceIssue = "Draft recovery is unavailable. Keep this screen open until you save." }
    }
    private func restoreDraft() {
        do {
            if let value = try cache?.load(GardenDraftSession.self, kind: "garden-draft", server: service.serverID, user: profile.userId) {
                guard confirmed?.gardenId == value.baseline.gardenId else { return }
                draft = value
                if let garden = confirmed { updateDraftFacts(garden) }
            }
        } catch { draftPersistenceIssue = "Your unfinished draft could not be restored." }
    }
    func cancelReplacement() { if editCandidateID == nil { replacementID = nil } }
    func beginReplacement() {
        guard canEdit, let id = selectedID, editorGarden?.plants.contains(where: { $0.id == id }) == true ||
              editorGarden?.items?.contains(where: { $0.id == id }) == true else { return }
        cancelCandidate(); replacementID = id
    }
    func replaceWith(_ plant: APIOwnedPlant) {
        let target = replacementID
        let anchor = target.flatMap { draft?.layout.plants[$0] ?? draft?.layout.items[$0] }
        begin(plant, kind: .plant)
        replacementID = target
        if var value = candidate, let anchor = anchor {
            value.x = anchor.x; value.y = anchor.y; value.rotation = anchor.rotationDegrees; candidate = value
        }
        validateCandidate()
    }
    func replaceWith(_ item: APIOwnedItem) {
        let target = replacementID
        let anchor = target.flatMap { draft?.layout.plants[$0] ?? draft?.layout.items[$0] }
        beginItem(item, action: "place")
        replacementID = target
        if var value = itemCandidate, let anchor = anchor {
            value.x = anchor.x; value.y = anchor.y; value.rotation = anchor.rotationDegrees; itemCandidate = value
        }
        validateItemCandidate()
    }
    func saveDraft() async {
        guard canSaveDraft, let initial = draft else { return }
        let before = draftStrategy?.signature
        let generation = editGeneration
        preparingMembership = true
        defer { preparingMembership = false }
        let actions = initial.request()
        let membership = actions.actions.contains { $0.action == .plant || $0.action == .store } ||
            (actions.itemActions ?? []).contains { $0.action == "place" || $0.action == "store" }
        if membership, let prepare = prepareMembershipChange, !(await prepare()) {
            report("Activity could not sync. Your draft is kept."); return
        }
        guard isActive, editing, generation == editGeneration else { return }
        // Ownership, layout/catalogue versions and the strategy proof are checked
        // atomically by the server. A full inventory scan before every save adds
        // latency and still cannot prevent a change between that scan and commit.
        guard isActive, editing, generation == editGeneration, readyForMutation,
              !activityBusy, !activityBlocked, !draftConflict, let value = draft else { return }
        if let before = before, before != draftStrategy?.signature {
            report("Garden effects updated. Review, then save.", kind: .pending); return
        }
        var request = value.request()
        guard !request.actions.isEmpty || request.itemActions?.isEmpty == false else { return }
        do {
            if confirmed?.strategyContext != nil {
                guard let local = draftStrategy else { report("Garden effects are unavailable. Refresh to try again."); return }
                if supportsStrategyDigest, let compact = service.compactStrategySignature(local.signature) {
                    request.expectedStrategySignature = compact
                } else if supportsSnapshots && local.signature.utf8.count <= 32768 {
                    // The server checks the reviewed effective result under the
                    // edit's locks, avoiding a separate preview round trip.
                    request.expectedStrategySignature = local.signature
                } else {
                    let preview = try await service.preview(body: request.encoded())
                    guard isActive, editing, generation == editGeneration else { return }
                    guard preview.signature == local.signature, let proof = preview.fingerprint else {
                        await refresh()
                        report("Garden effects updated. Review, then save.", kind: .pending); return
                    }
                    request.expectedStrategyFingerprint = proof
                }
            }
            guard generation == editGeneration, readyForMutation, editing, !draftConflict else { return }
            let edit = PendingGardenEdit(serverID: service.serverID, userID: profile.userId,
                gardenID: value.baseline.gardenId, body: try request.encoded())
            try journal.save(edit)
            pending = edit; cancelCandidate()
            await retryPending()
            if pending == nil && draft == nil { endEditing() }
        } catch {
            if let error = error as? APIError, pending == nil,
               ["stale_layout", "stale_catalogue", "strategy_changed", "plant_not_found", "item_not_found"].contains(error.code) {
                await refresh()
                if ["plant_not_found", "item_not_found"].contains(error.code) { draftConflict = true }
            }
            report(PlayerMessage.failure(error, fallback: "The garden could not save. Your draft is kept."))
        }
    }
}
