import Foundation

/// Shared by native tests and portable Swift; no Apple-framework substitutes.
enum RenderPolicyChecks {
    static func run() throws -> Int {
        var count = 0
        func check(_ condition: Bool, _ message: String) throws {
            count += 1
            if !condition { throw NSError(domain: "RenderPolicyChecks", code: count,
                userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        for (lowerResolution, multiplier) in [(false, 0.85), (true, 0.70)] {
            for native in [1.0, 2.0, 3.0] {
                let scale = GardenRenderPolicy.renderScale(nativeScale: native, lowerResolution: lowerResolution)
                try check(abs(scale - native * multiplier) < 0.00001, "Scale relative to native display")
                let reapplied = GardenRenderPolicy.renderScale(nativeScale: native, lowerResolution: lowerResolution)
                try check(abs(reapplied - scale) < 0.00001, "Repeated application does not compound")
            }
        }
        let standard = GardenRenderPolicy.renderScale(nativeScale: 1, lowerResolution: false)
        try check(abs(pow(standard, 2) - 0.7225) < 0.00001, "Default 3D pixel ratio")
        var policy = GardenRenderPolicy()
        policy.update(thermal: .nominal, lowPower: false, now: 0)
        try check(!policy.conservesEffects && policy.recoveryDelay(now: 0) == nil, "Normal appearance")
        policy.update(thermal: .fair, lowPower: false, now: 1)
        try check(!policy.conservesEffects, "Fair thermal state preserves normal effects")
        policy.update(thermal: .serious, lowPower: false, now: 2)
        try check(policy.conservesEffects && policy.recoveryDelay(now: 2) == nil, "Immediate pressure response")
        policy.update(thermal: .nominal, lowPower: false, now: 10)
        try check(policy.conservesEffects && policy.recoveryDelay(now: 10) == 30, "Start cooldown")
        policy.update(thermal: .nominal, lowPower: false, now: 39)
        try check(policy.conservesEffects, "No early recovery")
        policy.update(thermal: .critical, lowPower: false, now: 39.5)
        try check(policy.conservesEffects && policy.recoveryDelay(now: 39.5) == nil, "New pressure resets cooldown")
        policy.update(thermal: .fair, lowPower: false, now: 50)
        policy.update(thermal: .nominal, lowPower: false, now: 79.9)
        try check(policy.conservesEffects, "Continuous cooling required")
        policy.update(thermal: .nominal, lowPower: false, now: 80)
        try check(!policy.conservesEffects && policy.recoveryDelay(now: 80) == nil, "Recover after 30 seconds")
        policy.update(thermal: .nominal, lowPower: true, now: 81)
        try check(policy.conservesEffects, "Respect Low Power Mode")
        let defaults = GardenRenderPolicy.Preferences()
        let reduced = GardenRenderPolicy.Preferences(shadowsEnabled: false, reducedGrowthEffects: true)
        try check(!defaults.showsShadows(conservesEffects: policy.conservesEffects), "Power mode disables default shadows")
        try check(defaults.usesReducedGrowthEffects(conservesEffects: policy.conservesEffects), "Power mode lowers default effect budget")
        try check(!reduced.showsShadows(conservesEffects: policy.conservesEffects), "Manual shadows off during power mode")
        try check(reduced.usesReducedGrowthEffects(conservesEffects: policy.conservesEffects), "Manual effects reduced during power mode")
        policy.update(thermal: .nominal, lowPower: false, now: 90)
        policy.update(thermal: .nominal, lowPower: false, now: 120)
        try check(!policy.conservesEffects, "Recover from Low Power Mode")
        try check(defaults.showsShadows(conservesEffects: policy.conservesEffects), "Default shadows recover")
        try check(!defaults.usesReducedGrowthEffects(conservesEffects: policy.conservesEffects), "Default effect budget recovers")
        try check(!reduced.showsShadows(conservesEffects: policy.conservesEffects), "Manual shadows stay off after recovery")
        try check(reduced.usesReducedGrowthEffects(conservesEffects: policy.conservesEffects), "Manual effects stay reduced after recovery")
        try check(GardenRenderPolicy.playsGardenAnimations(enabled: true, motionEnabled: true, active: true,
                                                           conservesEffects: false), "Play garden animations by default")
        try check(!GardenRenderPolicy.playsGardenAnimations(enabled: false, motionEnabled: true, active: true,
                                                            conservesEffects: false), "Honor the gameplay setting")
        try check(!GardenRenderPolicy.playsGardenAnimations(enabled: true, motionEnabled: false, active: true,
                                                            conservesEffects: false), "Honor Reduce Motion")
        try check(!GardenRenderPolicy.playsGardenAnimations(enabled: true, motionEnabled: true, active: false,
                                                            conservesEffects: false), "Pause inactive gardens")
        try check(!GardenRenderPolicy.playsGardenAnimations(enabled: true, motionEnabled: true, active: true,
                                                            conservesEffects: true), "Honor power and thermal safeguards")
        return count
    }
}
