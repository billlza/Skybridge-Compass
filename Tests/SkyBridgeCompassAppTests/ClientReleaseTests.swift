import Foundation
import SkyBridgeProtocolCore
import XCTest

final class ClientReleaseTests: XCTestCase {
    func testAppleAppsAndWidgetIdentifyTheSameBeta() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for path in [
            "Sources/SkyBridgeCompassApp/Info.plist",
            "XcodeSupport/SkyBridgeCompassMac/Info.plist",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Supporting Files/Info.plist",
            "SkyBridge Compass iOS/Widgets/Info.plist"
        ] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let version = try XCTUnwrap(info["CFBundleShortVersionString"] as? String)
            let release = try XCTUnwrap(info["SkyBridgeReleaseVersion"] as? String)
            XCTAssertEqual(version, "0.1.0", path)
            XCTAssertEqual(release, "0.1.0-beta.1", path)
            XCTAssertEqual(SkyBridgeClientRelease.displayName(version: version, release: release), "0.1.0 Beta 1", path)
        }
    }

    func testOnlyCanonicalBetaIdentifiersAreFormatted() {
        XCTAssertEqual(SkyBridgeClientRelease.displayName(version: "1.2.3", release: nil), "1.2.3")
        XCTAssertEqual(SkyBridgeClientRelease.displayName(version: "1.2.3", release: "1.2.3-beta.01"), "1.2.3-beta.01")
        XCTAssertEqual(SkyBridgeClientRelease.displayName(version: "1.2.3", release: "1.2.3-rc.2"), "1.2.3-rc.2")
    }
}
