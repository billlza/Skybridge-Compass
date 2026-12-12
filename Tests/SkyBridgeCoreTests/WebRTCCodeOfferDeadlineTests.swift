import Foundation
import XCTest
@testable import SkyBridgeCore

@MainActor
final class WebRTCCodeOfferDeadlineTests: XCTestCase {
    func testLatePeerReceivesFullTransportBudgetAndDuplicatesCannotRenewIt() {
        let start = ContinuousClock.now
        let timeout = WebRTCCodeOfferDeadline(sessionID: "room", startToken: UUID(),
                                              leaseDeadline: start + .seconds(600))
        XCTAssertEqual(timeout.action(at: start + .seconds(61), replacing: false, transportReady: false), .keep)
        XCTAssertTrue(timeout.admitPeer(at: start + .seconds(65), timeoutSeconds: 30))
        XCTAssertEqual(timeout.phase, .connecting(until: start + .seconds(95), seconds: 30))
        XCTAssertFalse(timeout.admitPeer(at: start + .seconds(93), timeoutSeconds: 120))
        XCTAssertEqual(timeout.action(at: start + .seconds(94), replacing: false, transportReady: false), .keep)
        XCTAssertEqual(timeout.action(at: start + .seconds(95), replacing: false, transportReady: false),
                       .transportTimedOut(seconds: 30))
    }

    func testLeaseBoundsOnlyTheListenerAndCannotTerminateAnAdmittedOrReadyTransport() {
        let start = ContinuousClock.now
        let expiry = start + .seconds(600)
        let unclaimed = WebRTCCodeOfferDeadline(sessionID: "room", startToken: UUID(), leaseDeadline: expiry)
        XCTAssertEqual(unclaimed.action(at: start, replacing: true, transportReady: false), .retireIdleListener)
        XCTAssertEqual(unclaimed.action(at: expiry, replacing: false, transportReady: false), .retireIdleListener)
        XCTAssertFalse(unclaimed.admitPeer(at: expiry, timeoutSeconds: 30))
        XCTAssertEqual(unclaimed.action(at: expiry, replacing: false, transportReady: true), .transportAlreadyReady)
        let admitted = WebRTCCodeOfferDeadline(sessionID: "room", startToken: UUID(), leaseDeadline: expiry)
        XCTAssertTrue(admitted.admitPeer(at: expiry - .seconds(1), timeoutSeconds: 30))
        XCTAssertEqual(admitted.action(at: expiry, replacing: false, transportReady: false), .keep)
        XCTAssertEqual(admitted.action(at: expiry, replacing: true, transportReady: false), .keep)
        XCTAssertEqual(admitted.action(at: expiry + .seconds(29), replacing: false, transportReady: false),
                       .transportTimedOut(seconds: 30))
        XCTAssertEqual(admitted.action(at: expiry + .seconds(29), replacing: false, transportReady: true),
                       .transportAlreadyReady)
    }

    func testEarlyPeerBudgetSurvivesAttachingExactSessionAndNeverTransfersToReplacement() {
        let start = ContinuousClock.now
        let token = UUID(), snapshot = UUID()
        let first = NSObject(), other = NSObject()
        let window = WebRTCCodeOfferDeadline(sessionID: "same-room", startToken: token,
                                             leaseDeadline: start + .seconds(600))
        XCTAssertTrue(window.owns(session: nil, startIsCurrent: true))
        XCTAssertFalse(window.owns(session: nil, startIsCurrent: false))
        XCTAssertTrue(window.admitPeer(at: start + .seconds(20), timeoutSeconds: 15))
        window.attach(ObjectIdentifier(other), startToken: UUID(), snapshotToken: UUID())
        XCTAssertNil(window.sessionOwner)
        window.attach(ObjectIdentifier(first), startToken: token, snapshotToken: snapshot)
        XCTAssertEqual(window.snapshotToken, snapshot)
        XCTAssertTrue(window.owns(session: ObjectIdentifier(first), startIsCurrent: false))
        XCTAssertFalse(window.owns(session: ObjectIdentifier(other), startIsCurrent: true))
        XCTAssertFalse(window.owns(session: nil, startIsCurrent: true))
        window.attach(ObjectIdentifier(other), startToken: token, snapshotToken: UUID())
        XCTAssertEqual(window.sessionOwner, ObjectIdentifier(first))
        XCTAssertEqual(window.snapshotToken, snapshot)
        XCTAssertFalse(window.admitPeer(at: start + .seconds(32), timeoutSeconds: 15))
        XCTAssertEqual(window.action(at: start + .seconds(35), replacing: false, transportReady: false),
                       .transportTimedOut(seconds: 15))
    }

    func testOnlyIssuedCodeUsesLeaseWhileQRKeepsItsEagerWatchdog() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/RemoteConnection/CrossNetworkConnectionManager.swift"), encoding: .utf8)
        func region(_ start: String, _ end: String) throws -> Substring {
            let a = try XCTUnwrap(source.range(of: start))
            let b = try XCTUnwrap(source.range(of: end, range: a.upperBound..<source.endIndex))
            return source[a.lowerBound..<b.lowerBound]
        }
        let issue = try region("public func issueConnectionCode(", "private func requireCurrentIssuedConnectionCode(")
        XCTAssertTrue(issue.contains("issuedCodeExpiresAt: expiresAt"))
        let startup = try region("private func startWebRTCOfferSessionWithDynamicCredentials(", "private func establishWebRTCConnection(")
        XCTAssertTrue(startup.contains("if issuedWindow == nil"))
        XCTAssertTrue(startup.contains("source: \"connection-code-offerer\""))
        XCTAssertTrue(startup.contains("issuedWindow?.attach(ObjectIdentifier(session), startToken: offerStartToken, snapshotToken: snapshotMetadata.snapshotToken)"))
        let signaling = try region("private func handleSignalingEnvelope(", "private func shouldWakeOffererFromRemoteJoin(")
        let ingest = try XCTUnwrap(signaling.range(of: "try await ingestWebRTCJoinBootstrapPayload("))
        let owner = try XCTUnwrap(signaling.range(of: "webrtcSessionsBySessionId[env.sessionId] === joinOwnerSession", range: ingest.upperBound..<signaling.endIndex))
        XCTAssertNotNil(signaling.range(of: "observeCodeOfferPeer(in: env.sessionId)", range: owner.upperBound..<signaling.endIndex))
        let displayExpiry = try region("private func scheduleConnectionCodeLeaseInvalidation(", "private func scanServerBackedQRCodeInvite(")
        XCTAssertFalse(displayExpiry.contains("cleanupWebRTCSession("))
        XCTAssertFalse(displayExpiry.contains("authorityBoundWebRTCBootstrapSessionIds.remove"))
        XCTAssertTrue(source.contains("for window in codeOfferDeadlines.values { window.task?.cancel() }"))
    }
}
