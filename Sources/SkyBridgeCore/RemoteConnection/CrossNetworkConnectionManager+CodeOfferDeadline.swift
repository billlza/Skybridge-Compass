import Foundation
import enum SkyBridgeProtocolCore.WebRTCCodeOfferPhase

/// One server-issued code and its exact offerer startup. Once a peer starts negotiating,
/// the transport budget runs independently of the original invitation's expiry.
@MainActor
final class WebRTCCodeOfferDeadline {
    typealias Phase = WebRTCCodeOfferPhase

    enum Action: Equatable {
        case keep
        case transportAlreadyReady
        case retireIdleListener
        case transportTimedOut(seconds: Int)
    }

    let sessionID: String
    let startToken: UUID
    private(set) var sessionOwner: ObjectIdentifier?
    private(set) var snapshotToken: UUID?
    private(set) var phase: Phase
    var task: Task<Void, Never>?

    init(sessionID: String, startToken: UUID, leaseDeadline: ContinuousClock.Instant) {
        self.sessionID = sessionID
        self.startToken = startToken
        phase = .waiting(until: leaseDeadline)
    }

    func attach(_ owner: ObjectIdentifier, startToken: UUID, snapshotToken: UUID) {
        guard self.startToken == startToken, sessionOwner == nil else { return }
        sessionOwner = owner
        self.snapshotToken = snapshotToken
    }

    func owns(session: ObjectIdentifier?, startIsCurrent: Bool) -> Bool {
        if let sessionOwner { return sessionOwner == session }
        return session == nil && startIsCurrent
    }

    func action(at now: ContinuousClock.Instant, replacing: Bool, transportReady: Bool) -> Action {
        if transportReady { return .transportAlreadyReady }
        switch phase {
        case .waiting(let until):
            return replacing || now >= until ? .retireIdleListener : .keep
        case .connecting(let until, let seconds):
            return !replacing && now >= until ? .transportTimedOut(seconds: seconds) : .keep
        }
    }

    func admitPeer(at now: ContinuousClock.Instant, timeoutSeconds: Int) -> Bool {
        phase.admitPeer(at: now, timeoutSeconds: timeoutSeconds)
    }
}
