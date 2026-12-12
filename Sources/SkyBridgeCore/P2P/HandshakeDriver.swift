//
// HandshakeDriver.swift
// SkyBridgeCore
//
// Tech Debt Cleanup - 11: HandshakeDriver (P0 竞态修复)
// Tech Debt Cleanup - 13: HandshakeMetrics 集成
// Requirements: 4.1, 4.2, 4.5, 4.6, 4.7, 4.8, 6.1, 6.2
//
// 握手驱动器 Actor：
// - 管理握手状态机
// - 实现双 resume 防护 (P0)
// - 实现 MessageB 早到防护 (P0)
// - 实现取消语义 (P0)
// - 收集握手指标 ( 13.2)
//

import Foundation
import CryptoKit
import SkyBridgeProtocolCore

@available(macOS 14.0, iOS 17.0, *)
public struct AuthenticatedRemoteAuthority: Sendable, Equatable {
    public let protocolSigningAlgorithm: ProtocolSigningAlgorithm
    public let protocolPublicKeyFingerprint: String
    public let protocolPublicKey: Data?

    public init(
        protocolSigningAlgorithm: ProtocolSigningAlgorithm,
        protocolPublicKeyFingerprint: String,
        protocolPublicKey: Data? = nil
    ) {
        self.protocolSigningAlgorithm = protocolSigningAlgorithm
        self.protocolPublicKeyFingerprint = protocolPublicKeyFingerprint
        self.protocolPublicKey = protocolPublicKey
    }
}

/// Atomic authority exported only after Finished key confirmation. Keeping the
/// protocol key and authenticated SOA identifier together prevents callers
/// from combining evidence from different handshake attempts.
@available(macOS 14.0, iOS 17.0, *)
public struct AuthenticatedHandshakePeerBinding: Sendable, Equatable {
    public let authority: AuthenticatedRemoteAuthority
    public let authenticatedRemoteSOAPeerId: Data?

    public init(
        authority: AuthenticatedRemoteAuthority,
        authenticatedRemoteSOAPeerId: Data?
    ) {
        self.authority = authority
        self.authenticatedRemoteSOAPeerId = authenticatedRemoteSOAPeerId
    }
}

@available(macOS 14.0, iOS 17.0, *)
enum HandshakeIdentityPinningPolicy {
    static func validate(
        identityKeys: IdentityPublicKeys,
        exactAuthorities: [TrustedProtocolIdentityRawKey],
        trustedFingerprints: Set<String>,
        requiresPinnedIdentity: Bool
    ) throws {
        guard let actualAlgorithm = ProtocolSigningAlgorithm(from: identityKeys.protocolAlgorithm) else {
            throw HandshakeError.failed(.identityMismatch(
                expected: "supported_protocol_identity_algorithm",
                actual: identityKeys.protocolAlgorithm.rawValue
            ))
        }

        let algorithmAuthorities = exactAuthorities.filter {
            $0.algorithm == actualAlgorithm
        }
        let distinctExactKeys = Set(algorithmAuthorities.map(\.publicKey))
        if distinctExactKeys.count > 1 {
            throw HandshakeError.failed(.identityMismatch(
                expected: "single_exact_\(actualAlgorithm.rawValue)_authority",
                actual: "conflicting_raw_key_authorities"
            ))
        }
        if let expectedRawKey = distinctExactKeys.first {
            guard expectedRawKey == identityKeys.protocolPublicKey else {
                throw HandshakeError.failed(.identityMismatch(
                    expected: "exact_\(actualAlgorithm.rawValue)_raw_key",
                    actual: "different_raw_key"
                ))
            }
            return
        }
        if actualAlgorithm == .mlDSA87 {
            throw HandshakeError.failed(.identityMismatch(
                expected: "exact_ml-dsa-87_raw_key",
                actual: "fingerprint_only_or_missing"
            ))
        }

        let normalizedFingerprints = Set(trustedFingerprints
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        guard !normalizedFingerprints.isEmpty else {
            if requiresPinnedIdentity {
                throw HandshakeError.failed(.identityMismatch(
                    expected: "pinned_protocol_identity",
                    actual: "missing"
                ))
            }
            return
        }

        let actualFingerprint = try identityKeys.authoritativeProtocolFingerprint().lowercased()
        guard normalizedFingerprints.contains(actualFingerprint) else {
            throw HandshakeError.failed(.identityMismatch(
                expected: normalizedFingerprints.sorted().joined(separator: ","),
                actual: actualFingerprint
            ))
        }
    }
}

// MARK: - HandshakeDriver

/// 握手驱动器 Actor
///
/// **关键设计：竞态与取消语义**
///
/// 1. 双 resume 防护 (P0 - 11.2)：
/// - 使用 timeoutTask 可取消
/// - 使用 finishOnce() 统一收敛成功/失败
/// - finishOnce 内部 guard pendingContinuation != nil 再 resume，并立刻置 nil
///
/// 2. MessageB 早到防护 (P0 - 11.3)：
/// - pendingResult 暂存早到的结果
/// - continuation 建立时检查 pendingResult，有则立即 resume
///
/// 3. 取消语义 (P0 - 11.6)：
/// - 调用方取消时必须 zeroize + emit event
struct ProductConnectivityHandshakeAttemptSnapshot: Sendable, Equatable {
    let localActiveSuite: CryptoSuite
    let localOfferedSuites: [CryptoSuite]
    let requirePQC: Bool
    let allowClassicFallback: Bool
    let outboundSOAAttemptID: Data?
}

@available(macOS 14.0, iOS 17.0, *)
public actor HandshakeDriver {
    /// Applications carry this exact attempt receipt through any post-Finished
    /// awaits and recheck it at their synchronous keys publication boundary.
    public func frozenPQCModePolicy() throws -> PQCModePolicySnapshot {
        try localModePolicy.get()
    }


    /// Fixed categories only: no raw key, device identifier, or unredacted provider error.
    public enum LocalIdentityCaptureDiagnostic: String, Sendable, Equatable {
        case malformedPublicIdentity, invalidDeviceIdentifier, invalidPublicKeyEncoding
        case identityBindingRejected, localDeviceSOAMismatch
    }

    public struct AuthenticatedFinishedConfirmation: Sendable {
        public let sessionId: String
        public let suite: CryptoSuite
        public let sessionReference: String

        fileprivate init(sessionId: String, suite: CryptoSuite, sessionReference: String) {
            self.sessionId = sessionId
            self.suite = suite
            self.sessionReference = sessionReference
        }
    }

    private enum LocalFinishedDelivery {
        case sending(token: UUID, sessionId: String)
        case sent(sessionId: String)
    }

    /// A peer Finished may reenter this actor while our transport send is suspended.
    /// Only the exact send completion can make its session eligible for publication.
    private var localFinishedDelivery: LocalFinishedDelivery?
    private var responderOperationToken: UUID?

    public func authenticatedFinishedConfirmation(
        matching keys: SessionKeys
    ) -> AuthenticatedFinishedConfirmation? {
        guard case .established(let current) = state,
              case .some(.sent(let deliveredSessionId)) = localFinishedDelivery,
              deliveredSessionId == current.sessionId,
              keys.sessionId == current.sessionId,
              keys.negotiatedSuite == current.negotiatedSuite,
              keys.role == current.role,
              constantTimeEqual(keys.transcriptHash, current.transcriptHash),
              constantTimeEqual(keys.sendKey, current.sendKey),
              constantTimeEqual(keys.receiveKey, current.receiveKey) else {
            return nil
        }
        guard let reference = SkyBridgeProtocolCore.P2PEvidenceReference.sessionIncarnation(
            sessionID: current.sessionId,
            transcriptHash: current.transcriptHash
        ) else { return nil }
        return AuthenticatedFinishedConfirmation(
            sessionId: current.sessionId,
            suite: current.negotiatedSuite,
            sessionReference: reference
        )
    }

 // MARK: - Properties

 /// 当前状态
    private var state: HandshakeState = .idle

 /// 传输层
    private let transport: any DiscoveryTransport

 /// 加密 Provider
    private let cryptoProvider: any CryptoProvider

 /// 签名 Provider（可选，旧版本使用）
    private let signatureProvider: (any CryptoProvider)?

 /// 协议签名 Provider（ 5.3: sigA/sigB 专用）
 /// **Requirements: 7.2, 7.3**
    private let protocolSignatureProvider: (any ProtocolSignatureProvider)?

 /// SE PoP 签名 Provider（ 5.3: seSigA/seSigB 专用）
 /// **Requirements: 7.2, 7.3**
    private let sePoPSignatureProvider: (any SePoPSignatureProvider)?

 /// 超时时间
    private let timeout: Duration

 /// 握手上下文
    private var context: HandshakeContext?

 /// 等待中的 continuation（用于异步等待结果）
 /// P0: 双 resume 防护 - finishOnce 中 guard 后立刻置 nil
    private var pendingContinuation: CheckedContinuation<SessionKeys, Error>?

 /// 超时任务
 /// P0: 双 resume 防护 - 成功/失败时取消
    private var timeoutTask: Task<Void, Never>?

 /// 早到的结果（处理 MessageB 早到）
 /// P0: MessageB 早到防护 - continuation 建立前暂存结果
    private var pendingResult: Result<SessionKeys, Error>?

 /// MessageB 处理 epoch（防重入）
    private var messageBEpoch: UInt64 = 0

 /// 身份提供方（统一解析 identityPublicKey / key handles）
    private let identityProvider: any HandshakeIdentityProvider

    private var cachedResolvedIdentity: ResolvedHandshakeIdentity?

 /// 对端标识（用于日志）
    private var currentPeer: PeerIdentifier?

 /// 指标收集器 ( 13.2)
 /// Requirement 6.1, 6.2
    private let metricsCollector: HandshakeMetricsCollector

 /// 最近一次握手的指标
    private var lastMetrics: HandshakeMetrics?

 /// 信任提供方（用于 identity pinning）
    private let trustProvider: any HandshakeTrustProvider

    /// 本地 KEM 身份存储（用于 PQC 握手）
    private let kemIdentityStore: any HandshakeKEMIdentityStore

 /// 握手策略
    // Captured before the attempt can suspend. Malformed local policy remains
    // a failure and cannot become an unrestricted/default policy at commit.
    private let localModePolicy = Result { try PQCModePolicyStore.standard.snapshot() }
    private let policy: HandshakePolicy

    private let cryptoPolicy: CryptoPolicy

    private let offeredSuites: [CryptoSuite]?

 /// sigA 使用的签名算法（ 9.1）
 ///
 /// 用于验证 selectedSuite 与 sigA 算法的兼容性。
 /// 如果为 nil，跳过兼容性验证（向后兼容旧版本）。
    private let sigAAlgorithm: SignatureAlgorithm?

    /// FINISHED can arrive while MessageB verification awaits trust/KEM work.
    /// Buffer it so the initiator does not drop key confirmation and later time out.
    private var pendingFinished: HandshakeFinished?

    private let soaMetadata: HandshakeSOAMetadata?
    private let localSOAPeerId: Data?
    private let localProtocolDeviceId: String?
    private let expectedRemoteSOAPeerId: Data?
    private let sessionArbiter: PeerSessionArbiter
    private let authenticatedIncomingEstablishedPolicy: PeerSessionArbiter.IncomingEstablishedPolicy
    private let soaSessionScope: PeerSessionArbiter.SessionScope
    private var soaPairKey: Data?
    private var soaAttemptId: Data?

    /// One-shot capability authorizing this exact handshake attempt to publish
    /// an established owner. It must be cancelled on every non-success path.
    private var establishmentReservation: PeerSessionArbiter.EstablishmentReservation?
    private var soaAttemptRegisteredAsOutgoing = false

    /// Exact owner for the established arbiter slot. Teardown must clear this
    /// lease instead of deleting whichever session currently owns the pair.
    private var establishedArbiterLease: PeerSessionArbiter.EstablishedLease?

    /// Serializes Finished publication across actor reentrancy. A cancellation
    /// or superseding attempt invalidates the token before awaiting cleanup.
    private var finishedCommitToken: UUID?

    private var authenticatedRemoteAuthority: AuthenticatedRemoteAuthority?
    private var authenticatedRemoteSOAPeerId: Data?
    private var candidateRemoteAuthority: AuthenticatedRemoteAuthority?
    private var candidateRemoteSOAPeerId: Data?
    private var candidateLocalIdentityBinding: ProtocolIdentityBinding?
    private var authenticatedLocalIdentityBinding: ProtocolIdentityBinding?
    private var localIdentityCaptureDiagnostic: LocalIdentityCaptureDiagnostic?

 // MARK: - Initialization

 /// 初始化握手驱动器（ 2 新版本）
 ///
 /// - Parameters:
 /// - transport: 传输层
 /// - cryptoProvider: 加密 Provider（用于 KEM/AEAD）
 /// - protocolSignatureProvider: 协议签名 Provider（用于 sigA/sigB）
 /// - identityProvider: 身份提供方（统一解析身份公钥与签名句柄）
 /// - sigAAlgorithm: sigA 使用的签名算法
 /// - sePoPSignatureProvider: SE PoP 签名 Provider（可选）
 /// - offeredSuites: 提供的 suite 列表（用于同质性验证）
 /// - policy: 握手策略
 /// - cryptoPolicy: 加密策略
 /// - timeout: 超时时间
 /// - metricsCollector: 指标收集器
 /// - trustProvider: 信任提供方
 ///
 /// **Requirements: 7.1, 7.2, 7.3, 7.4, 7.5**
 ///
 /// - Throws:
 /// - `emptyOfferedSuites`: offeredSuites 为空
 /// - `homogeneityViolation`: offeredSuites 混装 PQC 和 Classic
 /// - `providerAlgorithmMismatch`: provider 与 algorithm 不匹配
 /// - `signatureAlgorithmMismatch`: keyHandle 类型与 algorithm 不匹配
 /// - `invalidProviderType`: CryptoProvider 被当成签名 provider
    public init(
        transport: any DiscoveryTransport,
        cryptoProvider: any CryptoProvider,
        protocolSignatureProvider: any ProtocolSignatureProvider,
        identityProvider: any HandshakeIdentityProvider,
        sigAAlgorithm: ProtocolSigningAlgorithm,
        sePoPSignatureProvider: (any SePoPSignatureProvider)? = nil,
        offeredSuites: [CryptoSuite],
        policy: HandshakePolicy = .default,
        cryptoPolicy: CryptoPolicy = .default,
        timeout: Duration = HandshakeConstants.defaultTimeout,
        metricsCollector: HandshakeMetricsCollector? = nil,
        trustProvider: (any HandshakeTrustProvider)? = nil,
        kemIdentityStore: (any HandshakeKEMIdentityStore)? = nil,
        soaMetadata: HandshakeSOAMetadata? = nil,
        localSOAPeerId: Data? = nil,
        localProtocolDeviceId: String? = nil,
        expectedRemoteSOAPeerId: Data? = nil,
        sessionArbiter: PeerSessionArbiter = .shared,
        authenticatedIncomingEstablishedPolicy: PeerSessionArbiter.IncomingEstablishedPolicy = .rejectDuplicate,
        soaSessionScope: PeerSessionArbiter.SessionScope = .p2p
    ) throws {
 // 5.1: 初始化时 throw 校验

        var identityBoundOfferedSuites = offeredSuites.filter { suite in
            sigAAlgorithm == .mlDSA65
                || suite.wireId != CryptoSuite.qperiaptABI2PolicyBound.wireId
        }
        if identityBoundOfferedSuites.contains(.qperiaptABI2PolicyBound) {
            identityBoundOfferedSuites = [.qperiaptABI2PolicyBound]
        }

 // 1. offeredSuites 非空
        guard !identityBoundOfferedSuites.isEmpty else {
            throw HandshakeError.emptyOfferedSuites
        }

        guard identityBoundOfferedSuites.allSatisfy(\.isNegotiable) else {
            throw HandshakeError.failed(.suiteNotSupported)
        }

 // 2. offeredSuites 同质性验证
        try Self.validateSuiteHomogeneity(
            offeredSuites: identityBoundOfferedSuites,
            sigAAlgorithm: sigAAlgorithm
        )

 // 3. provider.signatureAlgorithm == sigAAlgorithm
        guard protocolSignatureProvider.signatureAlgorithm == sigAAlgorithm else {
            throw HandshakeError.providerAlgorithmMismatch(
                provider: String(describing: type(of: protocolSignatureProvider)),
                algorithm: sigAAlgorithm.rawValue
            )
        }

 // 4. 5.2: 防止 CryptoProvider 被当签名 provider（编译期已保证，这是运行时双保险）
 // 注意：由于 ProtocolSignatureProvider 和 CryptoProvider 是不同协议，
 // 编译期已经阻止了这种情况，但我们仍然添加运行时检查作为防御性编程

        self.transport = transport
        self.cryptoProvider = cryptoProvider
        self.identityProvider = identityProvider
        self.signatureProvider = nil  // 新版本不使用旧的 signatureProvider
 // 5.3: 存储分流 provider
        self.protocolSignatureProvider = protocolSignatureProvider
        self.sePoPSignatureProvider = sePoPSignatureProvider
        self.sigAAlgorithm = sigAAlgorithm.wire
        self.policy = policy
        self.cryptoPolicy = cryptoPolicy
        self.offeredSuites = identityBoundOfferedSuites
        self.timeout = timeout
        self.metricsCollector = metricsCollector ?? HandshakeMetricsCollector()
        self.trustProvider = trustProvider ?? DefaultHandshakeTrustProvider()
        self.kemIdentityStore = kemIdentityStore ?? DefaultHandshakeKEMIdentityStore()
        self.soaMetadata = soaMetadata
        self.localSOAPeerId = localSOAPeerId
        self.localProtocolDeviceId = localProtocolDeviceId
        self.expectedRemoteSOAPeerId = expectedRemoteSOAPeerId
        self.sessionArbiter = sessionArbiter
        self.authenticatedIncomingEstablishedPolicy = authenticatedIncomingEstablishedPolicy
        self.soaSessionScope = soaSessionScope
    }

    public init(
        transport: any DiscoveryTransport,
        cryptoProvider: any CryptoProvider,
        protocolSignatureProvider: any ProtocolSignatureProvider,
        protocolSigningKeyHandle: SigningKeyHandle,
        sigAAlgorithm: ProtocolSigningAlgorithm,
        identityPublicKey: Data,
        sePoPSignatureProvider: (any SePoPSignatureProvider)? = nil,
        sePoPSigningKeyHandle: SigningKeyHandle? = nil,
        offeredSuites: [CryptoSuite],
        policy: HandshakePolicy = .default,
        cryptoPolicy: CryptoPolicy = .default,
        timeout: Duration = HandshakeConstants.defaultTimeout,
        metricsCollector: HandshakeMetricsCollector? = nil,
        trustProvider: (any HandshakeTrustProvider)? = nil,
        kemIdentityStore: (any HandshakeKEMIdentityStore)? = nil,
        soaMetadata: HandshakeSOAMetadata? = nil,
        localSOAPeerId: Data? = nil,
        localProtocolDeviceId: String? = nil,
        expectedRemoteSOAPeerId: Data? = nil,
        sessionArbiter: PeerSessionArbiter = .shared,
        authenticatedIncomingEstablishedPolicy: PeerSessionArbiter.IncomingEstablishedPolicy = .rejectDuplicate,
        soaSessionScope: PeerSessionArbiter.SessionScope = .p2p
    ) throws {
        try Self.validateKeyHandleCompatibility(keyHandle: protocolSigningKeyHandle, algorithm: sigAAlgorithm)
        let staticIdentity = StaticHandshakeIdentityProvider(
            identityPublicKey: identityPublicKey,
            identityKeyHandle: protocolSigningKeyHandle,
            secureEnclaveKeyHandle: sePoPSigningKeyHandle,
            sigAAlgorithm: sigAAlgorithm.wire
        )
        try self.init(
            transport: transport,
            cryptoProvider: cryptoProvider,
            protocolSignatureProvider: protocolSignatureProvider,
            identityProvider: staticIdentity,
            sigAAlgorithm: sigAAlgorithm,
            sePoPSignatureProvider: sePoPSignatureProvider,
            offeredSuites: offeredSuites,
            policy: policy,
            cryptoPolicy: cryptoPolicy,
            timeout: timeout,
            metricsCollector: metricsCollector,
            trustProvider: trustProvider,
            kemIdentityStore: kemIdentityStore,
            soaMetadata: soaMetadata,
            localSOAPeerId: localSOAPeerId,
            localProtocolDeviceId: localProtocolDeviceId,
            expectedRemoteSOAPeerId: expectedRemoteSOAPeerId,
            sessionArbiter: sessionArbiter,
            authenticatedIncomingEstablishedPolicy: authenticatedIncomingEstablishedPolicy,
            soaSessionScope: soaSessionScope
        )
    }

 /// 验证 offeredSuites 同质性
 ///
 /// **Property 2: offeredSuites-sigAAlgorithm Homogeneity**
 /// - ML-DSA-65 → ALL suites isPQCGroup == true
 /// - Ed25519 → ALL suites isPQCGroup == false
 ///
 /// **Requirements: 1.3, 1.4, 2.1, 2.2, 2.3**
    private static func validateSuiteHomogeneity(
        offeredSuites: [CryptoSuite],
        sigAAlgorithm: ProtocolSigningAlgorithm
    ) throws {
        switch sigAAlgorithm {
        case .mlDSA65, .mlDSA87:
 // ML-DSA → ALL suites 必须是 PQC 组
            let nonPQCSuites = offeredSuites.filter { !$0.isPQCGroup }
            guard nonPQCSuites.isEmpty else {
                throw HandshakeError.homogeneityViolation(
                    message: "sigAAlgorithm=\(sigAAlgorithm.rawValue) but offeredSuites contains non-PQC suites: \(nonPQCSuites.map { $0.rawValue })"
                )
            }
        case .ed25519:
 // Ed25519 → ALL suites 必须是 Classic 组
            let pqcSuites = offeredSuites.filter { $0.isPQCGroup }
            guard pqcSuites.isEmpty else {
                throw HandshakeError.homogeneityViolation(
                    message: "sigAAlgorithm=Ed25519 but offeredSuites contains PQC/Hybrid suites: \(pqcSuites.map { $0.rawValue })"
                )
            }
        }
    }

 /// 验证 keyHandle 与 algorithm 的兼容性
 ///
 /// **Requirements: 7.4, 7.5**
    private static func validateKeyHandleCompatibility(
        keyHandle: SigningKeyHandle,
        algorithm: ProtocolSigningAlgorithm
    ) throws {
        switch keyHandle {
        case .softwareKey(let data):
 // 验证密钥长度
            switch algorithm {
            case .ed25519:
 // Ed25519 私钥：32 bytes (seed) 或 64 bytes (seed + public)
                guard data.count == 32 || data.count == 64 else {
                    throw HandshakeError.signatureAlgorithmMismatch(
                        algorithm: algorithm.rawValue,
                        keyHandleType: "softwareKey(\(data.count) bytes), expected 32 or 64 bytes for Ed25519"
                    )
                }
            case .mlDSA65:
 // ML-DSA-65 私钥：64 bytes (seed) 或 4032 bytes (full)
                guard data.count == 64 || data.count == 4032 else {
                    throw HandshakeError.signatureAlgorithmMismatch(
                        algorithm: algorithm.rawValue,
                        keyHandleType: "softwareKey(\(data.count) bytes), expected 64 or 4032 bytes for ML-DSA-65"
                    )
                }
            case .mlDSA87:
 // ML-DSA-87 私钥：64 bytes (Apple seed) 或 4896 bytes (liboqs full)
                guard data.count == 64 || data.count == 4_896 else {
                    throw HandshakeError.signatureAlgorithmMismatch(
                        algorithm: algorithm.rawValue,
                        keyHandleType: "softwareKey(\(data.count) bytes), expected 64 or 4896 bytes for ML-DSA-87"
                    )
                }
            }
        #if canImport(Security)
        case .secureEnclaveRef:
 // This SecKey-backed case is the legacy P-256 handle. CryptoKit ML-DSA
 // Secure Enclave identities use the typed callback case instead.
            throw HandshakeError.signatureAlgorithmMismatch(
                algorithm: algorithm.rawValue,
                keyHandleType: "secureEnclaveRef is a P-256 SecKey handle, not a protocol \(algorithm.rawValue) key"
            )
        #endif
        case .callback:
 // 回调类型不做长度验证，由回调实现负责
            break
        }
    }

 /// 初始化握手驱动器（旧版本，已废弃）
 ///
 /// - Parameters:
 /// - transport: 传输层
 /// - cryptoProvider: 加密 Provider
 /// - identityProvider: 身份提供方
 /// - timeout: 超时时间
 /// - metricsCollector: 指标收集器
 ///
 /// **Requirements: 2.1, 2.2**
    @available(*, deprecated, message: "Use init(transport:cryptoProvider:protocolSignatureProvider:protocolSigningKeyHandle:sigAAlgorithm:identityPublicKey:...) instead")
    public init(
        transport: any DiscoveryTransport,
        cryptoProvider: any CryptoProvider,
        identityProvider: any HandshakeIdentityProvider,
        signatureProvider: (any CryptoProvider)? = nil,
        sigAAlgorithm: SignatureAlgorithm? = nil,
        policy: HandshakePolicy = .default,
        cryptoPolicy: CryptoPolicy = .default,
        timeout: Duration = HandshakeConstants.defaultTimeout,
        metricsCollector: HandshakeMetricsCollector? = nil,
        trustProvider: (any HandshakeTrustProvider)? = nil,
        kemIdentityStore: (any HandshakeKEMIdentityStore)? = nil,
        soaMetadata: HandshakeSOAMetadata? = nil,
        localSOAPeerId: Data? = nil,
        localProtocolDeviceId: String? = nil,
        expectedRemoteSOAPeerId: Data? = nil,
        sessionArbiter: PeerSessionArbiter = .shared,
        authenticatedIncomingEstablishedPolicy: PeerSessionArbiter.IncomingEstablishedPolicy = .rejectDuplicate,
        soaSessionScope: PeerSessionArbiter.SessionScope = .p2p
    ) {
        self.transport = transport
        self.cryptoProvider = cryptoProvider
        self.identityProvider = identityProvider
        self.signatureProvider = signatureProvider
 // 5.3: 旧版本不使用分流 provider
        self.protocolSignatureProvider = nil
        self.sePoPSignatureProvider = nil
        self.sigAAlgorithm = sigAAlgorithm
        self.policy = policy
        self.cryptoPolicy = cryptoPolicy
        self.offeredSuites = nil
        self.timeout = timeout
        self.metricsCollector = metricsCollector ?? HandshakeMetricsCollector()
        self.trustProvider = trustProvider ?? DefaultHandshakeTrustProvider()
        self.kemIdentityStore = kemIdentityStore ?? DefaultHandshakeKEMIdentityStore()
        self.soaMetadata = soaMetadata
        self.localSOAPeerId = localSOAPeerId
        self.localProtocolDeviceId = localProtocolDeviceId
        self.expectedRemoteSOAPeerId = expectedRemoteSOAPeerId
        self.sessionArbiter = sessionArbiter
        self.authenticatedIncomingEstablishedPolicy = authenticatedIncomingEstablishedPolicy
        self.soaSessionScope = soaSessionScope
    }

    @available(*, deprecated, message: "Use init(transport:cryptoProvider:protocolSignatureProvider:protocolSigningKeyHandle:sigAAlgorithm:identityPublicKey:...) instead")
    public init(
        transport: any DiscoveryTransport,
        cryptoProvider: any CryptoProvider,
        identityKeyHandle: SigningKeyHandle? = nil,
        secureEnclaveKeyHandle: SigningKeyHandle? = nil,
        identityPublicKey: Data,
        signatureProvider: (any CryptoProvider)? = nil,
        sigAAlgorithm: SignatureAlgorithm? = nil,
        policy: HandshakePolicy = .default,
        cryptoPolicy: CryptoPolicy = .default,
        timeout: Duration = HandshakeConstants.defaultTimeout,
        metricsCollector: HandshakeMetricsCollector? = nil,
        trustProvider: (any HandshakeTrustProvider)? = nil,
        kemIdentityStore: (any HandshakeKEMIdentityStore)? = nil,
        soaMetadata: HandshakeSOAMetadata? = nil,
        localSOAPeerId: Data? = nil,
        localProtocolDeviceId: String? = nil,
        expectedRemoteSOAPeerId: Data? = nil,
        sessionArbiter: PeerSessionArbiter = .shared,
        authenticatedIncomingEstablishedPolicy: PeerSessionArbiter.IncomingEstablishedPolicy = .rejectDuplicate,
        soaSessionScope: PeerSessionArbiter.SessionScope = .p2p
    ) {
        let staticIdentity = StaticHandshakeIdentityProvider(
            identityPublicKey: identityPublicKey,
            identityKeyHandle: identityKeyHandle,
            secureEnclaveKeyHandle: secureEnclaveKeyHandle,
            sigAAlgorithm: sigAAlgorithm
        )
        self.init(
            transport: transport,
            cryptoProvider: cryptoProvider,
            identityProvider: staticIdentity,
            signatureProvider: signatureProvider,
            sigAAlgorithm: sigAAlgorithm,
            policy: policy,
            cryptoPolicy: cryptoPolicy,
            timeout: timeout,
            metricsCollector: metricsCollector,
            trustProvider: trustProvider,
            kemIdentityStore: kemIdentityStore,
            soaMetadata: soaMetadata,
            localSOAPeerId: localSOAPeerId,
            localProtocolDeviceId: localProtocolDeviceId,
            expectedRemoteSOAPeerId: expectedRemoteSOAPeerId,
            sessionArbiter: sessionArbiter,
            authenticatedIncomingEstablishedPolicy: authenticatedIncomingEstablishedPolicy,
            soaSessionScope: soaSessionScope
        )
    }

 // MARK: - Public API

 /// 发起握手（发起方调用）
 /// - Parameter peer: 对端标识
 /// - Returns: 会话密钥
 /// - Throws: HandshakeError
    public func initiateHandshake(with peer: PeerIdentifier) async throws -> SessionKeys {
        guard case .idle = state else {
            throw HandshakeError.alreadyInProgress
        }

        // Make cancellation observable before the first arbiter actor hop.
        state = .sendingMessageA
        localIdentityCaptureDiagnostic = nil
        clearAuthenticatedRemoteAuthority()
        currentPeer = peer

        let outboundSOA = try resolveOutboundSOAMetadata(for: peer)
        if let outboundSOA {
            let pairKey = PeerSessionArbiter.pairKey(
                localPeerId: outboundSOA.initiatorPeerId,
                remotePeerId: outboundSOA.targetPeerId,
                scope: soaSessionScope
            )
            let decision = await sessionArbiter.registerOutgoing(.init(
                pairKey: pairKey,
                initiatorPeerId: outboundSOA.initiatorPeerId,
                attemptId: outboundSOA.attemptId,
                startedAt: Date(),
                onSuperseded: { [weak self] winnerPeerId, winnerAttemptId in
                    await self?.handleSupersededByConcurrentAttempt(
                        winnerPeerId: winnerPeerId,
                        winnerAttemptId: winnerAttemptId
                    )
                }
            ))
            guard case .sendingMessageA = state else {
                if case .accepted(let reservation) = decision {
                    _ = await sessionArbiter.clearOutgoing(reservation)
                }
                throw inactiveOutboundOperationError()
            }
            switch decision {
            case .accepted(let reservation):
                soaPairKey = pairKey
                soaAttemptId = outboundSOA.attemptId
                establishmentReservation = reservation
                soaAttemptRegisteredAsOutgoing = true
                candidateRemoteSOAPeerId = outboundSOA.targetPeerId
            case .alreadyConnected:
                SkyBridgeLogger.p2p.notice("P2P outbound handshake stopped stage=admission reason=established-session")
                state = .idle
                currentPeer = nil
                throw HandshakeError.failed(.peerRejected(message: "already_connected"))
            case .alreadyInProgress:
                SkyBridgeLogger.p2p.notice("P2P outbound handshake stopped stage=admission reason=pending-attempt")
                state = .idle
                currentPeer = nil
                throw HandshakeError.alreadyInProgress
            }
        } else {
            soaPairKey = nil
            soaAttemptId = nil
            establishmentReservation = nil
            soaAttemptRegisteredAsOutgoing = false
            candidateRemoteSOAPeerId = nil
        }

 // 13.2: 记录握手开始 (Requirement 6.1)
        metricsCollector.recordStart()

        let resolvedIdentity: ResolvedHandshakeIdentity
        do {
            resolvedIdentity = try await resolveIdentity()
        } catch {
            guard case .sendingMessageA = state else {
                throw inactiveOutboundOperationError()
            }
            await transitionToFailed(.cryptoError(error.localizedDescription))
            throw error
        }
        guard case .sendingMessageA = state else {
            throw inactiveOutboundOperationError()
        }

 // 创建握手上下文
 // 5.3: 传递分流的签名 provider
        let peerKEMPublicKeys = await trustProvider.trustedKEMPublicKeys(for: peer.deviceId)
        let activeProtocolSigningAlgorithm = resolvedIdentity.sigAAlgorithm
            .flatMap(ProtocolSigningAlgorithm.init(from:))
            ?? sigAAlgorithm.flatMap(ProtocolSigningAlgorithm.init(from:))
        guard case .sendingMessageA = state else {
            throw inactiveOutboundOperationError()
        }
        let ctx: HandshakeContext
        do {
            ctx = try await HandshakeContext.create(
                role: .initiator,
                cryptoProvider: cryptoProvider,
                signatureProvider: signatureProvider,
                protocolSignatureProvider: protocolSignatureProvider,
                sePoPSignatureProvider: sePoPSignatureProvider,
                cryptoPolicy: cryptoPolicy,
                kemIdentityStore: kemIdentityStore,
                peerKEMPublicKeys: peerKEMPublicKeys,
                offeredSuites: offeredSuites,
                activeProtocolSigningAlgorithm: activeProtocolSigningAlgorithm,
                pqcModeSelection: try localModePolicy.get().selection
            )
        } catch {
            guard case .sendingMessageA = state else {
                throw inactiveOutboundOperationError()
            }
            await transitionToFailed(.cryptoError(error.localizedDescription))
            throw error
        }
        guard case .sendingMessageA = state else {
            await ctx.zeroize()
            throw inactiveOutboundOperationError()
        }
        context = ctx

        if policy.requireSecureEnclavePoP, resolvedIdentity.secureEnclaveKeyHandle == nil {
            await ctx.zeroize()
            context = nil
            await transitionToFailed(.secureEnclavePoPRequired)
            throw HandshakeError.failed(.secureEnclavePoPRequired)
        }

 // 构建 MessageA
        let messageA: HandshakeMessageA
        do {
 // 获取用于签名的私钥
 // 如果有签名回调，我们仍需要私钥用于 HandshakeContext
 // 签名回调将在未来版本中集成到 HandshakeContext
            messageA = try await ctx.buildMessageA(
                identityKeyHandle: resolvedIdentity.identityKeyHandle,
                identityPublicKey: resolvedIdentity.identityPublicKey,
                policy: policy,
                secureEnclaveKeyHandle: resolvedIdentity.secureEnclaveKeyHandle,
                offeredSuites: offeredSuites,
                extensionsRaw: outboundSOA?.extensionRaw ?? Data()
            )
        } catch {
 // 构建失败时必须 zeroize ( 11.5)
            await ctx.zeroize()
            context = nil
            guard case .sendingMessageA = state else {
                throw inactiveOutboundOperationError()
            }
            await transitionToFailed(.cryptoError(error.localizedDescription))
            throw error
        }

        guard case .sendingMessageA = state else {
            await ctx.zeroize()
            context = nil
            throw inactiveOutboundOperationError()
        }

        // Capture the bytes actually signed into this attempt before send can reenter us.
        do {
            captureCandidateLocalIdentity(
                try messageA.decodedIdentityPublicKeys(),
                authenticatedLocalSOAPeerId: messageA.soaExtension?.initiatorPeerId
            )
        } catch {
            recordLocalIdentityCaptureDiagnostic(.malformedPublicIdentity)
        }

 // 发送 MessageA（失败时必须 zeroize - 11.5）
        do {
 // RTT timing must mark the send edge before transport dispatch.
 // Deterministic in-memory transports can deliver MessageB inline during send().
            metricsCollector.recordMessageASent()
            let padded = try HandshakePadding.wrapIfEnabled(messageA.encoded, label: "MessageA")
            // Handshake frames use HandshakePadding (SBP1). Do not apply TrafficPadding (SBP2) here.
            // Receiver unwraps SBP1 only.
            try await transport.send(to: peer, data: padded)
        } catch {
            // An inline transport may deliver Finished before its original send throws.
            // A failed outbound call must never leave audio's local identity authority live.
            candidateLocalIdentityBinding = nil
            authenticatedLocalIdentityBinding = nil
            await ctx.zeroize()
            context = nil
            guard case .sendingMessageA = state else {
                throw inactiveOutboundOperationError()
            }
            await transitionToFailed(.transportError(error.localizedDescription))
            throw HandshakeError.failed(.transportError(error.localizedDescription))
        }

 // 等待 MessageB（带超时 - 11.4）
        let clock = ContinuousClock()
        let shouldScheduleMessageBTimeout: Bool
        if case .sendingMessageA = state {
            let deadline = clock.now + timeout
            state = .waitingMessageB(deadline: deadline)
            shouldScheduleMessageBTimeout = true
        } else {
            // Actor reentrancy can deliver MessageB/Finished while transport.send(MessageA) is awaiting.
            // Preserve the advanced state instead of rolling it back to waitingMessageB.
            shouldScheduleMessageBTimeout = false
        }

        if pendingResult == nil {
            switch state {
            case .established(let keys):
                pendingResult = .success(keys)
            case .failed(let reason):
                pendingResult = .failure(HandshakeError.failed(reason))
            default:
                break
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
 // P0 11.3: 检查是否有早到的结果
            if let result = self.pendingResult {
                self.pendingResult = nil
                switch result {
                case .success(let keys):
                    continuation.resume(returning: keys)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
                return
            }

            self.pendingContinuation = continuation

 // P0 11.2 & 11.4: 设置可取消的超时任务
 // 使用 .sleep(until:tolerance:clock:) 实现超时
 // tolerance 设为 100ms，SLA < 1s（非实时系统）
            if shouldScheduleMessageBTimeout {
                self.timeoutTask = Task {
                    do {
                        try await Task.sleep(
                            until: clock.now + self.timeout,
                            tolerance: HandshakeConstants.timeoutTolerance,
                            clock: clock
                        )
 // 超时触发
                        await self.handleTimeout()
                    } catch is CancellationError {
                        return
                    } catch {
                        SkyBridgeLogger.p2p.error(
                            "Handshake MessageB timeout task failed unexpectedly: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                        )
                        await self.handleTimeout()
                    }
                }
            }
        }
    }

 /// 处理收到的消息
 /// - Parameters:
 /// - data: 消息数据
 /// - peer: 发送方
    public func handleMessage(_ data: Data, from peer: PeerIdentifier) async {
        // Phase C1: unwrap padded handshake frames (traffic-analysis mitigation).
        let unwrapped = HandshakePadding.unwrapIfNeeded(data, label: "rx")

        if isFinishedMessage(unwrapped) {
            if let finished = try? HandshakeFinished.decode(from: unwrapped) {
                await handleFinished(finished, from: peer)
                return
            }
        }

        // Rekey hardening:
        // During in-band rekey (Classic -> PQC), ciphertext from the previous session can arrive interleaved
        // with handshake frames. Those bytes must not fail the handshake parser (e.g. versionMismatch 1 vs 139).
        let isHandshakeControl = isCompleteHandshakeControlFrame(unwrapped)

        switch state {
        case .sendingMessageA:
            if !isHandshakeControl { return }
            await handleMessageB(unwrapped)
        case .waitingMessageB:
            if !isHandshakeControl { return }
            await handleMessageB(unwrapped)
        case .processingMessageB:
            SkyBridgeLogger.p2p.warning("Ignored handshake message during processingMessageB")

        case .waitingFinished:
            if let finished = try? HandshakeFinished.decode(from: unwrapped) {
                await handleFinished(finished, from: peer)
            } else {
                SkyBridgeLogger.p2p.warning("Unexpected message while waitingFinished")
            }
        case .idle:
 // 作为响应方处理 MessageA
            await handleMessageA(unwrapped, from: peer)

        default:
 // 忽略非预期消息
            SkyBridgeLogger.p2p.warning("Unexpected handshake message in state")
        }
    }

 /// 取消握手 (P0 - 11.6)
 ///
 /// **关键**：
 /// - 调用方取消时必须 zeroize context
 /// - 取消 timeoutTask
 /// - 发射 SecurityEvent(.handshakeFailed) with reason .cancelled
    public func cancel() async {
 // 只有在非 idle 状态才需要取消
        guard case .idle = state else {
            responderOperationToken = nil
            finishedCommitToken = nil
            localFinishedDelivery = nil
            let contextToInvalidate = context
            context = nil
            pendingFinished = nil
            clearAuthenticatedRemoteAuthority()
            state = .failed(reason: .cancelled)

            let negotiatedSuite = await contextToInvalidate?.invalidateAndTakeNegotiatedSuite()
            let isFallback = negotiatedSuite.map { cryptoProvider.activeSuite.isPQC && !$0.isPQC }
            let peerId = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(currentPeer?.deviceId)

 // 取消超时任务
            timeoutTask?.cancel()
            timeoutTask = nil

            await releasePendingArbiterAttempt()
            if let lease = establishedArbiterLease {
                establishedArbiterLease = nil
                _ = await sessionArbiter.clearEstablished(lease)
            }

 // 发射取消事件 ( 11.6)
            await SecurityEventEmitter.shared.emit(SecurityEvent(
                type: .handshakeFailed,
                severity: .info,
                message: "Handshake cancelled by caller",
                context: [
                    "reason": "cancelled",
                    "peer": peerId,
                    // Paper terminology alignment (see Docs + TranscriptBuilder):
                    "policyInTranscript": "1",
                    "transcriptBinding": "1",
                    "downgradeResistance": "policy_gate+no_timeout_fallback+rate_limited",
                    "policyRequirePQC": policy.requirePQC ? "1" : "0",
                    "policyAllowClassicFallback": policy.allowClassicFallback ? "1" : "0",
                    "policyMinimumTier": policy.minimumTier.rawValue,
                    "policyRequireSecureEnclavePoP": policy.requireSecureEnclavePoP ? "1" : "0"
                ]
            ))

 // 记录取消指标
            metricsCollector.recordFinish()
            lastMetrics = metricsCollector.buildMetrics(
                cryptoSuite: negotiatedSuite,
                isFallback: isFallback,
                failureReason: .cancelled
            )

 // 使用 finishOnce 统一收敛 (P0 - 11.2)
            finishOnce(with: .failure(HandshakeError.failed(.cancelled)))

            return
        }
    }

 /// 获取当前状态（用于测试）
    public func getCurrentState() -> HandshakeState {
        return state
    }

    public func getAuthenticatedRemoteAuthority() -> AuthenticatedRemoteAuthority? {
        authenticatedRemoteAuthority
    }

    public func getAuthenticatedHandshakePeerBinding() -> AuthenticatedHandshakePeerBinding? {
        guard let authenticatedRemoteAuthority else { return nil }
        return AuthenticatedHandshakePeerBinding(
            authority: authenticatedRemoteAuthority,
            authenticatedRemoteSOAPeerId: authenticatedRemoteSOAPeerId
        )
    }

    /// The exact local signing identity is available only after both Finished directions
    /// committed. Legacy attempts without a proven local SOA/device-ID binding return nil.
    public func getAuthenticatedLocalIdentityBinding(matching keys: SessionKeys? = nil) -> ProtocolIdentityBinding? {
        guard case .established(let current) = state,
              authenticatedFinishedConfirmation(matching: keys ?? current) != nil else { return nil }
        return authenticatedLocalIdentityBinding
    }

    /// Diagnostic only, never identity authority. Retained through failure/cancellation so
    /// an unavailable audio binding is distinguishable from malformed local identity material.
    public func getLocalIdentityCaptureDiagnostic() -> LocalIdentityCaptureDiagnostic? {
        localIdentityCaptureDiagnostic
    }

    public func getEstablishedArbiterLease() -> PeerSessionArbiter.EstablishedLease? {
        establishedArbiterLease
    }

    func productConnectivityAttemptSnapshot()
        -> ProductConnectivityHandshakeAttemptSnapshot {
        ProductConnectivityHandshakeAttemptSnapshot(
            localActiveSuite: cryptoProvider.activeSuite,
            localOfferedSuites: offeredSuites ?? [cryptoProvider.activeSuite],
            requirePQC: policy.requirePQC,
            allowClassicFallback: policy.allowClassicFallback,
            outboundSOAAttemptID: soaMetadata?.attemptId
        )
    }

    private func captureCandidateRemoteAuthority(
        _ authority: AuthenticatedRemoteAuthority?,
        authenticatedRemoteSOAPeerId: Data?
    ) {
        candidateRemoteAuthority = authority
        candidateRemoteSOAPeerId = authority == nil ? nil : authenticatedRemoteSOAPeerId
    }

    private func captureCandidateLocalIdentity(
        _ identityKeys: IdentityPublicKeys, authenticatedLocalSOAPeerId: Data?
    ) {
        candidateLocalIdentityBinding = nil
        // Missing SOA/device evidence and the known legacy algorithm intentionally disable
        // only consumers that require a proven local identity. Malformed fields are diagnosed.
        guard let localProtocolDeviceId, let actualSOAPeerId = authenticatedLocalSOAPeerId,
              let configuredSOAPeerId = localSOAPeerId else { return }
        guard actualSOAPeerId == configuredSOAPeerId,
              PeerSessionArbiter.soaPeerId(from: localProtocolDeviceId) == actualSOAPeerId else {
            recordLocalIdentityCaptureDiagnostic(.localDeviceSOAMismatch)
            return
        }
        guard let algorithm = ProtocolSigningAlgorithm(from: identityKeys.protocolAlgorithm) else { return }
        do {
            candidateLocalIdentityBinding = try ProtocolIdentityBinding(
                deviceId: localProtocolDeviceId, protocolSigningAlgorithm: algorithm,
                protocolPublicKeyBytes: identityKeys.protocolPublicKey
            )
        } catch CurrentPathSecurityError.invalidDeviceId {
            recordLocalIdentityCaptureDiagnostic(.invalidDeviceIdentifier)
        } catch CurrentPathSecurityError.invalidProtocolIdentity(_) {
            recordLocalIdentityCaptureDiagnostic(.invalidPublicKeyEncoding)
        } catch {
            recordLocalIdentityCaptureDiagnostic(.identityBindingRejected)
        }
    }

    private func recordLocalIdentityCaptureDiagnostic(_ diagnostic: LocalIdentityCaptureDiagnostic) {
        candidateLocalIdentityBinding = nil
        guard localIdentityCaptureDiagnostic == nil else { return }
        localIdentityCaptureDiagnostic = diagnostic
        SkyBridgeLogger.p2p.warning("Audio local identity unavailable: \(diagnostic.rawValue, privacy: .public)")
    }

    private func promoteCandidateRemoteAuthority() -> Bool {
        guard let candidateRemoteAuthority else { return false }
        authenticatedRemoteAuthority = candidateRemoteAuthority
        authenticatedRemoteSOAPeerId = candidateRemoteSOAPeerId
        self.candidateRemoteAuthority = nil
        candidateRemoteSOAPeerId = nil
        return true
    }

    private func clearAuthenticatedRemoteAuthority() {
        authenticatedRemoteAuthority = nil
        authenticatedRemoteSOAPeerId = nil
        candidateRemoteAuthority = nil
        candidateRemoteSOAPeerId = nil
        candidateLocalIdentityBinding = nil
        authenticatedLocalIdentityBinding = nil
    }

 /// 获取最近一次握手的指标 ( 13.2)
 /// Requirement 6.1, 6.2
    public func getLastMetrics() -> HandshakeMetrics? {
        return lastMetrics
    }

 // MARK: - Private Methods

    private enum HandshakeWireMessageKind {
        case messageA
        case messageB
    }

 /// 处理 MessageA（响应方）
    private func handleMessageA(_ data: Data, from peer: PeerIdentifier) async {
        // Own the incoming request before identity resolution or context creation
        // can reenter this actor. Cancellation retires every later completion.
        let operationToken = UUID()
        responderOperationToken = operationToken
        state = .processingMessageA
        defer {
            if responderOperationToken == operationToken {
                responderOperationToken = nil
            }
        }
        currentPeer = peer
        localIdentityCaptureDiagnostic = nil
        clearAuthenticatedRemoteAuthority()
        metricsCollector.recordStart()
        let peerDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(
            peer.deviceId
        )

        do {
            SkyBridgeLogger.p2p.info("🧪 mac handleMessageA start peer=\(peerDiagnosticLabel, privacy: .public) bytes=\(data.count, privacy: .public)")
            RemoteControlSmokeStatusWriter.append("mac-handshake messageA-start peer=\(peerDiagnosticLabel) bytes=\(data.count)")
            let messageA = try HandshakeMessageA.decode(from: data)
            RemoteControlSmokeStatusWriter.append("mac-handshake messageA-decoded peer=\(peerDiagnosticLabel) suites=\(messageA.supportedSuites.map { $0.rawValue }.joined(separator: ","))")
            let resolvedIdentity = try await resolveIdentity()
            guard responderOperationToken == operationToken else { return }
            RemoteControlSmokeStatusWriter.append("mac-handshake identity-resolved peer=\(peerDiagnosticLabel) sigA=\(String(describing: resolvedIdentity.sigAAlgorithm))")

 // 响应方通过本地 KEM 私钥解封装 MessageA，不需要读取对端 KEM 公钥。
 // 这样握手响应不会依赖 MainActor 上的信任记录 UI 快照。
            let peerKEMPublicKeys: [CryptoSuite: Data] = [:]
            RemoteControlSmokeStatusWriter.append("mac-handshake trust-loaded peer=\(peerDiagnosticLabel) kemKeys=0 source=responder-not-required")
            let activeProtocolSigningAlgorithm = resolvedIdentity.sigAAlgorithm
                .flatMap(ProtocolSigningAlgorithm.init(from:))
                ?? sigAAlgorithm.flatMap(ProtocolSigningAlgorithm.init(from:))
            let ctx = try await HandshakeContext.create(
                role: .responder,
                cryptoProvider: cryptoProvider,
                signatureProvider: signatureProvider,
                protocolSignatureProvider: protocolSignatureProvider,
                sePoPSignatureProvider: sePoPSignatureProvider,
                cryptoPolicy: cryptoPolicy,
                kemIdentityStore: kemIdentityStore,
                peerKEMPublicKeys: peerKEMPublicKeys,
                offeredSuites: offeredSuites,
                activeProtocolSigningAlgorithm: activeProtocolSigningAlgorithm,
                pqcModeSelection: try localModePolicy.get().selection
            )
            guard responderOperationToken == operationToken else {
                await ctx.zeroize()
                return
            }
            RemoteControlSmokeStatusWriter.append("mac-handshake context-created peer=\(peerDiagnosticLabel)")
            context = ctx

            // 处理 MessageA
            do {
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA processMessageA peer=\(peerDiagnosticLabel, privacy: .public)")
                if policy.requireSecureEnclavePoP, resolvedIdentity.secureEnclaveKeyHandle == nil {
                    throw HandshakeError.failed(.secureEnclavePoPRequired)
                }
                let pinnedSEPublicKey: Data?
                if policy.requireSecureEnclavePoP || messageA.secureEnclaveSignature != nil {
                    RemoteControlSmokeStatusWriter.append("mac-handshake se-pin-load-start peer=\(peerDiagnosticLabel)")
                    pinnedSEPublicKey = await trustProvider.trustedSecureEnclavePublicKey(for: peer.deviceId)
                    guard responderOperationToken == operationToken else { return }
                    RemoteControlSmokeStatusWriter.append("mac-handshake se-pin-load-done peer=\(peerDiagnosticLabel) present=\(pinnedSEPublicKey != nil ? "1" : "0")")
                } else {
                    pinnedSEPublicKey = nil
                    RemoteControlSmokeStatusWriter.append("mac-handshake se-pin-skipped peer=\(peerDiagnosticLabel) reason=not-required")
                }
                RemoteControlSmokeStatusWriter.append("mac-handshake processA-call-start peer=\(peerDiagnosticLabel)")
                try await ctx.processMessageA(
                    messageA,
                    policy: policy,
                    postSignatureValidation: { identityKeys in
                        try await self.enforceIdentityPinning(
                            deviceId: peer.deviceId,
                            identityKeys: identityKeys
                        )
                    },
                    secureEnclavePublicKey: pinnedSEPublicKey
                )
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA processMessageA done peer=\(peerDiagnosticLabel, privacy: .public)")
                RemoteControlSmokeStatusWriter.append("mac-handshake messageA-processed peer=\(peerDiagnosticLabel)")
            } catch {
                guard responderOperationToken == operationToken else { return }
                await handleHandshakeError(error, context: ctx, expectedResponderOperation: operationToken)
                RemoteControlSmokeStatusWriter.append("mac-handshake messageA-process-failed peer=\(peerDiagnosticLabel) \(SkyBridgeDiagnosticRedaction.errorSummary(error))")
                return
            }

            guard responderOperationToken == operationToken else { return }
            if let soa = messageA.soaExtension,
               let localPeerId = localSOAPeerId {
                // SOA binding must come from authenticated MessageA fields.
                // Endpoint-derived peer identifiers are routing hints only.
                let expectedRemotePeerId = expectedRemoteSOAPeerId ?? soa.initiatorPeerId
                let pairKey = PeerSessionArbiter.pairKey(
                    localPeerId: localPeerId,
                    remotePeerId: soa.initiatorPeerId,
                    scope: soaSessionScope
                )
                let decision = await sessionArbiter.evaluateIncomingWithReservation(
                    pairKey: pairKey,
                    remoteInitiatorPeerId: soa.initiatorPeerId,
                    remoteAttemptId: soa.attemptId,
                    targetPeerId: soa.targetPeerId,
                    expectedRemotePeerId: expectedRemotePeerId,
                    localPeerId: localPeerId,
                    authenticationState: .authenticated,
                    establishedPolicy: authenticatedIncomingEstablishedPolicy
                )
                guard case .processingMessageA = state else {
                    switch decision {
                    case .accept(let reservation),
                         .acceptAndReplaceEstablished(let reservation),
                         .acceptAndSupersedeLocal(let reservation, _, _):
                        _ = await sessionArbiter.cancelEstablishment(reservation)
                    case .rejectAlreadyConnected,
                         .rejectBinding,
                         .rejectRateLimited,
                         .rejectLocalWinner:
                        break
                    }
                    return
                }
                switch decision {
                case .accept(let reservation):
                    soaPairKey = pairKey
                    soaAttemptId = soa.attemptId
                    establishmentReservation = reservation
                    soaAttemptRegisteredAsOutgoing = false
                    candidateRemoteSOAPeerId = soa.initiatorPeerId
                case .acceptAndReplaceEstablished(let reservation):
                    soaPairKey = pairKey
                    soaAttemptId = soa.attemptId
                    establishmentReservation = reservation
                    soaAttemptRegisteredAsOutgoing = false
                    candidateRemoteSOAPeerId = soa.initiatorPeerId
                case .acceptAndSupersedeLocal(let reservation, _, _):
                    soaPairKey = pairKey
                    soaAttemptId = soa.attemptId
                    establishmentReservation = reservation
                    soaAttemptRegisteredAsOutgoing = false
                    candidateRemoteSOAPeerId = soa.initiatorPeerId
                case .rejectAlreadyConnected:
                    await transitionToFailed(.peerRejected(message: "already_connected"))
                    return
                case .rejectBinding:
                    await transitionToFailed(.invalidMessageFormat("SOA binding check failed"))
                    return
                case .rejectRateLimited:
                    await transitionToFailed(.peerRejected(message: "soa_rate_limited"))
                    return
                case .rejectLocalWinner:
                    let reason = PeerSessionArbiter.supersededFailureReason(
                        winnerPeerId: localPeerId,
                        winnerAttemptId: soaAttemptId ?? Data()
                    )
                    await transitionToFailed(reason)
                    return
                }
            }

 // 构建 MessageB
            state = .sendingMessageB
            let messageB: HandshakeMessageB
            let messageBSecret: SecureBytes
            do {
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA buildMessageB peer=\(peerDiagnosticLabel, privacy: .public)")
 // 获取用于签名的私钥
                let result = try await ctx.buildMessageB(
                    identityKeyHandle: resolvedIdentity.identityKeyHandle,
                    identityPublicKey: resolvedIdentity.identityPublicKey,
                    policy: policy,
                    secureEnclaveKeyHandle: resolvedIdentity.secureEnclaveKeyHandle
                )
                messageB = result.message
                messageBSecret = result.sharedSecret
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA buildMessageB done peer=\(peerDiagnosticLabel, privacy: .public) suite=\(messageB.selectedSuite.rawValue, privacy: .public)")
                RemoteControlSmokeStatusWriter.append("mac-handshake messageB-built peer=\(peerDiagnosticLabel) suite=\(messageB.selectedSuite.rawValue)")
            } catch {
                guard responderOperationToken == operationToken else { return }
                await handleHandshakeError(error, context: ctx, expectedResponderOperation: operationToken)
                RemoteControlSmokeStatusWriter.append("mac-handshake messageB-build-failed peer=\(peerDiagnosticLabel) \(SkyBridgeDiagnosticRedaction.errorSummary(error))")
                return
            }
            defer { messageBSecret.zeroize() }
            guard responderOperationToken == operationToken else { return }
            // MessageA's SOA was authenticated and admitted above. The local key comes from
            // the built MessageB, never from a later default-algorithm identity lookup.
            do {
                captureCandidateLocalIdentity(
                    try messageB.decodedIdentityPublicKeys(),
                    authenticatedLocalSOAPeerId: messageA.soaExtension?.targetPeerId
                )
            } catch {
                recordLocalIdentityCaptureDiagnostic(.malformedPublicIdentity)
            }

 // 发送 MessageB（失败时必须 zeroize - 11.5）
            do {
                let padded = try HandshakePadding.wrapIfEnabled(messageB.encoded, label: "MessageB")
#if DEBUG || SKYBRIDGE_TESTING
                if ProcessInfo.processInfo.environment["SKYBRIDGE_SMOKE_ROLE"] == "mac-host" {
                    SkyBridgeLogger.p2p.info(
                        "📤 Handshake MessageB: total=\(padded.count) bytes, suite=\(messageB.selectedSuite.rawValue)"
                    )
                }
#endif
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA sendMessageB peer=\(peerDiagnosticLabel, privacy: .public) bytes=\(padded.count, privacy: .public)")
                try await transport.send(to: peer, data: padded)
                RemoteControlSmokeStatusWriter.append("mac-handshake messageB-sent peer=\(peerDiagnosticLabel) bytes=\(padded.count)")
            } catch {
                guard responderOperationToken == operationToken else { return }
                await handleHandshakeError(HandshakeError.failed(.transportError(error.localizedDescription)), context: ctx, expectedResponderOperation: operationToken)
                RemoteControlSmokeStatusWriter.append("mac-handshake messageB-send-failed peer=\(peerDiagnosticLabel) \(SkyBridgeDiagnosticRedaction.errorSummary(error))")
                return
            }

            guard responderOperationToken == operationToken else { return }
 // 响应方在发送 MessageB 后完成
            let sessionKeys: SessionKeys
            do {
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA finalizeResponderKeys peer=\(peerDiagnosticLabel, privacy: .public)")
                sessionKeys = try await ctx.finalizeResponderSessionKeys(sharedSecret: messageBSecret)
                SkyBridgeLogger.p2p.info("🧪 mac handleMessageA finalizeResponderKeys done peer=\(peerDiagnosticLabel, privacy: .public) suite=\(sessionKeys.negotiatedSuite.rawValue, privacy: .public)")
                RemoteControlSmokeStatusWriter.append("mac-handshake responder-keys-finalized peer=\(peerDiagnosticLabel) suite=\(sessionKeys.negotiatedSuite.rawValue)")
            } catch {
                guard responderOperationToken == operationToken else { return }
                await handleHandshakeError(error, context: ctx, expectedResponderOperation: operationToken)
                RemoteControlSmokeStatusWriter.append("mac-handshake responder-keys-failed peer=\(peerDiagnosticLabel) \(SkyBridgeDiagnosticRedaction.errorSummary(error))")
                return
            }

            guard responderOperationToken == operationToken else { return }
            let remoteAuthority = await ctx.getAuthenticatedRemoteAuthority()
            guard responderOperationToken == operationToken else { return }
            captureCandidateRemoteAuthority(
                remoteAuthority,
                authenticatedRemoteSOAPeerId: candidateRemoteSOAPeerId
            )

 // 清理敏感数据
            await ctx.zeroize()
            guard responderOperationToken == operationToken else { return }
            context = nil

            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            state = .waitingFinished(deadline: deadline, sessionKeys: sessionKeys, expectingFrom: .initiator)
            let finishedDeliveryToken = UUID()
            localFinishedDelivery = .sending(
                token: finishedDeliveryToken,
                sessionId: sessionKeys.sessionId
            )

            timeoutTask?.cancel()
            timeoutTask = Task {
                do {
                    try await Task.sleep(
                        until: clock.now + self.timeout,
                        tolerance: HandshakeConstants.timeoutTolerance,
                        clock: clock
                    )
                    await self.handleTimeout()
                } catch is CancellationError {
                    return
                } catch {
                    SkyBridgeLogger.p2p.error(
                        "Handshake responder timeout task failed unexpectedly: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                    )
                    await self.handleTimeout()
                }
            }

            do {
                let finished = try makeFinished(
                    direction: .responderToInitiator,
                    sessionKeys: sessionKeys
                )
                let padded = try HandshakePadding.wrapIfEnabled(finished.encoded, label: "Finished")
                try await transport.send(to: peer, data: padded)
                RemoteControlSmokeStatusWriter.append("mac-handshake finished-sent peer=\(peerDiagnosticLabel) bytes=\(padded.count)")
            } catch {
                guard isCurrentLocalFinishedSend(
                    finishedDeliveryToken,
                    sessionId: sessionKeys.sessionId
                ) else { return }
                await transitionToFailed(.transportError(error.localizedDescription), negotiatedSuite: sessionKeys.negotiatedSuite)
                RemoteControlSmokeStatusWriter.append("mac-handshake finished-send-failed peer=\(peerDiagnosticLabel) \(SkyBridgeDiagnosticRedaction.errorSummary(error))")
                return
            }

            guard isCurrentLocalFinishedSend(
                finishedDeliveryToken,
                sessionId: sessionKeys.sessionId
            ) else { return }
            localFinishedDelivery = .sent(sessionId: sessionKeys.sessionId)

            if let pending = pendingFinished {
                pendingFinished = nil
                await handleFinished(pending, from: peer)
            }

        } catch {
            guard responderOperationToken == operationToken else { return }
            await handleHandshakeError(error, rawHandshakeData: data, messageKind: .messageA, expectedResponderOperation: operationToken)
        }
    }

 /// 处理 MessageB（发起方）
    private func handleMessageB(_ data: Data) async {
 // 13.2: 记录 MessageB 接收时间 (Requirement 6.1)
        metricsCollector.recordMessageBReceived()

        guard let ctx = context else {
            await transitionToFailed(.invalidMessageFormat("No context available"))
            return
        }

        let epoch = messageBEpoch &+ 1
        messageBEpoch = epoch
        state = .processingMessageB(epoch: epoch)

        do {
            let messageB = try HandshakeMessageB.decode(from: data)

 // 9.1: 验证 selectedSuite 与 sigA 算法的兼容性
 // Requirements: 1.1, 1.2
            if let sigAAlg = sigAAlgorithm {
                guard PreNegotiationSignatureSelector.validateSuiteCompatibility(
                    selectedSuite: messageB.selectedSuite,
                    sigAAlgorithm: sigAAlg
                ) else {
 // 发射签名算法不匹配事件
                    await SecurityEventEmitter.shared.emit(SecurityEvent(
                        type: .signatureAlgorithmMismatch,
                        severity: .high,
                        message: "Suite-signature mismatch: selectedSuite incompatible with sigA algorithm",
                        context: [
                            "selectedSuite": messageB.selectedSuite.rawValue,
                            "sigAAlgorithm": sigAAlg.rawValue,
                            "deviceId": SkyBridgeDiagnosticRedaction.stableIdentifierLabel(currentPeer?.deviceId)
                        ]
                    ))
                    await transitionToFailed(.suiteSignatureMismatch(
                        selectedSuite: messageB.selectedSuite.rawValue,
                        sigAAlgorithm: sigAAlg.rawValue
                    ))
                    return
                }
            }

            let pinnedDeviceId = currentPeer?.deviceId
            let postSignatureValidation: (@Sendable (IdentityPublicKeys) async throws -> Void)?
            if let pinnedDeviceId {
                postSignatureValidation = { identityKeys in
                    try await self.enforceIdentityPinning(
                        deviceId: pinnedDeviceId,
                        identityKeys: identityKeys
                    )
                }
            } else {
                postSignatureValidation = nil
            }

            let pinnedSEPublicKey: Data?
            if let pinnedDeviceId {
                pinnedSEPublicKey = await trustProvider.trustedSecureEnclavePublicKey(for: pinnedDeviceId)
            } else {
                pinnedSEPublicKey = nil
            }

            let sessionKeys = try await ctx.processMessageB(
                messageB,
                policy: policy,
                postSignatureValidation: postSignatureValidation,
                secureEnclavePublicKey: pinnedSEPublicKey
            )

            guard case .processingMessageB(let currentEpoch) = state,
                  currentEpoch == epoch else {
                await ctx.zeroize()
                context = nil
                SkyBridgeLogger.p2p.warning("Handshake state changed during MessageB processing")
                return
            }

            captureCandidateRemoteAuthority(
                await ctx.getAuthenticatedRemoteAuthority(),
                authenticatedRemoteSOAPeerId: candidateRemoteSOAPeerId
            )
            await ctx.zeroize()
            context = nil

            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            state = .waitingFinished(deadline: deadline, sessionKeys: sessionKeys, expectingFrom: .responder)

            timeoutTask?.cancel()
            timeoutTask = Task {
                do {
                    try await Task.sleep(
                        until: clock.now + self.timeout,
                        tolerance: HandshakeConstants.timeoutTolerance,
                        clock: clock
                    )
                    await self.handleTimeout()
                } catch is CancellationError {
                    return
                } catch {
                    SkyBridgeLogger.p2p.error(
                        "Handshake initiator timeout task failed unexpectedly: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                    )
                    await self.handleTimeout()
                }
            }

            if let pending = pendingFinished {
                pendingFinished = nil
                await handleFinished(pending, from: currentPeer ?? PeerIdentifier(deviceId: "unknown"))
            }

        } catch {
            await handleHandshakeError(error, context: ctx, rawHandshakeData: data, messageKind: .messageB)
        }
    }

 /// 处理超时 ( 11.4)
 ///
 /// **关键**：
 /// - 超时后调用 context.zeroize()
 /// - 转换到 failed 状态
    private func handleTimeout() async {
        let suite: CryptoSuite?
        switch state {
        case .waitingMessageB:
            suite = nil
        case .waitingFinished(_, let sessionKeys, _):
            suite = sessionKeys.negotiatedSuite
        default:
            return
        }

 // 13.2: 记录超时 (Requirement 6.2)
        metricsCollector.recordTimeout()

 // 超时后必须 zeroize ( 11.4)
        if let ctx = context {
            await ctx.zeroize()
            context = nil
        }

        await transitionToFailed(.timeout, negotiatedSuite: suite)
    }

    private nonisolated func isFinishedMessage(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.prefix(4).elementsEqual([0x46, 0x49, 0x4E, 0x31])
    }

    private nonisolated func isCompleteHandshakeControlFrame(_ data: Data) -> Bool {
        if (try? HandshakeFinished.decode(from: data)) != nil { return true }
        guard data.count >= 5, data.first == HandshakeConstants.protocolVersion else { return false }
        if (try? HandshakeMessageA.decode(from: data)) != nil { return true }
        if (try? HandshakeMessageB.decode(from: data)) != nil { return true }
        return false
    }

    private func makeFinished(
        direction: HandshakeFinished.Direction,
        sessionKeys: SessionKeys
    ) throws -> HandshakeFinished {
        let baseKey: Data
        let label: String
        switch direction {
        case .responderToInitiator:
            baseKey = sessionKeys.sendKey
            label = "R2I"
        case .initiatorToResponder:
            baseKey = sessionKeys.sendKey
            label = "I2R"
        }

        let macKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: baseKey),
            salt: Data(),
            info: Data("SkyBridge-FINISHED|\(label)|".utf8) + sessionKeys.transcriptHash,
            outputByteCount: 32
        )
        let mac = HMAC<SHA256>.authenticationCode(for: sessionKeys.transcriptHash, using: macKey)
        return HandshakeFinished(direction: direction, mac: Data(mac))
    }

    private func verifyFinished(
        _ finished: HandshakeFinished,
        sessionKeys: SessionKeys,
        expectingFrom: HandshakeRole
    ) -> Bool {
        let expectedDirection: HandshakeFinished.Direction
        let baseKey: Data
        let label: String

        switch expectingFrom {
        case .initiator:
            expectedDirection = .initiatorToResponder
            baseKey = sessionKeys.receiveKey
            label = "I2R"
        case .responder:
            expectedDirection = .responderToInitiator
            baseKey = sessionKeys.receiveKey
            label = "R2I"
        }

        guard finished.direction == expectedDirection else { return false }
        guard finished.mac.count == 32 else { return false }

        let macKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: baseKey),
            salt: Data(),
            info: Data("SkyBridge-FINISHED|\(label)|".utf8) + sessionKeys.transcriptHash,
            outputByteCount: 32
        )
        let expectedMac = Data(HMAC<SHA256>.authenticationCode(for: sessionKeys.transcriptHash, using: macKey))
        return constantTimeEqual(expectedMac, finished.mac)
    }

    private nonisolated func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        if a.count != b.count { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private func handleFinished(_ finished: HandshakeFinished, from peer: PeerIdentifier) async {
        switch state {
        case .waitingMessageB, .processingMessageB:
            guard pendingFinished == nil else {
                await transitionToFailed(.invalidMessageFormat("Duplicate pending Finished"))
                return
            }
            pendingFinished = finished
            return
        case .waitingFinished(_, let sessionKeys, let expectingFrom):
            guard verifyFinished(finished, sessionKeys: sessionKeys, expectingFrom: expectingFrom) else {
                let expectedDirection: HandshakeFinished.Direction = (expectingFrom == .initiator) ? .initiatorToResponder : .responderToInitiator
                let peerDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(
                    peer.deviceId
                )
                SkyBridgeLogger.p2p.error(
                    "❌ Finished MAC verify failed: peer=\(peerDiagnosticLabel, privacy: .public) suite=\(sessionKeys.negotiatedSuite.rawValue, privacy: .public) expectedDirection=\(expectedDirection.rawValue, privacy: .public) gotDirection=\(finished.direction.rawValue, privacy: .public)"
                )
                await transitionToFailed(.keyConfirmationFailed, negotiatedSuite: sessionKeys.negotiatedSuite)
                return
            }

            if expectingFrom == .initiator {
                switch localFinishedDelivery {
                case .some(.sending(_, let sessionId)) where sessionId == sessionKeys.sessionId:
                    guard pendingFinished == nil else {
                        await transitionToFailed(
                            .invalidMessageFormat("Duplicate pending Finished"),
                            negotiatedSuite: sessionKeys.negotiatedSuite
                        )
                        return
                    }
                    pendingFinished = finished
                    return
                case .some(.sent(let sessionId)) where sessionId == sessionKeys.sessionId:
                    break
                default:
                    await transitionToFailed(
                        .invalidMessageFormat("Finished delivery does not own the current session"),
                        negotiatedSuite: sessionKeys.negotiatedSuite
                    )
                    return
                }
            }

            guard finishedCommitToken == nil else { return }
            let commitToken = UUID()
            finishedCommitToken = commitToken

            if expectingFrom == .responder {
                localFinishedDelivery = .sending(
                    token: commitToken,
                    sessionId: sessionKeys.sessionId
                )
                do {
                    let clientFinished = try makeFinished(direction: .initiatorToResponder, sessionKeys: sessionKeys)
                    let padded = try HandshakePadding.wrapIfEnabled(clientFinished.encoded, label: "Finished")
                    try await transport.send(to: peer, data: padded)
                } catch {
                    guard isCurrentFinishedCommit(
                        commitToken,
                        sessionId: sessionKeys.sessionId
                    ) else {
                        return
                    }
                    await transitionToFailed(.transportError(error.localizedDescription), negotiatedSuite: sessionKeys.negotiatedSuite)
                    return
                }
                guard isCurrentFinishedCommit(
                    commitToken,
                    sessionId: sessionKeys.sessionId
                ), isCurrentLocalFinishedSend(
                    commitToken,
                    sessionId: sessionKeys.sessionId
                ) else {
                    return
                }
                localFinishedDelivery = .sent(sessionId: sessionKeys.sessionId)
            }

            guard case .some(.sent(let deliveredSessionId)) = localFinishedDelivery,
                  deliveredSessionId == sessionKeys.sessionId else {
                await transitionToFailed(
                    .invalidMessageFormat("Local Finished has not been delivered"),
                    negotiatedSuite: sessionKeys.negotiatedSuite
                )
                return
            }

            let committedArbiterLease: PeerSessionArbiter.EstablishedLease?
            if let pairKey = soaPairKey {
                guard let establishmentReservation,
                      establishmentReservation.pairKey == pairKey else {
                    await transitionToFailed(
                        .invalidMessageFormat("Missing SOA establishment reservation"),
                        negotiatedSuite: sessionKeys.negotiatedSuite
                    )
                    return
                }
                let lease: PeerSessionArbiter.EstablishedLease
                do {
                    lease = try await sessionArbiter.commitEstablished(
                        establishmentReservation,
                        sessionId: sessionKeys.sessionId
                    )
                } catch let error as PeerSessionArbiter.EstablishmentCommitError {
                    guard isCurrentFinishedCommit(
                        commitToken,
                        sessionId: sessionKeys.sessionId
                    ) else {
                        return
                    }
                    let reason: String
                    switch error {
                    case .reservationInvalidated:
                        reason = "soa_establishment_reservation_invalidated"
                    case .establishedOwnerChanged:
                        reason = "soa_established_owner_changed"
                    }
                    await transitionToFailed(
                        .peerRejected(message: reason),
                        negotiatedSuite: sessionKeys.negotiatedSuite
                    )
                    return
                } catch {
                    guard isCurrentFinishedCommit(
                        commitToken,
                        sessionId: sessionKeys.sessionId
                    ) else {
                        return
                    }
                    await transitionToFailed(
                        .peerRejected(message: "soa_establishment_commit_failed"),
                        negotiatedSuite: sessionKeys.negotiatedSuite
                    )
                    return
                }
                guard isCurrentFinishedCommit(
                    commitToken,
                    sessionId: sessionKeys.sessionId
                ) else {
                    _ = await sessionArbiter.clearEstablished(lease)
                    return
                }
                committedArbiterLease = lease
            } else {
                committedArbiterLease = nil
            }

            guard promoteCandidateRemoteAuthority() else {
                establishedArbiterLease = committedArbiterLease
                await transitionToFailed(
                    .invalidMessageFormat(
                        "Finished verified without an authenticated remote authority"
                    ),
                    negotiatedSuite: sessionKeys.negotiatedSuite
                )
                return
            }

            do {
                let mode = try localModePolicy.get()
                try PQCModePolicyStore.standard.withCurrent(mode) {
                    guard !sessionKeys.negotiatedSuite.isPQCGroup
                        || mode.selection.permittedSuiteWireIds.contains(sessionKeys.negotiatedSuite.wireId) else {
                        throw PQCModeSelectionError.invalidCapabilities
                    }
                    establishedArbiterLease = committedArbiterLease
                    establishmentReservation = nil
                    soaAttemptRegisteredAsOutgoing = false
                    finishedCommitToken = nil
                    authenticatedLocalIdentityBinding = candidateLocalIdentityBinding
                    candidateLocalIdentityBinding = nil
                    state = .established(sessionKeys: sessionKeys)
                }
            } catch {
                establishedArbiterLease = committedArbiterLease
                await transitionToFailed(.peerRejected(message: "pqc_mode_policy_changed_or_disallowed"), negotiatedSuite: sessionKeys.negotiatedSuite)
                return
            }

            let negotiatedSuite = sessionKeys.negotiatedSuite
            let isFallback = cryptoProvider.activeSuite.isPQC && !negotiatedSuite.isPQC
            metricsCollector.recordFinish()
            lastMetrics = metricsCollector.buildMetrics(
                cryptoSuite: negotiatedSuite,
                isFallback: isFallback,
                failureReason: nil
            )

            // Commit the successful state before observability actor hops. Once this
            // continuation is resumed, later cancellation is teardown of an established
            // session rather than cancellation of an in-flight Finished commit.
            finishOnce(with: .success(sessionKeys))

            // Phase A (TDSC): start tamper-evident audit chain anchored to transcript hash,
            // and emit an explicit "handshake established" event with session metadata.
            await AuditTrail.shared.beginSession(sessionId: sessionKeys.sessionId, anchor: sessionKeys.transcriptHash)
            await SecurityEventEmitter.shared.emit(SecurityEvent(
                type: .handshakeEstablished,
                severity: .info,
                message: "Handshake established (Finished verified)",
                context: [
                    "sessionId": SkyBridgeDiagnosticRedaction.redacted,
                    "peer": SkyBridgeDiagnosticRedaction.stableIdentifierLabel(peer.deviceId),
                    "suite": negotiatedSuite.rawValue,
                    "transcriptHash": SkyBridgeDiagnosticRedaction.redacted,
                    // Paper terminology alignment:
                    // - policy-in-transcript: HandshakePolicy is deterministically encoded into transcriptHash
                    // - transcript binding: sigB/Finished authenticate transcriptHash (covers selectedSuite + policy)
                    // - downgrade resistance: policy gate + no timeout-triggered fallback + per-peer rate limiting
                    "policyInTranscript": "1",
                    "transcriptBinding": "1",
                    "downgradeResistance": "policy_gate+no_timeout_fallback+rate_limited",
                    "policyRequirePQC": policy.requirePQC ? "1" : "0",
                    "policyAllowClassicFallback": policy.allowClassicFallback ? "1" : "0",
                    "policyMinimumTier": policy.minimumTier.rawValue,
                    "policyRequireSecureEnclavePoP": policy.requireSecureEnclavePoP ? "1" : "0"
                ]
            ))

        default:
            SkyBridgeLogger.p2p.warning("Unexpected FINISHED in state")
        }
    }

 /// 转换到失败状态 ( 11.5)
 ///
 /// **关键**：
 /// - 转换到 failed 状态
 /// - 发射 SecurityEvent
 /// - 使用 finishOnce 统一收敛
 /// - 记录到 DiscoveryDiagnosticsService 以便用户可见
    private func transitionToFailed(_ reason: HandshakeFailureReason, negotiatedSuite: CryptoSuite? = nil) async {
        responderOperationToken = nil
        finishedCommitToken = nil
        localFinishedDelivery = nil
        let contextToInvalidate = context
        context = nil
        pendingFinished = nil
        clearAuthenticatedRemoteAuthority()
        state = .failed(reason: reason)

        let contextSuite = await contextToInvalidate?.invalidateAndTakeNegotiatedSuite()
        await releasePendingArbiterAttempt()
        if let lease = establishedArbiterLease {
            establishedArbiterLease = nil
            _ = await sessionArbiter.clearEstablished(lease)
        }

 // 记录失败指标
        metricsCollector.recordFinish()
        let suite = negotiatedSuite ?? contextSuite
        let isFallback = suite.map { cryptoProvider.activeSuite.isPQC && !$0.isPQC }
        lastMetrics = metricsCollector.buildMetrics(
            cryptoSuite: suite,
            isFallback: isFallback,
            failureReason: reason
        )

 // 使用 finishOnce 统一收敛 (P0 - 11.2)
        finishOnce(with: .failure(HandshakeError.failed(reason)))

 // 记录到诊断服务，以便在 UI 中展示用户可读的错误信息
        let deviceId = currentPeer?.deviceId ?? "unknown"
        Task { @MainActor in
            DiscoveryDiagnosticsService.shared.recordHandshakeFailure(
                deviceId: deviceId,
                reason: reason
            )
        }

 // 发射事件 ( 11.5)
        let peerDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(currentPeer?.deviceId)
        await SecurityEventEmitter.shared.emit(SecurityEvent(
            type: .handshakeFailed,
            severity: .warning,
            message: "Handshake failed: \(reason.diagnosticReasonCode)",
            context: [
                "reason": reason.diagnosticReasonCode,
                "peer": peerDiagnosticLabel,
                // Paper terminology alignment (see Docs + TranscriptBuilder):
                "policyInTranscript": "1",
                "transcriptBinding": "1",
                "downgradeResistance": "policy_gate+no_timeout_fallback+rate_limited",
                "policyRequirePQC": policy.requirePQC ? "1" : "0",
                "policyAllowClassicFallback": policy.allowClassicFallback ? "1" : "0",
                "policyMinimumTier": policy.minimumTier.rawValue,
                "policyRequireSecureEnclavePoP": policy.requireSecureEnclavePoP ? "1" : "0"
            ]
        ))
    }

    private func isCurrentLocalFinishedSend(
        _ token: UUID,
        sessionId: String
    ) -> Bool {
        guard case .some(.sending(let currentToken, let currentSessionId)) = localFinishedDelivery,
              currentToken == token,
              currentSessionId == sessionId,
              case .waitingFinished(_, let currentKeys, _) = state else {
            return false
        }
        return currentKeys.sessionId == sessionId
    }

    private func isCurrentFinishedCommit(
        _ token: UUID,
        sessionId: String
    ) -> Bool {
        guard finishedCommitToken == token,
              case .waitingFinished(_, let currentKeys, _) = state else {
            return false
        }
        return currentKeys.sessionId == sessionId
    }

    /// Releases only the reservation owned by this driver incarnation. Clearing
    /// the local fields before the actor hop prevents a reentrant second cleanup
    /// from targeting a replacement attempt.
    private func releasePendingArbiterAttempt() async {
        let reservation = establishmentReservation
        let registeredAsOutgoing = soaAttemptRegisteredAsOutgoing
        establishmentReservation = nil
        soaAttemptRegisteredAsOutgoing = false
        soaPairKey = nil
        soaAttemptId = nil

        guard let reservation else { return }
        if registeredAsOutgoing {
            _ = await sessionArbiter.clearOutgoing(reservation)
        } else {
            _ = await sessionArbiter.cancelEstablishment(reservation)
        }
    }

    private func inactiveOutboundOperationError() -> HandshakeError {
        if case .failed(let reason) = state {
            return .failed(reason)
        }
        return .failed(.cancelled)
    }

 /// 统一收敛成功/失败（防止双 resume）(P0 - 11.2)
 ///
 /// **关键设计**：
 /// - 取消超时任务
 /// - guard pendingContinuation != nil 再 resume
 /// - 立刻置 nil 防止双 resume
 /// - 如果 continuation 尚未建立，暂存到 pendingResult ( 11.3)
    private func finishOnce(with result: Result<SessionKeys, Error>) {
 // 取消超时任务 (P0 - 11.2)
        timeoutTask?.cancel()
        timeoutTask = nil

 // P0 - 11.2: 防止双 resume
        guard let continuation = pendingContinuation else {
 // P0 - 11.3: continuation 尚未建立，暂存结果
            pendingResult = result
            return
        }
 // 立刻置 nil 防止双 resume
        pendingContinuation = nil

        switch result {
        case .success(let keys):
            continuation.resume(returning: keys)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

 /// 签名数据
 ///
 /// **Requirements: 2.1, 2.2, 6.1**
 ///
 /// 签名优先级：
 /// 1. 如果协商的 suite 是 PQC，优先使用 PQC 签名 provider
 /// 2. 如果提供了 identityKeyHandle，使用 CryptoProvider 签名
 /// 3. 都没有则抛出 noSigningCapability 错误
 ///
 /// - Parameter data: 要签名的数据
 /// - Returns: 签名结果
 /// - Throws: HandshakeError.noSigningCapability 或签名失败错误
    func signData(_ data: Data) async throws -> Data {
        let resolvedIdentity = try await resolveIdentity()
        if let identityKeyHandle = resolvedIdentity.identityKeyHandle {
            let provider = await selectSignatureProvider()
            return try await provider.sign(data: data, using: identityKeyHandle)
        }

 // 无签名能力
        throw HandshakeError.noSigningCapability
    }

 /// 根据协商的 suite 选择签名 provider
 ///
 /// **Requirements: 6.1**
 ///
 /// 当 suite 是 PQC (ML-KEM-768 或 X-Wing) 时，使用 PQC 签名 provider
 /// 以保持"最先进技术栈"叙事的一致性
 ///
 /// - Returns: 选择的签名 provider
    private func selectSignatureProvider() async -> any CryptoProvider {
 // 检查是否有协商的 PQC suite
        if let ctx = context, let suite = await ctx.negotiatedSuite, suite.isPQC {
 // PQC suite 优先使用 PQC 签名 provider
            if let pqcProvider = signatureProvider,
               Self.isPQCSignatureTier(pqcProvider.tier) {
                return pqcProvider
            }
 // Fallback: 使用主 cryptoProvider（如果它支持 PQC 签名）
            if Self.isPQCSignatureTier(cryptoProvider.tier) {
                return cryptoProvider
            }
        }

 // Classic suite 或 fallback 使用经典签名
        return signatureProvider ?? cryptoProvider
    }

 /// 检查当前是否使用 PQC 签名
 ///
 /// **Requirements: 6.1, 6.3**
 ///
 /// - Returns: true 如果当前使用 PQC 签名 provider
    public func isPQCSignatureActive() async -> Bool {
        guard let ctx = context,
              let suite = await ctx.negotiatedSuite,
              suite.isPQC else {
            return false
        }

 // 检查是否有可用的 PQC 签名 provider
        if let pqcProvider = signatureProvider,
           Self.isPQCSignatureTier(pqcProvider.tier) {
            return true
        }

        return Self.isPQCSignatureTier(cryptoProvider.tier)
    }

    private nonisolated static func isPQCSignatureTier(_ tier: CryptoTier) -> Bool {
        switch tier {
        case .qperiaptPQC, .nativePQC, .liboqsPQC:
            return true
        case .classic:
            return false
        }
    }

    private func enforceIdentityPinning(deviceId: String, identityKeys: IdentityPublicKeys) async throws {
        let exactAuthorities: [TrustedProtocolIdentityRawKey]
        if let exactProvider = trustProvider as? any ExactProtocolIdentityHandshakeTrustProvider {
            exactAuthorities = await exactProvider.trustedProtocolIdentityRawKeys(for: deviceId)
        } else {
            exactAuthorities = []
        }
        let trustedFingerprints = Set(await trustProvider.trustedFingerprintSet(for: deviceId)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        try HandshakeIdentityPinningPolicy.validate(
            identityKeys: identityKeys,
            exactAuthorities: exactAuthorities,
            trustedFingerprints: trustedFingerprints,
            requiresPinnedIdentity: await trustProvider.requiresPinnedProtocolIdentity(for: deviceId)
        )
    }

    private func resolveIdentity() async throws -> ResolvedHandshakeIdentity {
        if let cachedResolvedIdentity {
            return cachedResolvedIdentity
        }

        let resolvedIdentity = try await identityProvider.resolveIdentity()

        if let expectedAlgorithm = sigAAlgorithm,
           let actualAlgorithm = resolvedIdentity.sigAAlgorithm,
           actualAlgorithm != expectedAlgorithm {
            throw HandshakeError.providerAlgorithmMismatch(
                provider: String(describing: type(of: identityProvider)),
                algorithm: expectedAlgorithm.rawValue
            )
        }

        if let expectedProtocolAlgorithm = sigAAlgorithm.flatMap(ProtocolSigningAlgorithm.init(from:)),
           let keyHandle = resolvedIdentity.identityKeyHandle {
            try Self.validateKeyHandleCompatibility(
                keyHandle: keyHandle,
                algorithm: expectedProtocolAlgorithm
            )
        }

        cachedResolvedIdentity = resolvedIdentity
        return resolvedIdentity
    }

    private func handleHandshakeError(
        _ error: Error,
        context: HandshakeContext? = nil,
        rawHandshakeData: Data? = nil,
        messageKind: HandshakeWireMessageKind? = nil,
        expectedResponderOperation: UUID? = nil
    ) async {
        if let expectedResponderOperation,
           responderOperationToken != expectedResponderOperation { return }
        let negotiatedSuite = await context?.negotiatedSuite
        if let expectedResponderOperation,
           responderOperationToken != expectedResponderOperation { return }
        if let ctx = context {
            await ctx.zeroize()
            if let expectedResponderOperation,
               responderOperationToken != expectedResponderOperation { return }
            self.context = nil
        }

        if let handshakeError = error as? HandshakeError {
            switch handshakeError {
            case .failed(let reason):
                if case .suiteNotSupported = reason,
                   let rawHandshakeData,
                   let messageKind {
                    await emitUnknownSuiteRejectedIfPresent(in: rawHandshakeData, messageKind: messageKind)
                }
                await transitionToFailed(reason, negotiatedSuite: negotiatedSuite)
            default:
                await transitionToFailed(.cryptoError(handshakeError.localizedDescription), negotiatedSuite: negotiatedSuite)
            }
            return
        }

        await transitionToFailed(.cryptoError(error.localizedDescription), negotiatedSuite: negotiatedSuite)
    }

    private func emitUnknownSuiteRejectedIfPresent(
        in rawHandshakeData: Data,
        messageKind: HandshakeWireMessageKind
    ) async {
        guard let unknown = firstUnknownSuite(in: rawHandshakeData, messageKind: messageKind) else {
            return
        }
        let wireHex = String(format: "0x%04X", unknown.wireId)
        await SecurityEventEmitter.shared.emit(SecurityEvent(
            type: .handshakeFailed,
            severity: .warning,
            message: "suite_rejected_unknown",
            context: [
                "reason": "suite_rejected_unknown",
                "wireId": wireHex,
                "stage": unknown.stage,
                "fallbackEligible": "0",
                "peer": SkyBridgeDiagnosticRedaction.stableIdentifierLabel(currentPeer?.deviceId)
            ]
        ))
    }

    private nonisolated func firstUnknownSuite(
        in rawHandshakeData: Data,
        messageKind: HandshakeWireMessageKind
    ) -> (wireId: UInt16, stage: String)? {
        let data = HandshakePadding.unwrapIfNeeded(rawHandshakeData, label: "unknown-suite-audit")
        switch messageKind {
        case .messageA:
            guard data.count >= 5, data.first == HandshakeConstants.protocolVersion else {
                return nil
            }
            var offset = 1
            guard let supportedCount = Self.readUInt16LE(from: data, offset: &offset),
                  supportedCount > 0,
                  supportedCount <= HandshakeConstants.maxSupportedSuites else {
                return nil
            }
            for _ in 0..<Int(supportedCount) {
                guard let suiteId = Self.readUInt16LE(from: data, offset: &offset) else {
                    return nil
                }
                if !CryptoSuite(wireId: suiteId).isKnown {
                    return (suiteId, "decode.messageA.supportedSuites")
                }
            }
            guard let keyShareCount = Self.readUInt16LE(from: data, offset: &offset),
                  keyShareCount <= HandshakeConstants.maxKeyShareCount,
                  keyShareCount <= supportedCount else {
                return nil
            }
            for _ in 0..<Int(keyShareCount) {
                guard let suiteId = Self.readUInt16LE(from: data, offset: &offset),
                      let shareLen = Self.readUInt16LE(from: data, offset: &offset) else {
                    return nil
                }
                if !CryptoSuite(wireId: suiteId).isKnown {
                    return (suiteId, "decode.messageA.keyShares")
                }
                guard offset + Int(shareLen) <= data.count else {
                    return nil
                }
                offset += Int(shareLen)
            }
            return nil
        case .messageB:
            guard data.count >= 3, data.first == HandshakeConstants.protocolVersion else {
                return nil
            }
            var offset = 1
            guard let suiteId = Self.readUInt16LE(from: data, offset: &offset) else {
                return nil
            }
            guard !CryptoSuite(wireId: suiteId).isKnown else {
                return nil
            }
            return (suiteId, "decode.messageB.selectedSuite")
        }
    }

    private nonisolated static func readUInt16LE(from data: Data, offset: inout Int) -> UInt16? {
        guard offset + 2 <= data.count else {
            return nil
        }
        let value = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        offset += 2
        return value
    }

    private func resolveOutboundSOAMetadata(for _: PeerIdentifier) throws -> HandshakeSOAMetadata? {
        if let soaMetadata {
            return soaMetadata
        }
        guard let localSOAPeerId,
              localSOAPeerId.count == HandshakeSOAExtension.initiatorPeerIdLength,
              let expectedRemoteSOAPeerId,
              expectedRemoteSOAPeerId.count == HandshakeSOAExtension.targetPeerIdLength else {
            return nil
        }
        let attemptId = Self.randomAttemptId()
        return try HandshakeSOAMetadata(
            initiatorPeerId: localSOAPeerId,
            targetPeerId: expectedRemoteSOAPeerId,
            attemptId: attemptId
        )
    }

    private func handleSupersededByConcurrentAttempt(
        winnerPeerId: Data,
        winnerAttemptId: Data
    ) async {
        guard case .idle = state else {
            responderOperationToken = nil
            finishedCommitToken = nil
            localFinishedDelivery = nil
            let contextToInvalidate = context
            context = nil
            pendingFinished = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            clearAuthenticatedRemoteAuthority()
            let reason = PeerSessionArbiter.supersededFailureReason(
                winnerPeerId: winnerPeerId,
                winnerAttemptId: winnerAttemptId
            )
            state = .failed(reason: reason)
            if let contextToInvalidate {
                await contextToInvalidate.zeroize()
            }
            await releasePendingArbiterAttempt()
            if let lease = establishedArbiterLease {
                establishedArbiterLease = nil
                _ = await sessionArbiter.clearEstablished(lease)
            }
            finishOnce(with: .failure(HandshakeError.failed(reason)))
            return
        }
    }

    private nonisolated static func randomAttemptId() -> Data {
        var bytes = [UInt8](repeating: 0, count: HandshakeSOAExtension.attemptIdLength)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: UInt8.min...UInt8.max)
            }
        }
        return Data(bytes)
    }

    private nonisolated func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
