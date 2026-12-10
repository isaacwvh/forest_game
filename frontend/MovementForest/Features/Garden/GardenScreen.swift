import SwiftUI

@MainActor
struct GardenScreen: View {
    @ObservedObject var store: GardenStore
    let catalog: any AssetCatalogProviding
    var active: Bool
    @StateObject private var renderSession = GardenRenderSession()
    private var renderer: RealityGardenRenderer { renderSession.renderer }
    @AppStorage(GardenRenderPolicy.gardenAnimationsEnabledKey) private var gardenAnimationsEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var visible = false
    @State private var selectedPlant: GardenPlant?
    @State private var informationPresented = false
    @State private var errorsPresented = false
    private var presenting: Bool { selectedPlant != nil || informationPresented || errorsPresented }

    var body: some View {
        Group {
            if let garden = store.garden {
                GardenViewportLayout(compact: false) {
                    GardenSceneView(renderer: renderer, garden: garden, catalog: catalog,
                        motionEnabled: !reduceMotion, gardenAnimationsEnabled: gardenAnimationsEnabled,
                        active: active && visible && phase == .active && !presenting)
                } status: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(garden.isSample ? "Sample garden" : garden.title).font(.system(.subheadline, design: .serif))
                            Spacer(minLength: 8)
                            GardenActionButton(title: "Garden info", symbol: "info.circle", identifier: "garden.info") { informationPresented = true }
                                .gardenOverlayTarget()
                        }
                        if renderer.isLoading { GardenStatusLine(message: "Loading plants…", showsProgress: true) }
                        if !renderer.errors.isEmpty {
                            Button { errorsPresented = true } label: {
                                Label("Some plants need attention", systemImage: "exclamationmark.triangle").frame(minHeight: 44)
                            }.buttonStyle(.journalSecondary).gardenOverlayTarget()
                        }
                    }.padding(12).foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
                } controls: {
                    if let selected = garden.plants.first(where: { $0.id == renderer.selectedPlantID }) {
                        GardenSelectionPopup(name: selected.speciesId.capitalized, variant: selected.variantId.capitalized,
                            rarity: SamplePlantPresentation.rarities[selected.speciesId],
                            stage: selected.growthStage.title, close: { renderer.dismissSelection() },
                            details: { selectedPlant = selected }, plant: selected, catalog: catalog, isSample: garden.isSample)
                    }
                }
                .onPreferenceChange(GardenOverlayFrames.self) { renderer.setOverlayFrames($0) }
                .fullScreenCover(item: $selectedPlant) { plant in
                    PlantDetailScreen(plant: plant, catalog: catalog, isSample: garden.isSample)
                        .journalModalBackground()
                }
                .sheet(isPresented: $informationPresented) {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                JournalSectionHeading(title: "Active skills")
                                Text("No active skills in this sample garden.").foregroundStyle(JournalTheme.secondary)
                            }.padding(20)
                        }.navigationTitle("Garden information")
                            .background(JournalPageBackground().ignoresSafeArea()).foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { informationPresented = false }.buttonStyle(.journalQuiet) } }
                    }
                }
                .sheet(isPresented: $errorsPresented) {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                Text("Some plants couldn’t be displayed. Try loading the artwork again.")
                                Button("Reload plants") { errorsPresented = false; renderer.retry(garden, catalog: catalog) }
                                    .frame(minHeight: 44).buttonStyle(.journalSecondary)
                            }.padding(20)
                        }.navigationTitle("Loading plants")
                            .background(JournalPageBackground().ignoresSafeArea()).foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { errorsPresented = false }.buttonStyle(.journalQuiet) } }
                    }
                }
            } else if store.error != nil {
                RecoveryView(title: "Your garden couldn’t load", message: "Your garden couldn’t load. Please try again.", actionTitle: "Try again") { Task { await store.load() } }
            } else {
                ProgressView("Opening your forest…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Your forest").navigationBarTitleDisplayMode(.inline)
        .preference(key: EntryPresentationBlocker.self, value: presenting)
        .onAppear { visible = true; LiveGardenDiagnostics.shared.renderer = renderer }
        .onDisappear { visible = false; renderer.setActive(false) }
    }
}

struct PlantDetailScreen: View {
    let plant: GardenPlant
    let catalog: any AssetCatalogProviding
    let isSample: Bool
    var owned: APIOwnedPlant? = nil
    var catalogue: APICatalogue? = nil
    var onPlace: (() -> Void)? = nil
    var placementDisabled = false
    var collection: CollectionCoordinator? = nil
    var strategyBefore: GardenStrategyEvaluation? = nil
    var strategyAfter: GardenStrategyEvaluation? = nil
    var strategyTitle = "If planted"
    var saleEnabled = true
    @Environment(\.dismiss) private var dismiss
    private var rarity: String? { isSample ? SamplePlantPresentation.rarities[plant.speciesId] : catalogue?.rarity(for: plant.speciesId) }
    private var name: String {
        catalogue?.species.first { $0.speciesId == plant.speciesId }?.displayName ?? plant.speciesId.capitalized
    }
    private var multipliers: [String: Decimal] {
        owned.map { JournalOwnedPlantMetadata.multipliers($0, catalogue: catalogue) } ?? [:]
    }
    private var tags: [String] {
        if isSample { return SamplePlantPresentation.tags[plant.speciesId] ?? [] }
        return owned.map { JournalOwnedPlantMetadata.tags($0, catalogue: catalogue) } ?? []
    }
    var body: some View {
        JournalInspector(title: "Plant details", close: { dismiss() }) {
            VStack(spacing: 10) {
                JournalPlantFrame(rarity: rarity) {
                    JournalPlantImage(plant: plant, catalog: catalog, maximumPixels: 600)
                        .frame(width: 148, height: 148).padding(12)
                }.frame(width: 172)
                PlantNameText(name, rarity: rarity)
                    .font(.system(.largeTitle, design: .serif).weight(.semibold))
                Text(plant.variantId.capitalized).font(.subheadline).foregroundStyle(JournalTheme.secondary)
                if !tags.isEmpty { JournalPlantTagList(tags: tags) }
            }
            JournalGrid(minimumWidth: 52, fixedColumns: owned?.baseAttractionMicroUnits == nil ? 2 : 3) {
                JournalAttribute(title: "Variant", value: plant.variantId.capitalized,
                    explanation: plant.variantId.capitalized, symbol: "leaf")
                JournalRarity(rarity: rarity).frame(maxWidth: .infinity)
                if let attraction = owned?.baseAttractionMicroUnits {
                    JournalAttribute(title: "Base attraction", value: JournalAmount.water(attraction),
                        explanation: "", metric: "attraction")
                }
            }.padding(8).background(JournalTheme.sage.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 8) {
                if let owned = owned {
                    JournalPlantDetailProgress(plant: owned)
                    Text(owned.placement == nil ? "In storage" : "Planted")
                        .font(.caption).foregroundStyle(JournalTheme.secondary)
                        .accessibilityIdentifier("plantDetails.placement")
                } else {
                    Text(plant.growthStage.title).font(.system(.title3, design: .serif).weight(.semibold))
                        .accessibilityIdentifier("plantDetails.stage")
                    Text("Stage \(plant.growthStage.number) of 4").font(.caption).foregroundStyle(JournalTheme.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if owned != nil { JournalPlantMultipliers(multipliers: multipliers) }
            if let owned = owned {
                VStack(alignment: .leading, spacing: 8) {
                    JournalSectionHeading(title: "Garden skills")
                    if let skills = owned.gardenSkills, !skills.isEmpty {
                        ForEach(skills.uniqueSkills) { skill in
                            DisclosureGroup {
                                Text(skill.description).font(.callout).padding(.top, 6)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(skill.name).font(.headline)
                                    Label(owned.placement == nil ? "Inactive in storage" :
                                        plant.growthStage == .adult ? "Fully grown source" : "Requires a fully grown plant",
                                        systemImage: owned.placement != nil && plant.growthStage == .adult ? "leaf" : "lock")
                                        .font(.caption).foregroundStyle(JournalTheme.secondary)
                                }
                            }.padding(12).background(JournalTheme.sage.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                        }
                    } else if owned.gardenSkills != nil {
                        Text("No garden skill").font(.callout).foregroundStyle(JournalTheme.secondary)
                    } else {
                        Text("Skill information unavailable").font(.callout).foregroundStyle(JournalTheme.secondary)
                    }
                }
            }
            if isSample { Text("Sample plant").font(.caption).foregroundStyle(JournalTheme.secondary) }
            if onPlace == nil, saleEnabled, let collection = collection, let owned = owned {
                PlantSaleControls(store: collection, plant: owned, enabled: saleEnabled)
            }
        } footer: {
            if let onPlace = onPlace {
                VStack(spacing: 0) {
                    Divider()
                    GardenActionImpact(title: strategyTitle, before: strategyBefore, after: strategyAfter)
                        .padding(.horizontal, 12).padding(.top, 6)
                    if saleEnabled, let collection = collection, let owned = owned {
                        PlantSaleControls(store: collection, plant: owned, enabled: saleEnabled,
                            onPlace: onPlace, placementDisabled: placementDisabled).padding(14)
                    } else {
                        Button(action: onPlace) {
                            Text("Place").frame(maxWidth: .infinity, minHeight: 44)
                        }
                            .buttonStyle(.journalFeatured).controlSize(.large)
                            .padding(14)
                            .disabled(placementDisabled).accessibilityIdentifier("editor.place")
                    }
                }.background(JournalTheme.paper)
            }
        }
    }
}


@MainActor
struct GardenPlantList: View {
    let garden: GardenSnapshot
    let catalog: any AssetCatalogProviding
    @Environment(\.dismiss) private var dismiss
    @State private var inspecting: GardenPlant?
    var body: some View {
        ScrollView {
            JournalGrid {
                ForEach(garden.plants) { plant in
                    GardenBrowserTile(plant: plant, catalog: catalog, isSample: garden.isSample) {
                        inspecting = plant
                    }
                }
            }.padding(16)
        }.navigationTitle("Garden plants").background(JournalPageBackground().ignoresSafeArea())
            .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.buttonStyle(.journalQuiet) } }
            .fullScreenCover(item: $inspecting) { plant in
                PlantDetailScreen(plant: plant, catalog: catalog, isSample: garden.isSample).journalModalBackground()
            }
    }
}
