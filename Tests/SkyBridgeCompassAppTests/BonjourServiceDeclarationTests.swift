import Foundation
import SkyBridgeProtocolCore
import XCTest

final class BonjourServiceDeclarationTests: XCTestCase {
    func testMacBundlesDeclareBothListenersAndTheControlService() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let required = Set([
            BonjourInteropProtocolContract.controlServiceType,
            BonjourInteropProtocolContract.fileTransferServiceType,
            BonjourInteropProtocolContract.remoteControlServiceType
        ])
        for path in [
            "Sources/SkyBridgeCompassApp/Info.plist",
            "XcodeSupport/SkyBridgeCompassMac/Info.plist"
        ] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let declared = try XCTUnwrap(plist["NSBonjourServices"] as? [String], path)
            XCTAssertTrue(required.isSubset(of: Set(declared)), "\(path) is missing \(required.subtracting(declared).sorted())")
        }
    }
}
