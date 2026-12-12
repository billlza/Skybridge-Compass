import XCTest
@testable import SkyBridgeUI

final class PairingApprovalPresentationTests: XCTestCase {
    func testWebRTCComparisonAndLegacySessionOnlyExposeDifferentActions() {
        func present(_ code: String?, _ suite: String?, legacy: Bool = false) -> PairingApprovalPresentation {
            .init(isCurrent: true, binding: "signed-peer", suite: suite, code: code, hasDecision: false,
                  rejected: false, webRTCComparison: !legacy, webRTCSessionOnly: legacy)
        }
        XCTAssertEqual(present("012345", "webrtc_pairing_sas_v1"), .compareCode("012345"))
        XCTAssertFalse(present(nil, "webrtc_pairing_sas_v1").permitsApproval)
        XCTAssertFalse(present("012345", "PIB-1-v3").permitsApproval)
        XCTAssertFalse(present("０１２３４５", "webrtc_pairing_sas_v1").permitsApproval)
        let old = present("012345", "webrtc_pairing_sas_v1", legacy: true)
        XCTAssertTrue(old.permitsApproval)
        XCTAssertNil(old.number)
        XCTAssertTrue(old.instructions.contains("本次"))
    }

    private func stage(
        _ key: String?, _ suite: String?, _ code: String?, decided: Bool = false,
        rejected: Bool = false, current: Bool = true
    ) -> PairingApprovalPresentation {
        PairingApprovalPresentation(
            isCurrent: current, binding: key, suite: suite, code: code,
            hasDecision: decided, rejected: rejected
        )
    }

    func testBothApprovalRolesRequireTheirOwnSixDigitNumber() {
        for (binding, suite) in [("PIB-1-peer|device", "PIB-1-v3"), ("PIB-1-requester|device", "PIB-1")] {
            let prompt = stage(binding, suite, "012345")
            XCTAssertEqual(prompt, .compareCode("012345"))
            XCTAssertEqual(prompt.number, "012345")
            XCTAssertTrue(prompt.permitsApproval)
            XCTAssertTrue(prompt.instructions.contains("两台设备"))
            for invalid in [nil, "", "23456", "0123456", "０１２３４５", "12345a"] as [String?] {
                let blocked = stage(binding, suite, invalid)
                XCTAssertEqual(blocked, .waitingForPairingCode)
                XCTAssertTrue(blocked.awaitsDecision, "Rejection must remain available.")
                XCTAssertFalse(blocked.permitsApproval)
                XCTAssertNil(blocked.number)
            }
            XCTAssertFalse(stage(binding, "other-handshake", "012345").permitsApproval)
        }
        XCTAssertFalse(stage("PIB-1-peer|device", "PIB-1", "012345").permitsApproval)
        XCTAssertFalse(stage("PIB-1-requester|device", "PIB-1-v3", "012345").permitsApproval)
    }

    func testResponderCandidateOnlyDisplaysNumberEvenIfDecisionHasNotPublishedYet() {
        for decided in [false, true] {
            let display = stage("PIB-1|device", "PIB-1-v3-candidate", "000012", decided: decided)
            XCTAssertEqual(display, .displayForPeer("000012"))
            XCTAssertFalse(display.awaitsDecision)
            XCTAssertFalse(display.permitsApproval)
        }
        XCTAssertNil(stage("PIB-1|device", "other-handshake", "000012").number)
    }

    func testSavedOrExplicitLocalApprovalDoesNotPromptAgainOrClaimConnected() {
        let approved = stage("PIB-1-peer|device", "PIB-1-v3", "120003", decided: true)
        XCTAssertEqual(approved, .approvedPairing("120003"))
        XCTAssertEqual(approved.number, "120003")
        XCTAssertFalse(approved.awaitsDecision)
        XCTAssertFalse(approved.instructions.contains("已连接"))
    }

    func testLegacyConsentPrecedesNumberEntry() {
        let first = stage(nil, nil, nil)
        XCTAssertEqual(first, .legacyRequest)
        XCTAssertTrue(first.permitsApproval)
        XCTAssertNil(first.number)
        XCTAssertEqual(stage("legacy-bound", nil, nil, decided: true), .legacyVerification(nil))
        let entry = stage("legacy-bound", "negotiated", "042002", decided: true)
        XCTAssertEqual(entry, .legacyVerification("042002"))
        XCTAssertFalse(entry.permitsApproval)
        XCTAssertTrue(entry.instructions.contains("输入"))
    }

    func testStaleOrRejectedRequestShowsNoNumberOrDecisionControls() {
        for state in [
            stage("PIB-1-peer|old", "PIB-1-v3", "123456", current: false),
            stage("PIB-1-peer|old", "PIB-1-v3", "123456", decided: true, rejected: true)
        ] {
            XCTAssertFalse(state.awaitsDecision)
            XCTAssertNil(state.number)
        }
    }
}
