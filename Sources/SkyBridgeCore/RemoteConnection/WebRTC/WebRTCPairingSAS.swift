import Foundation
import SkyBridgeProtocolCore

typealias WebRTCPairingSAS = SkyBridgeProtocolCore.WebRTCPairingSAS
typealias WebRTCPairingSASDecision = SkyBridgeProtocolCore.WebRTCPairingSASDecision
typealias WebRTCPairingSASError = SkyBridgeProtocolCore.WebRTCPairingSASError

extension WebRTCPairingSAS {
    func submit(
        _ local: PairingTrustApprovalService.Decision,
        timeout: Duration = .seconds(180),
        send: (WebRTCPairingSASDecision) async throws -> Void
    ) async throws -> MutualApproval? {
        try await submit(accepted: local != .reject, remember: local == .alwaysAllow, timeout: timeout, send: send)
    }
}
