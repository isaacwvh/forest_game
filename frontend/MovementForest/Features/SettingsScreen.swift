import SwiftUI

struct SettingsScreen: View {
    let catalog: any AssetCatalogProviding
    @ObservedObject var activity: ActivityStore
    @ObservedObject var connection: GardenConnection
    var sampleGarden: GardenSnapshot? = nil
    @State private var selectedTab: SettingsTab = .account
    @Environment(\.dynamicTypeSize) private var textSize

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
        let stacked = textSize >= .xxxLarge
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                let selected = tab == selectedTab
                let labelLayout = stacked ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 4))
                Button {
                    selectedTab = tab
                } label: {
                    labelLayout {
                        Image(systemName: tab.symbol).accessibilityHidden(true)
                        Text(tab.title).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(selected ? JournalTheme.paper : JournalTheme.ink)
                    .background(selected ? JournalTheme.action : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings.\(tab.rawValue)")
            }
        }
        .padding(4)
        .background(JournalTheme.sage, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 20).padding(.vertical, 8)
        .frame(maxWidth: 560)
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
        case .account: return "Account & save"
        case .gameHelp: return "Game help"
        case .performance: return "Performance"
        }
    }

    var symbol: String {
        switch self {
        case .account: return "person.crop.circle"
        case .gameHelp: return "book"
        case .performance: return "speedometer"
        }
    }
}

private struct PerformanceSettingsPage: View {
    @AppStorage(GardenRenderPolicy.gardenAnimationsEnabledKey) private var gardenAnimationsEnabled = true

    var body: some View {
        AuthJournalPage {
            JournalSectionHeading(title: "Performance settings")
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $gardenAnimationsEnabled) {
                    Text("Animate plants and items")
                        .font(.body.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("settings.gardenAnimations")

                Text("Turn off to reduce rendering work in busy gardens.")
                    .font(.subheadline)
                    .foregroundStyle(JournalTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .background(JournalTheme.sage, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
