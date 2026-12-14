import SwiftUI

struct SettingsScreen: View {
    let catalog: any AssetCatalogProviding
    @ObservedObject var activity: ActivityStore
    @ObservedObject var connection: GardenConnection
    var sampleGarden: GardenSnapshot? = nil
    @State private var selectedTab: SettingsTab = .account

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            switch selectedTab {
            case .account:
                AccountContent(connection: connection, catalog: catalog) { accountLinks }
            case .gameHelp:
                GameHelpScreen(connection: connection, catalog: catalog, sampleGarden: sampleGarden)
            case .performance:
                PerformanceSettingsPage()
            }
        }
        .background(JournalPageBackground().ignoresSafeArea())
        .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action)
        .toolbarBackground(JournalTheme.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(selectedTab == .gameHelp ? "Game help" : "Settings")
    }

    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { tabButtons(singleLine: true) }
            VStack(spacing: 4) { tabButtons(singleLine: false) }
        }
        .padding(4)
        .background(JournalTheme.sage, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16).padding(.vertical, 4)
        .frame(maxWidth: 560)
    }

    private func tabButtons(singleLine: Bool) -> some View {
        ForEach(SettingsTab.allCases, id: \.self) { tab in
            let selected = tab == selectedTab
            Button {
                selectedTab = tab
            } label: {
                Text(tab.title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: singleLine, vertical: true)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(selected ? JournalTheme.paper : JournalTheme.ink)
                    .background(selected ? JournalTheme.action : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("settings.\(tab.rawValue)")
        }
    }

    private var accountLinks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            NavigationLink {
                dataInformation
            } label: {
                Label("Your data", systemImage: "doc.text")
            }
            .buttonStyle(.journalSecondary)
            .accessibilityIdentifier("settings.data")

            #if DEBUG || INTERNAL_TOOLS
            NavigationLink {
                DeveloperToolsScreen(catalog: catalog, activity: activity, connection: connection)
            } label: {
                Label("Developer tools", systemImage: "wrench.and.screwdriver")
            }
            .buttonStyle(.journalSecondary)
            .accessibilityIdentifier("settings.developer")
            #endif
        }
    }

    private var dataInformation: some View {
        List {
            Section("Health and activity sync") {
                Text("Health reads stay on this iPhone until you enable activity sync in Activity.")
                Text("Full sync saves daily steps, walking/running distance, active energy, flights climbed and recorded workout details on this iPhone for retries, then uploads them to calculate growth. Existing steps-only consent stays steps-only until you enable optional inputs.")
                Text("You can pause future uploads in Activity. Health access and activity uploads are separate choices.")
            }
            Section("Saved garden and requests") {
                Text("Your confirmed garden is cached for offline viewing. Pausing sync retains unresolved requests; reconnect and re-enable sync to confirm them. Saved requests remain separate for each account.")
            }
        }
        .journalAuthForm()
        .navigationTitle("Your data")
    }
}

private enum SettingsTab: String, CaseIterable {
    case account, gameHelp, performance

    var title: String {
        switch self {
        case .account: return "Account"
        case .gameHelp: return "Game help"
        case .performance: return "Performance"
        }
    }
}

private struct PerformanceSettingsPage: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @AppStorage(GardenRenderPolicy.gardenAnimationsEnabledKey) private var gardenAnimationsEnabled = true
    @AppStorage(GardenRenderPolicy.gardenShadowsEnabledKey) private var gardenShadowsEnabled = true
    @AppStorage(GardenRenderPolicy.lowerGardenResolutionKey) private var lowerGardenResolution = false
    @AppStorage(GardenRenderPolicy.reducedGardenEffectsKey) private var reducedGardenEffects = false

    var body: some View {
        AuthJournalPage {
            VStack(spacing: 0) {
                setting("Plant and item animations", preference: $gardenAnimationsEnabled, id: "settings.gardenAnimations")
                Divider()
                setting("Garden shadows", preference: $gardenShadowsEnabled, id: "settings.gardenShadows")
                Divider()
                setting("High 3D resolution", preference: $lowerGardenResolution, inverted: true,
                        id: "settings.lowerGardenResolution")
                Divider()
                setting("Full growth and watering effects", preference: $reducedGardenEffects, inverted: true,
                        id: "settings.reducedGardenEffects")
            }
            .padding(.horizontal, 16)
            .background(JournalTheme.sage, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func setting(_ title: LocalizedStringKey, preference: Binding<Bool>, inverted: Bool = false,
                         id: String) -> some View {
        let isOn = inverted ? Binding(get: { !preference.wrappedValue }, set: { preference.wrappedValue = !$0 }) : preference
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
            AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text(title).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            Picker(title, selection: isOn) {
                Text("Off").tag(false)
                Text("On").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(Text(title))
            .accessibilityIdentifier(id)
            .frame(width: textSize.isAccessibilitySize ? nil : 116)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
    }
}
