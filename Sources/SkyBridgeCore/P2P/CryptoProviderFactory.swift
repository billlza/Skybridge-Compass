//
// CryptoProviderFactory.swift
// SkyBridgeCore
//
// Tech Debt Cleanup - PQC Provider Architecture Refactoring
// Requirements: 1.1, 1.2, 1.3, 1.4
//
// Provider 工厂 - 单一事实来源
// 负责能力探测和 Provider 选择
//

import Foundation
import SkyBridgeProtocolCore

#if HAS_APPLE_PQC_SDK
@available(macOS 14.0, iOS 17.0, *)
private enum ApplePQCAvailabilityCache {
    // Apple PQC self-tests generate real PQC key material. They are capability probes,
    // not per-request checks, so keep them off handshake/control-channel hot paths.
    static let applePQC: Bool = {
        if #available(iOS 26.0, macOS 26.0, *) {
            return ApplePQCCryptoProvider.selfTest()
        }
        return false
    }()

    static let xwing: Bool = {
        if #available(iOS 26.0, macOS 26.0, *) {
            return AppleXWingCryptoProvider.selfTest()
        }
        return false
    }()
}
#endif

// MARK: - CryptoProviderFactory

/// Provider 工厂 - 单一事实来源
/// 负责能力探测和 Provider 选择
public enum CryptoProviderFactory {

    /// Captures existing, admitted runtime instances for this attempt. No key
    /// absence, network failure, or global preference is a capability oracle.
    @available(macOS 14.0, iOS 17.0, *)
    public static func captureLANInventory(identityAlgorithm: ProtocolSigningAlgorithm,
                                           policy: PQCModePolicySnapshot) throws -> LANPQCProviderInventory {
        let capability = detectCapability()
        var providers: [UInt16: any CryptoProvider] = [:]
        var profile: String?
        if identityAlgorithm == .mlDSA65, let session = QPeriaptPlatformPolicy.currentRuntimeSession() {
            providers[0x0012] = QPeriaptCryptoProvider(session: session)
            profile = session.authProfile
        }
        #if HAS_APPLE_PQC_SDK
        if #available(iOS 26.0, macOS 26.0, *) {
            if isAppleXWingAvailable() { providers[0x0001] = AppleXWingCryptoProvider() }
            if capability.hasApplePQC { providers[0x0101] = ApplePQCCryptoProvider() }
        }
        #endif
        if providers[0x0101] == nil, capability.hasLiboqs { providers[0x0101] = OQSPQCProvider() }
        let permitted = policy.selection.locallyReadySuites(Array(providers.keys))
        providers = providers.filter { permitted.contains($0.key) }
        if providers[0x0012] == nil { profile = nil }
        try SignedKEMRefreshNegotiation.validateCapabilities(suites: permitted,
            platform: QPeriaptPlatformPolicy.localPlatformName(), osVersion: QPeriaptPlatformPolicy.localOSVersionString(), profile: profile,
            allowEmpty: true, requireSorted: false)
        try PQCModePolicyStore.standard.withCurrent(policy) {}
        return LANPQCProviderInventory(policy: policy, providers: providers, qProfile: profile)
    }


    @available(macOS 14.0, iOS 17.0, *)
    public static func captureWebRTCInventory(identityAlgorithm: ProtocolSigningAlgorithm) throws -> LANPQCProviderInventory {
        try captureLANInventory(identityAlgorithm: identityAlgorithm, policy: PQCModePolicyStore.standard.snapshot())
    }

    @available(macOS 14.0, iOS 17.0, *)
    public static func captureLANHandshakePlan(candidates: [String], pinnedFingerprints: Set<String>) async throws -> LANPQCHandshakePlan {
        let policy = try PQCModePolicyStore.standard.snapshot()
        let inventory = try captureLANInventory(identityAlgorithm: try await SettingsManager.shared.committedProtocolIdentityConfiguration().algorithm, policy: policy)
        if policy.selection.strictlyMatchSelectedMode {
            return try inventory.selecting([policy.selection.preference.rawValue])
        }
        guard let evidence = await PeerKEMBootstrapStore.shared.signedRefreshEvidence(forCandidates: candidates),
              let fingerprint = evidence.protocolIdentityFingerprint, pinnedFingerprints.contains(fingerprint),
              let provenance = evidence.negotiation else { throw PQCModeSelectionError.negotiatedEvidenceRequired }
        let selected = try provenance.select(mode: policy.selection, locallyReadySuites: inventory.suiteWireIds,
            localQProfile: inventory.qProfile)
        guard evidence.suiteWireIds.contains(selected) else { throw PQCModeSelectionError.negotiatedEvidenceRequired }
        return try inventory.selecting([selected])
    }

    // Apple provider path boundary:
    // 1) Apple provider path does not redefine the protocol contract.
    // 2) Apple provider path does not alter the primary evidence base of the paper.
    // 3) Apple provider path is evaluated only as an implementation capability mapping
    //    under the existing negotiation and policy semantics.

 // MARK: - SelectionPolicy

 /// Provider 选择策略
    public enum SelectionPolicy: String, Sendable {
 /// 优先 PQC（默认）
        case preferPQC = "preferPQC"

 /// 强制 PQC（不可用则失败）
        case requirePQC = "requirePQC"

 /// 仅经典算法
        case classicOnly = "classicOnly"
    }

    private enum NativeSuitePreference: String {
        case mlkem
        case xwing
    }

 // MARK: - Capability

 /// 能力探测结果
    public struct Capability: Sendable {
 /// macOS 26+ CryptoKit PQC 是否可用
        public let hasApplePQC: Bool

 /// liboqs 是否可用
        public let hasLiboqs: Bool

 /// 操作系统版本
        public let osVersion: String

        public init(hasApplePQC: Bool, hasLiboqs: Bool, osVersion: String) {
            self.hasApplePQC = hasApplePQC
            self.hasLiboqs = hasLiboqs
            self.osVersion = osVersion
        }
    }

 // MARK: - Public API

 /// 创建 Provider
 /// - Parameters:
 /// - policy: 选择策略
 /// - Returns: 选中的 Provider
 ///
 /// 注意：使用 `any CryptoEnvironment` 和 `any CryptoProvider` 以支持协议类型
    public static func make(
        policy: SelectionPolicy = .preferPQC
    ) -> any CryptoProvider {
        makeProvider(policy: policy, environment: SystemCryptoEnvironment.system)
    }

#if DEBUG || SKYBRIDGE_TESTING
    public static func make(policy: SelectionPolicy = .preferPQC, environment: any CryptoEnvironment) -> any CryptoProvider {
        makeProvider(policy: policy, environment: environment)
    }
#endif

    private static func makeProvider(
        policy: SelectionPolicy,
        environment: any CryptoEnvironment
    ) -> any CryptoProvider {
        let capability = capability(environment: environment)
        let provider = selectProvider(capability: capability, policy: policy)

 // 发射选择事件（可观测性）
        emitProviderSelectedEvent(
            provider: provider,
            capability: capability,
            policy: policy
        )

        return provider
    }

 /// 仅探测能力（不创建 Provider）
    public static func detectCapability() -> Capability {
        capability(environment: SystemCryptoEnvironment.system)
    }

#if DEBUG || SKYBRIDGE_TESTING
    public static func detectCapability(environment: any CryptoEnvironment) -> Capability {
        capability(environment: environment)
    }
#endif

    private static func capability(environment: any CryptoEnvironment) -> Capability {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

        var hasApplePQC = false
        if #available(iOS 26.0, macOS 26.0, *) {
            hasApplePQC = environment.checkApplePQCAvailable()
        }

        let hasLiboqs = environment.checkLiboqsAvailable()

        return Capability(
            hasApplePQC: hasApplePQC,
            hasLiboqs: hasLiboqs,
            osVersion: osVersion
        )
    }

 // MARK: - Private Methods

 /// 选择 Provider
 ///
 /// **关键**：ApplePQCProvider 引用必须用 #if HAS_APPLE_PQC_SDK 包裹
 /// 否则旧 SDK 编译时符号不存在会直接失败
    private static func selectProvider(
        capability: Capability,
        policy: SelectionPolicy
    ) -> any CryptoProvider {
        switch policy {
        case .preferPQC:
            #if HAS_APPLE_PQC_SDK
            if capability.hasApplePQC {
                return makeAppleNativeProvider()
            }
            #endif
            if capability.hasLiboqs {
                return OQSPQCProvider()
            }
            return ClassicProvider()

        case .requirePQC:
            #if HAS_APPLE_PQC_SDK
            if capability.hasApplePQC {
                // Strict-PQC means "stay within the PQC group without classic fallback".
                // When the user explicitly prefers X-Wing and the runtime supports it, honor that choice.
                return makeAppleNativeProvider()
            }
            #endif
            if capability.hasLiboqs {
                return OQSPQCProvider()
            }
 // 返回一个会抛错的 Provider
            return UnavailablePQCProvider()

        case .classicOnly:
            return ClassicProvider()
        }
    }

    static func isAppleXWingAvailable() -> Bool {
        #if HAS_APPLE_PQC_SDK
        return ApplePQCAvailabilityCache.xwing
        #else
        return false
        #endif
    }

    private static func nativeSuitePreference() -> NativeSuitePreference {
        if let raw = ProcessInfo.processInfo.environment["SB_PQC_PREFERRED_SUITE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           raw == "xwing" || raw == "hybrid" {
            return .xwing
        }

        if UserDefaults.standard.bool(forKey: SettingsStorageKeys.preferXWingHybrid) {
            return .xwing
        }

        return .mlkem
    }

    private static func makeAppleNativeProvider() -> any CryptoProvider {
        #if HAS_APPLE_PQC_SDK
        if #available(iOS 26.0, macOS 26.0, *) {
            if nativeSuitePreference() == .xwing, isAppleXWingAvailable() {
                return AppleXWingCryptoProvider()
            }
            return ApplePQCCryptoProvider()
        }
        #endif
        return UnavailablePQCProvider()
    }

    public static func makeInboundPQCResponderProvider(
        policy: SelectionPolicy,
        peerSupportedSuites: [CryptoSuite]
    ) -> any CryptoProvider {
        if let requestedQProvider = makeRequestedQHandshakeProvider(policy: policy) {
            return requestedQProvider
        }
        return makeInboundPQCResponderProvider(
            policy: policy,
            peerSupportedSuites: peerSupportedSuites,
            using: SystemCryptoEnvironment.system
        )
    }

#if DEBUG || SKYBRIDGE_TESTING
    public static func makeInboundPQCResponderProvider(policy: SelectionPolicy, peerSupportedSuites: [CryptoSuite], environment: any CryptoEnvironment) -> any CryptoProvider {
        makeInboundPQCResponderProvider(
            policy: policy,
            peerSupportedSuites: peerSupportedSuites,
            using: environment
        )
    }
#endif

    private static func makeInboundPQCResponderProvider(
        policy: SelectionPolicy,
        peerSupportedSuites: [CryptoSuite],
        using environment: any CryptoEnvironment
    ) -> any CryptoProvider {
        let baseProvider = makeProvider(policy: policy, environment: environment)

        #if HAS_APPLE_PQC_SDK
        if #available(iOS 26.0, macOS 26.0, *), baseProvider.tier == .nativePQC {
            let peerSupportsXWing = peerSupportedSuites.contains {
                $0.providerCompatibilitySuite.wireId == CryptoSuite.xwingMLDSA.providerCompatibilitySuite.wireId
            }
            let peerSupportsMLKEM = peerSupportedSuites.contains {
                $0.providerCompatibilitySuite.wireId == CryptoSuite.mlkem768MLDSA65.providerCompatibilitySuite.wireId
            }

            switch (peerSupportsXWing, peerSupportsMLKEM) {
            case (true, false):
                guard isAppleXWingAvailable() else {
                    return UnavailablePQCProvider()
                }
                return AppleXWingCryptoProvider()
            case (false, true):
                return ApplePQCCryptoProvider()
            default:
                return baseProvider
            }
        }
        #endif

        return baseProvider
    }

    /// Outbound (offerer/initiator) analogue of `makeInboundPQCResponderProvider`.
    ///
    /// The initial WebRTC offerer used to elect its provider purely from local capability via
    /// `make(policy:)`. When the local default is `AppleXWingCryptoProvider` (X-Wing-only) and the
    /// peer is an ML-KEM-768-only responder (liboqs / Android / Windows / Linux / older iOS), the
    /// X-Wing-only provider cannot encapsulate the only mutually-supported family → suiteNegotiation
    /// failure even though both sides share ML-KEM-768. This mirrors the inbound responder's
    /// peer-aware selection so the outbound active provider can encapsulate the shared suites.
    ///
    /// Selection is a LATERAL choice among `.nativePQC` providers (ApplePQC <-> AppleXWing), never a
    /// downgrade: when the peer advertises BOTH X-Wing and ML-KEM (two OS27 native devices) it falls
    /// through to the base provider so the local X-Wing preference is honored and the pair still
    /// negotiates X-Wing. `peerAdvertisedSuites` MUST come from the authority-bound/signed trust store.
    public static func makeOutboundPQCInitiatorProvider(
        policy: SelectionPolicy,
        peerAdvertisedSuites: [CryptoSuite]
    ) -> any CryptoProvider {
        if let requestedQProvider = makeRequestedQHandshakeProvider(policy: policy) {
            return requestedQProvider
        }
        return makeOutboundPQCInitiatorProvider(
            policy: policy,
            peerAdvertisedSuites: peerAdvertisedSuites,
            using: SystemCryptoEnvironment.system
        )
    }

#if DEBUG || SKYBRIDGE_TESTING
    public static func makeOutboundPQCInitiatorProvider(policy: SelectionPolicy, peerAdvertisedSuites: [CryptoSuite], environment: any CryptoEnvironment) -> any CryptoProvider {
        makeOutboundPQCInitiatorProvider(
            policy: policy,
            peerAdvertisedSuites: peerAdvertisedSuites,
            using: environment
        )
    }
#endif

    private static func makeOutboundPQCInitiatorProvider(
        policy: SelectionPolicy,
        peerAdvertisedSuites: [CryptoSuite],
        using environment: any CryptoEnvironment
    ) -> any CryptoProvider {
        let baseProvider = makeProvider(policy: policy, environment: environment)

        #if HAS_APPLE_PQC_SDK
        if #available(iOS 26.0, macOS 26.0, *), baseProvider.tier == .nativePQC {
            let peerSupportsXWing = peerAdvertisedSuites.contains {
                $0.providerCompatibilitySuite.wireId == CryptoSuite.xwingMLDSA.providerCompatibilitySuite.wireId
            }
            let peerSupportsMLKEM = peerAdvertisedSuites.contains {
                $0.providerCompatibilitySuite.wireId == CryptoSuite.mlkem768MLDSA65.providerCompatibilitySuite.wireId
            }

            switch (peerSupportsXWing, peerSupportsMLKEM) {
            case (true, false):
                guard isAppleXWingAvailable() else {
                    return UnavailablePQCProvider()
                }
                return AppleXWingCryptoProvider()
            case (false, true):
                return ApplePQCCryptoProvider()
            default:
                return baseProvider
            }
        }
        #endif

        return baseProvider
    }

    public static func handshakeOfferedPQCSuites(using provider: any CryptoProvider) -> [CryptoSuite] {
        provider.supportedSuites.filter { $0.isPQCGroup && $0.isNegotiable }
    }

    /// Freeze the admitted Q session before native-suite preference can select a different family.
    /// An explicit Q request with no admitted runtime yields the existing failure-only provider;
    /// it cannot become X-Wing, ML-KEM, or a classical handshake. Peer agreement is still checked
    /// against this single-suite provider by the authenticated handshake.
    private static func makeRequestedQHandshakeProvider(policy: SelectionPolicy) -> (any CryptoProvider)? {
        guard policy != .classicOnly, QPeriaptPlatformPolicy.isRequested() else { return nil }
        let provider: any CryptoProvider
        if let admittedProvider = QPeriaptPlatformPolicy.makeCryptoProvider() {
            provider = admittedProvider
        } else {
            provider = UnavailablePQCProvider()
        }
        emitProviderSelectedEvent(
            provider: provider,
            capability: capability(environment: SystemCryptoEnvironment.system),
            policy: .requirePQC
        )
        return provider
    }

 /// 发射 Provider 选择事件
    private static func emitProviderSelectedEvent(
        provider: any CryptoProvider,
        capability: Capability,
        policy: SelectionPolicy
    ) {
        let compiledWithApplePQCSDK: Bool = {
            #if HAS_APPLE_PQC_SDK
            return true
            #else
            return false
            #endif
        }()

 // 使用 provider.tier 而非字符串判断
        let selectedTier = provider.tier
        let fallbackFromPreferred: Bool

        switch selectedTier {
        case .qperiaptPQC:
            fallbackFromPreferred = false
        case .nativePQC:
            fallbackFromPreferred = false
        case .liboqsPQC:
 // liboqs 也是 fallback（从 native PQC 角度）
            fallbackFromPreferred = policy == .preferPQC && !capability.hasApplePQC
        case .classic:
            fallbackFromPreferred = policy == .preferPQC
        }

 // 确定 severity
        let strictPQCUnavailable = policy == .requirePQC && provider.providerName == "Unavailable"
        let severity: SecurityEventSeverity = strictPQCUnavailable ? .high : (fallbackFromPreferred ? .warning : .info)
        let providerStatus = strictPQCUnavailable ? "pqc_unavailable" : "selected"
        let fallbackAllowed = fallbackFromPreferred && policy == .preferPQC

 // 创建事件
        let event = SecurityEvent(
            type: .cryptoProviderSelected,
            severity: severity,
            message: "Crypto provider selected: \(provider.providerName)",
            context: [
                "selectedTier": selectedTier.rawValue,
                "fallbackFromPreferred": String(fallbackFromPreferred),
                "fallbackAllowed": String(fallbackAllowed),
                "providerName": provider.providerName,
                "providerStatus": providerStatus,
                "suite": provider.activeSuite.rawValue,
                "strictPQCUnavailable": String(strictPQCUnavailable),
                "osVersion": capability.osVersion,
                "compiledWithApplePQCSDK": String(compiledWithApplePQCSDK),
                "hasApplePQC": String(capability.hasApplePQC),
                "hasLiboqs": String(capability.hasLiboqs),
                "policy": policy.rawValue
            ]
        )

        SecurityEventEmitter.emitDetached(event)
    }
}

// MARK: - UnavailablePQCProvider

/// 不可用的 PQC Provider（用于 requirePQC 策略下 PQC 不可用时）
internal struct UnavailablePQCProvider: CryptoProvider, Sendable {
    let providerName = "Unavailable"
    let tier: CryptoTier = .classic
    let activeSuite: CryptoSuite = .unknown(0xFFFF)
    let supportedSuites: [CryptoSuite] = []

    func supportsSuite(_ suite: CryptoSuite) -> Bool {
        false
    }

    func hpkeSeal(plaintext: Data, recipientPublicKey: Data, info: Data) async throws -> HPKESealedBox {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }

    func hpkeOpen(sealedBox: HPKESealedBox, privateKey: Data, info: Data) async throws -> Data {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }

    func hpkeOpen(sealedBox: HPKESealedBox, privateKey: SecureBytes, info: Data) async throws -> Data {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }

    func sign(data: Data, using keyHandle: SigningKeyHandle) async throws -> Data {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }

    func verify(data: Data, signature: Data, publicKey: Data) async throws -> Bool {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }

    func generateKeyPair(for usage: KeyUsage) async throws -> KeyPair {
        throw CryptoProviderError.providerNotAvailable(.cryptoKitPQC)
    }
}

// MARK: - Provider Type Aliases

/// Classic Provider - 使用 Providers/ClassicProvider.swift 中的实现
@available(macOS 14.0, iOS 17.0, *)
internal typealias ClassicProvider = ClassicCryptoProvider

/// OQS PQC Provider - 使用 Providers/OQSPQCProvider.swift 中的实现
@available(macOS 14.0, iOS 17.0, *)
internal typealias OQSPQCProvider = OQSPQCCryptoProvider

// 注意：ApplePQCCryptoProvider 直接使用，不创建 typealias
// 因为 QuantumSecure/PQCProvider.swift 中已有同名的 ApplePQCProvider actor


// MARK: - CryptoEnvironment Protocol

/// 运行环境抽象（用于测试注入）
public protocol CryptoEnvironment: Sendable {
 /// 检查 Apple PQC 是否可用
    func checkApplePQCAvailable() -> Bool

 /// 检查 liboqs 是否可用
    func checkLiboqsAvailable() -> Bool
}

// MARK: - SystemCryptoEnvironment

/// 系统环境
public struct SystemCryptoEnvironment: CryptoEnvironment, Sendable {
    public static let system = SystemCryptoEnvironment()

    private init() {}

 /// 检查 Apple PQC 是否可用
 ///
 /// **关键设计决策**：
 /// - 仅当 HAS_APPLE_PQC_SDK 编译标志存在时才返回 true
 /// - 这防止在 ApplePQCProvider 未实现时错误选择它
 /// - 执行 self-test 验证 API 实际可用性
 /// Requirements: 4.3
    public func checkApplePQCAvailable() -> Bool {
        #if HAS_APPLE_PQC_SDK
        return ApplePQCAvailabilityCache.applePQC
        #else
        return false
        #endif
    }

    public func checkLiboqsAvailable() -> Bool {
        #if canImport(OQSRAII)
        return true
        #else
        return false
        #endif
    }
}

// MARK: - Testing Support

#if DEBUG || SKYBRIDGE_TESTING
/// 测试用环境（可注入能力）
public struct MockCryptoEnvironment: CryptoEnvironment, Sendable {
    public let hasApplePQC: Bool
    public let hasLiboqs: Bool

    public init(hasApplePQC: Bool = false, hasLiboqs: Bool = false) {
        self.hasApplePQC = hasApplePQC
        self.hasLiboqs = hasLiboqs
    }

    public func checkApplePQCAvailable() -> Bool {
        hasApplePQC
    }

    public func checkLiboqsAvailable() -> Bool {
        hasLiboqs
    }
}
#endif

/// A local provider owner, not peer trust. The caller supplies an authenticated
/// SKR intersection (initiator) or verifies MessageA before responder commit.
@available(macOS 14.0, iOS 17.0, *)
public struct LANPQCProviderInventory: Sendable {
    public let policy: PQCModePolicySnapshot
    fileprivate let providers: [UInt16: any CryptoProvider]
    public let qProfile: String?
    public var suiteWireIds: [UInt16] {
        SignedKEMRefreshNegotiation.preferenceOrder.filter { providers[$0] != nil }
    }
    public func provider(for selected: UInt16) throws -> any CryptoProvider {
        try PQCModePolicyStore.standard.withCurrent(policy) {
            guard let provider = providers[selected],
                  provider.supportedSuites.contains(where: { $0.wireId == selected }) else {
                throw PQCModeSelectionError.unavailableRuntime
            }
            return provider
        }
    }
    public func selecting(_ authenticatedIntersection: [UInt16]) throws -> LANPQCHandshakePlan {
        let selected = try policy.selection.select(fromVerifiedIntersection:
            authenticatedIntersection.filter { providers[$0] != nil })
        return LANPQCHandshakePlan(inventory: self, suiteWireId: selected, provider: try provider(for: selected))
    }
}

@available(macOS 14.0, iOS 17.0, *)
public struct LANPQCHandshakePlan: Sendable {
    public let inventory: LANPQCProviderInventory
    public let suiteWireId: UInt16
    public let provider: any CryptoProvider
    public func withCurrent<T>(_ publish: () throws -> T) throws -> T {
        try PQCModePolicyStore.standard.withCurrent(inventory.policy, publish)
    }
}
