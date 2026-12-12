import Foundation
import XCTest
@testable import SkyBridgeCore

@MainActor
final class WebRTCPairingSASTests: XCTestCase {
    private let transcript = Data(0..<32)
    private let fingerprint = String(repeating: "a", count: 64)
    private let stableID = "device-verified-sas-1234"

    private func request(mode: PairingTrustApprovalService.WebRTCApprovalMode = .numberComparison,
                         fingerprint fp: String? = nil) -> PairingTrustApprovalService.Request {
        let key = fp ?? fingerprint
        return .init(webRTCMode: mode, peerEndpoint: "fixture", declaredDeviceId: stableID,
                     policyBindingKey: PairingTrustApprovalService.policyBindingKey(declaredDeviceId: stableID,
                         algorithmRawValue: "ML-DSA-65", protocolPublicKeyFingerprint: key),
                     displayName: "Phone", protocolIdentityAlgorithm: "ML-DSA-65",
                     protocolIdentityFingerprint: key, kemKeyCount: 1)
    }

    private func store() -> CodablePersistenceStore<[String: String]> {
        .init(location: .protectedApplicationSupport(path: "WebRTCPairingTests/\(UUID()).json"),
              rootDirectoryName: "SkyBridgeStateTests")
    }

    private func start(_ service: PairingTrustApprovalService, request: PairingTrustApprovalService.Request)
        -> Task<PairingTrustApprovalService.Decision, Never> {
        Task { @MainActor in await service.decide(for: request, comparisonCode: "879057", isCurrent: { true }) }
    }

    private func awaitPrompt(_ service: PairingTrustApprovalService, id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while service.pendingRequest?.id != id {
            guard ContinuousClock.now < deadline else { throw WebRTCPairingSASError.retired }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testSwiftAndroidTranscriptVectorAndStrictAuthenticatedPayload() throws {
        let keys = SessionKeys(sendKey: Data(repeating: 1, count: 32), receiveKey: Data(repeating: 2, count: 32),
                               negotiatedSuite: .x25519Ed25519, role: .initiator, transcriptHash: transcript)
        XCTAssertEqual(keys.pairingVerificationCode(), "879057")
        let vote = try WebRTCPairingSASDecision(transcript: transcript, accepted: true)
        let raw = try vote.encode()
        XCTAssertEqual(try WebRTCPairingSASDecision.decodeIfPresent(raw), vote)
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("879057"))
        let hash = vote.transcriptHashHex
        for fields in [
            #""version":2,"accepted":true,"transcriptHashHex":"\#(hash)""#,
            #""version":1,"accepted":true,"accepted":false,"transcriptHashHex":"\#(hash)""#,
            #""version":1,"accepted":1,"transcriptHashHex":"\#(hash)""#,
            #""version":1,"accepted":true,"transcriptHashHex":"\#(hash.uppercased())""#,
            #""version":1,"accepted":true,"transcriptHashHex":"\#(hash)","remember":true"#,
            #""_0":{"version":1,"accepted":true,"transcriptHashHex":"\#(hash)"}"#
        ] {
            let wrong = Data("{\"pairingSASDecision\":{\(fields)}}".utf8)
            XCTAssertThrowsError(try WebRTCPairingSASDecision.decodeIfPresent(wrong))
        }
        XCTAssertNil(try WebRTCPairingSASDecision.decodeIfPresent(Data(#"{"ping":{"id":1}}"#.utf8)))
    }

    func testLocalRememberThenPeerRejectNeverCreatesPolicyAndVotesAreFinal() async throws {
        let storage = store()
        defer { XCTAssertNoThrow(try storage.remove()) }
        let service = PairingTrustApprovalService(policyStore: storage)
        let req = request()
        let operation = WebRTCPairingSAS(requestID: req.id, identityBinding: try XCTUnwrap(req.policyBindingKey), transcript: transcript)
        let operatorChoice = start(service, request: req)
        try await awaitPrompt(service, id: req.id)
        XCTAssertEqual(service.pendingVerificationCode, "879057")
        service.resolve(req, decision: .alwaysAllow)
        let local = await operatorChoice.value
        XCTAssertEqual(local, .alwaysAllow)
        let sent = expectation(description: "local approval sent, peer undecided")
        let completed = Task { @MainActor in
            try await operation.submit(local) { vote in XCTAssertTrue(vote.accepted); sent.fulfill() }
        }
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertNil(try storage.loadOrThrow())
        try operation.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: false))
        do { _ = try await completed.value; XCTFail("peer rejection authorized a commit") } catch {}
        XCTAssertThrowsError(try operation.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: true)))
        XCTAssertNil(try storage.loadOrThrow())
        let other = WebRTCPairingSAS(requestID: req.id, identityBinding: try XCTUnwrap(req.policyBindingKey), transcript: transcript)
        try other.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: true))
        let rejected = try await other.submit(.reject) { vote in XCTAssertFalse(vote.accepted) }
        XCTAssertNil(rejected)
        do { _ = try await other.submit(.alwaysAllow) { _ in XCTFail("sent a second vote") }; XCTFail("replaced local rejection") } catch {}
    }

    func testOnlyMutualRememberSurvivesReloadAndExactPeerMustStillAcceptFreshTranscript() async throws {
        let storage = store()
        defer { XCTAssertNoThrow(try storage.remove()) }
        let service = PairingTrustApprovalService(policyStore: storage)
        let req = request()
        let choice = start(service, request: req)
        try await awaitPrompt(service, id: req.id)
        service.resolve(req, decision: .alwaysAllow)
        let local = await choice.value
        let operation = WebRTCPairingSAS(requestID: req.id, identityBinding: try XCTUnwrap(req.policyBindingKey), transcript: transcript)
        try operation.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: true))
        let mutual = try await operation.submit(local) { _ in }
        let proof = try XCTUnwrap(mutual)
        try await service.finishWebRTCComparison(req, proof: proof, isCurrent: { true })
        XCTAssertEqual(try storage.loadOrThrow()?.count, 1)

        let restarted = PairingTrustApprovalService(policyStore: storage)
        let fresh = request()
        let automatic = await start(restarted, request: fresh).value
        XCTAssertEqual(automatic, .alwaysAllow)
        XCTAssertNil(restarted.pendingRequest)
        let rotatedTranscript = Data(repeating: 9, count: 32)
        let resumed = WebRTCPairingSAS(requestID: fresh.id, identityBinding: try XCTUnwrap(fresh.policyBindingKey), transcript: rotatedTranscript)
        XCTAssertThrowsError(try resumed.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: true)))
        do { _ = try await resumed.submit(automatic, timeout: .milliseconds(10)) { _ in }; XCTFail("remember bypassed peer") } catch {}
        let downgrade = await start(restarted, request: request(mode: .sessionOnly)).value
        let otherKey = await start(restarted, request: request(fingerprint: String(repeating: "b", count: 64))).value
        XCTAssertEqual(downgrade, .reject)
        XCTAssertEqual(otherKey, .reject)
    }

    func testLegacyAndSessionOnlyDoNotMintRememberedProof() async throws {
        let storage = store()
        defer { XCTAssertNoThrow(try storage.remove()) }
        let service = PairingTrustApprovalService(policyStore: storage)
        let legacy = request(mode: .sessionOnly)
        let choice = start(service, request: legacy)
        try await awaitPrompt(service, id: legacy.id)
        XCTAssertNil(service.pendingVerificationCode)
        service.resolve(legacy, decision: .alwaysAllow)
        let once = await choice.value
        XCTAssertEqual(once, .allowOnce)
        XCTAssertNil(try storage.loadOrThrow())
        let req = request()
        let ui = start(service, request: req)
        try await awaitPrompt(service, id: req.id)
        service.resolve(req, decision: .allowOnce)
        let local = await ui.value
        let exchange = WebRTCPairingSAS(requestID: req.id, identityBinding: try XCTUnwrap(req.policyBindingKey), transcript: transcript)
        try exchange.receive(WebRTCPairingSASDecision(transcript: transcript, accepted: true))
        let mutual = try await exchange.submit(local) { _ in }
        try await service.finishWebRTCComparison(req, proof: XCTUnwrap(mutual), isCurrent: { true })
        XCTAssertNil(try storage.loadOrThrow())
    }

    func testTwoEndpointsRelayWireVotesAndKeepIndependentRememberChoices() async throws {
        let mac = WebRTCPairingSAS(requestID: UUID(), identityBinding: "phone-key", transcript: transcript)
        let phone = WebRTCPairingSAS(requestID: UUID(), identityBinding: "mac-key", transcript: transcript)
        let macVote = Task { @MainActor in
            try await mac.submit(.alwaysAllow) { vote in
                try phone.receive(XCTUnwrap(WebRTCPairingSASDecision.decodeIfPresent(vote.encode())))
            }
        }
        let phoneProof = try await phone.submit(.allowOnce) { vote in
            try mac.receive(XCTUnwrap(WebRTCPairingSASDecision.decodeIfPresent(vote.encode())))
        }
        let macProof = try await macVote.value
        XCTAssertEqual(macProof?.remember, true)
        XCTAssertEqual(phoneProof?.remember, false)
        XCTAssertEqual(macProof?.identityBinding, "phone-key")
        XCTAssertEqual(phoneProof?.identityBinding, "mac-key")
    }

    func testRoomKEMIsUsableOnlyUnderItsVerifiedPeerAndFingerprint() {
        let hint = CurrentPathRoomKEM(deviceID: stableID, fingerprint: fingerprint, keys: [1: Data([7])])
        XCTAssertEqual(hint.matching([stableID], pinned: [fingerprint]), hint.keys)
        XCTAssertTrue(hint.matching(["different-device"], pinned: [fingerprint]).isEmpty)
        XCTAssertTrue(hint.matching([stableID], pinned: ["other-key"]).isEmpty)
        XCTAssertTrue(hint.matching([stableID], pinned: []).isEmpty)
    }
}
