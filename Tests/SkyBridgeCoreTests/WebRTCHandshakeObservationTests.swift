import XCTest
@testable import SkyBridgeCore

@MainActor
final class WebRTCHandshakeObservationTests: XCTestCase {
    private func driver() throws -> HandshakeDriver {
        try HandshakeDriver(transport: MockDiscoveryTransport(), cryptoProvider: ClassicCryptoProvider(),
            protocolSignatureProvider: ClassicSignatureProvider(),
            protocolSigningKeyHandle: .softwareKey(Data(repeating: 1, count: 32)), sigAAlgorithm: .ed25519,
            identityPublicKey: encodeIdentityPublicKey(Data(repeating: 2, count: 32)), offeredSuites: [.x25519Ed25519])
    }

    func testRetiredDriverObservationDoesNotCancelTheLiveReader() async throws {
        let state = WebRTCHandshakeLoopState()
        let observed = try driver()
        state.driver = observed
        let query = Task { await observed.getCurrentState() }
        state.driver = nil // The outbound completion owner publishes keys and retires its driver.
        _ = await query.value
        XCTAssertFalse(try state.ownsObservation(of: observed, controlOwnerIsCurrent: true))
        let replacement = try driver()
        state.driver = replacement
        XCTAssertFalse(try state.ownsObservation(of: observed, controlOwnerIsCurrent: true))
        XCTAssertTrue(try state.ownsObservation(of: replacement, controlOwnerIsCurrent: true))
        XCTAssertThrowsError(try state.ownsObservation(of: replacement, controlOwnerIsCurrent: false)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testInitialOutboundPreparationCannotReplaceAnInboundDriverOrEstablishedKeys() throws {
        let state = WebRTCHandshakeLoopState()
        let outbound = try driver()
        let inbound = try driver()
        state.driver = inbound
        XCTAssertFalse(state.installInitialOutboundDriverIfIdle(outbound))
        XCTAssertTrue(state.driver === inbound)
        state.driver = nil
        state.sessionKeys = SessionKeys(sendKey: Data(repeating: 0x63, count: 32),
            receiveKey: Data(repeating: 0x64, count: 32), negotiatedSuite: .x25519Ed25519, role: .responder,
            transcriptHash: Data(repeating: 0x65, count: 32))
        XCTAssertFalse(state.installInitialOutboundDriverIfIdle(outbound))
        XCTAssertNil(state.driver)
        XCTAssertEqual(WebRTCHandshakeLoopState.diagnosticPhase(.established(sessionKeys: try XCTUnwrap(state.sessionKeys))), "established")
        state.sessionKeys = nil
        XCTAssertTrue(state.installInitialOutboundDriverIfIdle(outbound))
        XCTAssertTrue(state.driver === outbound)
    }

    func testInitialDriverBuildsItsPinnedTrustProviderAfterResolvingThePeer() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/RemoteConnection/CrossNetworkConnectionManager.swift"), encoding: .utf8)
        let resolution = try XCTUnwrap(source.range(of: "let peerResolutionDeadline ="))
        let pinned = try XCTUnwrap(source.range(of: "let currentPathTrustProvider = CurrentPathHandshakeTrustProvider("))
        let install = try XCTUnwrap(source.range(of: "trustProvider: currentPathTrustProvider"))
        XCTAssertLessThan(resolution.upperBound, pinned.lowerBound)
        XCTAssertLessThan(pinned.upperBound, install.lowerBound)
    }

    func testAuthenticatedHeartbeatLogsOncePerControlOwnerAndKeyEpoch() {
        let state = WebRTCHandshakeLoopState()
        let object = NSObject()
        let token = UUID()
        func identity(_ control: UUID, _ key: UInt8) -> WebRTCBoundSessionSecureOwnerIdentity {
            .init(sessionID: "test-session", sessionObjectIdentifier: ObjectIdentifier(object),
                  controlTaskToken: control, keyIncarnationDigest: Data(repeating: key, count: 32))
        }
        XCTAssertTrue(state.observeAuthenticatedHeartbeat(for: identity(token, 1)))
        XCTAssertFalse(state.observeAuthenticatedHeartbeat(for: identity(token, 1)))
        XCTAssertTrue(state.observeAuthenticatedHeartbeat(for: identity(token, 2)))
        XCTAssertTrue(state.observeAuthenticatedHeartbeat(for: identity(UUID(), 2)))
    }

    func testRemoteChannelAnnouncementRequiresAnOpenCurrentControlChannel() {
        XCTAssertFalse(WebRTCSession.remoteControlChannelIsReady(isCurrent: true, isOpen: false))
        XCTAssertFalse(WebRTCSession.remoteControlChannelIsReady(isCurrent: false, isOpen: true))
        XCTAssertTrue(WebRTCSession.remoteControlChannelIsReady(isCurrent: true, isOpen: true))
    }
}
