/// A code can wait for its full server-issued lease. Only the first peer starts
/// the bounded transport negotiation, even if it sends repeated JOINs or answers.
public enum WebRTCCodeOfferPhase: Equatable, Sendable {
    case waiting(until: ContinuousClock.Instant)
    case connecting(until: ContinuousClock.Instant, seconds: Int)

    public var until: ContinuousClock.Instant {
        switch self {
        case .waiting(let until), .connecting(let until, _): until
        }
    }

    public mutating func admitPeer(at now: ContinuousClock.Instant, timeoutSeconds: Int) -> Bool {
        guard case .waiting(let expiry) = self, now < expiry else { return false }
        self = .connecting(until: now.advanced(by: .seconds(timeoutSeconds)), seconds: timeoutSeconds)
        return true
    }
}
