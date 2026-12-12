#if os(macOS)
import Foundation
import IOKit
import XCTest
@testable import PrivateSensorBridge
@testable import SkyBridgeCore

final class MacInventoryAndMonitoringTests: XCTestCase {
    func testSuccessfulEmptyRegistryIsAnAuthoritativeEmptyInventory() throws {
        let snapshot = try USBCConnectionManager.enumerateUSBDevicesByClassName("SkyBridgeAbsentUSBTestClass")
        XCTAssertEqual(snapshot.processedCount, 0)
        XCTAssertTrue(snapshot.devices.isEmpty)
    }

    func testFailedUSBQueryWithNullIteratorStillReportsTheActualError() {
        XCTAssertThrowsError(try USBCConnectionManager.enumerateUSBDevicesByClassName("IOUSBHostDevice", match: { _, _ in
            kIOReturnNotPermitted
        })) { error in
            guard case USBDeviceInventoryError.native("matching-services", let code) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(code, kIOReturnNotPermitted)
        }
    }

    func testDevicePercentageKeepsLowReadingsAndRejectsUnspecifiedUnits() {
        XCTAssertEqual(UnifiedMetricsBackend.deviceUtilization(in: ["Device Utilization %": 1]), 1)
        XCTAssertEqual(UnifiedMetricsBackend.deviceUtilization(in: ["Device Utilization %": 0.5]), 0.5)
        XCTAssertNil(UnifiedMetricsBackend.deviceUtilization(in: ["GPU Activity(%)": 101]))
        XCTAssertNil(UnifiedMetricsBackend.deviceUtilization(in: ["Device Utilization %": true]))
        XCTAssertNil(UnifiedMetricsBackend.deviceUtilization(in: ["usage": 0.4]))
    }

    func testVMCountersDoNotChargeTheFileCacheOrPurgedPagesAsAppMemory() {
        XCTAssertEqual(MonitorKernelReader.usedMemory(anonymous: 100, purgeable: 20, wired: 10, compressed: 15, pageSize: 4096, total: 200*4096), 105*4096)
        XCTAssertNil(MonitorKernelReader.usedMemory(anonymous: 99, purgeable: 0, wired: 10, compressed: 15, pageSize: 4096, total: 100*4096))
        XCTAssertNil(MonitorKernelReader.usage(previous: [1, 1, 1, 1], current: [1, 1, 1, 1]))
        XCTAssertEqual(MonitorKernelReader.usage(previous: [.max, 0, 0, 0], current: [0, 0, 3, 0]), 25)
    }

    func testNetworkUsesDecimalMbpsAndRebaselinesCountersOnRouteChangeOrReset() {
        func sample(_ t: Double, _ name: String, _ rx: UInt64, _ tx: UInt64) -> MonitorNetworkSample {
            .init(uptime: t, links: [name: .init(received: rx, sent: tx)])
        }
        let start = sample(20,"en0",1_000,150)
        let end = sample(22,"en0",251_000,125_150)
        XCTAssertEqual(end.rate(since: start)?.download, 1)
        XCTAssertEqual(end.rate(since: start)?.upload, 0.5)
        XCTAssertNil(sample(22,"utun1",251_000,125_150).rate(since: start))
        XCTAssertNil(sample(22,"en0",12,125_150).rate(since: start))
        XCTAssertNil(start.rate(since: start))
    }

    func testSensorErrorsCannotBeInterpretedAsZeroDegreesAndProfilesMatchTheChip() {
        XCTAssertFalse(PrivateSensorBridge.hasHIDReading(status: kIOReturnNotFound, bit: 1, temperature: 0))
        XCTAssertFalse(PrivateSensorBridge.hasHIDReading(status: 1, bit: 2, temperature: 0))
        XCTAssertTrue(PrivateSensorBridge.hasHIDReading(status: 1, bit: 1, temperature: 52))
        let m3 = PrivateSensorBridge.TemperatureProfile.forProcessor("Apple M3 Max")
        XCTAssertTrue(m3.gpu.contains("Tf14"))
        XCTAssertFalse(m3.cpu.contains("Tf14"))
        let m4 = PrivateSensorBridge.TemperatureProfile.forProcessor("Apple M4 Max")
        XCTAssertTrue(m4.gpu.contains("Tg1U"))
        XCTAssertFalse(m4.cpu.contains("Tp0P"))
        XCTAssertTrue(PrivateSensorBridge.TemperatureProfile.forProcessor("Unknown").cpu.isEmpty)
    }

    func testCancellationBeforeInstallingAHelperReplyCompletesOnce() async {
        let reply = PowerMetricsReply()
        reply.finish(nil)
        let value: Data? = await withCheckedContinuation { continuation in
            XCTAssertFalse(reply.install(continuation))
            reply.finish(Data([42]))
        }
        XCTAssertNil(value)
    }
}
#endif
