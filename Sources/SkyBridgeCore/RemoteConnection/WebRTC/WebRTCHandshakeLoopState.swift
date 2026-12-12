import Foundation
import SkyBridgeProtocolCore

@available(macOS 14.0, iOS 17.0, *)
@MainActor
final class WebRTCHandshakeLoopState {
    var driver: HandshakeDriver?
    var sessionKeys: SessionKeys? {
        didSet {
            guard let previous = oldValue else { return }
            if let sessionKeys, CrossNetworkConnectionManager.isSameWebRTCSecureSession(previous, sessionKeys) { return }
            pairingApproval.invalidate()
        }
    }
    let pairingApproval = WebRTCPairingApprovalGate()
    var authenticatedRemoteAuthority: AuthenticatedRemoteAuthority?
    var previousSessionKeysBeforeRekey: SessionKeys?

    /// Inspect a result obtained from an async driver call against the current control owner.
    func ownsObservation(of observed: HandshakeDriver, controlOwnerIsCurrent: Bool) throws -> Bool {
        guard controlOwnerIsCurrent else { throw CancellationError() }
        try Task.checkCancellation()
        return driver === observed
    }

    /// Preparing an outbound offer awaits identity and peer KEM material. An inbound
    /// handshake may already own the loop, or have completed, while that work runs.
    func installInitialOutboundDriverIfIdle(_ prepared: HandshakeDriver) -> Bool {
        guard driver == nil, sessionKeys == nil else { return false }
        driver = prepared
        return true
    }

    private var heartbeatEpoch: WebRTCBoundSessionSecureOwnerIdentity?

    func observeAuthenticatedHeartbeat(for epoch: WebRTCBoundSessionSecureOwnerIdentity) -> Bool {
        guard heartbeatEpoch != epoch else { return false }
        heartbeatEpoch = epoch
        return true
    }

    static func diagnosticPhase(_ state: HandshakeState) -> String {
        switch state {
        case .idle: "idle"
        case .sendingMessageA: "sending_a"
        case .waitingMessageB: "waiting_b"
        case .processingMessageB: "processing_b"
        case .processingMessageA: "processing_a"
        case .sendingMessageB: "sending_b"
        case .waitingFinished: "waiting_finished"
        case .established: "established"
        case .failed: "failed"
        }
    }

}

/// One operator decision and its exact exchange per secure control loop. A retry may
/// refresh its send time. Every field shown to the operator or used by commit still matches.
@MainActor
final class WebRTCPairingApprovalGate {
    enum Admission: Equatable { case started, duplicate, busy, invalid }
    private var token: UUID?
    private var metadata: AppMessage.PairingIdentityExchangePayload?
    private var task: Task<Void, Never>?
    private var deferredConfiguration: RemoteDesktopStreamConfiguration?
    private(set) var comparison: WebRTCPairingSAS?
    private(set) var blocksBusiness = true

    func start(
        for payload: AppMessage.PairingIdentityExchangePayload, comparison: WebRTCPairingSAS? = nil,
        operation: @escaping @MainActor (UUID) async -> Void
    ) -> Admission {
        guard let candidate = payload.normalizedBootstrapPayload(sentAt: .distantPast) else { return .invalid }
        if metadata == candidate { return .duplicate }
        guard task == nil, self.comparison == nil else { return .busy }
        let owner = UUID()
        self.comparison?.retire()
        self.comparison = comparison
        token = owner
        metadata = candidate
        blocksBusiness = true
        task = Task { @MainActor [weak self] in
            guard self?.owns(owner) == true else { return }
            await operation(owner)
            if self?.owns(owner) == true { self?.task = nil }
        }
        return .started
    }

    static func admitsWhilePending(_ message: AppMessage) -> Bool {
        switch message {
        case .pairingIdentityExchange, .heartbeat, .ping, .pong, .peerDisconnecting: true
        default: false
        }
    }

    func owns(_ owner: UUID) -> Bool { token == owner && !Task.isCancelled }

    func deferRemoteRequest(_ configuration: RemoteDesktopStreamConfiguration) -> Bool {
        guard blocksBusiness else { return false }
        let decision = RemoteDesktopStreamConfigurationTransactionPolicy.ingressDecision(
            incoming: configuration.streamConfigurationTransaction,
            lastAccepted: deferredConfiguration?.streamConfigurationTransaction,
            payloadMatchesLastAccepted: deferredConfiguration == configuration
        )
        guard !decision.isProtocolViolation else { return false }
        if decision == .apply { deferredConfiguration = configuration }
        return true
    }

    @discardableResult
    func recordCommit(_ owner: UUID) -> RemoteDesktopStreamConfiguration? {
        guard owns(owner) else { return nil }
        blocksBusiness = false
        defer { deferredConfiguration = nil }
        return deferredConfiguration
    }

    func invalidate() {
        comparison?.retire()
        comparison = nil
        blocksBusiness = true
        token = nil
        metadata = nil
        deferredConfiguration = nil
        task?.cancel()
        task = nil
        // An unapproved exchange stays restricted until a fresh owner commits.
    }
}
