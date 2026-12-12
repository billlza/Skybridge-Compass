import Foundation
import SkyBridgeAppleTransport
import SkyBridgeProtocolCore

/// One departure for the old peer, room and WebSocket generation captured before teardown.
struct WebRTCExplicitDeparture {
    let session: WebRTCSession
    let client: WebSocketSignalingClient
    let handle: WebSocketSignalingClient.SignalingHandleID
    let envelope: WebRTCSignalingEnvelope

    enum Outcome: String { case peerClosed, sentWithoutChannel, deadline, unavailable, cancelled }

    @MainActor
    func finish(_ retired: WebRTCSession.RetiredTransport) async -> Outcome {
        await Self.finish(retired, timeout: .seconds(2)) { deadline in
            try await client.sendLeave(envelope, on: handle, until: deadline)
        }
    }

    @MainActor
    static func finish(
        _ retired: WebRTCSession.RetiredTransport, timeout: Duration,
        send: (ContinuousClock.Instant) async throws -> Void
    ) async -> Outcome {
        defer { retired.close() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        do {
            try Task.checkCancellation()
            try await send(deadline)
            // The data and signaling paths are independent. Let the peer process
            // LEAVE and close SCTP before closing our own already-retired transport.
            guard let peerHasClosed = retired.peerHasClosed else { return .sentWithoutChannel }
            while !peerHasClosed() {
                guard clock.now < deadline else { return .deadline }
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(20))))
            }
            return .peerClosed
        } catch {
            if Task.isCancelled { return .cancelled }
            return clock.now >= deadline ? .deadline : .unavailable
        }
    }
}
