import SwiftUI
import HealthKit

/// Child sheets, confirmations and edits must not compete with the entry sheet.
struct EntryPresentationBlocker: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

enum PlantRarity: String, CaseIterable {
    case common, rare, epic, legendary
    init?(label: String?) {
        guard let value = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        self.init(rawValue: value)
    }
    var title: String { rawValue.capitalized }

    /// Text colours are deliberately separate from the brighter pack-light palette.
    func textRGB(dark: Bool, increasedContrast: Bool = false) -> [Double] {
        let base: [Double]
        switch (self, dark) {
        case (.common, false): base = [0.36, 0.36, 0.36]
        case (.rare, false): base = [0.08, 0.32, 0.70]
        case (.epic, false): base = [0.46, 0.20, 0.66]
        case (.legendary, false): base = [0.48, 0.32, 0.02]
        case (.common, true): base = [0.78, 0.78, 0.78]
        case (.rare, true): base = [0.40, 0.70, 1]
        case (.epic, true): base = [0.80, 0.60, 1]
        case (.legendary, true): base = [1, 0.80, 0.30]
        }
        return increasedContrast ? base.map { dark ? $0 + (1 - $0) * 0.15 : $0 * 0.82 } : base
    }
}

extension APICatalogue {
    func rarity(for speciesID: String) -> String? { species.first { $0.speciesId == speciesID }?.rarity }
}

enum CatalogPresentation {
    static func rarityOrder(_ label: String?) -> Int {
        PlantRarity(label: label).flatMap { PlantRarity.allCases.firstIndex(of: $0) } ?? PlantRarity.allCases.count
    }

    static func sortedSpecies(_ species: [APISpecies]) -> [APISpecies] {
        species.sorted {
            let left = rarityOrder($0.rarity), right = rarityOrder($1.rarity)
            if left != right { return left < right }
            let names = $0.displayName.localizedStandardCompare($1.displayName)
            return names == .orderedSame ? $0.speciesId < $1.speciesId : names == .orderedAscending
        }
    }

    static func sortedVariants(_ variants: [APIVariant]) -> [APIVariant] {
        variants.sorted {
            if ($0.variantId == "standard") != ($1.variantId == "standard") {
                return $0.variantId == "standard"
            }
            let names = $0.displayName.localizedStandardCompare($1.displayName)
            return names == .orderedSame ? $0.variantId < $1.variantId : names == .orderedAscending
        }
    }

    static func portraitVariant(_ species: APISpecies, discovered: Set<CatalogDiscoveryKey>) -> APIVariant? {
        let variants = species.variants.filter {
            discovered.contains(.init(species: species.speciesId, variant: $0.variantId, stage: .sprout))
        }
        return variants.first { $0.variantId == "standard" } ?? variants.sorted { $0.variantId < $1.variantId }.first
    }
}

enum PlantInventoryPresentation {
    static func sortedPlants(_ plants: [APIOwnedPlant], catalogue: APICatalogue?) -> [APIOwnedPlant] {
        let speciesOrder = Dictionary(
            CatalogPresentation.sortedSpecies(catalogue?.species ?? []).enumerated().map { ($0.element.speciesId, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let copies = plants.map { (plant: $0, progress: maturityProgress($0)) }
        return copies.sorted {
            let left = $0.plant, right = $1.plant
            if left.speciesId != right.speciesId {
                let leftOrder = speciesOrder[left.speciesId] ?? Int.max
                let rightOrder = speciesOrder[right.speciesId] ?? Int.max
                return leftOrder == rightOrder ? left.speciesId < right.speciesId : leftOrder < rightOrder
            }
            if left.variantId != right.variantId {
                if left.variantId == "standard" { return true }
                if right.variantId == "standard" { return false }
                return left.variantId < right.variantId
            }
            let leftAdult = left.growthStage == .adult, rightAdult = right.growthStage == .adult
            if leftAdult != rightAdult { return leftAdult }

            switch ($0.progress, $1.progress) {
            case let (left?, right?) where left != right:
                return left > right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil) where left.growthStage != right.growthStage:
                return left.growthStage.number > right.growthStage.number
            default:
                return left.id.uuidString < right.id.uuidString
            }
        }.map(\.plant)
    }

    private static func maturityProgress(_ plant: APIOwnedPlant) -> Decimal? {
        // Active growth profiles cap water at the Adult threshold.
        guard plant.growthStage != .adult,
              let target = plant.growthProgress.flatMap({ ExactAmount.integer($0.maximumGrowthMicroUnits) }),
              let water = ExactAmount.integer(plant.growthMicroUnits),
              target > 0, water < target else { return nil }
        return water / target
    }
}

/// Permanent acquisition progress within the full current catalogue, never owned-copy/page totals.
struct CatalogCollectionCounts: Equatable {
    let collectedPlants: Int
    let totalPlants: Int
    let collectedVariants: Int
    let totalVariants: Int
    let collectedForms: Int
    let totalForms: Int

    init?(catalogue: APICatalogue?, discovery: APICatalogDiscovery?) {
        guard let catalogue = catalogue, let discovery = discovery,
              catalogue.catalogVersion == discovery.catalogVersion else { return nil }
        let available = Set(catalogue.species.flatMap { species in
            species.variants.map { CatalogDiscoveryKey(species: species.speciesId, variant: $0.variantId, stage: .sprout) }
        })
        let collected = discovery.keys.intersection(available)
        collectedPlants = Set(collected.map(\.species)).count
        totalPlants = Set(catalogue.species.map(\.speciesId)).count
        collectedVariants = collected.filter { $0.variant != "standard" }.count
        totalVariants = available.filter { $0.variant != "standard" }.count
        collectedForms = collected.count
        totalForms = available.count
    }

    var completion: Double? {
        guard totalForms > 0 else { return nil }
        return Double(collectedForms) / Double(totalForms)
    }

    var completionPercent: Int? {
        completion.map { collectedForms == totalForms ? 100 : min(99, Int(($0 * 100).rounded())) }
    }
}

/// Display metadata for bundled sample/asset views only; approved launch_balance.PLANTS.
/// Connected names always use their actual catalogue, including legacy/unknown values.
enum SamplePlantPresentation {
    // Only the two species in the bundled sample garden; never used for owned copies.
    static let tags = ["oak": ["tree", "woodland"], "moonwillow": ["tree", "woodland"]]
    static let rarities = [
        "oak": "common",
        "moonwillow": "epic",
        "bluebell": "legendary",
        "starcap": "common",
        "lanternbirch": "common",
        "berry-shrub": "rare",
        "dewfern": "rare",
        "dawnsorrel": "common",
        "pearlseal": "epic",
        "emberrowan": "common",
        "duskwand": "epic",
        "wispflower": "rare",
        "moonbell": "rare",
        "heartleaf": "common",
        "havenbough": "legendary",
        "boughrunner": "rare",
        "swiftgrass": "common",
        "ironheart": "rare",
        "dewjewel": "rare",
        "sunspike": "epic",
        "coilrush": "common",
        "cloudveil": "legendary",
        "mirrorleaf": "epic",
        "bronze-bugle": "common",
        "ribbon-fern": "common",
        "paper-lantern": "rare",
        "coppercurl-maple": "rare",
        "amberfan": "epic",
        "silverlace-fern": "epic",
        "honeycluster": "rare"
    ]
}

struct PlantNameText: View {
    let name: String
    let rarity: String?
    var onDarkBackground = false
    var announcesRarity = true
    var suffix = ""
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(_ name: String, rarity: String?, onDarkBackground: Bool = false, announcesRarity: Bool = true, suffix: String = "") {
        self.name = name; self.rarity = rarity; self.onDarkBackground = onDarkBackground
        self.announcesRarity = announcesRarity; self.suffix = suffix
    }
    private var colour: Color {
        let dark = onDarkBackground || scheme == .dark
        guard let value = PlantRarity(label: rarity) else { return dark ? .white : .primary }
        let rgb = value.textRGB(dark: dark, increasedContrast: contrast == .increased)
        return Color(red: rgb[0], green: rgb[1], blue: rgb[2])
    }
    var body: some View {
        (Text(name).foregroundColor(colour) + Text(suffix))
            .accessibilityLabel(name + suffix + (announcesRarity ? PlantRarity(label: rarity).map { ", " + $0.title } ?? "" : ""))
    }
}

enum OwnedCopyLabel {
    static func title(_ id: UUID, in plants: [APIOwnedPlant]) -> String {
        guard let plant = plants.first(where: { $0.id == id }) else { return "Plant progress" }
        let copies = plants.filter { $0.speciesId == plant.speciesId && $0.variantId == plant.variantId }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let suffix = copies.count > 1 ? " · Copy \((copies.firstIndex { $0.id == id } ?? 0) + 1)" : ""
        return "\(plant.speciesId.capitalized) · \(plant.variantId.capitalized)" + suffix
    }
}

enum ActivityMetricLabel {
    static func title(_ key: String) -> String {
        switch key {
        case "steps": return "Steps"
        case "walking_running_distance_km": return "Walking and running distance"
        case "active_energy_kcal": return "Active energy"
        case "flights_climbed": return "Flights climbed"
        case "workout_minutes.*": return "Recorded workouts (all)"
        default:
            return key.replacingOccurrences(of: "workout_minutes.", with: "Workout: ")
                .replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

enum QuantityArtwork {
    static let keys = ["steps", "walking_running_distance_km", "active_energy_kcal", "flights_climbed",
                       "workout_minutes.running", "workout_minutes.cycling", "workout_minutes.swimming",
                       "workout_minutes.strength_training", "water", "attraction", "active_visitor_rate",
                       "offline_visitor_rate", "offline_capacity", "tokens", "gems", "xp"]
    static func path(_ key: String) -> String? {
        keys.contains(key) ? "png-128/\(key).png" : nil
    }
    static func workoutKey(_ type: UInt) -> String {
        switch HKWorkoutActivityType(rawValue: type) {
        case .running?: return "workout_minutes.running"
        case .cycling?: return "workout_minutes.cycling"
        case .swimming?: return "workout_minutes.swimming"
        case .traditionalStrengthTraining?, .functionalStrengthTraining?: return "workout_minutes.strength_training"
        case .walking?: return "workout_minutes.walking"
        case .hiking?: return "workout_minutes.hiking"
        case .yoga?: return "workout_minutes.yoga"
        default: return "workout_minutes.unknown"
        }
    }
    static func symbol(_ key: String) -> String {
        switch key {
        case "gems": return "diamond.fill"
        case "xp": return "star.fill"
        case "workout_minutes.walking": return "figure.walk"
        case "workout_minutes.hiking": return "figure.hiking"
        case "workout_minutes.yoga": return "figure.yoga"
        default: return key.hasPrefix("workout_minutes.") ? "figure.mixed.cardio" : "chart.bar"
        }
    }
    // Decode small runtime exports once; original generation canvases are never bundled.
    static let images: [String: UIImage] = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
        guard let path = path(key), let image = PresentationAssets.image(path, maximumPixels: 128) else { return nil }
        return (key, image)
    })
}

struct QuantityIcon: View {
    let metric: String
    @ScaledMetric(relativeTo: .body) private var size = 24.0
    var body: some View {
        Group {
            if let image = QuantityArtwork.images[metric] {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: QuantityArtwork.symbol(metric))
                    .resizable().scaledToFit().padding(3).foregroundStyle(Color.forestTint)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct QuantityLabel: View {
    let metric: String
    let text: String
    var body: some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { QuantityIcon(metric: metric) }
            .accessibilityElement(children: .combine)
    }
}

struct QuantityDetailRow: View {
    let metric: String
    let title: String
    let value: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            QuantityIcon(metric: metric)
            DetailRow(title: title, value: value)
        }.accessibilityElement(children: .combine)
    }
}

struct RecoveryView: View {
    let title: String
    let message: String
    let actionTitle: String
    let action: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "leaf").font(.largeTitle).foregroundStyle(Color.forestTint)
            Text(title).font(.title2).bold()
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(actionTitle, action: action).buttonStyle(.journalFeatured)
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlantThumbnail: View {
    let plant: GardenPlant
    let catalog: any AssetCatalogProviding
    var body: some View {
        Group {
            if let asset = try? catalog.resolve(plant), let image = UIImage(contentsOfFile: asset.thumbnailURL.path) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "leaf").resizable().scaledToFit().padding()
            }
        }.accessibilityHidden(true)
    }
}

struct DetailRow: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }.padding(.vertical, 3).accessibilityElement(children: .combine)
    }
}

struct SkillSummaryLabel: View {
    let skill: APISkillSummary.Effect
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(skill.name).font(.headline)
            Text(skill.bonusText).font(.subheadline).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }
}
