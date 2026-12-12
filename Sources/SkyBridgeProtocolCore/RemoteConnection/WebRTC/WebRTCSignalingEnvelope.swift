import Foundation

/// WebRTC 信令消息（Offer/Answer/ICE Candidate）
///
/// 说明：
/// - 这是一套“应用层信令协议”，通过 WebSocket 传输。
/// - 服务端只需做 sessionId 维度的转发/广播（或基于 `to` 的定向转发）。
public struct WebRTCSignalingEnvelope: Codable, Sendable, Equatable {
    public enum MessageType: String, Codable, Sendable {
        case join
        case offer
        case answer
        case iceCandidate
        case leave
    }
    
    public let sessionId: String
    public let from: String
    public let to: String?
    public let type: MessageType
    public let payload: Payload?
    public let authToken: String?
    public let sentAt: Double
    
    public init(
        sessionId: String,
        from: String,
        to: String? = nil,
        type: MessageType,
        payload: Payload? = nil,
        authToken: String? = nil,
        sentAt: Double = Date().timeIntervalSince1970
    ) {
        self.sessionId = sessionId
        self.from = from
        self.to = to
        self.type = type
        self.payload = payload
        self.authToken = authToken
        self.sentAt = sentAt
    }
    
    public struct Payload: Codable, Sendable, Equatable {
        public struct BootstrapKEMPublicKey: Codable, Sendable, Equatable {
            public let suiteWireId: UInt16
            public let publicKey: Data

            public init(suiteWireId: UInt16, publicKey: Data) {
                self.suiteWireId = suiteWireId
                self.publicKey = publicKey
            }
        }

        public var sdp: String?
        
        public var candidate: String?
        public var sdpMid: String?
        public var sdpMLineIndex: Int32?

        public var protocolSigningAlgorithm: ProtocolSigningAlgorithm?
        public var protocolPublicKeyFingerprint: String?
        public var protocolPublicKeyBytes: Data?
        public var kemPublicKeys: [BootstrapKEMPublicKey]?
        public var joinReceiptVersion: UInt8?
        public var joinReceiptNonce: Data?
        public var joinReceiptSignature: Data?
        public var platform: String?
        public var osVersion: String?
        
        public init(
            sdp: String? = nil,
            candidate: String? = nil,
            sdpMid: String? = nil,
            sdpMLineIndex: Int32? = nil,
            protocolSigningAlgorithm: ProtocolSigningAlgorithm? = nil,
            protocolPublicKeyFingerprint: String? = nil,
            protocolPublicKeyBytes: Data? = nil,
            kemPublicKeys: [BootstrapKEMPublicKey]? = nil,
            platform: String? = nil,
            osVersion: String? = nil,
            joinReceiptVersion: UInt8? = nil,
            joinReceiptNonce: Data? = nil,
            joinReceiptSignature: Data? = nil
        ) {
            self.sdp = sdp
            self.candidate = candidate
            self.sdpMid = sdpMid
            self.sdpMLineIndex = sdpMLineIndex
            self.protocolSigningAlgorithm = protocolSigningAlgorithm
            self.protocolPublicKeyFingerprint = protocolPublicKeyFingerprint
            self.protocolPublicKeyBytes = protocolPublicKeyBytes
            self.kemPublicKeys = kemPublicKeys
            self.platform = platform
            self.osVersion = osVersion
            self.joinReceiptVersion = joinReceiptVersion
            self.joinReceiptNonce = joinReceiptNonce
            self.joinReceiptSignature = joinReceiptSignature
        }
    }
}
