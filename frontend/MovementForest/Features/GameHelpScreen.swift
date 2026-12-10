import SwiftUI

/// Help reads the existing garden state without starting a session or requesting a refresh.
struct GameHelpScreen: View {
    @ObservedObject var connection: GardenConnection
    let catalog: any AssetCatalogProviding
    let sampleGarden: GardenSnapshot?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(GameHelpChapter.allCases, id: \.self) { chapter in
                    NavigationLink(value: chapter) {
                        HStack(spacing: 14) {
                            GameHelpImage(artwork: chapter.artwork, size: 48)
                                .padding(4)
                                .background(JournalTheme.sage, in: Circle())
                            Text(chapter.title)
                                .font(.system(.title3, design: .serif).weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(JournalTheme.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 8)
                        .frame(minHeight: 64)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("help.\(chapter.rawValue)")
                    Divider()
                }
                if let visitors = connection.visitors {
                    NavigationLink {
                        AuthJournalPage { VisitorInformation(store: visitors) }
                            .navigationTitle("Current visitor details")
                    } label: {
                        Label("Current visitor details", systemImage: "info.circle")
                    }
                    .buttonStyle(.journalSecondary)
                    .padding(.top, 16)
                }
                if connection.editor == nil, let garden = sampleGarden {
                    NavigationLink {
                        GardenPlantList(garden: garden, catalog: catalog)
                    } label: {
                        Label("Explore sample plants", systemImage: "leaf")
                    }
                    .buttonStyle(.journalSecondary)
                    .padding(.top, 12)
                    .accessibilityIdentifier("garden.samplePlants")
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .navigationDestination(for: GameHelpChapter.self) { chapter in
            GameHelpChapterPage(chapter: chapter)
        }
    }
}

private enum GameHelpChapter: String, CaseIterable {
    case controls, planting, visitors, packs, growth

    var title: String {
        switch self {
        case .controls: return "Garden controls"
        case .planting: return "Planting and storage"
        case .visitors: return "Visitors"
        case .packs: return "Packs"
        case .growth: return "Growth and skills"
        }
    }

    var artwork: GameHelpArt {
        switch self {
        case .controls: return .oak
        case .planting: return .sprout
        case .visitors: return .butterfly
        case .packs: return .pack
        case .growth: return .water
        }
    }

    var next: Self? {
        Self.allCases.drop(while: { $0 != self }).dropFirst().first
    }
}

private struct GameHelpChapterPage: View {
    let chapter: GameHelpChapter

    var body: some View {
        AuthJournalPage {
            illustration
            VStack(alignment: .leading, spacing: 16) { instructions }
            if let next = chapter.next {
                NavigationLink(value: next) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Next chapter").font(.caption)
                        Text(next.title)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.journalSecondary)
            }
        }
        .navigationTitle(chapter.title)
    }

    private var illustration: some View {
        HStack(spacing: 12) { artwork }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 134)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(JournalTheme.sage)
                    JournalVines(size: 38).padding(6)
                }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var artwork: some View {
        switch chapter {
        case .controls:
            Image(systemName: "cursorarrow.rays").font(.title2).foregroundStyle(JournalTheme.action)
            GameHelpImage(artwork: .oak, size: 104)
            GameHelpImage(artwork: .sprout, size: 62)
        case .planting:
            Image(systemName: "tray.full").font(.largeTitle).foregroundStyle(JournalTheme.action)
            directionArrow
            GameHelpImage(artwork: .sprout, size: 96)
        case .visitors:
            GameHelpImage(artwork: .butterfly, size: 88)
            directionArrow
            GameHelpImage(artwork: .tokens, size: 72)
        case .packs:
            GameHelpImage(artwork: .pack, size: 88)
            directionArrow
            GameHelpImage(artwork: .sprout, size: 72)
        case .growth:
            GameHelpImage(artwork: .water, size: 72)
            directionArrow
            GameHelpImage(artwork: .oak, size: 100)
        }
    }

    private var directionArrow: some View {
        Image(systemName: "arrow.forward").font(.headline).foregroundStyle(JournalTheme.action)
    }

    @ViewBuilder private var instructions: some View {
        switch chapter {
        case .controls:
            GameHelpStep(symbol: "rotate.right", title: "Drag to orbit",
                         instruction: "Drag with one finger to turn the view.")
            GameHelpStep(symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch to zoom")
            GameHelpStep(symbol: "arrow.left.and.right", title: "Pan with two fingers",
                         instruction: "Drag both fingers together to shift the view.")
            GameHelpStep(symbol: "hand.tap", title: "Select a plant",
                         instruction: "Tap a plant, then open Plant details. Tap empty ground to clear the selection.")
            GameHelpStep(symbol: "accessibility", title: "VoiceOver",
                         instruction: "Use the garden scene’s Actions menu for camera controls. Browse owned plants in My plants.")
        case .planting:
            GameHelpStep(symbol: "leaf", title: "Place a plant",
                         instruction: "Open Edit, then Storage. Pick a plant and tap Place in its details.")
            GameHelpStep(symbol: "arrow.up.and.down.and.arrow.left.and.right", title: "Move, rotate or store",
                         instruction: "Use Edit to make changes. Tap Done to exit. Stored plants keep their growth.")
            GameHelpStep(symbol: "list.bullet", title: "Find your plants",
                         instruction: "My plants shows planted and stored copies.")
        case .visitors:
            GameHelpStep(symbol: "hand.tap", title: "Welcome butterflies",
                         instruction: "Tap butterflies in your open garden to earn tokens. Mature planted plants attract more visitors.")
            GameHelpStep(symbol: "tray.full", title: "Collect stored visits",
                         instruction: "Visits build up more slowly while you’re away, up to capacity. Tap Collect to receive tokens.")
            GameHelpStep(symbol: "pause", title: "While editing or browsing",
                         instruction: "Active visitors pause. Missed butterflies don’t become stored visits.")
        case .packs:
            GameHelpStep(symbol: "info.circle", title: "Check contents and odds",
                         instruction: "Tap a pack’s info button before spending tokens. Older packs keep their original contents and odds.")
            GameHelpStep(symbol: "shippingbox", title: "Open a pack",
                         instruction: "Choose a pack in Packs. Confirm, tap to tear, tap to reveal, then tap Continue. The sprout goes to Storage.")
            GameHelpStep(symbol: "arrow.clockwise", title: "If opening is interrupted",
                         instruction: "A confirmed sprout is saved. Retry an interrupted request to recover the original result.")
        case .growth:
            GameHelpStep(symbol: "drop", title: "Water with activity",
                         instruction: "Eligible activity waters planted plants based on their activity multipliers. Stored plants keep their progress and stop growing.")
            GameHelpStep(symbol: "sparkles", title: "Activate garden skills",
                         instruction: "Fully grown planted sources activate skills. In Garden info, open a skill to see its source and bonus.")
        }
    }
}

private struct GameHelpStep: View {
    let symbol: String
    let title: String
    var instruction: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JournalTheme.action)
                .frame(width: 34, height: 34)
                .background(JournalTheme.sage, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let instruction {
                    Text(instruction).foregroundStyle(JournalTheme.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GameHelpImage: View {
    let artwork: GameHelpArt
    let size: CGFloat

    var body: some View {
        Group {
            if let image = PresentationAssets.image(artwork.rawValue, maximumPixels: size > 56 ? 320 : 160) {
                Image(uiImage: image).resizable().scaledToFit()
                    .saturation(0.8).shadow(color: JournalTheme.ink.opacity(0.16), radius: 4, y: 3)
            } else {
                Image(systemName: artwork.fallback)
                    .font(.title2).foregroundStyle(JournalTheme.action)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private enum GameHelpArt: String {
    case oak = "oak/v1/ui/oak-adult-standard.png"
    case sprout = "oak/v1/ui/oak-sprout-standard.png"
    case butterfly = "milestones/v1/butterfly-128.png"
    case pack = "home-navigation/v1/packs.png"
    case water = "png-128/water.png"
    case tokens = "png-128/tokens.png"

    var fallback: String {
        switch self {
        case .oak: return "tree"
        case .sprout: return "leaf"
        case .butterfly: return "butterfly"
        case .pack: return "shippingbox"
        case .water: return "drop"
        case .tokens: return "circle"
        }
    }
}
