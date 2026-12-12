import Foundation
import OSLog
import SkyBridgeProtocolCore

/// Pairing / trust approval service for bootstrap KEM identity exchange.
///
/// When a peer requests pairing/trust (via `AppMessage.pairingIdentityExchange`), macOS SHOULD prompt the user
/// with device details and allow: Always Allow / Allow Once / Reject.
///
/// This service is UI-facing (ObservableObject) and provides an async decision API for the networking layer.
@available(macOS 14.0, *)
@MainActor
public final class PairingTrustApprovalService: ObservableObject {
    public static let shared = PairingTrustApprovalService()
    
    public enum Decision: String, Sendable {
        case alwaysAllow
        case allowOnce
        case reject
    }
    
    public enum WebRTCApprovalMode: Sendable, Equatable { case numberComparison, sessionOnly }

    public struct Request: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let webRTCMode: WebRTCApprovalMode?
        public let peerEndpoint: String
        public let declaredDeviceId: String
        public let policyBindingKey: String?
        public let displayName: String
        public let model: String?
        public let platform: String?
        public let osVersion: String?
        public let protocolIdentityAlgorithm: String?
        public let protocolIdentityFingerprint: String?
        public let protocolIdentityTransactionId: UUID?
        public let protocolIdentityRequestHashHex: String?
        public let protocolIdentityCandidateHashHex: String?
        public let protocolIdentitySASTranscriptHashHex: String?
        public let kemKeyCount: Int
        public let receivedAt: Date
        
        public init(
            id: UUID = UUID(),
            webRTCMode: WebRTCApprovalMode? = nil,
            peerEndpoint: String,
            declaredDeviceId: String,
            policyBindingKey: String? = nil,
            displayName: String,
            model: String? = nil,
            platform: String? = nil,
            osVersion: String? = nil,
            protocolIdentityAlgorithm: String? = nil,
            protocolIdentityFingerprint: String? = nil,
            protocolIdentityTransactionId: UUID? = nil,
            protocolIdentityRequestHashHex: String? = nil,
            protocolIdentityCandidateHashHex: String? = nil,
            protocolIdentitySASTranscriptHashHex: String? = nil,
            kemKeyCount: Int,
            receivedAt: Date = Date()
        ) {
            self.id = id
            self.webRTCMode = webRTCMode
            self.peerEndpoint = peerEndpoint
            self.declaredDeviceId = declaredDeviceId
            self.policyBindingKey = policyBindingKey
            self.displayName = displayName
            self.model = model
            self.platform = platform
            self.osVersion = osVersion
            self.protocolIdentityAlgorithm = protocolIdentityAlgorithm
            self.protocolIdentityFingerprint = protocolIdentityFingerprint
            self.protocolIdentityTransactionId = protocolIdentityTransactionId
            self.protocolIdentityRequestHashHex = protocolIdentityRequestHashHex
            self.protocolIdentityCandidateHashHex = protocolIdentityCandidateHashHex
            self.protocolIdentitySASTranscriptHashHex = protocolIdentitySASTranscriptHashHex
            self.kemKeyCount = kemKeyCount
            self.receivedAt = receivedAt
        }
    }
    
    /// Current pending request (drives UI sheet).
    @Published public private(set) var pendingRequest: Request?

    /// Decision selected for the current pending request (set after user action).
    @Published public private(set) var pendingDecision: Decision?

    /// True after an explicit decision has committed and while its pin/policy writes finish.
    /// Dismissal cannot rewrite an accepted decision during this interval.
    @Published public private(set) var isPendingResolutionInFlight = false

    /// User-visible detail for a safe degradation such as an Always Allow policy
    /// that could not be persisted and was therefore applied to this session only.
    @Published public private(set) var pendingResolutionNotice: String?

    /// 6-digit SAS verification code derived from the current session's transcript hash.
    @Published public private(set) var pendingVerificationCode: String?

    /// Negotiated suite for which `pendingVerificationCode` was derived.
    @Published public private(set) var pendingVerificationSuite: String?

    /// Last time the verification fields were updated (best-effort).
    @Published public private(set) var pendingVerificationUpdatedAt: Date?

    /// A saved approval can display a code without creating an approval waiter.
    /// Only that exact caller may retire this informational presentation.
    private var informationalRequesterDisplayOwner: UUID?
    private var responderDisplay: (request: Request, lifetime: Task<Void, Never>)?
    
    nonisolated private static let defaultPolicyStore = CodablePersistenceStore<[String: String]>(
        location: .protectedApplicationSupport(
            path: "PairingTrust/policy.json",
            legacyUserDefaultsKey: "com.skybridge.pairingTrust.policy.v1"
        )
    )
    private let policyStore: CodablePersistenceStore<[String: String]>
    private let logger = Logger(subsystem: "com.skybridge.compass", category: "PairingTrustApproval")
    private nonisolated static var protocolIdentityLogRedaction: String { "<redacted>" }
    
    /// deviceId -> decisionRawValue (persists "alwaysAllow" and "reject"; allowOnce is not persisted)
    private var policyByDeviceId: [String: String] = [:]
    private let policyLoadTask: Task<[String: String]?, Error>
    private var policyWriteTail: (id: UUID, task: Task<Bool, Never>)?
    private var pendingPolicyWrites = 0
    private var policyLoaded = false
    private var policyLoadFailed = false
    
    private struct DecisionWaiter {
        let continuation: CheckedContinuation<Decision, Never>
        let timeoutTask: Task<Void, Never>?
    }
    private static let maximumCoalescedWaiters = 8
    private static let maximumPolicyEntries = 1_024
    private static let maximumRequesterDeviceIds = 16
    private static let maximumDeviceIdLength = 256
    private let decisionTimeout: Duration = .seconds(180)
    private var waitersByRequestId: [UUID: [UUID: DecisionWaiter]] = [:]
    private var liveDecisionOwner: (id: UUID, isCurrent: @MainActor @Sendable () -> Bool)?
    private var earlyDecisionByRequestId: [UUID: Decision] = [:]
    private var resolutionTasksByRequestId: [UUID: Task<Void, Never>] = [:]
    private var requestIDsWithoutActiveWaiters: Set<UUID> = []
    private struct ProtocolIdentityPinContext: Sendable {
        let deviceIds: [String]
        let algorithm: ProtocolSigningAlgorithm
        let fingerprint: String
        let publicKey: Data?
    }

    private var protocolIdentityPinContextByRequestId: [UUID: ProtocolIdentityPinContext] = [:]
    private struct ApprovedProtocolIdentityContext: Sendable {
        let request: Request
        let deviceIds: [String]
        let algorithm: ProtocolSigningAlgorithm
        let fingerprint: String
        let publicKey: Data?
        let decision: Decision
        let expiresAt: Date
    }

    private static let maximumApprovedProtocolIdentityContexts = 32
    private static let approvedProtocolIdentityContextTTL: TimeInterval = 300
    private var approvedProtocolIdentityContexts: [UUID: ApprovedProtocolIdentityContext] = [:]

    private enum RequesterPinFailure: Error {
        case cancelled
        case missingStableDeviceId
        case authorityRejected(AuthenticatedRemoteAuthorityRejection)
        case notPromoted
        case storeFailure

        var userNotice: String {
            switch self {
            case .cancelled:
                return "协议身份授权已取消，连接已拒绝。"
            case .missingStableDeviceId:
                return "对端缺少有效的稳定设备身份，连接已拒绝。"
            case .authorityRejected(.ambiguousDirectIdentity),
                 .authorityRejected(.conflictingIdentityClaims):
                return "现有信任记录的身份声明存在冲突，无法证明它们属于同一协议身份。已保留现有配对与身份 pin，连接已拒绝。"
            case .authorityRejected(.authorityBindingConflict):
                return "无法建立与现有授权一致的协议公钥绑定。已保留现有身份 pin，连接已拒绝。"
            case .authorityRejected(.invalidDeviceId),
                 .authorityRejected(.invalidFingerprint),
                 .authorityRejected(.invalidPublicKey),
                 .authorityRejected(.missingStableIdentity):
                return "对端协议身份材料无效或不完整，连接已拒绝。"
            case .notPromoted:
                return "协议身份授权未提交，连接已拒绝。"
            case .storeFailure:
                return "协议身份授权未提交；权威信任写入失败，连接已拒绝。"
            }
        }
    }
#if DEBUG || SKYBRIDGE_TESTING
    typealias ProtocolIdentityPinOperationForTesting = @MainActor @Sendable (
        _ deviceIds: [String],
        _ algorithm: ProtocolSigningAlgorithm,
        _ fingerprint: String
    ) async -> Bool

    private var protocolIdentityPinResultOverrideForTesting: Bool?
    private var protocolIdentityPinOperationForTesting: ProtocolIdentityPinOperationForTesting?
    private var protocolIdentityPinErrorForTesting: (any Error)?
    private var policySaveResultOverrideForTesting: Bool?

    /// Isolated UI tests must not initialize or mutate the user's policy store.
    init(policyForTesting: [String: Decision]) {
        policyStore = Self.defaultPolicyStore
        policySaveResultOverrideForTesting = true
        policyByDeviceId = policyForTesting.mapValues(\.rawValue)
        policyLoaded = true
        policyLoadTask = Task { nil }
    }

    func setProtocolIdentityPinResultOverrideForTesting(_ result: Bool?) {
        protocolIdentityPinResultOverrideForTesting = result
    }

    func setProtocolIdentityPinErrorForTesting(_ error: (any Error)?) {
        protocolIdentityPinErrorForTesting = error
    }

    func setProtocolIdentityPinOperationForTesting(
        _ operation: ProtocolIdentityPinOperationForTesting?
    ) {
        protocolIdentityPinOperationForTesting = operation
    }

    func setPolicySaveResultOverrideForTesting(_ result: Bool?) {
        policySaveResultOverrideForTesting = result
    }

    func pendingWaiterCountForTesting(requestID: UUID) -> Int {
        waitersByRequestId[requestID]?.count ?? 0
    }
#endif
    
    init(policyStore: CodablePersistenceStore<[String: String]> = defaultPolicyStore) {
        self.policyStore = policyStore
        policyLoadTask = Task.detached(priority: .utility) {
            try policyStore.loadOrThrow()
        }
        logger.info("🔐 PairingTrustApprovalService initialized")
    }

    public nonisolated static func policyBindingKey(
        declaredDeviceId: String,
        algorithmRawValue: String,
        protocolPublicKeyFingerprint: String
    ) -> String? {
        let normalizedDeviceId = declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAlgorithm = algorithmRawValue.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedFingerprint = protocolPublicKeyFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedDeviceId.isEmpty,
              !normalizedAlgorithm.isEmpty,
              !normalizedFingerprint.isEmpty else {
            return nil
        }
        return "\(normalizedDeviceId)|\(normalizedAlgorithm)|\(normalizedFingerprint)"
    }
    
    /// Read the already-loaded decision for this exact signing authority. Unknown or revoked peers cannot share iCloud data.
    func remembersWebRTCDevice(_ id: String, algorithm: String, fingerprint: String) -> Bool {
        guard policyLoaded, !policyLoadFailed,
              let binding = Self.policyBindingKey(declaredDeviceId: id, algorithmRawValue: algorithm,
                                                  protocolPublicKeyFingerprint: fingerprint),
              policyByDeviceId[id] != Decision.reject.rawValue,
              policyByDeviceId[binding] != Decision.reject.rawValue else { return false }
        let suffix = "|" + WebRTCPairingSASDecision.capability
        let expected = binding + suffix
        return policyByDeviceId[expected] == Decision.alwaysAllow.rawValue &&
            policyByDeviceId.keys.filter { $0.hasPrefix(id + "|") && $0.hasSuffix(suffix) }.allSatisfy { $0 == expected }
    }

    private func ensurePolicyLoaded() async -> Bool {
        if policyLoaded { return true }
        if policyLoadFailed { return false }
        do {
            let loadedPolicy = try await policyLoadTask.value ?? [:]
            guard loadedPolicy.count <= Self.maximumPolicyEntries,
                  loadedPolicy.keys.allSatisfy({ !$0.isEmpty && $0.count <= 768 }),
                  loadedPolicy.values.allSatisfy({
                      $0 == Decision.alwaysAllow.rawValue || $0 == Decision.reject.rawValue
                  }) else {
                policyLoadFailed = true
                logger.fault("Pairing trust policy failed structural validation; approvals are fail closed")
                return false
            }
            policyByDeviceId = loadedPolicy
            policyLoaded = true
            return true
        } catch {
            policyLoadFailed = true
            logger.fault("Pairing trust policy load failed; approvals are fail closed. errorClass=\(String(reflecting: Swift.type(of: error)), privacy: .public)")
            return false
        }
    }

    private func savePolicySnapshot(_ snapshot: [String: String]) async -> Bool {
        guard policyLoaded, !policyLoadFailed else { return false }
#if DEBUG || SKYBRIDGE_TESTING
        if let policySaveResultOverrideForTesting {
            return policySaveResultOverrideForTesting
        }
#endif
        do {
            try await Task.detached(priority: .utility) { [policyStore] in
                try policyStore.save(snapshot)
            }.value
            return true
        } catch {
            logger.error("Failed to persist pairing trust policy errorClass=\(String(reflecting: Swift.type(of: error)), privacy: .public)")
            return false
        }
    }
    
    /// Derive each snapshot after the previous durable write, including removals from another session.
    private func mutatePolicy(_ change: @escaping @MainActor (inout [String: String]) -> Bool) async -> Bool {
        guard pendingPolicyWrites < Self.maximumApprovedProtocolIdentityContexts else { return false }
        pendingPolicyWrites += 1
        let previous = policyWriteTail?.task
        let id = UUID()
        let task = Task { @MainActor [self] in
            _ = await previous?.value
            var updatedPolicy = policyByDeviceId
            guard change(&updatedPolicy), updatedPolicy.count <= Self.maximumPolicyEntries else { return false }
            if updatedPolicy == policyByDeviceId { return true }
            guard await savePolicySnapshot(updatedPolicy) else { return false }
            policyByDeviceId = updatedPolicy
            return true
        }
        policyWriteTail = (id, task)
        let result = await task.value
        pendingPolicyWrites -= 1
        if policyWriteTail?.id == id { policyWriteTail = nil }
        return result
    }

    /// Clear persisted policy for a device (used when user removes trust).
    @discardableResult
    public func clearPolicy(for declaredDeviceId: String) async -> Bool {
        guard await ensurePolicyLoaded() else { return false }
        let trimmedDeviceId = declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDeviceId.isEmpty else { return false }
        return await mutatePolicy { policy in
            policy = policy.filter { $0.key != trimmedDeviceId && !$0.key.hasPrefix(trimmedDeviceId + "|") }
            return true
        }
    }
    
    /// Ask the user to approve a pairing/trust request, or return immediately if a policy exists.
    public func decide(
        for request: Request,
        comparisonCode: String? = nil,
        isCurrent: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Decision {
        guard await ensurePolicyLoaded(), !Task.isCancelled, isCurrent?() != false else { return .reject }
        guard isValidRequest(request) else {
            logger.warning("Rejected malformed pairing/trust request")
            return .reject
        }
        if let mode = request.webRTCMode {
            guard let binding = request.policyBindingKey,
                  binding == Self.policyBindingKey(declaredDeviceId: request.declaredDeviceId,
                                                   algorithmRawValue: request.protocolIdentityAlgorithm ?? "",
                                                   protocolPublicKeyFingerprint: request.protocolIdentityFingerprint ?? ""),
                  isCurrent != nil else { return .reject }
            if await persistedPolicyDecision(for: request) == .reject { return .reject }
            let remembered = binding + "|" + WebRTCPairingSASDecision.capability
            let prefix = request.declaredDeviceId + "|"
            let rememberedForDevice = policyByDeviceId.keys.filter { $0.hasPrefix(prefix) && $0.hasSuffix("|" + WebRTCPairingSASDecision.capability) }
            guard rememberedForDevice.allSatisfy({ $0 == remembered }), rememberedForDevice.isEmpty || mode == .numberComparison else { return .reject }
            if mode == .numberComparison {
                guard let comparisonCode, Self.isValidShortAuthenticationString(comparisonCode) else { return .reject }
                if policyByDeviceId[remembered] == Decision.alwaysAllow.rawValue {
                    return isCurrent?() == true ? .alwaysAllow : .reject
                }
            }
        } else if let policy = await persistedPolicyDecision(for: request) {
            return !Task.isCancelled && isCurrent?() != false ? policy : .reject
        }
        guard !Task.isCancelled, isCurrent?() != false else { return .reject }

        let deviceId = request.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)

        // Only one prompt at a time (keep first to avoid UI spam).
        clearCompletedPromptBeforeNewAuthorization()
        if let owner = liveDecisionOwner, let stale = pendingRequest,
           owner.id == stale.id, !owner.isCurrent(), !isPendingResolutionInFlight {
            finishResolution(request: stale, decision: .reject)
        }
        if let pendingRequest {
            if isCurrent == nil, liveDecisionOwner?.id != pendingRequest.id,
               isSameTrustRequest(pendingRequest, request) {
                guard (waitersByRequestId[pendingRequest.id]?.count ?? 0)
                        < Self.maximumCoalescedWaiters else {
                    logger.warning("Pairing approval waiter limit reached")
                    return .reject
                }
                logger.info("Pairing request coalesced with pending prompt for deviceId=\(deviceId, privacy: .private)")
                return await waitForDecision(requestId: pendingRequest.id)
            }
            logger.warning("Pairing request ignored because another prompt is pending. deviceId=\(deviceId, privacy: .private)")
            return .reject
        }

        pendingDecision = nil
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = request.webRTCMode == .numberComparison ? comparisonCode : nil
        pendingVerificationSuite = pendingVerificationCode == nil ? nil : WebRTCPairingSASDecision.capability
        pendingVerificationUpdatedAt = pendingVerificationCode == nil ? nil : Date()
        if let isCurrent { liveDecisionOwner = (request.id, isCurrent) }
        defer { if liveDecisionOwner?.id == request.id { liveDecisionOwner = nil } }
        pendingRequest = request
        logger.info("🔔 Pairing/trust approval required: name=\(request.displayName, privacy: .private) deviceId=\(deviceId, privacy: .private)")
        
        return await waitForDecision(requestId: request.id)
    }

    /// Requester-side PIB-1 v3 approval after the signed candidate has arrived,
    /// so the local operator can compare the exact transcript-bound SAS before a
    /// signed confirmation is sent. This method never pins protocol identity.
    public func decideProtocolIdentityBindingCandidate(
        for request: Request,
        verificationCode: String
    ) async -> Decision {
        guard await ensurePolicyLoaded(), isValidRequest(request) else { return .reject }
        let normalizedCode = verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidShortAuthenticationString(normalizedCode),
              request.policyBindingKey?.hasPrefix("PIB-1-peer|") == true else {
            return .reject
        }
        if let bindingKey = request.policyBindingKey,
           let raw = policyByDeviceId[bindingKey],
           let policy = Decision(rawValue: raw),
           policy != .allowOnce {
            if policy == .alwaysAllow {
                showAutomaticallyApprovedCandidate(request, verificationCode: normalizedCode)
            }
            return policy
        }
        let deviceId = request.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if policyByDeviceId[deviceId] == Decision.reject.rawValue {
            return .reject
        }

        clearCompletedPromptBeforeNewAuthorization()
        if let pendingRequest {
            guard isSameProtocolIdentityRequesterApproval(
                pendingRequest,
                request,
                verificationCode: normalizedCode
            ),
            (waitersByRequestId[pendingRequest.id]?.count ?? 0) < Self.maximumCoalescedWaiters else {
                return .reject
            }
            return await waitForDecision(requestId: pendingRequest.id)
        }

        pendingDecision = nil
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = normalizedCode
        pendingVerificationSuite = "PIB-1-v3"
        pendingVerificationUpdatedAt = Date()
        pendingRequest = request
        return await waitForDecision(requestId: request.id)
    }

    /// Returns a persisted allow/reject decision without creating a new approval prompt.
    public func persistedPolicyDecision(for request: Request) async -> Decision? {
        guard await ensurePolicyLoaded() else { return .reject }
        let deviceId = request.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let bindingKey = request.policyBindingKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bindingKey,
           !bindingKey.isEmpty,
           let raw = policyByDeviceId[bindingKey],
           let policy = Decision(rawValue: raw) {
            switch policy {
            case .alwaysAllow, .reject:
                return policy
            case .allowOnce:
                break
            }
        }

        if let raw = policyByDeviceId[deviceId], let policy = Decision(rawValue: raw) {
            switch policy {
            case .reject:
                return policy
            case .alwaysAllow:
                // Device-only allow entries cannot prove which protocol key the
                // operator approved. Keep global reject semantics, but never use
                // a legacy/bare allow as identity authority.
                return nil
            case .allowOnce:
                break
            }
        }

        return nil
    }

    private func isSameTrustRequest(_ lhs: Request, _ rhs: Request) -> Bool {
        let lhsBinding = lhs.policyBindingKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsBinding = rhs.policyBindingKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lhsBinding, let rhsBinding, !lhsBinding.isEmpty, !rhsBinding.isEmpty {
            return lhsBinding == rhsBinding
        }
        let lhsDeviceId = lhs.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsDeviceId = rhs.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsDeviceId.isEmpty && lhsDeviceId == rhsDeviceId
    }

    private func clearCompletedPromptBeforeNewAuthorization() {
        guard informationalRequesterDisplayOwner == nil, pendingDecision != nil else { return }
        if let id = pendingRequest?.id { cancelResponderDisplay(id) }
        pendingRequest = nil
        pendingDecision = nil
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = nil
        pendingVerificationSuite = nil
        pendingVerificationUpdatedAt = nil
    }

    private func showAutomaticallyApprovedCandidate(_ request: Request, verificationCode: String) {
        if let owner = informationalRequesterDisplayOwner {
            if owner == request.id, pendingRequest == request, pendingVerificationCode == verificationCode {
                return
            }
            logger.warning("Saved PIB approval retained, but its SAS display is busy with another transaction")
            return
        }
        guard pendingRequest == nil else {
            logger.warning("Saved PIB approval retained, but another approval owns the SAS display")
            return
        }
        informationalRequesterDisplayOwner = request.id
        pendingDecision = .alwaysAllow
        isPendingResolutionInFlight = false
        pendingResolutionNotice = "本机已按保存的授权批准。请在另一台设备核对本次验证码；正在等待最终确认。"
        pendingVerificationCode = verificationCode
        pendingVerificationSuite = "PIB-1-v3"
        pendingVerificationUpdatedAt = Date()
        pendingRequest = request
    }

    /// The outbound PIB scope calls this on success, failure and cancellation.
    /// A late caller cannot dismiss another transaction or a manual approval.
    public func clearProtocolIdentityBindingCandidateDisplay(for requestID: UUID) {
        guard informationalRequesterDisplayOwner == requestID, pendingRequest?.id == requestID else { return }
        userDismissedCurrentPrompt()
    }

    private func isValidRequest(_ request: Request) -> Bool {
        let deviceId = request.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = request.peerEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = request.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !deviceId.isEmpty,
              deviceId.count <= Self.maximumDeviceIdLength,
              !endpoint.isEmpty,
              endpoint.count <= 512,
              !displayName.isEmpty,
              displayName.count <= 256,
              request.kemKeyCount >= 0,
              request.kemKeyCount <= 16 else {
            return false
        }
        guard [request.model, request.platform, request.osVersion]
            .compactMap({ $0 })
            .allSatisfy({ $0.count <= 128 }) else {
            return false
        }
        if let algorithm = request.protocolIdentityAlgorithm {
            let normalizedAlgorithm = algorithm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedAlgorithm.isEmpty, normalizedAlgorithm.count <= 64 else { return false }
        }
        if let fingerprint = request.protocolIdentityFingerprint {
            guard Self.isValidProtocolIdentityFingerprint(fingerprint) else { return false }
        }
        for hash in [
            request.protocolIdentityRequestHashHex,
            request.protocolIdentityCandidateHashHex,
            request.protocolIdentitySASTranscriptHashHex
        ].compactMap({ $0 }) {
            guard Self.isValidProtocolIdentityFingerprint(hash.lowercased()) else { return false }
        }
        return true
    }
    
    /// Update the transcript-bound pairing verification code for the current prompt (if it matches the declared deviceId).
    public func updateVerificationCode(declaredDeviceId: String, sessionKeys: SessionKeys) {
        let deviceId = declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let req = pendingRequest, req.webRTCMode == nil,
              req.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines) == deviceId else { return }
        pendingVerificationCode = sessionKeys.pairingVerificationCode()
        pendingVerificationSuite = sessionKeys.negotiatedSuite.rawValue
        pendingVerificationUpdatedAt = Date()
    }

    private static func requesterPolicyKey(_ id: String, _ algorithm: ProtocolSigningAlgorithm, _ fingerprint: String) -> String {
        "PIB-1-requester|\(id)|\(algorithm.rawValue)|\(fingerprint)"
    }

    /// The responder's number is informational. Only the signed confirmation
    /// path below can request a decision, persist it, or install an identity.
    func presentResponderCode(
        request: AppMessage.ProtocolIdentityBindingRequestPayload,
        candidate: AppMessage.SignedProtocolIdentityBindingPayload,
        peerEndpoint: String,
        code: String,
        store: ProtocolIdentityBindingTransactionStore = .shared
    ) async {
        guard request.transactionId == candidate.transactionId,
              request.canonicalRequestHashHexIfRepresentable == candidate.requestHashHex,
              code == candidate.shortAuthenticationCode(request: request),
              let identity = request.normalizedRequesterProtocolIdentity,
              let algorithm = identity.normalizedAlgorithm,
              let fingerprint = identity.authoritativeFingerprint?.lowercased() else {
            logger.error("Skipped mismatched PIB responder display")
            return
        }
        let id = request.requesterDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.requesterPolicyKey(id, algorithm, fingerprint)
        let remembered = await ensurePolicyLoaded() && policyByDeviceId[key] == Decision.alwaysAllow.rawValue
        guard !Task.isCancelled else { return }
        guard pendingRequest == nil, responderDisplay == nil else {
            logger.info("PIB responder display remains owned by the current transaction")
            return
        }
        let display = Request(
            peerEndpoint: peerEndpoint, declaredDeviceId: id,
            policyBindingKey: "PIB-1|\(id)|\(fingerprint)", displayName: id,
            protocolIdentityAlgorithm: algorithm.rawValue, protocolIdentityFingerprint: fingerprint,
            protocolIdentityTransactionId: request.transactionId,
            protocolIdentityRequestHashHex: candidate.requestHashHex,
            protocolIdentityCandidateHashHex: candidate.canonicalCandidateHashHex,
            protocolIdentitySASTranscriptHashHex: candidate.sasTranscriptHashHex(request: request),
            kemKeyCount: 0
        )
        // A remembered peer normally confirms in one round trip. If the other
        // device still needs a human comparison, keep its number available.
        // This grace period delays only presentation, never network processing.
        let lifetime = Task { @MainActor [weak self] in
            defer { self?.finishResponderDisplay(display.id) }
            do {
                if remembered { try await Task.sleep(for: .seconds(2)) }
                guard await store.awaitsConfirmation(for: candidate),
                      !Task.isCancelled, self?.responderDisplay?.request.id == display.id,
                      self?.pendingRequest == nil else { return }
                let remaining = min(candidate.expiresAt.timeIntervalSinceNow,
                                    P2PProtocolIdentityBindingAdmissionPolicy.maximumTransactionTTLSeconds)
                guard remaining > 0 else { return }
                self?.publishResponderCode(display, code: code)
                try await Task.sleep(for: .seconds(remaining))
            } catch is CancellationError {
                return
            } catch {
                self?.logger.error("PIB responder display timer failed")
            }
        }
        responderDisplay = (display, lifetime)
    }

    private func cancelResponderDisplay(_ id: UUID) {
        guard responderDisplay?.request.id == id else { return }
        responderDisplay?.lifetime.cancel()
        responderDisplay = nil
    }

    private func finishResponderDisplay(_ id: UUID) {
        guard responderDisplay?.request.id == id else { return }
        cancelResponderDisplay(id)
        guard pendingRequest?.id == id else { return }
        clearCompletedPromptBeforeNewAuthorization()
    }

    /// Display a pre-handshake PIB-1 short authentication string. This is
    /// informational only; the peer that imports the protocol identity must
    /// still require its local operator approval before pinning it.
    public func showProtocolIdentityBindingCode(
        peerEndpoint: String,
        declaredDeviceId: String,
        displayName: String,
        model: String? = nil,
        platform: String? = nil,
        osVersion: String? = nil,
        verificationCode: String,
        protocolIdentityFingerprint: String
    ) {
        let normalizedCode = verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFingerprint = protocolIdentityFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard pendingRequest == nil,
              Self.isValidShortAuthenticationString(normalizedCode),
              Self.isValidProtocolIdentityFingerprint(normalizedFingerprint) else {
            logger.warning("Refused informational PIB-1 code because another prompt is pending or the payload is malformed")
            return
        }
        let request = Request(
            peerEndpoint: peerEndpoint,
            declaredDeviceId: declaredDeviceId,
            policyBindingKey: "PIB-1|\(declaredDeviceId)|\(normalizedFingerprint)",
            displayName: displayName,
            model: model,
            platform: platform,
            osVersion: osVersion,
            kemKeyCount: 0
        )
        publishResponderCode(request, code: normalizedCode)
    }

    private func publishResponderCode(_ request: Request, code: String) {
        pendingDecision = .allowOnce
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = code
        pendingVerificationSuite = "PIB-1-v3-candidate"
        pendingVerificationUpdatedAt = Date()
        pendingRequest = request
        logger.info(
            "🔐 PIB-1 verification code displayed: deviceId=\(Self.protocolIdentityLogRedaction, privacy: .public) fp=\(Self.protocolIdentityLogRedaction, privacy: .public)"
        )
    }

    public func stageProtocolIdentityBindingRequesterApproval(
        peerEndpoint: String,
        requesterDeviceIds: [String],
        displayName: String,
        model: String? = nil,
        platform: String? = nil,
        osVersion: String? = nil,
        verificationCode: String,
        requesterProtocolSigningAlgorithm: ProtocolSigningAlgorithm,
        requesterProtocolIdentityFingerprint: String,
        requesterProtocolIdentityPublicKey: Data? = nil,
        transactionId: UUID? = nil,
        requestHashHex: String? = nil,
        candidateHashHex: String? = nil,
        sasTranscriptHashHex: String? = nil
    ) async -> Decision {
        guard await ensurePolicyLoaded() else { return .reject }
        let normalizedIds = normalizedUniqueDeviceIds(requesterDeviceIds)
        let normalizedFingerprint = requesterProtocolIdentityFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedVerificationCode = verificationCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedPublicKey: Data?
        if let requesterProtocolIdentityPublicKey {
            do {
                try ProtocolIdentityBinding.validateKeyEncoding(
                    bytes: requesterProtocolIdentityPublicKey,
                    algorithm: requesterProtocolSigningAlgorithm
                )
            } catch {
                return .reject
            }
            guard ProtocolIdentityBinding.computeFingerprint(
                algorithm: requesterProtocolSigningAlgorithm,
                publicKeyBytes: requesterProtocolIdentityPublicKey
            ).lowercased() == normalizedFingerprint else {
                return .reject
            }
            validatedPublicKey = requesterProtocolIdentityPublicKey
        } else {
            guard requesterProtocolSigningAlgorithm != .mlDSA87 else { return .reject }
            validatedPublicKey = nil
        }
        guard !normalizedIds.isEmpty,
              normalizedIds.count <= Self.maximumRequesterDeviceIds,
              normalizedIds.allSatisfy({ $0.count <= Self.maximumDeviceIdLength }),
              Self.isValidProtocolIdentityFingerprint(normalizedFingerprint),
              Self.isValidShortAuthenticationString(normalizedVerificationCode),
              let transactionId,
              let requestHashHex = requestHashHex?.lowercased(),
              let candidateHashHex = candidateHashHex?.lowercased(),
              let sasTranscriptHashHex = sasTranscriptHashHex?.lowercased(),
              Self.isValidProtocolIdentityFingerprint(requestHashHex),
              Self.isValidProtocolIdentityFingerprint(candidateHashHex),
              Self.isValidProtocolIdentityFingerprint(sasTranscriptHashHex) else {
            return .reject
        }

        let declaredDeviceId = normalizedIds.first ?? "unknown"
        let policyBindingKey = Self.requesterPolicyKey(declaredDeviceId, requesterProtocolSigningAlgorithm, normalizedFingerprint)
        let request = Request(
            peerEndpoint: peerEndpoint,
            declaredDeviceId: declaredDeviceId,
            policyBindingKey: policyBindingKey,
            displayName: displayName,
            model: model,
            platform: platform,
            osVersion: osVersion,
            protocolIdentityAlgorithm: requesterProtocolSigningAlgorithm.rawValue,
            protocolIdentityFingerprint: normalizedFingerprint,
            protocolIdentityTransactionId: transactionId,
            protocolIdentityRequestHashHex: requestHashHex,
            protocolIdentityCandidateHashHex: candidateHashHex,
            protocolIdentitySASTranscriptHashHex: sasTranscriptHashHex,
            kemKeyCount: 0
        )
        guard isValidRequest(request) else { return .reject }
        if let owner = responderDisplay?.request,
           owner.protocolIdentityTransactionId == transactionId,
           owner.protocolIdentityRequestHashHex == requestHashHex,
           owner.protocolIdentityCandidateHashHex == candidateHashHex,
           owner.protocolIdentitySASTranscriptHashHex == sasTranscriptHashHex {
            finishResponderDisplay(owner.id)
        }
        if let raw = policyByDeviceId[policyBindingKey],
           let policy = Decision(rawValue: raw) {
            switch policy {
            case .alwaysAllow:
                guard recordApprovedProtocolIdentityContext(
                    request: request,
                    deviceIds: normalizedIds,
                    algorithm: requesterProtocolSigningAlgorithm,
                    fingerprint: normalizedFingerprint,
                    publicKey: validatedPublicKey,
                    decision: policy
                ) else { return .reject }
                return policy
            case .reject:
                return policy
            case .allowOnce:
                break
            }
        }
        if let raw = policyByDeviceId[declaredDeviceId],
           let policy = Decision(rawValue: raw) {
            switch policy {
            case .reject:
                return policy
            case .alwaysAllow, .allowOnce:
                logger.info("Ignored bare-device allow policy for fingerprint-bound PIB-1 requester approval")
                break
            }
        }

        clearCompletedPromptBeforeNewAuthorization()
        if let pendingRequest {
            if isSameProtocolIdentityRequesterApproval(
                pendingRequest,
                request,
                verificationCode: normalizedVerificationCode
            ) {
                guard (waitersByRequestId[pendingRequest.id]?.count ?? 0)
                        < Self.maximumCoalescedWaiters else {
                    return .reject
                }
                logger.info("PIB-1 requester approval coalesced with pending prompt for deviceId=\(Self.protocolIdentityLogRedaction, privacy: .public)")
                return await waitForDecision(requestId: pendingRequest.id)
            }
            logger.warning("PIB-1 requester approval rejected because another prompt is pending. deviceId=\(Self.protocolIdentityLogRedaction, privacy: .public)")
            return .reject
        }
        protocolIdentityPinContextByRequestId[request.id] = ProtocolIdentityPinContext(
            deviceIds: normalizedIds,
            algorithm: requesterProtocolSigningAlgorithm,
            fingerprint: normalizedFingerprint,
            publicKey: validatedPublicKey
        )
        pendingDecision = nil
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = normalizedVerificationCode
        pendingVerificationSuite = "PIB-1"
        pendingVerificationUpdatedAt = Date()
        pendingRequest = request
        logger.info(
            "🔐 PIB-1 requester protocol identity approval required: requester=\(Self.protocolIdentityLogRedaction, privacy: .public) fp=\(Self.protocolIdentityLogRedaction, privacy: .public) code=\(Self.protocolIdentityLogRedaction, privacy: .public)"
        )
        RemoteControlSmokeStatusWriter.append(
            "🔐 PIB-1 requester protocol identity approval required: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) lifecycle=identity-oob>awaiting-requester-approval"
        )
        return await waitForDecision(requestId: request.id)
    }

    private func isSameProtocolIdentityRequesterApproval(
        _ lhs: Request,
        _ rhs: Request,
        verificationCode: String
    ) -> Bool {
        guard isSameTrustRequest(lhs, rhs),
              lhs.peerEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                == rhs.peerEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
              lhs.protocolIdentityAlgorithm == rhs.protocolIdentityAlgorithm,
              lhs.protocolIdentityFingerprint == rhs.protocolIdentityFingerprint,
              lhs.protocolIdentityTransactionId == rhs.protocolIdentityTransactionId,
              lhs.protocolIdentityRequestHashHex == rhs.protocolIdentityRequestHashHex,
              lhs.protocolIdentityCandidateHashHex == rhs.protocolIdentityCandidateHashHex,
              lhs.protocolIdentitySASTranscriptHashHex == rhs.protocolIdentitySASTranscriptHashHex,
              pendingVerificationSuite?.hasPrefix("PIB-1") == true,
              pendingVerificationCode == verificationCode else {
            return false
        }
        return true
    }

    private func recordApprovedProtocolIdentityContext(
        request: Request,
        deviceIds: [String],
        algorithm: ProtocolSigningAlgorithm,
        fingerprint: String,
        publicKey: Data?,
        decision: Decision,
        now: Date = Date()
    ) -> Bool {
        guard decision != .reject,
              let transactionId = request.protocolIdentityTransactionId else {
            return false
        }
        purgeExpiredApprovedProtocolIdentityContexts(now: now)
        if let existing = approvedProtocolIdentityContexts[transactionId] {
            return existing.request == request
                && existing.deviceIds == deviceIds
                && existing.algorithm == algorithm
                && existing.fingerprint == fingerprint
                && existing.publicKey == publicKey
                && existing.decision == decision
        }
        guard approvedProtocolIdentityContexts.count
                < Self.maximumApprovedProtocolIdentityContexts else {
            logger.error("PIB-1 approved transaction capacity reached; rejecting authorization")
            return false
        }
        approvedProtocolIdentityContexts[transactionId] = ApprovedProtocolIdentityContext(
            request: request,
            deviceIds: deviceIds,
            algorithm: algorithm,
            fingerprint: fingerprint,
            publicKey: publicKey,
            decision: decision,
            expiresAt: now.addingTimeInterval(Self.approvedProtocolIdentityContextTTL)
        )
        return true
    }

    private func purgeExpiredApprovedProtocolIdentityContexts(now: Date = Date()) {
        approvedProtocolIdentityContexts = approvedProtocolIdentityContexts.filter {
            $0.value.expiresAt > now
        }
    }

    /// Commits the responder-side requester pin only after PIB-1 v3 has
    /// revalidated the live transcript and signed the final ACK. The approval
    /// context is one-shot and transcript-bound; stale or mismatched commits
    /// fail closed.
    public func commitProtocolIdentityBindingRequesterApproval(
        decision: Decision,
        transactionId: UUID,
        requesterDeviceIds: [String],
        requesterProtocolSigningAlgorithm: ProtocolSigningAlgorithm,
        requesterProtocolIdentityFingerprint: String,
        requesterProtocolIdentityPublicKey: Data? = nil,
        requestHashHex: String,
        candidateHashHex: String,
        sasTranscriptHashHex: String,
        now: Date = Date()
    ) async -> Decision {
        purgeExpiredApprovedProtocolIdentityContexts(now: now)
        guard decision != .reject,
              let context = approvedProtocolIdentityContexts.removeValue(forKey: transactionId),
              context.expiresAt > now else {
            return .reject
        }
        let normalizedIds = normalizedUniqueDeviceIds(requesterDeviceIds)
        let normalizedFingerprint = requesterProtocolIdentityFingerprint
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard context.decision == decision,
              context.deviceIds == normalizedIds,
              context.algorithm == requesterProtocolSigningAlgorithm,
              context.fingerprint == normalizedFingerprint,
              context.publicKey == requesterProtocolIdentityPublicKey,
              context.request.protocolIdentityTransactionId == transactionId,
              context.request.protocolIdentityRequestHashHex == requestHashHex.lowercased(),
              context.request.protocolIdentityCandidateHashHex == candidateHashHex.lowercased(),
              context.request.protocolIdentitySASTranscriptHashHex == sasTranscriptHashHex.lowercased() else {
            logger.error("PIB-1 requester pin commit rejected because approval transcript did not match")
            return .reject
        }

        // A saved approval can finish while the operator is deciding an
        // unrelated request. Only the owner may change that sheet's state.
        let requestID = context.request.id
        if pendingRequest?.id == requestID { isPendingResolutionInFlight = true }
        defer {
            if pendingRequest?.id == requestID { isPendingResolutionInFlight = false }
        }
        let pinResult = await pinProtocolIdentityRequester(
            requestID: requestID,
            deviceIds: normalizedIds,
            algorithm: requesterProtocolSigningAlgorithm,
            fingerprint: normalizedFingerprint,
            publicKey: context.publicKey,
            operatorLabel: decision == .alwaysAllow ? "always-allow" : "allow-once"
        )
        if case .failure(let failure) = pinResult {
            if pendingRequest?.id == requestID {
                pendingDecision = .reject
                pendingResolutionNotice = failure.userNotice
            }
            return .reject
        }

        var effectiveDecision = decision
        if decision == .alwaysAllow,
           policyByDeviceId[context.request.policyBindingKey ?? ""]
                != Decision.alwaysAllow.rawValue {
            let persistedDecision = await persistPolicyDecision(decision, for: context.request)
            if persistedDecision != .alwaysAllow {
                if pendingRequest?.id == requestID {
                    pendingResolutionNotice = "协议身份已允许本次连接，但“始终允许”策略未能持久化。下次连接仍会再次询问。"
                }
                let line = "⚠️ PIB-1 permanent requester policy persistence failed; continuing with explicit allow-once lifecycle=identity-oob>policy-downgraded"
                logger.error("\(line, privacy: .public)")
                RemoteControlSmokeStatusWriter.append(line)
                effectiveDecision = .allowOnce
            }
        }
        if pendingRequest?.id == requestID { pendingDecision = effectiveDecision }
        return effectiveDecision
    }

    private func pinProtocolIdentityRequester(
        requestID: UUID,
        deviceIds: [String],
        algorithm: ProtocolSigningAlgorithm,
        fingerprint: String,
        publicKey: Data?,
        operatorLabel: String
    ) async -> Result<Void, RequesterPinFailure> {
#if DEBUG || SKYBRIDGE_TESTING
        if let protocolIdentityPinOperationForTesting {
            let accepted = await protocolIdentityPinOperationForTesting(deviceIds, algorithm, fingerprint)
            return accepted ? .success(()) : .failure(.notPromoted)
        }
        if let protocolIdentityPinResultOverrideForTesting {
            return protocolIdentityPinResultOverrideForTesting ? .success(()) : .failure(.notPromoted)
        }
#endif
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let stableDeviceId = stableProtocolIdentityDeviceId(from: deviceIds) else {
            let line = "⛔️ PIB-1 requester protocol identity pin failed: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) reason=missing_stable_device_id lifecycle=identity-oob>requester-pin-failed"
            logger.warning("\(line, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(line)
            return .failure(.missingStableDeviceId)
        }
        do {
#if DEBUG || SKYBRIDGE_TESTING
            if let protocolIdentityPinErrorForTesting {
                throw protocolIdentityPinErrorForTesting
            }
#endif
            let promoted = try await TrustSyncService.shared.recordAuthenticatedRemoteAuthority(
                deviceId: stableDeviceId,
                preferredCurrentDeviceId: stableDeviceId,
                knownDeviceIds: deviceIds,
                protocolSigningAlgorithm: algorithm,
                protocolPublicKeyFingerprint: fingerprint,
                authenticatedProtocolPublicKey: publicKey,
                pinSource: .pib1OperatorApproval
            )
            guard promoted else {
                let line = "⛔️ PIB-1 requester protocol identity pin failed: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) reason=authority_record_not_promoted lifecycle=identity-oob>requester-pin-failed"
                logger.warning("\(line, privacy: .public)")
                RemoteControlSmokeStatusWriter.append(line)
                return .failure(.notPromoted)
            }
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let rejection as AuthenticatedRemoteAuthorityRejection {
            let line = "⛔️ PIB-1 requester protocol identity pin failed: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) reason=\(rejection.rawValue) lifecycle=identity-oob>requester-pin-failed"
            logger.warning("\(line, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(line)
            return .failure(.authorityRejected(rejection))
        } catch TrustSyncError.aliasCleanupFailedAfterAuthoritativeCommit(let cleanupResidue),
                TrustSyncError.fallbackCleanupFailedAfterAuthoritativeCommit(let cleanupResidue) {
            // The authority pin is already durable; post-commit cleanup residue
            // must not reject the approval (mirrors PairingIdentityExchangeCommitCoordinator).
            let line = "⚠️ PIB-1 requester authority pin committed but post-commit cleanup left residue; authorization remains committed lifecycle=identity-oob>requester-pinned-cleanup-residue"
            logger.warning("\(line, privacy: .public) residue=\(cleanupResidue, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(line)
        } catch {
            let line = "⛔️ PIB-1 requester protocol identity pin failed: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) reason=authority_store_error lifecycle=identity-oob>requester-pin-failed"
            logger.error("\(line, privacy: .public) errorClass=\(String(reflecting: Swift.type(of: error)), privacy: .public) detail=\(error.localizedDescription, privacy: .private)")
            RemoteControlSmokeStatusWriter.append(line)
            return .failure(.storeFailure)
        }
        let bootstrapCachePersisted = await PeerProtocolIdentityBootstrapStore.shared.upsert(
            deviceIds: deviceIds,
            fingerprints: [fingerprint]
        )
        if !bootstrapCachePersisted {
            if pendingRequest?.id == requestID {
                pendingResolutionNotice = "协议身份权威信任已保存，但派生引导缓存未能持久化；本次授权有效，后续进程会失败关闭并要求重建。"
            }
            let cacheLine = "⚠️ PIB-1 derived bootstrap cache persistence failed after authoritative TrustSync commit; authorization remains committed lifecycle=identity-oob>cache-persist-failed"
            logger.error("\(cacheLine, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(cacheLine)
        }
        let line = "🔐 PIB-1 requester protocol identity pinned: requester=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) operator=\(operatorLabel) lifecycle=identity-oob>requester-pinned"
        logger.info("\(line, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(line)
        return .success(())
    }

    private func stableProtocolIdentityDeviceId(from deviceIds: [String]) -> String? {
        for deviceId in deviceIds {
            if let persistent = PeerTrustLookup.persistentDeviceId(from: deviceId) {
                return persistent
            }
        }
        return nil
    }

    private func normalizedUniqueDeviceIds(_ rawIds: [String]) -> [String] {
        guard rawIds.count <= Self.maximumRequesterDeviceIds else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawIds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count <= Self.maximumDeviceIdLength else { return [] }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    nonisolated private static func isValidProtocolIdentityFingerprint(_ value: String) -> Bool {
        let bytes = value.utf8
        return bytes.count == 64 && bytes.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    nonisolated private static func isValidShortAuthenticationString(_ value: String) -> Bool {
        let bytes = value.utf8
        return bytes.count == 6 && bytes.allSatisfy {
            $0 >= 48 && $0 <= 57
        }
    }

    /// Called when the user dismisses the sheet (ESC/click outside/close button).
    /// If the request hasn't been resolved yet, treat dismissal as `reject`.
    public func userDismissedCurrentPrompt() {
        guard let req = pendingRequest else { return }
        if resolutionTasksByRequestId[req.id] != nil || isPendingResolutionInFlight {
            logger.info("Ignored pairing prompt dismissal after an explicit decision committed")
            return
        }
        if waitersByRequestId[req.id]?.isEmpty == false {
            resolve(req, decision: .reject)
            return
        }

        protocolIdentityPinContextByRequestId.removeValue(forKey: req.id)
        cancelResponderDisplay(req.id)
        informationalRequesterDisplayOwner = nil
        pendingRequest = nil
        pendingDecision = nil
        isPendingResolutionInFlight = false
        pendingResolutionNotice = nil
        pendingVerificationCode = nil
        pendingVerificationSuite = nil
        pendingVerificationUpdatedAt = nil
    }

    private func finishResolution(
        request: Request,
        decision: Decision
    ) {
        resolutionTasksByRequestId.removeValue(forKey: request.id)
        let waiters = waitersByRequestId
            .removeValue(forKey: request.id)
            .map { Array($0.values) }
            ?? []
        if waiters.isEmpty, requestIDsWithoutActiveWaiters.remove(request.id) == nil {
            earlyDecisionByRequestId = [request.id: decision]
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(returning: decision)
        }

        pendingDecision = decision
        isPendingResolutionInFlight = false

        // For allow decisions, keep the sheet open so we can surface the transcript-bound SAS code
        // after the follow-up (rekey) handshake completes. The user dismisses the sheet manually.
        if decision == .reject {
            pendingRequest = nil
            pendingDecision = nil
            pendingResolutionNotice = nil
            pendingVerificationCode = nil
            pendingVerificationSuite = nil
            pendingVerificationUpdatedAt = nil
        }

        logger.info("Pairing/trust decision: \(decision.rawValue, privacy: .public) deviceId=\(request.declaredDeviceId, privacy: .private)")
    }

    private func persistPolicyDecision(_ decision: Decision, for request: Request) async -> Decision {
        guard decision == .alwaysAllow || decision == .reject else {
            return decision
        }

        let deviceId = request.declaredDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let binding = request.policyBindingKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let policyKey: String
        if let binding, !binding.isEmpty { policyKey = binding }
        else if !deviceId.isEmpty, decision == .reject { policyKey = deviceId }
        else {
            pendingResolutionNotice = "已允许本次连接，但缺少协议身份绑定，不能保存“始终允许”。下次连接仍会再次询问。"
            return .allowOnce
        }
        return await mutatePolicy { policy in policy[policyKey] = decision.rawValue; return true } ? decision : .reject
    }

    /// Resolve a pending request from UI.
    public func resolve(_ request: Request, decision: Decision) {
        guard pendingRequest == request, pendingDecision == nil else {
            logger.warning("Ignored stale pairing/trust resolution")
            return
        }
        guard resolutionTasksByRequestId[request.id] == nil else {
            logger.warning("Ignored duplicate pairing/trust resolution")
            return
        }
        let liveOwner = liveDecisionOwner.flatMap { $0.id == request.id ? $0 : nil }
        if let liveOwner, !liveOwner.isCurrent() {
            finishResolution(request: request, decision: .reject)
            return
        }

        if let mode = request.webRTCMode {
            // Save a remembered comparison only after the peer has independently approved this epoch.
            let vote: Decision = (mode == .sessionOnly && decision == .alwaysAllow) ? .allowOnce : decision
            finishResolution(request: request, decision: vote)
            if mode == .numberComparison, vote != .reject {
                pendingResolutionNotice = "本机已确认，正在等待另一台设备确认。"
            }
            return
        }
        isPendingResolutionInFlight = true
        pendingResolutionNotice = nil
        if let waiters = waitersByRequestId[request.id] {
            for waiter in waiters.values {
                waiter.timeoutTask?.cancel()
            }
        }

        if let protocolIdentityContext = protocolIdentityPinContextByRequestId
            .removeValue(forKey: request.id) {
            let resolutionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                // PIB-1 v3 is a two-phase commit: an operator decision is not
                // authority to pin until the caller has revalidated the live
                // candidate/confirm transcript and produced the signed ACK.
                // Persisting Always Allow is likewise deferred so a stale
                // transaction cannot leave a durable allow policy behind.
                let effectiveDecision: Decision
                if decision == .reject {
                    effectiveDecision = .reject
                } else if recordApprovedProtocolIdentityContext(
                    request: request,
                    deviceIds: protocolIdentityContext.deviceIds,
                    algorithm: protocolIdentityContext.algorithm,
                    fingerprint: protocolIdentityContext.fingerprint,
                    publicKey: protocolIdentityContext.publicKey,
                    decision: decision
                ) {
                    effectiveDecision = decision
                } else {
                    effectiveDecision = .reject
                }
                finishResolution(request: request, decision: effectiveDecision)
            }
            resolutionTasksByRequestId[request.id] = resolutionTask
            return
        }

        let resolutionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let liveOwner, !liveOwner.isCurrent() {
                finishResolution(request: request, decision: .reject)
                return
            }
            let effectiveDecision = await persistPolicyDecision(decision, for: request)
            finishResolution(request: request, decision: effectiveDecision)
        }
        resolutionTasksByRequestId[request.id] = resolutionTask
    }

    func endUnconfirmedWebRTCRequest(_ id: UUID) {
        guard let request = pendingRequest, request.id == id, request.webRTCMode != nil else { return }
        if waitersByRequestId[id] != nil { finishResolution(request: request, decision: .reject) }
        else { userDismissedCurrentPrompt() }
    }

    func finishWebRTCComparison(_ request: Request, proof: WebRTCPairingSAS.MutualApproval,
                                isCurrent: @escaping @MainActor () -> Bool) async throws {
        let remember = proof.remember
        guard isCurrent(), request.webRTCMode == .numberComparison,
              request.id == proof.requestID, request.policyBindingKey == proof.identityBinding else {
            throw WebRTCPairingSASError.retired
        }
        if remember {
            let key = proof.identityBinding + "|" + WebRTCPairingSASDecision.capability
            guard await mutatePolicy({ policy in
                guard isCurrent() else { return false }
                policy[key] = Decision.alwaysAllow.rawValue
                return true
            }) else { throw WebRTCPairingSASError.invalidDecision }
        }
        if pendingRequest?.id == request.id {
            pendingResolutionNotice = remember ? "两台设备已确认。此 Mac 已记住对方的签名身份。" : "两台设备已确认，仅本次连接有效。"
        }
    }

    private func waitForDecision(requestId: UUID) async -> Decision {
        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .reject)
                    return
                }
                if let earlyDecision = earlyDecisionByRequestId.removeValue(forKey: requestId) {
                    continuation.resume(returning: earlyDecision)
                    return
                }
                let resolutionAlreadyCommitted = self.resolutionTasksByRequestId[requestId] != nil
                    || (self.isPendingResolutionInFlight && self.pendingRequest?.id == requestId)
                let timeoutTask: Task<Void, Never>? = resolutionAlreadyCommitted ? nil : Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        try await Task.sleep(for: self.decisionTimeout)
                    } catch is CancellationError {
                        return
                    } catch {
                        self.logger.error(
                            "Pairing approval timeout task failed; rejecting waiter. errorClass=\(String(reflecting: Swift.type(of: error)), privacy: .public)"
                        )
                        self.finishWaiter(
                            requestId: requestId,
                            waiterId: waiterId,
                            decision: .reject
                        )
                        return
                    }
                    self.finishWaiter(
                        requestId: requestId,
                        waiterId: waiterId,
                        decision: .reject
                    )
                }
                waitersByRequestId[requestId, default: [:]][waiterId] = DecisionWaiter(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishWaiter(
                    requestId: requestId,
                    waiterId: waiterId,
                    decision: .reject
                )
            }
        }
    }

    private func finishWaiter(
        requestId: UUID,
        waiterId: UUID,
        decision: Decision
    ) {
        guard var waiters = waitersByRequestId[requestId],
              let waiter = waiters.removeValue(forKey: waiterId) else { return }
        waiter.timeoutTask?.cancel()
        if waiters.isEmpty {
            waitersByRequestId.removeValue(forKey: requestId)
            let resolutionCommitted = resolutionTasksByRequestId[requestId] != nil
                || (isPendingResolutionInFlight && pendingRequest?.id == requestId)
            if resolutionCommitted {
                requestIDsWithoutActiveWaiters.insert(requestId)
            } else {
                protocolIdentityPinContextByRequestId.removeValue(forKey: requestId)
                if pendingRequest?.id == requestId {
                    pendingRequest = nil
                    pendingDecision = nil
                    isPendingResolutionInFlight = false
                    pendingResolutionNotice = nil
                    pendingVerificationCode = nil
                    pendingVerificationSuite = nil
                    pendingVerificationUpdatedAt = nil
                }
            }
        } else {
            waitersByRequestId[requestId] = waiters
        }
        waiter.continuation.resume(returning: decision)
    }
}
