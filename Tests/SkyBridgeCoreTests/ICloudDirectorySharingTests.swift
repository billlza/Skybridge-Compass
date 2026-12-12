import XCTest
@testable import SkyBridgeCore

@MainActor
final class ICloudDirectorySharingTests: XCTestCase {
    func testOnlyTheBoundRequestEnvelopeCanRequestASnapshot() throws {
        let id = UUID()
        let legacy = Data(#"{"ping":{"id":1}}"#.utf8)
        XCTAssertNil(try ICloudDirectorySharing.Request.decode(legacy))
        func frame(_ fields: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: fields)
        }
        let tagged = ["kind": ICloudDirectorySharing.requestKind, "requestId": id.uuidString]
        XCTAssertEqual(try ICloudDirectorySharing.Request.decode(frame(tagged))?.requestId, id)
        XCTAssertThrowsError(try ICloudDirectorySharing.Request.decode(frame(tagged.merging(["keys": "x"]){$1})))
        XCTAssertThrowsError(try ICloudDirectorySharing.Request.decode(frame(["kind": ICloudDirectorySharing.requestKind, "requestId": "invalid"])))
        XCTAssertThrowsError(try SharedICloudDevice(name: "line\nbreak", model: "Mac", online: true, lastSeen: Date()))
    }

    func testDeniedRequestNeverReadsAndReplayCannotReopen() async {
        let service = ICloudDirectorySharing()
        var opens = 0, reads = 0
        var choose: (@MainActor (Bool) -> Void)?
        service.install(open: { _, done in opens += 1; choose = done; return {} }, read: { reads += 1; return [] })
        let req = ICloudDirectorySharing.Request(kind: ICloudDirectorySharing.requestKind, requestId: UUID())
        let received = expectation(description: "authenticated refusal")
        service.receive(req, peer: "Linux", isCurrent: { true }) { reply in
            XCTAssertEqual(reply.requestId, req.requestId)
            XCTAssertEqual(reply.status, .declined)
            XCTAssertTrue(reply.devices.isEmpty)
            received.fulfill()
        }
        choose?(false)
        service.receive(req, peer: "Linux", isCurrent: { true }) { _ in XCTFail("replayed request") }
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(reads, 0)
    }

    func testChangingSessionBeforeConsentDoesNotReleaseData() {
        let service = ICloudDirectorySharing()
        final class Owner { var current = true }
        let owner = Owner()
        var choose: (@MainActor (Bool) -> Void)?
        service.install(open: { _, done in choose = done; return {} }, read: { XCTFail("read retired owner"); return [] })
        service.receive(.init(kind: ICloudDirectorySharing.requestKind, requestId: UUID()), peer: "Linux",
                        isCurrent: { owner.current }) { _ in XCTFail("sent to replacement owner") }
        XCTAssertNotNil(choose)
        owner.current = false
        choose?(true)
    }

    func testApprovedSnapshotContainsOnlyDisplayFieldsAndIsReadOnce() async throws {
        let service = ICloudDirectorySharing()
        let device = try SharedICloudDevice(name: "Tablet", model: "iPad", online: true,
                                             lastSeen: Date(timeIntervalSince1970: 1_700_000_000))
        var choose: (@MainActor (Bool) -> Void)?, reads = 0
        service.install(open: { _, done in choose = done; return {} }, read: { reads += 1; return [device] })
        let id = UUID()
        let sent = expectation(description: "shared projection")
        service.receive(.init(kind: ICloudDirectorySharing.requestKind, requestId: id), peer: "Linux", isCurrent: { true }) { reply in
            XCTAssertEqual(reply.status, .shared)
            XCTAssertEqual(reply.devices, [device])
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
            XCTAssertEqual(object["kind"] as? String, "skybridge.icloud-directory.response.v1")
            let rows = try XCTUnwrap(object["devices"] as? [[String: Any]])
            XCTAssertEqual(Set(rows[0].keys), ["name","model","online","lastSeenMs"])
            sent.fulfill()
        }
        choose?(true)
        choose?(true)
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(reads, 1)
    }
}
