import XCTest
@testable import SkyBridgeAppleTransport
@testable import SkyBridgeCore
import SkyBridgeProtocolCore

@MainActor
final class WebRTCExplicitDepartureTests: XCTestCase {
    private let handle = WebSocketSignalingClient.SignalingHandleID(
        sessionId: "ROOM-A", backend: .urlSession, generation: 5
    )

    func testPairedDepartureRequiresItsAuthenticatedControlOwnerAndExactDevice() throws {
        let wire = Data(#"{"peerDisconnecting":{"deviceId":"paired-linux","sentAt":0}}"#.utf8)
        guard case .peerDisconnecting(let notice) = try JSONDecoder().decode(AppMessage.self, from: wire)
        else { return XCTFail("Expected the Linux peerDisconnecting control message") }
        func accepted(_ claimed: String? = "paired-linux", _ verified: String? = "paired-linux",
                      _ lane: WebRTCAppSecurePacketType = .appControl, _ suite: CryptoSuite = .mlkem768MLDSA65,
                      current: Bool = true) -> Bool {
            CrossNetworkConnectionManager.acceptsAuthenticatedPeerDeparture(
                claimedDeviceID: claimed, verifiedDeviceID: verified, packetType: lane,
                negotiatedSuite: suite, ownsSecureSession: current
            )
        }
        XCTAssertTrue(accepted(notice.deviceId))
        XCTAssertTrue(accepted(notice.deviceId, "paired-linux", .appControl, .qperiaptABI2PolicyBound))
        XCTAssertFalse(accepted("another-linux"))
        XCTAssertFalse(accepted(nil))
        XCTAssertFalse(accepted(notice.deviceId, nil))
        XCTAssertFalse(accepted(" paired-linux", " paired-linux"))
        XCTAssertFalse(accepted(notice.deviceId, "paired-linux", .fileTransfer))
        XCTAssertFalse(accepted(notice.deviceId, "paired-linux", .appControl, .x25519Ed25519))
        XCTAssertFalse(accepted(current: false))
    }

    func testDepartureRequiresExactRoomKnownDistinctPeerAndAuthenticatedRoute() throws {
        func notice(room: String = "ROOM-A", from: String = "mac", to: String? = "linux", token: String? = "test") -> WebRTCSignalingEnvelope? {
            WebSocketSignalingClient.directedLeave(sessionID: room, localID: from, remoteID: to, handle: handle, token: token)
        }
        let departure = try XCTUnwrap(notice())
        XCTAssertEqual(departure.type, .leave)
        XCTAssertEqual(departure.sessionId, "ROOM-A")
        XCTAssertEqual(departure.from, "mac")
        XCTAssertEqual(departure.to, "linux")
        XCTAssertEqual(departure.authToken, "test")
        XCTAssertNil(departure.payload)
        XCTAssertNil(notice(room: "ROOM-B"))
        XCTAssertNil(notice(from: " mac"))
        XCTAssertNil(notice(to: nil))
        XCTAssertNil(notice(to: ""))
        XCTAssertNil(notice(to: "MAC"))
        XCTAssertNil(notice(to: "mac "))
        XCTAssertNil(notice(token: nil))
        XCTAssertNil(notice(token: " "))
    }

    func testStaleDepartureCannotUseOrCloseReplacementAndUnboundDepartureCannotConnect() async throws {
        let client = WebSocketSignalingClient(
            url: try XCTUnwrap(URL(string: "wss://example.invalid/")), sessionId: "ROOM-A", generation: 5
        )
        let notice = try XCTUnwrap(WebSocketSignalingClient.directedLeave(
            sessionID: "ROOM-A", localID: "mac", remoteID: "linux", handle: handle, token: "test"
        ))
        func reject() async {
            do {
                try await client.sendLeave(notice, on: handle, until: ContinuousClock.now.advanced(by: .seconds(1)))
                XCTFail("A departure requires its original bound generation")
            } catch WebSocketSignalingClient.SignalingError.sendRequiresBound {
                // The idle or replacement client cannot accept the old departure.
            } catch { XCTFail("Unexpected departure error: \(error)") }
        }
        await reject()
        let initial = await client.currentHandleID()
        XCTAssertNil(initial)
        let replacement = WebSocketSignalingClient.SignalingHandleID(sessionId: "ROOM-A", backend: .urlSession, generation: 6)
        await client.testOnlySeedCurrentHandle(replacement)
        await client.testOnlyHandleText(handleId: replacement, text: #"{"type":"bound","sessionId":"ROOM-A"}"#)
        await reject()
        let current = await client.currentHandleID()
        let bound = await client.testOnlyIsBound()
        XCTAssertEqual(current, replacement)
        XCTAssertTrue(bound)
    }

    func testExplicitDepartureWaitsForPeerTransportToCloseAfterNotification() async {
        var actions: [String] = []
        var probes = 0
        let retired = WebRTCSession.RetiredTransport(peerHasClosed: {
            probes += 1
            return probes == 2
        }, close: { actions.append("dispose") })
        let result = await WebRTCExplicitDeparture.finish(retired, timeout: .seconds(1)) { _ in
            XCTAssertEqual(probes, 0)
            actions.append("send")
        }
        XCTAssertEqual(actions, ["send", "dispose"])
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(result, .peerClosed)
    }

    func testUnresponsivePeerReleasesOnlyRetiredTransportByDeadline() async {
        var sends = 0
        var closes = 0
        let retired = WebRTCSession.RetiredTransport(peerHasClosed: { false }, close: { closes += 1 })
        let result = await WebRTCExplicitDeparture.finish(retired, timeout: .milliseconds(30)) { _ in sends += 1 }
        XCTAssertEqual(result, .deadline)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(closes, 1)
    }

    func testCancellationAndWriteFailureDisposeWithoutPeerAcknowledgement() async {
        var closes = 0
        var probes = 0
        let retired = WebRTCSession.RetiredTransport(peerHasClosed: { probes += 1; return false }, close: { closes += 1 })
        let failed = await WebRTCExplicitDeparture.finish(retired, timeout: .seconds(1)) { _ in throw URLError(.networkConnectionLost) }
        XCTAssertEqual(failed, .unavailable)
        let task = Task { @MainActor in
            await WebRTCExplicitDeparture.finish(retired, timeout: .seconds(1)) { _ in XCTFail("Cancelled before send") }
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(closes, 2)
        XCTAssertEqual(probes, 0)
    }

    func testDepartureBeforeDataChannelIsInstalledDoesNotReportPeerAcknowledgement() async {
        var closed = false
        let outcome = await WebRTCExplicitDeparture.finish(.init(peerHasClosed: nil, close: { closed = true }), timeout: .seconds(1)) { _ in }
        XCTAssertEqual(outcome, .sentWithoutChannel)
        XCTAssertTrue(closed)
    }
}
