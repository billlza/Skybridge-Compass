import Foundation

public enum WebRTCPairingSASError: Error { case invalidDecision, retired }

/// Only carried inside the authenticated, replay-checked WebRTC appControl envelope.
public struct WebRTCPairingSASDecision: Codable, Equatable, Sendable {
    public static let capability = "webrtc_pairing_sas_v1"
    public let version: Int
    public let transcriptHashHex: String
    public let accepted: Bool

    public init(transcript: Data, accepted: Bool) throws {
        guard transcript.count == 32 else { throw WebRTCPairingSASError.invalidDecision }
        version = 1
        transcriptHashHex = transcript.map { String(format: "%02x", $0) }.joined()
        self.accepted = accepted
    }

    private struct Envelope: Codable { let pairingSASDecision: WebRTCPairingSASDecision }

    public func encode() throws -> Data { try JSONEncoder().encode(Envelope(pairingSASDecision: self)) }

    public static func decodeIfPresent(_ data: Data) throws -> Self? {
        guard data.count <= 1_024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["pairingSASDecision"] != nil else { return nil }
        try StrictJSONSingleDiscriminatorWireValidator.validate(data, allowedDiscriminators: ["pairingSASDecision"], maximumByteCount: 1_024)
        guard let fields = root["pairingSASDecision"] as? [String: Any],
              Set(fields.keys) == ["version", "transcriptHashHex", "accepted"] else { throw WebRTCPairingSASError.invalidDecision }
        let decision = try JSONDecoder().decode(Envelope.self, from: data).pairingSASDecision
        guard decision.version == 1, decision.transcriptHashHex.utf8.count == 64,
              decision.transcriptHashHex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw WebRTCPairingSASError.invalidDecision
        }
        return decision
    }
}

@MainActor
public final class WebRTCPairingSAS {
    public struct MutualApproval: Sendable {
        public let requestID: UUID
        public let identityBinding: String
        public let remember: Bool
        fileprivate init(requestID: UUID, identityBinding: String, remember: Bool) {
            self.remember = remember
            self.requestID = requestID
            self.identityBinding = identityBinding
        }
    }

    public let requestID: UUID
    public let identityBinding: String
    private let transcript: Data
    private var voted = false
    private var remoteDecision: Bool?
    private var retired = false
    private var waiter: CheckedContinuation<Bool, Never>?

    public init(requestID: UUID, identityBinding: String, transcript: Data) {
        self.requestID = requestID
        self.identityBinding = identityBinding
        self.transcript = transcript
    }

    public func receive(_ decision: WebRTCPairingSASDecision) throws {
        guard !retired, decision == (try WebRTCPairingSASDecision(transcript: transcript, accepted: decision.accepted)),
              remoteDecision == nil || remoteDecision == decision.accepted else { throw WebRTCPairingSASError.invalidDecision }
        remoteDecision = decision.accepted
        waiter?.resume(returning: decision.accepted)
        waiter = nil
    }

    public func submit(accepted: Bool, remember: Bool, timeout: Duration = .seconds(180),
                send: (WebRTCPairingSASDecision) async throws -> Void) async throws -> MutualApproval? {
        guard !retired, !voted, !Task.isCancelled else { throw WebRTCPairingSASError.retired }
        voted = true
        try await send(WebRTCPairingSASDecision(transcript: transcript, accepted: accepted))
        guard !retired, !Task.isCancelled else { throw WebRTCPairingSASError.retired }
        guard accepted else { return nil }
        if remoteDecision == nil {
            let deadline = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.retire()
            }
            defer { deadline.cancel() }
            let peerAccepted = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in waiter = continuation }
            } onCancel: { Task { @MainActor [weak self] in self?.retire() } }
            guard peerAccepted else { throw WebRTCPairingSASError.retired }
        }
        guard !retired, !Task.isCancelled, remoteDecision == true else { throw WebRTCPairingSASError.retired }
        return MutualApproval(requestID: requestID, identityBinding: identityBinding, remember: remember)
    }

    public func retire() {
        retired = true
        waiter?.resume(returning: false)
        waiter = nil
    }
}
