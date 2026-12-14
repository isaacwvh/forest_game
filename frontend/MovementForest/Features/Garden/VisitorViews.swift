import SwiftUI

/// One shared screen-space appearance: always tappable above camera and foliage.
/// Its flight is presentation only; the server owns identity, expiry and reward.
struct ForestButterfly: View {
    var flap: Double
    var body: some View {
        ZStack {
            ForEach([-1.0, 1.0], id: \.self) { side in
                Ellipse().fill(Color.forestTint)
                    .frame(width: 23, height: 31).rotationEffect(.degrees(side * -35))
                    .offset(x: side * 12, y: -7)
                Ellipse().fill(Color.forestTint.opacity(0.85))
                    .frame(width: 18, height: 22).rotationEffect(.degrees(side * 35))
                    .offset(x: side * 10, y: 12)
            }
            Capsule().fill(Color.primary).frame(width: 5, height: 31)
        }.scaleEffect(x: 0.65 + 0.35 * flap, y: 1)
            .frame(width: 64, height: 64)
    }
}

@MainActor
struct VisitorGardenOverlay: View {
    @ObservedObject var store: VisitorCoordinator
    var renderer: RealityGardenRenderer? = nil
    var reduceMotionOverride: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        if let renderer = renderer {
            RenderedVisitorGardenOverlay(store: store, renderer: renderer, reduceMotion: reduceMotionOverride ?? reduceMotion)
        } else {
            VisitorOverlayContent(store: store, artwork: .screenSpace, reduceMotion: reduceMotionOverride ?? reduceMotion)
        }
    }
}

enum VisitorArtworkState: Equatable {
    case screenSpace, loading, model, failure
    var usesFallback: Bool { self == .screenSpace || self == .failure }
}

@MainActor
private struct RenderedVisitorGardenOverlay: View {
    @ObservedObject var store: VisitorCoordinator
    @ObservedObject var renderer: RealityGardenRenderer
    let reduceMotion: Bool
    var body: some View {
        // Observe readiness here, outside GeometryReader's cached layout closure.
        let artwork: VisitorArtworkState = renderer.visitorAssetReady ? .model :
            (renderer.visitorAssetIssue == nil ? .loading : .failure)
        VisitorOverlayContent(store: store, artwork: artwork, reduceMotion: reduceMotion)
    }
}

@MainActor
private struct VisitorOverlayContent: View {
    @ObservedObject var store: VisitorCoordinator
    let artwork: VisitorArtworkState
    let reduceMotion: Bool
    var body: some View {
        Group {
            if artwork == .model {
                // RealityKit owns flight, current-frame taps and native accessibility.
                // No invisible SwiftUI flights or animation clocks for model artwork.
                Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            } else {
                TimelineView(.animation(minimumInterval: 0.2, paused: !store.eligible)) { _ in
                    ZStack {
                        if artwork == .loading {
                            if !store.visibleOpportunities.isEmpty {
                                ProgressView("Loading butterfly…").font(.caption)
                                    .allowsHitTesting(false).accessibilityIdentifier("visitors.artworkLoading")
                            }
                        } else {
                            ForEach(store.visibleOpportunities) { visitor in
                                VisitorFlightView(store: store, visitor: visitor, reduceMotion: reduceMotion, artwork: artwork)
                                    .id(visitor.id)
                            }
                        }
                    }
                }
            }
        }
        #if DEBUG
        .onAppear { reportArtwork(artwork) }
        .onChange(of: artwork) { reportArtwork($0) }
        #endif
    }

    #if DEBUG
    private func reportArtwork(_ state: VisitorArtworkState) {
        for visitor in store.visibleOpportunities { VisitorVisualDiagnostics.onArtwork?(visitor.id, state) }
    }
    #endif
}

struct VisitorFlightPose: Equatable {
    let x: Double
    let y: Double
    let flap: Double
    init(elapsed: TimeInterval, remaining: TimeInterval, reduceMotion: Bool, lane: Int = 0) {
        let age = max(0, elapsed)
        let entry = 1 - pow(1 - min(age / 1.5, 1), 3)
        let exit = min(max(remaining, 0) / 1.5, 1)
        let column = Double(max(0, lane - 1) % 3), row = Double(max(0, lane - 1) / 3)
        let centreX = lane == 0 ? 0.5 : 0.22 + 0.28 * column
        let centreY = lane == 0 ? 0.36 : 0.18 + 0.13 * row
        let sway = lane == 0 ? 0.17 : 0.035
        x = reduceMotion ? centreX : (1 - entry) * -0.15 + entry * (centreX + sway * sin(age * 0.6)) + (1 - exit) * 0.7
        y = reduceMotion ? centreY : centreY + (lane == 0 ? 0.09 : 0.025) * sin(age * 0.9)
        flap = reduceMotion ? 1 : (sin(age * 9) + 1) / 2
    }
}

#if DEBUG
/// Optional native rendering test probe; no UI, logging or Release code.
@MainActor
enum VisitorVisualDiagnostics {
    static var onFrame: ((UUID, VisitorFlightPose) -> Void)?
    static var onVisibility: ((UUID, Bool) -> Void)?
    static var onArtwork: ((UUID, VisitorArtworkState) -> Void)?
}
#endif

@MainActor
private struct VisitorFlightView: View {
    @ObservedObject var store: VisitorCoordinator
    let visitor: APIVisitorOpportunity
    let reduceMotion: Bool
    let artwork: VisitorArtworkState
    // Identity is the opportunity, so heartbeats do not restart its flight.
    @State private var appearedAt = Date()
    var body: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1.0 / 30, paused: !store.eligible)) { context in
            // Compute changing frame inputs BEFORE GeometryReader. Its cached
            // layout closure must not be the only reader of the clock.
            if store.visibleOpportunities.contains(where: { $0.id == visitor.id }), let now = store.serverNow {
                let pose = VisitorFlightPose(elapsed: context.date.timeIntervalSince(appearedAt),
                                            remaining: visitor.expiresAt.timeIntervalSince(now), reduceMotion: reduceMotion,
                                            lane: min(12, max(0, visitor.lane ?? 0)))
                GeometryReader { geometry in
                    Button { Task { await store.welcome(visitor) } } label: {
                        ForestButterfly(flap: pose.flap).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canRequestReward)
                    .position(x: max(36, min(geometry.size.width - 36, geometry.size.width * pose.x)),
                              y: max(36, min(geometry.size.height - 36, geometry.size.height * pose.y)))
                    .accessibilityLabel("Welcome visitor")
                    .accessibilityHint("Earn \(visitor.tokens) visitor tokens after server confirmation")
                    .accessibilityIdentifier("visitors.butterfly")
                }
                #if DEBUG
                .onAppear {
                    VisitorVisualDiagnostics.onFrame?(visitor.id, pose)
                    VisitorVisualDiagnostics.onVisibility?(visitor.id, true)
                    VisitorVisualDiagnostics.onArtwork?(visitor.id, artwork)
                }
                .onDisappear { VisitorVisualDiagnostics.onVisibility?(visitor.id, false) }
                .onChange(of: pose) { VisitorVisualDiagnostics.onFrame?(visitor.id, $0) }
                .onChange(of: artwork) { VisitorVisualDiagnostics.onArtwork?(visitor.id, $0) }
                #endif
            }
        }
    }
}

/// ARView-local points only. Clip to the actual scene, never into adjacent panels
/// or navigation controls. A partly visible visitor keeps its visible touch area.
struct VisitorHitTarget {
    let id: UUID
    let artwork: CGRect
    let touch: CGRect

    init?(id: UUID, artwork: CGRect, viewport: CGRect) {
        guard artwork.minX.isFinite, artwork.minY.isFinite,
              artwork.width.isFinite, artwork.height.isFinite,
              artwork.width > 0, artwork.height > 0,
              artwork.intersects(viewport) else { return nil }
        self.id = id
        self.artwork = artwork
        touch = artwork.insetBy(dx: -max(0, (64 - artwork.width) / 2),
                               dy: -max(0, (64 - artwork.height) / 2)).intersection(viewport)
    }

    static func pick(at point: CGPoint, from targets: [Self]) -> UUID? {
        targets.filter { $0.touch.contains(point) }.sorted { a, b in
            // Actual artwork wins over another visitor's padded target.
            let aInside = a.artwork.contains(point), bInside = b.artwork.contains(point)
            if aInside != bInside { return aInside }
            let aDistance = hypot(a.artwork.midX - point.x, a.artwork.midY - point.y)
            let bDistance = hypot(b.artwork.midX - point.x, b.artwork.midY - point.y)
            return aDistance == bDistance ? a.id.uuidString < b.id.uuidString : aDistance < bDistance
        }.first?.id
    }

    /// A VoiceOver frame must describe visible artwork, never an occluding control.
    /// Splitting rather than taking a union avoids bridging across a popup/button.
    func accessibleRect(excluding overlays: [CGRect]) -> CGRect? {
        var pieces = [artwork.intersection(touch)]
        for overlay in overlays {
            pieces = pieces.flatMap { rect -> [CGRect] in
                let cut = rect.intersection(overlay)
                guard !cut.isNull, !cut.isEmpty else { return [rect] }
                return [CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                        CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                        CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                        CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)]
                    .filter { !$0.isEmpty && !$0.isNull }
            }
        }
        return pieces.filter { !$0.isEmpty && !$0.isNull }.max { $0.width * $0.height < $1.width * $1.height }
    }
}

/// Board-local flight; server-issued identity/time keeps motion stable across refreshes.
struct VisitorWorldPose {
    let position: SIMD3<Float>
    let heading: Float
    init(elapsed: TimeInterval, remaining: TimeInterval, lane: Int, width: Float, depth: Float,
         height: Float, reduceMotion: Bool) {
        let index = max(0, min(11, lane - 1))
        let column = Float(index % 3), row = Float(index / 3)
        let age = Float(max(0, elapsed))
        let phase = age * 0.6 + Float(index) * 1.7
        let x = width * (0.22 + column * 0.28)
        let z = depth * (0.18 + row * 0.20)
        let arrival = min(1, age / 1.5)
        let departure = 1 - min(1, Float(max(0, remaining)) / 1.5)
        position = reduceMotion ? SIMD3(x, height + row * 0.15, z) :
            SIMD3(x + sin(phase) * width * 0.055 - (1 - arrival) * width * 0.3 + departure * width * 0.3,
                  height + row * 0.15 + sin(age * 0.9 + column) * 0.15,
                  z + cos(phase) * depth * 0.055)
        heading = reduceMotion ? 0 : (arrival < 1 || departure > 0 ? -.pi / 2 : phase - .pi / 2)
    }
}

struct GardenSummaryHeader: View {
    var tokens: String? = nil
    var attraction: String? = nil
    var stored: String? = nil
    var storedAccessibility: String? = nil
    var canCollect = false
    var hasStoredRewards = false
    var collecting = false
    var pendingWelcome: UUID?
    var pendingCollection: UUID?
    @State private var collectionSweep: CGFloat = -1
    @Environment(\.accessibilityReduceMotion) private var reduceCollectionMotion
    var tokenReward: ConfirmedTokenReward? = nil
    var tokenRewardFinished: (UUID) -> Void = { _ in }
    var tokenReduceMotion = false
    var showsTokens = true
    var gems: String? = nil
    var gemProgress: AccountProgressDisplay? = nil
    var openGems: () -> Void = {}
    var floatingActions = false
    let information: () -> Void
    let collect: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .subheadline) private var feedbackSpace: CGFloat = 16
    @ScaledMetric(relativeTo: .caption2) private var floatingIconHeight: CGFloat = 20

    var body: some View {
        if floatingActions {
            VStack(spacing: 0) {
                floatingMetrics.padding(.horizontal, 12)
                    .foregroundStyle(JournalTheme.ink)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: GardenMetricsHeight.self, value: geometry.size.height)
                    })
                HStack {
                    Spacer(minLength: 0)
                    VStack(spacing: 2) {
                        collectButton
                        infoButton.frame(width: 48).homeFloatingSurface()
                    }
                }.padding(.trailing, 4).tint(JournalTheme.action)
            }
        } else {
            inlineHeader
        }
    }

    private var inlineHeader: some View {
        VStack(spacing: gems != nil && !textSize.isAccessibilitySize ? 0 : 6) {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    if showsTokens { metric("Tokens", key: "tokens", value: tokens) }
                    if let gems = gems { gemMetric(gems) }
                    metric("Attraction", key: "attraction", value: attraction)
                    metric("Stored visits", key: "offline_capacity", value: stored)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { infoButton; Spacer(minLength: 8); collectButton }
                    VStack(alignment: .leading, spacing: 6) { infoButton; collectButton }
                }
            } else if let gems = gems {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 4) { compactMetrics(gems) }
                    VStack(alignment: .leading, spacing: 4) { compactMetrics(gems) }
                }
                HStack(spacing: 8) {
                    Button(action: information) {
                        Label("Garden info", systemImage: "info.circle").frame(minHeight: 44)
                    }.buttonStyle(.journalQuiet).accessibilityIdentifier("garden.info").gardenOverlayTarget()
                    Spacer(minLength: 0)
                    collectButton
                }
            } else {
                HStack(alignment: .center, spacing: 4) {
                    if showsTokens { metric("Tokens", key: "tokens", value: tokens) }
                    metric("Attraction", key: "attraction", value: attraction)
                    metric("Stored visits", key: "offline_capacity", value: stored)
                    infoButton.frame(width: 44)
                    collectButton.frame(width: 44)
                }.padding(.bottom, showsTokens ? feedbackSpace : 0)
            }
        }.padding(.horizontal, 12).padding(.vertical, gems == nil ? 4 : 0)
            .foregroundStyle(JournalTheme.ink).tint(JournalTheme.action).background(JournalTheme.paper)
            .gardenOverlayTarget()
    }

    @ViewBuilder private var floatingMetrics: some View {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                if showsTokens { metric("Tokens", key: "tokens", value: tokens) }
                if let gems = gems { gemMetric(gems) }
                metric("Attraction", key: "attraction", value: attraction)
                metric("Stored visits", key: "offline_capacity", value: stored)
            }
        } else if let gems = gems {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 4) { compactMetrics(gems, overlaysGemSteps: true) }
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 4) {
                        if showsTokens { metric("Tokens", key: "tokens", value: tokens) }
                        gemMetric(gems)
                    }
                    HStack(alignment: .top, spacing: 4) {
                        metric("Attraction", key: "attraction", value: attraction)
                        metric("Stored visits", key: "offline_capacity", value: stored)
                    }
                }
                VStack(alignment: .leading, spacing: 4) { compactMetrics(gems) }
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { fallbackMetrics }
                VStack(spacing: 0) { fallbackMetrics }
            }
        }
    }

    @ViewBuilder private var fallbackMetrics: some View {
        if showsTokens { metric("Tokens", key: "tokens", value: tokens) }
        metric("Attraction", key: "attraction", value: attraction)
        metric("Stored visits", key: "offline_capacity", value: stored)
    }

    private func metric(_ title: String, key: String, value: String?, sizingCaption: String? = nil) -> some View {
        ZStack {
            if let sizingCaption { gemStepsLabel(sizingCaption).padding(.horizontal, 4).hidden() }
            if key == "tokens" {
                TokenRewardCounter(balance: value ?? "Unavailable", reward: tokenReward, pendingWelcome: pendingWelcome, finished: tokenRewardFinished,
                                   reduceMotionOverride: tokenReduceMotion,
                                   reservesRewardSpace: textSize.isAccessibilitySize || (gems != nil && textSize > .large),
                                   compact: floatingActions)
            } else {
                HStack(spacing: 3) {
                    if floatingActions { HomeQuantityIcon(metric: key) }
                    else { QuantityIcon(metric: key) }
                    Text(value ?? (gems == nil ? "Unavailable" : "—"))
                }.font(floatingActions ? .caption2 : gems == nil ? .subheadline : .caption).monospacedDigit()
            }
        }.padding(.horizontal, floatingActions ? 4 : 0)
            .padding(.top, !floatingActions && gems != nil && textSize <= .large ? 6 : 0)
            .fixedSize(horizontal: (floatingActions || gems != nil) && !textSize.isAccessibilitySize, vertical: false)
            .frame(maxWidth: .infinity, minHeight: floatingActions && gemProgress != nil ? max(44, floatingIconHeight + 24) : 44,
                alignment: textSize.isAccessibilitySize ? .leading : .center)
            .homeFloatingSurface(enabled: floatingActions)
            .gardenOverlayTarget()
            .contentShape(Rectangle()).contextMenu { Button(title) { }.disabled(true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(key == "offline_capacity" ? (storedAccessibility ?? "Stored visits, Unavailable") :
                "\(key == "tokens" ? "Visitor tokens" : title), \(value ?? "Unavailable")")
    }
    @ViewBuilder private func compactMetrics(_ gems: String, overlaysGemSteps: Bool = false) -> some View {
        metric("Tokens", key: "tokens", value: tokens)
        gemMetric(gems, overlaysSteps: overlaysGemSteps)
        metric("Attraction", key: "attraction", value: attraction)
        metric("Stored visits", key: "offline_capacity", value: stored)
    }
    private func gemMetric(_ value: String, overlaysSteps: Bool = false) -> some View {
        let progress = floatingActions ? gemProgress : nil
        return VStack(spacing: 0) {
            Button(action: openGems) {
                metric("Gems", key: "gems", value: value, sizingCaption: progress?.gemStepCount)
                    .overlay(alignment: .bottom) {
                        if let progress {
                            gemProgressTrack(progress.gemFraction).padding(.horizontal, 8).padding(.bottom, 7)
                        }
                    }
            }.buttonStyle(.plain).accessibilityLabel("Gems, \(value)")
                .accessibilityValue(progress.map { "\($0.gemSteps), \($0.gemRemaining)" } ?? "")
                .accessibilityHint("Opens gem progress in your profile").accessibilityIdentifier("home.gems")
            if let progress, !overlaysSteps { gemStepsLabel(progress.gemStepCount) }
        }.overlay {
            // Position the count below the tile without adding to the measured row height.
            if let progress, overlaysSteps {
                GeometryReader { tile in
                    gemStepsLabel(progress.gemStepCount)
                        .frame(width: tile.size.width)
                        .offset(y: tile.size.height)
                }.allowsHitTesting(false)
            }
        }
    }

    private func gemStepsLabel(_ value: String) -> some View {
        Text(value).font(.caption2.weight(.semibold)).monospacedDigit().fixedSize()
            .foregroundStyle(JournalTheme.ink).shadow(color: JournalTheme.paper, radius: 1)
            .accessibilityHidden(true).allowsHitTesting(false)
    }

    private func gemProgressTrack(_ fraction: Double) -> some View {
        GeometryReader { geometry in
            Capsule().fill(JournalTheme.action).frame(width: geometry.size.width * CGFloat(fraction))
                .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 3)
            .background(JournalTheme.sage, in: Capsule())
            .overlay { Capsule().strokeBorder(JournalTheme.ink.opacity(contrast == .increased ? 0.85 : 0.25), lineWidth: 0.5) }
            .accessibilityHidden(true).allowsHitTesting(false)
    }
    private var infoButton: some View {
        GardenActionButton(title: "Garden info", symbol: "info.circle",
            identifier: "garden.info", action: information).gardenOverlayTarget()
    }
    private var collectButton: some View {
        Button(action: collect) {
            VStack(spacing: 0) {
                Group {
                    if collecting { ProgressView().controlSize(.small) }
                    else { Image(systemName: "tray.and.arrow.down") }
                }.frame(height: floatingActions ? 24 : 44)
                if floatingActions { Text("Collect").font(.caption2) }
            }.frame(width: floatingActions ? 48 : 44).frame(minHeight: floatingActions ? 48 : 44)
                .contentShape(Rectangle())
                .homeFloatingSurface(enabled: floatingActions)
                .overlay {
                    if pendingCollection != nil && !(reduceCollectionMotion || tokenReduceMotion) {
                        GeometryReader { geometry in
                            LinearGradient(colors: [.clear, .white.opacity(0.7), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: geometry.size.width)
                                .offset(x: collectionSweep * geometry.size.width)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .task(id: pendingCollection) {
                    collectionSweep = -1
                    guard pendingCollection != nil, !(reduceCollectionMotion || tokenReduceMotion) else { return }
                    do {
                        try await Task.sleep(nanoseconds: 20_000_000)
                        withAnimation(.easeOut(duration: 0.55)) { collectionSweep = 1 }
                    } catch { return }
                }
                .overlay(alignment: .topTrailing) {
                    if floatingActions && (hasStoredRewards || canCollect) { HomeAttentionBadge().padding(.trailing, 2) }
                }
        }.buttonStyle(.journalIcon).font(.body)
            .disabled(!canCollect).foregroundStyle(canCollect ? JournalTheme.action : JournalTheme.secondary)
            .accessibilityLabel("Collect stored visits")
            .accessibilityValue(collecting ? "Confirming collection" : hasStoredRewards ? "Stored visits available" : "")
            .accessibilityIdentifier("visitors.claim").gardenOverlayTarget()
            .contextMenu { Button("Collect stored visits") { }.disabled(true) }
    }
}

@MainActor
struct VisitorSummaryHeader: View {
    @ObservedObject var store: VisitorCoordinator
    let attraction: String?
    var showsTokens = true
    var gems: String? = nil
    var gemProgress: AccountProgressDisplay? = nil
    var fallbackTokens: String? = nil
    var openGems: () -> Void = {}
    var floatingActions = false
    let information: () -> Void
    var body: some View {
        GardenSummaryHeader(tokens: store.summary == nil && store.confirmedTokenBalance == nil ? fallbackTokens :
            (gems == nil ? store.tokenBalance : AccountDisplay.amount(store.tokenBalance)),
            attraction: attraction,
            stored: store.summary.map { "\($0.claimableVisits)/\($0.capacity)" },
            storedAccessibility: store.summary.map { "\($0.claimableVisits) stored visits, capacity \($0.capacity)" },
            canCollect: store.canCollect,
            hasStoredRewards: (store.summary.flatMap { ExactAmount.integer($0.claimableVisits) } ?? 0) > 0,
            collecting: store.collecting, pendingWelcome: store.pendingWelcomeFeedback,
            pendingCollection: store.pendingCollectionFeedback,
            tokenReward: store.tokenRewards.first, tokenRewardFinished: { store.finishTokenFeedback($0) },
            showsTokens: showsTokens, gems: gems, gemProgress: gemProgress, openGems: openGems,
            floatingActions: floatingActions, information: information,
            collect: { Task { await store.claim() } })
    }
}

@MainActor
struct VisitorBrowsingStatus: View {
    @ObservedObject var store: VisitorCoordinator
    let gardenConnection: GardenStatusLine?
    let loadingPlants: Bool

    var body: some View {
        if let gardenConnection {
            gardenConnection
        } else if !store.connected, !VisitorRecoveryNotice.isDetailed(store), let message = store.gardenMessage {
            let interrupted = message == "Visitors paused. " + PlayerMessage.connectionInterrupted
            GardenStatusLine(message: interrupted ? "Connection interrupted · Visitors paused" : message,
                symbol: "wifi.slash", retry: retry)
        } else if loadingPlants {
            GardenStatusLine(message: "Loading plants…", showsProgress: true)
        } else if !store.connected, !VisitorRecoveryNotice.isDetailed(store) {
            GardenStatusLine(message: store.summary == nil ? "Connecting visitors…" : "Visitors paused",
                             retry: retry)
        }
    }

    private var retry: GardenStatusLine.Retry {
        .init(title: "Retry visitors", identifier: "visitors.retry", enabled: !store.busy) {
            Task { await store.tick(force: true) }
        }
    }
}

@MainActor
struct VisitorRecoveryNotice: View {
    @ObservedObject var store: VisitorCoordinator

    static func isDetailed(_ store: VisitorCoordinator) -> Bool {
        store.recoveryLocked || store.pending != nil ||
            (store.gardenMessage != nil && store.feedback?.source != .visitorConnection)
    }

    var body: some View {
        if Self.isDetailed(store) && store.needsRecoveryNotice {
            VStack(alignment: .leading, spacing: 6) {
                if let message = store.gardenMessage {
                    Text(message).font(.caption).accessibilityIdentifier("visitors.status")
                } else if !store.connected && store.summary == nil {
                    Text("Connecting visitors…").font(.caption)
                }
                if !store.connected && store.summary != nil {
                    Text("Visitor values are last confirmed.").font(.caption)
                }
                if !store.connected || store.recoveringRequest {
                    if store.recoveryLocked {
                        Text("Sign in again through Settings → Account and sign-in. Your saved request is retained.").font(.caption)
                    } else {
                        Button("Retry visitors") { Task { await store.tick(force: true) } }
                            .buttonStyle(.journalSecondary)
                            .disabled(store.busy).frame(minHeight: 44).accessibilityIdentifier("visitors.retry")
                    }
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .modifier(GardenOutline()).gardenOverlayTarget().padding(.horizontal, 12)
        }
    }
}

@MainActor
struct VisitorInformation: View {
    @ObservedObject var store: VisitorCoordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let value = store.summary {
                Text("Last confirmed values").font(.caption).foregroundStyle(JournalTheme.secondary)
                QuantityDetailRow(metric: "attraction", title: "Garden attraction", value: ExactAmount.water(value.totalAttractionMicroUnits))
                QuantityDetailRow(metric: "offline_visitor_rate", title: "Away rate", value: "\(value.offlineVisitsPerHour) visits/hour")
                if let activeRate = value.activeVisitsPerHour {
                    QuantityDetailRow(metric: "active_visitor_rate", title: "Active arrival target", value: "\(activeRate) visitors/hour")
                }
                if let seconds = value.secondsUntilFull {
                    Text(seconds == 0 ? "Storage is full" : "About \(max(1, (seconds + 59) / 60)) minutes until full while away")
                } else {
                    Text("Time to full is available while away and producing visits.")
                }
                Text("Hosted: \(value.hostedTotal)")
                Text("Active: \(value.hostedActive)")
                Text("Collected: \(value.hostedOffline)")
                if value.isFixture {
                    Text("Provisional development rates and rewards").font(.caption).foregroundStyle(JournalTheme.secondary)
                }
            } else {
                Text("Visitor information is unavailable. Return to Garden and retry visitors.")
            }
        }
    }
}
