import SwiftUI

enum CollectionDestination: String, CaseIterable, Identifiable {
    case exchange = "Shop", catalog = "Catalog", draws = "Packs", milestones = "Milestones", expedition = "Expedition"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .exchange: return "bag"
        case .catalog: return "books.vertical"
        case .draws: return "shippingbox"
        case .milestones: return "checkmark.seal"
        case .expedition: return "map"
        }
    }
}

@MainActor
struct CollectionHostScreen: View {
    @ObservedObject var connection: GardenConnection
    let destination: CollectionDestination
    let assets: any AssetCatalogProviding
    var inventoryEmbedded = false
    var navigate: ((CollectionDestination?) -> Void)? = nil
    var openingChanged: ((Bool) -> Void)? = nil
    var body: some View {
        Group {
            if destination == .expedition {
                ExpeditionHostScreen(connection: connection)
            } else if let store = connection.collection {
                CollectionScreen(store: store, destination: destination, assets: assets, navigate: navigate,
                                 openingChanged: openingChanged, accountSummary: connection.accountSummary,
                                 inventoryEmbedded: inventoryEmbedded).id(store.id)
            } else {
                Text("Connect your account in Settings.")
                    .foregroundStyle(JournalTheme.secondary).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(JournalPageBackground().ignoresSafeArea())
            }
        }.navigationTitle(inventoryEmbedded ? "Inventory" : destination.rawValue).navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct CollectionScreen: View {
    @ObservedObject var store: CollectionCoordinator
    let destination: CollectionDestination
    let assets: any AssetCatalogProviding
    var navigate: ((CollectionDestination?) -> Void)? = nil
    var openingChanged: ((Bool) -> Void)? = nil
    var accountSummary: AccountSummaryStore? = nil
    var inventoryEmbedded = false
    @State private var search = ""
    @State private var rarity = "All"
    @State private var confirmingPack: APIOwnedPack?
    @State private var openingPack: APIOwnedPack?
    @State private var inspectingPack: APIPackDefinition?
    @State private var purchasingOffer: APIExchangeOffer?
    @State private var purchasingItem: APIItemShopOffer?
    @State private var purchaseNotice: ShopPurchaseNotice?
    @State private var shopVisible = false
    @State private var discoveryViewer = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @AccessibilityFocusState private var resultFocused: Bool
    private var catalogueSpecies: [APISpecies] { store.catalogue?.species ?? [] }
    private var hasPackModal: Bool { confirmingPack != nil || openingPack != nil || inspectingPack != nil || purchasingOffer != nil || purchasingItem != nil }
    private var latestOpening: APICollectionReceipt? {
        PackResultPresentation.latestOpening(result: store.state.result, history: store.history)
    }
    var body: some View {
        Group {
            if destination == .catalog { catalogContent }
            else if destination == .milestones { MilestoneTracksScreen(store: store) }
            else { content }
        }
        .overlay(alignment: .top) {
            if destination == .exchange, let notice = purchaseNotice {
                ShopPurchasePopup(notice: notice, close: { purchaseNotice = nil })
                    .padding(.horizontal, 16).padding(.top, 8)
                    .transition(.opacity)
                    .task(id: notice.id) {
                        do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                        guard !Task.isCancelled, purchaseNotice?.id == notice.id else { return }
                        withAnimation(.easeOut(duration: 0.25)) { purchaseNotice = nil }
                    }
            }
        }
        .onAppear { shopVisible = destination == .exchange }
        .onChange(of: destination) { destination in
            purchaseNotice = nil
            shopVisible = destination == .exchange
        }
        .onChange(of: store.state.result?.requestId) { _ in
            // Observe new durable confirmations, never a restored receipt on entry.
            guard shopVisible, destination == .exchange, store.state.pending == nil,
                  let receipt = store.state.result, let notice = ShopPurchaseNotice(receipt: receipt) else { return }
            purchaseNotice = notice
        }
        .refreshable { await refresh() }
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) {
            Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                .buttonStyle(.journalIcon)
                .accessibilityLabel("Refresh collection").disabled(store.busy || store.recoveryLocked)
        } }
        .task(id: destination) {
            store.discovery.endViewing(discoveryViewer)
            if destination == .catalog { store.discovery.beginViewing(discoveryViewer) }
            await refresh(onArrival: true)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active && destination == .catalog { Task { await store.discovery.refresh() } }
            if phase == .active && destination == .exchange { Task { await store.requestShopRefresh() } }
        }
        .task(id: destination) {
            guard destination == .exchange else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                if scenePhase == .active { await store.tickShop() }
            }
        }
        .alert("Open pack?", isPresented: Binding(get: { confirmingPack != nil }, set: { if !$0 { confirmingPack = nil } }), presenting: confirmingPack) { pack in
            Button("Cancel", role: .cancel) { confirmingPack = nil }
            Button("Open") { openingPack = pack; confirmingPack = nil }
        } message: { _ in Text("Saves one sprout to Storage.") }
        .fullScreenCover(item: $openingPack, onDismiss: {
            openingChanged?(false)
            resultFocused = store.state.pending == nil && latestOpening != nil
        }) { pack in
            PackOpeningScreen(store: store, pack: pack, assets: assets)
        }
        .fullScreenCover(item: $inspectingPack) { definition in
            JournalInspector(title: definition.displayName, close: { inspectingPack = nil },
                             closeLabel: "Close pack contents", identifier: "packContents") {
                PackContentsScreen(pack: definition, catalogue: store.catalogue)
            } footer: { EmptyView() }
                .journalModalBackground()
        }
        .fullScreenCover(item: $purchasingOffer) { offer in
            PurchasePackScreen(store: store, offer: offer).journalModalBackground()
        }
        .fullScreenCover(item: $purchasingItem) { offer in
            PurchaseItemScreen(store: store, offer: offer).journalModalBackground()
        }
        .onChange(of: hasPackModal) { openingChanged?($0) }
        .transformPreference(EntryPresentationBlocker.self) { $0 = $0 || hasPackModal }
        .onDisappear {
            // A purchase inspector temporarily covers this same Shop visit.
            if !hasPackModal { shopVisible = false; purchaseNotice = nil }
            openingChanged?(false); store.discovery.endViewing(discoveryViewer)
        }
    }
    private func refresh(onArrival: Bool = false) async {
        let scope: CollectionReadScope
        switch destination {
        case .exchange: scope = .shop
        case .draws: scope = .packs
        case .catalog: scope = .catalog
        case .milestones, .expedition: scope = .home
        }
        async let collection: Void = refreshCollection(scope: scope, onArrival: onArrival)
        async let account: Void? = accountSummary?.refresh()
        if destination == .catalog { await store.discovery.refresh() }
        await collection
        _ = await account
    }
    private func refreshCollection(scope: CollectionReadScope, onArrival: Bool) async {
        if onArrival { await store.refreshOnArrival(scope: scope) }
        else { await store.refresh(scope: scope) }
    }
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let accountSummary = accountSummary, destination == .exchange || destination == .draws {
                    AccountCollectionWallet(account: accountSummary, balance: store.tokenBalance, capacity: store.capacity,
                        showsPlants: destination == .draws, cached: store.refreshFailed)
                } else {
                    CollectionWalletSummary(balance: store.tokenBalance, capacity: store.capacity,
                        showsCapacity: destination == .exchange || destination == .draws,
                        showsPlants: destination == .draws, cached: store.refreshFailed)
                }
                collectionStatus
                switch destination {
                case .milestones: EmptyView()
                case .exchange: exchangeContent
                case .draws: packsContent
                case .catalog, .expedition: EmptyView()
                }
            }.padding(16).padding(.bottom, 20)
        }
        .background(JournalPageBackground().ignoresSafeArea())
        .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
        .toolbar {
            if !inventoryEmbedded { ToolbarItem(placement: .principal) {
                Text(destination.rawValue).font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(JournalTheme.ink)
            } }
        }
    }
    @ViewBuilder private var collectionStatus: some View {
        if let capacity = store.capacity, destination == .exchange || destination == .draws {
            if capacity.packsFull && destination == .exchange {
                Text("Pack storage full. Open a pack to make room.").font(.callout)
            }
            if capacity.plantFull {
                Text("Plant collection full. Sell a stored plant to make room.").font(.callout)
            }
        }
        if store.offers.contains(where: { $0.pack.isFixture }) {
            Text("Development prices and odds").font(.caption).foregroundStyle(JournalTheme.secondary)
        }
        if store.state.pending != nil && store.busy && destination == .exchange {
            ProgressView("Confirming purchase…").tint(JournalTheme.action)
        } else if store.busy && store.tokenBalance == nil {
            ProgressView("Loading collection…").tint(JournalTheme.action)
        }
        if let message = store.message, store.refreshFailed || store.recoveryLocked {
            Text(message).font(.callout).accessibilityIdentifier("collection.status")
        }
        if store.state.pending != nil && !store.busy {
            Text("Awaiting confirmation").font(.callout)
            Button("Retry saved request") { Task { await store.refresh() } }
                .buttonStyle(.journalSecondary)
                .disabled(store.busy).frame(minHeight: 44)
        }
    }
    private var exchangeContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            JournalSectionHeading(title: "Packs")
            if store.offers.isEmpty && (store.tokenBalance != nil || !store.busy) {
                Text("No packs available.").foregroundStyle(JournalTheme.secondary)
            }
            JournalGrid(minimumWidth: 142) {
                ForEach(store.offers) { offer in
                    ExchangeOfferRow(store: store, offer: offer,
                        inspect: { inspectingPack = offer.pack }, purchase: { purchasingOffer = offer })
                }
            }
            if !store.busy, store.refreshFailed || store.recoveryLocked,
               store.exchangeOfferID != nil, store.confirmedExchange == nil, let message = store.exchangeMessage {
                Text(message).font(.callout).accessibilityIdentifier("collection.exchangeFeedback")
            }
            JournalSectionHeading(title: "Decorations")
            if let remaining = store.shopRemaining {
                Text(remaining > 0 ? "Resets in \(Int(remaining) / 3600)h \((Int(remaining) / 60) % 60)m · 00:00 UTC" : "Refreshing today's decorations…")
                    .font(.caption).monospacedDigit()
            }
            if store.itemCapacity?.full == true {
                Text("Item inventory full. Sell a stored item to make room.").font(.callout)
            }
            if store.itemOffers.isEmpty && (store.tokenBalance != nil || !store.busy) {
                Text("No decorations available.").foregroundStyle(JournalTheme.secondary)
            }
            JournalGrid(minimumWidth: 142) {
                ForEach(store.itemOffers.filter { $0.rarity == "common" }) { offer in
                    ItemShopCard(store: store, offer: offer, purchase: { purchasingItem = offer })
                }
            }
            if store.itemOffers.contains(where: { $0.rarity != "common" }) {
                JournalSectionHeading(title: "Featured today")
                JournalGrid(minimumWidth: 142) {
                    ForEach(store.itemOffers.filter { $0.rarity != "common" }) { offer in
                        ItemShopCard(store: store, offer: offer, purchase: { purchasingItem = offer })
                    }
                }
            }
        }
    }
    private var packsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            JournalSectionHeading(title: "Unopened packs")
            if store.packs.isEmpty && (store.tokenBalance != nil || !store.busy) {
                Text("No unopened packs.").foregroundStyle(JournalTheme.secondary)
                Button("Browse Shop") { navigate?(.exchange) }.buttonStyle(.journalSecondary).frame(minHeight: 44)
            }
            JournalGrid(minimumWidth: 142) {
                ForEach(store.packs) { pack in
                    CollectionPackCard(packID: pack.packId,
                        name: store.definitions[pack.definitionID]?.displayName ?? pack.packId,
                        infoID: "collection.contents.\(pack.id)",
                        canInspect: store.definitions[pack.definitionID] != nil,
                        inspect: { inspectingPack = store.definitions[pack.definitionID] }) {
                        Button { confirmingPack = pack } label: {
                            Text("Open").frame(maxWidth: .infinity, minHeight: 44)
                        }.accessibilityLabel("Open pack")
                            .buttonStyle(.journalPrimary)
                            .disabled(!store.canOpenPack).accessibilityIdentifier("collection.open.\(pack.id)")
                    }
                }
            }
            if store.packCursor != nil {
                Button("Load more packs") { Task { await store.loadMore() } }.buttonStyle(.journalSecondary).disabled(store.busy).frame(minHeight: 44)
            }
            Text("Last confirmed result").font(.system(.subheadline, design: .serif).weight(.semibold))
                .foregroundStyle(JournalTheme.secondary).accessibilityAddTraits(.isHeader)
            if let result = latestOpening {
                ReceiptRow(receipt: result, catalogue: store.catalogue, assets: assets)
                    .frame(maxWidth: .infinity).accessibilityFocused($resultFocused)
                Button("Go to Garden") { navigate?(nil) }.buttonStyle(.journalQuiet).frame(minHeight: 44)
            } else {
                Text("No confirmed opening yet.").foregroundStyle(JournalTheme.secondary)
            }
        }
    }

    private var filteredSpecies: [APISpecies] {
        CatalogPresentation.sortedSpecies(catalogueSpecies.filter { species in
            (rarity == "All" || species.rarity == rarity) &&
            (search.isEmpty || (species.displayName + " " + species.variants.map(\.displayName).joined(separator: " "))
                .localizedCaseInsensitiveContains(search))
        })
    }

    private var catalogRarityFilter: some View {
        Menu {
            Picker("Rarity", selection: $rarity) {
                Text("All rarities").tag("All")
                ForEach(Array(Set(catalogueSpecies.compactMap(\.rarity))).sorted {
                    let left = CatalogPresentation.rarityOrder($0), right = CatalogPresentation.rarityOrder($1)
                    return left == right ? $0 < $1 : left < right
                }, id: \.self) {
                    Text($0.capitalized).tag($0)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "diamond")
                Text(rarity == "All" ? "All rarities" : rarity.capitalized)
                Image(systemName: "chevron.down").font(.caption)
            }.padding(.horizontal, 14).frame(minHeight: 44)
                .background(JournalTheme.sage, in: Capsule())
        }.accessibilityLabel("Filter by rarity")
    }

    private var catalogContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CatalogCollectionTracker(catalogue: store.catalogue, discovery: store.discovery)
                JournalSearchField(text: $search)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        CatalogVariantLegend()
                        Spacer(minLength: 8)
                        catalogRarityFilter
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        catalogRarityFilter.frame(maxWidth: .infinity, alignment: .trailing)
                        CatalogVariantLegend()
                    }
                }
                CatalogDiscoveryNotice(discovery: store.discovery)
                if store.busy && store.catalogue == nil { ProgressView("Loading catalog…") }
                if let message = store.message, store.refreshFailed || store.recoveryLocked {
                    Text(message).font(.callout).accessibilityIdentifier("collection.status")
                }
                if store.refreshFailed {
                    Button("Retry refresh") { Task { await refresh() } }.buttonStyle(.journalSecondary).frame(minHeight: 44)
                }
                JournalGrid {
                    ForEach(filteredSpecies, id: \.speciesId) { species in
                        CatalogSpeciesTile(species: species, catalogue: store.catalogue, offers: store.offers,
                                           assets: assets, discovery: store.discovery)
                    }
                }
                if filteredSpecies.isEmpty && (store.catalogue != nil || !store.busy) {
                    Text(catalogueSpecies.isEmpty ? "Refresh to load the plant catalogue." : "No matching plants.")
                        .foregroundStyle(JournalTheme.secondary)
                }
            }.padding(16).padding(.bottom, 20)
        }
        .background(JournalPageBackground().ignoresSafeArea())
        .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Catalog").font(.system(.title2, design: .serif).weight(.semibold)).foregroundStyle(JournalTheme.ink)
            }
        }
    }



}

@MainActor
private struct ExchangeOfferRow: View {
    @ObservedObject var store: CollectionCoordinator
    let offer: APIExchangeOffer
    let inspect: () -> Void
    let purchase: () -> Void
    var body: some View {
        CollectionPackCard(packID: offer.pack.packId, name: offer.pack.displayName,
            price: offer.tokenCost, currency: offer.purchaseCurrency, infoID: "collection.offerContents.\(offer.offerId)", inspect: inspect) {
            Button(action: purchase) {
                Text("Purchase").frame(maxWidth: .infinity, minHeight: 44)
            }.accessibilityLabel("Purchase pack")
                .disabled(!store.canMutate || !store.canAfford(offer, quantity: 1) || !store.canBuy(quantity: 1))
                .buttonStyle(.journalPrimary)
                .accessibilityIdentifier("collection.exchange.\(offer.offerId)")
        }
    }
}

/// Presentation only: receipts and history remain owned by the unchanged coordinator.
enum PackResultPresentation {
    static func latestOpening(result: APICollectionReceipt?, history: [APICollectionReceipt]) -> APICollectionReceipt? {
        (history + [result].compactMap { $0 }).filter { $0.openingId != nil && $0.plant != nil }.max {
            if $0.economyVersion != $1.economyVersion { return $0.economyVersion < $1.economyVersion }
            return ($0.openedAt ?? .distantPast) < ($1.openedAt ?? .distantPast)
        }
    }
}

@MainActor
private struct PurchasePackScreen: View {
    @ObservedObject var store: CollectionCoordinator
    let offer: APIExchangeOffer
    @State private var quantity = 1
    @State private var submitted = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    private var totalCost: String {
        guard let cost = ExactAmount.integer(offer.tokenCost) else { return "Unavailable" }
        return (cost * Decimal(quantity)).formatted()
    }
    var body: some View {
        JournalInspector(title: "Purchase pack?", close: { if !submitted { dismiss() } },
                         closeLabel: "Cancel purchase", identifier: "purchase") {
            CollectionPackArtwork(packID: offer.pack.packId, height: 160)
            Text(offer.pack.displayName).font(.system(.title3, design: .serif).weight(.semibold))
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 16) {
                QuantityLabel(metric: offer.purchaseCurrency, text: "\(offer.tokenCost) per pack").monospacedDigit()
                Stepper("Quantity: \(quantity)", value: $quantity, in: 1...max(1, min(20, store.capacity?.packRoom ?? 20)))
                    .disabled(submitted || !store.canMutate).accessibilityIdentifier("purchase.quantity")
                    .frame(minHeight: 44)
                QuantityLabel(metric: offer.purchaseCurrency, text: "Total: \(totalCost)").monospacedDigit()
                    .font(.headline).accessibilityLabel("Total: \(totalCost) \(offer.purchaseCurrency)")
                if let balance = store.balance(for: offer) {
                    LabeledContent("Available \(offer.purchaseCurrency)", value: balance).monospacedDigit()
                }
                if !store.canAfford(offer, quantity: quantity) {
                    Text("Not enough \(offer.purchaseCurrency)").foregroundStyle(JournalTheme.secondary)
                }
                if !store.canBuy(quantity: quantity) {
                    Text("Pack storage full.").foregroundStyle(JournalTheme.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } footer: {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
            layout { purchaseActions }.padding(16).background(JournalTheme.sage.opacity(0.65))
        }
    }
    @ViewBuilder private var purchaseActions: some View {
        Button("Cancel") { dismiss() }.disabled(submitted)
            .buttonStyle(.journalSecondary)
            .frame(maxWidth: .infinity, minHeight: 44).accessibilityIdentifier("purchase.cancel")
        Button {
            guard !submitted, store.canMutate, store.canAfford(offer, quantity: quantity),
                  store.canBuy(quantity: quantity) else { return }
            submitted = true
            let count = quantity
            dismiss()
            Task { await store.exchange(offer, quantity: count) }
        } label: {
            Text("Purchase").frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.journalFeatured)
            .disabled(submitted || !store.canMutate || !store.canAfford(offer, quantity: quantity) || !store.canBuy(quantity: quantity))
            .accessibilityIdentifier("purchase.confirm")
    }
}

struct PackContentsScreen: View {
    let pack: APIPackDefinition
    var catalogue: APICatalogue? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(pack.rarities) { pool in
                raritySection(pool)
            }
        }.foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
    }
    private func raritySection(_ pool: APIRarityPool) -> some View {
        let species = pack.speciesOdds.filter { $0.rarity == pool.rarity }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                PlantNameText(pool.rarity.capitalized, rarity: pool.rarity, announcesRarity: false)
                    .font(.system(.title3, design: .serif).weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(pack.probability(pool)).font(.subheadline.weight(.medium)).monospacedDigit()
            }.accessibilityElement(children: .combine)
            ForEach(species) { odds in
                CollectionOddsDetails(odds: odds, catalogue: catalogue)
            }
        }
    }
}

struct SpeciesOddsView: View {
    let odds: SpeciesDrawOdds
    var body: some View {
        DisclosureGroup {
            CollectionOddsDetails(odds: odds).padding(.top, 8)
        } label: {
            PlantNameText(odds.speciesId.capitalized, rarity: odds.rarity, announcesRarity: false)
        }.frame(minHeight: 44).padding(.vertical, 4)
            .accessibilityIdentifier("pack.species.\(odds.rarity).\(odds.speciesId)")
    }
}

struct CatalogRow: Identifiable {
    let species: APISpecies
    let variant: APIVariant
    var id: String { species.speciesId + "/" + variant.variantId }
    func plant(_ stage: GrowthStage) -> GardenPlant {
        GardenPlant(id: UUID(), speciesId: species.speciesId, variantId: variant.variantId,
                    assetVersion: variant.assetCatalogVersion, growthStage: stage, x: 0, y: 0, rotationDegrees: 0)
    }
}


private struct CatalogDiscoveryNotice: View {
    @ObservedObject var discovery: CatalogDiscoveryStore
    var body: some View {
        if discovery.failed {
            VStack(alignment: .leading, spacing: 6) {
                Text(discovery.snapshot == nil ? "Discovery unavailable" : "Last confirmed discovery")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Retry discovery") { Task { await discovery.refresh() } }
                    .buttonStyle(.journalSecondary).disabled(discovery.refreshing).frame(minHeight: 44)
            }
        } else if discovery.snapshot == nil && discovery.refreshing {
            ProgressView("Loading discovery…")
        } else if discovery.showsSavedDiscovery {
            Text("Last confirmed discovery").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct CatalogSpeciesTile: View {
    let species: APISpecies
    let catalogue: APICatalogue?
    let offers: [APIExchangeOffer]
    let assets: any AssetCatalogProviding
    @ObservedObject var discovery: CatalogDiscoveryStore
    @ScaledMetric(relativeTo: .headline) private var nameHeight: CGFloat = 24
    private var portraitVariant: APIVariant? {
        CatalogPresentation.portraitVariant(species, discovered: discovery.snapshot?.keys ?? [])
    }
    private var portraitStatus: String {
        guard let variant = portraitVariant ?? species.variants.first else { return "Artwork unavailable" }
        return discovery.status(species: species.speciesId, variant: variant.variantId, stage: .sprout)
    }
    var body: some View {
        JournalPlantFrame(rarity: species.rarity) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    NavigationLink {
                        CatalogSpeciesScreen(species: species, catalogue: catalogue, offers: offers, assets: assets, discovery: discovery)
                    } label: {
                        VStack(spacing: 6) {
                            Group {
                                if let variant = portraitVariant ?? species.variants.first {
                                    CatalogPlantArtwork(plant: CatalogRow(species: species, variant: variant).plant(.sprout), catalog: assets,
                                        revealed: discovery.revealed(species: species.speciesId, variant: variant.variantId, stage: .sprout))
                                } else {
                                    Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(JournalTheme.secondary)
                                }
                            }.frame(height: 100).frame(maxWidth: .infinity).padding(8)
                                .background(JournalTheme.sage.opacity(0.45))
                            PlantNameText(species.displayName, rarity: species.rarity, announcesRarity: false)
                                .font(.system(.headline, design: .serif))
                                .lineLimit(1).minimumScaleFactor(0.65).frame(height: nameHeight)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 6)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("\(species.displayName), \(species.rarity?.capitalized ?? "Rarity unavailable"), \(portraitStatus)")
                        .accessibilityHint("Open plant details")
                        .accessibilityIdentifier("catalog.species.\(species.speciesId)")
                    if !species.variants.isEmpty {
                        CatalogVariantStrip(species: species, catalogVersion: catalogue?.catalogVersion, discovery: discovery)
                    }
                }
                JournalRarity(rarity: species.rarity)
            }.clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }
}

private struct CatalogSpeciesScreen: View {
    let species: APISpecies
    let catalogue: APICatalogue?
    let offers: [APIExchangeOffer]
    let assets: any AssetCatalogProviding
    @ObservedObject var discovery: CatalogDiscoveryStore
    @State private var variantID = "standard"
    @State private var discoveryViewer = UUID()
    @Environment(\.scenePhase) private var scenePhase
    private var variants: [APIVariant] { CatalogPresentation.sortedVariants(species.variants) }
    var body: some View {
        if let variant = variants.first(where: { $0.variantId == variantID }) ?? variants.first {
            CatalogDetailScreen(row: CatalogRow(species: species, variant: variant), catalogue: catalogue,
                                offers: offers, assets: assets, discovery: discovery, variantID: $variantID)
                .navigationTitle(species.displayName)
                .task {
                    variantID = variant.variantId
                    discovery.beginViewing(discoveryViewer)
                    await discovery.refresh()
                }
                .onDisappear { discovery.endViewing(discoveryViewer) }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { Task { await discovery.refresh() } }
                }
                .toolbar { ToolbarItem(placement: .principal) {
                    PlantNameText(species.displayName, rarity: species.rarity).font(.system(.title2, design: .serif).weight(.semibold))
                } }
        } else { Text("No variants available.") }
    }
}

private struct CatalogDetailScreen: View {
    let row: CatalogRow
    let catalogue: APICatalogue?
    let offers: [APIExchangeOffer]
    let assets: any AssetCatalogProviding
    @ObservedObject var discovery: CatalogDiscoveryStore
    @Binding var variantID: String
    @Environment(\.dynamicTypeSize) private var textSize
    private var variants: [APIVariant] { CatalogPresentation.sortedVariants(row.species.variants) }
    private func profile(_ kind: String) -> APICatalogueProfile? {
        let fallback: APIProfileReference?
        switch kind {
        case "growth": fallback = row.species.defaultProfiles?.growth
        case "behaviour": fallback = row.species.defaultProfiles?.behaviour
        default: fallback = row.species.defaultProfiles?.attraction
        }
        let override: APIProfileReference? = row.variant.profileOverrides?[kind] ?? nil
        guard let reference = override ?? fallback else { return nil }
        return catalogue?.profiles?[kind]?.first { $0.id == reference.id && $0.version == reference.version }
    }
    private func amount(_ kind: String, stage: GrowthStage) -> String {
        let values = kind == "growth" ? profile(kind)?.thresholdsMicroUnits : profile(kind)?.stageAttractionMicroUnits
        guard let raw = values?[stage.rawValue] else { return "Unavailable" }
        return JournalAmount.water(raw)
    }
    private var multipliers: [String: Decimal] { profile("behaviour")?.metricMultipliers ?? [:] }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                JournalPlantFrame(rarity: row.species.rarity) {
                    CatalogPlantArtwork(plant: row.plant(.sprout), catalog: assets,
                        revealed: discovery.revealed(species: row.species.speciesId, variant: row.variant.variantId, stage: .sprout),
                        maximumPixels: 600)
                        .frame(width: 148, height: 148).padding(12)
                }.frame(width: 172)
                    .accessibilityLabel("\(row.variant.displayName) \(row.species.displayName), sprout, \(discovery.status(species: row.species.speciesId, variant: row.variant.variantId, stage: .sprout))")
                variantPicker
                if let tags = profile("attraction")?.gameplayTags, !tags.isEmpty {
                    JournalPlantTagList(tags: tags)
                }
                JournalGrid(minimumWidth: 76, fixedColumns: 3) {
                    JournalAttribute(title: "Variant", value: row.variant.displayName,
                        explanation: row.variant.displayName, symbol: "leaf")
                    JournalRarity(rarity: row.species.rarity).frame(maxWidth: .infinity)
                    JournalAttribute(title: "Clearance radius",
                        value: row.species.clearanceRadius.formatted(.number.precision(.fractionLength(2...3))),
                        explanation: "\(row.species.clearanceRadius.formatted()) garden units",
                        symbol: "scope")
                }.padding(8).background(JournalTheme.sage.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
                if let description = CatalogSpeciesCopy.description(for: row.species) {
                    Text(description).font(.body).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("catalog.description")
                }
                CatalogDiscoveryNotice(discovery: discovery)
                VStack(alignment: .leading, spacing: 8) {
                    JournalSectionHeading(title: "Growth stages")
                    stageGrid
                }
                JournalPlantMultipliers(multipliers: multipliers)
                VStack(alignment: .leading, spacing: 8) {
                    JournalSectionHeading(title: "Garden skills")
                    if let skills = profile("behaviour")?.gardenEffects, !skills.isEmpty {
                        ForEach(skills.uniqueSkills) { skill in
                            DisclosureGroup {
                                Text(skill.description).font(.callout).padding(.top, 6)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(skill.name).font(.headline)
                                    Label("Active when adult and planted", systemImage: "lock")
                                        .font(.caption).foregroundStyle(JournalTheme.secondary)
                                }
                            }.padding(12).background(JournalTheme.sage.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                        }
                    } else if profile("behaviour") != nil {
                        Text("No garden skill").font(.callout).foregroundStyle(JournalTheme.secondary)
                    } else {
                        Text("Skill information unavailable").font(.callout).foregroundStyle(JournalTheme.secondary)
                    }
                }
                DisclosureGroup("Pack probabilities") {
                    VStack(alignment: .leading, spacing: 12) {
                        let packs = offers.filter { $0.pack.speciesOdds.contains { $0.speciesId == row.species.speciesId } }
                        if packs.isEmpty { Text("Pack probabilities unavailable.").font(.callout) }
                        ForEach(packs) { offer in
                            DisclosureGroup(offer.pack.displayName) {
                                ForEach(offer.pack.speciesOdds.filter { $0.speciesId == row.species.speciesId }) {
                                    SpeciesOddsView(odds: $0)
                                }
                            }
                        }
                    }.padding(.top, 10)
                }.padding(12).background(JournalTheme.sage.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            }.padding(18).padding(.bottom, 20)
        }.background(JournalPageBackground().ignoresSafeArea())
            .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
    }
    private var variantPicker: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(variants, id: \.variantId) { variant in
                    Button { variantID = variant.variantId } label: {
                        Text(variant.displayName).font(.subheadline.weight(.medium))
                            .fixedSize().padding(.horizontal, 12).frame(minHeight: 44)
                            .foregroundStyle(variantID == variant.variantId ? JournalTheme.paper : JournalTheme.ink)
                            .background(variantID == variant.variantId ? JournalTheme.action : Color.clear, in: Capsule())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(variantID == variant.variantId ? [.isSelected] : [])
                        .accessibilityIdentifier("catalog.variant.\(variant.variantId)")
                }
            }.padding(4).background(JournalTheme.sage, in: Capsule())
            Picker("Variant", selection: $variantID) {
                ForEach(variants, id: \.variantId) { Text($0.displayName).tag($0.variantId) }
            }.pickerStyle(.menu).frame(minHeight: 44)
        }
    }
    @ViewBuilder private var stageGrid: some View {
        if textSize.isAccessibilitySize {
            VStack(spacing: 10) { ForEach(GrowthStage.allCases) { stageCell($0) } }
        } else if textSize >= .xxLarge {
            twoColumnStages
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(GrowthStage.allCases) { stageCell($0).frame(width: 80) }
                }.fixedSize(horizontal: true, vertical: false)
                twoColumnStages
            }
        }
    }
    private var twoColumnStages: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 10) {
            ForEach(GrowthStage.allCases) { stageCell($0) }
        }
    }
    private func stageCell(_ stage: GrowthStage) -> some View {
        let revealed = discovery.revealed(species: row.species.speciesId, variant: row.variant.variantId, stage: stage)
        let status = discovery.status(species: row.species.speciesId, variant: row.variant.variantId, stage: stage)
        return VStack(spacing: 4) {
            Text(stage == .young ? "Young" : stage.title)
                .font(.system(.caption, design: .serif).weight(.semibold))
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
            ZStack(alignment: .bottomTrailing) {
                CatalogPlantArtwork(plant: row.plant(stage), catalog: assets, revealed: revealed, maximumPixels: 300)
                    .frame(height: 88).frame(maxWidth: .infinity)
                if !revealed {
                    JournalInfoIcon(title: "\(stage.title), \(status)",
                        explanation: "",
                        symbol: discovery.snapshot == nil ? "questionmark.circle" : "lock.fill")
                }
            }
            JournalMetric(title: "Cumulative water", value: amount("growth", stage: stage),
                explanation: "", metric: "water", compact: true)
            JournalMetric(title: "Base attraction", value: amount("attraction", stage: stage),
                explanation: "", metric: "attraction", compact: true)
            if !revealed {
                Text(status).font(.caption2).foregroundStyle(JournalTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 3)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(JournalTheme.sage.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(row.variant.displayName) \(row.species.displayName), \(stage.title), \(status)")
        .accessibilityIdentifier("catalog.stage.\(stage.rawValue)")
    }
}


private struct ReceiptRow: View {
    let receipt: APICollectionReceipt
    let catalogue: APICatalogue?
    let assets: any AssetCatalogProviding
    var body: some View {
        if receipt.plant != nil {
            CollectionPlantReceiptCard(receipt: receipt, catalogue: catalogue, assets: assets)
        } else if receipt.milestoneId != nil {
            MilestoneReceiptRewards(receipt: receipt)
        } else {
            let usesGems = (receipt.gemsSpent.flatMap(ExactAmount.integer) ?? 0) > 0
            let currency = usesGems ? "gems" : "tokens"
            let spent = usesGems ? receipt.gemsSpent : receipt.tokensSpent
            QuantityLabel(metric: currency, text: "\(spent ?? "0") \(currency) · \(receipt.quantity ?? 0) packs")
        }
    }
}
