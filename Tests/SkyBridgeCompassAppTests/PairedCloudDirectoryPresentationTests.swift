import AppKit
import XCTest
import class SkyBridgeCore.iCloudDeviceDiscoveryManager
import class SkyBridgeCore.LocalizationManager
import struct SkyBridgeCore.iCloudDevice
@testable import SkyBridgeCompassApp

@MainActor
final class PairedCloudDirectoryPresentationTests: XCTestCase {
    func testOnlyReadyCanRepresentAnEmptyDirectory() throws {
        XCTAssertNoThrow(try DefaultCloudDeviceService.requireReady(.ready(deviceCount: 0)))
        XCTAssertThrowsError(try DefaultCloudDeviceService.requireReady(.error("iCloud unavailable"))) {
            XCTAssertEqual($0.localizedDescription, "iCloud unavailable")
        }
        for status in [SkyBridgeCore.iCloudDeviceDiscoveryManager.DiscoveryStatus.idle, .checking, .discovering] {
            XCTAssertThrowsError(try DefaultCloudDeviceService.requireReady(status))
        }
    }

    func testSuccessfulEmptyListShowsCompletedSync() async {
        let service = DirectoryService()
        let model = CloudDeviceListViewModel(service: service)
        await model.refreshDevices()
        XCTAssertEqual(model.accountStatusDescription,
                       LocalizationManager.shared.localizedString("discovery.icloud.status.synced"))
    }

    func testSourceLossClearsPreviouslyShownDevices() async throws {
        let service = DirectoryService()
        service.result = .success(try await PreviewCloudDeviceService().fetchDevices())
        let model = CloudDeviceListViewModel(service: service)
        await model.refreshDevices()
        XCTAssertFalse(model.devices.isEmpty)
        service.result = .failure(NSError(domain: "test.directory", code: 1))
        await model.refreshDevices()
        XCTAssertTrue(model.devices.isEmpty)
        XCTAssertTrue(model.authorizedDevices.isEmpty)
    }

    func testInactiveAppUsesItsVisiblePrimaryWindowAndRejectsAmbiguousWindows() {
        final class VisibleWindow: NSWindow {
            override var isVisible: Bool { true }
            override var canBecomeMain: Bool { true }
        }
        let one = VisibleWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let two = VisibleWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        XCTAssertTrue(PairedMacDirectorySharing.approvalWindow(main: nil, key: nil, ordered: [one]) === one)
        XCTAssertNil(PairedMacDirectorySharing.approvalWindow(main: nil, key: nil, ordered: [two, one]))
        one.identifier = NSUserInterfaceItemIdentifier("main")
        XCTAssertTrue(PairedMacDirectorySharing.approvalWindow(main: nil, key: nil, ordered: [two, one]) === one)
    }

    func testHiddenWindowCannotReceiveAConsentSheet() {
        let hidden = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        XCTAssertNil(PairedMacDirectorySharing.approvalWindow(main: hidden, key: nil, ordered: [hidden]))
    }
}


@MainActor
private final class DirectoryService: CloudDeviceService {
    var result: Result<[iCloudDevice], Error> = .success([])
    var currentDeviceId: String? { nil }
    func fetchDevices() async throws -> [iCloudDevice] { try result.get() }
    func refreshHeartbeat() async throws {}
}
