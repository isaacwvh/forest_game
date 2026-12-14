import XCTest
import SwiftUI
import UIKit
import Combine
@testable import MovementForest

@MainActor
final class RenderingPerformanceTests: XCTestCase {
    func testSharedRenderingPolicy() throws {
        XCTAssertEqual(try RenderPolicyChecks.run(), 36)
    }

    func testNativeScaleRemainsStableAcrossMountsAndPickingUsesPoints() {
        let renderer = RealityGardenRenderer()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let controller = UIViewController()
        window.rootViewController = controller
        renderer.view.frame = window.bounds
        window.makeKeyAndVisible()
        defer { renderer.stop(); window.isHidden = true }
        for _ in 0..<3 {
            controller.view.addSubview(renderer.view)
            XCTAssertEqual(renderer.view.contentScaleFactor, window.screen.scale * 0.85, accuracy: 0.0001)
            XCTAssertEqual(renderer.view.bounds.size, window.bounds.size)
            renderer.view.removeFromSuperview()
        }
    }

    func testPresentationImagesReuseDecodeAndEvictOnMemoryPressure() throws {
        let path = "oak/v1/ui/oak-sprout-standard.png"
        let first = try XCTUnwrap(PresentationAssets.image(path, maximumPixels: 128))
        let again = try XCTUnwrap(PresentationAssets.image(path, maximumPixels: 128))
        XCTAssertTrue(first === again)
        let smaller = try XCTUnwrap(PresentationAssets.image(path, maximumPixels: 64))
        XCTAssertLessThanOrEqual(max(smaller.size.width, smaller.size.height), 64)
        XCTAssertFalse(first === smaller)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let reloaded = try XCTUnwrap(PresentationAssets.image(path, maximumPixels: 128))
        XCTAssertFalse(first === reloaded)
        XCTAssertNil(PresentationAssets.image(path, maximumPixels: 0))
    }

    #if DEBUG
    func testMountedGardenAppliesDisplaySettingsAndRespectsPowerRecovery() async throws {
        var uptime: TimeInterval = 0
        let performance = GardenPerformanceMonitor(uptime: { uptime })
        performance.update(thermal: .nominal, lowPower: false)
        uptime += GardenRenderPolicy.recoverySeconds
        performance.update(thermal: .nominal, lowPower: false)
        let renderer = RealityGardenRenderer(visitorModels: VisitorModelLibrary.shared, performance: performance)
        let suite = "rendering-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let content = GardenSceneView(renderer: renderer, garden: DevelopmentScene.single.garden(),
                                      catalog: try BundleAssetCatalog(), active: false)
            .defaultAppStorage(defaults)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            renderer.stop()
            defaults.removePersistentDomain(forName: suite)
        }

        func waitForAppearance(scale: CGFloat, shadows: Bool) async throws {
            for _ in 0..<100 {
                if renderer.view.window === window && !renderer.view.bounds.isEmpty &&
                    abs(renderer.view.contentScaleFactor - scale) < 0.0001 && renderer.gardenShadowsActive == shadows { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(renderer.view.window === window)
            XCTAssertFalse(renderer.view.bounds.isEmpty)
            XCTAssertEqual(renderer.view.contentScaleFactor, scale, accuracy: 0.0001)
            XCTAssertEqual(renderer.gardenShadowsActive, shadows)
        }

        let standard = window.screen.scale * 0.85
        let lower = window.screen.scale * 0.70
        try await waitForAppearance(scale: standard, shadows: true)
        let bounds = renderer.view.bounds
        defaults.set(true, forKey: GardenRenderPolicy.lowerGardenResolutionKey)
        defaults.set(false, forKey: GardenRenderPolicy.gardenShadowsEnabledKey)
        try await waitForAppearance(scale: lower, shadows: false)
        XCTAssertEqual(renderer.view.bounds, bounds)

        performance.update(thermal: .nominal, lowPower: true)
        performance.update(thermal: .nominal, lowPower: false)
        uptime += GardenRenderPolicy.recoverySeconds
        performance.update(thermal: .nominal, lowPower: false)
        XCTAssertFalse(renderer.conservesEffects)
        try await waitForAppearance(scale: lower, shadows: false)

        defaults.set(false, forKey: GardenRenderPolicy.lowerGardenResolutionKey)
        defaults.set(true, forKey: GardenRenderPolicy.gardenShadowsEnabledKey)
        try await waitForAppearance(scale: standard, shadows: true)
    }

    func testRootObservesNavigationButNotSelectionAndPreviewUpdates() async throws {
        let connection = GardenConnection()
        await connection.installPresentationFixture(assets: try BundleAssetCatalog())
        let editor = try XCTUnwrap(connection.editor)
        for _ in 0..<8 { await Task.yield() }
        let observer = RootPresentationObserver(connection: connection)
        var changes = 0
        let subscription = observer.objectWillChange.sink { changes += 1 }
        editor.selectedID = UUID()
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(changes, 0)
        editor.editing = true
        for _ in 0..<8 { await Task.yield() }
        XCTAssertGreaterThan(changes, 0)
        let beforePreview = changes
        editor.selectedID = UUID(); editor.adultPreview = true
        for _ in 0..<8 { await Task.yield() }
        XCTAssertEqual(changes, beforePreview)
        withExtendedLifetime(subscription) {}
        connection.disconnect()
    }
    #endif
}
