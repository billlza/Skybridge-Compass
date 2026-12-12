#if os(macOS)
import Combine
import Foundation
import XCTest
@testable import SkyBridgeCore

final class ICloudDirectoryAccountBindingTests: XCTestCase {
    @MainActor
    func testBackgroundKVSNotificationsReachTheMainActorInPostingOrder() async {
        let center = NotificationCenter()
        let delivered = expectation(description: "KVS changes delivered to the main actor")
        delivered.expectedFulfillmentCount = 3
        var reasons: [Bool] = []
        let subscription = iCloudDeviceDiscoveryManager.accountChanges(for: .default, in: center)
            .sink { reason in
                MainActor.preconditionIsolated()
                reasons.append(reason)
                delivered.fulfill()
            }
        defer { subscription.cancel() }
        DispatchQueue(label: "skybridge.test.kvs-callback").async {
            for reason in [NSUbiquitousKeyValueStoreServerChange, NSUbiquitousKeyValueStoreAccountChange,
                           NSUbiquitousKeyValueStoreInitialSyncChange] {
                center.post(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                            object: NSUbiquitousKeyValueStore.default,
                            userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: reason])
            }
        }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(reasons, [false, true, false])
    }

    func testIdentityChangeCannotReadEarlierStore() {
        var scope = ICloudDirectoryAccountBinding()
        XCTAssertEqual(scope.validate("first" as NSString), .available)
        XCTAssertEqual(scope.validate("second" as NSString), .changed)
        XCTAssertEqual(scope.validate("second" as NSString), .changed)
        scope.storeDidChangeAccount()
        XCTAssertEqual(scope.validate("second" as NSString), .available)
    }

    func testStoreChangeCannotUseIdentityFromEarlierAccount() {
        var scope = ICloudDirectoryAccountBinding()
        XCTAssertEqual(scope.validate("first" as NSString), .available)
        scope.storeDidChangeAccount()
        XCTAssertEqual(scope.validate("first" as NSString), .changed)
        XCTAssertEqual(scope.validate("second" as NSString), .available)
    }

    func testMissingIdentityIsUnavailableAndOriginalAccountCanReturn() {
        var scope = ICloudDirectoryAccountBinding()
        XCTAssertEqual(scope.validate(nil), .missing)
        XCTAssertEqual(scope.validate("first" as NSString), .available)
        XCTAssertEqual(scope.validate(nil), .missing)
        scope.storeDidChangeAccount()
        XCTAssertEqual(scope.validate(nil), .missing)
        XCTAssertEqual(scope.validate("first" as NSString), .available)
        XCTAssertEqual(scope.validate("first" as NSString), .available)
    }
}
#endif
