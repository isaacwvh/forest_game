import Foundation

/// Rendering choices only. Never changes game time, requests, rewards or input.
struct GardenRenderPolicy {
    static let gardenAnimationsEnabledKey = "gardenAnimationsEnabled"
    static let gardenShadowsEnabledKey = "gardenShadowsEnabled"
    static let lowerGardenResolutionKey = "lowerGardenResolution"
    static let reducedGardenEffectsKey = "reducedGardenEffects"
    static let recoverySeconds: TimeInterval = 30

    struct Preferences: Equatable {
        var shadowsEnabled = true
        var lowerResolution = false
        var reducedGrowthEffects = false

        func showsShadows(conservesEffects: Bool) -> Bool {
            shadowsEnabled && !conservesEffects
        }

        func usesReducedGrowthEffects(conservesEffects: Bool) -> Bool {
            reducedGrowthEffects || conservesEffects
        }
    }

    enum ThermalState: Equatable { case nominal, fair, serious, critical }
    private(set) var conservesEffects = false
    private var recoveryStarted: TimeInterval?

    static func renderScale(nativeScale: Double, lowerResolution: Bool) -> Double {
        nativeScale * (lowerResolution ? 0.70 : 0.85)
    }

    static func playsGardenAnimations(enabled: Bool, motionEnabled: Bool, active: Bool, conservesEffects: Bool) -> Bool {
        enabled && motionEnabled && active && !conservesEffects
    }

    /// Require a continuous cool interval before restoring optional GPU work.
    mutating func update(thermal: ThermalState, lowPower: Bool, now: TimeInterval) {
        if lowPower || thermal == .serious || thermal == .critical {
            conservesEffects = true
            recoveryStarted = nil
        } else if conservesEffects {
            if recoveryStarted == nil { recoveryStarted = now }
            if now - (recoveryStarted ?? now) >= Self.recoverySeconds {
                conservesEffects = false
                recoveryStarted = nil
            }
        }
    }

    func recoveryDelay(now: TimeInterval) -> TimeInterval? {
        recoveryStarted.map { max(0, Self.recoverySeconds - (now - $0)) }
    }
}
