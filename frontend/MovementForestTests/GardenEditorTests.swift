import XCTest
import Foundation
import SwiftUI
import UIKit
import RealityKit
@testable import MovementForest

private struct EditorContract: Decodable {
    let profile: APIProfile
    let catalogue: APICatalogue
    let emptyGarden: APIGarden
    let inventory: APIInventory
    let plantRequest: GardenEditRequest
    let plantResult: GardenEditResult
    let placedInventory: APIInventory
    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "editor-contract", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

private struct SkillsWireContract: Decodable {
    let catalogue: APICatalogue
    let inventory: APIInventory
    let emptyGarden: APIGarden
    let plantedGarden: APIGarden
    let storedGarden: APIGarden
    let syncResult: APIActivitySyncResult
    let recaps: APIRewardRecaps

    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "skills-contract", withExtension: "json", subdirectory: "Fixtures"))
        return try ActivityWire.decoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

extension GardenEditorTests {
    func testSleepingDewActualHTTPContractAndCachedRoundTrip() throws {
        let fixture = try SkillsWireContract.load()
        XCTAssertEqual(fixture.emptyGarden.skillSummary?.activeSkills.count, 0)
        XCTAssertEqual(fixture.storedGarden.skillSummary?.activeSkills.count, 0)
        let summary = try XCTUnwrap(fixture.plantedGarden.skillSummary)
        XCTAssertEqual(summary.waterHeadline, "Water +4%")
        XCTAssertFalse(summary.capReached)
        let skill = try XCTUnwrap(summary.activeSkills.first)
        XCTAssertEqual(skill.skillId, "sleeping_dew")
        XCTAssertEqual(skill.name, "Sleeping Dew")
        XCTAssertEqual(skill.bonusText, "+4% water")
        XCTAssertEqual(skill.eligibleSourcePlantIds.count, 1)
        XCTAssertEqual(skill.recipientPlantIds.count, 2)
        XCTAssertEqual(fixture.inventory.plants.first?.growthStage, .adult)
        XCTAssertEqual(fixture.inventory.plants.first?.gardenSkills?.first?.name, "Sleeping Dew")
        XCTAssertEqual(fixture.syncResult.garden?.plants.first(where: { $0.speciesId == "oak" })?.growthMicroUnits, "10400000")
        let rendered = try fixture.plantedGarden.rendered(catalogue: fixture.catalogue, assets: BundleAssetCatalog())
        XCTAssertEqual(rendered.plants.count, 2)
        let cached = try JSONDecoder().decode(APIGarden.self, from: JSONEncoder().encode(fixture.plantedGarden))
        XCTAssertEqual(cached.skillSummary, summary)
        let recap = try XCTUnwrap(fixture.recaps.recaps.first?.payload.plants.first)
        XCTAssertEqual(recap.skillBonusGrowthMicroUnits, "400000")
    }

    func testLegacyGardenDoesNotInventSkillStatus() throws {
        let fixture = try EditorContract.load()
        XCTAssertNil(fixture.emptyGarden.skillSummary)
        XCTAssertNil(fixture.inventory.plants.first?.gardenSkills)
    }
}

private final class MemoryEditJournal: PendingEditPersisting {
    var edits: [String: PendingGardenEdit] = [:]
    var failSave = false
    var failLoad = false
    var failRemove = false
    func load(server: String, user: UUID) throws -> PendingGardenEdit? {
        if failLoad { throw URLError(.cannotDecodeContentData) }
        return edits[server + user.uuidString]
    }
    func save(_ edit: PendingGardenEdit) throws {
        if failSave { throw URLError(.cannotWriteToFile) }
        edits[edit.serverID + edit.userID.uuidString] = edit
    }
    func remove(server: String, user: UUID) throws {
        if failRemove { throw URLError(.cannotWriteToFile) }
        edits.removeValue(forKey: server + user.uuidString)
    }
}

@MainActor
private final class EditorTestService: GardenServing {
    var serverID = "https://garden.test"
    let fixture: EditorContract
    var current: APIGarden
    var catalogueValue: APICatalogue
    var receipts: [UUID: GardenEditResult] = [:]
    var bodies: [Data] = []
    var loseNextResponse = false
    var nextError: APIError?
    var compactError: RequestRecovery?
    var failReads = false
    var checkReadCancellation = false
    var readError: Error?
    var pauseNext = false
    var pauseRead = false
    var gate: CheckedContinuation<Void, Never>?
    var extraInventory: [APIOwnedPlant] = []
    var storedItems: [APIOwnedItem] = []
    var pages: [String: APIInventory] = [:]
    var pauseInventory = false
    var inventoryGate: CheckedContinuation<Void, Never>?
    var includesCapacity = false
    var supportsSnapshots = false
    var snapshotCalls = 0
    var conditionalChecks: [String] = []
    var compactTransforms = false
    var sentInventoryVersions: [Int64?] = []
    func edit(body: Data, knownInventoryStateVersion: Int64?) async throws -> GardenEditResult {
        sentInventoryVersions.append(knownInventoryStateVersion)
        let before = current.stateVersion
        var result = try await edit(body: body)
        if compactTransforms, before == knownInventoryStateVersion, result.replayed == false {
            result.inventoryBaseStateVersion = before
            result.capacity = result.inventory?.capacity
            result.inventory = nil
            result.itemInventory = nil
        }
        return result
    }
    var catalogueCalls = 0

    init(_ fixture: EditorContract) {
        self.fixture = fixture; current = fixture.emptyGarden; catalogueValue = fixture.catalogue
    }
    func profile() async throws -> APIProfile { fixture.profile }
    func catalogue() async throws -> APICatalogue {
        catalogueCalls += 1
        if pauseRead { pauseRead = false; await withCheckedContinuation { gate = $0 } }
        if checkReadCancellation { try Task.checkCancellation() }
        if let readError = readError { throw readError }
        if failReads { throw URLError(.notConnectedToInternet) }
        return catalogueValue
    }
    func snapshot(catalogVersion: String?) async throws -> APIGardenSnapshot? {
        guard supportsSnapshots else { return nil }
        snapshotCalls += 1
        if failReads { throw URLError(.notConnectedToInternet) }
        return APIGardenSnapshot(profile: fixture.profile, garden: current,
            catalogue: catalogVersion == catalogueValue.catalogVersion ? nil : catalogueValue,
            inventory: try await inventory(after: nil),
            itemInventory: APIItemInventory(items: storedItems, nextCursor: nil, capacity: nil))
    }
    func snapshot(catalogVersion: String?, ifCurrent: String?) async throws -> APIGardenRefresh? {
        if let ifCurrent {
            conditionalChecks.append(ifCurrent)
            if current.freshness == ifCurrent { return .unchanged }
        }
        return try await snapshot(catalogVersion: catalogVersion).map(APIGardenRefresh.snapshot)
    }
    func garden() async throws -> APIGarden { current }
    func inventory(after: UUID?) async throws -> APIInventory {
        if pauseInventory { pauseInventory = false; await withCheckedContinuation { inventoryGate = $0 } }
        if checkReadCancellation { try Task.checkCancellation() }
        if let page = pages[after?.uuidString ?? "first"] { return page }
        let placed = Set(current.plants.map(\.id))
        let copies = fixture.inventory.plants + extraInventory
        let count = Set((copies + current.plants).map(\.id)).count
        let capacity = includesCapacity ? APIInventoryCapacity(ownedPlants: count,
            plantedPlants: placed.count, storedPlants: count - placed.count, plantLimit: 50,
            plantedLimit: 20, unopenedPacks: 0, packLimit: 50) : nil
        return APIInventory(plants: copies.filter { !placed.contains($0.id) }, nextCursor: nil,
            capacity: capacity)
    }
    func edit(body: Data) async throws -> GardenEditResult {
        bodies.append(body)
        if pauseNext { pauseNext = false; await withCheckedContinuation { gate = $0 } }
        if let error = nextError { nextError = nil; throw error }
        if let error = compactError { compactError = nil; throw error }
        let request = try JSONDecoder().decode(GardenEditRequest.self, from: body)
        if var result = receipts[request.requestId] {
            if supportsSnapshots { result.replayed = true }
            return result
        }
        guard request.expectedLayoutVersion == current.layoutVersion else {
            throw APIError(status: 409, code: "stale_layout", message: "Refresh the garden before editing")
        }
        var plants = current.plants
        var updatedPlants: [APIOwnedPlant] = []
        for action in request.actions {
            var plant = try XCTUnwrap((plants + fixture.inventory.plants + extraInventory).first { $0.id == action.plantId })
            plant.placement = action.action == .store ? nil : APIPlacement(
                gardenId: current.gardenId, x: action.x ?? plant.placement?.x ?? 0,
                y: action.y ?? plant.placement?.y ?? 0, rotationDegrees: action.rotationDegrees ?? plant.placement?.rotationDegrees ?? 0)
            updatedPlants.append(plant); plants.removeAll { $0.id == plant.id }
            if plant.placement != nil { plants.append(plant) }
        }
        current = APIGarden(gardenId: current.gardenId, width: current.width, depth: current.depth,
                            coordinateUnit: current.coordinateUnit, gardenUnitMetres: current.gardenUnitMetres,
                            catalogVersion: current.catalogVersion, layoutVersion: current.layoutVersion + 1,
                            stateVersion: current.stateVersion + 1, plants: plants)
        var result = GardenEditResult(requestId: request.requestId, garden: current, updatedPlants: updatedPlants)
        if supportsSnapshots {
            result.inventory = try await inventory(after: nil)
            result.itemInventory = APIItemInventory(items: [], nextCursor: nil, capacity: nil)
            result.replayed = false
        }
        receipts[request.requestId] = result
        if loseNextResponse { loseNextResponse = false; throw URLError(.networkConnectionLost) }
        return result
    }
}

@MainActor
final class GardenEditorTests: XCTestCase {
    func testConditionalRefreshAndActivityDeltaKeepConfirmedInventory() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        service.current.freshness = "original"
        let store = try makeStore(service)
        await store.start()
        let inventory = store.inventory
        await store.refresh(allowUnchanged: true)
        XCTAssertEqual(service.conditionalChecks, ["original"])
        XCTAssertEqual(service.snapshotCalls, 1)

        var garden = service.current
        garden.freshness = "grown"
        garden.stateVersion += 1
        let capacity = APIInventoryCapacity(ownedPlants: inventory.count, plantedPlants: 0,
            storedPlants: inventory.count, plantLimit: 50, plantedLimit: 20, unopenedPacks: 0, packLimit: 50)
        XCTAssertFalse(try store.applyActivityDelta(.init(baseFreshness: "stale", garden: garden, capacity: capacity),
                                                     at: Date(), requestID: nil))
        XCTAssertTrue(try store.applyActivityDelta(.init(baseFreshness: "original", garden: garden, capacity: capacity),
                                                    at: Date(), requestID: nil))
        XCTAssertEqual(store.confirmed?.freshness, "grown")
        XCTAssertEqual(store.inventory, inventory)
        XCTAssertEqual(service.snapshotCalls, 1)
    }

    func testEditorRenderingCacheInvalidatesOnDraftAndRefreshButNotSelection() async throws {
        let service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start(); store.editing = true
        let initial = store.editorRendered
        let builds = store.editorRenderBuildCount
        for _ in 0..<20 { XCTAssertEqual(store.editorRendered, initial) }
        store.selectedID = UUID(); store.adultPreview = true
        _ = store.editorRendered
        XCTAssertEqual(store.editorRenderBuildCount, builds)
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        store.updatePosition(x: 2, y: 2); await store.releaseCandidate()
        XCTAssertEqual(store.editorRendered?.plants.count, (initial?.plants.count ?? 0) + 1)
        XCTAssertGreaterThan(store.editorRenderBuildCount, builds)
        let afterPlace = store.editorRenderBuildCount
        store.undoDraft()
        XCTAssertEqual(store.editorRendered, initial)
        XCTAssertGreaterThan(store.editorRenderBuildCount, afterPlace)
        let beforeRefresh = store.editorRenderBuildCount
        await store.refresh()
        _ = store.editorRendered
        XCTAssertGreaterThan(store.editorRenderBuildCount, beforeRefresh)
    }

    func testAtomicSnapshotLoadsOnceAndFreshSaveDoesNotReload() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true; service.includesCapacity = true
        let store = try makeStore(service)
        await store.start()
        XCTAssertEqual(service.snapshotCalls, 1); XCTAssertEqual(service.catalogueCalls, 0)
        store.editing = true
        let copy = try XCTUnwrap(store.inventory.first)
        store.begin(copy, kind: .plant); store.updatePosition(x: 2, y: 2)
        await store.releaseCandidate(); await store.saveDraft()
        XCTAssertEqual(service.bodies.count, 1)
        XCTAssertEqual(service.snapshotCalls, 1, "Fresh committed inventory must avoid a post-save reload")
        XCTAssertEqual(service.catalogueCalls, 0)
        XCTAssertNil(store.pending); XCTAssertNil(store.draft); XCTAssertEqual(store.state, .ready)
        XCTAssertEqual(store.confirmed?.plants.map(\.id), [copy.id])
        XCTAssertFalse(store.inventory.contains { $0.id == copy.id })
        XCTAssertEqual(store.capacity?.plantedPlants, 1)
        await store.refresh()
        XCTAssertEqual(service.snapshotCalls, 2); XCTAssertEqual(service.catalogueCalls, 0)
        XCTAssertNotNil(store.catalogue, "A matching catalogue may be omitted on refresh")
    }

    func testCompactTransformKeepsStoredCopiesAndAvoidsRefreshing() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        service.includesCapacity = true
        let store = try makeStore(service)
        await store.start()
        let plant = try XCTUnwrap(store.inventory.first)
        store.begin(plant, kind: .plant)
        store.updatePosition(x: 2, y: 2)
        await store.releaseCandidate()
        let stored = store.inventory
        let previousVersion = try XCTUnwrap(store.confirmed?.stateVersion)
        service.compactTransforms = true
        store.begin(try XCTUnwrap(store.confirmed?.plants.first), kind: .move)
        store.updatePosition(x: 3, y: 3)
        await store.releaseCandidate()
        XCTAssertEqual(service.sentInventoryVersions.last, .some(previousVersion))
        XCTAssertEqual(service.snapshotCalls, 1)
        XCTAssertEqual(store.inventory, stored)
        XCTAssertEqual(store.confirmed?.stateVersion, previousVersion + 1)
        XCTAssertEqual(store.confirmed?.plants.first?.placement?.x, 3)
        XCTAssertEqual(store.state, .ready)
    }

    func testLostFreshResponseReplaysThenReadsCurrentSnapshot() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        let store = try makeStore(service)
        await store.start(); store.editing = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        store.updatePosition(x: 2, y: 2); await store.releaseCandidate()
        service.loseNextResponse = true
        await store.saveDraft()
        XCTAssertNotNil(store.pending); XCTAssertEqual(store.state, .unknown)
        await store.retryPending()
        XCTAssertEqual(service.bodies.count, 2)
        XCTAssertEqual(service.bodies[0], service.bodies[1])
        XCTAssertEqual(service.snapshotCalls, 2, "Historical receipts require one current snapshot")
        XCTAssertNil(store.pending); XCTAssertEqual(store.state, .ready)
    }

    func testModernSaveChecksStrategyInTheEditWithoutAPreviewRequest() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        service.current.strategyContext = try XCTUnwrap(GardenStrategyContract.load().cases.first).context
        var plant = try XCTUnwrap(service.fixture.inventory.plants.first)
        plant.gardenSkills = []; plant.gameplayTags = []
        service.pages["first"] = APIInventory(plants: [plant], nextCursor: nil)
        let store = try makeStore(service)
        await store.start(); store.editing = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        store.updatePosition(x: 2, y: 2); await store.releaseCandidate()
        let signature = try XCTUnwrap(store.draftStrategy).signature
        await store.saveDraft()
        let body = try XCTUnwrap(service.bodies.first)
        let request = try JSONDecoder().decode(GardenEditRequest.self, from: body)
        XCTAssertEqual(request.expectedStrategySignature, signature)
        XCTAssertNil(request.expectedStrategyFingerprint)
        XCTAssertEqual(service.snapshotCalls, 1); XCTAssertEqual(service.bodies.count, 1)
        XCTAssertNil(store.pending)
    }

    func testInitialVerifiedSnapshotAvoidsAnotherNetworkRead() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        let response = try await service.snapshot(catalogVersion: nil)
        let initial = try XCTUnwrap(response)
        let store = try makeStore(service)
        await store.start(snapshot: initial)
        XCTAssertEqual(service.snapshotCalls, 1); XCTAssertEqual(service.catalogueCalls, 0)
        XCTAssertEqual(store.state, .ready); XCTAssertFalse(store.showingCached)
    }

    func testUnsentJournalAtRelaunchLoadsCatalogueAfterFreshCommit() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        let journal = MemoryEditJournal()
        let plant = try XCTUnwrap(fixture.inventory.plants.first)
        let request = GardenEditRequest(requestId: UUID(), expectedLayoutVersion: 0,
            catalogVersion: fixture.catalogue.catalogVersion,
            actions: [GardenEditAction(action: .plant, plantId: plant.id, x: 2, y: 2, rotationDegrees: 0)])
        try journal.save(PendingGardenEdit(serverID: service.serverID, userID: fixture.profile.userId,
            gardenID: fixture.emptyGarden.gardenId, body: request.encoded()))
        let store = try makeStore(service, journal: journal)
        await store.start()
        XCTAssertEqual(service.bodies.count, 1, "An unsent journal should commit in one attempt")
        XCTAssertEqual(service.snapshotCalls, 1, "Missing catalogue requires one current snapshot")
        XCTAssertNil(store.pending); XCTAssertEqual(store.state, .ready)
        XCTAssertEqual(store.confirmed?.plants.map(\.id), [plant.id])
    }

    func testConfirmedLevelCapacitySurvivesLaterStaleInventory() async throws {
        let service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service, journal: MemoryEditJournal())
        let initial = APIInventoryCapacity(ownedPlants: 50, plantedPlants: 20, storedPlants: 30,
            plantLimit: 50, plantedLimit: 20, unopenedPacks: 12, packLimit: 50)
        store.applyLevelPlantLimit(60)
        service.pages["first"] = APIInventory(plants: service.fixture.inventory.plants,
            nextCursor: nil, capacity: initial.applyingPlantLimit(75))
        await store.start()
        XCTAssertEqual(store.capacity?.plantLimit, 75)
        service.pages["first"] = APIInventory(plants: service.fixture.inventory.plants,
            nextCursor: nil, capacity: initial)
        await store.refresh()
        store.applyLevelPlantLimit(60)
        XCTAssertEqual(store.capacity?.plantLimit, 75)
        XCTAssertEqual(store.capacity?.ownedPlants, 50)
    }

    func testCompactEditCompletionRefreshesCurrentLayoutWithoutResubmission() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        service.loseNextResponse = true
        store.begin(try XCTUnwrap(fixture.inventory.plants.first), kind: .plant)
        store.updatePosition(x: 2, y: 2)
        await store.releaseCandidate()
        let pending = try XCTUnwrap(store.pending)
        let id = try pending.request.requestId
        service.compactError = RequestRecovery(version: 1, status: "completed", requestId: id,
            operation: "garden_edits", acceptedAt: Date(),
            outcome: .init(gardenId: fixture.emptyGarden.gardenId, controlSequence: nil, visits: nil, tokens: nil), refreshRequired: true)
        let layout = service.current.layoutVersion
        await store.retryPending()
        XCTAssertNil(store.pending)
        XCTAssertEqual(service.current.layoutVersion, layout)
        XCTAssertEqual(store.confirmed?.layoutVersion, layout)
        XCTAssertEqual(service.bodies, [pending.body, pending.body])
    }

    func testConnectedPopupAttractionAndRecoveryPreserveViewportCameraAndImports() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        service.current = fixture.plantResult.garden
        let store = try makeStore(service), catalog = try BundleAssetCatalog()
        await store.start()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ConnectedGardenScreen(store: store, catalog: catalog, active: true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<1500 {
            if let renderer = LiveGardenDiagnostics.shared.renderer, renderer.view.window === window,
               renderer.modelLoadCount == 1, !renderer.isLoading { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let renderer = try XCTUnwrap(LiveGardenDiagnostics.shared.renderer)
        XCTAssertTrue(renderer.view.window === window)
        XCTAssertEqual(renderer.modelLoadCount, 1)
        renderer.zoom(by: 0.8)
        let camera = try XCTUnwrap(renderer.view.scene.anchors.compactMap { $0.findEntity(named: "garden-camera") }.first)
        let bounds = renderer.view.bounds, position = camera.position, rotation = camera.orientation.vector
        let id = try XCTUnwrap(store.confirmed?.plants.first?.id)
        for selected in [id, nil, id] {
            store.selectedID = selected
            service.current.totalAttractionMicroUnits = selected == nil ? "0" : "123000000"
            try store.applyConfirmed(service.current)
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(renderer.view.bounds, bounds)
            XCTAssertEqual(camera.position, position); XCTAssertEqual(camera.orientation.vector, rotation)
            XCTAssertEqual(renderer.modelLoadCount, 1)
            XCTAssertNil(store.candidate); XCTAssertTrue(service.bodies.isEmpty)
        }
        service.failReads = true; await store.refresh()
        XCTAssertNotNil(store.gardenMessage)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(renderer.view.bounds, bounds); XCTAssertEqual(camera.position, position)
        service.failReads = false; await store.refresh()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(store.gardenMessage)
        XCTAssertEqual(renderer.view.bounds, bounds); XCTAssertEqual(camera.orientation.vector, rotation)
        XCTAssertEqual(renderer.modelLoadCount, 1)
        renderer.stop()
    }

    func testInlineRotationKeepsThePlantVisibleAndOnlySavesOnApply() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        service.current = fixture.plantResult.garden
        let store = try makeStore(service), catalog = try BundleAssetCatalog()
        await store.start()
        let plant = try XCTUnwrap(store.confirmed?.plants.first)
        let placement = try XCTUnwrap(plant.placement)
        store.editing = true; store.selectedID = plant.id
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            ConnectedGardenScreen(store: store, catalog: catalog, active: true)
                .environment(\.dynamicTypeSize, .large)
                .transaction { $0.disablesAnimations = true }
                .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<1500 {
            if let renderer = LiveGardenDiagnostics.shared.renderer, renderer.view.window === window,
               renderer.modelLoadCount == 1, !renderer.isLoading, !renderer.view.isHidden { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let renderer = try XCTUnwrap(LiveGardenDiagnostics.shared.renderer)
        defer { renderer.stop() }
        XCTAssertTrue(renderer.view.window === window)
        XCTAssertFalse(renderer.view.isHidden)
        let entity = try XCTUnwrap(renderer.view.scene.anchors.first?.findEntity(named: plant.id.uuidString))
        let camera = try XCTUnwrap(renderer.view.scene.anchors.compactMap { $0.findEntity(named: "garden-camera") }.first)
        let bounds = renderer.view.bounds, cameraPosition = camera.position, cameraRotation = camera.orientation.vector
        let originalRotation = entity.orientation.vector
        store.begin(plant, kind: .rotate); store.updateRotation(189.43)
        store.adultPreview = true // Stale state must never reveal adult artwork while rotating.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(renderer.view.isHidden, "The garden must stay active while the rotation panel is open")
        XCTAssertEqual(renderer.view.bounds, bounds)
        XCTAssertEqual(camera.position, cameraPosition); XCTAssertEqual(camera.orientation.vector, cameraRotation)
        XCTAssertNotEqual(entity.orientation.vector, originalRotation, "The slider's candidate must reach the visible plant")
        XCTAssertEqual(renderer.modelLoadCount, 1)
        XCTAssertEqual(store.confirmed?.plants.first?.placement, placement)
        XCTAssertTrue(service.bodies.isEmpty)
        store.cancelCandidate()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(entity.orientation.vector, originalRotation)
        XCTAssertTrue(service.bodies.isEmpty)
        store.begin(plant, kind: .rotate); store.updateRotation(359.99)
        await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty)
        await store.saveDraft()
        let request = try JSONDecoder().decode(GardenEditRequest.self, from: XCTUnwrap(service.bodies.first))
        let action = try XCTUnwrap(request.actions.first)
        XCTAssertEqual(service.bodies.count, 1)
        XCTAssertEqual(action.action, .rotate); XCTAssertEqual(action.plantId, plant.id)
        XCTAssertNil(action.x); XCTAssertNil(action.y)
        XCTAssertEqual(action.rotationDegrees, Decimal(string: "359.99"))
        XCTAssertEqual(store.confirmed?.plants.first?.placement?.x, placement.x)
        XCTAssertEqual(store.confirmed?.plants.first?.placement?.y, placement.y)
        XCTAssertEqual(store.confirmed?.plants.first?.growthMicroUnits, plant.growthMicroUnits)
    }

    func testConfirmedStorageClearsGardenSelectionEvenWhileTheCopyRemainsOwned() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        service.current = fixture.plantResult.garden
        let store = try makeStore(service)
        await store.start()
        let id = try XCTUnwrap(store.confirmed?.plants.first?.id)
        store.selectedID = id
        XCTAssertEqual(store.selectedPlanted?.id, id)
        let current = service.current
        service.current = APIGarden(gardenId: current.gardenId, width: current.width, depth: current.depth,
            coordinateUnit: current.coordinateUnit, gardenUnitMetres: current.gardenUnitMetres,
            catalogVersion: current.catalogVersion, layoutVersion: current.layoutVersion + 1,
            stateVersion: current.stateVersion + 1, plants: [])
        await store.refresh()
        XCTAssertNil(store.selectedID); XCTAssertNil(store.selectedPlanted)
        XCTAssertNotNil(store.ownedCopy(id)); XCTAssertNil(store.candidate)
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testGardenSelectionResolvesDuplicateCopiesByIdentityWithoutEditing() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let first = try XCTUnwrap(fixture.plantResult.garden.plants.first)
        let placement = try XCTUnwrap(first.placement)
        let second = APIOwnedPlant(plantId: UUID(), speciesId: first.speciesId, variantId: first.variantId,
            growthMicroUnits: "1", growthStage: first.growthStage, modelKey: first.modelKey,
            thumbnailKey: first.thumbnailKey, placement: APIPlacement(gardenId: placement.gardenId,
                x: placement.x + 3, y: placement.y, rotationDegrees: placement.rotationDegrees))
        let garden = fixture.plantResult.garden
        service.current = APIGarden(gardenId: garden.gardenId, width: garden.width, depth: garden.depth,
            coordinateUnit: garden.coordinateUnit, gardenUnitMetres: garden.gardenUnitMetres,
            catalogVersion: garden.catalogVersion, layoutVersion: garden.layoutVersion,
            stateVersion: garden.stateVersion, plants: [first, second])
        let store = try makeStore(service)
        await store.start()
        for copy in [first, second] {
            store.selectedID = copy.id
            XCTAssertEqual(store.selectedPlanted?.id, copy.id)
            XCTAssertEqual(store.ownedCopy(copy.id)?.growthMicroUnits, copy.growthMicroUnits)
            XCTAssertEqual(store.render(try XCTUnwrap(store.selectedPlanted))?.id, copy.id)
        }
        XCTAssertFalse(store.editing); XCTAssertNil(store.candidate); XCTAssertTrue(service.bodies.isEmpty)
        store.deactivate()
        XCTAssertNil(store.selectedID)
    }

    func testConfirmedGardenRemainsVisitorEligibleDuringReadOnlyRefresh() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(fixture)
        let store = try makeStore(service)
        XCTAssertFalse(store.canPresentVisitors)
        await store.start()
        XCTAssertTrue(store.canPresentVisitors)
        service.pauseRead = true
        let refresh = Task { await store.refresh() }
        for _ in 0..<1000 where service.gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let gate = try XCTUnwrap(service.gate)
        XCTAssertEqual(store.state, .loading)
        XCTAssertTrue(store.canPresentVisitors)
        store.editing = true
        XCTAssertFalse(store.canPresentVisitors)
        store.editing = false
        gate.resume(); service.gate = nil; await refresh.value
        service.failReads = true; await store.refresh()
        XCTAssertFalse(store.canPresentVisitors, "Offline cached viewing must pause active visitors")
    }

    private func makeStore(_ service: EditorTestService, journal: MemoryEditJournal = MemoryEditJournal()) throws -> GardenEditorStore {
        GardenEditorStore(profile: service.fixture.profile, service: service, assets: try BundleAssetCatalog(), journal: journal)
    }

    func testCancelledPlantSwipeStillAppliesConfirmedRead() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        service.current = fixture.plantResult.garden
        service.checkReadCancellation = true
        let swipe = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await store.refresh()
        }
        await swipe.value
        XCTAssertEqual(store.state, .ready)
        XCTAssertEqual(store.confirmed, fixture.plantResult.garden)
        XCTAssertFalse(store.showingCached)
        XCTAssertTrue(store.canReadInventory)
        XCTAssertNil(store.message)
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testPlantReadCancellationKeepsConfirmedStateWithoutFailure() async throws {
        for error in [CancellationError(), URLError(.cancelled)] as [Error] {
            let service = EditorTestService(try EditorContract.load())
            let store = try makeStore(service)
            await store.start()
            let confirmed = store.confirmed
            service.readError = error
            await store.refresh()
            XCTAssertEqual(store.state, .ready)
            XCTAssertEqual(store.confirmed, confirmed)
            XCTAssertTrue(store.canReadInventory)
            XCTAssertFalse(store.showingCached)
            XCTAssertNil(store.message)
            service.readError = nil
            await store.refresh()
            XCTAssertEqual(store.state, .ready)
            XCTAssertNil(store.message)
        }
    }

    func testPlantRefreshFailureRemainsVisibleAndClearsOnSuccess() async throws {
        let service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        service.readError = URLError(.badServerResponse)
        await store.refresh()
        XCTAssertEqual(store.state, .blocked)
        XCTAssertNotNil(store.message)
        XCTAssertTrue(store.showingCached)
        service.readError = nil
        await store.refresh()
        XCTAssertEqual(store.state, .ready)
        XCTAssertNil(store.message)
        XCTAssertFalse(store.showingCached)
    }

    func testPlantRefreshDoesNotPublishAfterAccountDeactivation() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        let confirmed = store.confirmed
        service.current = fixture.plantResult.garden
        service.pauseRead = true
        let refresh = Task { await store.refresh() }
        for _ in 0..<1000 where service.gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let gate = try XCTUnwrap(service.gate)
        store.deactivate()
        gate.resume(); service.gate = nil
        await refresh.value
        XCTAssertEqual(store.state, .blocked)
        XCTAssertEqual(store.confirmed, confirmed)
        XCTAssertFalse(store.isActive)
    }

    func testPlantRefreshBlocksQueuedEditingUntilTheReadCompletes() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        let copy = try XCTUnwrap(store.inventory.first)
        service.pauseRead = true
        let refresh = Task { await store.refresh() }
        for _ in 0..<1000 where service.gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let gate = try XCTUnwrap(service.gate)
        XCTAssertEqual(store.state, .loading)
        XCTAssertFalse(store.canEdit)
        let edit = Task { store.begin(copy, kind: .plant); await store.releaseCandidate() }
        await edit.value
        XCTAssertNil(store.candidate); XCTAssertNil(store.pending)
        XCTAssertTrue(journal.edits.isEmpty); XCTAssertTrue(service.bodies.isEmpty)
        gate.resume(); service.gate = nil
        await refresh.value
        XCTAssertEqual(store.state, .ready)
        XCTAssertTrue(store.canEdit)
    }

    func testBackendWireFixtureMapsOwnershipAssetsAndNestedPlacement() throws {
        let fixture = try EditorContract.load()
        let assets = try BundleAssetCatalog()
        let garden = try fixture.plantResult.garden.rendered(catalogue: fixture.catalogue, assets: assets)
        let plant = try XCTUnwrap(garden.plants.first)
        XCTAssertEqual(plant.id, fixture.inventory.plants.first?.id)
        XCTAssertEqual(plant.x, 3.201, accuracy: 0.000001)
        XCTAssertEqual(plant.y, 4.609, accuracy: 0.000001)
        XCTAssertEqual(plant.rotationDegrees, 35.12, accuracy: 0.000001)
        XCTAssertEqual(plant.assetVersion, "1.0.0")
        _ = try assets.resolve(plant)
        XCTAssertNil(fixture.inventory.plants.first?.placement)
        XCTAssertEqual(fixture.inventory.plants.first?.growthMicroUnits, "0")
        XCTAssertFalse(garden.isSample)
    }

    func testRequestEncodingPreservesNumericPrecisionAndOmitsAbsentFields() throws {
        let fixture = try EditorContract.load()
        let action = GardenEditAction(action: .move, plantId: fixture.plantRequest.actions[0].plantId,
                                      x: Decimal(string: "3.201"), y: Decimal(string: "4.609"))
        let request = GardenEditRequest(requestId: UUID(), expectedLayoutVersion: 1,
                                        catalogVersion: fixture.catalogue.catalogVersion, actions: [action])
        let data = try request.encoded()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let actions = try XCTUnwrap(object["actions"] as? [[String: Any]])
        XCTAssertTrue(actions[0]["x"] is NSNumber)
        XCTAssertNil(actions[0]["rotationDegrees"])
        XCTAssertEqual(try JSONDecoder().decode(GardenEditRequest.self, from: data), request)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("3.201"))
    }

    func testEditCapacityTracksConfirmedPlaceAndStoreWithoutCountingPreview() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.includesCapacity = true
        let store = try makeStore(service)
        await store.start()
        store.editing = true
        let before = try XCTUnwrap(store.capacity)
        let copy = try XCTUnwrap(store.inventory.first)
        store.begin(copy, kind: .plant)
        store.updatePosition(x: 2, y: 2)
        XCTAssertEqual(store.capacity, before, "A preview must not change confirmed capacity")
        await store.releaseCandidate()
        XCTAssertEqual(store.capacity, before)
        XCTAssertEqual(store.editorGarden?.plants.count, before.plantedPlants + 1)
        XCTAssertTrue(service.bodies.isEmpty)
        await store.saveDraft()
        XCTAssertEqual(store.capacity?.ownedPlants, before.ownedPlants)
        XCTAssertEqual(store.capacity?.plantedPlants, before.plantedPlants + 1)
        XCTAssertEqual(store.capacity?.storedPlants, before.storedPlants - 1)
        store.editing = true; store.selectedID = copy.id
        await store.storeSelected()
        await store.saveDraft()
        XCTAssertEqual(store.capacity, before)
        XCTAssertEqual(store.capacity?.plantLimit, 50)
        XCTAssertEqual(store.capacity?.plantedLimit, 20)
    }

    func testPlaceMoveRotateStoreAndReplantKeepTheSameCopy() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        let copy = try XCTUnwrap(store.inventory.first)
        store.begin(copy, kind: .plant)
        store.updatePosition(x: 3.201, y: 4.609)
        await store.releaseCandidate()
        XCTAssertEqual(store.confirmed?.plants.first?.id, copy.id)
        XCTAssertEqual(store.feedback?.kind, .success)
        XCTAssertNil(store.gardenMessage)
        XCTAssertEqual(store.message, "Saved.")
        XCTAssertTrue(store.inventory.isEmpty)
        store.begin(try XCTUnwrap(store.confirmed?.plants.first), kind: .move)
        store.updatePosition(x: 5.001, y: 6.002)
        await store.releaseCandidate()
        XCTAssertEqual(store.confirmed?.plants.first?.placement?.x, Decimal(string: "5.001"))
        store.begin(try XCTUnwrap(store.confirmed?.plants.first), kind: .rotate)
        store.updateRotation(359.99)
        await store.releaseCandidate()
        XCTAssertEqual(store.confirmed?.plants.first?.placement?.rotationDegrees, Decimal(string: "359.99"))
        store.selectedID = copy.id
        await store.storeSelected()
        XCTAssertTrue(store.confirmed?.plants.isEmpty == true)
        XCTAssertEqual(store.inventory.first?.id, copy.id)
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertEqual(store.confirmed?.plants.first?.growthMicroUnits, fixture.inventory.plants.first?.growthMicroUnits)
        XCTAssertEqual(store.confirmed?.plants.first?.id, copy.id)
        XCTAssertEqual(store.confirmed?.layoutVersion, 5)
    }

    func testInvalidAndCancelledCandidatesSendNothing() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        let copy = try XCTUnwrap(store.inventory.first)
        store.begin(copy, kind: .plant); store.updatePosition(x: 0.899, y: 2)
        XCTAssertEqual(store.candidate?.validity, .outOfBounds)
        await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty); XCTAssertTrue(journal.edits.isEmpty)
        store.begin(copy, kind: .plant); store.cancelCandidate()
        await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testLostResponseAndRelaunchReplayIdenticalBytesOnce() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let original = try makeStore(service, journal: journal)
        await original.start()
        service.loseNextResponse = true
        original.begin(try XCTUnwrap(original.inventory.first), kind: .plant)
        await original.releaseCandidate()
        XCTAssertEqual(original.state, .unknown)
        XCTAssertEqual(original.feedback?.kind, .uncertain)
        XCTAssertNotNil(original.gardenMessage)
        XCTAssertFalse(original.canEdit)
        XCTAssertEqual(service.current.layoutVersion, 1)
        let restored = try makeStore(service, journal: journal)
        await restored.start()
        XCTAssertEqual(service.bodies.count, 2)
        XCTAssertEqual(service.bodies[0], service.bodies[1])
        XCTAssertEqual(restored.confirmed?.layoutVersion, 1)
        XCTAssertTrue(journal.edits.isEmpty)
        XCTAssertTrue(restored.canEdit)
    }

    func testJournalFailurePreventsTransmissionAndCorruptionBlocksRefresh() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start(); journal.failSave = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty)
        journal.failLoad = true
        let restored = try makeStore(service, journal: journal)
        await restored.start(); await restored.refresh()
        XCTAssertTrue(restored.recoveryLocked)
        XCTAssertFalse(restored.canEdit)
    }

    func testExpiredTokenKeepsRequestAndReplacementResumesIt() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        service.nextError = APIError(status: 401, code: "invalid_token", message: "Expired")
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertEqual(store.state, .authenticationRequired)
        XCTAssertFalse(journal.edits.isEmpty)
        await store.replaceService(service)
        XCTAssertTrue(store.canEdit)
        XCTAssertEqual(service.bodies[0], service.bodies[1])
    }

    func testDefinitiveRejectionRefreshesWithoutReapplyingCandidate() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        service.nextError = APIError(status: 409, code: "stale_layout", message: "Refresh the garden")
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertNil(store.pending); XCTAssertNil(store.candidate)
        XCTAssertTrue(store.confirmed?.plants.isEmpty == true)
        XCTAssertTrue(store.canEdit)
        XCTAssertEqual(service.bodies.count, 1)
    }

    func testSuccessfulReceiptWithFailedRefreshDoesNotEnableStaleEditing() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        service.failReads = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertNil(store.pending)
        XCTAssertFalse(store.canEdit)
        XCTAssertEqual(store.confirmed?.layoutVersion, 1)
        service.failReads = false; await store.refresh()
        XCTAssertTrue(store.canEdit)
    }

    func testOverlappingSubmissionsAreSerialized() async throws {
        let service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        service.pauseNext = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        let first = Task { await store.releaseCandidate() }
        for _ in 0..<100 where service.gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(store.state, .saving)
        await store.releaseCandidate()
        XCTAssertEqual(service.bodies.count, 1)
        let gate = try XCTUnwrap(service.gate)
        gate.resume(); service.gate = nil
        await first.value
        XCTAssertEqual(store.confirmed?.layoutVersion, 1)
    }

    func testLogoutDuringEditRetainsReceiptRequestUntilTheAccountReturns() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start(); service.pauseNext = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        let pending = Task { await store.releaseCandidate() }
        for _ in 0..<1000 where service.gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let body = try XCTUnwrap(store.pending?.body)
        store.deactivate()
        let gate = try XCTUnwrap(service.gate); gate.resume(); service.gate = nil
        await pending.value
        XCTAssertEqual(store.confirmed?.layoutVersion, 0)
        XCTAssertEqual(store.pending?.body, body)
        let restored = try makeStore(service, journal: journal)
        await restored.start()
        XCTAssertEqual(service.bodies, [body, body])
        XCTAssertNil(restored.pending)
        XCTAssertEqual(restored.confirmed?.layoutVersion, 1)
    }

    func testJournalSeparatesAccountsAndServersAndSurvivesRecreation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("forest-editor-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try EditorContract.load()
        let edit = PendingGardenEdit(serverID: "https://one.test", userID: fixture.profile.userId,
                                     gardenID: fixture.emptyGarden.gardenId, body: try fixture.plantRequest.encoded())
        try PendingGardenEditStore(directory: directory).save(edit)
        let reopened = PendingGardenEditStore(directory: directory)
        XCTAssertEqual(try reopened.load(server: edit.serverID, user: edit.userID)?.body, edit.body)
        XCTAssertNil(try reopened.load(server: "https://two.test", user: edit.userID))
        XCTAssertNil(try reopened.load(server: edit.serverID, user: UUID()))
    }

    func testInventoryPaginationDeduplicatesAndExcludesPlacedCopies() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let first = try XCTUnwrap(fixture.inventory.plants.first)
        let second = APIOwnedPlant(plantId: UUID(), speciesId: first.speciesId, variantId: first.variantId,
                                   growthMicroUnits: "0", growthStage: first.growthStage, modelKey: first.modelKey,
                                   thumbnailKey: first.thumbnailKey, placement: nil)
        service.pages["first"] = APIInventory(plants: [first, first], nextCursor: first.id)
        service.pages[first.id.uuidString] = APIInventory(plants: [first, second, second], nextCursor: nil)
        let store = try makeStore(service)
        await store.start(); await store.loadMore()
        XCTAssertEqual(store.inventory.map(\.id), [first.id, second.id])
        XCTAssertNil(store.nextCursor)
    }

    func testInventoryPrefetchFillsFromSnapshotAndLeavesFurtherPagesManual() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        service.supportsSnapshots = true
        let first = try XCTUnwrap(service.fixture.inventory.plants.first)
        let following = (1..<APIInventory.pageSize).map { _ in
            APIOwnedPlant(plantId: UUID(), speciesId: first.speciesId, variantId: first.variantId,
                growthMicroUnits: "0", growthStage: .sprout, modelKey: first.modelKey,
                thumbnailKey: first.thumbnailKey, placement: nil)
        }
        let last = try XCTUnwrap(following.last)
        service.pages["first"] = APIInventory(plants: [first], nextCursor: first.id)
        service.pages[first.id.uuidString] = APIInventory(plants: following, nextCursor: last.id)

        XCTAssertNil(store.inventoryPrefetchCursor)
        await store.start()
        XCTAssertEqual(store.inventoryPrefetchCursor, first.id)
        store.editing = true
        await store.loadMore()

        XCTAssertEqual(Set(store.storedPlants.map(\.id)), Set(([first] + following).map(\.id)))
        XCTAssertNil(store.inventoryPrefetchCursor)
        XCTAssertEqual(store.nextCursor, last.id)
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testCancelledInventoryReadKeepsCursorWithoutShowingAnError() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        let first = try XCTUnwrap(service.fixture.inventory.plants.first)
        service.pages["first"] = APIInventory(plants: [first], nextCursor: first.id)
        await store.start()
        service.pauseInventory = true
        service.checkReadCancellation = true
        let read = Task { await store.loadMore() }
        for _ in 0..<1000 where service.inventoryGate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let gate = try XCTUnwrap(service.inventoryGate)
        read.cancel()
        gate.resume()
        await read.value

        XCTAssertEqual(store.inventory, [first])
        XCTAssertEqual(store.inventoryPrefetchCursor, first.id)
        XCTAssertFalse(store.inventoryLoading)
        XCTAssertNil(store.feedback)
    }

    func testReadOnlyPaginationWorksWhileActivityBlocksEditing() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        let first = try XCTUnwrap(service.fixture.inventory.plants.first)
        let next = APIOwnedPlant(plantId: UUID(), speciesId: first.speciesId, variantId: first.variantId,
            growthMicroUnits: "0", growthStage: first.growthStage, modelKey: first.modelKey, thumbnailKey: first.thumbnailKey, placement: nil)
        service.pages["first"] = APIInventory(plants: [first], nextCursor: first.id)
        service.pages[first.id.uuidString] = APIInventory(plants: [first, next], nextCursor: nil)
        await store.start(); store.activityBlocked = true
        XCTAssertFalse(store.canEdit); XCTAssertTrue(store.canReadInventory)
        await store.loadMore()
        XCTAssertEqual(Set(store.inventory.map(\.id)), Set([first.id, next.id]))
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testInventoryPageCannotMergeAfterRefreshInvalidatesItsCursor() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        let first = try XCTUnwrap(service.fixture.inventory.plants.first)
        let stale = APIOwnedPlant(plantId: UUID(), speciesId: first.speciesId, variantId: first.variantId,
            growthMicroUnits: "0", growthStage: first.growthStage, modelKey: first.modelKey, thumbnailKey: first.thumbnailKey, placement: nil)
        service.pages["first"] = APIInventory(plants: [first], nextCursor: first.id)
        service.pages[first.id.uuidString] = APIInventory(plants: [stale], nextCursor: nil)
        await store.start(); service.pauseInventory = true
        let read = Task { await store.loadMore() }
        for _ in 0..<1000 where service.inventoryGate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let gate = try XCTUnwrap(service.inventoryGate)
        await store.refresh(); gate.resume(); await read.value
        XCTAssertEqual(store.inventory.map(\.id), [first.id]); XCTAssertEqual(store.nextCursor, first.id)
        XCTAssertTrue(service.bodies.isEmpty)
    }

    func testDoneDuringActivityPreflightDoesNotSubmitTheCancelledEdit() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start(); store.editing = true
        var gate: CheckedContinuation<Bool, Never>?
        store.prepareMembershipChange = { await withCheckedContinuation { gate = $0 } }
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        let save = Task { await store.saveDraft() }
        for _ in 0..<1000 where gate == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        let continuation = try XCTUnwrap(gate)
        store.endEditing(); continuation.resume(returning: true); await save.value
        XCTAssertTrue(service.bodies.isEmpty); XCTAssertNil(store.pending); XCTAssertNil(store.candidate)
        XCTAssertFalse(store.editing)
    }

    func testActivityPreflightMayClearPreviewWithoutCancellingTheSubmittedIntent() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start()
        store.prepareMembershipChange = {
            XCTAssertTrue(store.beginActivityOperation()); store.endActivityOperation(); return true
        }
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertEqual(service.bodies.count, 1); XCTAssertEqual(store.confirmed?.plants.count, 1)
    }

    func testDonePreservesUnknownRequestAndRetryUsesTheSameBytes() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start(); store.editing = true; service.loseNextResponse = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant); await store.releaseCandidate()
        await store.saveDraft()
        let saved = try XCTUnwrap(store.pending)
        store.endEditing()
        XCTAssertEqual(store.pending?.body, saved.body); XCTAssertFalse(store.editing)
        await store.retryPending()
        XCTAssertEqual(service.bodies.count, 2); XCTAssertEqual(service.bodies[0], service.bodies[1])
        XCTAssertEqual(service.receipts.count, 1); XCTAssertNil(store.pending)
    }

    func testReplayReceiptCannotHideNewerServerLayout() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let journal = MemoryEditJournal()
        // Use the same journal for the relaunch, just as the file-backed implementation does.
        let original = try makeStore(service, journal: journal)
        await original.start(); service.loseNextResponse = true
        original.begin(try XCTUnwrap(original.inventory.first), kind: .plant)
        await original.releaseCandidate()
        let plant = try XCTUnwrap(service.current.plants.first)
        let changed = APIOwnedPlant(plantId: plant.id, speciesId: plant.speciesId, variantId: plant.variantId,
                                    growthMicroUnits: plant.growthMicroUnits, growthStage: plant.growthStage,
                                    modelKey: plant.modelKey, thumbnailKey: plant.thumbnailKey,
                                    placement: APIPlacement(gardenId: service.current.gardenId, x: 7, y: 7, rotationDegrees: 90))
        service.current = APIGarden(gardenId: service.current.gardenId, width: service.current.width,
                                    depth: service.current.depth, coordinateUnit: "garden_unit", gardenUnitMetres: 1,
                                    catalogVersion: fixture.catalogue.catalogVersion, layoutVersion: 2, stateVersion: 2, plants: [changed])
        let restored = try makeStore(service, journal: journal)
        await restored.start()
        XCTAssertEqual(restored.confirmed?.layoutVersion, 2)
        XCTAssertEqual(restored.confirmed?.plants.first?.placement?.x, 7)
        XCTAssertNil(restored.pending)
    }

    func testReceiptCleanupFailureRetainsRequestUntilItCanBeReplayed() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start(); journal.failRemove = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertNotNil(store.pending)
        journal.failRemove = false; await store.retryPending()
        XCTAssertEqual(service.current.layoutVersion, 1)
        XCTAssertTrue(store.canEdit)
    }

    func testIdempotencyConflictStopsRetriesAndDoesNotDiscardTheRequest() async throws {
        let service = EditorTestService(try EditorContract.load()), journal = MemoryEditJournal()
        let store = try makeStore(service, journal: journal)
        await store.start()
        service.nextError = APIError(status: 409, code: "idempotency_conflict", message: "Conflict")
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate(); await store.retryPending()
        XCTAssertTrue(store.recoveryLocked)
        XCTAssertNotNil(store.pending)
        XCTAssertEqual(service.bodies.count, 1)
    }

    func testStateOnlyUpdatesDoNotBecomeLayoutPreconditions() async throws {
        let service = EditorTestService(try EditorContract.load())
        let garden = service.current
        service.current = APIGarden(gardenId: garden.gardenId, width: garden.width, depth: garden.depth,
                                    coordinateUnit: garden.coordinateUnit, gardenUnitMetres: garden.gardenUnitMetres,
                                    catalogVersion: garden.catalogVersion, layoutVersion: 0, stateVersion: 99, plants: [])
        let store = try makeStore(service)
        await store.start()
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        let request = try JSONDecoder().decode(GardenEditRequest.self, from: XCTUnwrap(service.bodies.first))
        XCTAssertEqual(request.expectedLayoutVersion, 0)
        XCTAssertEqual(store.confirmed?.stateVersion, 100)
        XCTAssertTrue(store.canEdit)
    }

    func testFailedActivityPreflightPreventsMembershipMutation() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start()
        var preflights = 0
        store.prepareMembershipChange = { preflights += 1; return false }
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        XCTAssertEqual(preflights, 1); XCTAssertTrue(service.bodies.isEmpty)
        XCTAssertNil(store.pending); XCTAssertTrue(store.canEdit)
    }

    func testSuccessfulActivityPreflightUsesLatestConfirmedState() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start()
        var preflights = 0
        store.prepareMembershipChange = { preflights += 1; return true }
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        await store.releaseCandidate()
        store.begin(try XCTUnwrap(store.confirmed?.plants.first), kind: .move)
        store.updatePosition(x: 6, y: 6); await store.releaseCandidate()
        XCTAssertEqual(preflights, 1) // A transform-only change does not change membership.
        store.selectedID = store.confirmed?.plants.first?.id
        await store.storeSelected()
        XCTAssertEqual(preflights, 2)
        XCTAssertEqual(service.bodies.count, 3)
    }

    func testStaleCatalogueRefreshesRulesAndRequiresANewEdit() async throws {
        let service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start()
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        let catalog = service.catalogueValue, garden = service.current
        service.catalogueValue = APICatalogue(catalogVersion: "new-rules", isFixture: true,
                                              coordinateUnit: catalog.coordinateUnit, gardenUnitMetres: catalog.gardenUnitMetres,
                                              coordinateDecimalPlaces: 3, rotationDecimalPlaces: 2, species: catalog.species)
        service.current = APIGarden(gardenId: garden.gardenId, width: garden.width, depth: garden.depth,
                                    coordinateUnit: garden.coordinateUnit, gardenUnitMetres: garden.gardenUnitMetres,
                                    catalogVersion: "new-rules", layoutVersion: 0, stateVersion: 0, plants: [])
        service.nextError = APIError(status: 409, code: "stale_catalogue", message: "Refresh the catalogue")
        await store.releaseCandidate()
        XCTAssertEqual(store.catalogue?.catalogVersion, "new-rules")
        XCTAssertNil(store.candidate)
        XCTAssertEqual(service.bodies.count, 1)
        XCTAssertTrue(store.canEdit)
    }
}

final class PlacementGeometryTests: XCTestCase {
    private struct FixtureFile: Decodable {
        struct Case: Decodable {
            struct Plant: Decodable { let id: String; let x: Decimal; let y: Decimal; let radius: Decimal }
            let name: String; let width: Decimal; let depth: Decimal; let plants: [Plant]; let error: String?
        }
        let cases: [Case]
    }
    func testSharedBackendGeometryFixtures() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "placement-cases", withExtension: "json"))
        let fixture = try JSONDecoder().decode(FixtureFile.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixture.cases.count, 12)
        for item in fixture.cases {
            let circles = try item.plants.map {
                PlacementCircle(id: UUID(), x: try PlacementGeometry.units($0.x), y: try PlacementGeometry.units($0.y),
                                radius: try PlacementGeometry.units($0.radius))
            }
            let result = try PlacementGeometry.validate(width: PlacementGeometry.units(item.width),
                                                        depth: PlacementGeometry.units(item.depth), circles: circles)
            let expected: PlacementValidity = item.error == nil ? .valid : (item.error == "out_of_bounds" ? .outOfBounds : .overlap)
            XCTAssertEqual(result, expected, item.name)
        }
    }
    func testCanonicalPrecisionWrappingAndOverflowBounds() throws {
        XCTAssertEqual(PlacementGeometry.canonical(3.20149), Decimal(string: "3.201"))
        XCTAssertEqual(PlacementGeometry.rotation(359.999), 0)
        XCTAssertEqual(PlacementGeometry.rotation(-0.01), Decimal(string: "359.99"))
        XCTAssertNil(PlacementGeometry.canonical(.nan))
        XCTAssertThrowsError(try PlacementGeometry.units(Decimal(string: "3.2011")!))
        let large = PlacementCircle(id: UUID(), x: 500_000_000, y: 500_000_000, radius: 999_999_999)
        XCTAssertEqual(PlacementGeometry.validate(width: 999_999_999, depth: 999_999_999, circles: [large]), .outOfBounds)
    }
}


extension GardenEditorTests {
    func testDraftApplyUndoRedoAndNetZeroNeverSendRequests() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start(); store.editing = true
        let plant = try XCTUnwrap(store.inventory.first)
        store.begin(plant, kind: .plant); store.updatePosition(x: 2, y: 2)
        await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty); XCTAssertTrue(store.hasDraftChanges)
        XCTAssertTrue(store.confirmed?.plants.isEmpty == true)
        XCTAssertEqual(store.editorGarden?.plants.map(\.id), [plant.id])
        XCTAssertTrue(store.storedPlants.isEmpty)
        store.undoDraft()
        XCTAssertFalse(store.hasDraftChanges); XCTAssertEqual(store.storedPlants.map(\.id), [plant.id])
        store.redoDraft()
        XCTAssertTrue(store.hasDraftChanges)
        store.selectedID = plant.id; await store.storeSelected()
        XCTAssertFalse(store.hasDraftChanges); XCTAssertTrue(service.bodies.isEmpty)
        XCTAssertFalse(store.canSaveDraft)
    }
    func testDraftNormalizesRepeatedChangesAndSavesOneBatch() async throws {
        let service = EditorTestService(try EditorContract.load()), store = try makeStore(service)
        await store.start(); store.editing = true
        let plant = try XCTUnwrap(store.inventory.first)
        store.begin(plant, kind: .plant); store.updatePosition(x: 2, y: 2); await store.releaseCandidate()
        store.begin(try XCTUnwrap(store.ownedCopy(plant.id)), kind: .move)
        store.updatePosition(x: 4.321, y: 5.678); await store.releaseCandidate()
        store.begin(try XCTUnwrap(store.ownedCopy(plant.id)), kind: .rotate)
        store.updateRotation(45.67); await store.releaseCandidate()
        XCTAssertTrue(service.bodies.isEmpty)
        await store.saveDraft()
        let request = try JSONDecoder().decode(GardenEditRequest.self, from: XCTUnwrap(service.bodies.first))
        XCTAssertEqual(request.actions.count, 1); XCTAssertEqual(request.actions[0].action, .plant)
        XCTAssertEqual(request.actions[0].x, Decimal(string: "4.321"))
        XCTAssertEqual(request.actions[0].rotationDegrees, Decimal(string: "45.67"))
        XCTAssertFalse(store.editing); XCTAssertNil(store.draft); XCTAssertNil(store.pending)
    }
    func testStorageSalesRemoveCopiesWithoutUndoingOtherDraftChanges() async throws {
        let service = EditorTestService(try EditorContract.load())
        service.supportsSnapshots = true
        let item = APIOwnedItem(ownedItemId: UUID(), itemId: "test-lantern", definitionVersion: 1,
            displayName: "Lantern", description: "", rarity: "common", assetVersion: "1",
            modelKey: "lantern", thumbnailKey: "lantern", clearanceRadius: 0.25, placement: nil)
        service.storedItems = [item]
        let store = try makeStore(service)
        await store.start(); store.editing = true
        let plant = try XCTUnwrap(store.storedPlants.first)
        XCTAssertTrue(store.canSellFromStorage(plant.id))
        XCTAssertTrue(store.canSellFromStorage(item.id))

        store.begin(plant, kind: .plant); store.updatePosition(x: 2, y: 2)
        await store.releaseCandidate()
        store.selectedID = plant.id; await store.storeSelected()
        store.beginItem(item, action: "place"); store.updatePosition(x: 3, y: 3)
        await store.releaseCandidate()
        store.undoDraft()
        XCTAssertTrue(store.canUndoDraft)
        XCTAssertTrue(store.canRedoDraft)

        service.pages["first"] = APIInventory(plants: [], nextCursor: nil, capacity: nil)
        service.current.stateVersion += 1
        await store.applyInventoryReceipt(APICollectionReceipt(requestId: UUID(), tokenBalance: "100",
            economyVersion: 1, saleId: UUID(), plantId: plant.id))
        XCTAssertTrue(store.storedPlants.isEmpty)
        XCTAssertFalse(store.canUndoDraft)
        store.redoDraft()
        XCTAssertEqual(store.editorGarden?.items?.map(\.id), [item.id])

        await store.storeItem(item)
        store.undoDraft()
        store.undoDraft()
        XCTAssertTrue(store.canRedoDraft)
        service.storedItems = []
        service.current.stateVersion += 1
        await store.applyInventoryReceipt(APICollectionReceipt(requestId: UUID(), tokenBalance: "125",
            economyVersion: 2, saleId: UUID(), ownedItemId: item.id))
        XCTAssertTrue(store.storedItems.isEmpty)
        XCTAssertFalse(store.canRedoDraft)
        XCTAssertFalse(store.hasDraftChanges)
    }
    func testStorageSaleRequiresAConfirmedMoveToStorage() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(fixture)
        service.current = fixture.plantResult.garden
        let store = try makeStore(service)
        await store.start(); store.editing = true
        let plant = try XCTUnwrap(store.confirmed?.plants.first)
        store.selectedID = plant.id; await store.storeSelected()
        XCTAssertEqual(store.ownedCopy(plant.id)?.placement, nil)
        XCTAssertFalse(store.canSellFromStorage(plant.id))
    }
    func testDraftSurvivesBackgroundAndRejectsAnExternalLayoutChange() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let store = try makeStore(service)
        await store.start(); store.editing = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        store.updatePosition(x: 2, y: 2); await store.releaseCandidate()
        store.endEditing(); XCTAssertTrue(store.hasDraftChanges)
        store.editing = true; XCTAssertEqual(store.editorGarden?.plants.count, 1)
        service.current = fixture.plantResult.garden
        await store.refresh()
        XCTAssertTrue(store.draftConflict); XCTAssertFalse(store.canSaveDraft)
        await store.saveDraft(); XCTAssertTrue(service.bodies.isEmpty)
        store.resetDraft(); XCTAssertFalse(store.draftConflict); XCTAssertFalse(store.hasDraftChanges)
    }
    func testDraftPersistsSeparatelyFromConfirmedCacheAndPendingRequests() async throws {
        let fixture = try EditorContract.load(), service = EditorTestService(try EditorContract.load())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = AccountDiskStore(directory: directory), journal = MemoryEditJournal()
        let store = GardenEditorStore(profile: fixture.profile, service: service, assets: try BundleAssetCatalog(), journal: journal, cache: disk)
        await store.start(); store.editing = true
        store.begin(try XCTUnwrap(store.inventory.first), kind: .plant)
        store.updatePosition(x: 2, y: 2); await store.releaseCandidate(); store.endEditing()
        let restored = GardenEditorStore(profile: fixture.profile, service: service, assets: try BundleAssetCatalog(), journal: journal, cache: disk)
        await restored.start()
        XCTAssertTrue(restored.hasDraftChanges); XCTAssertFalse(restored.editing)
        XCTAssertTrue(restored.confirmed?.plants.isEmpty == true); XCTAssertNil(restored.pending)
        restored.editing = true; XCTAssertEqual(restored.editorGarden?.plants.count, 1)
        restored.discardDraft()
        XCTAssertNil(try disk.load(GardenDraftSession.self, kind: "garden-draft", server: service.serverID, user: fixture.profile.userId))
    }
}
