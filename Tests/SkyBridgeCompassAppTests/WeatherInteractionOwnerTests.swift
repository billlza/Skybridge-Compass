import AppKit
import Combine
import XCTest
@testable import SkyBridgeCompassApp
@testable import SkyBridgeCore

@MainActor
final class WeatherInteractionOwnerTests: XCTestCase {
    func testFogPointerUsesItsOwnWindowAndTopLeftViewportCoordinates() throws {
        let frame = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer { window.close(); other.close() }
        let content = NSView(frame: frame)
        window.contentView = content
        let tracker = MouseTrackingNSView(frame: CGRect(x: 60, y: 55, width: 240, height: 140))
        content.addSubview(tracker)
        func move(in source: NSWindow, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: x, y: y), modifierFlags: [],
                                             timestamp: 0, windowNumber: source.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 0, pressure: 0))
        }
        XCTAssertEqual(tracker.location(for: try move(in: window, x: 85, y: 176)), CGPoint(x: 25, y: 19))
        XCTAssertEqual(tracker.location(for: try move(in: window, x: 257, y: 74)), CGPoint(x: 197, y: 121))
        XCTAssertNil(tracker.location(for: try move(in: other, x: 85, y: 176)))
        XCTAssertNil(tracker.location(for: try move(in: window, x: 50, y: 176)))
    }

    func testWeatherPublicationsReachRendererWithoutInvalidatingScreenOwner() async {
        let owner = WeatherInteractionOwner()
        // Let the controller's existing startup task run, then stop its clock so
        // this regression exercises a deterministic real controller publication.
        await Task.yield()
        owner.manager.stop()

        var screenInvalidations = 0
        var rendererInvalidations = 0
        let screenSubscription = owner.objectWillChange.sink { screenInvalidations += 1 }
        let rendererSubscription = owner.manager.objectWillChange.sink { rendererInvalidations += 1 }

        withExtendedLifetime((screenSubscription, rendererSubscription)) {
            owner.manager.resetDisperseState()
        }

        XCTAssertGreaterThan(rendererInvalidations, 0, "The weather renderer must still receive interaction updates.")
        XCTAssertEqual(screenInvalidations, 0, "Frame publications must not rebuild the login form or navigation tree.")
        XCTAssertEqual(owner.manager.globalOpacity, 1)
        XCTAssertEqual(owner.manager.disperseEnergy, 0)
    }
}
