//
// DeviceDiscoveryManager.swift
// Skybridge-Compass
//
// macOS 26.x / Swift 6.2.1
// 基于 Network.framework + Bonjour 的本地设备发现与 TCP 连接管理
//

import Foundation
import Network
import OSLog
import CryptoKit
import Combine
import Security
import SkyBridgeProtocolCore
import SkyBridgeAppleTransport

enum P2PDiscoveryReadinessAction: Equatable, Sendable {
    case waitForInitialization
    case startManager
    case waitForManagerStart
    case resumeScanning
    case ready
    case rejectStopping
}

enum P2PDiscoveryReadinessPolicy {
    nonisolated static func action(
        isInitialized: Bool,
        status: ManagerStatus,
        isScanning: Bool
    ) -> P2PDiscoveryReadinessAction {
        if case .stopping = status {
            return .rejectStopping
        }
        guard isInitialized else {
            return .waitForInitialization
        }

        switch status {
        case .inactive:
            return .startManager
        case .initializing, .starting:
            return .waitForManagerStart
        case .active:
            return isScanning ? .ready : .resumeScanning
        case .stopping:
            return .rejectStopping
        case .error:
            // BaseManager deliberately permits a new start after a failed
            // attempt. The P2P lifecycle gate ensures that retry is singular
            // and cannot race a stop or an older startup completion.
            return .startManager
        }
    }
}

/// Serializes one async P2P startup lifecycle without weakening error or
/// cancellation semantics. Concurrent callers await the same startup task;
/// a stop advances the generation before cancelling so an older completion
/// can never publish a running state after teardown.
@MainActor
final class P2PStartupLifecycle {
    enum State: Equatable, Sendable {
        case idle
        case starting
        case running
        case stopping
    }

    private(set) var state: State = .idle

    private var generation: UInt64 = 0
    private var startupTask: Task<Void, Error>?

    func ensureStarted(
        operation: @escaping @MainActor @Sendable () async throws -> Void,
        commit: @escaping @MainActor @Sendable () -> Void,
        rollback: @escaping @MainActor @Sendable () async -> Void
    ) async throws {
        switch state {
        case .running:
            return
        case .starting:
            guard let startupTask else {
                state = .idle
                return try await ensureStarted(
                    operation: operation,
                    commit: commit,
                    rollback: rollback
                )
            }
            try await startupTask.value
            try Task.checkCancellation()
            return
        case .stopping:
            throw CancellationError()
        case .idle:
            break
        }

        generation = nextGeneration(after: generation)
        let startupGeneration = generation
        state = .starting

        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            do {
                try await operation()
                try Task.checkCancellation()
                guard self.generation == startupGeneration,
                      self.state == .starting else {
                    throw CancellationError()
                }

                commit()
                self.state = .running
                self.startupTask = nil
			                                } catch {
                await rollback()
                if self.generation == startupGeneration {
                    self.state = .idle
                    self.startupTask = nil
                }
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        }
        startupTask = task

        try await task.value
        try Task.checkCancellation()
    }

    /// Stops both an established lifecycle and a startup in flight. A
    /// non-cancellation startup error is returned after teardown so callers can
    /// observe it without allowing it to block cleanup.
    @discardableResult
    func stop(
        willStop: @escaping @MainActor @Sendable () -> Void,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) async -> Error? {
        generation = nextGeneration(after: generation)
        let stopGeneration = generation
        let pendingStartup = startupTask
        state = .stopping
        startupTask = nil
        pendingStartup?.cancel()
        willStop()

        var pendingStartupError: Error?
        if let pendingStartup {
            do {
                try await pendingStartup.value
            } catch is CancellationError {
                // Expected when stop supersedes an in-flight start.
            } catch {
                pendingStartupError = error
            }
        }

        await operation()
        if generation == stopGeneration {
            state = .idle
        }
        return pendingStartupError
    }

    private func nextGeneration(after current: UInt64) -> UInt64 {
        current == .max ? 1 : current + 1
    }
}

struct P2PBrowserLeaseIdentity: Hashable, Sendable {
    let serviceType: String
    let scanGeneration: UInt64
    let lifecycleToken: UUID
    let ownerToken: UUID
}

struct P2PBrowserRestartTicket: Hashable, Sendable {
    let serviceType: String
    let scanGeneration: UInt64
    let lifecycleToken: UUID
    let restartAttempt: Int
    let ownerToken: UUID
}

struct P2PBrowserResultCallbackIdentity: Hashable, Sendable {
    let lease: P2PBrowserLeaseIdentity
    let ownerToken: UUID
}

enum P2PBrowserTerminalAction: Equatable, Sendable {
    case ignored
    case scheduleRestart(P2PBrowserRestartTicket, delay: Duration)
}

enum P2PBrowserResultSnapshotPolicy {
    static func shouldApplyRemoval<Endpoint: Hashable>(
        _ removedEndpoint: Endpoint,
        currentEndpoints: Set<Endpoint>
    ) -> Bool {
        !currentEndpoints.contains(removedEndpoint)
    }
}

/// Pure lifecycle authority for Bonjour browsers.
///
/// `NWBrowser` can deliver state/result callbacks after `cancel()` and after a
/// replacement browser has already started. This state makes the current scan
/// generation and per-service owner explicit so those callbacks cannot mutate
/// a newer generation. One supervised restart remains pending until it either
/// installs the next owner or is invalidated by stop/reconfiguration. Backoff
/// is capped, and a ready browser resets its consecutive-failure backoff.
struct P2PBrowserLeaseLifecycleState: Sendable {
    static let maximumRestartDelay: Duration = .seconds(30)
    private static let maximumTrackedBackoffAttempt = 8

    private(set) var scanGeneration: UInt64 = 0
    private(set) var lifecycleToken = UUID()
    private(set) var isScanning = false
    private(set) var configuredServiceTypes: Set<String> = []
    private(set) var leasesByServiceType: [String: P2PBrowserLeaseIdentity] = [:]
    private(set) var pendingRestartsByServiceType: [String: P2PBrowserRestartTicket] = [:]
    private(set) var latestResultCallbackByServiceType: [String: P2PBrowserResultCallbackIdentity] = [:]
    private var restartAttemptsByServiceType: [String: Int] = [:]

    mutating func beginScanning(serviceTypes: Set<String>) -> [P2PBrowserLeaseIdentity] {
        advanceGeneration()
        isScanning = true
        configuredServiceTypes = Set(serviceTypes.filter { !$0.isEmpty })
        leasesByServiceType.removeAll(keepingCapacity: false)
        pendingRestartsByServiceType.removeAll(keepingCapacity: false)
        latestResultCallbackByServiceType.removeAll(keepingCapacity: false)
        restartAttemptsByServiceType.removeAll(keepingCapacity: false)
        return configuredServiceTypes.sorted().compactMap { issueLease(for: $0) }
    }

    mutating func stopScanning() {
        advanceGeneration()
        isScanning = false
        configuredServiceTypes.removeAll(keepingCapacity: false)
        leasesByServiceType.removeAll(keepingCapacity: false)
        pendingRestartsByServiceType.removeAll(keepingCapacity: false)
        latestResultCallbackByServiceType.removeAll(keepingCapacity: false)
        restartAttemptsByServiceType.removeAll(keepingCapacity: false)
    }

    func accepts(_ lease: P2PBrowserLeaseIdentity) -> Bool {
        isScanning
            && lease.scanGeneration == scanGeneration
            && lease.lifecycleToken == lifecycleToken
            && configuredServiceTypes.contains(lease.serviceType)
            && leasesByServiceType[lease.serviceType] == lease
    }

    mutating func terminalAction(for lease: P2PBrowserLeaseIdentity) -> P2PBrowserTerminalAction {
        guard accepts(lease) else { return .ignored }

        leasesByServiceType.removeValue(forKey: lease.serviceType)
        latestResultCallbackByServiceType.removeValue(forKey: lease.serviceType)
        let previousAttempt = restartAttemptsByServiceType[lease.serviceType] ?? 0
        let restartAttempt = min(previousAttempt + 1, Self.maximumTrackedBackoffAttempt)
        restartAttemptsByServiceType[lease.serviceType] = restartAttempt

        let ticket = P2PBrowserRestartTicket(
            serviceType: lease.serviceType,
            scanGeneration: scanGeneration,
            lifecycleToken: lifecycleToken,
            restartAttempt: restartAttempt,
            ownerToken: UUID()
        )
        pendingRestartsByServiceType[lease.serviceType] = ticket
        return .scheduleRestart(
            ticket,
            delay: Self.restartDelay(
                serviceType: lease.serviceType,
                scanGeneration: scanGeneration,
                attempt: restartAttempt
            )
        )
    }

    mutating func markReady(_ lease: P2PBrowserLeaseIdentity) -> Bool {
        guard accepts(lease) else { return false }
        restartAttemptsByServiceType[lease.serviceType] = 0
        return true
    }

    mutating func issueResultCallback(
        for lease: P2PBrowserLeaseIdentity
    ) -> P2PBrowserResultCallbackIdentity? {
        guard accepts(lease) else { return nil }
        let callback = P2PBrowserResultCallbackIdentity(
            lease: lease,
            ownerToken: UUID()
        )
        latestResultCallbackByServiceType[lease.serviceType] = callback
        return callback
    }

    func accepts(_ callback: P2PBrowserResultCallbackIdentity) -> Bool {
        accepts(callback.lease)
            && latestResultCallbackByServiceType[callback.lease.serviceType] == callback
    }

    mutating func activateRestart(
        _ ticket: P2PBrowserRestartTicket
    ) -> P2PBrowserLeaseIdentity? {
        guard isScanning,
              ticket.scanGeneration == scanGeneration,
              ticket.lifecycleToken == lifecycleToken,
              configuredServiceTypes.contains(ticket.serviceType),
              pendingRestartsByServiceType[ticket.serviceType] == ticket else {
            return nil
        }
        pendingRestartsByServiceType.removeValue(forKey: ticket.serviceType)
        latestResultCallbackByServiceType.removeValue(forKey: ticket.serviceType)
        return issueLease(for: ticket.serviceType)
    }

    mutating func abandonRestart(_ ticket: P2PBrowserRestartTicket) {
        guard pendingRestartsByServiceType[ticket.serviceType] == ticket else { return }
        pendingRestartsByServiceType.removeValue(forKey: ticket.serviceType)
    }

    static func restartDelay(
        serviceType: String,
        scanGeneration: UInt64,
        attempt: Int
    ) -> Duration {
        let boundedAttempt = min(max(1, attempt), maximumTrackedBackoffAttempt)
        let baseMilliseconds: Int64 = switch boundedAttempt {
        case 1: 250
        case 2: 500
        case 3: 1_000
        case 4: 2_000
        case 5: 4_000
        case 6: 8_000
        case 7: 16_000
        default: 30_000
        }
        let jitterPercent = stableJitterPercent(
            serviceType: serviceType,
            scanGeneration: scanGeneration,
            attempt: boundedAttempt
        )
        let jitteredMilliseconds = baseMilliseconds
            + (baseMilliseconds * Int64(jitterPercent) / 100)
        return .milliseconds(min(30_000, max(200, jitteredMilliseconds)))
    }

    private static func stableJitterPercent(
        serviceType: String,
        scanGeneration: UInt64,
        attempt: Int
    ) -> Int {
        // FNV-1a is intentionally process-stable (unlike Swift's Hasher), so
        // retry timing is reproducible in tests while peers do not synchronize.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in serviceType.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        hash ^= scanGeneration
        hash &*= 1_099_511_628_211
        hash ^= UInt64(attempt)
        hash &*= 1_099_511_628_211
        return Int(hash % 21) - 10
    }

    private mutating func issueLease(for serviceType: String) -> P2PBrowserLeaseIdentity? {
        guard isScanning,
              configuredServiceTypes.contains(serviceType),
              leasesByServiceType[serviceType] == nil else {
            return nil
        }
        let lease = P2PBrowserLeaseIdentity(
            serviceType: serviceType,
            scanGeneration: scanGeneration,
            lifecycleToken: lifecycleToken,
            ownerToken: UUID()
        )
        leasesByServiceType[serviceType] = lease
        return lease
    }

    private mutating func advanceGeneration() {
        scanGeneration = scanGeneration == .max ? 1 : scanGeneration + 1
        lifecycleToken = UUID()
    }
}

/// 设备发现管理器 - 基于 2025 年 Apple 推荐栈
/// 使用 Network.framework 的 Bonjour 能力 + TCP 连接
///
/// 继承 BaseManager，统一管理器模式和生命周期管理
@MainActor
public class P2PDiscoveryService: BaseManager {
    public static let shared = P2PDiscoveryService()

 // MARK: - 发布的属性（给 SwiftUI / 视图层用）

 /// 发现的设备列表（Bonjour + 自定义逻辑融合）
    @Published public private(set) var discoveredDevices: [DiscoveredDevice] = []
 /// P2P设备列表（供上层统一使用）
    @Published public var p2pDevices: [P2PDevice] = []

 /// 当前连接状态（只是对 connections 字典的一个抽象）
    @Published public var connectionStatus: P2PDiscoveryConnectionStatus = .disconnected

    /// 当前已建立的入站会话数量（用于 UI 显示“被连接/已连接”）
    @Published public private(set) var activeInboundSessions: Int = 0

 /// 是否正在扫描（有无浏览器在跑）
    @Published public var isScanning: Bool = false
 /// P2P发现是否运行中
    @Published public var isDiscovering: Bool = false
 /// 是否正在广播服务
    @Published public var isAdvertising: Bool = false

 // MARK: - 私有属性

    private struct BrowserRuntimeLease {
        let identity: P2PBrowserLeaseIdentity
        let browser: NWBrowser
    }

    private struct BrowserRestartTaskOwner {
        let ticket: P2PBrowserRestartTicket
        let task: Task<Void, Never>
    }

    private struct BrowserResultSnapshot {
        let callback: P2PBrowserResultCallbackIdentity
        let results: Set<NWBrowser.Result>

        var endpoints: Set<NWEndpoint> {
            Set(results.map(\.endpoint))
        }
    }

    /// Each service type has one generation-bound browser owner.
    private var browserRuntimeLeases: [String: BrowserRuntimeLease] = [:]
    private var browserRestartTaskOwners: [String: BrowserRestartTaskOwner] = [:]
    private var browserResultSnapshots: [String: BrowserResultSnapshot] = [:]
    private var browserLifecycleState = P2PBrowserLeaseLifecycleState()

 /// Bonjour 监听器（本机作为服务端被发现）
    private var listener: NWListener?
    private var acceptingInboundControlConnections = false

    /// 当前活跃连接（按 DiscoveredDevice.id.uuidString 存）
    private var connections: [String: NWConnection] = [:]
    /// Per-device generation for outbound connect orchestration. It prevents an
    /// older fallback attempt from removing/cancelling a newer connection that
    /// reused the same stable device key.
    private var outboundConnectionAttemptIds: [String: UUID] = [:] {
        didSet {
            #if os(macOS)
            androidUSBStorage?.invalidateSupersededAttempt(outboundConnectionAttemptIds)
            #endif
        }
    }
    #if os(macOS)
    private var androidUSBStorage: AndroidUSBConnectionCoordinator?
    public var androidUSBConnection: AndroidUSBConnectionCoordinator {
        if let current = androidUSBStorage { return current }
        let owner = AndroidUSBConnectionCoordinator { [weak self] source, peer, authority in
            guard let self else { throw AndroidUSBConnectionError.unavailable }
            return try AndroidUSBConnectionRuntime(source: source, peer: peer, authority: authority,
                service: self, manager: USBCConnectionManager.shared)
        }
        androidUSBStorage = owner
        return owner
    }
    #endif
    /// 已完成应用层握手认证的连接（用于保持 P2PConnection 生命周期）
    private var authenticatedConnections: [String: P2PConnection] = [:]
    private struct InboundControlSession {
        let connection: NWConnection
        var task: Task<Void, Never>?
        var aliases: Set<String>
        var authenticatedAuthority: AuthenticatedRemoteAuthority?
        var peerBinding: AuthenticatedHandshakePeerBinding?
        let classicTransferLifetime: ClassicTransferSessionRegistry.SessionLifetime
        let audioCarrier: P2PAudioCarrier
        var audioCapabilityRefresh: P2PAudioCapabilityRefresh?
    }
    private static let maximumProvisionalInboundConnections =
        P2PInboundAdmissionPolicy.maximumConcurrentConnections
    private static let provisionalInboundTimeoutSeconds =
        P2PInboundAdmissionPolicy.deadlineSeconds(for: .awaitingFirstFrame)
    private struct ProvisionalInboundTimeoutOwner {
        let token: UUID
        let task: Task<Void, Never>
    }
    private struct ProvisionalInboundProcessingLease: Sendable, Equatable {
        let connectionIdentifier: ObjectIdentifier
        let token: UUID
    }
    nonisolated static let maximumDiscoveredDevices = 128
    nonisolated static let maximumHydrationTaskOwners = 128
    nonisolated static let maximumRouteIdentifiersPerDevice = 32
    nonisolated private static let maximumNetServiceResolveWaiters = maximumHydrationTaskOwners - 4
    private static let staleDiscoveryEvictionAge: TimeInterval = 30
    private static let discoveryCapacityLogInterval: TimeInterval = 5
    private static let unprotectedAdmissionBackoffSeconds: TimeInterval = 1
    private var inboundControlSessions: [UUID: InboundControlSession] = [:]
    private let incomingAudioChannelRegistry = P2PAudioIncomingChannelRegistry()

    /// Each advertised source requires its running consumer and local approval presenter.
    /// The callback retains its channel and performs account/playback admission separately.
    func installIncomingAudioChannelHandler(advertiseCapture: Bool = false,
        originalFileSupport: P2PAudioIncomingChannelRegistry.OriginalFileSupport = .unavailable,
        advertiseBluetoothOpus: Bool = false,
        advertiseFileOutputProgress: Bool = false, advertiseSystemPCM: Bool = false,
        _ handler: @escaping @Sendable (P2PAudioChannel) -> Void) throws -> UUID {
        let id = try incomingAudioChannelRegistry.install(advertiseCapture: advertiseCapture,
            originalFileSupport: originalFileSupport, advertiseBluetoothOpus: advertiseBluetoothOpus,
            advertiseFileOutputProgress: advertiseFileOutputProgress, advertiseSystemPCM: advertiseSystemPCM, handler)
        for session in inboundControlSessions.values { deliverIncomingAudioChannel(session.audioCarrier) }
        requestAudioReceiveCapabilityRefresh()
        return id
    }

    func removeIncomingAudioChannelHandler(ifOwnedBy id: UUID) {
        let previous = incomingAudioChannelRegistry.advertisedReceiveCapabilities
        incomingAudioChannelRegistry.remove(ifOwnedBy: id)
        if previous != incomingAudioChannelRegistry.advertisedReceiveCapabilities {
            requestAudioReceiveCapabilityRefresh()
        }
    }

    private func requestAudioReceiveCapabilityRefresh() {
        for connection in authenticatedConnections.values { connection.requestAudioReceiveCapabilityRefresh() }
        for session in inboundControlSessions.values { session.audioCapabilityRefresh?.request() }
    }

    private func deliverIncomingAudioChannel(_ carrier: P2PAudioCarrier) {
        do { try incomingAudioChannelRegistry.deliver(carrier) }
        catch P2PAudioTransportError.alreadyRegistered { return }
        catch {
            logger.error("Incoming audio channel registration failed: \(String(describing: error), privacy: .public)")
        }
    }
    private func deliverIncomingAudioOffer(_ message: AudioStreamingMessage, keys: SessionKeys, carrier: P2PAudioCarrier) {
        do {
            let delivered = try incomingAudioChannelRegistry.deliverIncomingOffer(message, keys: keys, carrier: carrier)
            if !delivered {
                logger.debug("Audio offer rejected: no installed incoming consumer")
            }
        } catch {
            logger.error("Incoming audio offer registration failed: \(String(describing: error), privacy: .public)")
        }
    }
    private var provisionalInboundConnections: [ObjectIdentifier: NWConnection] = [:]
    private var provisionalInboundTimeoutTasks: [ObjectIdentifier: ProvisionalInboundTimeoutOwner] = [:]
    struct DiscoveryHydrationRoute: Hashable, Sendable {
        let serviceName: String
        let serviceType: String
        let domain: String

        init(serviceName: String, serviceType: String, domain: String) {
            self.serviceName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.serviceType = serviceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.domain = normalizedDomain.isEmpty ? "local." : normalizedDomain
        }
    }

    struct DiscoveryHydrationTicket: Equatable, Sendable {
        let route: DiscoveryHydrationRoute
        let stableDeviceIdentity: String
        let serviceType: String
        let generation: UInt64
        let lifecycleToken: UUID
    }

    struct DiscoveryHydrationGenerationState: Sendable {
        private var lifecycleToken = UUID()
        private var nextGeneration: UInt64 = 0
        private var generationByRoute: [DiscoveryHydrationRoute: UInt64] = [:]

        mutating func issue(
            route: DiscoveryHydrationRoute,
            stableDeviceIdentity: String,
            serviceType: String
        ) -> DiscoveryHydrationTicket {
            let generation = advance(route: route)
            return DiscoveryHydrationTicket(
                route: route,
                stableDeviceIdentity: stableDeviceIdentity,
                serviceType: serviceType,
                generation: generation,
                lifecycleToken: lifecycleToken
            )
        }

        mutating func invalidate(route: DiscoveryHydrationRoute) {
            generationByRoute.removeValue(forKey: route)
        }

        mutating func invalidateAll() {
            lifecycleToken = UUID()
            nextGeneration = 0
            generationByRoute.removeAll(keepingCapacity: false)
        }

        mutating func retire(_ ticket: DiscoveryHydrationTicket) {
            guard ticket.lifecycleToken == lifecycleToken,
                  generationByRoute[ticket.route] == ticket.generation else {
                return
            }
            generationByRoute.removeValue(forKey: ticket.route)
        }

        func accepts(
            _ ticket: DiscoveryHydrationTicket,
            currentStableDeviceIdentity: String,
            hasService: Bool
        ) -> Bool {
            hasService
                && ticket.lifecycleToken == lifecycleToken
                && ticket.stableDeviceIdentity == currentStableDeviceIdentity
                && generationByRoute[ticket.route] == ticket.generation
        }

        private mutating func advance(route: DiscoveryHydrationRoute) -> UInt64 {
            if nextGeneration == UInt64.max {
                // A lifecycle token prevents a theoretical generation wrap
                // from making an ancient resolver result current again.
                lifecycleToken = UUID()
                nextGeneration = 0
                generationByRoute.removeAll(keepingCapacity: false)
            }
            nextGeneration += 1
            generationByRoute[route] = nextGeneration
            return nextGeneration
        }
    }

    enum DiscoveryCapacityPriority: Int, Comparable, Sendable {
        case compatibility = 0
        case skyBridge = 1
        case protected = 2

        static func < (lhs: DiscoveryCapacityPriority, rhs: DiscoveryCapacityPriority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct DiscoveryCapacityRecord: Equatable, Sendable {
        let id: UUID
        let priority: DiscoveryCapacityPriority
        let isProtected: Bool
    }

    enum DiscoveryCapacityDecision: Equatable, Sendable {
        case admit
        case evict(UUID)
        case reject
    }

    struct DiscoveryCapacityState: Sendable {
        private(set) var lastActivityByDeviceID: [UUID: Date] = [:]

        var trackedDeviceCount: Int {
            lastActivityByDeviceID.count
        }

        func isTracking(deviceID: UUID) -> Bool {
            lastActivityByDeviceID[deviceID] != nil
        }

        mutating func recordActivity(for deviceID: UUID, at date: Date) {
            lastActivityByDeviceID[deviceID] = date
        }

        mutating func remove(deviceID: UUID) {
            lastActivityByDeviceID.removeValue(forKey: deviceID)
        }

        mutating func retainOnly(deviceIDs: Set<UUID>) {
            lastActivityByDeviceID = lastActivityByDeviceID.filter { deviceIDs.contains($0.key) }
        }

        mutating func removeAll() {
            lastActivityByDeviceID.removeAll(keepingCapacity: false)
        }

        func admissionDecision(
            existing: [DiscoveryCapacityRecord],
            incomingPriority: DiscoveryCapacityPriority,
            incomingIsProtected: Bool,
            limit: Int,
            staleAfter: TimeInterval,
            now: Date
        ) -> DiscoveryCapacityDecision {
            guard existing.count >= max(1, limit) else { return .admit }

            let unprotected = existing.filter { !$0.isProtected }
            guard !unprotected.isEmpty else { return .reject }

            let eligible: [DiscoveryCapacityRecord]
            if incomingIsProtected {
                eligible = unprotected
            } else {
                let lowerPriority = unprotected.filter { $0.priority < incomingPriority }
                if !lowerPriority.isEmpty {
                    eligible = lowerPriority
                } else {
                    eligible = unprotected.filter { record in
                        guard let lastActivity = lastActivityByDeviceID[record.id] else { return false }
                        return now.timeIntervalSince(lastActivity) >= staleAfter
                    }
                }
            }

            guard let candidate = eligible.min(by: evictionOrder) else { return .reject }
            return .evict(candidate.id)
        }

        private func evictionOrder(
            _ lhs: DiscoveryCapacityRecord,
            _ rhs: DiscoveryCapacityRecord
        ) -> Bool {
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            let lhsActivity = lastActivityByDeviceID[lhs.id] ?? .distantPast
            let rhsActivity = lastActivityByDeviceID[rhs.id] ?? .distantPast
            if lhsActivity != rhsActivity {
                return lhsActivity < rhsActivity
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    struct BoundedRouteMergeResult: Equatable, Sendable {
        let identifiers: [String]
        let accepted: Bool
    }

    private struct NetServiceResolveTaskOwner {
        let token: UUID
        let ticket: DiscoveryHydrationTicket
        let task: Task<Void, Never>
    }
    private static let maximumTXTResolveCooldownEntries = 256
    private static let txtResolveCooldownRetentionSeconds: TimeInterval = 30
    private var txtResolveCooldown: [DiscoveryHydrationRoute: Date] = [:]
    private var netServiceResolveTasks: [DiscoveryHydrationRoute: NetServiceResolveTaskOwner] = [:]
    private var discoveryHydrationGenerationState = DiscoveryHydrationGenerationState()
    private var discoveryCapacityState = DiscoveryCapacityState()
    private var lastDiscoveryCapacityLogAt: Date?
    private var lastHydrationCapacityLogAt: Date?
    private var lastRouteCapacityLogAt: Date?
    private var unprotectedAdmissionBackoffUntil: Date?
    private var advertisingLifecycleGeneration: UInt64 = 0
    private var advertisingLifecycleTask: Task<Void, Error>?
    private let startupLifecycle = P2PStartupLifecycle()
    private enum AdvertisingLifecycleOperation {
        case starting
        case stopping
    }
    private var advertisingLifecycleOperation: AdvertisingLifecycleOperation?
    private static let discoveryReadinessTimeout: Duration = .seconds(10)
    private let outboundConnectionQueue = DispatchQueue(
        label: "com.skybridge.p2p.discovery.outbound-connection",
        qos: .utility
    )

 /// 服务类型瘦身策略 - 默认仅SkyBridge；兼容/调试模式可扩展
    private let allServiceTypes = [
        BonjourInteropContract.controlServiceType,
        BonjourInteropContract.fileTransferServiceType,
        BonjourInteropContract.remoteControlServiceType,
        "_companion-link._tcp",
        "_airplay._tcp",
        "_rdlink._tcp",
        "_sftp-ssh._tcp"
    ]
 /// 兼容模式与 companion-link 开关（默认关闭，正常用户场景仅SkyBridge）
    public var enableCompatibilityMode: Bool = false
    public var enableCompanionLink: Bool = false
    private func effectiveServiceTypes() -> [String] {
        var base = BonjourInteropContract.defaultDiscoveryServiceTypes
        if enableCompanionLink { base.append("_companion-link._tcp") }
        if enableCompatibilityMode {
            base.append(contentsOf: allServiceTypes.filter { !$0.hasPrefix("_skybridge") && !$0.hasPrefix("_companion-link") })
        }
        return base
    }

    private let serviceDomain = "local."

    private enum ConnectionSecurityPlan: String {
        case encryptedTLS = "tls"
        case plainTCP = "tcp"
    }

    public enum ConnectionRoutePreference: Sendable, Equatable {
        case automatic
        case preferUSB
        case managedRelayOnly
        case networkOnly
        case usbOnly(udid: String)
    }

    private var usbControlTargets: [String: DiscoveredDevice] = [:]

    public var connectedUSBControlDevices: [DiscoveredDevice] {
        usbControlTargets.values.filter {
            authenticatedConnection(to: $0)?.controlTransport == .usb
        }
    }

    /// Cable-bound targets precede discovery hints. One exact authenticated
    /// connection can have several discovery UUIDs, but remains one selectable
    /// connection. Unauthenticated hints are never merged by name or IP address.
    public var nearbyControlDevices: [DiscoveredDevice] {
        uniqueControlDeviceCandidates(connectedUSBControlDevices + discoveredDevices)
    }

    func uniqueControlDeviceCandidates(_ candidates: [DiscoveredDevice]) -> [DiscoveredDevice] {
        var seenDevices = Set<UUID>()
        var seenConnections = Set<UUID>()
        return candidates.filter { device in
            guard seenDevices.insert(device.id).inserted else { return false }
            guard let connection = authenticatedConnection(to: device) else { return true }
            return seenConnections.insert(connection.id).inserted
        }
    }

    public func usbControlTarget(peerID: String, expectedFingerprint: String, udid: String) throws -> DiscoveredDevice {
        let candidates = Set(PeerTrustLookup.lookupCandidates(for: peerID))
        let existing = (connectedUSBControlDevices + discoveredDevices).first { device in
            guard let identity = device.deviceId else { return false }
            return !Set(PeerTrustLookup.lookupCandidates(for: identity)).isDisjoint(with: candidates)
        }
        if let existing {
            if let fingerprint = Self.normalizedFingerprint(existing.pubKeyFP), fingerprint != expectedFingerprint {
                throw Self.protocolIdentityBindingFailure("USB selected peer fingerprint mismatch")
            }
            var selected = existing
            selected.pubKeyFP = expectedFingerprint
            return selected
        }
        return DiscoveredDevice(
            id: UUID(), name: "USB Apple device", ipv4: nil, ipv6: nil, platformName: "ios",
            services: [Self.controlServiceType], portMap: [:], connectionTypes: [.usb],
            uniqueIdentifier: "usb:\(udid)", deviceId: peerID, pubKeyFP: expectedFingerprint
        )
    }

    #if DEBUG || SKYBRIDGE_TESTING
    func testingReplaceAuthenticatedConnections(_ connections: [String: P2PConnection]) {
        authenticatedConnections = connections
    }
    #endif

    private static let controlServiceType = BonjourInteropContract.controlServiceType
    private static let controlAdvertisementOwner = "P2PDiscoveryService"

    public func activeAuthenticatedConnectionsForClassicTransfer() -> [P2PConnection] {
        authenticatedConnections.values.filter { $0.status == .authenticated }
    }

    /// Resolves the authenticated connection owned by this exact discovery
    /// target, rather than inferring success from the manager's global status.
    public func authenticatedConnection(to device: DiscoveredDevice) -> P2PConnection? {
        guard let connection = authenticatedConnections[stableConnectionKey(for: device)],
              connection.status == .authenticated else { return nil }
        return connection
    }

    /// An active USB session may be reused only for its exact bound cable and
    /// stable target. A different cable must run a fresh identity handshake.
    public func authenticatedUSBConnection(to device: DiscoveredDevice, udid: String) -> P2PConnection? {
        guard let bound = usbControlTargets[udid],
              stableConnectionKey(for: bound) == stableConnectionKey(for: device),
              let connection = authenticatedConnection(to: device),
              connection.controlTransport == .usb else { return nil }
        return connection
    }

    /// Retires only the observed outbound connection. A replacement installed
    /// while the caller awaited validation is not owned by this operation.
    public func retireAuthenticatedConnection(
        _ expected: P2PConnection, for device: DiscoveredDevice
    ) async throws {
        let key = stableConnectionKey(for: device)
        guard authenticatedConnections[key] === expected,
              outboundConnectionAttemptIds[key] == nil else {
            throw P2PDiscoveryError.connectionCancelled
        }
        authenticatedConnections.removeValue(forKey: key)
        let carrier = connections.removeValue(forKey: key)
        carrier?.stateUpdateHandler = nil
        carrier?.cancel()
        await expected.disconnectAndWait()
        try Task.checkCancellation()
        guard authenticatedConnections[key] == nil,
              connections[key] == nil,
              outboundConnectionAttemptIds[key] == nil else {
            throw P2PDiscoveryError.connectionCancelled
        }
        if connections.isEmpty && authenticatedConnections.isEmpty && inboundControlSessions.isEmpty {
            connectionStatus = .disconnected
        }
    }

    private static func normalizedInboundControlAliases(_ aliases: [String?]) -> Set<String> {
        aliases.reduce(into: Set<String>()) { result, raw in
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return }
            for candidate in PeerTrustLookup.lookupCandidates(for: raw) {
                let normalized = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalized.isEmpty else { continue }
                result.insert(normalized)
            }
        }
    }

    struct VerifiedLANReconnectPeer {
        let deviceId: String
        let authority: AuthenticatedRemoteAuthority

        func owns(_ binding: AuthenticatedHandshakePeerBinding) -> Bool {
            binding.authority == authority && authority.protocolPublicKey?.isEmpty == false &&
                binding.authenticatedRemoteSOAPeerId == PeerSessionArbiter.soaPeerId(from: deviceId)
        }
    }

    private struct VerifiedLANRefresh {
        let endpoint: NWEndpoint?
        let peer: VerifiedLANReconnectPeer
    }

    private func retireObservedInbound(for peer: VerifiedLANReconnectPeer,
                                       observed: [UUID: AuthenticatedHandshakePeerBinding]) async throws {
        let owners = observed.filter { peer.owns($0.value) }
        logger.notice("P2P reconnect stage=match-verified-inbound observed=\(observed.count, privacy: .public) matched=\(owners.count, privacy: .public)")
        guard owners.count <= 1 else { throw P2PDiscoveryError.targetAuthorityConflict }
        guard let (id, binding) = owners.first, let current = inboundControlSessions[id] else { return }
        guard current.peerBinding == binding, !NativeHandshakeConfiguration.isBusy else { throw P2PDiscoveryError.connectionCancelled }
        logger.notice("P2P reconnect stage=retire-verified-inbound result=started")
        await cancelInboundControlSessions(matching: [id])
        logger.notice("P2P reconnect stage=retire-verified-inbound result=complete")
    }

    private func upsertInboundControlSession(
        id: UUID,
        connection: NWConnection,
        aliases rawAliases: [String?],
        authenticatedAuthority: AuthenticatedRemoteAuthority?,
        peerBinding: AuthenticatedHandshakePeerBinding?
    ) {
        let aliases = Self.normalizedInboundControlAliases(rawAliases)
        guard !aliases.isEmpty else { return }

        guard var session = inboundControlSessions[id], session.connection === connection else { return }
        session.peerBinding = peerBinding
        session.aliases.formUnion(aliases)
        if let authenticatedAuthority {
            session.authenticatedAuthority = authenticatedAuthority
        }
        inboundControlSessions[id] = session
    }

    private func registerInboundControlSession(
        id: UUID,
        connection: NWConnection,
        classicTransferLifetime: ClassicTransferSessionRegistry.SessionLifetime,
        audioCarrier: P2PAudioCarrier
    ) {
        inboundControlSessions[id] = InboundControlSession(
            connection: connection,
            task: nil,
            aliases: [],
            authenticatedAuthority: nil,
            classicTransferLifetime: classicTransferLifetime,
            audioCarrier: audioCarrier,
            audioCapabilityRefresh: nil
        )
    }

    private func attachInboundControlSessionTask(
        _ task: Task<Void, Never>,
        id: UUID
    ) {
        guard var session = inboundControlSessions[id] else {
            task.cancel()
            return
        }
        session.task = task
        inboundControlSessions[id] = session
    }

    private func removeInboundControlSession(id: UUID) {
        if let session = inboundControlSessions.removeValue(forKey: id) {
            session.audioCapabilityRefresh?.retire()
            session.audioCarrier.finish()
            session.classicTransferLifetime.invalidate()
        }
    }

    private func cancelInboundControlSessions(
        matching sessionIDs: Set<UUID>? = nil
    ) async {
        let selected = inboundControlSessions.filter { id, _ in
            sessionIDs?.contains(id) ?? true
        }
        guard !selected.isEmpty else { return }

        // Remove ownership before cancellation so repeated stop/disconnect calls
        // are idempotent and a session defer cannot race a second cancellation.
        for id in selected.keys {
            inboundControlSessions.removeValue(forKey: id)
        }
        for session in selected.values {
            session.audioCapabilityRefresh?.retire()
            session.audioCarrier.finish()
            session.classicTransferLifetime.invalidate()
            session.task?.cancel()
            session.connection.cancel()
        }
        for session in selected.values {
            await session.task?.value
        }
    }

    private func cancelInboundControlSessionsWithoutWaiting() {
        let sessions = Array(inboundControlSessions.values)
        inboundControlSessions.removeAll(keepingCapacity: false)
        for session in sessions {
            session.audioCapabilityRefresh?.retire()
            session.audioCarrier.finish()
            session.classicTransferLifetime.invalidate()
            session.task?.cancel()
            session.connection.cancel()
        }
    }

    private func cancelInboundControlSessionsWithoutWaiting(
        matching sessionIDs: Set<UUID>
    ) {
        guard !sessionIDs.isEmpty else { return }
        let sessions = sessionIDs.compactMap { inboundControlSessions.removeValue(forKey: $0) }
        for session in sessions {
            session.audioCapabilityRefresh?.retire()
            session.audioCarrier.finish()
            session.classicTransferLifetime.invalidate()
            session.task?.cancel()
            session.connection.cancel()
        }
    }

    private func registerProvisionalInboundConnection(_ connection: NWConnection) -> Bool {
        let identifier = ObjectIdentifier(connection)
        if provisionalInboundConnections[identifier] != nil {
            return true
        }
        let endpointKey = Self.inboundAdmissionEndpointKey(connection.endpoint)
        let endpointCount = provisionalInboundConnections.values.reduce(into: 0) {
            count,
            existing in
            if Self.inboundAdmissionEndpointKey(existing.endpoint) == endpointKey {
                count += 1
            }
        }
        guard provisionalInboundConnections.count < Self.maximumProvisionalInboundConnections,
              endpointCount
                < P2PInboundAdmissionPolicy.maximumConcurrentConnectionsPerRemoteEndpoint else {
            logger.error(
                "❌ 拒绝过量入站 P2P 控制连接: globalLimit=\(Self.maximumProvisionalInboundConnections, privacy: .public) endpointLimit=\(P2PInboundAdmissionPolicy.maximumConcurrentConnectionsPerRemoteEndpoint, privacy: .public)"
            )
            connection.cancel()
            return false
        }

        provisionalInboundConnections[identifier] = connection
        _ = armProvisionalInboundTimeout(
            for: connection,
            stage: .awaitingFirstFrame,
            timeoutSeconds: Self.provisionalInboundTimeoutSeconds
        )
        return true
    }

    nonisolated private static func inboundAdmissionEndpointKey(
        _ endpoint: NWEndpoint
    ) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            var value = String(describing: host)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if value.hasPrefix("[") && value.hasSuffix("]") {
                value = String(value.dropFirst().dropLast())
            }
            if let scope = value.firstIndex(of: "%") {
                value = String(value[..<scope])
            }
            return "host:\(value)"
        case .service(let name, let type, let domain, _):
            return "service:\(name.lowercased())|\(type.lowercased())|\(domain.lowercased())"
        default:
            return "endpoint:\(endpoint.debugDescription.lowercased())"
        }
    }

    private func armProvisionalInboundTimeout(
        for connection: NWConnection,
        stage: P2PInboundAdmissionStage,
        timeoutSeconds: TimeInterval
    ) -> ProvisionalInboundProcessingLease {
        let identifier = ObjectIdentifier(connection)
        let token = UUID()
        let timeoutTask = Task { @MainActor [weak self, weak connection] in
            do {
                try await Task.sleep(for: .seconds(timeoutSeconds))
            } catch {
                return
            }
            guard let self,
                  let connection,
                  self.provisionalInboundTimeoutTasks[identifier]?.token == token,
                  self.provisionalInboundConnections[identifier] != nil else {
                return
            }
            // Keep the admission slot until the exact handler exits. Removing
            // it here would bound sockets but allow cancelled Keychain/PQC/UI
            // tasks to accumulate outside the 32-connection limit.
            self.provisionalInboundTimeoutTasks.removeValue(forKey: identifier)
            switch stage {
            case .awaitingFirstFrame:
                self.logger.error(
                    "❌ 入站 P2P 控制连接首个有效协议帧超时: seconds=\(Int(timeoutSeconds), privacy: .public)"
                )
            case .bootstrapCrypto:
                self.logger.error(
                    "❌ 入站 P2P 控制连接 bootstrap 加密处理超时: seconds=\(Int(timeoutSeconds), privacy: .public)"
                )
            case .protocolIdentityConfirmation:
                self.logger.error(
                    "❌ 入站 P2P 控制连接 PIB 确认处理超时: seconds=\(Int(timeoutSeconds), privacy: .public)"
                )
            case .initialHandshake:
                self.logger.error(
                    "❌ 入站 P2P 控制连接初始握手处理超时: seconds=\(Int(timeoutSeconds), privacy: .public)"
                )
            }
            self.inboundControlSessions.first(where: {
                ObjectIdentifier($0.value.connection) == identifier
            })?.value.task?.cancel()
            connection.cancel()
        }
        provisionalInboundTimeoutTasks[identifier] = ProvisionalInboundTimeoutOwner(
            token: token,
            task: timeoutTask
        )
        return ProvisionalInboundProcessingLease(
            connectionIdentifier: identifier,
            token: token
        )
    }

    /// A recognized bootstrap request or MessageA no longer consumes the
    /// peer-first-frame budget, but it must retain the bounded admission slot
    /// while local signing or handshake initialization is in progress.
    private func beginProcessingProvisionalInboundConnection(
        _ connection: NWConnection,
        stage: P2PInboundAdmissionStage,
        protocolIdentityConfirmationResponseBudgetSeconds: TimeInterval =
            P2PInboundAdmissionPolicy.defaultProtocolIdentityConfirmationResponseBudgetSeconds
    ) -> ProvisionalInboundProcessingLease? {
        let identifier = ObjectIdentifier(connection)
        guard provisionalInboundConnections[identifier] != nil,
              provisionalInboundTimeoutTasks[identifier] != nil else {
            return nil
        }
        provisionalInboundTimeoutTasks.removeValue(forKey: identifier)?.task.cancel()
        return armProvisionalInboundTimeout(
            for: connection,
            stage: stage,
            timeoutSeconds: P2PInboundAdmissionPolicy.deadlineSeconds(
                for: stage,
                protocolIdentityConfirmationResponseBudgetSeconds:
                    protocolIdentityConfirmationResponseBudgetSeconds
            )
        )
    }

    private func isCurrentProvisionalInboundProcessingLease(
        _ lease: ProvisionalInboundProcessingLease,
        for connection: NWConnection
    ) -> Bool {
        let identifier = ObjectIdentifier(connection)
        return identifier == lease.connectionIdentifier
            && provisionalInboundConnections[identifier] != nil
            && provisionalInboundTimeoutTasks[identifier]?.token == lease.token
    }

    @discardableResult
    private func finishProvisionalInboundConnection(
        _ connection: NWConnection,
        ifOwnedBy lease: ProvisionalInboundProcessingLease
    ) -> Bool {
        guard isCurrentProvisionalInboundProcessingLease(lease, for: connection) else {
            return false
        }
        finishProvisionalInboundConnection(connection)
        return true
    }

    private func finishProvisionalInboundConnection(_ connection: NWConnection) {
        let identifier = ObjectIdentifier(connection)
        provisionalInboundConnections.removeValue(forKey: identifier)
        provisionalInboundTimeoutTasks.removeValue(forKey: identifier)?.task.cancel()
    }

    private func cancelAllProvisionalInboundConnections() {
        let connections = Array(provisionalInboundConnections.values)
        let connectionIdentifiers = Set(connections.map(ObjectIdentifier.init))
        let tasks = provisionalInboundTimeoutTasks.values.map(\.task)
        let handlerTasks = inboundControlSessions.values.compactMap { session in
            connectionIdentifiers.contains(ObjectIdentifier(session.connection))
                ? session.task
                : nil
        }
        provisionalInboundConnections.removeAll(keepingCapacity: false)
        provisionalInboundTimeoutTasks.removeAll(keepingCapacity: false)
        tasks.forEach { $0.cancel() }
        handlerTasks.forEach { $0.cancel() }
        connections.forEach { $0.cancel() }
    }

    private enum InterfacePreference: String {
        case automatic
        case wiredEthernetOnly
    }

    struct SmokeConnectionPathClassification: Equatable, Sendable {
        let routeClass: String
        let attached: Bool
        let linkLocal: Bool
    }

    final class NetServiceResolvePermitWaiter: @unchecked Sendable {
        private enum Completion {
            case succeeded
            case cancelled
        }

        private struct State {
            var continuation: CheckedContinuation<Void, Error>?
            var completion: Completion?
        }

        let id: UUID
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(id: UUID = UUID()) {
            self.id = id
        }

        /// Installs the continuation exactly once. Cancellation may race ahead
        /// of installation, so a completed waiter resumes the newly installed
        /// continuation immediately instead of entering the actor queue.
        @discardableResult
        func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            let completion = state.withLock { state -> Completion? in
                guard let completion = state.completion else {
                    state.continuation = continuation
                    return nil
                }
                return completion
            }

            switch completion {
            case nil:
                return true
            case .succeeded:
                continuation.resume()
                return false
            case .cancelled:
                continuation.resume(throwing: CancellationError())
                return false
            }
        }

        /// Returns true only when this call won the single-completion race.
        @discardableResult
        func resumeSuccess() -> Bool {
            let continuation = state.withLock { state -> CheckedContinuation<Void, Error>? in
                guard state.completion == nil else { return nil }
                state.completion = .succeeded
                defer { state.continuation = nil }
                return state.continuation
            }
            guard let continuation else { return false }
            continuation.resume()
            return true
        }

        /// Cancellation is synchronous so process/lifecycle teardown cannot
        /// deallocate a queued checked continuation before an actor cleanup
        /// task gets scheduled.
        @discardableResult
        func cancel() -> Bool {
            let transition = state.withLock { state -> (Bool, CheckedContinuation<Void, Error>?) in
                guard state.completion == nil else { return (false, nil) }
                state.completion = .cancelled
                defer { state.continuation = nil }
                return (true, state.continuation)
            }
            transition.1?.resume(throwing: CancellationError())
            return transition.0
        }
    }

    actor NetServiceResolveLimiter {
        enum PermitError: Error {
            case queueFull
        }

        struct Snapshot: Equatable, Sendable {
            let inFlight: Int
            let waiting: Int
        }

        private let limit: Int
        private let maximumWaiters: Int
        private var inFlight = 0
        private var waiters: [NetServiceResolvePermitWaiter] = []

        init(limit: Int, maximumWaiters: Int = 64) {
            self.limit = max(1, limit)
            self.maximumWaiters = max(1, maximumWaiters)
        }

        func withPermit<T: Sendable>(
            _ operation: @Sendable () async throws -> T
        ) async throws -> T {
            try await acquire()
            defer { release() }
            try Task.checkCancellation()
            return try await operation()
        }

        func snapshot() -> Snapshot {
            Snapshot(inFlight: inFlight, waiting: waiters.count)
        }

        private func acquire() async throws {
            try Task.checkCancellation()
            if inFlight < limit {
                inFlight += 1
                return
            }

            guard waiters.count < maximumWaiters else {
                throw PermitError.queueFull
            }
            let waiter = NetServiceResolvePermitWaiter()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if waiter.install(continuation) {
                        waiters.append(waiter)
                    }
                }
            } onCancel: {
                waiter.cancel()
                Task { await self.removeWaiter(id: waiter.id) }
            }
        }

        private func release() {
            while !waiters.isEmpty {
                let waiter = waiters.removeFirst()
                if waiter.resumeSuccess() {
                    // Direct permit handoff: the resumed waiter already owns
                    // this in-flight slot and must not increment the counter.
                    return
                }
            }
            inFlight = max(0, inFlight - 1)
        }

        private func removeWaiter(id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            waiters.remove(at: index)
        }
    }

    private struct NetServiceResolvedEndpoint: Sendable {
        let port: Int
        let ipv4: String?
        let ipv6: String?
    }

    private struct LocalInterfaceCacheEntry: Sendable {
        let addresses: Set<String>
        let updatedAt: Date
    }

    private enum NetServiceResolveError: LocalizedError {
        case resolveFailed([String: NSNumber])

        var errorDescription: String? {
            switch self {
            case .resolveFailed(let info):
                return "NetService 解析失败: \(info)"
            }
        }
    }

    private final class NetServiceResolveContext: NSObject, NetServiceDelegate, @unchecked Sendable {
        private let resumed = OSAllocatedUnfairLock(initialState: false)
        private let continuation: CheckedContinuation<NetServiceResolvedEndpoint, Error>
        private let service: NetService
        private let timeoutSeconds: TimeInterval
        private var timeoutTask: Task<Void, Never>?
        private var selfRetain: NetServiceResolveContext?

        init(
            service: NetService,
            timeoutSeconds: TimeInterval,
            continuation: CheckedContinuation<NetServiceResolvedEndpoint, Error>
        ) {
            self.service = service
            self.timeoutSeconds = timeoutSeconds
            self.continuation = continuation
            super.init()
            self.selfRetain = self
        }

        func start() {
            service.delegate = self
            service.schedule(in: .main, forMode: .common)
            service.resolve(withTimeout: timeoutSeconds)

            timeoutTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await Task.sleep(for: .seconds(timeoutSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self.finish(.failure(P2PDiscoveryError.timeout))
            }
        }

        func netServiceDidResolveAddress(_ sender: NetService) {
            let port = max(0, sender.port)
            var foundIPv4: String?
            var foundIPv6: String?

            if let addresses = sender.addresses {
                for data in addresses {
                    let address = P2P_ExtractIPAddress(from: data)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard !address.isEmpty, address != "未知地址" else { continue }
                    if address.contains("."), !address.hasPrefix("169.254"), !address.hasPrefix("127."), foundIPv4 == nil {
                        foundIPv4 = address
                    } else if address.contains(":"), !address.hasPrefix("fe80:"), foundIPv6 == nil {
                        foundIPv6 = address
                    }
                }
            }

            finish(.success(NetServiceResolvedEndpoint(port: port, ipv4: foundIPv4, ipv6: foundIPv6)))
        }

        func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) {
            finish(.failure(NetServiceResolveError.resolveFailed(errorDict)))
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<NetServiceResolvedEndpoint, Error>) {
            let shouldResume = resumed.withLock { state -> Bool in
                guard !state else { return false }
                state = true
                return true
            }
            guard shouldResume else { return }

            // Resume synchronously. In particular, task cancellation must not
            // depend on a subsequently scheduled MainActor cleanup task: the
            // process may already be terminating and checked continuations
            // must retain single, deterministic ownership at that boundary.
            switch result {
            case .success(let resolved):
                continuation.resume(returning: resolved)
            case .failure(let error):
                continuation.resume(throwing: error)
            }

            Task { @MainActor [self] in
                timeoutTask?.cancel()
                timeoutTask = nil
                service.stop()
                service.delegate = nil
                service.remove(from: .main, forMode: .common)
                selfRetain = nil
            }
        }
    }

    private final class NetServiceResolveCancellationHandle: @unchecked Sendable {
        private struct State {
            var context: NetServiceResolveContext?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        @discardableResult
        func install(_ context: NetServiceResolveContext) -> Bool {
            let wasCancelled = state.withLock { state -> Bool in
                state.context = context
                return state.cancelled
            }
            if wasCancelled {
                context.cancel()
                return false
            }
            return true
        }

        func cancel() {
            let context = state.withLock { state -> NetServiceResolveContext? in
                state.cancelled = true
                return state.context
            }
            context?.cancel()
        }
    }

    private final class WaitForConnectionContext: @unchecked Sendable {
        private let resumed = OSAllocatedUnfairLock(initialState: false)
        private let waitingReported = OSAllocatedUnfairLock(initialState: false)
        private let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?

        init(continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func complete(
            _ result: Result<Void, Error>,
            beforeResume: () -> Void = {}
        ) {
            let shouldResume = resumed.withLock { isResumed -> Bool in
                guard !isResumed else { return false }
                isResumed = true
                return true
            }
            guard shouldResume else { return }
            timeoutTask?.cancel()
            timeoutTask = nil
            beforeResume()
            switch result {
            case .success:
                continuation.resume()
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }

        func shouldReportWaiting() -> Bool {
            waitingReported.withLock { didReport -> Bool in
                guard !didReport else { return false }
                didReport = true
                return true
            }
        }
    }

    private final class ConnectionWaitCancellationHandle: @unchecked Sendable {
        private struct State {
            var context: WaitForConnectionContext?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func install(_ context: WaitForConnectionContext, connection: NWConnection) {
            let wasCancelled = state.withLock { state -> Bool in
                state.context = context
                return state.cancelled
            }
            if wasCancelled {
                connection.stateUpdateHandler = nil
                connection.cancel()
                context.complete(.failure(CancellationError()))
            }
        }

        func cancel(connection: NWConnection) {
            let context = state.withLock { state -> WaitForConnectionContext? in
                state.cancelled = true
                return state.context
            }
            connection.stateUpdateHandler = nil
            connection.cancel()
            context?.complete(.failure(CancellationError()))
        }
    }

    private final class SendContentContext: @unchecked Sendable {
        private let resumed = OSAllocatedUnfairLock(initialState: false)
        private let continuation: CheckedContinuation<Void, Error>
        private let connection: NWConnection
        var timeoutTask: Task<Void, Never>?

        init(continuation: CheckedContinuation<Void, Error>, connection: NWConnection) {
            self.continuation = continuation
            self.connection = connection
        }

        func cancelConnection() {
            connection.cancel()
        }

        func complete(_ result: Result<Void, Error>) {
            let shouldResume = resumed.withLock { isResumed -> Bool in
                guard !isResumed else { return false }
                isResumed = true
                return true
            }
            guard shouldResume else { return }
            timeoutTask?.cancel()
            timeoutTask = nil
            switch result {
            case .success:
                continuation.resume()
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private final class SendContentCancellationHandle: @unchecked Sendable {
        private struct State {
            var context: SendContentContext?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func install(_ context: SendContentContext) {
            let wasCancelled = state.withLock { state -> Bool in
                state.context = context
                return state.cancelled
            }
            if wasCancelled {
                context.cancelConnection()
                context.complete(.failure(CancellationError()))
            }
        }

        func cancel(connection: NWConnection) {
            let context = state.withLock { state -> SendContentContext? in
                state.cancelled = true
                return state.context
            }
            connection.cancel()
            context?.complete(.failure(CancellationError()))
        }
    }

    private let netServiceResolveLimiter = NetServiceResolveLimiter(
        limit: 4,
        maximumWaiters: maximumNetServiceResolveWaiters
    )
    private var localInterfaceCacheEntry: LocalInterfaceCacheEntry?
    private let localInterfaceCacheTTL: TimeInterval = 8
    private var trustInvalidationCancellables = Set<AnyCancellable>()

 // MARK: - 初始化

    public init() {
        super.init(category: "DeviceDiscoveryManager")
        $discoveredDevices
            .map { $0.map { Self.mapToP2PDevice($0) } }
            .assign(to: &self.$p2pDevices)
        TrustSyncService.shared.trustInvalidationPublisher
            .sink { [weak self] event in
                MainActor.assumeIsolated { [weak self] in
                    self?.handleTrustInvalidation(event)
                }
            }
            .store(in: &trustInvalidationCancellables)
    }

    private func handleTrustInvalidation(_ event: TrustInvalidationEvent) {
        #if os(macOS)
        androidUSBStorage?.invalidateTrust(event)
        #endif
        let authenticatedTargets = authenticatedConnections.compactMap {
            key,
            connection -> (String, P2PConnection)? in
            connection.matchesTrustInvalidation(event) ? (key, connection) : nil
        }
        for (key, connection) in authenticatedTargets {
            // Dictionary object identity is the owner capability. A stale
            // invalidation snapshot may never detach a replacement that reused
            // the same route key.
            guard authenticatedConnections[key] === connection else { continue }
            authenticatedConnections.removeValue(forKey: key)
            connection.disconnect()
            if let transport = connections[key] {
                transport.stateUpdateHandler = nil
                transport.cancel()
                connections.removeValue(forKey: key)
            }
            outboundConnectionAttemptIds.removeValue(forKey: key)
        }

        let inboundTargets = Set<UUID>(inboundControlSessions.compactMap { id, session in
            guard let authority = session.authenticatedAuthority,
                  event.matches(authority: authority) else {
                return nil
            }
            return id
        })
        cancelInboundControlSessionsWithoutWaiting(matching: inboundTargets)

        if connections.isEmpty,
           authenticatedConnections.isEmpty,
           inboundControlSessions.isEmpty,
           activeInboundSessions == 0 {
            connectionStatus = .disconnected
        }
    }

 // MARK: - BaseManager 重写

 /// 执行设备发现管理器的初始化逻辑
    public override func performInitialization() async {
        await super.performInitialization()
        logger.info("✅ 设备发现管理器初始化完成")
    }

    /// 启动设备发现管理器
    public override func performStart() async throws {
        logger.info("🚀 启动设备发现服务")
        _ = beginScanningIfNeeded()
        do {
            try await reconcileAdvertisingHealth()
        } catch {
            let startupError = error
            await performStop()
            throw startupError
        }
    }

 /// 停止设备发现管理器
    public override func performStop() async {
        #if os(macOS)
        androidUSBStorage?.stop()
        #endif
        logger.info("🛑 停止设备发现服务")
        acceptingInboundControlConnections = false
        outboundConnectionAttemptIds.removeAll(keepingCapacity: false)
        connections.values.forEach { connection in
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        connections.removeAll(keepingCapacity: false)
        authenticatedConnections.values.forEach { $0.disconnect() }
        authenticatedConnections.removeAll(keepingCapacity: false)
        stopScanning()
        stopAdvertising()
        if let advertisingLifecycleTask {
            do {
                try await advertisingLifecycleTask.value
            } catch is CancellationError {
                logger.debug("ℹ️ P2P 广播停止任务被后继生命周期取代")
            } catch {
                logger.error("❌ 等待 P2P 广播停止失败: \(error.localizedDescription)")
            }
        }
        await cancelInboundControlSessions()
        #if os(macOS)
        await androidUSBStorage?.stopAndObserve()
        #endif
    }

 /// 清理资源
    public override func cleanup() {
        #if os(macOS)
        androidUSBStorage?.stop()
        #endif
        super.cleanup()

 // 清理发现的设备
        discoveredDevices.removeAll()
        resetDiscoveryCapacityState()
        connectionStatus = .disconnected
        activeInboundSessions = 0
        isScanning = false
        acceptingInboundControlConnections = false

 // 清理网络连接
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        outboundConnectionAttemptIds.removeAll(keepingCapacity: false)
        authenticatedConnections.values.forEach { $0.disconnect() }
        authenticatedConnections.removeAll()
        cancelInboundControlSessionsWithoutWaiting()
        cancelAllProvisionalInboundConnections()
        cancelNetServiceResolveTasks()

 // 停止 Bonjour 浏览 / 广播
        invalidateBrowserLifecycle()
        listener?.cancel()
        listener = nil
        stopAdvertising()
    }

 // MARK: - 公共方法（扫描 / 连接）

    /// 启动完整的 P2P 发现生命周期。
    ///
    /// 返回成功严格表示 BaseManager 已 active、Bonjour 浏览器已安装，
    /// 且 `_skybridge._tcp` 由本服务持有并处于可连接状态。
    public func ensureStartedAndScanning() async throws {
        if startupLifecycle.state == .running {
            // Browser-only UI controls may intentionally stop scanning while
            // the app-wide advertisement remains active. Reconcile that known
            // running-state drift through the same readiness operation rather
            // than returning from the lifecycle gate with a stale Boolean.
            try await startManagerAndEnsureReadiness()
            return
        }

        try await startupLifecycle.ensureStarted(
            operation: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.startManagerAndEnsureReadiness()
            },
            commit: {},
            rollback: { [weak self] in
                await self?.rollbackManagedStartupIfNeeded()
            }
        )
        try await validateManagedReadiness()
    }

    private func startManagerAndEnsureReadiness() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.discoveryReadinessTimeout)

        readinessLoop: while true {
            try Task.checkCancellation()
            let action = P2PDiscoveryReadinessPolicy.action(
                isInitialized: isInitialized,
                status: status,
                isScanning: isScanning
            )
            switch action {
            case .waitForInitialization, .waitForManagerStart:
                guard clock.now < deadline else {
                    throw action == .waitForInitialization
                        ? ManagerError.notInitialized
                        : ManagerError.operationTimeout
                }
                try await Task.sleep(for: .milliseconds(25))
            case .startManager:
                try await start()
            case .resumeScanning:
                _ = beginScanningIfNeeded()
            case .ready:
                break readinessLoop
            case .rejectStopping:
                throw ManagerError.invalidState("P2P 发现服务正在停止")
            }
        }

        try await reconcileAdvertisingHealth()
        try await validateManagedReadiness()
    }

    private func validateManagedReadiness() async throws {
        try Task.checkCancellation()
        guard status.isActive, isScanning else {
            throw ManagerError.invalidState("P2P 发现服务尚未进入 active scanning 状态")
        }

        let snapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(
            for: Self.controlServiceType
        )
        try Task.checkCancellation()
        guard snapshot.isOwned(by: Self.controlAdvertisementOwner),
              snapshot.isConnectable else {
            throw ManagerError.invalidState("P2P 广播未由发现服务持有或尚不可连接")
        }
        isAdvertising = true
    }

    private func rollbackManagedStartupIfNeeded() async {
        guard isScanning
                || isAdvertising
                || advertisingLifecycleTask != nil
                || acceptingInboundControlConnections else {
            return
        }
        await performStop()
    }

    /// 同步 UI 开关仅控制 Bonjour 浏览，不启动 BaseManager，也不承诺广播成功。
    public func startBrowsing() {
        guard isInitialized else {
            logger.error("❌ P2P 浏览尚未初始化；完整启动必须调用 ensureStartedAndScanning()")
            return
        }
        _ = beginScanningIfNeeded()
    }

    @available(*, deprecated, message: "Use startBrowsing() for browser-only UI control or ensureStartedAndScanning() for managed startup")
    public func startScanning() {
        startBrowsing()
    }

    @discardableResult
    private func beginScanningIfNeeded() -> Bool {
        guard !isScanning else {
            logger.debug("startScanning() 忽略：已经在扫描中")
            return false
        }

        let selected = effectiveServiceTypes()
        logger.info("🔍 开始扫描设备（Bonjour，服务类型：\(selected)）")
        isScanning = true
        isDiscovering = true
        acceptingInboundControlConnections = true
        startBrowsers(for: selected)
        return true
    }

    private func startBrowsers(for selected: [String]) {
        replaceBrowserGeneration(serviceTypes: Set(selected))
    }

    private func replaceBrowserGeneration(serviceTypes: Set<String>) {
        // Invalidate ownership before cancelling old browsers. Network.framework
        // may enqueue a late result/cancel callback while cancellation is in flight.
        let newLeases = browserLifecycleState.beginScanning(serviceTypes: serviceTypes)
        let oldRuntimeLeases = Array(browserRuntimeLeases.values)
        let oldRestartOwners = Array(browserRestartTaskOwners.values)
        browserRuntimeLeases.removeAll(keepingCapacity: false)
        browserRestartTaskOwners.removeAll(keepingCapacity: false)
        browserResultSnapshots.removeAll(keepingCapacity: false)
        cancelNetServiceResolveTasks()

        oldRestartOwners.forEach { $0.task.cancel() }
        oldRuntimeLeases.forEach { runtimeLease in
            runtimeLease.browser.stateUpdateHandler = nil
            runtimeLease.browser.browseResultsChangedHandler = nil
            runtimeLease.browser.cancel()
        }
        newLeases.forEach { installBrowser(for: $0) }
        updateBrowserDiscoveryActivity()
    }

    private func installBrowser(for lease: P2PBrowserLeaseIdentity) {
        guard browserLifecycleState.accepts(lease) else { return }

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: lease.serviceType,
            domain: serviceDomain
        )
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: parameters)

        browser.stateUpdateHandler = { [weak self, lease] state in
            Task { @MainActor [weak self] in
                self?.handleBrowserStateUpdate(state, lease: lease)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, lease] results, changes in
            Task { @MainActor [weak self] in
                await self?.handleBrowseResultsChanged(
                    results: results,
                    changes: changes,
                    lease: lease
                )
            }
        }

        browserRuntimeLeases[lease.serviceType] = BrowserRuntimeLease(
            identity: lease,
            browser: browser
        )
        browser.start(queue: .global(qos: .utility))
        logger.debug(
            "  ✅ 启动浏览器: \(lease.serviceType) generation=\(lease.scanGeneration, privacy: .public)"
        )
    }

 /// 同步启动出站浏览，供 UI 开关使用；不承诺完整 manager/advertising 就绪。
    public func startDiscovery() {
        startBrowsing()
    }

    /// 停止出站发现浏览；常驻入站广播由服务生命周期独立管理。
    public func stopDiscovery() {
        stopScanning()
    }

    public func applyDiscoverySettings(
        compatibilityMode: Bool,
        companionLink: Bool
    ) {
        let previousDesired = Set(effectiveServiceTypes())
        enableCompatibilityMode = compatibilityMode
        enableCompanionLink = companionLink
        let desired = Set(effectiveServiceTypes())
        guard desired != previousDesired || desired != browserLifecycleState.configuredServiceTypes else {
            return
        }

        logger.info("🔄 P2P 发现设置已实时应用: compatibility=\(compatibilityMode) companionLink=\(companionLink) serviceTypes=\(desired.sorted())")
        guard isScanning else { return }

        replaceBrowserGeneration(serviceTypes: desired)
    }

 /// 刷新设备列表（重启扫描）
    public func refreshDevices() async {
        // Rotate only browser leases. The listener, authenticated connections,
        // and advertising lifecycle stay intact, so refresh cannot interrupt a
        // handshake/transfer. Generation invalidation rejects all late results.
        logger.info("🔄 刷新设备列表（轮换浏览器，不停止连接/广播）")
        if isScanning {
            replaceBrowserGeneration(serviceTypes: Set(effectiveServiceTypes()))
        }
        discoveredDevices.removeAll()
        resetDiscoveryCapacityState()
        txtResolveCooldown.removeAll()
        cancelNetServiceResolveTasks()
        if connections.isEmpty && authenticatedConnections.isEmpty {
            connectionStatus = .disconnected
        }
        // Ensure advertising is on while scanning.
        if isScanning, !isAdvertising {
            do {
                try await startAdvertising()
            } catch {
                isAdvertising = false
                logger.error("❌ P2P 广播健康恢复失败: \(error.localizedDescription)")
            }
        }
    }

    /// 停止扫描设备
    public func stopScanning() {
        cancelNetServiceResolveTasks()
        txtResolveCooldown.removeAll(keepingCapacity: false)
        discoveredDevices.removeAll(keepingCapacity: false)
        resetDiscoveryCapacityState()
        if isScanning {
            logger.info("⏹️ 停止扫描设备")
        }
        isScanning = false
        isDiscovering = false
        invalidateBrowserLifecycle()

        if connections.isEmpty && authenticatedConnections.isEmpty {
            connectionStatus = .disconnected
        }

    }

    #if os(macOS)
    func reserveAndroidUSBAttempt(for device: DiscoveredDevice, id: UUID) {
        outboundConnectionAttemptIds[stableConnectionKey(for: device)] = id
    }

    func prepareSelectedAndroidUSBPeer(_ device: DiscoveredDevice, attempt: UUID) async throws {
        let key = stableConnectionKey(for: device)
        try requireAndroidUSBAttempt(device, attempt: attempt)
        guard let peer = device.deviceId, let expected = Self.normalizedFingerprint(device.pubKeyFP) else {
            throw AndroidUSBConnectionError.invalidPeer
        }
        let pins = await DefaultHandshakeTrustProvider().currentPathTrustedFingerprints(for: peer)
        try requireAndroidUSBAttempt(device, attempt: attempt)
        guard pins.contains(expected) else { throw HandshakeConfigurationError.peerUntrusted }
        if let old = authenticatedConnections.removeValue(forKey: key) { await old.disconnectAndWait() }
        try requireAndroidUSBAttempt(device, attempt: attempt)
        if let old = connections.removeValue(forKey: key) { old.stateUpdateHandler = nil; old.cancel() }
        connectionStatus = .connecting
    }

    private func requireAndroidUSBAttempt(_ device: DiscoveredDevice, attempt: UUID) throws {
        try Task.checkCancellation()
        guard outboundConnectionAttemptIds[stableConnectionKey(for: device)] == attempt else { throw CancellationError() }
    }

    func finishAndroidUSBAttempt(for device: DiscoveredDevice, id: UUID) {
        let key = stableConnectionKey(for: device)
        if outboundConnectionAttemptIds[key] == id { outboundConnectionAttemptIds.removeValue(forKey: key) }
    }

    func makeAndroidUSBConnection(for device: DiscoveredDevice, frames: USBHostControlFrameTransport,
                                  attachmentNonce: UUID, fileConnection: USBHostMultiplexConnection? = nil) -> P2PConnection {
        let route = "usb-android:\(attachmentNonce.uuidString.lowercased())"
        let peer = P2PDevice(id: Self.handshakeDeviceIdentifier(for: device), name: device.name,
            type: P2PDeviceType.remoteType(platformName: device.platformName, modelName: device.modelName),
            address: route, port: 0, osVersion: device.osVersion ?? "", capabilities: device.services,
            publicKey: Data(), lastSeen: Date(), endpoints: [route], lastMessageTimestamp: nil,
            isVerified: false, verificationFailedReason: nil, persistentDeviceId: device.deviceId,
            pubKeyFingerprint: device.pubKeyFP, macAddresses: nil)
        return P2PConnection(device: peer, usbControl: frames, incomingAudioRegistry: incomingAudioChannelRegistry,
            fileConnection: fileConnection)
    }

    func publishAndroidUSBConnection(_ connection: P2PConnection, for device: DiscoveredDevice,
                                      attempt: UUID, expectedPeer: AndroidUSBSelectedPeer) throws {
        try requireAndroidUSBAttempt(device, attempt: attempt)
        guard connection.status == .authenticated, connection.negotiatedPQC == true,
              connection.matchesAuthenticatedProtocolIdentity(algorithm: expectedPeer.algorithm,
                                                              fingerprint: expectedPeer.fingerprint) else {
            throw Self.protocolIdentityBindingFailure("Native USB authenticated identity or PQC mismatch")
        }
        let key = stableConnectionKey(for: device)
        if let old = authenticatedConnections.updateValue(connection, forKey: key), old !== connection { old.disconnect() }
        connectionStatus = .connected
    }

    func removeAndroidUSBConnection(_ connection: P2PConnection?, for device: DiscoveredDevice, attempt: UUID) {
        let key = stableConnectionKey(for: device)
        if let connection, authenticatedConnections[key] === connection { authenticatedConnections.removeValue(forKey: key) }
        finishAndroidUSBAttempt(for: device, id: attempt)
        if connections.isEmpty && authenticatedConnections.isEmpty && inboundControlSessions.isEmpty { connectionStatus = .disconnected }
    }

    /// Native Android USB uses the ordinary PIB/SKR admission and trust stores.
    /// The caller owns this channel's multiplexer through authentication/cleanup.
    /// This preflight neither publishes a session nor grants an audio capability.
    public func prepareAndroidUSBHandshake(
        for device: DiscoveredDevice, bootstrap: USBHostBootstrapChannel
    ) async throws {
        try bootstrap.checkCurrent()
        let localIdentity = try await CanonicalBonjourAdvertisementIdentityProvider.current(allowCreateDeviceId: true)
        if let evidence = P2PDiscoveryBonjourPolicy.localTargetEvidence(for: device, localIdentity: localIdentity,
            localInterfaceAddresses: localInterfaceCacheSnapshot(forceRefresh: true).addresses) {
            throw evidence == .authorityConflict
                ? P2PDiscoveryError.targetAuthorityConflict : P2PDiscoveryError.localDeviceTarget
        }
        _ = try await ensureStrictPQCOutboundPreflightReady(for: device, endpointAttempts: [],
            preferredServiceType: Self.controlServiceType, usbRoute: .android(bootstrap))
        try bootstrap.checkCurrent()
    }

    public func inspectUSBPeer(udid: String) async throws -> USBPeerInspection {
        let request = try USBPeerDiscoveryRequest()
        let exchange = try await exchangeBootstrapControlMessage(.usbPeerDiscoveryRequest(request),
            endpoints: [.unix(path: USBMultiplexTransport.socketPath)], timeoutSeconds: 6,
            targetHasStrongAuthority: false, usbRoute: .apple(udid: udid))
        guard case .usbPeerDiscoveryResponse(let response) = exchange.response else {
            throw USBPeerDiscoveryError.invalidResponse
        }
        try await response.validate(for: request, verify: { data, signature, identity in
            try await NativeHandshakeConfiguration.verify(data, signature: signature, identity: identity)
        })
        return try await TrustSyncService.shared.inspectUSBPeer(identity: response.identity, name: response.name, udid: udid)
    }

    public func recoverUSBTrust(udid: String, authorization: TrustMirrorRecoveryAuthorization) async throws -> TrustMirrorRecoveryResult {
        let device = try usbControlTarget(peerID: authorization.peerID,
                                         expectedFingerprint: authorization.expectedFingerprint, udid: udid)
        guard let target = Self.uniqueStableProtocolIdentityCandidate(from: Self.stableProtocolIdentityCandidates(for: device)) else {
            throw TrustMirrorRecoveryPlanError.crossDeviceClaim
        }
        do {
            _ = try await attemptOutboundOOBProtocolIdentityBinding(
                for: device, targetDeviceId: target,
                candidates: Self.outboundStrictPQCTrustCandidates(for: device, stableTarget: target),
                endpoints: [.unix(path: USBMultiplexTransport.socketPath)], usbRoute: .apple(udid: udid),
                mirrorRecovery: authorization
            )
            return try TrustSyncService.shared.mirrorRecoveryResult(authorization: authorization,
                                                                    bindingCompleted: true, errorCode: nil)
        } catch {
            logger.error("Explicit trust recovery failed: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
            let code = (error as? TrustMirrorRecoveryPlanError)?.rawValue
                ?? (error as? AuthenticatedRemoteAuthorityRejection)?.rawValue
                ?? "trust_recovery_failed"
            return try TrustSyncService.shared.mirrorRecoveryResult(authorization: authorization,
                                                                    bindingCompleted: false, errorCode: code)
        }
    }

    /// A previous authenticated cable binding is only a route hint. Re-enumerate
    /// attached USB devices, then let the caller run the ordinary pinned handshake.
    /// A stale LAN endpoint is neither required nor reused for this cable route.
    public func resolvePreviouslyAuthenticatedUSBRoute(
        peerID: String, expectedFingerprint: String
    ) async throws -> (device: DiscoveredDevice, udid: String)? {
        guard usbControlTargets.values.contains(where: {
            Self.usbReconnectPeerMatches($0, peerID: peerID)
        }) else { return nil }
        let attached = try await USBMultiplexTransport.devices()
        try Task.checkCancellation()
        // Read the current map after enumeration. Another connection may have
        // rebound the cable while the OS request was in flight.
        return try Self.resolveUSBReconnectRoute(peerID: peerID, expectedFingerprint: expectedFingerprint,
            knownTargets: usbControlTargets, attached: attached)
    }

    static func resolveUSBReconnectRoute(
        peerID: String, expectedFingerprint: String,
        knownTargets: [String: DiscoveredDevice], attached: [USBMultiplexDevice]
    ) throws -> (device: DiscoveredDevice, udid: String)? {
        guard let expected = normalizedFingerprint(expectedFingerprint) else {
            throw protocolIdentityBindingFailure("USB reconnect requires a protocol fingerprint")
        }
        let matches = attached.filter { route in
            route.connectionType == "USB" && knownTargets[route.udid].map {
                usbReconnectPeerMatches($0, peerID: peerID)
            } == true
        }
        guard matches.count <= 1 else { throw USBMultiplexError.ambiguousDevice }
        guard let route = matches.first, let bound = knownTargets[route.udid] else { return nil }
        guard normalizedFingerprint(bound.pubKeyFP) == expected else {
            throw protocolIdentityBindingFailure("USB reconnect bound fingerprint mismatch")
        }
        // Drop cached IPs, Bonjour names and ports. They are not evidence about
        // this USB connection and must not redirect it to a different carrier.
        let target = DiscoveredDevice(id: bound.id, name: bound.name, ipv4: nil, ipv6: nil,
            platformName: bound.platformName, services: [controlServiceType], portMap: [:],
            connectionTypes: [.usb], uniqueIdentifier: "usb:\(route.udid)",
            deviceId: bound.deviceId, pubKeyFP: expected)
        return (target, route.udid)
    }

    private static func usbReconnectPeerMatches(_ target: DiscoveredDevice, peerID: String) -> Bool {
        guard let identity = target.deviceId else { return false }
        let expected = Set(PeerTrustLookup.lookupCandidates(for: peerID))
        return !expected.isEmpty && !Set(PeerTrustLookup.lookupCandidates(for: identity)).isDisjoint(with: expected)
    }

    private func preferredUSBUDID(for device: DiscoveredDevice) async throws -> String? {
        if let bound = usbControlTargets.first(where: { stableConnectionKey(for: $0.value) == stableConnectionKey(for: device) }) {
            let attached = try await USBMultiplexTransport.devices()
            if attached.contains(where: { $0.udid == bound.key }) { return bound.key }
        }
        let description = [device.modelName, device.name].compactMap { $0 }.joined(separator: " ").lowercased()
        let family: String
        if description.contains("iphone") { family = "iphone" }
        else if description.contains("ipad") { family = "ipad" }
        else { return nil }
        let attached = try await USBMultiplexTransport.devices()
        guard !attached.isEmpty else { return nil }
        await USBCConnectionManager.shared.scanForUSBDevices()
        let physical = USBCConnectionManager.shared.getConnectedUSBDevices()
        let matches = attached.filter { route in
            physical.contains { hardware in
                hardware.name.lowercased().contains(family)
                    && hardware.serialNumber?.replacingOccurrences(of: "-", with: "").lowercased()
                        == route.udid.replacingOccurrences(of: "-", with: "").lowercased()
            }
        }
        guard matches.count <= 1 else { throw USBMultiplexError.ambiguousDevice }
        // Hardware family only selects a candidate route. The current signed
        // peer ID and authority must still match during the normal handshake.
        return matches.first?.udid
    }

    private func connectOverUSB(_ device: DiscoveredDevice, udid: String, replacingInboundSession: Bool = false) async throws {
        let observedInbound = replacingInboundSession ? inboundControlSessions.compactMapValues(\.peerBinding) : [:]
        let localIdentity = try await CanonicalBonjourAdvertisementIdentityProvider.current(allowCreateDeviceId: true)
        if let evidence = P2PDiscoveryBonjourPolicy.localTargetEvidence(
            for: device, localIdentity: localIdentity,
            localInterfaceAddresses: localInterfaceCacheSnapshot(forceRefresh: true).addresses
        ) {
            throw evidence == .authorityConflict
                ? P2PDiscoveryError.targetAuthorityConflict : P2PDiscoveryError.localDeviceTarget
        }
        let key = stableConnectionKey(for: device)
        let attempt = UUID()
        outboundConnectionAttemptIds[key] = attempt
        defer {
            if outboundConnectionAttemptIds[key] == attempt { outboundConnectionAttemptIds.removeValue(forKey: key) }
        }
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard outboundConnectionAttemptIds[key] == attempt else { throw CancellationError() }
        }
        let endpoint = NWEndpoint.unix(path: USBMultiplexTransport.socketPath)
        connectionStatus = .connecting
        var ownedConnection: NWConnection?
        do {
            // All bootstrap exchanges use fresh USB-only mux connections. The
            // existing PIB/SKR messages, signatures, expiry and pins are reused.
            let refresh = try await ensureStrictPQCOutboundPreflightReady(
                for: device, endpointAttempts: [endpoint],
                preferredServiceType: Self.controlServiceType, usbRoute: .apple(udid: udid), reconnectBindings: Array(observedInbound.values)
            )
            try requireCurrent()
            if let refresh, replacingInboundSession {
                try await retireObservedInbound(for: refresh.peer, observed: observedInbound)
                try requireCurrent()
            }
            let connection = try await USBMultiplexTransport.openControl(udid: udid)
            ownedConnection = connection
            try requireCurrent()
            let authenticated = try await authenticateConnection(
                connection, for: device, endpoint: endpoint,
                fallbackPort: Int(USBMultiplexTransport.controlPort), usbUDID: udid
            )
            try requireCurrent()
            if let expected = Self.normalizedFingerprint(device.pubKeyFP),
               authenticated.authenticatedProtocolFingerprint != expected {
                authenticated.disconnect()
                throw Self.protocolIdentityBindingFailure("USB authenticated peer fingerprint mismatch")
            }
            if let previous = authenticatedConnections.updateValue(authenticated, forKey: key),
               previous !== authenticated { previous.disconnect() }
            if let previous = connections.updateValue(connection, forKey: key), previous !== connection {
                previous.stateUpdateHandler = nil
                previous.cancel()
            }
            usbControlTargets[udid] = device
            connectionStatus = .connected
            RemoteControlSmokeStatusWriter.append(
                "p2p-usb-authenticated route=usb carrier=usbmuxd networkFallback=0 suite=\(authenticated.negotiatedSuiteName ?? "missing")"
            )
        } catch {
            ownedConnection?.cancel()
            if outboundConnectionAttemptIds[key] == attempt { connectionStatus = .failed }
            throw error
        }
    }
    #endif

    /// 连接到指定设备：USB 可用时优先，网络连接保留原有精确路由与认证规则。
    public func connectToDevice(_ device: DiscoveredDevice) async throws {
        try await connectToDevice(device, routePreference: configuredConnectionRoute)
    }

    public func reconnectToDevice(_ device: DiscoveredDevice) async throws {
        try await connectToDevice(device, routePreference: configuredConnectionRoute, replacingInboundSession: true)
    }

    private var configuredConnectionRoute: ConnectionRoutePreference {
        SettingsManager.shared.enableP2PDirectConnection ? .automatic : .managedRelayOnly
    }

    public func connectToDevice(_ device: DiscoveredDevice, routePreference: ConnectionRoutePreference) async throws {
        try await connectToDevice(device, routePreference: routePreference, replacingInboundSession: false)
    }

    private func connectToDevice(
        _ device: DiscoveredDevice,
        routePreference: ConnectionRoutePreference,
        replacingInboundSession: Bool
    ) async throws {
        #if os(macOS)
        if case .usbOnly(let udid) = routePreference {
            try await connectOverUSB(device, udid: udid, replacingInboundSession: replacingInboundSession)
            return
        }
        if routePreference == .automatic || routePreference == .preferUSB,
           let udid = try await preferredUSBUDID(for: device) {
            // Availability is checked before any protocol transaction. Once
            // identity verification begins, failures never fall through to LAN.
            let probe: NWConnection
            do { probe = try await USBMultiplexTransport.openControl(udid: udid) }
            catch USBMultiplexError.deviceUnavailable, USBMultiplexError.portUnavailable {
                return try await connectToDevice(device, routePreference: .networkOnly, replacingInboundSession: replacingInboundSession)
            }
            probe.cancel()
            try await connectOverUSB(device, udid: udid, replacingInboundSession: replacingInboundSession)
            return
        }
        #else
        if case .usbOnly = routePreference { throw P2PDiscoveryError.noConnectableEndpoint }
        #endif
        let device = resolveLatestConnectableDevice(from: device)
        let observedInbound = replacingInboundSession ? inboundControlSessions.compactMapValues(\.peerBinding) : [:]
        let localIdentity = try await CanonicalBonjourAdvertisementIdentityProvider
            .current(allowCreateDeviceId: true)
        let localInterfaceAddresses = localInterfaceCacheSnapshot(forceRefresh: true).addresses
        if let evidence = P2PDiscoveryBonjourPolicy.localTargetEvidence(
            for: device,
            localIdentity: localIdentity,
            localInterfaceAddresses: localInterfaceAddresses
        ) {
            logger.error(
                "⛔️ 拒绝本机连接目标: reason=\(evidence.rawValue, privacy: .public)"
            )
            if evidence == .authorityConflict {
                throw P2PDiscoveryError.targetAuthorityConflict
            }
            throw P2PDiscoveryError.localDeviceTarget
        }
        let deviceDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(
            device.deviceId ?? device.uniqueIdentifier ?? device.name
        )
        logger.info("尝试连接到设备: \(deviceDiagnosticLabel, privacy: .public)")
        NetworkActivityLogStore.shared.record(
            category: "p2p",
            message: "connect start device=\(deviceDiagnosticLabel) route=\(String(describing: routePreference))"
        )
        let deviceKey = stableConnectionKey(for: device)
        let attemptId = UUID()
        let dialReference = String(
            attemptId.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        )
        outboundConnectionAttemptIds[deviceKey] = attemptId
        defer {
            if outboundConnectionAttemptIds[deviceKey] == attemptId {
                outboundConnectionAttemptIds.removeValue(forKey: deviceKey)
            }
        }
        func requireCurrentAttempt() throws {
            try Task.checkCancellation()
            guard outboundConnectionAttemptIds[deviceKey] == attemptId else {
                throw CancellationError()
            }
        }

        connections[deviceKey]?.stateUpdateHandler = nil
        connections[deviceKey]?.cancel()
        connections.removeValue(forKey: deviceKey)
        if let existingAuthenticated = authenticatedConnections.removeValue(forKey: deviceKey) {
            await existingAuthenticated.disconnectAndWait()
            try requireCurrentAttempt()
        }

        await repairPeerKEMBootstrapAliasesIfNeeded(for: device)
        try requireCurrentAttempt()

        let preferUSBRoute = routePreference == .preferUSB
        let disableDirectRoute = routePreference == .managedRelayOnly
        let primaryServiceType = BonjourInteropContract.controlServiceType
        let connectableServiceTypes = P2PDiscoveryBonjourPolicy.normalizedConnectableServiceTypes(from: device.services)
        let preferredServiceType = connectableServiceTypes.contains(primaryServiceType) ? primaryServiceType : nil
        let hasStrongRouteIdentity =
            device.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || device.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || P2PDiscoveryBonjourPolicy.isStrongUniqueIdentifier(device.uniqueIdentifier)
        let serviceNameCandidates = P2PDiscoveryBonjourPolicy.resolvedBonjourServiceNameCandidates(for: device)
        let serviceName = serviceNameCandidates.first ?? ""
        logger.info(
            "🧭 连接目标解析: displayName=\(deviceDiagnosticLabel, privacy: .public) bonjourInstance=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(serviceName), privacy: .public) identifier=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(device.uniqueIdentifier), privacy: .public)"
        )
        let hasBonjourIdentifier = P2PDiscoveryBonjourPolicy.isBonjourIdentifier(device.uniqueIdentifier)
        let portValue = resolvedTCPControlPort(for: device)
        let hasTCPControlRoute = connectableServiceTypes.contains(primaryServiceType)
            || P2PDiscoveryBonjourPolicy.tcpControlPort(from: device.portMap) != nil
        let hasLinkLocalAddress = {
            if let ipv6 = device.ipv6?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               ipv6.hasPrefix("fe80:") {
                return true
            }
            if let ipv4 = device.ipv4?.trimmingCharacters(in: .whitespacesAndNewlines),
               ipv4.hasPrefix("169.254.") {
                return true
            }
            return false
        }()
        let shouldAttemptBonjourService = !serviceNameCandidates.isEmpty
            && serviceNameCandidates.contains(where: { !P2PDiscoveryBonjourPolicy.isLikelyIPAddress($0) })
            && hasTCPControlRoute
            && (hasBonjourIdentifier || hasLinkLocalAddress || (device.ipv4 == nil && device.ipv6 == nil))

        var serviceTypesToTry: [String] = []
        if let preferredServiceType {
            serviceTypesToTry.append(preferredServiceType)
        }
        if !serviceTypesToTry.contains(primaryServiceType) {
            serviceTypesToTry.append(primaryServiceType)
        }
        if serviceTypesToTry.isEmpty {
            serviceTypesToTry = [primaryServiceType]
        }

        let requiresLiveAppleRoute =
            ApplePeerConnectivityPolicy.requiresLiveBonjourRoute(
                platform: P2PDiscoveryBonjourPolicy.advertisementPlatform(
                    for: device
                )
            )
        let bonjourEndpointAttempts = try await liveBonjourEndpointAttemptsAwaitingHydration(
            for: device,
            serviceTypes: serviceTypesToTry
        )
        let freshBonjourHostFallbackEndpoints: [NWEndpoint]
        if requiresLiveAppleRoute {
            freshBonjourHostFallbackEndpoints = []
        } else {
            freshBonjourHostFallbackEndpoints = await makeFreshBonjourHostFallbackEndpoints(
                serviceNameCandidates: shouldAttemptBonjourService ? serviceNameCandidates : [],
                serviceTypes: serviceTypesToTry,
                domain: serviceDomain
            )
        }
        try requireCurrentAttempt()
        let hostFallbackEndpoints =
            !requiresLiveAppleRoute || preferUSBRoute
                ? makeHostFallbackEndpoints(device: device, portValue: portValue)
                : []

        var endpointAttempts: [NWEndpoint] = []
        if disableDirectRoute {
            endpointAttempts.append(contentsOf: bonjourEndpointAttempts)
        } else if preferUSBRoute {
            endpointAttempts.append(contentsOf: hostFallbackEndpoints)
            endpointAttempts.append(contentsOf: bonjourEndpointAttempts)
        } else if !bonjourEndpointAttempts.isEmpty {
            endpointAttempts.append(contentsOf: bonjourEndpointAttempts)
            endpointAttempts.append(contentsOf: freshBonjourHostFallbackEndpoints)
            endpointAttempts.append(contentsOf: hostFallbackEndpoints)
        } else if hasStrongRouteIdentity, !hostFallbackEndpoints.isEmpty {
            endpointAttempts.append(contentsOf: hostFallbackEndpoints)
        } else {
            endpointAttempts.append(contentsOf: hostFallbackEndpoints)
        }

        if !endpointAttempts.isEmpty {
            var seenEndpointKeys = Set<String>()
            endpointAttempts = endpointAttempts.filter { endpoint in
                let key = endpoint.debugDescription
                if seenEndpointKeys.contains(key) { return false }
                seenEndpointKeys.insert(key)
                return true
            }
        }

        RemoteControlSmokeStatusWriter.append(
            "p2p-connect-plan dialRef=\(dialReference) serviceCandidates=\(serviceNameCandidates.count) serviceEndpoints=\(bonjourEndpointAttempts.count) freshHostEndpoints=\(freshBonjourHostFallbackEndpoints.count) hostFallbackEndpoints=\(hostFallbackEndpoints.count) endpointOrder=\(Self.smokeEndpointPlanSummary(endpointAttempts))"
        )

        guard !endpointAttempts.isEmpty else {
            NetworkActivityLogStore.shared.record(
                category: "p2p",
                message: "connect failed device=\(deviceDiagnosticLabel) reason=no_live_control_route",
                level: "WARN"
            )
            throw P2PDiscoveryError.noLiveControlRoute
        }

        let refresh = try await ensureStrictPQCOutboundPreflightReady(
            for: device,
            endpointAttempts: endpointAttempts,
            preferredServiceType: preferredServiceType,
            reconnectBindings: Array(observedInbound.values)
        )
        try requireCurrentAttempt()
        let provenPreflightEndpoint = refresh?.endpoint
        if let refresh, replacingInboundSession {
            try await retireObservedInbound(for: refresh.peer, observed: observedInbound)
            try requireCurrentAttempt()
        }
        endpointAttempts = Self.prioritizingProvenEndpoint(
            provenPreflightEndpoint,
            in: endpointAttempts
        )
        if let provenPreflightEndpoint {
            RemoteControlSmokeStatusWriter.append(
                "p2p-connect-plan promotedPreflightEndpoint=1 endpointClass=\(Self.smokeEndpointClass(provenPreflightEndpoint))"
            )
        }
        try requireCurrentAttempt()

        var lastError: Error?
        for endpoint in endpointAttempts {
            try requireCurrentAttempt()
            let securityPlans = preferredConnectionSecurityPlans(
                for: endpoint,
                device: device,
                preferredServiceType: preferredServiceType
            )
            let interfacePreferences = interfacePreferences(for: endpoint, preferUSBRoute: preferUSBRoute)
            for interfacePreference in interfacePreferences {
                for plan in securityPlans {
                    try requireCurrentAttempt()
                    let connection = makeConnection(
                        to: endpoint,
                        securityPlan: plan,
                        interfacePreference: interfacePreference
                    )
                    do {
                        let endpointDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(endpoint.debugDescription)
                        if case .service(let name, let type, _, _) = endpoint {
                            logger.info("📡 尝试 Bonjour 连接: \(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(name), privacy: .public) [\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(type), privacy: .public)] security=\(plan.rawValue, privacy: .public) route=\(interfacePreference.rawValue, privacy: .public)")
                        } else {
                            logger.info("📡 尝试地址连接: \(endpointDiagnosticLabel, privacy: .public) security=\(plan.rawValue, privacy: .public) route=\(interfacePreference.rawValue, privacy: .public)")
                        }

                        connections[deviceKey] = connection
                        connectionStatus = .connecting
                        try await waitForConnection(
                            connection,
                            deviceId: deviceKey,
                            endpoint: endpoint,
                            dialReference: dialReference
                        )
                        try requireCurrentAttempt()
                        guard connections[deviceKey] === connection else {
                            throw CancellationError()
                        }

                        if let evidence = readyConnectionLocalTargetEvidence(
                            connection,
                            targetHasStrongAuthority: hasStrongRouteIdentity
                        ) {
                            logger.error(
                                "⛔️ 已阻止解析到本机的连接: reason=\(evidence.rawValue, privacy: .public)"
                            )
                            throw evidence == .authorityConflict
                                ? P2PDiscoveryError.targetAuthorityConflict
                                : P2PDiscoveryError.localDeviceTarget
                        }

                        if shouldAuthenticateAsSkyBridgeControl(
                            endpoint: endpoint,
                            device: device,
                            preferredServiceType: preferredServiceType
                        ) {
                            logger.info("🔐 传输层已就绪，开始应用层握手认证")
                            let authenticated = try await authenticateConnection(
                                connection,
                                for: device,
                                endpoint: endpoint,
                                fallbackPort: portValue
                            )
                            try requireCurrentAttempt()
                            guard connections[deviceKey] === connection else {
                                authenticated.disconnect()
                                throw CancellationError()
                            }
                            if let replaced = authenticatedConnections.updateValue(authenticated, forKey: deviceKey),
                               replaced.id != authenticated.id {
                                replaced.disconnect()
                            }
                        } else {
                            if let replaced = authenticatedConnections.removeValue(forKey: deviceKey) {
                                replaced.disconnect()
                            }
                        }

                        logger.info("✅ 成功连接到设备: \(deviceDiagnosticLabel, privacy: .public)")
                        NetworkActivityLogStore.shared.record(
                            category: "p2p",
                            message: "connect success device=\(deviceDiagnosticLabel) endpoint=\(endpointDiagnosticLabel)"
                        )
                        connectionStatus = .connected
                        return
                    } catch {
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        if let authenticated = authenticatedConnections[deviceKey],
                           authenticated.connection === connection {
                            authenticatedConnections.removeValue(forKey: deviceKey)
                            authenticated.disconnect()
                        }
                        if connections[deviceKey] === connection {
                            connections.removeValue(forKey: deviceKey)
                        }
                        if error is CancellationError || Task.isCancelled
                            || outboundConnectionAttemptIds[deviceKey] != attemptId {
                            throw CancellationError()
                        }
                        if let discoveryError = error as? P2PDiscoveryError,
                           discoveryError.preventsCandidateFallback {
                            connectionStatus = .failed
                            throw discoveryError
                        }
                        lastError = error
                        logger.warning("⚠️ 连接尝试失败，将回退到下一方案: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
                    }
                }
            }
        }

        try requireCurrentAttempt()
        connectionStatus = .failed
        NetworkActivityLogStore.shared.record(
            category: "p2p",
            message: "connect failed device=\(deviceDiagnosticLabel) reason=\(lastError.map(SkyBridgeDiagnosticRedaction.errorSummary) ?? "cancelled")",
            level: "WARN"
        )
        throw lastError ?? P2PDiscoveryError.connectionCancelled
    }

    private func shouldAuthenticateAsSkyBridgeControl(
        endpoint: NWEndpoint,
        device: DiscoveredDevice,
        preferredServiceType: String?
    ) -> Bool {
        isSkyBridgeControlEndpoint(endpoint, device: device, preferredServiceType: preferredServiceType)
    }

    private func authenticateConnection(
        _ connection: NWConnection,
        for device: DiscoveredDevice,
        endpoint: NWEndpoint,
        fallbackPort: Int,
        usbUDID: String? = nil,
        timeoutSeconds: TimeInterval = 12
    ) async throws -> P2PConnection {
        let p2pDevice = makeP2PDeviceForConnection(
            from: device,
            endpoint: endpoint,
            fallbackPort: fallbackPort,
            usbUDID: usbUDID
        )
        let authenticatedConnection = P2PConnection(
            device: p2pDevice, connection: connection,
            controlTransport: usbUDID == nil ? .network : .usb,
            incomingAudioRegistry: incomingAudioChannelRegistry, usbDeviceID: usbUDID
        )

        try await authenticatePreparedConnection(authenticatedConnection, timeoutSeconds: timeoutSeconds)
        return authenticatedConnection
    }

    func authenticatePreparedConnection(_ authenticatedConnection: P2PConnection,
                                        timeoutSeconds: TimeInterval = 12) async throws {
        let compatibilityModeEnabled = UserDefaults.standard.bool(forKey: "Settings.EnableCompatibilityMode")
        let requestedPolicy = HandshakePolicy.recommendedDefault(compatibilityModeEnabled: compatibilityModeEnabled)
        let requestedSelection: CryptoProviderFactory.SelectionPolicy = requestedPolicy.requirePQC ? .requirePQC : .preferPQC
        let prefersPQC = await Self.cryptoProviderSupportedSuites(policy: requestedSelection)
            .contains(where: { $0.isPQCGroup })
        let effectiveTimeoutSeconds: TimeInterval
        if requestedPolicy.requirePQC {
            effectiveTimeoutSeconds = max(timeoutSeconds, 90)
        } else if prefersPQC {
            // Compatibility/default mode may still need a classic bootstrap plus a PQC retry.
            effectiveTimeoutSeconds = max(timeoutSeconds, 45)
        } else {
            effectiveTimeoutSeconds = timeoutSeconds
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await authenticatedConnection.authenticate()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(effectiveTimeoutSeconds))
                    throw P2PDiscoveryError.timeout
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            authenticatedConnection.disconnect()
            throw error
        }
    }

    private func makeP2PDeviceForConnection(
        from device: DiscoveredDevice,
        endpoint: NWEndpoint,
        fallbackPort: Int,
        usbUDID: String? = nil
    ) -> P2PDevice {
        let address: String = {
            if let usbUDID { return "usb:\(usbUDID)" }
            switch endpoint {
            case .hostPort(let host, _):
                return String(describing: host)
            case .service(let name, _, let domain, _):
                return domain.isEmpty ? "\(name).local." : "\(name).\(domain)"
            default:
                return device.ipv4 ?? device.ipv6 ?? ""
            }
        }()

        let port: UInt16 = {
            switch endpoint {
            case .hostPort(_, let hostPort):
                return hostPort.rawValue
            case .service:
                // A Bonjour service endpoint carries name/type/domain/interface;
                // its authoritative port is resolved from the DNS-SD SRV record,
                // never from the domain associated value.
                break
            default:
                break
            }
            if let parsedFallback = UInt16(exactly: fallbackPort), parsedFallback > 0 {
                return parsedFallback
            }
            return 0
        }()

        let persistentDeviceId = device.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesBonjourServiceEndpoint: Bool = {
            if case .service = endpoint { return true }
            return false
        }()
        let resolvedId: String = {
            if let connectionPeerId = P2PDiscoveryBonjourPolicy.connectionPeerIdentifier(
                for: device,
                usesBonjourServiceEndpoint: usesBonjourServiceEndpoint
            ) {
                return connectionPeerId
            }
            return device.id.uuidString
        }()

        let capabilities = Array(Set(device.services)).sorted()
        let endpoints = [endpoint.debugDescription]

        return P2PDevice(
            id: resolvedId,
            name: P2PDiscoveryBonjourPolicy.resolvedBonjourServiceName(for: device),
            type: P2PDeviceType.remoteType(
                platformName: device.platformName,
                modelName: device.modelName
            ),
            address: address,
            port: port,
            osVersion: device.osVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            capabilities: capabilities,
            publicKey: Data(),
            lastSeen: Date(),
            endpoints: endpoints,
            lastMessageTimestamp: nil,
            isVerified: false,
            verificationFailedReason: device.pubKeyFP == nil ? "等待公钥交换" : nil,
            persistentDeviceId: persistentDeviceId,
            pubKeyFingerprint: device.pubKeyFP,
            macAddresses: device.macSet.isEmpty ? nil : device.macSet
        )
    }

    private func preferredConnectionSecurityPlans(
        for endpoint: NWEndpoint,
        device: DiscoveredDevice,
        preferredServiceType: String?
    ) -> [ConnectionSecurityPlan] {
        // SkyBridge 近距通道使用应用层握手加密（HandshakeDriver + SessionKeys）。
        // 为避免与 iOS 端 length-framed 明文控制通道发生 TLS 记录头错配，这里固定使用 plain TCP。
        if isSkyBridgeControlEndpoint(endpoint, device: device, preferredServiceType: preferredServiceType) {
            return [.plainTCP]
        }

        let net = RemoteDesktopSettingsManager.shared.settings.networkSettings
        guard net.enableEncryption, TLSConfigurator.options(for: net.encryptionAlgorithm) != nil else {
            return [.plainTCP]
        }
        return [.encryptedTLS, .plainTCP]
    }

    private func isSkyBridgeControlEndpoint(
        _ endpoint: NWEndpoint,
        device: DiscoveredDevice,
        preferredServiceType: String?
    ) -> Bool {
        let skybridgeServices = Set([BonjourInteropContract.controlServiceType])

        if case .service(_, let type, _, _) = endpoint, skybridgeServices.contains(type) {
            return true
        }
        if let preferredServiceType, skybridgeServices.contains(preferredServiceType) {
            return true
        }
        if device.services.contains(where: { skybridgeServices.contains($0) }) {
            return true
        }
        if P2PDiscoveryBonjourPolicy.tcpControlPort(from: device.portMap) != nil {
            return true
        }
        return false
    }

    private func makeConnection(
        to endpoint: NWEndpoint,
        securityPlan: ConnectionSecurityPlan,
        interfacePreference: InterfacePreference
    ) -> NWConnection {
        let net = RemoteDesktopSettingsManager.shared.settings.networkSettings
        if securityPlan == .encryptedTLS, let tls = TLSConfigurator.options(for: net.encryptionAlgorithm) {
            let tcp = NWProtocolTCP.Options()
            let params = NWParameters(tls: tls, tcp: tcp)
            params.includePeerToPeer = Self.shouldIncludePeerToPeer(for: endpoint)
            params.allowLocalEndpointReuse = true
            applyRouteOwnership(
                endpoint: endpoint,
                fallbackPreference: interfacePreference,
                to: params
            )
            if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcpOptions.enableKeepalive = true
                tcpOptions.keepaliveIdle = 30
                tcpOptions.keepaliveInterval = 15
                tcpOptions.keepaliveCount = 4
                tcpOptions.noDelay = true
            }
            return NWConnection(to: endpoint, using: params)
        }

        if securityPlan == .encryptedTLS {
            logger.warning("⚠️ TLS 配置不可用，降级为纯 TCP")
        }

        let params = NWParameters.tcp
        params.includePeerToPeer = Self.shouldIncludePeerToPeer(for: endpoint)
        params.allowLocalEndpointReuse = true
        applyRouteOwnership(
            endpoint: endpoint,
            fallbackPreference: interfacePreference,
            to: params
        )
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 30
            tcpOptions.keepaliveInterval = 15
            tcpOptions.keepaliveCount = 4
            tcpOptions.noDelay = true
        }
        return NWConnection(to: endpoint, using: params)
    }

    private static func shouldIncludePeerToPeer(for endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return true }
        var value = String(describing: host)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        if let scope = value.firstIndex(of: "%") {
            value = String(value[..<scope])
        }
        if IPv4Address(value) != nil {
            return value.hasPrefix("169.254.")
        }
        if IPv6Address(value) != nil {
            return value.hasPrefix("fe80:")
        }
        return false
    }

    private func applyInterfacePreference(_ preference: InterfacePreference, to params: NWParameters) {
        guard preference == .wiredEthernetOnly else { return }
        params.requiredInterfaceType = .wiredEthernet
    }

    private func applyRouteOwnership(
        endpoint: NWEndpoint,
        fallbackPreference: InterfacePreference,
        to parameters: NWParameters
    ) {
        if case .service(_, _, _, let observedInterface) = endpoint,
           let observedInterface {
            parameters.requiredInterface = observedInterface
            return
        }
        applyInterfacePreference(fallbackPreference, to: parameters)
    }

    private func resolvedTCPControlPort(for device: DiscoveredDevice) -> Int {
        P2PDiscoveryBonjourPolicy.tcpControlPort(from: device.portMap) ?? 0
    }

    /// Reuses the exact Network.framework endpoint and interface ownership from
    /// the current browser generation. Reconstructing the same service with a
    /// nil interface discards AWDL ownership and can make a visible peer
    /// impossible to dial.
    private func liveBonjourEndpointAttempts(
        for device: DiscoveredDevice,
        serviceTypes: [String]
    ) -> [NWEndpoint] {
        let target = P2PDiscoveryBonjourPolicy.sharedDialTarget(
            for: device,
            serviceTypes: serviceTypes
        )

        var candidates: [(
            endpoint: NWEndpoint,
            matchStrength: ApplePeerConnectivityPolicy.MatchStrength,
            interfacePriority: Int,
            key: String
        )] = []
        for serviceType in serviceTypes {
            guard let snapshot = browserResultSnapshots[serviceType] else { continue }
            for result in snapshot.results {
                guard case .service(let name, let type, let domain, let reportedInterface) = result.endpoint,
                      type == serviceType,
                      let route = P2PDiscoveryBonjourPolicy.sharedRouteIdentity(
                        name: name,
                        type: type,
                        domain: domain
                      ),
                      let advertisement = validatedAdvertisement(
                        from: result,
                        serviceType: serviceType
                      ) else {
                    continue
                }
                let projection = advertisement.skyBridgeProjection
                let claim = ApplePeerConnectivityPolicy.RouteClaim(
                    route: route,
                    authority: .init(
                        deviceId: projection?.deviceId,
                        protocolPublicKeyFingerprint:
                            projection?.protocolPublicKeyFingerprint,
                        platform: projection?.platform
                    ),
                    provenance: .liveBrowser
                )
                guard case .eligible(let matchStrength) =
                    ApplePeerConnectivityPolicy.match(
                        target: target,
                        claim: claim,
                        requiredServiceKind: .control
                    ) else {
                    continue
                }

                let observedInterfaces = Array(Set(result.interfaces)).sorted {
                    let lhsPriority = Self.liveBonjourInterfacePriority($0)
                    let rhsPriority = Self.liveBonjourInterfacePriority($1)
                    if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                    if $0.name != $1.name { return $0.name < $1.name }
                    return $0.index < $1.index
                }
                if observedInterfaces.isEmpty {
                    let endpoint = NWEndpoint.service(
                        name: name,
                        type: type,
                        domain: domain,
                        interface: reportedInterface
                    )
                    candidates.append((
                        endpoint,
                        matchStrength,
                        Self.liveBonjourInterfacePriority(reportedInterface),
                        endpoint.debugDescription
                    ))
                } else {
                    for interface in observedInterfaces {
                        let endpoint = NWEndpoint.service(
                            name: name,
                            type: type,
                            domain: domain,
                            interface: interface
                        )
                        candidates.append((
                            endpoint,
                            matchStrength,
                            Self.liveBonjourInterfacePriority(interface),
                            endpoint.debugDescription
                        ))
                    }
                }
            }
        }

        var seen = Set<String>()
        return candidates
            .sorted {
                if $0.matchStrength != $1.matchStrength {
                    return $0.matchStrength > $1.matchStrength
                }
                if $0.interfacePriority != $1.interfacePriority {
                    return $0.interfacePriority < $1.interfacePriority
                }
                return $0.key < $1.key
            }
            .compactMap { candidate in
                seen.insert(candidate.key).inserted ? candidate.endpoint : nil
            }
    }

    private func liveBonjourEndpointAttemptsAwaitingHydration(
        for device: DiscoveredDevice,
        serviceTypes: [String],
        timeout: Duration = .seconds(3)
    ) async throws -> [NWEndpoint] {
        var endpoints = liveBonjourEndpointAttempts(
            for: device,
            serviceTypes: serviceTypes
        )
        guard endpoints.isEmpty else { return endpoints }

        let target = P2PDiscoveryBonjourPolicy.sharedDialTarget(
            for: device,
            serviceTypes: serviceTypes
        )
        guard target.hasStrongIdentity || !target.routes.isEmpty else {
            return []
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
            endpoints = liveBonjourEndpointAttempts(
                for: device,
                serviceTypes: serviceTypes
            )
            if !endpoints.isEmpty {
                logger.info(
                    "✅ 当前 Bonjour generation 已水合可拨控制路由: count=\(endpoints.count, privacy: .public)"
                )
                return endpoints
            }
        }
        try Task.checkCancellation()
        logger.warning(
            "⛔️ 当前 Bonjour generation 未提供 authority-bound 控制路由: reason=no_live_control_route"
        )
        return []
    }

    func liveFileTransferEndpointAttempts(
        forPeerDeviceIds rawPeerDeviceIds: [String]
    ) -> [NWEndpoint] {
        let peerDeviceIds = rawPeerDeviceIds.compactMap {
            PeerTrustLookup.persistentDeviceId(from: $0)
        }
        let target = ApplePeerConnectivityPolicy.DialTarget(
            deviceIds: peerDeviceIds,
            protocolPublicKeyFingerprints: [],
            routes: []
        )
        guard target.hasStrongIdentity else { return [] }

        let serviceTypes = [
            BonjourInteropContract.fileTransferServiceType,
            BonjourInteropContract.legacyFileTransferServiceType
        ]
        var candidates: [(
            endpoint: NWEndpoint,
            matchStrength: ApplePeerConnectivityPolicy.MatchStrength,
            interfacePriority: Int,
            key: String
        )] = []
        for serviceType in serviceTypes {
            guard let snapshot = browserResultSnapshots[serviceType] else { continue }
            for result in snapshot.results {
                guard case .service(let name, let type, let domain, let reportedInterface) =
                        result.endpoint,
                      let route = P2PDiscoveryBonjourPolicy.sharedRouteIdentity(
                        name: name,
                        type: type,
                        domain: domain
                      ),
                      let advertisement = validatedAdvertisement(
                        from: result,
                        serviceType: serviceType
                      ) else {
                    continue
                }
                let projection = advertisement.skyBridgeProjection
                let claim = ApplePeerConnectivityPolicy.RouteClaim(
                    route: route,
                    authority: .init(
                        deviceId: projection?.deviceId,
                        protocolPublicKeyFingerprint:
                            projection?.protocolPublicKeyFingerprint,
                        platform: projection?.platform
                    ),
                    provenance: .liveBrowser
                )
                guard case .eligible(let matchStrength) =
                    ApplePeerConnectivityPolicy.match(
                        target: target,
                        claim: claim,
                        requiredServiceKind: .fileTransfer
                    ) else {
                    continue
                }

                let interfaces = Array(Set(result.interfaces)).sorted {
                    let lhsPriority = Self.liveBonjourInterfacePriority($0)
                    let rhsPriority = Self.liveBonjourInterfacePriority($1)
                    if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                    if $0.name != $1.name { return $0.name < $1.name }
                    return $0.index < $1.index
                }
                if interfaces.isEmpty {
                    let endpoint = NWEndpoint.service(
                        name: name,
                        type: type,
                        domain: domain,
                        interface: reportedInterface
                    )
                    candidates.append((
                        endpoint,
                        matchStrength,
                        Self.liveBonjourInterfacePriority(reportedInterface),
                        endpoint.debugDescription
                    ))
                } else {
                    for interface in interfaces {
                        let endpoint = NWEndpoint.service(
                            name: name,
                            type: type,
                            domain: domain,
                            interface: interface
                        )
                        candidates.append((
                            endpoint,
                            matchStrength,
                            Self.liveBonjourInterfacePriority(interface),
                            endpoint.debugDescription
                        ))
                    }
                }
            }
        }

        var seen = Set<String>()
        return candidates.sorted {
            if $0.matchStrength != $1.matchStrength {
                return $0.matchStrength > $1.matchStrength
            }
            if $0.interfacePriority != $1.interfacePriority {
                return $0.interfacePriority < $1.interfacePriority
            }
            return $0.key < $1.key
        }
        .compactMap { candidate in
            seen.insert(candidate.key).inserted ? candidate.endpoint : nil
        }
    }

    private nonisolated static func liveBonjourInterfacePriority(
        _ interface: NWInterface?
    ) -> Int {
        guard let name = interface?.name.lowercased() else { return 3 }
        if name.hasPrefix("awdl") || name.hasPrefix("p2p") { return 0 }
        if name.hasPrefix("en") { return 1 }
        return 2
    }

    private func makeHostFallbackEndpoints(device: DiscoveredDevice, portValue: Int) -> [NWEndpoint] {
        guard portValue > 0, let port = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            return []
        }

        var endpoints: [NWEndpoint] = []

        if let ipv4 = device.ipv4, !ipv4.isEmpty {
            let trimmedIPv4 = ipv4.trimmingCharacters(in: .whitespacesAndNewlines)
            if isLocalIPAddress(trimmedIPv4) {
                logger.debug("忽略本机地址，跳过连接尝试: \(trimmedIPv4)")
            } else if Self.isNonRoutableIPv4Endpoint(trimmedIPv4) {
                logger.debug("忽略不可路由 IPv4，跳过连接尝试: \(trimmedIPv4)")
            } else {
                endpoints.append(.hostPort(host: NWEndpoint.Host(trimmedIPv4), port: port))
            }
        }

        if let ipv6 = device.ipv6, !ipv6.isEmpty {
            let trimmedIPv6 = ipv6.trimmingCharacters(in: .whitespacesAndNewlines)
            if isLocalIPAddress(trimmedIPv6) {
                logger.debug("忽略本机地址，跳过连接尝试: \(trimmedIPv6)")
            } else if trimmedIPv6.lowercased().hasPrefix("fe80:") {
                // IPv6 链路本地地址必须保留 scope id（例如 %en0），否则连接不可达。
                endpoints.append(.hostPort(host: NWEndpoint.Host(trimmedIPv6), port: port))
            } else {
                let normalizedIPv6 = trimmedIPv6.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmedIPv6
                endpoints.append(.hostPort(host: NWEndpoint.Host(normalizedIPv6), port: port))
            }
        }

        return endpoints
    }

    private func makeFreshBonjourHostFallbackEndpoints(
        serviceNameCandidates: [String],
        serviceTypes: [String],
        domain: String
    ) async -> [NWEndpoint] {
        let normalizedServiceTypes = P2PDiscoveryBonjourPolicy.normalizedConnectableServiceTypes(
            from: serviceTypes.isEmpty ? [BonjourInteropContract.controlServiceType] : serviceTypes
        )
        guard !serviceNameCandidates.isEmpty, !normalizedServiceTypes.isEmpty else {
            return []
        }

        var endpoints: [NWEndpoint] = []
        var seenEndpointKeys = Set<String>()
        for serviceName in serviceNameCandidates {
            let trimmedName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty,
                  !P2PDiscoveryBonjourPolicy.isLikelyIPAddress(trimmedName) else {
                continue
            }

            for serviceType in normalizedServiceTypes {
                guard let resolved = await resolveNetServiceEndpoint(
                    domain: domain,
                    type: serviceType,
                    name: trimmedName,
                    timeoutSeconds: 3.0
                ), resolved.port > 0,
                   let port = NWEndpoint.Port(rawValue: UInt16(resolved.port)) else {
                    RemoteControlSmokeStatusWriter.append(
                        "p2p-bonjour-resolve result=failure service=\(serviceType) name=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(trimmedName))"
                    )
                    continue
                }

                let beforeCount = endpoints.count
                for host in [resolved.ipv4, resolved.ipv6].compactMap({ $0 }) {
                    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedHost.isEmpty,
                          !isLocalIPAddress(trimmedHost),
                          !Self.isNonRoutableIPv4Endpoint(trimmedHost) else {
                        continue
                    }

                    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmedHost), port: port)
                    let key = endpoint.debugDescription
                    if seenEndpointKeys.insert(key).inserted {
                        endpoints.append(endpoint)
                    }
                }
                RemoteControlSmokeStatusWriter.append(
                    "p2p-bonjour-resolve result=success service=\(serviceType) name=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(trimmedName)) port=\(resolved.port) directEndpoints=\(endpoints.count - beforeCount)"
                )
            }
        }
        return endpoints
    }

    private nonisolated static func smokeEndpointPlanSummary(_ endpoints: [NWEndpoint]) -> String {
        endpoints.enumerated().map { index, endpoint in
            "\(index):\(smokeEndpointClass(endpoint)):\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(endpoint.debugDescription))"
        }.joined(separator: ",")
    }

    private nonisolated static func smokeEndpointClass(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service:
            return "service"
        case .hostPort:
            return "direct-host"
        default:
            return "other"
        }
    }

    private nonisolated static func bootstrapConnectionWaitingSummary(_ error: NWError, path: NWPath?) -> String {
        let nsError = error as NSError
        var fields = [
            "error_domain=\(nsError.domain)",
            "code=\(nsError.code)"
        ]
        if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
            error: error,
            path: path
        ) {
            fields.append("reason=local-network-permission-denied")
        }
        if #available(macOS 11.0, iOS 14.0, *),
           let unsatisfiedReason = path?.unsatisfiedReason {
            fields.append("unsatisfiedReason=\(Self.unsatisfiedReasonDiagnosticCode(unsatisfiedReason))")
        }
        return fields.joined(separator: " ")
    }

    @available(macOS 11.0, iOS 14.0, *)
    private nonisolated static func unsatisfiedReasonDiagnosticCode(_ reason: NWPath.UnsatisfiedReason) -> String {
        switch reason {
        case .notAvailable:
            return "notAvailable"
        case .cellularDenied:
            return "cellularDenied"
        case .wifiDenied:
            return "wifiDenied"
        case .localNetworkDenied:
            return "localNetworkDenied"
        case .vpnInactive:
            return "vpnInactive"
        @unknown default:
            return "unknown"
        }
    }

    private enum StrictPQCOutboundPreflightAction: Equatable {
        case proceed
        case attemptSignedLANRefresh
        case attemptOOBProtocolIdentityBindingThenRefresh
    }

    struct BootstrapControlExchangeResult {
        let response: AppMessage
        // Native Android USB has no NWEndpoint. nil is a typed route fact, not
        // a failed lookup or permission failure disguised as an empty result.
        let endpoint: NWEndpoint?
        let routeDescription: String
        let connectLatencyMs: Double
        let attemptCount: Int
        let failedAttemptCount: Int
    }

    private struct LocalProtocolIdentityProof: Sendable {
        let algorithm: ProtocolSigningAlgorithm
        let publicKey: Data
        let keyHandle: SigningKeyHandle
        let fingerprint: String
    }

    private struct OutboundProtocolIdentityBindingResult: Sendable {
        let fingerprint: String
        let endpoint: NWEndpoint?
        let transactionReference: String
    }

    /// Uses the canonical MAIN bootstrap route for a dedicated RD handshake.
    /// This does not open/replace MAIN or derive trust from the route address.
    public func prepareLANPQCHandshakePlan(deviceId: String, pinnedFingerprints: Set<String>,
                                         currentConnection: P2PConnection? = nil) async throws -> LANPQCHandshakePlan {
        let candidates = PeerTrustLookup.lookupCandidates(for: deviceId)
        do {
            return try await CryptoProviderFactory.captureLANHandshakePlan(candidates: candidates, pinnedFingerprints: pinnedFingerprints)
        } catch PQCModeSelectionError.negotiatedEvidenceRequired {
            var observedDevices = discoveredDevices
            #if os(macOS)
            observedDevices.append(contentsOf: usbControlTargets.values)
            #endif
            guard let target = Self.uniqueStableProtocolIdentityCandidate(from: [deviceId]),
                  let device = observedDevices.first(where: {
                    Self.uniqueStableProtocolIdentityCandidate(from: Self.stableProtocolIdentityCandidates(for: $0)) == target
                  }) else { throw P2PDiscoveryError.noLiveControlRoute }
            if let observedPin = Self.normalizedFingerprint(device.pubKeyFP), !pinnedFingerprints.contains(observedPin) {
                throw P2PDiscoveryError.strictPQCTrustPreflightFailed("current MAIN advertisement authority mismatch")
            }
            #if os(macOS)
            if let currentConnection, currentConnection.controlTransport == .usb {
                // Rekey has already lowered its status to authenticating. Keep
                // the exact registered cable owner instead of filtering it out
                // through authenticatedConnection and trying a network address.
                guard let bound = usbControlTargets.first(where: {
                    stableConnectionKey(for: $0.value) == stableConnectionKey(for: device)
                }), authenticatedConnections[stableConnectionKey(for: bound.value)] === currentConnection else {
                    throw P2PDiscoveryError.connectionCancelled
                }
                _ = try await attemptOutboundSignedLANKEMRefresh(for: device, targetDeviceId: target,
                    candidates: candidates, endpoints: [.unix(path: USBMultiplexTransport.socketPath)],
                    pinnedProtocolFingerprints: pinnedFingerprints, preferredTargetSuite: nil,
                    usbRoute: .apple(udid: bound.key))
                guard authenticatedConnections[stableConnectionKey(for: bound.value)] === currentConnection else {
                    throw P2PDiscoveryError.connectionCancelled
                }
                return try await CryptoProviderFactory.captureLANHandshakePlan(candidates: candidates,
                    pinnedFingerprints: pinnedFingerprints)
            }
            if authenticatedConnection(to: device)?.controlTransport == .usb,
               let bound = usbControlTargets.first(where: { stableConnectionKey(for: $0.value) == stableConnectionKey(for: device) }) {
                _ = try await attemptOutboundSignedLANKEMRefresh(for: device, targetDeviceId: target,
                    candidates: candidates, endpoints: [.unix(path: USBMultiplexTransport.socketPath)],
                    pinnedProtocolFingerprints: pinnedFingerprints, preferredTargetSuite: nil, usbRoute: .apple(udid: bound.key))
                return try await CryptoProviderFactory.captureLANHandshakePlan(candidates: candidates, pinnedFingerprints: pinnedFingerprints)
            }
            #endif
            let endpoints = try await liveBonjourEndpointAttemptsAwaitingHydration(for: device,
                serviceTypes: [BonjourInteropContract.controlServiceType])
            guard !endpoints.isEmpty else { throw P2PDiscoveryError.noLiveControlRoute }
            _ = try await attemptOutboundSignedLANKEMRefresh(for: device, targetDeviceId: target,
                candidates: candidates, endpoints: endpoints, pinnedProtocolFingerprints: pinnedFingerprints,
                preferredTargetSuite: nil)
            return try await CryptoProviderFactory.captureLANHandshakePlan(candidates: candidates, pinnedFingerprints: pinnedFingerprints)
        }
    }

    private func ensureStrictPQCOutboundPreflightReady(
        for device: DiscoveredDevice,
        endpointAttempts: [NWEndpoint],
        preferredServiceType: String?,
        usbRoute: P2PUSBControlRoute? = nil,
        reconnectBindings: [AuthenticatedHandshakePeerBinding] = []
    ) async throws -> VerifiedLANRefresh? {
        try usbRoute?.checkCurrent()
        let compatibilityModeEnabled = UserDefaults.standard.bool(forKey: "Settings.EnableCompatibilityMode")
        let policy = HandshakePolicy.recommendedDefault(compatibilityModeEnabled: compatibilityModeEnabled)
        guard policy.requirePQC || usbRoute != nil else { return nil }
        guard usbRoute != nil || endpointAttempts.contains(where: {
            isSkyBridgeControlEndpoint($0, device: device, preferredServiceType: preferredServiceType)
        }) else {
            return nil
        }

        let stableTargetCandidates = Self.stableProtocolIdentityCandidates(for: device)
	        guard let targetDeviceId = Self.uniqueStableProtocolIdentityCandidate(from: stableTargetCandidates) else {
	            let reason = "missing stable protocol identity target; refusing endpoint alias target"
	            logger.warning(
	                "⛔️ PIB-1 protocol identity binding failed: peer=\(Self.protocolIdentityLogRedaction, privacy: .public) stage=preflight-identity-binding reason=\(reason, privacy: .public) lifecycle=identity-oob>failed"
	            )
	            throw P2PDiscoveryError.strictPQCTrustPreflightFailed(reason)
	        }

        let candidates = Self.outboundStrictPQCTrustCandidates(for: device, stableTarget: targetDeviceId)
        let modePolicy = try PQCModePolicyStore.standard.snapshot()
        if !modePolicy.selection.strictlyMatchSelectedMode {
            let inventory = try CryptoProviderFactory.captureLANInventory(
                identityAlgorithm: await SettingsManager.shared.committedProtocolIdentityConfiguration().algorithm, policy: modePolicy)
            guard !inventory.suiteWireIds.isEmpty else { throw PQCModeSelectionError.unavailableRuntime }
            var pins = await Self.trustedProtocolFingerprints(provider: DefaultHandshakeTrustProvider(), candidates: candidates)
            if let evidence = await PeerKEMBootstrapStore.shared.signedRefreshEvidence(forCandidates: candidates),
               let fingerprint = evidence.protocolIdentityFingerprint, pins.contains(fingerprint),
               let provenance = evidence.negotiation,
               provenance.requestedSuiteWireIds.sorted() == inventory.suiteWireIds.sorted(),
               provenance.requesterQProfile == inventory.qProfile {
                _ = try provenance.select(mode: modePolicy.selection, locallyReadySuites: inventory.suiteWireIds, localQProfile: inventory.qProfile)
                try PQCModePolicyStore.standard.withCurrent(modePolicy) {}
                return nil
            }
            let endpoints = usbRoute == nil ? Self.strictPQCBootstrapEndpointCandidates(from: endpointAttempts) : endpointAttempts
            guard usbRoute != nil || !endpoints.isEmpty else { throw P2PDiscoveryError.strictPQCTrustPreflightFailed("missing direct LAN bootstrap endpoint") }
            var recovery: String?
            var refreshEndpoints = endpoints
            if pins.isEmpty {
                let binding = try await attemptOutboundOOBProtocolIdentityBinding(for: device,
                    targetDeviceId: targetDeviceId, candidates: candidates, endpoints: endpoints, usbRoute: usbRoute)
                pins = [binding.fingerprint]
                recovery = binding.transactionReference
                refreshEndpoints = Self.prioritizingProvenEndpoint(binding.endpoint, in: endpoints)
            }
            let endpoint = try await attemptOutboundSignedLANKEMRefresh(for: device, targetDeviceId: targetDeviceId,
                candidates: candidates, endpoints: refreshEndpoints, pinnedProtocolFingerprints: pins,
                preferredTargetSuite: nil, recoveryReference: recovery, usbRoute: usbRoute)
            return try PQCModePolicyStore.standard.withCurrent(modePolicy) { endpoint }
        }
        guard let preferredTargetSuite = await Self.preferredStrictPQCOutboundTargetSuite() else {
            throw P2PDiscoveryError.strictPQCTrustPreflightFailed("local PQC provider unavailable")
        }
        let trustProvider = DefaultHandshakeTrustProvider()
        let trustedKEMSuites = await Self.trustedKEMSuites(
            provider: trustProvider,
            candidates: candidates
        )
        var pinnedFingerprints = await Self.trustedProtocolFingerprints(
            provider: trustProvider,
            candidates: candidates
        )
        let signedRefreshEvidence = await PeerKEMBootstrapStore.shared
            .signedRefreshEvidence(forCandidates: candidates)
        let targetSOA = PeerSessionArbiter.soaPeerId(from: targetDeviceId)
        let mustRefreshForReconnect = reconnectBindings.contains { $0.authenticatedRemoteSOAPeerId == targetSOA }
        let preflightAction = Self.strictPQCOutboundPreflightAction(
            trustedPeerKEMSuites: trustedKEMSuites,
            signedRefreshEvidence: signedRefreshEvidence,
            pinnedProtocolFingerprints: pinnedFingerprints,
            preferredTargetSuite: preferredTargetSuite
        )
        guard preflightAction != .proceed || mustRefreshForReconnect else { return nil }

        let bootstrapEndpoints = usbRoute == nil
            ? Self.strictPQCBootstrapEndpointCandidates(from: endpointAttempts)
            : endpointAttempts
        guard usbRoute != nil || !bootstrapEndpoints.isEmpty else {
            throw P2PDiscoveryError.strictPQCTrustPreflightFailed("missing direct LAN bootstrap endpoint")
        }

        var refreshFailure: Error?
        if preflightAction == .attemptSignedLANRefresh || (mustRefreshForReconnect && preflightAction == .proceed) {
            do {
                return try await attemptOutboundSignedLANKEMRefresh(
                    for: device,
                    targetDeviceId: targetDeviceId,
                    candidates: candidates,
                    endpoints: bootstrapEndpoints,
                    pinnedProtocolFingerprints: pinnedFingerprints,
                    preferredTargetSuite: preferredTargetSuite,
                    usbRoute: usbRoute
                )
            } catch {
                refreshFailure = error
                guard Self.shouldAttemptOOBProtocolIdentityBinding(afterSKRFailure: error) else {
                    throw error
                }
                let line = "⛔️ SKR-1 signed LAN KEM refresh failed: peer=\(Self.protocolIdentityLogRedaction) stage=preflight-kem-refresh reason=\(Self.protocolIdentityLogRedaction) pinnedProtocolIdentity=1 lifecycle=missing-kem>failed"
                logger.warning("\(line, privacy: .public)")
                RemoteControlSmokeStatusWriter.append(line)
            }
        }

        var identityBindingCompleted = false
        do {
            let identityBinding = try await attemptOutboundOOBProtocolIdentityBinding(
                for: device,
                targetDeviceId: targetDeviceId,
                candidates: candidates,
                endpoints: bootstrapEndpoints,
                usbRoute: usbRoute
            )
            identityBindingCompleted = true
            pinnedFingerprints = [identityBinding.fingerprint]
            let refreshEndpoints = Self.prioritizingProvenEndpoint(
                identityBinding.endpoint,
                in: bootstrapEndpoints
            )
            return try await attemptOutboundSignedLANKEMRefresh(
                for: device,
                targetDeviceId: targetDeviceId,
                candidates: candidates,
                endpoints: refreshEndpoints,
                pinnedProtocolFingerprints: pinnedFingerprints,
                preferredTargetSuite: preferredTargetSuite,
                recoveryReference: identityBinding.transactionReference,
                usbRoute: usbRoute
            )
        } catch {
            if let discoveryError = error as? P2PDiscoveryError,
               discoveryError.preventsCandidateFallback {
                throw discoveryError
            }
            if let discoveryError = error as? P2PDiscoveryError,
               case .localNetworkPermissionDenied = discoveryError {
                throw discoveryError
            }
            if identityBindingCompleted {
                let line = "⛔️ SKR-1 signed LAN KEM refresh failed: peer=\(Self.protocolIdentityLogRedaction) stage=preflight-kem-refresh reason=\(Self.protocolIdentityLogRedaction) pinnedProtocolIdentity=1 lifecycle=identity-oob>pinned>missing-kem>failed"
                logger.warning("\(line, privacy: .public)")
                RemoteControlSmokeStatusWriter.append(line)
                throw error
            }
            throw P2PDiscoveryError.preflightFailure(error, refreshFailure: refreshFailure)
        }
    }

    private func attemptOutboundOOBProtocolIdentityBinding(
        for device: DiscoveredDevice,
        targetDeviceId: String,
        candidates: [String],
        endpoints: [NWEndpoint],
        usbRoute: P2PUSBControlRoute? = nil,
        mirrorRecovery: TrustMirrorRecoveryAuthorization? = nil
    ) async throws -> OutboundProtocolIdentityBindingResult {
        let requesterIdentity = try await localProtocolIdentityProofForOutboundPIB()
        let requesterDeviceId = try await localOutboundProtocolIdentityDeviceId()
        let nonce = Self.secureRandomNonce()
        let endpointDigest = Self.bootstrapEndpointDigest(for: device, usbRoute: usbRoute)
        let unsignedRequest = AppMessage.ProtocolIdentityBindingRequestPayload(
            requesterDeviceId: requesterDeviceId,
            targetDeviceId: targetDeviceId,
            requestedProtocolSigningAlgorithms: Self.protocolIdentityBindingAlgorithmCandidates(
                activeAlgorithm: requesterIdentity.algorithm
            )
                .map(\.rawValue),
            requesterProtocolSigningAlgorithm: requesterIdentity.algorithm.rawValue,
            requesterProtocolIdentityPublicKey: requesterIdentity.publicKey,
            requesterProtocolIdentityFingerprint: requesterIdentity.fingerprint,
            requesterSignature: Data(),
            policyRequirePQC: true,
            policyAllowClassicFallback: false,
            routeScope: "lan",
            bonjourEndpointDigest: endpointDigest,
            nonce: nonce
        )
        let requesterSignatureProvider = ProtocolSignatureProviderSelector.select(for: requesterIdentity.algorithm)
        let requesterSignature = try await requesterSignatureProvider.sign(
            unsignedRequest.canonicalPreimage,
            key: requesterIdentity.keyHandle
        )
        let request = AppMessage.ProtocolIdentityBindingRequestPayload(
            transactionId: unsignedRequest.transactionId,
            requesterDeviceId: unsignedRequest.requesterDeviceId,
            targetDeviceId: unsignedRequest.targetDeviceId,
            requestedProtocolSigningAlgorithms: unsignedRequest.requestedProtocolSigningAlgorithms,
            requesterProtocolSigningAlgorithm: requesterIdentity.algorithm.rawValue,
            requesterProtocolIdentityPublicKey: requesterIdentity.publicKey,
            requesterProtocolIdentityFingerprint: requesterIdentity.fingerprint,
            requesterSignature: requesterSignature,
            policyRequirePQC: true,
            policyAllowClassicFallback: false,
            routeScope: unsignedRequest.routeScope,
            bonjourEndpointDigest: unsignedRequest.bonjourEndpointDigest,
            nonce: unsignedRequest.nonce,
            sentAt: unsignedRequest.sentAt
        )
        let transactionReference = P2PEvidenceReference.transaction(request.transactionId)

        let connectStartLine = "🔐 PIB-1 protocol identity binding connect-start: peer=\(Self.protocolIdentityLogRedaction) endpoints=\(Self.protocolIdentityLogRedaction) lifecycle=identity-oob>connect"
        logger.info("\(connectStartLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(connectStartLine)

        let candidateResponseTimeoutSeconds =
            P2PProtocolIdentityBindingAdmissionPolicy.candidateResponseTimeoutSeconds
        let finalAckResponseTimeoutSeconds = Self.protocolIdentityBindingResponseTimeoutSeconds()
        let requestLine = "🔐 PIB-1 protocol identity binding request: peer=\(Self.protocolIdentityLogRedaction) endpoint=\(Self.protocolIdentityLogRedaction) pib_ref=\(transactionReference) algorithms=\(request.requestedProtocolSigningAlgorithms.joined(separator: ",")) responseTimeoutSeconds=\(Int(candidateResponseTimeoutSeconds)) lifecycle=identity-oob>request"
        logger.info("\(requestLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(requestLine)
        let exchange = try await exchangeBootstrapControlMessage(
            .protocolIdentityBindingRequest(request),
            endpoints: endpoints,
            timeoutSeconds: candidateResponseTimeoutSeconds,
            targetHasStrongAuthority: true,
            usbRoute: usbRoute
        )

        if case .kemRefreshFailure(let failure) = exchange.response {
            throw Self.protocolIdentityBindingFailure("remote rejected PIB-1 stage=\(failure.stage) reasonCode=\(failure.reasonCode) reason=\(failure.reason)")
        }
        guard case .signedProtocolIdentityBinding(let payload) = exchange.response else {
            throw Self.protocolIdentityBindingFailure("unexpected PIB-1 response type")
        }

        let validated = try payload.validatedForOOBBinding(request: request)
        if usbRoute != nil, let expected = Self.normalizedFingerprint(device.pubKeyFP),
           validated.protocolIdentityFingerprint.lowercased() != expected {
            throw Self.protocolIdentityBindingFailure("USB candidate fingerprint does not match the selected peer")
        }
        guard let algorithm = ProtocolSigningAlgorithm(rawValue: validated.protocolSigningAlgorithm) else {
            throw Self.protocolIdentityBindingFailure("invalid signature algorithm")
        }
        let signatureProvider = ProtocolSignatureProviderSelector.select(for: algorithm)
        let verified = try await signatureProvider.verify(
            validated.signaturePreimage,
            signature: validated.signature,
            publicKey: validated.protocolIdentityPublicKey
        )
        guard verified else {
            throw Self.protocolIdentityBindingFailure("signature verification failed")
        }

        let verifiedLine = "🔐 PIB-1 protocol identity binding signature verified: peer=\(Self.protocolIdentityLogRedaction) pib_ref=\(transactionReference) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) lifecycle=identity-oob>verified"
        logger.info("\(verifiedLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(verifiedLine)

        let approvalRequest = PairingTrustApprovalService.Request(
            peerEndpoint: exchange.routeDescription,
            declaredDeviceId: validated.deviceId,
            policyBindingKey: "PIB-1-peer|\(validated.deviceId)|\(validated.protocolSigningAlgorithm)|\(validated.protocolIdentityFingerprint.lowercased())",
            displayName: validated.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? validated.deviceName!
                : device.name,
            model: device.modelName,
            platform: device.platformName,
            osVersion: device.osVersion,
            protocolIdentityAlgorithm: validated.protocolSigningAlgorithm,
            protocolIdentityFingerprint: validated.protocolIdentityFingerprint.lowercased(),
            protocolIdentityTransactionId: request.transactionId,
            protocolIdentityRequestHashHex: request.canonicalRequestHashHex,
            protocolIdentityCandidateHashHex: validated.canonicalCandidateHashHex,
            protocolIdentitySASTranscriptHashHex: validated.sasTranscriptHashHex(request: request),
            kemKeyCount: 0
        )
        defer {
            PairingTrustApprovalService.shared.clearProtocolIdentityBindingCandidateDisplay(for: approvalRequest.id)
        }
        let approval = await PairingTrustApprovalService.shared.decideProtocolIdentityBindingCandidate(
            for: approvalRequest,
            verificationCode: validated.shortAuthenticationCode(request: request)
        )
        try usbRoute?.checkCurrent()
        guard approval != .reject else {
            throw Self.protocolIdentityBindingFailure("operator rejected PIB-1 verification code")
        }

        // The SAS prompt is intentionally long-lived. Refuse to confirm a
        // candidate that expired while the operator was comparing devices.
        _ = try validated.validatedForOOBBinding(request: request, now: Date())

        let confirmNow = Date()
        let unsignedConfirm = AppMessage.ProtocolIdentityBindingConfirmPayload(
            transactionId: request.transactionId,
            requesterDeviceId: request.requesterDeviceId,
            responderDeviceId: validated.deviceId,
            requesterProtocolIdentityFingerprint: requesterIdentity.fingerprint,
            responderProtocolIdentityFingerprint: validated.protocolIdentityFingerprint,
            requestNonce: request.nonce,
            requestHashHex: request.canonicalRequestHashHex,
            candidateHashHex: validated.canonicalCandidateHashHex,
            sasTranscriptHashHex: validated.sasTranscriptHashHex(request: request),
            confirmationNonce: Self.secureRandomNonce(),
            sentAt: confirmNow,
            expiresAt: P2PProtocolIdentityBindingAdmissionPolicy.boundedChildExpiry(
                parentExpiry: validated.expiresAt,
                issuedAt: confirmNow
            ),
            requesterSignature: Data()
        )
        let confirmSignature = try await requesterSignatureProvider.sign(
            unsignedConfirm.signaturePreimage,
            key: requesterIdentity.keyHandle
        )
        let confirm = AppMessage.ProtocolIdentityBindingConfirmPayload(
            transactionId: unsignedConfirm.transactionId,
            requesterDeviceId: unsignedConfirm.requesterDeviceId,
            responderDeviceId: unsignedConfirm.responderDeviceId,
            requesterProtocolIdentityFingerprint: unsignedConfirm.requesterProtocolIdentityFingerprint,
            responderProtocolIdentityFingerprint: unsignedConfirm.responderProtocolIdentityFingerprint,
            requestNonce: unsignedConfirm.requestNonce,
            requestHashHex: unsignedConfirm.requestHashHex,
            candidateHashHex: unsignedConfirm.candidateHashHex,
            sasTranscriptHashHex: unsignedConfirm.sasTranscriptHashHex,
            confirmationNonce: unsignedConfirm.confirmationNonce,
            sentAt: unsignedConfirm.sentAt,
            expiresAt: unsignedConfirm.expiresAt,
            requesterSignature: confirmSignature
        )
        let confirmationEndpoints = Self.prioritizingProvenEndpoint(
            exchange.endpoint,
            in: endpoints
        )
        let confirmLine = "🔐 PIB-1 protocol identity binding confirm sent: peer=\(Self.protocolIdentityLogRedaction) pib_ref=\(transactionReference) transaction=\(Self.protocolIdentityLogRedaction) lifecycle=identity-oob>confirm"
        logger.info("\(confirmLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(confirmLine)
        let confirmationExchange = try await exchangeBootstrapControlMessage(
            .protocolIdentityBindingConfirm(confirm),
            endpoints: confirmationEndpoints,
            timeoutSeconds: finalAckResponseTimeoutSeconds,
            targetHasStrongAuthority: true,
            usbRoute: usbRoute
        )
        if case .kemRefreshFailure(let failure) = confirmationExchange.response {
            throw Self.protocolIdentityBindingFailure(
                "remote rejected PIB-1 confirmation stage=\(failure.stage) reasonCode=\(failure.reasonCode) reason=\(failure.reason)"
            )
        }
        guard case .signedProtocolIdentityBindingFinalAck(let ack) = confirmationExchange.response else {
            throw Self.protocolIdentityBindingFailure("unexpected PIB-1 final acknowledgement type")
        }
        let validatedAck = try ack.validatedForFinalization(
            request: request,
            candidate: validated,
            confirm: confirm
        )
        guard try await signatureProvider.verify(
            validatedAck.signaturePreimage,
            signature: validatedAck.responderSignature,
            publicKey: validated.protocolIdentityPublicKey
        ) else {
            throw Self.protocolIdentityBindingFailure("PIB-1 final acknowledgement signature invalid")
        }
        try usbRoute?.checkCurrent()
        let promoted: Bool
        do {
            promoted = try await TrustSyncService.shared.recordAuthenticatedRemoteAuthority(
                deviceId: validated.deviceId,
                displayName: validated.deviceName ?? device.name,
                preferredCurrentDeviceId: targetDeviceId,
                knownDeviceIds: candidates + [validated.deviceId] + validated.aliases,
                protocolSigningAlgorithm: algorithm,
                protocolPublicKeyFingerprint: validated.protocolIdentityFingerprint,
                authenticatedProtocolPublicKey: validated.protocolIdentityPublicKey,
                pinSource: .pib1OperatorApproval,
                mirrorRecovery: mirrorRecovery,
                protocolTransactionReference: transactionReference
            )
        } catch TrustSyncError.aliasCleanupFailedAfterAuthoritativeCommit(let cleanupResidue),
                TrustSyncError.fallbackCleanupFailedAfterAuthoritativeCommit(let cleanupResidue) {
            // The authority pin is already durable; post-commit cleanup residue
            // must not fail the completed binding (mirrors PairingIdentityExchangeCommitCoordinator).
            promoted = true
            let residueLine = "⚠️ PIB-1 authority pin committed but post-commit cleanup left residue; binding remains committed lifecycle=identity-oob>pinned-cleanup-residue"
            logger.warning("\(residueLine, privacy: .public) residue=\(cleanupResidue, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(residueLine)
        }
        guard promoted else {
            throw Self.protocolIdentityBindingFailure("authority pin promotion failed")
        }
        let bootstrapCachePersisted = await PeerProtocolIdentityBootstrapStore.shared.upsert(
            deviceIds: candidates + [validated.deviceId] + validated.aliases,
            fingerprints: [validated.protocolIdentityFingerprint]
        )
        if !bootstrapCachePersisted {
            let cacheLine = "⚠️ PIB-1 requester derived bootstrap cache persistence failed after authoritative TrustSync commit; future bootstrap will fail closed until rebuilt lifecycle=identity-oob>cache-persist-failed"
            logger.error("\(cacheLine, privacy: .public)")
            RemoteControlSmokeStatusWriter.append(cacheLine)
        }

        let pinnedLine = "🔐 PIB-1 protocol identity binding pinned: peer=\(Self.protocolIdentityLogRedaction) pib_ref=\(transactionReference) deviceId=\(Self.protocolIdentityLogRedaction) fingerprint=\(Self.protocolIdentityLogRedaction) code=\(Self.protocolIdentityLogRedaction) operator=\(approval.rawValue) lifecycle=identity-oob>pinned"
        logger.info("\(pinnedLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(pinnedLine)
        let completedLine = "🔐 PIB-1 v3 protocol identity binding final acknowledgement verified and pinned: peer=\(Self.protocolIdentityLogRedaction) pib_ref=\(transactionReference) transaction=\(Self.protocolIdentityLogRedaction) lifecycle=identity-oob>final-ack>pinned"
        logger.info("\(completedLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(completedLine)
        return OutboundProtocolIdentityBindingResult(
            fingerprint: validated.protocolIdentityFingerprint.lowercased(),
            endpoint: confirmationExchange.endpoint,
            transactionReference: transactionReference
        )
    }

    private func attemptOutboundSignedLANKEMRefresh(
        for device: DiscoveredDevice,
        targetDeviceId: String,
        candidates: [String],
        endpoints: [NWEndpoint],
        pinnedProtocolFingerprints: Set<String>,
        preferredTargetSuite: CryptoSuite?,
        recoveryReference: String? = nil,
        usbRoute: P2PUSBControlRoute? = nil
    ) async throws -> VerifiedLANRefresh {
        let modePolicy = try PQCModePolicyStore.standard.snapshot()
        let inventory = try CryptoProviderFactory.captureLANInventory(identityAlgorithm: try await SettingsManager.shared.committedProtocolIdentityConfiguration().algorithm, policy: modePolicy)
        let negotiate = !modePolicy.selection.strictlyMatchSelectedMode
        let requestedSuites = inventory.suiteWireIds.map(CryptoSuite.init(wireId:))
        guard !requestedSuites.isEmpty else { throw PQCModeSelectionError.unavailableRuntime }
        let requesterDeviceId = try await localOutboundProtocolIdentityDeviceId()
        let requesterProof = try await localProtocolIdentityProofForOutboundPIB()
        let requesterFingerprint = requesterProof.fingerprint
        let request = AppMessage.KEMRefreshRequestPayload(
            version: negotiate ? SignedKEMRefreshNegotiation.version : requestedSuites == [.qperiaptABI2PolicyBound]
                ? AppMessage.KEMRefreshRequestPayload.qPeriaptVersion
                : AppMessage.KEMRefreshRequestPayload.currentVersion,
            requesterDeviceId: requesterDeviceId,
            targetDeviceId: targetDeviceId,
            requesterProtocolIdentityFingerprint: requesterFingerprint,
            targetProtocolIdentityFingerprint: pinnedProtocolFingerprints.count == 1 ? pinnedProtocolFingerprints.sorted().first : nil,
            requestedSuiteWireIds: requestedSuites.map(\.wireId),
            policyRequirePQC: true,
            policyAllowClassicFallback: false,
            routeScope: "lan",
            bonjourEndpointDigest: Self.bootstrapEndpointDigest(for: device, usbRoute: usbRoute),
            nonce: Self.secureRandomNonce(),
            platform: negotiate ? QPeriaptPlatformPolicy.localPlatformName() : nil,
            osVersion: negotiate ? QPeriaptPlatformPolicy.localOSVersionString() : nil,
            qPeriaptAuthProfile: negotiate ? inventory.qProfile : nil
        )

        let connectStartLine = "🔐 SKR-1 signed LAN KEM refresh connect-start: peer=\(Self.protocolIdentityLogRedaction) endpointCount=\(endpoints.count) pinnedProtocolIdentity=\(pinnedProtocolFingerprints.isEmpty ? 0 : 1) missingPeerKEM=1 lifecycle=missing-kem>connect"
        logger.info("\(connectStartLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(connectStartLine)
        let startedAt = Date()
        let responseTimeoutSeconds = Self.signedLANRefreshResponseTimeoutSeconds()
        guard let requestReference = P2PEvidenceReference.requestHash(request.canonicalRequestHashHex) else {
            throw Self.signedLANRefreshFailure("canonical SKR request hash is invalid")
        }
        let recoveryLabel = recoveryReference ?? "-"
        let requestLine = "🔐 SKR-1 signed LAN KEM refresh request: phase=prepared peer=\(Self.protocolIdentityLogRedaction) endpoint=\(Self.protocolIdentityLogRedaction) skr_ref=\(requestReference) recovery_ref=\(recoveryLabel) requesterProtocolIdentity=\(Self.protocolIdentityLogRedaction) suites=\(requestedSuites.map(\.rawValue).joined(separator: ",")) suiteWireIds=\(requestedSuites.map { String(format: "0x%04X", $0.wireId) }.joined(separator: ",")) responseTimeoutSeconds=\(Int(responseTimeoutSeconds)) pinnedProtocolIdentity=\(pinnedProtocolFingerprints.isEmpty ? 0 : 1) missingPeerKEM=1 lifecycle=missing-kem>request"
        logger.info("\(requestLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(requestLine)
        let exchange = try await exchangeBootstrapControlMessage(
            .kemRefreshRequest(request),
            endpoints: endpoints,
            timeoutSeconds: responseTimeoutSeconds,
            targetHasStrongAuthority: true,
            usbRoute: usbRoute
        )

        if case .kemRefreshFailure(let failure) = exchange.response {
            if failure.reasonCode == "missing_requested_pqc_kem" {
                throw P2PDiscoveryError.peerPQCSuiteUnavailable
            }
            throw Self.signedLANRefreshFailure("remote rejected SKR-1 stage=\(failure.stage) reasonCode=\(failure.reasonCode)")
        }
        guard case .signedKEMRefresh(let payload) = exchange.response else {
            throw Self.signedLANRefreshFailure("unexpected SKR-1 response type")
        }

        let minimumGeneration = await PeerKEMBootstrapStore.shared.maximumKEMGeneration(forCandidates: candidates)
        let validated = try payload.validatedForStrictPQCImport(
            request: request,
            pinnedProtocolFingerprints: pinnedProtocolFingerprints,
            minimumGeneration: minimumGeneration
        )
        let payloadHashHex = SHA256.hash(data: validated.signaturePreimage)
            .map { String(format: "%02x", $0) }
            .joined()
        guard let payloadReference = P2PEvidenceReference.payloadHash(payloadHashHex) else {
            throw Self.signedLANRefreshFailure("canonical SKR payload hash is invalid")
        }
        try PQCModePolicyStore.standard.withCurrent(modePolicy) {}
        try usbRoute?.checkCurrent()
        try await PeerKEMBootstrapStore.shared.upsertSignedKEMRefresh(
            deviceIds: candidates + [targetDeviceId, validated.deviceId] + validated.aliases,
            payload: validated,
            request: request,
            pinnedProtocolFingerprints: pinnedProtocolFingerprints,
            minimumGeneration: minimumGeneration
        )
        await PeerProtocolIdentityBootstrapStore.shared.upsert(
            deviceIds: candidates + [targetDeviceId, validated.deviceId] + validated.aliases,
            fingerprints: [validated.protocolIdentityFingerprint]
        )
        let importedSuites = validated.kemPublicKeys
            .map { CryptoSuite(wireId: $0.suiteWireId).rawValue }
            .sorted()
            .joined(separator: ",")
        let totalLatencyMs = Date().timeIntervalSince(startedAt) * 1_000.0
	        let verifiedLine = String(
	            format: "🔐 SKR-1 signed LAN KEM refresh verified and imported: peer=%@ skr_ref=%@ payload_ref=%@ recovery_ref=%@ suites=%@ wireId=%@ pinnedProtocolIdentity=1 signature=verified requestHash=bound latencyMs=%.1f connectLatencyMs=%.1f retryCount=%d lifecycle=served>verified metricScope=application-control-channel",
	            Self.protocolIdentityLogRedaction,
	            requestReference,
	            payloadReference,
	            recoveryLabel,
	            importedSuites,
	            validated.kemPublicKeys.map { String(format: "0x%04X", $0.suiteWireId) }.sorted().joined(separator: ","),
            totalLatencyMs,
            exchange.connectLatencyMs,
            max(0, exchange.attemptCount - 1)
        )
        logger.info("\(verifiedLine, privacy: .public)")
        RemoteControlSmokeStatusWriter.append(verifiedLine)

        let evidence = await PeerKEMBootstrapStore.shared.signedRefreshEvidence(forCandidates: candidates)
        guard negotiate || Self.signedRefreshEvidenceSatisfiesStrictPQC(evidence, preferredTargetSuite: preferredTargetSuite) else {
            throw Self.signedLANRefreshFailure("SKR-1 completed but strict suite still unsatisfied")
        }
        guard let signer = ProtocolSigningAlgorithm(rawValue: validated.protocolSigningAlgorithm) else {
            throw Self.signedLANRefreshFailure("invalid signed refresh protocol algorithm")
        }
        return try PQCModePolicyStore.standard.withCurrent(modePolicy) {
            VerifiedLANRefresh(endpoint: exchange.endpoint, peer: VerifiedLANReconnectPeer(deviceId: validated.deviceId,
                authority: AuthenticatedRemoteAuthority(protocolSigningAlgorithm: signer,
                    protocolPublicKeyFingerprint: validated.protocolIdentityFingerprint, protocolPublicKey: validated.protocolIdentityPublicKey)))
        }
    }

    func exchangeBootstrapControlMessage(
        _ message: AppMessage,
        endpoints: [NWEndpoint],
        timeoutSeconds: TimeInterval,
        targetHasStrongAuthority: Bool,
        usbRoute: P2PUSBControlRoute? = nil
    ) async throws -> BootstrapControlExchangeResult {
        #if os(macOS)
        if let usbRoute, case .android(let channel) = usbRoute {
            // Native USB owns its exact attachment and one fresh stream per
            // request. Do not enumerate or retry any network endpoint here.
            guard endpoints.isEmpty else { throw P2PDiscoveryError.noConnectableEndpoint }
            guard timeoutSeconds.isFinite && timeoutSeconds > 0 && timeoutSeconds <= 315 else {
                throw USBHostMultiplexError.invalidTimeout
            }
            let response = try await channel.exchange(try JSONEncoder().encode(message),
                timeout: .seconds(timeoutSeconds))
            let decoded = try AppMessage.decodeWireMessage(
                from: Self.normalizeInboundControlFrame(response.body))
            let opened = response.openingDuration.components
            let latency = Double(opened.seconds) * 1_000 + Double(opened.attoseconds) / 1_000_000_000_000_000
            try usbRoute.checkCurrent()
            return BootstrapControlExchangeResult(response: decoded, endpoint: nil,
                routeDescription: usbRoute.description,
                connectLatencyMs: latency, attemptCount: 1, failedAttemptCount: 0)
        }
        #endif
        let operation: String
        switch message {
        case .kemRefreshRequest: operation = "kem-refresh"
        case .protocolIdentityBindingRequest: operation = "identity-request"
        case .protocolIdentityBindingConfirm: operation = "identity-confirm"
        case .usbPeerDiscoveryRequest: operation = "peer-discovery"
        case .handshakeConfigurationRequest: operation = "handshake-configuration"
        default: operation = "control"
        }
        var lastError: Error?
        var localNetworkPermissionError: Error?
        var failedAttemptCount = 0
        for (index, endpoint) in endpoints.enumerated() {
            try Task.checkCancellation()
            let connection: NWConnection
            if let usbUDID = usbRoute?.appleUDID {
                #if os(macOS)
                connection = try await USBMultiplexTransport.openControl(udid: usbUDID)
                #else
                throw P2PDiscoveryError.noConnectableEndpoint
                #endif
            } else {
                connection = makeConnection(to: endpoint, securityPlan: .plainTCP, interfacePreference: .automatic)
            }
            let connectionID = UUID().uuidString
            var stage = "connect"
            let connectStartedAt = Date()
            logger.info("bootstrap-control-attempt connection=\(connectionID, privacy: .public) operation=\(operation, privacy: .public) index=\(index) endpointClass=\(Self.smokeEndpointClass(endpoint), privacy: .public) peerToPeer=\(Self.shouldIncludePeerToPeer(for: endpoint)) endpointRef=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(endpoint.debugDescription), privacy: .public)")
            RemoteControlSmokeStatusWriter.append(
                "bootstrap-control-attempt index=\(index) endpointClass=\(Self.smokeEndpointClass(endpoint)) peerToPeer=\(Self.shouldIncludePeerToPeer(for: endpoint) ? 1 : 0) endpoint=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(endpoint.debugDescription))"
            )
            do {
                if usbRoute == nil {
                    try await waitForBootstrapControlConnection(
                        connection,
                        endpoint: endpoint,
                        attemptIndex: index,
                        timeoutSeconds: min(10, max(3, timeoutSeconds))
                    )
                }
                stage = "verify-target"
                // A USB connection's socket peer is the OS multiplexer. The
                // remote device is still checked by the signed PIB/handshake ID.
                if usbRoute == nil, let evidence = readyConnectionLocalTargetEvidence(
                    connection,
                    targetHasStrongAuthority: targetHasStrongAuthority
                ) {
                    connection.cancel()
                    throw evidence == .authorityConflict
                        ? P2PDiscoveryError.targetAuthorityConflict
                        : P2PDiscoveryError.localDeviceTarget
                }
                let connectLatencyMs = Date().timeIntervalSince(connectStartedAt) * 1_000.0
                logger.info("bootstrap-control-ready index=\(index) connectLatencyMs=\(connectLatencyMs)")
                RemoteControlSmokeStatusWriter.append(
                    String(
                        format: "bootstrap-control-ready index=%d endpointClass=%@ connectLatencyMs=%.1f",
                        index,
                        Self.smokeEndpointClass(endpoint),
                        connectLatencyMs
                    )
                )
                stage = "encode-request"
                let frame = try JSONEncoder().encode(message)
                stage = "send-request"
                try await sendBootstrapFrame(frame, over: connection)
                logger.info("bootstrap-control-request-sent connection=\(connectionID, privacy: .public) operation=\(operation, privacy: .public) index=\(index)")
                stage = "receive-response"
                let responseFrame = try await Self.receiveBootstrapFrame(
                    over: connection,
                    timeoutSeconds: timeoutSeconds
                )
                connection.cancel()
                stage = "decode-response"
                let decoded = try AppMessage.decodeWireMessage(
                    from: Self.normalizeInboundControlFrame(responseFrame)
                )
                return BootstrapControlExchangeResult(
                    response: decoded,
                    endpoint: endpoint,
                    routeDescription: usbRoute?.description ?? endpoint.debugDescription,
                    connectLatencyMs: connectLatencyMs,
                    attemptCount: index + 1,
                    failedAttemptCount: failedAttemptCount
                )
            } catch {
                if error is CancellationError || Task.isCancelled {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    throw CancellationError()
                }
                logger.warning("bootstrap control exchange failed connection=\(connectionID, privacy: .public) operation=\(operation, privacy: .public) stage=\(stage, privacy: .public) candidate=\(index) endpointClass=\(Self.smokeEndpointClass(endpoint), privacy: .public) error=\(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
                if let discoveryError = error as? P2PDiscoveryError,
                   discoveryError.preventsCandidateFallback {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    throw discoveryError
                }
                failedAttemptCount += 1
                lastError = error
                if let discoveryError = error as? P2PDiscoveryError,
                   case .localNetworkPermissionDenied = discoveryError {
                    localNetworkPermissionError = discoveryError
                }
                connection.cancel()
                RemoteControlSmokeStatusWriter.append(
                    "bootstrap-control-failed index=\(index) endpointClass=\(Self.smokeEndpointClass(endpoint)) error=\(SkyBridgeDiagnosticRedaction.errorSummary(error))"
                )
            }
        }
        throw localNetworkPermissionError
            ?? lastError
            ?? P2PDiscoveryError.connectionCancelled
    }

    private func waitForBootstrapControlConnection(
        _ connection: NWConnection,
        endpoint: NWEndpoint,
        attemptIndex: Int,
        timeoutSeconds: TimeInterval
    ) async throws {
        let cancellationHandle = ConnectionWaitCancellationHandle()
        let connectionLogger = logger
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let context = WaitForConnectionContext(continuation: continuation)
                cancellationHandle.install(context, connection: connection)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        context.complete(.success(())) {
                            connection.stateUpdateHandler = nil
                        }
                    case .waiting(let error):
                        let path = connection.currentPath
                        if context.shouldReportWaiting() {
                            connectionLogger.info("bootstrap-control-waiting index=\(attemptIndex) \(Self.bootstrapConnectionWaitingSummary(error, path: path), privacy: .public)")
                            RemoteControlSmokeStatusWriter.append(
                                "bootstrap-control-waiting index=\(attemptIndex) endpointClass=\(Self.smokeEndpointClass(endpoint)) \(Self.bootstrapConnectionWaitingSummary(error, path: path))"
                            )
                        }
                        if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                            error: error,
                            path: path
                        ) {
                            context.complete(.failure(P2PDiscoveryError.localNetworkPermissionDenied)) {
                                connection.stateUpdateHandler = nil
                            }
                        }
                    case .failed(let error):
                        let failure: Error
                        if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                            error: error,
                            path: connection.currentPath
                        ) {
                            failure = P2PDiscoveryError.localNetworkPermissionDenied
                        } else {
                            failure = error
                        }
                        context.complete(.failure(failure)) {
                            connection.stateUpdateHandler = nil
                        }
                    case .cancelled:
                        context.complete(.failure(P2PDiscoveryError.connectionCancelled)) {
                            connection.stateUpdateHandler = nil
                        }
                    default:
                        break
                    }
                }
                guard !Task.isCancelled else {
                    cancellationHandle.cancel(connection: connection)
                    return
                }
                connection.start(queue: outboundConnectionQueue)
                context.timeoutTask = Task {
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let failure: Error
                    if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                        path: connection.currentPath
                    ) {
                        failure = P2PDiscoveryError.localNetworkPermissionDenied
                    } else {
                        failure = P2PDiscoveryError.timeout
                    }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    context.complete(.failure(failure))
                }
            }
        } onCancel: {
            cancellationHandle.cancel(connection: connection)
        }
    }

    private func sendBootstrapFrame(_ data: Data, over connection: NWConnection) async throws {
        let framed = try P2PControlFramePolicy.frame(body: data)
        try await Self.sendContent(framed, over: connection, timeoutSeconds: 5.0)
    }

    /// Races a bootstrap frame against a deadline without leaving an
    /// uncancellable `NWConnection.receive` continuation behind. Cancelling
    /// the connection is the only reliable way to unblock Network.framework's
    /// receive callback, so every unsuccessful exit closes the connection
    /// before the task group waits for its children.
    nonisolated static func receiveBootstrapFrame(
        over connection: NWConnection,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        let reader = FramedReader.nwConnection(connection)
        return try await raceBootstrapReceive(
            timeoutSeconds: timeoutSeconds,
            cancelReceive: { connection.cancel() },
            receive: { try await reader.receiveFrame() }
        )
    }

    nonisolated static func raceBootstrapReceive(
        timeoutSeconds: TimeInterval,
        cancelReceive: @escaping @Sendable () -> Void,
        receive: @escaping @Sendable () async throws -> Data
    ) async throws -> Data {
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await receive()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeoutSeconds))
                    throw P2PDiscoveryError.timeout
                }

                do {
                    guard let result = try await group.next() else {
                        throw P2PDiscoveryError.connectionCancelled
                    }
                    group.cancelAll()
                    return result
                } catch {
                    // `group.cancelAll()` does not cancel an outstanding
                    // Network.framework receive callback. Close first so
                    // task-group teardown cannot wait forever.
                    cancelReceive()
                    group.cancelAll()
                    throw error
                }
            }
        } onCancel: {
            cancelReceive()
        }
    }

    private func localProtocolIdentityProofForOutboundPIB(
        targetFingerprint: String? = nil
    ) async throws -> LocalProtocolIdentityProof {
        let normalizedTargetFingerprint = Self.normalizedFingerprint(targetFingerprint)
        let active = try await CommittedLocalProtocolIdentitySnapshot.loadActive()
        if normalizedTargetFingerprint == nil
            || normalizedTargetFingerprint == active.authoritativeFingerprint {
            return LocalProtocolIdentityProof(
                algorithm: active.algorithm,
                publicKey: active.publicKey,
                keyHandle: active.keyHandle,
                fingerprint: active.authoritativeFingerprint
            )
        }
        let identities = try await CommittedLocalProtocolIdentitySnapshot
            .loadActiveAndCompatibility()
        if let identity = identities.first(where: {
            normalizedTargetFingerprint == $0.authoritativeFingerprint
        }) {
            return LocalProtocolIdentityProof(
                algorithm: identity.algorithm,
                publicKey: identity.publicKey,
                keyHandle: identity.keyHandle,
                fingerprint: identity.authoritativeFingerprint
            )
        }
        throw Self.protocolIdentityBindingFailure("missing local protocol identity proof")
    }

    nonisolated static func protocolIdentityBindingAlgorithmCandidates(
        activeAlgorithm: ProtocolSigningAlgorithm
    ) -> [ProtocolSigningAlgorithm] {
        var seen = Set<ProtocolSigningAlgorithm>()
        return [activeAlgorithm, .mlDSA65, .ed25519].filter {
            seen.insert($0).inserted
        }
    }

    private func localOutboundProtocolIdentityDeviceId() async throws -> String {
        let raw = try await SelfIdentityProvider.shared
            .protocolIdentityDeviceId(allowCreate: true)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Self.protocolIdentityBindingFailure("local device id unavailable")
        }
        return trimmed
    }

    private nonisolated static func cryptoProviderSupportedSuites(
        policy: CryptoProviderFactory.SelectionPolicy
    ) async -> [CryptoSuite] {
        await Task.detached(priority: .utility) {
            // Bootstrap must request the same key family as the actual LAN
            // handshake, including an explicitly admitted Q provider.
            P2PConnection.makeHandshakeCryptoProvider(policy: policy).supportedSuites
        }.value
    }

    static func preferredStrictPQCOutboundTargetSuite() async -> CryptoSuite? {
        await cryptoProviderSupportedSuites(policy: .requirePQC)
            .first(where: { $0.isPQCGroup && $0.isNegotiable })?
            .canonicalKEMSuite
    }

    static func signedLANRefreshRequestedSuites(preferredTargetSuite: CryptoSuite?) async -> [CryptoSuite] {
        if preferredTargetSuite?.canonicalKEMSuite == .qperiaptABI2PolicyBound {
            return [.qperiaptABI2PolicyBound]
        }
        let providerSuites = await cryptoProviderSupportedSuites(policy: .requirePQC)
            .filter { $0.isPQCGroup && $0.isNegotiable && $0.canonicalKEMSuite != .qperiaptABI2PolicyBound }
            .map(\.canonicalKEMSuite)
        var suites = providerSuites
        if let preferred = preferredTargetSuite?.canonicalKEMSuite, preferred.isNegotiable, preferred.isPQCGroup {
            suites.insert(preferred, at: 0)
        }
        var seen = Set<UInt16>()
        let unique = suites.filter { suite in
            guard suite.isNegotiable, suite.isPQCGroup else { return false }
            return seen.insert(suite.wireId).inserted
        }
        return unique.isEmpty ? [.mlkem768MLDSA65] : unique
    }

    private static func strictPQCOutboundPreflightAction(
        trustedPeerKEMSuites: Set<CryptoSuite>,
        signedRefreshEvidence: PeerKEMBootstrapStore.SignedRefreshEvidence?,
        pinnedProtocolFingerprints: Set<String>,
        preferredTargetSuite: CryptoSuite?
    ) -> StrictPQCOutboundPreflightAction {
        let normalizedPins = Set(pinnedProtocolFingerprints.compactMap(normalizedFingerprint))
        guard !normalizedPins.isEmpty else {
            return .attemptOOBProtocolIdentityBindingThenRefresh
        }
        if signedRefreshEvidenceSatisfiesStrictPQC(
            signedRefreshEvidence,
            preferredTargetSuite: preferredTargetSuite
        ) {
            return .proceed
        }
        if signedRefreshEvidence == nil {
            return .attemptOOBProtocolIdentityBindingThenRefresh
        }
        if canSatisfyStrictPQCWithTrustedKEM(
            trustedPeerKEMSuites: trustedPeerKEMSuites,
            preferredTargetSuite: preferredTargetSuite
        ) {
            return .attemptSignedLANRefresh
        }
        return .attemptSignedLANRefresh
    }

    private static func canSatisfyStrictPQCWithTrustedKEM(
        trustedPeerKEMSuites: Set<CryptoSuite>,
        preferredTargetSuite: CryptoSuite?
    ) -> Bool {
        if let preferredTargetSuite {
            return trustedPeerKEMSuites.contains {
                suiteSupportsTargetKEM($0, target: preferredTargetSuite)
            }
        }
        return trustedPeerKEMSuites.contains(where: { $0.isPQCGroup })
    }

    static func suiteSupportsTargetKEM(_ availableSuite: CryptoSuite, target: CryptoSuite) -> Bool {
        availableSuite.canonicalKEMSuite == target.canonicalKEMSuite
    }

    private static func signedRefreshEvidenceSatisfiesStrictPQC(
        _ evidence: PeerKEMBootstrapStore.SignedRefreshEvidence?,
        preferredTargetSuite: CryptoSuite?
    ) -> Bool {
        guard let evidence else { return false }
        let suites = Set(evidence.suiteWireIds.map(CryptoSuite.init(wireId:)))
        return canSatisfyStrictPQCWithTrustedKEM(
            trustedPeerKEMSuites: suites,
            preferredTargetSuite: preferredTargetSuite
        )
    }

    private static func shouldAttemptOOBProtocolIdentityBinding(afterSKRFailure error: Error) -> Bool {
        let reason = error.localizedDescription.lowercased()
        return reason.contains("requester protocol identity fingerprint not pinned")
            || reason.contains("requester_protocol_identity_not_pinned")
            || reason.contains("missing requester protocol identity")
            || reason.contains("pinned protocol identity mismatch")
            || reason.contains("pinned_protocol_identity_mismatch")
            || reason.contains("missing pinned protocol identity")
            || reason.contains("missing_pinned")
    }

    private static func trustedKEMSuites(
        provider: DefaultHandshakeTrustProvider,
        candidates: [String]
    ) async -> Set<CryptoSuite> {
        var suites = Set<CryptoSuite>()
        for candidate in candidates {
            suites.formUnion(await provider.trustedKEMPublicKeys(for: candidate).keys)
        }
        return suites
    }

    private static func trustedProtocolFingerprints(
        provider: DefaultHandshakeTrustProvider,
        candidates: [String]
    ) async -> Set<String> {
        var fingerprints = Set<String>()
        for candidate in candidates {
            fingerprints.formUnion(await provider.trustedFingerprints(for: candidate))
        }
        return Set(fingerprints.compactMap(normalizedFingerprint))
    }

    private static func strictPQCBootstrapEndpointCandidates(from endpointAttempts: [NWEndpoint]) -> [NWEndpoint] {
        let service = endpointAttempts.filter { endpoint in
            if case .service = endpoint { return true }
            return false
        }
        let directRoutable = endpointAttempts.filter { endpoint in
            guard case .hostPort(let host, _) = endpoint else { return false }
            return isRoutableBootstrapHost(String(describing: host))
        }
        let directAny = endpointAttempts.filter { endpoint in
            if case .hostPort = endpoint { return true }
            return false
        }
        var seen = Set<String>()
        return (directRoutable + directAny + service).filter { endpoint in
            let key = endpoint.debugDescription
            return seen.insert(key).inserted
        }
    }

    /// Keeps the exact endpoint that completed an authenticated bootstrap exchange
    /// at the front of subsequent phases without adding or weakening any route.
    nonisolated static func prioritizingProvenEndpoint(
        _ provenEndpoint: NWEndpoint?,
        in endpoints: [NWEndpoint]
    ) -> [NWEndpoint] {
        guard let provenEndpoint else { return endpoints }
        let provenKey = provenEndpoint.debugDescription
        guard let index = endpoints.firstIndex(where: {
            $0.debugDescription == provenKey
        }), index != endpoints.startIndex else {
            return endpoints
        }

        var prioritized = endpoints
        prioritized.insert(prioritized.remove(at: index), at: prioritized.startIndex)
        return prioritized
    }

    private static func isRoutableBootstrapHost(_ raw: String) -> Bool {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        if let scope = value.firstIndex(of: "%") {
            value = String(value[..<scope])
        }
        if IPv4Address(value) != nil {
            return !isNonRoutableIPv4Endpoint(value)
        }
        if IPv6Address(value) != nil {
            return value != "::" && value != "::1" && !value.hasPrefix("fe80:") && !value.hasPrefix("ff")
        }
        return true
    }

    private static func outboundStrictPQCTrustCandidates(
        for device: DiscoveredDevice,
        stableTarget: String
    ) -> [String] {
        var ordered = [String]()
        var seen = Set<String>()
        func append(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  seen.insert(trimmed).inserted else {
                return
            }
            ordered.append(trimmed)
        }
        append(stableTarget)
        for candidate in stableProtocolIdentityCandidates(for: device) {
            append(candidate)
        }
        for candidate in P2PDiscoveryKEMAliasRepairPolicy.aliasRepairCandidates(for: device) {
            append(candidate)
        }
        return ordered
    }

    private static func stableProtocolIdentityCandidates(for device: DiscoveredDevice) -> [String] {
        var ordered = [String]()
        var seen = Set<String>()
        func appendStable(_ raw: String?) {
            guard let stable = PeerTrustLookup.persistentDeviceId(from: raw),
                  seen.insert(stable).inserted else {
                return
            }
            ordered.append(stable)
        }
        appendStable(device.deviceId)
        appendStable(device.uniqueIdentifier)
        for routeIdentifier in device.routeIdentifiers {
            appendStable(routeIdentifier)
        }
        return ordered
    }

    private static func uniqueStableProtocolIdentityCandidate(from candidates: [String]) -> String? {
        var stableCandidates = [String]()
        var seen = Set<String>()
        for candidate in candidates {
            guard let stable = PeerTrustLookup.persistentDeviceId(from: candidate),
                  seen.insert(stable).inserted else {
                continue
            }
            stableCandidates.append(stable)
        }
        return stableCandidates.count == 1 ? stableCandidates[0] : nil
    }

    private static func bootstrapEndpointDigest(for device: DiscoveredDevice, usbRoute: P2PUSBControlRoute? = nil) -> String? {
        if let usbRoute {
            let material = usbRoute.digestMaterial(peerID: device.deviceId ?? "")
            return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let material = [
            device.uniqueIdentifier,
            device.ipv4,
            device.ipv6,
            device.services.sorted().joined(separator: ","),
            device.portMap.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "|")
        guard !material.isEmpty else { return nil }
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func secureRandomNonce(count: Int = 24) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: UInt8.min...UInt8.max)
            }
        }
        return Data(bytes)
    }

    private static func normalizedFingerprint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.count == 64, value.allSatisfy(\.isHexDigit) else { return nil }
        return value
    }

    nonisolated private static func signedLANRefreshFailure(_ reason: String) -> NSError {
        NSError(
            domain: "SkyBridge.SignedLANRefresh",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: reason]
        )
    }

    nonisolated private static func protocolIdentityBindingFailure(_ reason: String) -> NSError {
        NSError(
            domain: "SkyBridge.ProtocolIdentityBinding",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: reason]
        )
    }

    private static func protocolIdentityBindingResponseTimeoutSeconds() -> Double {
        guard let raw = ProcessInfo.processInfo.environment["SKYBRIDGE_PIB_APPROVAL_TIMEOUT_SECONDS"],
              let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return P2PProtocolIdentityBindingAdmissionPolicy
                .defaultFinalAckResponseTimeoutSeconds
        }
        return Double(min(max(value + 15, 45), 315))
    }

    nonisolated static func signedLANRefreshResponseTimeoutSeconds() -> Double {
        30
    }

    private nonisolated static func isNonRoutableIPv4Endpoint(_ value: String) -> Bool {
        guard IPv4Address(value) != nil else { return false }
        return value.hasPrefix("169.254.")
            || value.hasPrefix("127.")
            || value.hasPrefix("0.")
            || value == "255.255.255.255"
    }

    private func interfacePreferences(
        for endpoint: NWEndpoint,
        preferUSBRoute: Bool
    ) -> [InterfacePreference] {
        guard preferUSBRoute else { return [.automatic] }
        if case .hostPort = endpoint {
            return [.wiredEthernetOnly, .automatic]
        }
        return [.automatic]
    }

    private func stableConnectionKey(for device: DiscoveredDevice) -> String {
        Self.handshakeDeviceIdentifier(for: device)
    }

    static func handshakeDeviceIdentifier(for device: DiscoveredDevice) -> String {
        P2PDiscoveryKEMAliasRepairPolicy.handshakeDeviceIdentifier(for: device)
    }

    private func repairPeerKEMBootstrapAliasesIfNeeded(for device: DiscoveredDevice) async {
        let handshakeId = Self.handshakeDeviceIdentifier(for: device)
        let aliases = Self.kemBootstrapAliasRepairCandidates(for: device)
        guard !handshakeId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !aliases.isEmpty else {
            return
        }

        let provider = DefaultHandshakeTrustProvider()
        let directKeys = await provider.trustedKEMPublicKeys(for: handshakeId)
        guard directKeys.isEmpty else { return }

        for alias in aliases where alias != handshakeId {
            let aliasKeys = await provider.trustedKEMPublicKeys(for: alias)
            guard !aliasKeys.isEmpty else { continue }
            let kemKeys = P2PDiscoveryKEMAliasRepairPolicy.kemPublicKeys(from: aliasKeys)
            await PeerKEMBootstrapStore.shared.upsert(
                deviceIds: aliases,
                kemPublicKeys: kemKeys
	            )
	            logger.info(
	                "🔧 已修复 P2P KEM bootstrap 缓存别名: selected=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(handshakeId), privacy: .public) alias=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(alias), privacy: .public) keys=\(kemKeys.count)"
	            )
	            return
	        }

        guard let record = Self.uniqueKEMTrustRecordForAliasRepair(
            device: device,
            records: TrustSyncService.shared.activeTrustRecords
        ) else {
            return
        }
        let kemKeys = KEMPublicKeyInfo.normalizedValidKeys(record.kemPublicKeys ?? [])
        guard !kemKeys.isEmpty else { return }

        await PeerKEMBootstrapStore.shared.upsert(
            deviceIds: aliases + PeerTrustLookup.recordLookupCandidates(record),
            kemPublicKeys: kemKeys
	        )
	        logger.info(
	            "🔧 已修复 P2P KEM 信任记录别名: selected=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(handshakeId), privacy: .public) trust=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(record.deviceId), privacy: .public) keys=\(kemKeys.count)"
	        )
	    }

    static func kemBootstrapAliasRepairCandidates(for device: DiscoveredDevice) -> [String] {
        P2PDiscoveryKEMAliasRepairPolicy.aliasRepairCandidates(for: device)
    }

    static func uniqueKEMTrustRecordForAliasRepair(
        device: DiscoveredDevice,
        records: [TrustRecord]
    ) -> TrustRecord? {
        P2PDiscoveryKEMAliasRepairPolicy.uniqueTrustRecord(
            for: device,
            records: records
        )
    }

    private func resolveLatestConnectableDevice(from device: DiscoveredDevice) -> DiscoveredDevice {
        let strongIdentity = (deviceId: device.deviceId, pubKeyFP: device.pubKeyFP)
        let routeBoundBonjourIdentifier = P2PDiscoveryBonjourPolicy.preferredRoutableBonjourIdentifier(for: device)
            ?? device.uniqueIdentifier
        guard let matchIndex = findDiscoveredDeviceIndex(
            name: device.name,
            ipv4: device.ipv4,
            ipv6: device.ipv6,
            bonjourIdentifier: routeBoundBonjourIdentifier,
            strongIdentity: strongIdentity
        ) else {
            return device
        }

        var refreshed = discoveredDevices[matchIndex]
        if refreshed.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let suppliedDeviceId = device.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suppliedDeviceId.isEmpty {
            refreshed.deviceId = suppliedDeviceId
        }
        if refreshed.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let suppliedFingerprint = device.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suppliedFingerprint.isEmpty {
            refreshed.pubKeyFP = suppliedFingerprint
        }
        preserveSuppliedConnectableRouteContext(from: device, into: &refreshed)
        if refreshed.id != device.id {
            logger.info(
                "ℹ️ 连接目标已刷新为最新发现快照: \(device.name, privacy: .public) \(device.id.uuidString, privacy: .public) -> \(refreshed.id.uuidString, privacy: .public)"
            )
        }
        return refreshed
    }

    private func preserveSuppliedConnectableRouteContext(
        from supplied: DiscoveredDevice,
        into refreshed: inout DiscoveredDevice
    ) {
        guard Self.hasCompleteProtocolIdentity(
            deviceId: refreshed.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? supplied.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
            pubKeyFP: refreshed.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ?? supplied.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        ) else {
            return
        }

        let refreshedRoute = P2PDiscoveryBonjourPolicy.preferredRoutableBonjourIdentifier(for: refreshed)
        let suppliedRoute = P2PDiscoveryBonjourPolicy.preferredRoutableBonjourIdentifier(for: supplied)
        if let refreshedRoute,
           let suppliedRoute,
           P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(refreshedRoute)
                != P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(suppliedRoute) {
            return
        }

        let suppliedIPv4 = refreshed.ipv4?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            ? supplied.ipv4?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let suppliedIPv6 = refreshed.ipv6?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            ? supplied.ipv6?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        refreshed._updateTransient(
            ipv4: suppliedIPv4?.isEmpty == false ? suppliedIPv4 : nil,
            ipv6: suppliedIPv6?.isEmpty == false ? suppliedIPv6 : nil
        )
        for service in supplied.services {
            let normalized = service.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized == BonjourInteropContract.controlServiceType || normalized == "_skybridge._udp" else {
                continue
            }
            if !refreshed.services.contains(normalized) {
                refreshed.services.append(normalized)
            }
        }
        for (service, port) in supplied.portMap where port > 0 {
            let normalized = service.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized == BonjourInteropContract.controlServiceType || normalized == "_skybridge._udp" else {
                continue
            }
            if (refreshed.portMap[normalized] ?? 0) <= 0 {
                refreshed.portMap[normalized] = port
            }
        }
        refreshed.routeIdentifiers = DiscoveredDevice.mergedRouteIdentifiers(
            refreshed.routeIdentifiers,
            supplied.routeIdentifiers
        )
    }

    private func bonjourIdentifier(from endpoint: NWEndpoint) -> String? {
        guard case .service(let name, _, let domain, _) = endpoint else { return nil }
        let normalizedDomain = domain.isEmpty ? serviceDomain : domain.lowercased()
        return "bonjour:\(name)@\(normalizedDomain)"
    }

    private nonisolated static func numericNetworkAddresses(
        from endpoint: NWEndpoint
    ) -> (ipv4: String?, ipv6: String?) {
        guard case .hostPort(let host, _) = endpoint else { return (nil, nil) }
        switch host {
        case .ipv4(let address):
            return ("\(address)", nil)
        case .ipv6(let address):
            return (nil, "\(address)")
        case .name(let name, _):
            let candidate = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if IPv4Address(candidate) != nil {
                return (candidate, nil)
            }
            let unscoped = candidate.split(separator: "%", maxSplits: 1).first.map(String.init) ?? candidate
            if IPv6Address(unscoped) != nil {
                return (nil, candidate)
            }
            return (nil, nil)
        @unknown default:
            return (nil, nil)
        }
    }

    private nonisolated static func stableDiscoveryHydrationIdentity(
        for device: DiscoveredDevice,
        bonjourIdentifier: String?
    ) -> String? {
        if let deviceId = device.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceId.isEmpty {
            return "id:\(deviceId.lowercased())"
        }
        if let fingerprint = device.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !fingerprint.isEmpty {
            return "fp:\(fingerprint)"
        }
        return P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(bonjourIdentifier)
    }

    private nonisolated static func bonjourIdentifier(
        for route: DiscoveryHydrationRoute
    ) -> String {
        "bonjour:\(route.serviceName)@\(route.domain)"
    }

    private func currentHydrationDeviceIndex(
        for ticket: DiscoveryHydrationTicket
    ) -> Int? {
        let routeIdentifier = Self.bonjourIdentifier(for: ticket.route)
        return discoveredDevices.firstIndex { device in
            Self.stableDiscoveryHydrationIdentity(
                for: device,
                bonjourIdentifier: routeIdentifier
            ) == ticket.stableDeviceIdentity
                && Self.discoveredDevice(
                    device,
                    hasNormalizedBonjourIdentifier: routeIdentifier
                )
                && device.services.contains(ticket.serviceType)
        }
    }

    /// 断开与指定设备的连接
    @discardableResult
    public func disconnectFromDevice(_ deviceId: String) async -> Bool {
        logger.info("🔌 断开设备连接: \(deviceId)")

        let targetAliases = Set(PeerTrustLookup.lookupCandidates(for: deviceId))
        let activeKeys = Set(connections.keys)
            .union(authenticatedConnections.keys)
            .union(outboundConnectionAttemptIds.keys)
        let directMatches = activeKeys.contains(deviceId) ? [deviceId] : []
        let aliasedMatches = activeKeys.filter { candidate in
            let candidateAliases = Set(PeerTrustLookup.lookupCandidates(for: candidate))
            return !candidateAliases.isDisjoint(with: targetAliases)
        }
        let keysToDisconnect = Array(Set(directMatches).union(aliasedMatches))
        let normalizedTargetAliases = Set(targetAliases.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
        let inboundSessionsToDisconnect = inboundControlSessions.filter { _, session in
            !session.aliases.isDisjoint(with: normalizedTargetAliases)
        }

        guard !keysToDisconnect.isEmpty || !inboundSessionsToDisconnect.isEmpty else {
            logger.info("ℹ️ 未找到匹配的活跃连接: \(deviceId)")
            return false
        }

        for key in keysToDisconnect {
            outboundConnectionAttemptIds.removeValue(forKey: key)
            if let authenticated = authenticatedConnections.removeValue(forKey: key) {
                authenticated.disconnect()
            }
            connections[key]?.stateUpdateHandler = nil
            connections[key]?.cancel()
            connections.removeValue(forKey: key)
        }
        await cancelInboundControlSessions(
            matching: Set(inboundSessionsToDisconnect.keys)
        )

        if connections.isEmpty && authenticatedConnections.isEmpty && inboundControlSessions.isEmpty && activeInboundSessions == 0 {
            connectionStatus = .disconnected
        }
        return true
    }

 /// 发送数据到指定设备
    public func sendData(_ data: Data, to deviceId: String) async throws {
        guard let connection = connections[deviceId] else {
            throw P2PDiscoveryError.deviceNotConnected
        }

        try await Self.sendContent(data, over: connection, timeoutSeconds: 5.0)
    }

    private nonisolated static func sendContent(
        _ data: Data,
        over connection: NWConnection,
        timeoutSeconds: TimeInterval
    ) async throws {
        let cancellationHandle = SendContentCancellationHandle()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let context = SendContentContext(continuation: continuation, connection: connection)
                cancellationHandle.install(context)
                guard !Task.isCancelled else {
                    cancellationHandle.cancel(connection: connection)
                    return
                }
                context.timeoutTask = Task { [context] in
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    context.cancelConnection()
                    context.complete(.failure(P2PDiscoveryError.timeout))
                }
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        context.complete(.failure(error))
                    } else {
                        context.complete(.success(()))
                    }
                })
            }
        } onCancel: {
            cancellationHandle.cancel(connection: connection)
        }
    }

 // MARK: - Bonjour 广播（本机作为服务端）

    /// 启动广播服务（Bonjour）
    @MainActor private func startAdvertising(forceRebind: Bool = false) async throws {
        if advertisingLifecycleOperation == .starting,
           let existingTask = advertisingLifecycleTask {
            try await existingTask.value
            try Task.checkCancellation()
            let snapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(
                for: Self.controlServiceType
            )
            try Task.checkCancellation()
            if snapshot.isOwned(by: Self.controlAdvertisementOwner), snapshot.isConnectable {
                isAdvertising = true
                return
            }
            logger.warning(
                "⚠️ 共享的 P2P 广播启动任务已结束，但监听器不可连接，执行显式重绑"
            )
        }

        advertisingLifecycleGeneration &+= 1
        let generation = advertisingLifecycleGeneration
        let previousTask = advertisingLifecycleTask
        previousTask?.cancel()

        let task: Task<Void, Error> = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            if let previousTask {
                do {
                    try await previousTask.value
                } catch is CancellationError {
                    self.logger.debug("ℹ️ 前一广播生命周期任务已取消")
                } catch {
                    self.logger.debug("ℹ️ 前一广播生命周期任务失败，继续当前请求")
                }
            }
            try Task.checkCancellation()
            guard self.isScanning,
                  self.advertisingLifecycleGeneration == generation else {
                throw CancellationError()
            }
            try await self.performStartAdvertising(forceRebind: forceRebind)
            try Task.checkCancellation()
            guard self.isScanning,
                  self.advertisingLifecycleGeneration == generation else {
                throw CancellationError()
            }
        }
        advertisingLifecycleOperation = .starting
        advertisingLifecycleTask = task
        do {
            try await task.value
        } catch {
            if advertisingLifecycleGeneration == generation {
                advertisingLifecycleTask = nil
                advertisingLifecycleOperation = nil
            }
            try Task.checkCancellation()
            throw error
        }
        if advertisingLifecycleGeneration == generation {
            advertisingLifecycleTask = nil
            advertisingLifecycleOperation = nil
        }
        try Task.checkCancellation()
    }

    @MainActor
    private func performStartAdvertising(forceRebind: Bool) async throws {
        logger.info("📡 开始广播服务")

        let centerSnapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(for: Self.controlServiceType)
            try Task.checkCancellation()
            let centerHealthyForP2P = centerSnapshot.isOwned(by: Self.controlAdvertisementOwner)
                && centerSnapshot.isConnectable
            if !forceRebind, centerHealthyForP2P {
                isAdvertising = true
                logger.debug("📡 广播已在运行，忽略重复启动")
                return
            }
            if !forceRebind,
               centerSnapshot.isOwned(by: Self.controlAdvertisementOwner),
               centerSnapshot.isStarting {
                do {
                    let port = try await ServiceAdvertiserCenter.shared.waitUntilReady(Self.controlServiceType)
                    try Task.checkCancellation()
                    let readySnapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(
                        for: Self.controlServiceType
                    )
                    try Task.checkCancellation()
                    guard readySnapshot.isOwned(by: Self.controlAdvertisementOwner),
                          readySnapshot.isConnectable else {
                        throw ManagerError.invalidState(
                            "等待中的 P2P 广播已被其他拥有者替换或丧失可连接状态"
                        )
                    }
                    isAdvertising = true
                    logger.info("📡 并发启动的广播已就绪，端口: \(port)")
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.error("❌ 等待正在启动的广播失败: \(error.localizedDescription)")
                }
            }

            if centerSnapshot.isAdvertising {
                guard centerSnapshot.isOwned(by: Self.controlAdvertisementOwner) else {
                    throw ManagerError.invalidState(
                        "_skybridge._tcp is owned by an unexpected publisher; refusing to replace its inbound handler"
                    )
                }
                if forceRebind {
                    logger.info("🔁 强制重绑 _skybridge._tcp 广播监听")
                } else {
                    logger.warning("⚠️ _skybridge._tcp 广播监听状态不可连接，执行自愈重绑")
                }
                await ServiceAdvertiserCenter.shared.stopAdvertising(
                    Self.controlServiceType,
                    owner: Self.controlAdvertisementOwner
                )
            } else if isAdvertising {
                logger.warning("⚠️ _skybridge._tcp 广播状态失配：内部标记为运行中，但中央监听器已丢失，执行自愈重绑")
            }

            if let existing = listener {
                existing.cancel()
                listener = nil
            }
            isAdvertising = false

            do {
                let port = try await ServiceAdvertiserCenter.shared.startAdvertising(
                    serviceName: getDeviceName(),
                    serviceType: Self.controlServiceType,
                    owner: Self.controlAdvertisementOwner,
                    includePeerToPeer: true,
                    connectionHandler: { [weak self] connection in
                        Task { @MainActor in self?.handleNewConnection(connection) }
                    },
                    stateHandler: { [weak self] state in
                        Task { @MainActor in self?.handleListenerStateUpdate(state) }
                    },
                    readinessHandler: { [weak self] isReady in
                        Task { @MainActor in
                            self?.handleAdvertisementReadiness(isReady)
                        }
                    }
                )
                isAdvertising = true
                if port > 0 {
                    logger.info("📡 广播服务已启动，端口: \(port)")
                } else {
                    logger.info("📡 广播服务已启动（系统分配端口）")
                }
            } catch {
                isAdvertising = false
                logger.error("P2P control advertisement startup failed: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
                throw error
            }
    }

    @MainActor public func ensureAdvertisingHealthy() async throws {
        try await ensureStartedAndScanning()
    }

    @MainActor
    private func reconcileAdvertisingHealth() async throws {
        let snapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(for: Self.controlServiceType)
        try Task.checkCancellation()
        let healthyForP2P = snapshot.isOwned(by: Self.controlAdvertisementOwner)
            && snapshot.isConnectable
        if healthyForP2P {
            isAdvertising = true
            return
        }
        if snapshot.isOwned(by: Self.controlAdvertisementOwner), snapshot.isStarting {
            do {
                _ = try await ServiceAdvertiserCenter.shared.waitUntilReady(Self.controlServiceType)
                try Task.checkCancellation()
                let readySnapshot = await ServiceAdvertiserCenter.shared.advertisementSnapshot(
                    for: Self.controlServiceType
                )
                try Task.checkCancellation()
                guard readySnapshot.isOwned(by: Self.controlAdvertisementOwner),
                      readySnapshot.isConnectable else {
                    throw ManagerError.invalidState(
                        "健康检查等待的 P2P 广播已被其他拥有者替换或丧失可连接状态"
                    )
                }
                isAdvertising = true
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.error("❌ P2P 广播启动健康检查失败: \(error.localizedDescription)")
            }
        }

        logger.warning(
            "⚠️ P2P 广播健康检查失败，准备重绑: state=\(snapshot.state.rawValue, privacy: .public) owner=\(snapshot.owner ?? "-", privacy: .public) port=\(snapshot.port.map(String.init) ?? "-", privacy: .public) internal=\(self.isAdvertising, privacy: .public)"
        )
        try await startAdvertising(forceRebind: snapshot.isAdvertising || self.isAdvertising)
    }

 /// 停止广播服务
    private func stopAdvertising() {
        advertisingLifecycleGeneration &+= 1
        let generation = advertisingLifecycleGeneration
        let previousTask = advertisingLifecycleTask
        previousTask?.cancel()
        let task: Task<Void, Error> = Task { @MainActor [weak self] in
            guard let self else { return }
            if let previousTask {
                do {
                    try await previousTask.value
                } catch is CancellationError {
                    self.logger.debug("ℹ️ 广播启动已取消，继续停止")
                } catch {
                    self.logger.debug("ℹ️ 广播启动失败后继续停止")
                }
            }
            guard self.advertisingLifecycleGeneration == generation else { return }
            await self.performStopAdvertising()
            if self.advertisingLifecycleGeneration == generation {
                self.advertisingLifecycleTask = nil
                self.advertisingLifecycleOperation = nil
            }
        }
        advertisingLifecycleOperation = .stopping
        advertisingLifecycleTask = task
    }

    private func performStopAdvertising() async {
        logger.info("📡 停止广播服务")
        acceptingInboundControlConnections = false
        let provisionalIdentifiers = Set(
            provisionalInboundConnections.keys
        )
        let provisionalSessionIDs = Set(
            inboundControlSessions.compactMap { sessionID, session in
                provisionalIdentifiers.contains(ObjectIdentifier(session.connection))
                    ? sessionID
                    : nil
            }
        )
        await cancelInboundControlSessions(matching: provisionalSessionIDs)
        cancelAllProvisionalInboundConnections()
        listener?.cancel()
        listener = nil
        isAdvertising = false
        await ServiceAdvertiserCenter.shared.stopAdvertising(
            Self.controlServiceType,
            owner: Self.controlAdvertisementOwner
        )
    }

 // MARK: - Bonjour 浏览结果处理

 /// 处理浏览器状态更新
    private func handleBrowserStateUpdate(
        _ state: NWBrowser.State,
        lease: P2PBrowserLeaseIdentity
    ) {
        guard browserLifecycleState.accepts(lease) else {
            logger.debug(
                "ℹ️ 忽略过期浏览器状态: \(lease.serviceType) generation=\(lease.scanGeneration, privacy: .public)"
            )
            return
        }

        switch state {
        case .ready:
            _ = browserLifecycleState.markReady(lease)
            logger.info("🔍 浏览器就绪: \(lease.serviceType)")
        case .failed(let error):
            logger.error("❌ 浏览器失败 [\(lease.serviceType)]: \(error.localizedDescription)")
            handleBrowserTerminalState(lease)
        case .cancelled:
            logger.info("⏹️ 浏览器意外取消，准备受控重建: \(lease.serviceType)")
            handleBrowserTerminalState(lease)
        default:
            break
        }
    }

    private func handleBrowserTerminalState(_ lease: P2PBrowserLeaseIdentity) {
        let action = browserLifecycleState.terminalAction(for: lease)
        if browserResultSnapshots[lease.serviceType]?.callback.lease == lease {
            browserResultSnapshots.removeValue(forKey: lease.serviceType)
        }
        if browserRuntimeLeases[lease.serviceType]?.identity == lease,
           let runtimeLease = browserRuntimeLeases.removeValue(forKey: lease.serviceType) {
            runtimeLease.browser.stateUpdateHandler = nil
            runtimeLease.browser.browseResultsChangedHandler = nil
            runtimeLease.browser.cancel()
        }

        switch action {
        case .ignored:
            return
        case .scheduleRestart(let ticket, let delay):
            scheduleBrowserRestart(ticket, delay: delay)
        }
    }

    private func scheduleBrowserRestart(
        _ ticket: P2PBrowserRestartTicket,
        delay: Duration
    ) {
        browserRestartTaskOwners.removeValue(forKey: ticket.serviceType)?.task.cancel()
        let task = Task { @MainActor [weak self, ticket] in
            do {
                try await Task.sleep(for: delay)
            } catch is CancellationError {
                return
            } catch {
                self?.handleUnexpectedBrowserRestartDelayFailure(error, ticket: ticket)
                return
            }
            guard !Task.isCancelled else { return }
            self?.activateBrowserRestart(ticket)
        }
        browserRestartTaskOwners[ticket.serviceType] = BrowserRestartTaskOwner(
            ticket: ticket,
            task: task
        )
        logger.info(
            "🔄 浏览器受控重建已排队: \(ticket.serviceType) attempt=\(ticket.restartAttempt, privacy: .public)"
        )
        updateBrowserDiscoveryActivity()
    }

    private func activateBrowserRestart(_ ticket: P2PBrowserRestartTicket) {
        guard browserRestartTaskOwners[ticket.serviceType]?.ticket == ticket else { return }
        browserRestartTaskOwners.removeValue(forKey: ticket.serviceType)
        guard let lease = browserLifecycleState.activateRestart(ticket) else {
            updateBrowserDiscoveryActivity()
            return
        }
        installBrowser(for: lease)
        updateBrowserDiscoveryActivity()
    }

    private func handleUnexpectedBrowserRestartDelayFailure(
        _ error: Error,
        ticket: P2PBrowserRestartTicket
    ) {
        guard browserRestartTaskOwners[ticket.serviceType]?.ticket == ticket else { return }
        browserRestartTaskOwners.removeValue(forKey: ticket.serviceType)
        browserLifecycleState.abandonRestart(ticket)
        logger.error(
            "❌ 浏览器重建计时器失败 [\(ticket.serviceType)]: \(error.localizedDescription)"
        )
        updateBrowserDiscoveryActivity()
    }

    private func invalidateBrowserLifecycle() {
        // State invalidation must precede cancellation so queued callbacks lose
        // authority before Network.framework can deliver them.
        browserLifecycleState.stopScanning()
        let restartOwners = Array(browserRestartTaskOwners.values)
        let runtimeLeases = Array(browserRuntimeLeases.values)
        browserRestartTaskOwners.removeAll(keepingCapacity: false)
        browserRuntimeLeases.removeAll(keepingCapacity: false)
        browserResultSnapshots.removeAll(keepingCapacity: false)
        restartOwners.forEach { $0.task.cancel() }
        runtimeLeases.forEach { runtimeLease in
            runtimeLease.browser.stateUpdateHandler = nil
            runtimeLease.browser.browseResultsChangedHandler = nil
            runtimeLease.browser.cancel()
        }
        isDiscovering = false
    }

    private func updateBrowserDiscoveryActivity() {
        isDiscovering = isScanning
            && (!browserRuntimeLeases.isEmpty || !browserRestartTaskOwners.isEmpty)
    }

 /// 处理浏览结果变化 - 增强版：支持多服务类型
    private func handleBrowseResultsChanged(
        results: Set<NWBrowser.Result>,
        changes: Set<NWBrowser.Result.Change>,
        lease: P2PBrowserLeaseIdentity
    ) async {
        guard let callback = browserLifecycleState.issueResultCallback(for: lease) else {
            logger.debug(
                "ℹ️ 忽略过期浏览结果: \(lease.serviceType) generation=\(lease.scanGeneration, privacy: .public)"
            )
            return
        }
        browserResultSnapshots[lease.serviceType] = BrowserResultSnapshot(
            callback: callback,
            results: results
        )

        for change in changes {
            guard acceptsBrowserResultCallback(callback) else {
                logger.debug(
                    "ℹ️ 忽略被新 snapshot 取代的浏览结果: \(lease.serviceType) generation=\(lease.scanGeneration, privacy: .public)"
                )
                return
            }
            switch change {
            case .added(let result):
                await upsertDiscoveredDevice(
                    from: result,
                    serviceType: lease.serviceType,
                    replaceExistingHydration: false,
                    browserResultCallback: callback
                )
            case .removed(let result):
                guard let currentSnapshot = browserResultSnapshots[lease.serviceType],
                      currentSnapshot.callback == callback else {
                    return
                }
                guard P2PBrowserResultSnapshotPolicy.shouldApplyRemoval(
                    result.endpoint,
                    currentEndpoints: currentSnapshot.endpoints
                ) else {
                    logger.debug(
                        "ℹ️ 忽略仍存在于当前 snapshot 的重复移除: \(lease.serviceType)"
                    )
                    continue
                }
                removeDiscoveredDevice(from: result, serviceType: lease.serviceType)
            case .changed(old: let old, new: let new, flags: _):
                invalidateDiscoveryHydration(for: old.endpoint)
                await upsertDiscoveredDevice(
                    from: new,
                    serviceType: lease.serviceType,
                    replaceExistingHydration: true,
                    browserResultCallback: callback
                )
            case .identical:
                break
            @unknown default:
                break
            }
        }
    }

    private func acceptsBrowserResultCallback(
        _ callback: P2PBrowserResultCallbackIdentity
    ) -> Bool {
        browserLifecycleState.accepts(callback)
            && browserResultSnapshots[callback.lease.serviceType]?.callback == callback
    }

    private struct ValidatedBonjourAdvertisement {
        let skyBridgeProjection: BonjourInteropProtocolContract.DiscoveryProjection?
        let presentationFields: [String: String]

        var advertisesStrongOwnerAuthentication: Bool {
            skyBridgeProjection?.advertisesStrongOwnerAuthentication
                ?? P2PDiscoveryBonjourPolicy.normalizeSOAFlag(
                    presentationFields["hs_soa"] ?? presentationFields["HS_SOA"]
                )
        }
    }

    private func validatedAdvertisement(
        from result: NWBrowser.Result,
        serviceType: String
    ) -> ValidatedBonjourAdvertisement? {
        guard case .bonjour(let txtRecord) = result.metadata else {
            return serviceType.hasPrefix("_skybridge")
                ? nil
                : ValidatedBonjourAdvertisement(
                    skyBridgeProjection: nil,
                    presentationFields: [:]
                )
        }
        let role: BonjourInteropContract.AdvertisementRole?
        switch serviceType {
        case BonjourInteropContract.controlServiceType,
             BonjourInteropContract.legacyQuicPrimaryServiceType:
            role = .control
        case BonjourInteropContract.fileTransferServiceType,
             BonjourInteropContract.remoteControlServiceType,
             BonjourInteropContract.legacyFileTransferServiceType,
             BonjourInteropContract.legacyRemoteControlServiceType:
            role = .dedicatedService
        default:
            role = nil
        }
        guard let role else {
            return ValidatedBonjourAdvertisement(
                skyBridgeProjection: nil,
                presentationFields: BonjourTXTParser.parse(txtRecord)
            )
        }
        do {
            let decoded = try BonjourInteropContract.decodeAdvertisement(
                txtRecord,
                role: role
            )
            let projection = decoded.discoveryProjection
            let presentationFields = projection.platform.map {
                ["platform": $0.rawValue]
            } ?? [:]
            return ValidatedBonjourAdvertisement(
                skyBridgeProjection: projection,
                presentationFields: presentationFields
            )
        } catch {
            logger.error(
                "❌ 拒绝无效 SkyBridge Bonjour TXT: service=\(serviceType, privacy: .public) \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
            )
            return nil
        }
    }

    /// 从已验证的 Bonjour TXT 提取强身份声明（稳定 deviceId / pubKeyFP）。
    private func extractStrongIdentity(
        from advertisement: ValidatedBonjourAdvertisement
    ) -> (deviceId: String?, pubKeyFP: String?) {
        if let projection = advertisement.skyBridgeProjection {
            return (
                projection.deviceId,
                projection.protocolPublicKeyFingerprint
            )
        }
        let dict = advertisement.presentationFields
        let deviceId = sanitizeStableIdentity(
            dict["deviceId"]
                ?? dict["id"]
                ?? dict["deviceID"]
                ?? dict["device_id"]
                ?? dict["uuid"]
                ?? dict["uniqueId"]
                ?? dict["unique_id"]
        )
        let pubKeyFP = sanitizePubKeyFingerprint(
            dict["pubKeyFP"]
                ?? dict["pubkeyfp"]
                ?? dict["pubkeyFP"]
                ?? dict["pub_key_fp"]
                ?? dict["identityFingerprint"]
                ?? dict["fp"]
        )
        return (deviceId, pubKeyFP)
    }

    private func extractDeviceInfo(from fields: [String: String]) -> BonjourDeviceInfo {
        BonjourTXTParser.extractDeviceInfo(from: fields)
    }

    private func sanitizeStableIdentity(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        guard value.count >= 8 else { return nil }
        return value
    }

    private func sanitizePubKeyFingerprint(_ raw: String?) -> String? {
        BonjourInteropContract.normalizedPubKeyFingerprint(raw)
    }

    private func hasConflictingStrongIdentityClaim(
        _ incoming: (deviceId: String?, pubKeyFP: String?)
    ) -> Bool {
        guard let incomingDeviceId = incoming.deviceId?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !incomingDeviceId.isEmpty,
              let incomingFingerprint = incoming.pubKeyFP?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
              !incomingFingerprint.isEmpty else {
            return false
        }

        return discoveredDevices.contains { existing in
            let existingDeviceId = existing.deviceId?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let existingFingerprint = existing.pubKeyFP?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if existingDeviceId == incomingDeviceId,
               let existingFingerprint,
               existingFingerprint != incomingFingerprint {
                return true
            }
            if existingFingerprint == incomingFingerprint,
               let existingDeviceId,
               existingDeviceId != incomingDeviceId {
                return true
            }
            return false
        }
    }

    private func extractNetworkLinkStatus(from fields: [String: String]) -> DeviceNetworkLinkStatus? {
        BonjourTXTParser.extractNetworkLinkStatus(from: fields)
    }

    private nonisolated static func connectionTypes(
        from status: DeviceNetworkLinkStatus?,
        defaultTypes: Set<DeviceConnectionType>
    ) -> Set<DeviceConnectionType> {
        guard let status else { return defaultTypes }
        var updated = defaultTypes
        updated.remove(.unknown)
        updated.insert(status.connectionType)
        return updated
    }

    private nonisolated static func signalPercentage(from status: DeviceNetworkLinkStatus?) -> Double? {
        status?.normalizedSignalStrength.map { $0 * 100.0 }
    }

    private func extractAdvertisedServicePort(from dict: [String: String], serviceType: String) -> Int? {
        if serviceType == BonjourInteropContract.controlServiceType
            || serviceType == BonjourInteropContract.legacyQuicPrimaryServiceType
            || serviceType == BonjourInteropContract.fileTransferServiceType
            || serviceType == BonjourInteropContract.remoteControlServiceType
            || serviceType == BonjourInteropContract.legacyFileTransferServiceType
            || serviceType == BonjourInteropContract.legacyRemoteControlServiceType {
            // SkyBridge routes are resolved from the service endpoint/SRV record.
            // Legacy TXT port aliases remain parseable for diagnostics only and
            // never become actionable routes.
            return nil
        }
        return P2PDiscoveryBonjourPolicy.advertisedServicePort(from: dict, serviceType: serviceType)
    }

    private func findDiscoveredDeviceIndex(
        name: String,
        ipv4: String?,
        ipv6: String?,
        bonjourIdentifier: String?,
        strongIdentity: (deviceId: String?, pubKeyFP: String?)
    ) -> Int? {
        let normalizedDeviceId = strongIdentity.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedFingerprint = strongIdentity.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasStrongIdentity = normalizedDeviceId?.isEmpty == false || normalizedFingerprint?.isEmpty == false
        let normalizedBonjourIdentifier = P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(bonjourIdentifier)
        let normalizedIPv4 = P2PDiscoveryBonjourPolicy.normalizeIPAddressForMatching(ipv4)
        let normalizedIPv6 = P2PDiscoveryBonjourPolicy.normalizeIPAddressForMatching(ipv6)

        if let strongIndex = discoveredDevices.firstIndex(where: { existing in
            if let normalizedDeviceId,
               !normalizedDeviceId.isEmpty,
               let existingId = existing.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
               existingId == normalizedDeviceId {
                return true
            }

            if let normalizedFingerprint,
               !normalizedFingerprint.isEmpty,
               let existingFP = existing.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               existingFP == normalizedFingerprint {
                return true
            }
            return false
        }) {
            return strongIndex
        }

        if hasStrongIdentity,
           let normalizedBonjourIdentifier,
           P2PDiscoveryBonjourPolicy.isRoutableBonjourIdentifier(bonjourIdentifier),
           Self.hasCompleteProtocolIdentity(
               deviceId: normalizedDeviceId,
               pubKeyFP: normalizedFingerprint
           ),
           let routedIndex = discoveredDevices.firstIndex(where: { existing in
               Self.discoveredDevice(existing, hasNormalizedBonjourIdentifier: normalizedBonjourIdentifier)
           }) {
            return routedIndex
        }

        guard !hasStrongIdentity else {
            return nil
        }

        if let normalizedBonjourIdentifier,
           P2PDiscoveryBonjourPolicy.isRoutableBonjourIdentifier(bonjourIdentifier) {
            let routeMatchedIndexes = discoveredDevices.indices.filter {
                Self.discoveredDevice(
                    discoveredDevices[$0],
                    hasNormalizedBonjourIdentifier: normalizedBonjourIdentifier
                )
            }
            if let identityBackedIndex = routeMatchedIndexes.first(where: {
                Self.hasCompleteProtocolIdentity(
                    deviceId: discoveredDevices[$0].deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                    pubKeyFP: discoveredDevices[$0].pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                )
            }) {
                return identityBackedIndex
            }
            if let routedIndex = routeMatchedIndexes.first {
                return routedIndex
            }
        }

        return discoveredDevices.firstIndex(where: { existing in
            if let normalizedBonjourIdentifier,
               let existingIdentifier = P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(existing.uniqueIdentifier),
               existingIdentifier == normalizedBonjourIdentifier {
                return true
            }

            if let normalizedIPv4,
               let existingIPv4 = P2PDiscoveryBonjourPolicy.normalizeIPAddressForMatching(existing.ipv4),
               existingIPv4 == normalizedIPv4 {
                return true
            }

            if let normalizedIPv6,
               let existingIPv6 = P2PDiscoveryBonjourPolicy.normalizeIPAddressForMatching(existing.ipv6),
               existingIPv6 == normalizedIPv6 {
                return true
            }

            return false
        })
    }

    private nonisolated static func hasCompleteProtocolIdentity(
        deviceId: String?,
        pubKeyFP: String?
    ) -> Bool {
        guard let deviceId, !deviceId.isEmpty,
              let pubKeyFP, !pubKeyFP.isEmpty else {
            return false
        }
        return true
    }

    private nonisolated static func discoveredDevice(
        _ device: DiscoveredDevice,
        hasNormalizedBonjourIdentifier normalizedBonjourIdentifier: String
    ) -> Bool {
        for identifier in [device.uniqueIdentifier].compactMap({ $0 }) + device.routeIdentifiers {
            guard P2PDiscoveryBonjourPolicy.isRoutableBonjourIdentifier(identifier),
                  let existingIdentifier = P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(identifier),
                  existingIdentifier == normalizedBonjourIdentifier else {
                continue
            }
            return true
        }
        return false
    }

    nonisolated static func shouldProtectDiscoveryCapacityRecord(
        isLocalDevice: Bool,
        isTrusted: Bool,
        hasActiveConnection: Bool
    ) -> Bool {
        isLocalDevice || isTrusted || hasActiveConnection
    }

    nonisolated static func canAdmitHydrationTaskOwner(currentCount: Int, limit: Int) -> Bool {
        currentCount < max(1, limit)
    }

    nonisolated static func boundedRouteIdentifierMerge(
        existing: [String],
        incoming: String?,
        limit: Int
    ) -> BoundedRouteMergeResult {
        guard let incoming = incoming?.trimmingCharacters(in: .whitespacesAndNewlines),
              !incoming.isEmpty else {
            return BoundedRouteMergeResult(identifiers: existing, accepted: true)
        }
        let normalizedIncoming = incoming.lowercased()
        if existing.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedIncoming
        }) {
            return BoundedRouteMergeResult(identifiers: existing, accepted: true)
        }
        guard existing.count < max(1, limit) else {
            return BoundedRouteMergeResult(identifiers: existing, accepted: false)
        }
        return BoundedRouteMergeResult(identifiers: existing + [incoming], accepted: true)
    }

    private func isTrustedDiscoveryDevice(_ device: DiscoveredDevice) -> Bool {
        if let deviceID = device.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceID.isEmpty,
           TrustSyncService.shared.isTrusted(deviceId: deviceID) {
            return true
        }
        if let fingerprint = device.pubKeyFP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !fingerprint.isEmpty,
           TrustSyncService.shared.isTrusted(pubKeyFP: fingerprint) {
            return true
        }
        return false
    }

    private func hasActiveDiscoveryConnection(_ device: DiscoveredDevice) -> Bool {
        let activeKeys = Set(connections.keys)
            .union(authenticatedConnections.keys)
            .union(outboundConnectionAttemptIds.keys)
        guard !activeKeys.isEmpty else { return false }

        let deviceAliases = Set(P2PDiscoveryKEMAliasRepairPolicy.aliasRepairCandidates(for: device))
        guard !deviceAliases.isEmpty else { return false }
        if !deviceAliases.isDisjoint(with: activeKeys) {
            return true
        }

        let normalizedAliases = Set(deviceAliases.map { $0.lowercased() })
        return activeKeys.contains { activeKey in
            !normalizedAliases.isDisjoint(
                with: Set(PeerTrustLookup.lookupCandidates(for: activeKey).map { $0.lowercased() })
            )
        }
    }

    private func isProtectedDiscoveryDevice(_ device: DiscoveredDevice) -> Bool {
        Self.shouldProtectDiscoveryCapacityRecord(
            isLocalDevice: device.isLocalDevice,
            isTrusted: isTrustedDiscoveryDevice(device),
            hasActiveConnection: hasActiveDiscoveryConnection(device)
        )
    }

    private nonisolated static func discoveryCapacityPriority(
        services: [String],
        isProtected: Bool
    ) -> DiscoveryCapacityPriority {
        if isProtected { return .protected }
        if services.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("_skybridge")
        }) {
            return .skyBridge
        }
        return .compatibility
    }

    private func reconcileDiscoveryCapacityState(at now: Date) {
        let validDeviceIDs = Set(discoveredDevices.map(\.id))
        discoveryCapacityState.retainOnly(deviceIDs: validDeviceIDs)
        for deviceID in validDeviceIDs where !discoveryCapacityState.isTracking(deviceID: deviceID) {
            discoveryCapacityState.recordActivity(for: deviceID, at: now)
        }
    }

    private func admitNewDiscoveredDevice(
        _ incoming: DiscoveredDevice,
        now: Date
    ) -> Bool {
        let incomingIsProtected = isProtectedDiscoveryDevice(incoming)
        if !incomingIsProtected,
           discoveredDevices.count >= Self.maximumDiscoveredDevices,
           let backoffUntil = unprotectedAdmissionBackoffUntil,
           now < backoffUntil {
            return false
        }
        reconcileDiscoveryCapacityState(at: now)
        let incomingPriority = Self.discoveryCapacityPriority(
            services: incoming.services,
            isProtected: incomingIsProtected
        )
        let records = discoveredDevices.map { device in
            let isProtected = isProtectedDiscoveryDevice(device)
            return DiscoveryCapacityRecord(
                id: device.id,
                priority: Self.discoveryCapacityPriority(
                    services: device.services,
                    isProtected: isProtected
                ),
                isProtected: isProtected
            )
        }
        let decision = discoveryCapacityState.admissionDecision(
            existing: records,
            incomingPriority: incomingPriority,
            incomingIsProtected: incomingIsProtected,
            limit: Self.maximumDiscoveredDevices,
            staleAfter: Self.staleDiscoveryEvictionAge,
            now: now
        )

        switch decision {
        case .admit:
            unprotectedAdmissionBackoffUntil = nil
            return true
        case .evict(let deviceID):
            guard let index = discoveredDevices.firstIndex(where: { $0.id == deviceID }) else {
                logDiscoveryCapacityRejectionIfNeeded(now: now)
                return false
            }
            removeDiscoveredDevice(at: index)
            unprotectedAdmissionBackoffUntil = nil
            logger.info(
                "🧹 Bonjour 容量回收瞬态设备: limit=\(Self.maximumDiscoveredDevices, privacy: .public) incomingPriority=\(incomingPriority.rawValue, privacy: .public)"
            )
            return true
        case .reject:
            if !incomingIsProtected {
                unprotectedAdmissionBackoffUntil = now.addingTimeInterval(
                    Self.unprotectedAdmissionBackoffSeconds
                )
            }
            logDiscoveryCapacityRejectionIfNeeded(now: now)
            return false
        }
    }

    private func logDiscoveryCapacityRejectionIfNeeded(now: Date) {
        guard lastDiscoveryCapacityLogAt.map({
            now.timeIntervalSince($0) >= Self.discoveryCapacityLogInterval
        }) ?? true else {
            return
        }
        lastDiscoveryCapacityLogAt = now
        logger.error(
            "❌ Bonjour 设备容量已满，拒绝新瞬态结果且保留可信/活跃设备: limit=\(Self.maximumDiscoveredDevices, privacy: .public)"
        )
    }

    private func logHydrationCapacityRejectionIfNeeded(now: Date) {
        guard lastHydrationCapacityLogAt.map({
            now.timeIntervalSince($0) >= Self.discoveryCapacityLogInterval
        }) ?? true else {
            return
        }
        lastHydrationCapacityLogAt = now
        logger.error(
            "❌ Bonjour 地址水合任务容量已满，拒绝创建新任务: limit=\(Self.maximumHydrationTaskOwners, privacy: .public)"
        )
    }

    private func logRouteCapacityRejectionIfNeeded(now: Date) {
        guard lastRouteCapacityLogAt.map({
            now.timeIntervalSince($0) >= Self.discoveryCapacityLogInterval
        }) ?? true else {
            return
        }
        lastRouteCapacityLogAt = now
        logger.error(
            "❌ Bonjour 设备路由标识容量已满，拒绝未绑定的新路由: limit=\(Self.maximumRouteIdentifiersPerDevice, privacy: .public)"
        )
    }

    private func resetDiscoveryCapacityState() {
        discoveryCapacityState.removeAll()
        lastDiscoveryCapacityLogAt = nil
        lastHydrationCapacityLogAt = nil
        lastRouteCapacityLogAt = nil
        unprotectedAdmissionBackoffUntil = nil
    }

    private func removeDiscoveredDevice(at index: Int) {
        guard discoveredDevices.indices.contains(index) else { return }
        let device = discoveredDevices[index]
        let preferredRoute = P2PDiscoveryBonjourPolicy.preferredRoutableBonjourIdentifier(for: device)
        let stableIdentity = Self.stableDiscoveryHydrationIdentity(
            for: device,
            bonjourIdentifier: preferredRoute
        )
        let normalizedRouteIdentifiers = Set(
            device.routeIdentifiers.compactMap {
                P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching($0)
            }
        )
        let routesToCancel = netServiceResolveTasks.compactMap { route, owner in
            let normalizedRoute = P2PDiscoveryBonjourPolicy.normalizeIdentifierForMatching(
                Self.bonjourIdentifier(for: route)
            )
            if owner.ticket.stableDeviceIdentity == stableIdentity
                || normalizedRoute.map(normalizedRouteIdentifiers.contains) == true {
                return route
            }
            return nil
        }
        for route in routesToCancel {
            invalidateDiscoveryHydration(route: route, clearCooldown: true)
        }
        discoveredDevices.remove(at: index)
        discoveryCapacityState.remove(deviceID: device.id)
        unprotectedAdmissionBackoffUntil = nil
    }

    private func upsertDiscoveredDevice(
        from result: NWBrowser.Result,
        serviceType: String,
        replaceExistingHydration: Bool,
        browserResultCallback: P2PBrowserResultCallbackIdentity
    ) async {
        let bonjourUniqueIdentifier = bonjourIdentifier(from: result.endpoint)
        guard let advertisement = validatedAdvertisement(
            from: result,
            serviceType: serviceType
        ) else {
            return
        }
        let strongIdentity = extractStrongIdentity(from: advertisement)
        guard !hasConflictingStrongIdentityClaim(strongIdentity) else {
            logger.error("❌ 拒绝冲突的 Bonjour 强身份声明；路由未合并")
            return
        }
        let deviceInfo = extractDeviceInfo(from: advertisement.presentationFields)
        let selfIdentity = await SelfIdentityProvider.shared.presentationSnapshot()
        guard acceptsBrowserResultCallback(browserResultCallback) else {
            logger.debug(
                "ℹ️ 忽略身份读取期间失效的浏览结果: \(serviceType) generation=\(browserResultCallback.lease.scanGeneration, privacy: .public)"
            )
            return
        }
        let supportsSOA = advertisement.advertisesStrongOwnerAuthentication
        let networkLinkStatus = extractNetworkLinkStatus(
            from: advertisement.presentationFields
        )
        let connectionTypes = Self.connectionTypes(
            from: networkLinkStatus,
            defaultTypes: [.wifi]
        )
        let advertisedPort = extractAdvertisedServicePort(
            from: advertisement.presentationFields,
            serviceType: serviceType
        ) ?? 0
        let deviceName = extractDeviceName(from: result)
        let (ipv4, ipv6) = Self.numericNetworkAddresses(from: result.endpoint)
        let activityDate = Date()
        var detectedDeviceType = ""
        if serviceType.contains("airplay") {
            if !deviceName.lowercased().contains("iphone"),
               !deviceName.lowercased().contains("ipad"),
               !deviceName.lowercased().contains("apple tv") {
                detectedDeviceType = " 📱"
            }
        } else if serviceType.contains("companion-link"),
                  !deviceName.lowercased().contains("apple") {
            detectedDeviceType = " 🍎"
        }

        var device = DiscoveredDevice(
            id: UUID(),
            name: deviceName + detectedDeviceType,
            ipv4: ipv4,
            ipv6: ipv6,
            platformName: deviceInfo.platform,
            osVersion: deviceInfo.osVersion,
            modelName: deviceInfo.model,
            chip: deviceInfo.chip,
            services: supportsSOA ? [serviceType, "hs_soa"] : [serviceType],
            portMap: [serviceType: advertisedPort],
            remoteVideoFormats: Set(deviceInfo.remoteVideoFormats),
            connectionTypes: connectionTypes,
            uniqueIdentifier: P2PDiscoveryBonjourPolicy.preferredUniqueIdentifier(
                deviceId: strongIdentity.deviceId,
                pubKeyFP: strongIdentity.pubKeyFP,
                bonjourIdentifier: bonjourUniqueIdentifier,
                ipv4: ipv4,
                ipv6: ipv6
            ),
            routeIdentifiers: [bonjourUniqueIdentifier].compactMap { $0 },
            signalStrength: Self.signalPercentage(from: networkLinkStatus),
            networkLinkStatus: networkLinkStatus,
            deviceId: strongIdentity.deviceId,
            pubKeyFP: strongIdentity.pubKeyFP
        )
        device._setIsLocalInternal(
            IdentityResolver.resolveIsLocalSynchronously(
                device: device,
                selfId: selfIdentity
            )
        )

        if let existingIndex = findDiscoveredDeviceIndex(
            name: deviceName,
            ipv4: ipv4,
            ipv6: ipv6,
            bonjourIdentifier: bonjourUniqueIdentifier,
            strongIdentity: strongIdentity
        ) {
            var existing = discoveredDevices[existingIndex]
            let previous = existing
            let routeMerge = Self.boundedRouteIdentifierMerge(
                existing: existing.routeIdentifiers,
                incoming: bonjourUniqueIdentifier,
                limit: Self.maximumRouteIdentifiersPerDevice
            )
            guard routeMerge.accepted else {
                invalidateDiscoveryHydration(for: result.endpoint)
                logRouteCapacityRejectionIfNeeded(now: activityDate)
                return
            }
            if !existing.services.contains(serviceType) {
                existing.services.append(serviceType)
                existing.portMap[serviceType] = advertisedPort
            } else if (existing.portMap[serviceType] ?? 0) <= 0, advertisedPort > 0 {
                existing.portMap[serviceType] = advertisedPort
            }
            if supportsSOA, !existing.services.contains("hs_soa") {
                existing.services.append("hs_soa")
            }
            existing.connectionTypes.formUnion(connectionTypes)
            existing.platformName = deviceInfo.platform ?? existing.platformName
            existing.osVersion = deviceInfo.osVersion ?? existing.osVersion
            existing.modelName = deviceInfo.model ?? existing.modelName
            existing.chip = deviceInfo.chip ?? existing.chip
            existing.remoteVideoFormats.formUnion(deviceInfo.remoteVideoFormats)
            existing.signalStrength = Self.signalPercentage(from: networkLinkStatus) ?? existing.signalStrength
            existing.networkLinkStatus = networkLinkStatus ?? existing.networkLinkStatus
            if let newDeviceId = strongIdentity.deviceId, !newDeviceId.isEmpty {
                existing.deviceId = newDeviceId
            }
            if let newPubKeyFP = strongIdentity.pubKeyFP, !newPubKeyFP.isEmpty {
                existing.pubKeyFP = newPubKeyFP
            }
            existing._setIsLocalInternal(
                IdentityResolver.resolveIsLocalSynchronously(
                    device: existing,
                    selfId: selfIdentity
                )
            )
            existing.routeIdentifiers = routeMerge.identifiers
            if let preferredIdentifier = P2PDiscoveryBonjourPolicy.preferredUniqueIdentifier(
                deviceId: existing.deviceId,
                pubKeyFP: existing.pubKeyFP,
                bonjourIdentifier: bonjourUniqueIdentifier,
                ipv4: existing.ipv4 ?? device.ipv4,
                ipv6: existing.ipv6 ?? device.ipv6
            ), !P2PDiscoveryBonjourPolicy.isStrongUniqueIdentifier(existing.uniqueIdentifier)
                || P2PDiscoveryBonjourPolicy.isStrongUniqueIdentifier(preferredIdentifier)
                || P2PDiscoveryBonjourPolicy.isBonjourIdentifier(preferredIdentifier) {
                existing.uniqueIdentifier = preferredIdentifier
            }
            if existing != previous {
                discoveredDevices[existingIndex] = existing
            }
            discoveryCapacityState.recordActivity(for: existing.id, at: activityDate)
            logger.debug("🔄 更新设备服务: \(device.name) - 新增服务: \(serviceType)")
            resolveViaNetServiceIfNeeded(
                result: result,
                deviceIndex: existingIndex,
                serviceType: serviceType,
                replaceExisting: replaceExistingHydration
            )
        } else {
            guard admitNewDiscoveredDevice(device, now: activityDate) else { return }
            discoveredDevices.append(device)
            discoveryCapacityState.recordActivity(for: device.id, at: activityDate)
            logger.info(
                "✅ 发现[\(serviceType)]: \(device.name) - IPv4: \(ipv4 ?? "无"), IPv6: \(ipv6 ?? "无"), 端口: \(advertisedPort)"
            )
            resolveViaNetServiceIfNeeded(
                result: result,
                deviceIndex: discoveredDevices.count - 1,
                serviceType: serviceType,
                replaceExisting: false
            )
        }
    }

    /// 移除设备
    private func removeDiscoveredDevice(from result: NWBrowser.Result, serviceType: String) {
        invalidateDiscoveryHydration(for: result.endpoint)
        let deviceName = extractDeviceName(from: result)
        let (ipv4, ipv6) = Self.numericNetworkAddresses(from: result.endpoint)
        let bonjourUniqueIdentifier = bonjourIdentifier(from: result.endpoint)
        let strongIdentity = validatedAdvertisement(
            from: result,
            serviceType: serviceType
        ).map { extractStrongIdentity(from: $0) } ?? (deviceId: nil, pubKeyFP: nil)

        guard let existingIndex = findDiscoveredDeviceIndex(
            name: deviceName,
            ipv4: ipv4,
            ipv6: ipv6,
            bonjourIdentifier: bonjourUniqueIdentifier,
            strongIdentity: strongIdentity
        ) else {
            logger.debug("ℹ️ 忽略离线事件：未匹配到设备 [\(serviceType)] name=\(deviceName, privacy: .public)")
            return
        }

        var existing = discoveredDevices[existingIndex]
        existing.services.removeAll { $0 == serviceType }
        existing.portMap.removeValue(forKey: serviceType)

        let remainingTransportServices = existing.services.filter { $0.hasPrefix("_") }
        if remainingTransportServices.isEmpty {
            removeDiscoveredDevice(at: existingIndex)
            logger.info("设备已离线: \(existing.name, privacy: .public) [\(serviceType, privacy: .public)]")
            return
        }

        if !remainingTransportServices.contains("_skybridge._tcp") {
            existing.services.removeAll { $0 == "hs_soa" }
        }

        discoveredDevices[existingIndex] = existing
        discoveryCapacityState.recordActivity(for: existing.id, at: Date())
        let remainingServiceSummary = remainingTransportServices.joined(separator: ",")
        logger.info(
            "🧹 设备服务下线: \(existing.name, privacy: .public) - 移除=\(serviceType, privacy: .public), 剩余=\(remainingServiceSummary, privacy: .public)"
        )
    }

 // MARK: - 监听器 / 连接状态

 /// 处理监听器状态更新
    private func handleListenerStateUpdate(_ state: NWListener.State) {
        switch state {
        case .ready:
            isAdvertising = true
            logger.info("📡 监听器就绪")
        case .failed(let error):
            isAdvertising = false
            logger.error("❌ 监听器失败: \(error.localizedDescription)")
        case .cancelled:
            isAdvertising = false
            logger.info("⏹️ 监听器已取消")
        case .waiting(let error):
            isAdvertising = false
            logger.warning("⚠️ 监听器等待网络可用: \(error.localizedDescription)")
        case .setup:
            break
        @unknown default:
            isAdvertising = false
        }
    }

    private func handleAdvertisementReadiness(_ isReady: Bool) {
        isAdvertising = isReady
        if !isReady {
            logger.warning("⚠️ Bonjour registration is not currently published")
        }
    }

 /// 处理新连接（传入 TCP）
    private func handleNewConnection(_ connection: NWConnection) {
        guard acceptingInboundControlConnections else {
            logger.info("⏹️ 拒绝生命周期停止期间到达的 P2P 入站连接")
            connection.cancel()
            return
        }
        guard registerProvisionalInboundConnection(connection) else { return }
        logger.info("🔗 收到新连接")

 // 设置连接状态处理器
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor [weak self, weak connection] in
                guard let connection else { return }
                self?.handleIncomingConnectionStateUpdate(state, connection: connection)
            }
        }

 // 启动连接
        connection.start(queue: .global())
    }

 /// 处理主动发起的连接状态更新
    private func handleConnectionStateUpdate(
        _ state: NWConnection.State,
        for deviceId: String,
        connection: NWConnection
    ) {
        guard connections[deviceId] === connection else {
            return
        }
        switch state {
        case .ready:
            logger.info("✅ 连接传输层就绪: \(deviceId)")
            if connectionStatus == .disconnected || connectionStatus == .failed {
                connectionStatus = .connecting
            }
        case .failed(let error):
            logger.error("❌ 连接失败: \(deviceId), 错误: \(error.localizedDescription)")
            if let authenticated = authenticatedConnections.removeValue(forKey: deviceId) {
                authenticated.disconnect()
            }
            connections.removeValue(forKey: deviceId)
            connectionStatus = .failed
        case .cancelled:
            logger.info("⏹️ 连接已取消: \(deviceId)")
            if let authenticated = authenticatedConnections.removeValue(forKey: deviceId) {
                authenticated.disconnect()
            }
            connections.removeValue(forKey: deviceId)
            connectionStatus = connections.isEmpty ? .disconnected : connectionStatus
        default:
            break
        }
    }

 /// 处理传入连接状态更新
    private func handleIncomingConnectionStateUpdate(_ state: NWConnection.State, connection: NWConnection) {
        switch state {
        case .ready:
            logger.info("✅ 传入连接就绪")
            connection.stateUpdateHandler = nil
            // 处理传入控制通道（握手/验签/能力协商）
            // 重要：P2PDiscoveryService 是 @MainActor；入站读取/握手必须放到后台，
            // 否则主线程繁忙时会导致对端握手超时并主动断开。
            let sessionId = UUID()
            let classicTransferLifetime = ClassicTransferSessionRegistry.SessionLifetime()
            let audioCarrier = P2PAudioCarrier(connection: connection, controlTransport: .network)
            registerInboundControlSession(
                id: sessionId,
                connection: connection,
                classicTransferLifetime: classicTransferLifetime,
                audioCarrier: audioCarrier
            )
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.handleInboundControlChannel(
                    connection,
                    sessionId: sessionId,
                    classicTransferLifetime: classicTransferLifetime,
                    audioCarrier: audioCarrier
                )
            }
            attachInboundControlSessionTask(task, id: sessionId)
        case .failed(let error):
            finishProvisionalInboundConnection(connection)
            if case NWError.posix(let posixErr) = error, posixErr == .ECONNREFUSED || posixErr == .EADDRNOTAVAIL {
                logger.debug("传入连接失败(预期探测失败): \(posixErr.rawValue)")
            } else {
                logger.error("❌ 传入连接失败: \(error.localizedDescription)")
            }
            connection.stateUpdateHandler = nil
            connection.cancel()
        case .cancelled:
            finishProvisionalInboundConnection(connection)
            connection.stateUpdateHandler = nil
            logger.info("⏹️ 传入连接已取消")
        default:
            break
        }
    }

    private func resolveInboundPeerIdentifier(for endpoint: NWEndpoint) -> String {
        let fallback = Self.fallbackPeerIdentifier(for: endpoint)
        switch endpoint {
        case .hostPort(let host, _):
            let hostText = String(describing: host).lowercased()
            if let match = discoveredDevices.first(where: {
                ($0.ipv4?.lowercased() == hostText) || ($0.ipv6?.lowercased() == hostText)
            }) {
                if let deviceId = match.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty {
                    return "id:\(deviceId)"
                }
                if let unique = match.uniqueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !unique.isEmpty {
                    return unique
                }
            }
            return fallback
        case .service(let name, _, let domain, _):
            let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedDomain = (domain.isEmpty ? "local." : domain).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let match = discoveredDevices.first(where: { device in
                let cleaned = device.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return cleaned == normalizedName || cleaned.contains(normalizedName)
            }) {
                if let deviceId = match.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty {
                    return "id:\(deviceId)"
                }
                if let unique = match.uniqueIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !unique.isEmpty {
                    return unique
                }
            }
            return "bonjour:\(normalizedName)@\(normalizedDomain)"
        default:
            return fallback
        }
    }

    private nonisolated static func fallbackPeerIdentifier(for endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service(let name, _, let domain, _):
            let resolvedDomain = domain.isEmpty ? "local." : domain
            return "bonjour:\(name)@\(resolvedDomain)"
        case .hostPort(let host, _):
            return "host:\(host)"
        default:
            return endpoint.debugDescription
        }
    }

    private nonisolated static func canonicalSOAIdentityString(_ raw: String) -> String {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("id:") {
            normalized.removeFirst(3)
        }
        return normalized
    }

    private nonisolated static func soaPeerIdBytes(from raw: String) -> Data {
        let canonical = canonicalSOAIdentityString(raw)
        return Data(SHA256.hash(data: Data(canonical.utf8)))
    }

    @available(macOS 14.0, iOS 17.0, *)
    private nonisolated static func localSOAIdentitySnapshot() async throws -> (deviceID: String, peerID: Data) {
        let deviceID = try await SelfIdentityProvider.shared.existingProtocolIdentityDeviceIdReadOnly()
        return (deviceID, soaPeerIdBytes(from: deviceID))
    }

    /// 入站控制通道处理（回退 HandshakeDriver，与 iOS 互通）
    nonisolated private func handleInboundControlChannel(
        _ connection: NWConnection,
        sessionId inboundControlSessionId: UUID,
        classicTransferLifetime: ClassicTransferSessionRegistry.SessionLifetime,
        audioCarrier: P2PAudioCarrier
    ) async {
        let logger = Logger(subsystem: "com.skybridge.Compass", category: "P2PInboundHandshake")
        var didMarkEstablished = false
        var peerIdForPresence = Self.stableEndpointLabel(for: connection.endpoint)
        var declaredDeviceIdForVerification: String?
        let classicTransferSessionId = "p2p-discovery-inbound-\(UUID().uuidString.lowercased())"
        var inboundPairKey: Data?
        var establishedArbiterLease: PeerSessionArbiter.EstablishedLease?
        var previousEstablishedArbiterLeaseBeforeRekey: PeerSessionArbiter.EstablishedLease?
        var driver: HandshakeDriver?
        var presenceLease: ConnectionPresenceService.PresenceLease?
        var classicTransferSessionLease: ClassicTransferSessionRegistry.SessionLease?
        var productConnectivityAttemptOwner: ProductConnectivityAttemptOwner?

        func failProductConnectivityAttempt(
            _ reason: ProductConnectivityAttemptFailureReason
        ) async {
            guard let owner = productConnectivityAttemptOwner else { return }
            productConnectivityAttemptOwner = nil
            _ = await MainActor.run {
                ProductReleaseEvidenceRecorder.shared.failConnectivityAttempt(
                    owner: owner,
                    reason: reason
                )
            }
        }

        func runSession() async {

        func waitUntilReady(timeoutSeconds: Double) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while Date() < deadline {
                if connection.state == .ready { return true }
                if case .failed = connection.state { return false }
                if case .cancelled = connection.state { return false }
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    return false
                }
            }
            return connection.state == .ready
        }

        if connection.state != .ready {
            _ = await waitUntilReady(timeoutSeconds: 3.0)
        }

        struct DirectHandshakeTransport: DiscoveryTransport {
            let connection: NWConnection
            func send(to peer: PeerIdentifier, data: Data) async throws {
                let framed = try P2PControlFramePolicy.frame(body: data)
                try await P2PDiscoveryService.sendContent(framed, over: connection, timeoutSeconds: 5.0)
            }
        }

        func sendAck(_ code: UInt8) async throws {
            try await Self.sendContent(Data([code]), over: connection, timeoutSeconds: 5.0)
        }

        func sendFramed(_ data: Data) async throws {
            let framed = try P2PControlFramePolicy.frame(body: data)
            try await Self.sendContent(framed, over: connection, timeoutSeconds: 5.0)
        }

        let transport = DirectHandshakeTransport(connection: connection)
        let resolvedPeerId = await MainActor.run { [weak self] in
            self?.resolveInboundPeerIdentifier(for: connection.endpoint) ?? Self.fallbackPeerIdentifier(for: connection.endpoint)
        }
        // SOA is a MessageA concern. Bootstrap PIB/SKR frames must be read and
        // classified without entering Keychain or identity-creation paths.
        // Cache the committed identity for this socket so rekey reuses the same
        // listener-generation authority.
        var localSOAPeerId: Data?
        var localProtocolDeviceId: String?
        var initialHandshakeProcessingLease: ProvisionalInboundProcessingLease?
        var expectedRemoteSOAPeerId: Data?
        // Protocol-grade gate:
        // Only .established promotes keys to the active business-traffic channel.
        // waitingFinished may derive candidate keys for verification UX, but must not
        // unlock app-message processing or shared connected state.
        var sessionKeys: SessionKeys?
        var previousSessionKeysBeforeRekey: SessionKeys?
        var previousAuthenticatedRemoteAuthorityBeforeRekey: AuthenticatedRemoteAuthority?
        var authenticatedPeerBinding: AuthenticatedHandshakePeerBinding?
        var authenticatedLocalBinding: ProtocolIdentityBinding?
        var previousPeerBindingBeforeRekey: AuthenticatedHandshakePeerBinding?
        var previousLocalBindingBeforeRekey: ProtocolIdentityBinding?
        var previousAudioHistoryBeforeRekey: P2PAudioCarrier.StreamHistory?
        var lastPairingIdentityExchangeReply: PairingIdentityExchangeReplyThrottleState?
        var didSendPostAuthPairingIdentityExchange = false
        var authenticatedRemoteAuthority: AuthenticatedRemoteAuthority?
        var latestPeerFileTransferPort: UInt16?
        var latestPeerDisplayName: String?
        struct PairingOperationState: Sendable {
            var sessionKeys: SessionKeys?
            var authority: AuthenticatedRemoteAuthority?
            var isRekeying: Bool
        }
        let pairingOperationState = OSAllocatedUnfairLock(
            initialState: PairingOperationState(
                sessionKeys: nil,
                authority: nil,
                isRekeying: false
            )
        )
        let peer = PeerIdentifier(deviceId: resolvedPeerId)
        peerIdForPresence = peer.deviceId
	        let endpointDescriptionForPresence = Self.stableEndpointLabel(for: connection.endpoint)
	        let endpointHostOrIPForClassicTransfer = Self.endpointHostOrIP(for: connection.endpoint)
	        let peerDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(peer.deviceId)
	        let endpointDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(endpointDescriptionForPresence)
	        var latestPeerCapabilities: [String] = []
        var acceptedClassicCapabilities: ClassicTransferPeerCapabilities?

        func refreshInboundControlSessionAliases() async {
            await MainActor.run {
                self.upsertInboundControlSession(
                    id: inboundControlSessionId,
                    connection: connection,
                    aliases: [
                        declaredDeviceIdForVerification,
                        peerIdForPresence,
                        peer.deviceId,
                        endpointHostOrIPForClassicTransfer,
                        endpointDescriptionForPresence
                    ],
                    authenticatedAuthority: authenticatedRemoteAuthority,
                    peerBinding: authenticatedPeerBinding
                )
            }
        }
        await refreshInboundControlSessionAliases()

        func trimmedIdentifier(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        func isCurrentPairingOperation(
            keys expectedKeys: SessionKeys,
            authority expectedAuthority: AuthenticatedRemoteAuthority
        ) -> Bool {
            let current = pairingOperationState.withLock { $0 }
            guard !Task.isCancelled,
                  !current.isRekeying,
                  let currentKeys = current.sessionKeys,
                  currentKeys.sessionId == expectedKeys.sessionId,
                  currentKeys.transcriptHash == expectedKeys.transcriptHash,
                  current.authority == expectedAuthority else {
                return false
            }
            if case .failed = connection.state { return false }
            if case .cancelled = connection.state { return false }
            return true
        }

        func validatedPairingIdentityPayload(
            _ payload: AppMessage.PairingIdentityExchangePayload
        ) -> AppMessage.PairingIdentityExchangePayload? {
	            guard let normalized = payload.normalizedBootstrapPayload else {
	                logger.warning(
	                    "⚠️ ignoring pairingIdentityExchange with empty declaredDeviceId: peer=\(peerDiagnosticLabel, privacy: .public) endpoint=\(endpointDiagnosticLabel, privacy: .public)"
	                )
	                return nil
	            }
            return normalized
        }

        func validatedPairingIdentityAuthority(
            _ payload: AppMessage.PairingIdentityExchangePayload
        ) async -> ValidatedPairingIdentityAuthority? {
            await AuthenticatedProtocolIdentityBinding
                .validatedPairingIdentityAuthorityForPersistence(
                payload: payload,
                authority: authenticatedRemoteAuthority,
                authenticatedRemoteSOAPeerId: expectedRemoteSOAPeerId,
                sessionDeviceIds: [peer.deviceId, peerIdForPresence]
            )
        }

        func cryptoKind(for suite: CryptoSuite) -> String {
            ConnectionCryptoPresentation.modeLabel(kind: nil, suite: suite.rawValue) ?? suite.rawValue
        }

        func displayNameFromPeerId(_ peerId: String) -> String? {
            if peerId.hasPrefix("bonjour:") {
                let rest = peerId.dropFirst("bonjour:".count)
                return LocalDevicePresentation.sanitizedDisplayNameCandidate(
                    rest.split(separator: "@", maxSplits: 1).first.map(String.init)
                )
            }
            return LocalDevicePresentation.sanitizedDisplayNameCandidate(peerId)
        }

        func resolvedDisplayName(
            raw: String?,
            model: String?,
            platform: String?,
            fallbackPeerId: String
        ) -> String {
            LocalDevicePresentation.displayDeviceName(
                rawDeviceName: raw ?? displayNameFromPeerId(fallbackPeerId),
                modelName: model,
                platformName: platform ?? ""
            ) ?? "P2P Peer"
        }

        @Sendable func encryptAppPayload(_ plaintext: Data, with keys: SessionKeys) throws -> Data {
            let key = SymmetricKey(data: keys.sendKey)
            let box = try AES.GCM.seal(plaintext, using: key)
            guard let combined = box.combined else {
                throw AuthenticatedAppPayloadCryptoError.combinedCiphertextUnavailable
            }
            return combined
        }

        func decryptAppPayload(_ ciphertext: Data, with keys: SessionKeys) throws -> Data {
            let key = SymmetricKey(data: keys.receiveKey)
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(box, using: key)
        }

        func isLikelyHandshakeControlPacket(_ data: Data) -> Bool {
            Self.isLikelyHandshakeControlFrame(data)
        }

        func authenticateProductConnectivityAttemptIfReady(
            keys: SessionKeys
        ) async {
            guard authenticatedRemoteAuthority != nil,
                  let owner = productConnectivityAttemptOwner else {
                return
            }
            productConnectivityAttemptOwner = nil
            guard let driverSnapshot = driver,
                  let confirmation = await driverSnapshot
                    .authenticatedFinishedConfirmation(matching: keys),
                  driver === driverSnapshot else {
                _ = await MainActor.run {
                    ProductReleaseEvidenceRecorder.shared.failConnectivityAttempt(
                        owner: owner,
                        reason: .publicationFailed
                    )
                }
                return
            }
            let sessionReference = confirmation.sessionReference
            let recorded = await MainActor.run {
                ProductReleaseEvidenceRecorder.shared.authenticateConnectivityAttempt(
                    owner: owner,
                    sessionReference: sessionReference,
                    negotiatedSuite: keys.negotiatedSuite
                )
            }
            if !recorded {
                _ = await MainActor.run {
                    ProductReleaseEvidenceRecorder.shared.failConnectivityAttempt(
                        owner: owner,
                        reason: .publicationFailed
                    )
                }
            }
        }

        func publishInboundPresence(keys: SessionKeys) async -> Bool {
            let suite = keys.negotiatedSuite
            let kind = cryptoKind(for: suite)
            let verifiedPeerId = trimmedIdentifier(declaredDeviceIdForVerification)
            let peerId = verifiedPeerId ?? peerIdForPresence
            let advertisedTransferPort = latestPeerFileTransferPort
            let peerDisplayName = latestPeerDisplayName
            let previousPresenceLease = presenceLease

            let publishedLease: ConnectionPresenceService.PresenceLease? = await MainActor.run {
                () -> ConnectionPresenceService.PresenceLease? in
                var resolved = Self.resolveInboundPresenceRoute(
                    peerId: peerId,
                    endpointLabel: endpointDescriptionForPresence,
                    discoveredDevices: self.discoveredDevices,
                    unifiedDevices: UnifiedOnlineDeviceSnapshotAccess.snapshot()
                )
                resolved.name = resolvedDisplayName(
                    raw: peerDisplayName ?? resolved.name,
                    model: nil,
                    platform: nil,
                    fallbackPeerId: peerId
                )

                guard let displayAddress = resolved.displayAddress?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !displayAddress.isEmpty else {
                    logger.error(
                        "❌ inbound establish route missing: peer=\(SkyBridgeDiagnosticRedaction.stableIdentifierLabel(peerId), privacy: .public) endpoint=\(endpointDiagnosticLabel, privacy: .public)"
                    )
                    return nil
                }
                let routeDescriptor = resolved.transferRouteDescriptor(
                    peerId: peerId, advertisedPort: advertisedTransferPort, connectedAt: Date())
                // The authenticated control connection is already usable for native audio.
                // Publish its owned presence even if the phone exposes no separate file listener.
                guard let lease = ConnectionPresenceService.shared.markConnectedOwned(
                    peerId: peerId,
                    displayName: resolved.name,
                    address: displayAddress,
                    cryptoKind: kind,
                    suite: suite.rawValue,
                    routeDescriptor: routeDescriptor,
                    controlTransport: .network,
                    replacing: previousPresenceLease
                ) else {
                    logger.error("❌ inbound establish contract incomplete: peer=\(peerId, privacy: .public)")
                    return nil
                }

                ConnectionPresenceService.shared.clearRekeying(peerId: peerId)
                #if os(macOS)
                // `UnifiedOnlineDeviceManager` 是 macOS 侧在线设备聚合器（UI 展示用），不参与 P2P 协议决策。
                // Endpoint-only presence is temporary. Persist a device row
                // only after the signed identity has supplied its stable ID.
                if verifiedPeerId != nil {
                    UnifiedOnlineDeviceManager.shared.markDeviceAsConnected(
                        peerId: peerId,
                        displayName: resolved.name,
                        cryptoKind: kind,
                        suite: suite.rawValue,
                        guardStatus: "守护中"
                    )
                }
                #endif
                return lease
            }
            guard let publishedLease else {
                // First publication may await identity/route metadata. A
                // previously published socket must never reclaim a lost owner.
                if previousPresenceLease != nil { connection.cancel() }
                return false
            }
            presenceLease = publishedLease
            await authenticateProductConnectivityAttemptIfReady(keys: keys)
            return true
        }

        func normalizedIdentityCapabilities(
            from payload: AppMessage.PairingIdentityExchangePayload
        ) -> [String] {
            ClassicTransferCapability.normalizedRemoteCapabilities(
                payload.capabilities,
                fileTransferPort: payload.fileTransferPort,
                remoteControlPort: payload.remoteControlPort
            )
        }

        func recordRemoteControlSecurityIdentity(
            from payload: AppMessage.PairingIdentityExchangePayload,
            validatedAuthority: ValidatedPairingIdentityAuthority
        ) {
            let identity = RemoteControlSecurityIdentity(
                accountDisplayName: payload.accountDisplayName,
                nebulaId: payload.nebulaId,
                deviceId: validatedAuthority.declaredDeviceId,
                deviceName: LocalDevicePresentation.sanitizedDisplayNameCandidate(payload.deviceName)
            )
            guard !identity.isEmpty else { return }
            latestPeerDisplayName = identity.deviceName
            let aliases = validatedAuthority.authorizedDeviceIds + [
                LocalDevicePresentation.sanitizedDisplayNameCandidate(payload.deviceName),
                endpointHostOrIPForClassicTransfer,
                endpointDescriptionForPresence
            ].compactMap { $0 }
            RemoteControlSecurityPeerIdentityStore.record(
                identity: identity,
                aliases: aliases
            )
        }

        func recordRemoteControlSecurityIdentity(
            from payload: AppMessage.HeartbeatPayload
        ) {
            guard let authenticatedDeviceId = trimmedIdentifier(
                declaredDeviceIdForVerification
            ) else {
                return
            }
            let identity = RemoteControlSecurityIdentity(
                accountDisplayName: payload.accountDisplayName,
                nebulaId: payload.nebulaId,
                deviceId: authenticatedDeviceId,
                deviceName: LocalDevicePresentation.sanitizedDisplayNameCandidate(payload.deviceName)
            )
            guard !identity.isEmpty else { return }
            RemoteControlSecurityPeerIdentityStore.record(
                identity: identity,
                aliases: [
                    authenticatedDeviceId,
                    LocalDevicePresentation.sanitizedDisplayNameCandidate(payload.deviceName),
                    peer.deviceId,
                    peerIdForPresence,
                    endpointHostOrIPForClassicTransfer,
                    endpointDescriptionForPresence
                ].compactMap { $0 }
            )
        }

        @Sendable func makeLocalPairingIdentityExchangeMessage(
            reason: String
        ) async -> (
            message: AppMessage,
            kemKeyCount: Int,
            localId: String,
            fileTransferPort: UInt16?,
            remoteControlPort: UInt16?
        )? {
            let provider = CryptoProviderFactory.make(policy: .preferPQC)
            let km = DeviceIdentityKeyManager.shared
            let kemKeys: [KEMPublicKeyInfo]
            do {
                kemKeys = KEMPublicKeyInfo.normalizedValidKeys(
                    try await km.pairingIdentityKEMPublicKeys(using: provider)
                )
            } catch {
                logger.warning(
                    "⚠️ 本机 KEM 公钥准备失败（\(reason, privacy: .public)）：\(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                )
                return nil
            }
            guard !kemKeys.isEmpty else {
                logger.warning("⚠️ 跳过 pairingIdentityExchange \(reason, privacy: .public)：本机无有效 KEM 公钥")
                return nil
            }

            let localIdRaw: String
            do {
                localIdRaw = try await SelfIdentityProvider.shared
                    .protocolIdentityDeviceId(allowCreate: true)
            } catch {
                logger.error(
                    "❌ pairing identity exchange local authority unavailable (\(reason, privacy: .public)): \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                )
                return nil
            }
            let localId = localIdRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !localId.isEmpty else {
                logger.warning("⚠️ 跳过 pairingIdentityExchange \(reason, privacy: .public)：本机 deviceId 为空")
                return nil
            }

            let endpoints = ServiceEndpointRegistry.shared.snapshot()
            let localIdentity = RemoteControlSecurityNoticeCenter.cachedLocalIdentitySnapshot()
            let localPresentation = LocalDevicePresentation.currentProtocolMetadata()
            let protocolIdentityPublicKeys: [AppMessage.ProtocolIdentityPublicKeyInfo]
            do {
                protocolIdentityPublicKeys = try await Self.localProtocolIdentityPublicKeysForPairing()
            } catch {
                logger.error(
                    "❌ pairing identity exchange protocol authority unavailable (\(reason, privacy: .public)): \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                )
                return nil
            }
            let message = AppMessage.pairingIdentityExchange(.init(
                deviceId: localId,
                kemPublicKeys: kemKeys,
                protocolIdentityPublicKeys: protocolIdentityPublicKeys,
                deviceName: localPresentation.deviceName,
                modelName: localPresentation.modelName,
                platform: localPresentation.platformName,
                osVersion: localPresentation.osVersion,
                chip: nil,
                accountDisplayName: localIdentity?.accountDisplayName,
                nebulaId: localIdentity?.nebulaId,
                capabilities: ["clipboard_sync", "file_transfer", ClassicTransferApprovalContract.capability, "remote_desktop", "remote_control"],
                fileTransferPort: endpoints.fileTransferPort,
                remoteControlPort: endpoints.remoteControlPort
            ))
            return (
                message: message,
                kemKeyCount: kemKeys.count,
                localId: localId,
                fileTransferPort: endpoints.fileTransferPort,
                remoteControlPort: endpoints.remoteControlPort
            )
        }

        @Sendable func publishCurrentPairingIdentity(_ message: AppMessage, keys: SessionKeys) async throws {
            guard case .pairingIdentityExchange(let prepared) = message else {
                throw P2PAudioCapabilityPublicationError.identityUnavailable
            }
            try await P2PAudioCapabilityPublication.send(over: connection) { enqueue in
                let payload = prepared.replacingAudioReceiveCapabilities(
                    self.incomingAudioChannelRegistry.advertisedReceiveCapabilities)
                try pairingOperationState.withLock { current in
                    guard let live = current.sessionKeys, live.sessionId == keys.sessionId,
                          live.sendKey == keys.sendKey, live.receiveKey == keys.receiveKey,
                          live.transcriptHash == keys.transcriptHash else {
                        throw P2PConnectionError.staleAuthenticatedFrame
                    }
                    let plaintext = try JSONEncoder().encode(AppMessage.pairingIdentityExchange(payload))
                    let ciphertext = try encryptAppPayload(plaintext, with: live)
                    let padded = try TrafficPadding.wrapForP2PControlFrame(ciphertext, label: "tx")
                    try enqueue(P2PControlFramePolicy.frame(body: padded))
                }
            }
        }

        func sendInboundPostAuthPairingIdentityExchange(keys: SessionKeys) async throws {
            guard !didSendPostAuthPairingIdentityExchange else { return }
            guard let localIdentity = await makeLocalPairingIdentityExchangeMessage(reason: "inbound post-auth") else {
                throw NSError(
                    domain: "SkyBridge.P2PDiscovery",
                    code: 1001,
                    userInfo: [
                        NSLocalizedDescriptionKey: "inbound_post_auth_pairing_identity_unavailable"
                    ]
                )
            }

            try await publishCurrentPairingIdentity(localIdentity.message, keys: keys)
	            didSendPostAuthPairingIdentityExchange = true
	            let localDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(localIdentity.localId)
	            logger.info(
	                "🔑 inbound post-auth pairingIdentityExchange sent: peer=\(peerDiagnosticLabel, privacy: .public) local=\(localDiagnosticLabel, privacy: .public) keys=\(localIdentity.kemKeyCount, privacy: .public) fileTransferPort=\(localIdentity.fileTransferPort.map(String.init) ?? "-", privacy: .public) remoteControlPort=\(localIdentity.remoteControlPort.map(String.init) ?? "-", privacy: .public)"
	            )
	        }

        await MainActor.run {
            let refresh = P2PAudioCapabilityRefresh(operation: {
                let current = pairingOperationState.withLock { $0 }
                // Pending handshakes publish current flags in their normal
                // pairing response, rather than creating another trust request.
                guard !current.isRekeying, let keys = current.sessionKeys,
                      audioCarrier.hasCommittedPeer else { return }
                guard let local = await makeLocalPairingIdentityExchangeMessage(reason: "audio receiver changed") else {
                    throw P2PAudioCapabilityPublicationError.identityUnavailable
                }
                try await publishCurrentPairingIdentity(local.message, keys: keys)
            }, reportFailure: { error in
                logger.error("Inbound audio capability refresh failed: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
            })
            guard var session = self.inboundControlSessions[inboundControlSessionId] else {
                refresh.retire(); return
            }
            session.audioCapabilityRefresh = refresh
            self.inboundControlSessions[inboundControlSessionId] = session
        }

        func refreshInboundRouteFromHeartbeat(
            _ payload: AppMessage.HeartbeatPayload,
            keys: SessionKeys
        ) async -> Bool {
            // Heartbeat is authenticated by the session key, but its self-reported
            // deviceId is not identity authority. Only the SOA/PIB-validated pairing
            // exchange may assign declaredDeviceIdForVerification or add aliases.
            latestPeerCapabilities = ClassicTransferCapability.normalizedRemoteCapabilities(
                payload.capabilities ?? latestPeerCapabilities,
                fileTransferPort: payload.fileTransferPort ?? latestPeerFileTransferPort,
                remoteControlPort: payload.remoteControlPort
            )
            if let port = payload.fileTransferPort {
                latestPeerFileTransferPort = port
            }
            recordRemoteControlSecurityIdentity(from: payload)

	        guard let activeClassicTransferSessionLease = classicTransferSessionLease,
	              await ClassicTransferSessionRegistry.shared.refreshIfOwned(
	                activeClassicTransferSessionLease,
	                capabilities: payload.capabilities,
	                fileTransferPort: payload.fileTransferPort,
	                remoteControlPort: payload.remoteControlPort
	              ) else {
	            logger.error(
	                "⛔️ inbound classic transfer heartbeat lost exact owner; closing stale session"
	            )
	            connection.cancel()
	            return false
	        }
	            if await publishInboundPresence(keys: keys) {
	                let routeDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(declaredDeviceIdForVerification ?? peer.deviceId)
	                logger.debug(
	                    "📡 refreshed inbound file-transfer route from heartbeat: peer=\(routeDiagnosticLabel, privacy: .public) fileTransferPort=\(latestPeerFileTransferPort.map(String.init) ?? "-", privacy: .public)"
	                )
	            }
	        return true
	        }

        func publishInboundClassicTransferSession(keys: SessionKeys) async -> Bool {
            let declaredPeerId = trimmedIdentifier(declaredDeviceIdForVerification)
            let fallbackPeerId = trimmedIdentifier(peer.deviceId)
                ?? trimmedIdentifier(peerIdForPresence)
                ?? endpointDescriptionForPresence
            let primaryPeerId = declaredPeerId ?? fallbackPeerId
            let resolvedPeerDeviceId = PeerTrustLookup.persistentDeviceId(from: declaredPeerId)
                ?? PeerTrustLookup.persistentDeviceId(from: fallbackPeerId)
                ?? primaryPeerId
            let aliases = Self.normalizedClassicTransferSessionAliases([
                declaredDeviceIdForVerification,
                primaryPeerId,
                peer.deviceId,
                peerIdForPresence,
                endpointHostOrIPForClassicTransfer,
                endpointDescriptionForPresence
            ])
            let snapshot = ClassicTransferSessionSnapshot(
                sessionId: classicTransferSessionId,
                matchDeviceId: primaryPeerId,
                resolvedPeerDeviceId: resolvedPeerDeviceId,
                aliases: aliases,
                endpointHostOrIP: endpointHostOrIPForClassicTransfer,
                capabilities: latestPeerCapabilities,
                sessionKeys: keys,
                capabilityEvidence: acceptedClassicCapabilities,
                authenticatedFingerprint: declaredPeerId == nil ? nil : authenticatedRemoteAuthority?.protocolPublicKeyFingerprint
            )
            if let activeLease = classicTransferSessionLease {
                guard await ClassicTransferSessionRegistry.shared
                    .updateAuthenticatedSessionIfOwned(activeLease, snapshot: snapshot) else {
                    logger.error(
                        "⛔️ inbound classic transfer owner was replaced; closing stale session"
                    )
                    connection.cancel()
                    return false
                }
            } else {
                guard let lease = await ClassicTransferSessionRegistry.shared.upsertOwned(
                    session: snapshot, lifetime: classicTransferLifetime
                ) else {
                    logger.error("⛔️ inbound classic transfer owner was retired; closing stale session")
                    connection.cancel()
                    return false
                }
                classicTransferSessionLease = lease
            }
            return true
        }

        logger.info("🤝 入站连接：启用 HandshakeDriver 兼容通道（iOS 互通） state=\(String(describing: connection.state), privacy: .public)")

        do {
            while true {
                if case .failed = connection.state { break }
                if case .cancelled = connection.state { break }
                let receiveTimeoutSeconds = didMarkEstablished
                    || initialHandshakeProcessingLease != nil
                    ? P2PInboundAdmissionPolicy.deadlineSeconds(for: .initialHandshake)
                    : P2PInboundAdmissionPolicy.deadlineSeconds(for: .awaitingFirstFrame)
                let payload = try await Self.receiveBootstrapFrame(
                    over: connection,
                    timeoutSeconds: receiveTimeoutSeconds
                )
                let frame = Self.normalizeInboundControlFrame(payload)

                if let plaintextControl = try? AppMessage.decodeWireMessage(from: frame),
                   Self.isInboundBootstrapControlRequest(plaintextControl) {
                    // The peer supplied a valid bounded frame. Replace the
                    // first-frame deadline with a longer processing deadline,
                    // but retain the admission slot until signing and response
                    // delivery complete.
                    let processingStage: P2PInboundAdmissionStage
                    switch plaintextControl {
                    case .protocolIdentityBindingConfirm, .handshakeConfigurationRequest:
                        processingStage = .protocolIdentityConfirmation
                    default:
                        processingStage = .bootstrapCrypto
                    }
                    let processingLease = await MainActor.run {
                        self.beginProcessingProvisionalInboundConnection(
                            connection,
                            stage: processingStage,
                            protocolIdentityConfirmationResponseBudgetSeconds:
                                Self.protocolIdentityBindingResponseTimeoutSeconds()
                        )
                    }
                    guard let processingLease else {
                        connection.cancel()
                        return
                    }
                    if let controlResponse = await Self.makeBootstrapControlResponse(for: plaintextControl) {
                        try Task.checkCancellation()
                        guard await MainActor.run(body: {
                            self.isCurrentProvisionalInboundProcessingLease(
                                processingLease,
                                for: connection
                            )
                        }) else {
                            connection.cancel()
                            return
                        }
                        let encoded = try JSONEncoder().encode(controlResponse.message)
                        try await sendFramed(encoded)
                        try Task.checkCancellation()
                        guard await MainActor.run(body: {
                            self.isCurrentProvisionalInboundProcessingLease(
                                processingLease,
                                for: connection
                            )
                        }) else {
                            connection.cancel()
                            return
                        }
                        if let binding = controlResponse.protocolIdentityBindingPayload,
                           let code = controlResponse.protocolIdentityBindingCode {
                            await MainActor.run {
                                PairingTrustApprovalService.shared.showProtocolIdentityBindingCode(
                                    peerEndpoint: endpointDescriptionForPresence,
                                    declaredDeviceId: binding.deviceId,
                                    displayName: resolvedDisplayName(
                                        raw: binding.deviceName,
                                        model: nil,
                                        platform: nil,
                                        fallbackPeerId: peer.deviceId
                                    ),
                                    model: nil,
                                    platform: nil,
                                    osVersion: nil,
                                    verificationCode: code,
                                    protocolIdentityFingerprint: binding.protocolIdentityFingerprint
                                )
                            }
                        }
                        if controlResponse.isFailure {
                            logger.error("\(controlResponse.statusLine, privacy: .public)")
                        } else {
                            logger.info("\(controlResponse.statusLine, privacy: .public)")
                        }
                        RemoteControlSmokeStatusWriter.append(controlResponse.statusLine)
                        _ = await MainActor.run {
                            self.finishProvisionalInboundConnection(
                                connection,
                                ifOwnedBy: processingLease
                            )
                        }
                        connection.cancel()
                        return
                    }
                    logger.error(
                        "⛔️ bootstrap control frame recognized but produced no response; closing provisional inbound"
                    )
                    connection.cancel()
                    return
                }

                // A failed rekey retains the old keys but retires its driver. A subsequent
                // MessageA must still suspend audio and snapshot that exact old epoch.
                let rekeyMessageA: HandshakeMessageA?
                if let candidate = try? HandshakeMessageA.decode(from: frame) {
                    if let currentDriver = driver {
                        let driverState = await currentDriver.getCurrentState()
                        rekeyMessageA = Self.shouldRestartInboundHandshakeForRekey(state: driverState, frame: frame) ? candidate : nil
                    } else { rekeyMessageA = sessionKeys != nil ? candidate : nil }
                } else { rekeyMessageA = nil }
                if let messageA = rekeyMessageA {
                        audioCarrier.invalidate()
                        previousAudioHistoryBeforeRekey = audioCarrier.streamHistory()
                        previousPeerBindingBeforeRekey = authenticatedPeerBinding
                        previousLocalBindingBeforeRekey = authenticatedLocalBinding
                        let fromSuite = sessionKeys?.negotiatedSuite.rawValue ?? "?"
                        let fromKind = sessionKeys.map { cryptoKind(for: $0.negotiatedSuite) } ?? "?"
                        let toSuite = messageA.supportedSuites.first?.rawValue ?? "?"
                        let toKind = messageA.supportedSuites.first.map { cryptoKind(for: $0) } ?? "?"
                        let rekeyPeerId = peerIdForPresence

                        if let activeLease = establishedArbiterLease {
                            logger.info("🧩 inbound rekey: releasing SOA established guard peer=\(peerIdForPresence, privacy: .public)")
                            guard await PeerSessionArbiter.shared.clearEstablished(
                                activeLease
                            ) else {
                                connection.cancel()
                                return
                            }
                            previousEstablishedArbiterLeaseBeforeRekey = activeLease
                            establishedArbiterLease = nil
                        }
                        Task { @MainActor in
                            ConnectionPresenceService.shared.markRekeying(.init(
                                peerId: rekeyPeerId,
                                fromKind: fromKind,
                                fromSuite: fromSuite,
                                toKind: toKind,
                                toSuite: toSuite
                            ))
                        }
                        logger.info("🔁 入站 rekey：\(fromKind)·\(fromSuite) -> \(toKind)·\(toSuite) peer=\(peerIdForPresence, privacy: .public)")
                        previousSessionKeysBeforeRekey = sessionKeys
                        previousAuthenticatedRemoteAuthorityBeforeRekey = authenticatedRemoteAuthority
                        pairingOperationState.withLock { $0.isRekeying = true }
                        driver = nil
                        sessionKeys = nil
                }

                if let keys = sessionKeys {
                    var handledAuthenticatedAppFrame = false
                    do {
                        let plaintext = try decryptAppPayload(frame, with: keys)
                        let decoded = try P2PInboundControlPayload.decode(plaintext, keys: keys, audioCarrier: audioCarrier)
                        if case .audioOfferNeedsChannel(let offer) = decoded {
                            // Exactly one main-actor admission attempt; no new reader, task queue
                            // or codec. The registry binds the offer before invoking the handler.
                            await MainActor.run { self.deliverIncomingAudioOffer(offer, keys: keys, carrier: audioCarrier) }
                            continue
                        }
                        if case .audioUnavailable = decoded {
                            logger.debug("Audio frame rejected: no admitted audio consumer")
                            continue
                        }
                        guard case .appMessage(let msg) = decoded else { continue }
                        handledAuthenticatedAppFrame = true
                        switch msg {
                        case .usbPeerDiscoveryRequest, .usbPeerDiscoveryResponse, .handshakeConfigurationRequest, .handshakeConfigurationResponse:
                            throw HandshakeConfigurationError.invalidRequest

                            case .kemRefreshRequest, .signedKEMRefresh, .kemRefreshFailure,
                                 .protocolIdentityBindingRequest, .signedProtocolIdentityBinding,
                                 .protocolIdentityBindingConfirm, .signedProtocolIdentityBindingFinalAck:
                                break
                            case .pairingIdentityExchange(let payload):
                                audioCarrier.withdrawChangedPairing(deviceID: payload.deviceId,
                                    capabilities: Set(payload.capabilities ?? []))
                                guard let payload = validatedPairingIdentityPayload(payload) else {
                                    connection.cancel()
                                    return
                                }
                                guard let validatedAuthority = await validatedPairingIdentityAuthority(payload) else {
                                    logger.error(
                                        "⛔️ inbound pairingIdentityExchange rejected before persistence: peer=\(peerDiagnosticLabel, privacy: .public) declared=\(Self.protocolIdentityLogRedaction, privacy: .public) reason=identity_authority_unbound"
                                    )
                                    connection.cancel()
                                    return
                                }
                                guard let pairingAuthorityLease = authenticatedRemoteAuthority else {
                                    logger.error("⛔️ inbound pairing identity lost authenticated authority owner")
                                    connection.cancel()
                                    return
                                }
                                let pairingReservation: PairingIdentityExchangeCommitCoordinator.Reservation
                                do {
                                    pairingReservation = try await PairingIdentityExchangeCommitCoordinator
                                        .reserve(deviceIds: validatedAuthority.authorizedDeviceIds)
                                } catch {
                                    logger.error(
                                        "⛔️ pairing commit admission unavailable: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                                    )
                                    connection.cancel()
                                    return
                                }
                                let transportIsCurrent: @MainActor @Sendable () -> Bool = {
                                    isCurrentPairingOperation(
                                        keys: keys,
                                        authority: pairingAuthorityLease
                                    )
                                }
                                guard await transportIsCurrent() else {
                                    _ = await PairingIdentityExchangeCommitCoordinator
                                        .rollback(pairingReservation)
                                    return
                                }
                                declaredDeviceIdForVerification = validatedAuthority.declaredDeviceId
                                await refreshInboundControlSessionAliases()
                                latestPeerCapabilities = normalizedIdentityCapabilities(from: payload)
                                latestPeerFileTransferPort = payload.fileTransferPort
                                let displayName = resolvedDisplayName(
                                    raw: payload.deviceName,
                                    model: payload.modelName,
                                    platform: payload.platform,
                                    fallbackPeerId: peer.deviceId
                                )

                                await MainActor.run {
                                    PairingTrustApprovalService.shared.updateVerificationCode(
                                        declaredDeviceId: validatedAuthority.declaredDeviceId,
                                        sessionKeys: keys
                                    )
                                }

                                let policyBindingKey = PairingTrustApprovalService.policyBindingKey(
                                    declaredDeviceId: validatedAuthority.declaredDeviceId,
                                    algorithmRawValue: validatedAuthority.protocolSigningAlgorithm.rawValue,
                                    protocolPublicKeyFingerprint: validatedAuthority.protocolPublicKeyFingerprint
                                )
                                let request = PairingTrustApprovalService.Request(
                                    peerEndpoint: endpointDescriptionForPresence,
                                    declaredDeviceId: validatedAuthority.declaredDeviceId,
                                    policyBindingKey: policyBindingKey,
                                    displayName: displayName,
                                    model: payload.modelName,
                                    platform: payload.platform,
                                    osVersion: payload.osVersion,
                                    kemKeyCount: payload.kemPublicKeys.count
                                )

	                                let decision: PairingTrustApprovalService.Decision
		                                let payloadDiagnosticLabel = SkyBridgeDiagnosticRedaction.stableIdentifierLabel(
		                                    validatedAuthority.declaredDeviceId
		                                )
		                                if let persistedDecision = await PairingTrustApprovalService.shared.persistedPolicyDecision(for: request) {
		                                    decision = persistedDecision
		                                    logger.info(
		                                        "🔐 pairingIdentityExchange resolved by persisted policy on authenticated protocol-identity channel: declared=\(payloadDiagnosticLabel, privacy: .public) decision=\(persistedDecision.rawValue, privacy: .public)"
		                                    )
		                                } else {
		                                    decision = .allowOnce
		                                    logger.info(
		                                        "🔐 pairingIdentityExchange accepted on authenticated protocol-identity channel: declared=\(payloadDiagnosticLabel, privacy: .public)"
		                                    )
		                                }
		                                guard decision != PairingTrustApprovalService.Decision.reject else {
		                                    _ = await PairingIdentityExchangeCommitCoordinator
		                                        .rollback(pairingReservation)
		                                    logger.info("🛑 Pairing/trust request rejected (no KEM reply): deviceId=\(payloadDiagnosticLabel, privacy: .public)")
		                                    break
		                                }

		                                let commitReceipt: PairingIdentityExchangeCommitCoordinator.CommitReceipt
		                                do {
		                                    let result = try await PairingIdentityExchangeCommitCoordinator
		                                        .commitAuthorityAndKEM(
		                                            reservation: pairingReservation,
		                                            payload: payload,
		                                            authority: pairingAuthorityLease,
		                                            displayName: displayName,
		                                            platform: payload.platform,
		                                            osVersion: payload.osVersion,
		                                            isCurrent: transportIsCurrent
		                                        )
		                                    guard case .committed(let receipt) = result else { return }
		                                    commitReceipt = receipt
		                                } catch {
		                                    logger.error(
		                                        "⛔️ pairing authority/KEM commit failed closed: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
		                                    )
		                                    connection.cancel()
			                                    return
			                                }
			                                let shouldReturnFromPairingHandler = try await
			                                    PairingIdentityExchangeCommitCoordinator.withCommittedReceipt(
			                                        commitReceipt
			                                    ) {
			                                recordRemoteControlSecurityIdentity(
		                                    from: payload,
		                                    validatedAuthority: validatedAuthority
		                                )
		                                logger.info(
		                                    "🔑 已提交对端 authority-bound KEM：declared=\(payloadDiagnosticLabel, privacy: .public) peer=\(peerDiagnosticLabel, privacy: .public) keys=\(payload.kemPublicKeys.count, privacy: .public)"
		                                )
			                                guard await PairingIdentityExchangeCommitCoordinator.isCurrent(
			                                    commitReceipt, transportIsCurrent: transportIsCurrent
			                                ) else { return true }
                                        let acceptsAudio = try audioCarrier.acceptCommittedPairing(
                                            deviceID: validatedAuthority.declaredDeviceId,
                                            capabilities: Set(payload.capabilities ?? []), keys: keys,
                                            authority: pairingAuthorityLease
                                        )
                                        if acceptsAudio {
                                            await MainActor.run { self.deliverIncomingAudioChannel(audioCarrier) }
                                        }
			                                acceptedClassicCapabilities = try ClassicTransferPeerCapabilities(
			                                    acceptedCapabilities: payload.capabilities,
			                                    sessionID: keys.sessionId, transcriptHash: keys.transcriptHash
			                                )
			                                guard await publishInboundClassicTransferSession(keys: keys) else {
			                                    return true
		                                }
		                                guard await PairingIdentityExchangeCommitCoordinator.isCurrent(
		                                    commitReceipt,
		                                    transportIsCurrent: transportIsCurrent
			                                ) else {
			                                    return true
		                                }
	                                if await publishInboundPresence(keys: keys) {
	                                    logger.info(
	                                        "📡 refreshed inbound file-transfer route from pairing identity: peer=\(payloadDiagnosticLabel, privacy: .public) fileTransferPort=\(payload.fileTransferPort.map(String.init) ?? "-", privacy: .public)"
	                                    )
	                                }

                                guard let localIdentity = await makeLocalPairingIdentityExchangeMessage(reason: "bootstrap reply") else {
                                    return false
                                }
                                let now = Date()
                                let requestKey = Self.pairingIdentityExchangeRequestKey(payload)
                                if Self.shouldSendPairingIdentityExchangeReply(
                                    lastReply: lastPairingIdentityExchangeReply,
                                    requestKey: requestKey,
                                    now: now
                                ) {
                                    try await publishCurrentPairingIdentity(localIdentity.message, keys: keys)
                                    guard await PairingIdentityExchangeCommitCoordinator.isCurrent(
                                        commitReceipt,
                                        transportIsCurrent: transportIsCurrent
			                                    ) else {
			                                        return true
                                    }
                                    lastPairingIdentityExchangeReply = PairingIdentityExchangeReplyThrottleState(
                                        requestKey: requestKey,
                                        repliedAt: now
                                    )
                                    logger.info("🔑 已回传本机 KEM 公钥：count=\(localIdentity.kemKeyCount, privacy: .public) decision=\(decision.rawValue, privacy: .public)")
                                } else {
                                    logger.debug("ℹ️ pairingIdentityExchange reply rate-limited during bootstrap")
                                }
                                return false
                            }
                            if shouldReturnFromPairingHandler {
                                return
                            }
                            case .ping(let payload):
                                // An authenticated keepalive proves liveness of this exact owner;
                                // it must not let an active file authority expire after 120 seconds.
                                if let activeLease = classicTransferSessionLease,
                                   !(await ClassicTransferSessionRegistry.shared.refreshIfOwned(activeLease)) {
                                    logger.warning("⛔️ inbound control keepalive rejected: file-session owner expired or replaced")
                                    connection.cancel()
                                    return
                                }
                                let reply = AppMessage.pong(.init(id: payload.id))
                                let outPlain = try JSONEncoder().encode(reply)
                                let outCipher = try encryptAppPayload(outPlain, with: keys)
                                let outPadded = try TrafficPadding.wrapForP2PControlFrame(
                                    outCipher,
                                    label: "tx"
                                )
                                try await sendFramed(outPadded)

                            case .peerDisconnecting(let payload):
                                let disconnectDisplayName = resolvedDisplayName(
                                    raw: payload.deviceName,
                                    model: nil,
                                    platform: nil,
                                    fallbackPeerId: peer.deviceId
                                )
                                let disconnectPeerId =
                                    trimmedIdentifier(declaredDeviceIdForVerification)
                                    ?? peerIdForPresence
                                if let activePresenceLease = presenceLease {
                                    _ = await MainActor.run {
                                        ConnectionPresenceService.shared.disconnectIfOwned(
                                            activePresenceLease
                                        )
                                    }
                                    presenceLease = nil
                                }
                                await MainActor.run {
                                    #if os(macOS)
                                    // `UnifiedOnlineDeviceManager` 是 macOS 侧在线设备聚合器（UI 展示用），不参与 P2P 协议决策。
                                    UnifiedOnlineDeviceManager.shared.markDeviceAsDisconnected(
                                        peerId: disconnectPeerId,
                                        displayName: disconnectDisplayName
                                    )
                                    #endif
                                    if didMarkEstablished {
                                        self.activeInboundSessions = max(0, self.activeInboundSessions - 1)
                                        didMarkEstablished = false
                                    }
                                    if self.activeInboundSessions == 0, self.connections.isEmpty {
                                        self.connectionStatus = .disconnected
                                    }
                                }
                                connection.cancel()
                                return

                            case .heartbeat(let payload):
                                guard await refreshInboundRouteFromHeartbeat(payload, keys: keys) else {
                                    return
                                }

                            case .authenticatedRouteBinding:
                                break

                            case .textMessage(let payload):
                                guard let authenticatedRemoteAuthority else {
                                    throw P2PConnectionError.authenticatedBindingUnavailable
                                }
                                let fingerprint = try DeviceTextMessagePolicy
                                    .normalizedConversationFingerprint(
                                        authenticatedRemoteAuthority.protocolPublicKeyFingerprint
                                    )
                                try await DeviceMessagingService.shared.handleIncoming(
                                    payload,
                                    fingerprint: fingerprint
                                )
                                if let deliveryAttemptID = payload.deliveryAttemptID {
                                    let receipt = AppMessage.textMessageReceipt(.init(
                                        messageID: payload.id,
                                        deliveryAttemptID: deliveryAttemptID
                                    ))
                                    let outPlain = try JSONEncoder().encode(receipt)
                                    let outCipher = try encryptAppPayload(outPlain, with: keys)
                                    let outPadded = try TrafficPadding.wrapForP2PControlFrame(
                                        outCipher,
                                        label: "tx"
                                    )
                                    try await sendFramed(outPadded)
                                }

                            case .textMessageReceipt(let payload):
                                guard let authenticatedRemoteAuthority else {
                                    throw P2PConnectionError.authenticatedBindingUnavailable
                                }
                                let fingerprint = try DeviceTextMessagePolicy
                                    .normalizedConversationFingerprint(
                                        authenticatedRemoteAuthority.protocolPublicKeyFingerprint
                                    )
                                try await DeviceMessagingService.shared.handleAuthenticatedReceipt(
                                    payload,
                                    fingerprint: fingerprint
                                )

                            case .pong, .clipboard:
                                break
                        }
                    } catch {
                        // Once a session exists, authenticated application data
                        // is attempted before any byte-shape handshake heuristic.
                        // AES-GCM ciphertext can otherwise collide with the
                        // heuristic and silently skip pairing/heartbeat frames.
                        // Only an actually decodable MessageA may fall through
                        // to the explicit rekey state machine.
                        guard (try? HandshakeMessageA.decode(from: frame)) != nil else {
                            logger.error("❌ 已认证 P2P 通道业务帧验证失败，终止会话：\(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
                            RemoteControlSmokeStatusWriter.append(
                                "authenticated-channel-failed reason=invalid_app_frame"
                            )
                            connection.cancel()
                            return
                        }
                    }
                    if handledAuthenticatedAppFrame {
                        continue
                    }
                }

                // 延迟初始化：必须先看到 MessageA 才知道对端 offeredSuites 分组，
                // 从而选择本机可用的 (sigAAlgorithm / provider / offeredSuites) 组合。
                if driver == nil {
                    if (try? HandshakeMessageA.decode(from: frame)) != nil {
                        let isInitialInboundHandshake = localSOAPeerId == nil
                            && previousSessionKeysBeforeRekey == nil
                        if isInitialInboundHandshake {
                            let processingLease = await MainActor.run {
                                self.beginProcessingProvisionalInboundConnection(
                                    connection,
                                    stage: .initialHandshake
                                )
                            }
                            guard let processingLease else {
                                connection.cancel()
                                return
                            }
                            initialHandshakeProcessingLease = processingLease
                        }

                        let preparedHandshakeFrame: PreparedInboundHandshakeFrame
                        do {
                            guard let prepared = try await Self.prepareInboundHandshakeFrame(
                                frame,
                                cachedLocalSOAPeerId: localSOAPeerId,
                                loadLocalSOAPeerId: {
                                    let snapshot = try await Self.localSOAIdentitySnapshot()
                                    localProtocolDeviceId = snapshot.deviceID
                                    return snapshot.peerID
                                }
                            ) else {
                                connection.cancel()
                                return
                            }
                            preparedHandshakeFrame = prepared
                            localSOAPeerId = prepared.localSOAPeerId
                            try Task.checkCancellation()
                        } catch {
                            logger.error(
                                "❌ inbound control channel local identity unavailable: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                            )
                            connection.cancel()
                            return
                        }
                        let messageA = preparedHandshakeFrame.messageA
                        await failProductConnectivityAttempt(.superseded)
                        let connectivityAttemptReference = messageA.soaExtension.flatMap {
                            ProductConnectivityAttemptReference.make(from: $0.attemptId)
                        }
                        let activeLocalSOAPeerId = preparedHandshakeFrame.localSOAPeerId
                        let soaBinding = InboundHandshakeAdapter.bindSOAState(
                            from: messageA,
                            localPeerId: activeLocalSOAPeerId
                        )
                        expectedRemoteSOAPeerId = soaBinding.expectedRemotePeerId
                        inboundPairKey = soaBinding.pairKey
                        if soaBinding.usedAuthenticatedInitiator {
                            logger.info("🧩 inboundSOA: binding to MessageA initiatorPeerId (endpointId=\(peerDiagnosticLabel, privacy: .public))")
                        }
                        let inboundProtocolIdentity: InboundProtocolIdentitySelection
                        do {
                            inboundProtocolIdentity = try await InboundProtocolIdentitySelectionPolicy.resolve(
                                messageA: messageA,
                                candidateDeviceIds: [peer.deviceId]
                            )
                            try Task.checkCancellation()
                        } catch {
                            logger.error(
                                "❌ 入站协议身份选择失败: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public). peer=\(peerDiagnosticLabel, privacy: .public)"
                            )
                            return
                        }
                        // Shared inbound admission (InboundHandshakeTrustPolicy):
                        // a uniquely pinned presented identity gets its pin
                        // enforced for this handshake; everything else keeps the
                        // existing deferred pairing-confirmation admission.
                        let inboundTrustDisposition = await InboundHandshakeTrustResolution
                            .disposition(for: messageA)
                        let inboundTrustProvider: (any HandshakeTrustProvider)?
                        switch InboundHandshakeTrustPolicy.action(for: inboundTrustDisposition) {
                        case .admitPinned(let stablePeerId):
                            inboundTrustProvider = PinnedStablePeerHandshakeTrustProvider(
                                stablePeerId: stablePeerId
                            )
                            logger.info(
                                "🔐 inbound admission: pinned peer resolved from presented protocol identity (endpointId=\(peerDiagnosticLabel, privacy: .public))"
                            )
                        case .admitDeferringPairingConfirmation:
                            inboundTrustProvider = nil
                            if case .ambiguousPinnedIdentity(let stablePeerIds) = inboundTrustDisposition {
                                logger.warning(
                                    "⚠️ inbound admission: presented protocol identity matches \(stablePeerIds.count, privacy: .public) pinned records; deferring to pairing confirmation (endpointId=\(peerDiagnosticLabel, privacy: .public))"
                                )
                            }
                        }
                        try Task.checkCancellation()
                        let compatibilityModeEnabled = UserDefaults.standard.bool(forKey: "Settings.EnableCompatibilityMode")
                        let policy = HandshakePolicy.recommendedDefault(compatibilityModeEnabled: compatibilityModeEnabled)
                        let capability = CryptoProviderFactory.detectCapability()
                        let localPQCAvailable = capability.hasApplePQC || capability.hasLiboqs
                        if let rejection = StrictPQCAdmissionGate.inboundRejection(
                            policy: policy,
                            peerSupportedSuites: messageA.supportedSuites,
                            localPQCSuitesAvailable: localPQCAvailable
                        ), rejection == .peerOfferedClassicOnly {
                            let configuredProvider = CryptoProviderFactory.make(policy: .requirePQC)
                            let localOfferedSuites = CryptoProviderFactory
                                .handshakeOfferedPQCSuites(using: configuredProvider)
                            if let localProfile = ProductConnectivityProfileClassifier
                                .configuredProfile(
                                    requirePQC: true,
                                    selectedSuiteWireID: configuredProvider.activeSuite.wireId
                                ) {
                                _ = await ProductReleaseEvidenceRecorder.shared
                                    .recordStrictPQCClassicOfferRejection(
                                    peerMessageA: messageA,
                                    localProfile: localProfile,
                                    offeredSuites: localOfferedSuites
                                )
                            }
                            logger.error(
                                "❌ \(rejection.diagnosticMessage, privacy: .public). peer=\(peerDiagnosticLabel, privacy: .public)"
                            )
                            return
                        }

                        // Pick provider first, then derive sigA/offeredSuites from what we can actually support.
                        var selection: CryptoProviderFactory.SelectionPolicy = .classicOnly
                        var cryptoProvider: any CryptoProvider = CryptoProviderFactory.make(policy: .classicOnly)
                        var sigAAlgorithm: ProtocolSigningAlgorithm = .ed25519
                        var offeredSuites: [CryptoSuite] = cryptoProvider.supportedSuites.filter { !$0.isPQCGroup }
                        let effectivePolicy = policy

                        if inboundProtocolIdentity.algorithm != .ed25519 {
                            selection = policy.requirePQC ? .requirePQC : .preferPQC
                            let inventory = try CryptoProviderFactory.captureLANInventory(
                                identityAlgorithm: inboundProtocolIdentity.algorithm, policy: PQCModePolicyStore.standard.snapshot())
                            let plan = try inventory.selecting(messageA.supportedSuites.map(\.wireId))
                            cryptoProvider = plan.provider
                            let localPQCSuites = CryptoProviderFactory.handshakeOfferedPQCSuites(using: cryptoProvider)
                            if let rejection = StrictPQCAdmissionGate.inboundRejection(
                                policy: policy,
                                peerSupportedSuites: messageA.supportedSuites,
                                localPQCSuitesAvailable: !localPQCSuites.isEmpty
                            ) {
                                logger.error(
                                    "❌ \(rejection.diagnosticMessage, privacy: .public). peer=\(peerDiagnosticLabel, privacy: .public)"
                                )
                                return
                            }

                            let compatibleSuites = InboundProtocolIdentitySelectionPolicy
                                .compatibleResponderPQCSuites(
                                    localPQCSuites,
                                    algorithm: inboundProtocolIdentity.algorithm
                                )
                            guard !compatibleSuites.isEmpty else {
                                logger.error(
                                    "❌ \(InboundProtocolIdentitySelectionError.noCompatibleResponderSuite(inboundProtocolIdentity.algorithm).localizedDescription, privacy: .public). peer=\(peerDiagnosticLabel, privacy: .public)"
                                )
                                return
                            }
                            sigAAlgorithm = inboundProtocolIdentity.algorithm
                            offeredSuites = compatibleSuites
                        } else {
                            // Peer is classic-only.
                            selection = .classicOnly
                            cryptoProvider = CryptoProviderFactory.make(policy: selection)
                            sigAAlgorithm = .ed25519
                            offeredSuites = cryptoProvider.supportedSuites.filter { !$0.isPQCGroup }
                        }

                        let identityProvider = DeviceIdentityHandshakeProvider(
                            sigAAlgorithm: sigAAlgorithm,
                            protocolSigningKeyProtection: inboundProtocolIdentity.protection,
                            includeSecureEnclavePoP: policy.requireSecureEnclavePoP
                        )

                        do {
                            let cryptoPolicy = HandshakeCryptoPolicyResolver.policy(for: offeredSuites)
                            let newDriver = try HandshakeDriver(
                                transport: transport,
                                cryptoProvider: cryptoProvider,
                                protocolSignatureProvider: ProtocolSignatureProviderSelector.select(for: sigAAlgorithm),
                                identityProvider: identityProvider,
                                sigAAlgorithm: sigAAlgorithm,
                                offeredSuites: offeredSuites,
                                policy: effectivePolicy,
                                cryptoPolicy: cryptoPolicy,
                                trustProvider: inboundTrustProvider,
                                localSOAPeerId: activeLocalSOAPeerId,
                                localProtocolDeviceId: localProtocolDeviceId,
                                expectedRemoteSOAPeerId: expectedRemoteSOAPeerId,
                                authenticatedIncomingEstablishedPolicy: effectivePolicy.requirePQC
                                    ? .replaceAuthenticated
                                    : .rejectDuplicate
                            )
                            let attemptSnapshot = await newDriver
                                .productConnectivityAttemptSnapshot()
                            if let connectivityAttemptReference,
                               let localProfile = ProductConnectivityProfileClassifier
                                .configuredProfile(
                                    requirePQC: attemptSnapshot.requirePQC,
                                    selectedSuiteWireID: attemptSnapshot.localActiveSuite.wireId
                                ) {
                                productConnectivityAttemptOwner = await MainActor.run {
                                    ProductReleaseEvidenceRecorder.shared.beginConnectivityAttempt(
                                        attemptReference: connectivityAttemptReference,
                                        role: .responder,
                                        localProfile: localProfile,
                                        offeredSuites: attemptSnapshot.localOfferedSuites,
                                        requirePQC: attemptSnapshot.requirePQC,
                                        allowClassicFallback: attemptSnapshot.allowClassicFallback
                                    )
                                }
                            }
                            driver = newDriver
                            logger.info("🤝 入站 HandshakeDriver 初始化完成: sigA=\(sigAAlgorithm.rawValue, privacy: .public) provider=\(String(describing: type(of: cryptoProvider)), privacy: .public)")
                        } catch {
                            await failProductConnectivityAttempt(.handshakeFailed)
                            logger.error("❌ 入站 HandshakeDriver 初始化失败: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
                            return
                        }
                    } else {
                        logger.debug("ℹ️ 入站首帧不是 MessageA（忽略，等待下一帧） size=\(frame.count, privacy: .public)")
                        continue
                    }
                }

                guard let activeDriver = driver else { continue }
                if let processingLease = initialHandshakeProcessingLease {
                    try Task.checkCancellation()
                    guard await MainActor.run(body: {
                        self.isCurrentProvisionalInboundProcessingLease(
                            processingLease,
                            for: connection
                        )
                    }) else {
                        connection.cancel()
                        return
                    }
                }
                await activeDriver.handleMessage(frame, from: peer)
                let st = await activeDriver.getCurrentState()
                if let processingLease = initialHandshakeProcessingLease {
                    try Task.checkCancellation()
                    guard await MainActor.run(body: {
                        self.isCurrentProvisionalInboundProcessingLease(
                            processingLease,
                            for: connection
                        )
                    }) else {
                        connection.cancel()
                        return
                    }
                }
                logger.debug("🤝 HandshakeDriver state: \(st.diagnosticSummary, privacy: .public)")

                if case .failed(let reason) = st {
                    await failProductConnectivityAttempt(.handshakeFailed)
                    if let previousKeys = previousSessionKeysBeforeRekey {
                        if let previousLease = previousEstablishedArbiterLeaseBeforeRekey {
                            guard await PeerSessionArbiter.shared.restoreEstablishedIfVacant(
                                previousLease
                            ) else {
                                logger.error(
                                    "⛔️ inbound rekey failed and exact SOA lease could not be restored; closing session peer=\(peerDiagnosticLabel, privacy: .public)"
                                )
                                connection.cancel()
                                return
                            }
                            establishedArbiterLease = previousLease
                            previousEstablishedArbiterLeaseBeforeRekey = nil
                        }
                        previousSessionKeysBeforeRekey = nil
                        sessionKeys = previousKeys
                        let restoredAuthority = previousAuthenticatedRemoteAuthorityBeforeRekey
                        authenticatedRemoteAuthority = restoredAuthority
                        authenticatedPeerBinding = previousPeerBindingBeforeRekey
                        authenticatedLocalBinding = previousLocalBindingBeforeRekey
                        guard let restoredBinding = authenticatedPeerBinding,
                              let restoredHistory = previousAudioHistoryBeforeRekey,
                              audioCarrier.publishFinished(keys: previousKeys, peerBinding: restoredBinding,
                                localBinding: authenticatedLocalBinding, restoring: restoredHistory) else {
                            connection.cancel(); return
                        }
                        previousPeerBindingBeforeRekey = nil; previousLocalBindingBeforeRekey = nil
                        previousAudioHistoryBeforeRekey = nil
                        pairingOperationState.withLock {
                            $0.sessionKeys = previousKeys
                            $0.authority = restoredAuthority
                            $0.isRekeying = false
                        }
                        previousAuthenticatedRemoteAuthorityBeforeRekey = nil
                        let restoredPeerId = peerIdForPresence
                        Task { @MainActor in
                            ConnectionPresenceService.shared.clearRekeying(peerId: restoredPeerId)
                            self.connectionStatus = .connected
                        }
                        logger.warning(
                            "⚠️ 入站 rekey 失败，已恢复旧会话: peer=\(peerDiagnosticLabel, privacy: .public) reason=\(reason.diagnosticReasonCode, privacy: .public) suite=\(previousKeys.negotiatedSuite.rawValue, privacy: .public)"
                        )
                        driver = nil
                        continue
                    }

                    logger.warning(
                        "⚠️ 入站握手失败，等待同连接重试: peer=\(peerDiagnosticLabel, privacy: .public) reason=\(reason.diagnosticReasonCode, privacy: .public)"
                    )
                    authenticatedRemoteAuthority = nil
                    authenticatedPeerBinding = nil; authenticatedLocalBinding = nil
                    audioCarrier.invalidate()
                    pairingOperationState.withLock {
                        $0.authority = nil
                        $0.isRekeying = false
                    }
                    driver = nil
                    continue
                }

                switch st {
                case .waitingFinished(_, let keys, _):
                    if let declaredDeviceIdForVerification {
                        await MainActor.run {
                            PairingTrustApprovalService.shared.updateVerificationCode(
                                declaredDeviceId: declaredDeviceIdForVerification,
                                sessionKeys: keys
                            )
                        }
                    }
                case .established(let keys):
                    guard let resolvedPeerBinding = await activeDriver.getAuthenticatedHandshakePeerBinding() else {
                        logger.error(
                            "⛔️ inbound established without authenticated protocol authority; closing session peer=\(peerDiagnosticLabel, privacy: .public)"
                        )
                        connection.cancel()
                        return
                    }
                    let resolvedRemoteAuthority = resolvedPeerBinding.authority
                    let resolvedLocalBinding = await activeDriver.getAuthenticatedLocalIdentityBinding(matching: keys)
                    try Task.checkCancellation()
                    authenticatedRemoteAuthority = resolvedRemoteAuthority
                    // Bind invalidation ownership as soon as Finished exports
                    // the exact authority. Revocation must not wait for a
                    // later pairing-identity or heartbeat application frame.
                    await refreshInboundControlSessionAliases()
                    let newArbiterLease = await activeDriver.getEstablishedArbiterLease()
                    if let inboundPairKey {
                        guard let newArbiterLease,
                              newArbiterLease.pairKey == inboundPairKey,
                              newArbiterLease.sessionId == keys.sessionId else {
                            logger.error(
                                "⛔️ inbound established without matching SOA lease; closing session peer=\(peerDiagnosticLabel, privacy: .public)"
                            )
                            connection.cancel()
                            return
                        }
                    }
                    let modePolicy = try await activeDriver.frozenPQCModePolicy()
                    try PQCModePolicyStore.standard.withCurrent(modePolicy) {
                        guard audioCarrier.publishFinished(keys: keys, peerBinding: resolvedPeerBinding,
                            localBinding: resolvedLocalBinding) else { throw P2PAudioTransportError.staleOwner }
                        authenticatedPeerBinding = resolvedPeerBinding
                        authenticatedLocalBinding = resolvedLocalBinding
                        establishedArbiterLease = newArbiterLease
                        previousEstablishedArbiterLeaseBeforeRekey = nil
                        sessionKeys = keys
                        pairingOperationState.withLock {
                            $0.sessionKeys = keys
                            $0.authority = resolvedRemoteAuthority
                            $0.isRekeying = false
                        }
                    }
                    await refreshInboundControlSessionAliases()
                    previousSessionKeysBeforeRekey = nil
                    previousAuthenticatedRemoteAuthorityBeforeRekey = nil
                    previousPeerBindingBeforeRekey = nil; previousLocalBindingBeforeRekey = nil
                    previousAudioHistoryBeforeRekey = nil
                    if let processingLease = initialHandshakeProcessingLease {
                        try Task.checkCancellation()
                        guard await MainActor.run(body: {
                            self.finishProvisionalInboundConnection(
                                connection,
                                ifOwnedBy: processingLease
                            )
                        }) else {
                            connection.cancel()
                            return
                        }
                        initialHandshakeProcessingLease = nil
                    }
                    do {
                        try await sendInboundPostAuthPairingIdentityExchange(keys: keys)
                    } catch {
                        logger.error(
                            "❌ inbound post-auth pairingIdentityExchange fail-fast: peer=\(peerDiagnosticLabel, privacy: .public) stage=pairing_identity_exchange reason=\(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)"
                        )
                        connection.cancel()
                        return
                    }
                    if let declaredDeviceIdForVerification {
                        await MainActor.run {
                            PairingTrustApprovalService.shared.updateVerificationCode(
                                declaredDeviceId: declaredDeviceIdForVerification,
                                sessionKeys: keys
                            )
                        }
                    }
                    guard await publishInboundClassicTransferSession(keys: keys) else {
                        return
                    }
                    let published = await publishInboundPresence(keys: keys)
                    if !published {
                        logger.warning(
                            "⚠️ inbound established before route metadata was complete; keeping control session alive while waiting for pairing identity or heartbeat metadata peer=\(peerDiagnosticLabel, privacy: .public)"
                        )
                    }

                    if !didMarkEstablished {
                        didMarkEstablished = true
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.activeInboundSessions += 1
                            self.connectionStatus = .connected
                        }
                    } else {
                        await MainActor.run { [weak self] in
                            self?.connectionStatus = .connected
                        }
                    }
                default:
                    break
                }
            }
        } catch {
            if let framedError = error as? FramedReaderError, framedError == .peerClosed {
                logger.debug("ℹ️ 入站控制通道结束（peer closed）")
            } else {
                logger.debug("ℹ️ 入站控制通道结束: \(SkyBridgeDiagnosticRedaction.errorSummary(error), privacy: .public)")
            }
        }
        }

        await runSession()
        audioCarrier.finish()
        classicTransferLifetime.invalidate()
        await failProductConnectivityAttempt(
            Task.isCancelled ? .cancelled : .transportClosed
        )
        // Every exit from `runSession` is terminal for this exact accepted
        // socket. Cancel before releasing the registries so a policy rejection
        // cannot leave an unowned ready descriptor after provisional timeout
        // protection has been removed.
        connection.cancel()
        if let driver {
            if let finishedLease = await driver.getEstablishedArbiterLease(), finishedLease != establishedArbiterLease {
                _ = await PeerSessionArbiter.shared.clearEstablished(finishedLease)
            }
            if !didMarkEstablished {
                await driver.cancel()
            } else {
                switch await driver.getCurrentState() {
                case .idle, .established, .failed:
                    break
                default:
                    await driver.cancel()
                }
            }
        }
        if let classicTransferSessionLease {
            _ = await ClassicTransferSessionRegistry.shared.remove(
                ifOwned: classicTransferSessionLease
            )
        }
        if let establishedArbiterLease {
            _ = await PeerSessionArbiter.shared.clearEstablished(establishedArbiterLease)
        }
        if let presenceLease {
            _ = await MainActor.run {
                ConnectionPresenceService.shared.disconnectIfOwned(presenceLease)
            }
        }
        await MainActor.run { [weak self] in
            guard let self else { return }
            self.finishProvisionalInboundConnection(connection)
            self.removeInboundControlSession(id: inboundControlSessionId)
            if didMarkEstablished {
                self.activeInboundSessions = max(0, self.activeInboundSessions - 1)
                if self.activeInboundSessions == 0, self.connections.isEmpty {
                    self.connectionStatus = .disconnected
                }
            }
        }
    }

    nonisolated private static func stableEndpointLabel(for endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .service(let name, _, let domain, _):
            let resolvedDomain = domain.isEmpty ? "local." : domain.lowercased()
            return "bonjour:\(name)@\(resolvedDomain)"
        case .hostPort(let host, _):
            return "peer:\(normalizePeerHostToken(String(describing: host)))"
        default:
            return "peer:\(normalizePeerHostToken(endpoint.debugDescription))"
        }
    }


    private static func localProtocolIdentityPublicKeysForPairing() async throws -> [AppMessage.ProtocolIdentityPublicKeyInfo] {
        try await LocalProtocolIdentityAdvertisement.load()
    }

    nonisolated private static func endpointHostOrIP(for endpoint: NWEndpoint) -> String? {
        switch endpoint {
        case .hostPort(let host, _):
            return normalizePeerHostToken(String(describing: host))
        default:
            return nil
        }
    }

    nonisolated private static func normalizedClassicTransferSessionAliases(
        _ candidates: [String?]
    ) -> [String] {
        var normalized: [String] = []
        var seen = Set<String>()

        for raw in candidates {
            guard let raw else { continue }
            for candidate in PeerTrustLookup.lookupCandidates(for: raw) {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let lowered = trimmed.lowercased()
                guard seen.insert(lowered).inserted else { continue }
                normalized.append(trimmed)
            }
        }

        return normalized
    }

    nonisolated private static func normalizePeerHostToken(_ raw: String) -> String {
        P2PPeerHostTokenNormalizer.normalize(raw)
    }

    private func localInterfaceCacheSnapshot(forceRefresh: Bool = false) -> LocalInterfaceCacheEntry {
        if !forceRefresh,
           let cached = localInterfaceCacheEntry,
           Date().timeIntervalSince(cached.updatedAt) < localInterfaceCacheTTL {
            return cached
        }

        var addresses: Set<String> = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            defer { freeifaddrs(ifaddr) }
            var ptr = ifaddr
            while ptr != nil {
                defer { ptr = ptr?.pointee.ifa_next }
                guard let interface = ptr?.pointee, let sa = interface.ifa_addr else { continue }
                let family = sa.pointee.sa_family
                guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }

                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, socklen_t(0), NI_NUMERICHOST) == 0 else {
                    continue
                }

                let data = Data(bytes: buf, count: buf.count)
                let trimmed = data.prefix { $0 != 0 }
                let ip = String(decoding: trimmed, as: UTF8.self)
                if let normalized = P2PDiscoveryBonjourPolicy.normalizeIPAddressForMatching(ip) {
                    addresses.insert(normalized)
                }
            }
        }

        let snapshot = LocalInterfaceCacheEntry(
            addresses: addresses,
            updatedAt: Date()
        )
        localInterfaceCacheEntry = snapshot
        return snapshot
    }

 /// 判断给定 IPv4 地址是否属于本机，避免自连接导致路径冲突
    private func isLocalIPAddress(_ address: String) -> Bool {
        P2PDiscoveryBonjourPolicy.localNetworkAddressEvidence(
            address,
            localInterfaceAddresses: localInterfaceCacheSnapshot().addresses
        ) != nil
    }

    private func readyConnectionLocalTargetEvidence(
        _ connection: NWConnection,
        targetHasStrongAuthority: Bool
    ) -> P2PDiscoveryBonjourPolicy.LocalTargetEvidence? {
        guard let path = connection.currentPath else { return nil }
        let address: String?
        if case .hostPort(let host, _) = path.remoteEndpoint {
            address = String(describing: host)
        } else {
            address = nil
        }
        return P2PDiscoveryBonjourPolicy.resolvedLocalRouteEvidence(
            address: address,
            usesLoopbackPath: path.usesInterfaceType(.loopback),
            targetHasStrongAuthority: targetHasStrongAuthority,
            localInterfaceAddresses: localInterfaceCacheSnapshot(forceRefresh: true).addresses
        )
    }

    nonisolated static func smokeConnectionPathClassification(
        interfaceTypes: [String],
        interfaceNames: [String],
        pathDescription: String
    ) -> SmokeConnectionPathClassification {
        let normalizedTypes = Set(interfaceTypes.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let normalizedNames = interfaceNames.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let description = pathDescription.lowercased()
        let hasWiFi = normalizedTypes.contains("wifi")
        let hasWiredEthernet = normalizedTypes.contains("wiredethernet")
        let hasAWDL = normalizedNames.contains { name in
            name.hasPrefix("awdl") || name.hasPrefix("llw")
        }
        let hasGenericAttachedInterface = normalizedNames.contains { name in
            guard name.hasPrefix("en") else { return false }
            let suffix = name.dropFirst(2)
            return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
        } && !hasWiFi
        let attached = hasWiredEthernet || hasGenericAttachedInterface
        let routeClass: String
        if attached {
            routeClass = "attached"
        } else if hasAWDL {
            routeClass = "awdl"
        } else if hasWiFi {
            routeClass = "wifi"
        } else {
            routeClass = "other"
        }
        let linkLocal = description.contains("169.254.")
            || (description.contains("fe80:") && routeClass != "awdl")
        return SmokeConnectionPathClassification(
            routeClass: routeClass,
            attached: attached,
            linkLocal: linkLocal
        )
    }

    private nonisolated static func smokeInterfaceTypeToken(
        _ type: NWInterface.InterfaceType
    ) -> String {
        switch type {
        case .wifi:
            return "wifi"
        case .wiredEthernet:
            return "wiredEthernet"
        case .cellular:
            return "cellular"
        case .loopback:
            return "loopback"
        case .other:
            return "other"
        @unknown default:
            return "unknown"
        }
    }

    private nonisolated static func appendSmokeConnectionPathEvidence(
        connection: NWConnection,
        deviceId: String,
        endpoint: NWEndpoint,
        dialReference: String
    ) {
        guard let path = connection.currentPath else {
            RemoteControlSmokeStatusWriter.append(
                "p2p-connection-ready-path dialRef=\(dialReference) deviceId=\(DiagnosticFieldSanitizer.fieldValue(deviceId)) endpointClass=\(smokeEndpointClass(endpoint)) pathStatus=missing usedInterfaceTypes=missing usedInterfaceNames=missing routeClass=other attached=0 linkLocal=0"
            )
            return
        }
        let knownTypes: [NWInterface.InterfaceType] = [
            .wifi,
            .wiredEthernet,
            .cellular,
            .loopback,
            .other,
        ]
        let usedTypes = knownTypes.filter { path.usesInterfaceType($0) }
        let usedTypeTokens = usedTypes.map(smokeInterfaceTypeToken)
        let usedTypeSet = Set(usedTypes)
        let usedInterfaceNames = path.availableInterfaces
            .filter { usedTypeSet.contains($0.type) }
            .map(\.name)
            .sorted()
        let classification = smokeConnectionPathClassification(
            interfaceTypes: usedTypeTokens,
            interfaceNames: usedInterfaceNames,
            pathDescription: String(describing: path)
        )
        RemoteControlSmokeStatusWriter.append(
            "p2p-connection-ready-path dialRef=\(dialReference) deviceId=\(DiagnosticFieldSanitizer.fieldValue(deviceId)) endpointClass=\(smokeEndpointClass(endpoint)) pathStatus=\(path.status == .satisfied ? "satisfied" : "unsatisfied") usedInterfaceTypes=\(DiagnosticFieldSanitizer.fieldValue(usedTypeTokens.joined(separator: ","))) usedInterfaceNames=\(DiagnosticFieldSanitizer.fieldValue(usedInterfaceNames.joined(separator: ","))) routeClass=\(classification.routeClass) attached=\(classification.attached ? 1 : 0) linkLocal=\(classification.linkLocal ? 1 : 0)"
        )
    }

    /// 等待连接建立（负责设置 stateUpdateHandler + 启动连接）
    private func waitForConnection(
        _ connection: NWConnection,
        deviceId: String,
        endpoint: NWEndpoint,
        dialReference: String,
        timeoutSeconds: TimeInterval = 10
    ) async throws {
        let cancellationHandle = ConnectionWaitCancellationHandle()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let context = WaitForConnectionContext(continuation: continuation)
                cancellationHandle.install(context, connection: connection)

                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let connection else {
                        context.complete(.failure(P2PDiscoveryError.connectionCancelled))
                        return
                    }
                    Task { @MainActor [weak self, weak connection] in
                        guard let self, let connection else { return }
                        self.handleConnectionStateUpdate(
                            state,
                            for: deviceId,
                            connection: connection
                        )
                    }

                    switch state {
                    case .ready:
                        Self.appendSmokeConnectionPathEvidence(
                            connection: connection,
                            deviceId: deviceId,
                            endpoint: endpoint,
                            dialReference: dialReference
                        )
                        context.complete(.success(())) {
                            connection.stateUpdateHandler = { [weak self, weak connection] terminalState in
                                guard let connection else { return }
                                Task { @MainActor [weak self, weak connection] in
                                    guard let self, let connection else { return }
                                    self.handleConnectionStateUpdate(
                                        terminalState,
                                        for: deviceId,
                                        connection: connection
                                    )
                                }
                            }
                        }
                    case .waiting(let error):
                        let path = connection.currentPath
                        if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                            error: error,
                            path: path
                        ) {
                            context.complete(.failure(P2PDiscoveryError.localNetworkPermissionDenied)) {
                                connection.stateUpdateHandler = nil
                                connection.cancel()
                            }
                        }
                    case .failed(let error):
                        let failure: Error
                        if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                            error: error,
                            path: connection.currentPath
                        ) {
                            failure = P2PDiscoveryError.localNetworkPermissionDenied
                        } else {
                            failure = error
                        }
                        context.complete(.failure(failure)) {
                            connection.stateUpdateHandler = nil
                        }
                    case .cancelled:
                        context.complete(.failure(P2PDiscoveryError.connectionCancelled)) {
                            connection.stateUpdateHandler = nil
                        }
                    default:
                        break
                    }
                }

                guard !Task.isCancelled else {
                    cancellationHandle.cancel(connection: connection)
                    return
                }
                connection.start(queue: outboundConnectionQueue)

                context.timeoutTask = Task {
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let failure: Error
                    if NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                        path: connection.currentPath
                    ) {
                        failure = P2PDiscoveryError.localNetworkPermissionDenied
                    } else {
                        failure = P2PDiscoveryError.timeout
                    }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    context.complete(.failure(failure))
                }
            }
        } onCancel: {
            cancellationHandle.cancel(connection: connection)
        }
    }

 // MARK: - 辅助方法：名称 / 网络信息解析

    /// 本机可读名称。`Host` 只在 macOS 可用。
    ///
    /// - Note: 迁移决策点 —— iOS 采用 SkyBridgeCore 的发现层时，应改用与 iOS 侧一致的
    ///   设备名来源（当前 iOS App 用 `AppleMobileDeviceIdentity`），而不是 hostName。
    ///   在 iOS 真正走这条路径之前，hostName 不会对用户可见。
    nonisolated static func localizedHostName(fallback: String = "") -> String {
        #if os(macOS)
        let name = LocalHostName.localizedName ?? ""
        #else
        let name = ProcessInfo.processInfo.hostName
        #endif
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

 /// 获取本机设备名称
    private func getDeviceName() -> String {
        return Self.localizedHostName(fallback: "SkyBridge设备")
    }

 /// 从结果中提取设备名称 - 2025 增强版
    private func extractDeviceName(from result: NWBrowser.Result) -> String {
        var deviceName = "未知设备"

        if case .service(let name, _, _, _) = result.endpoint {
 // 使用服务名作为基础
            deviceName = name

 // 尝试从 result.metadata 获取 TXT 记录（使用统一解析器）
            let metadata = result.metadata
            if case .bonjour(let txtRecord) = metadata {
                let deviceInfo = BonjourTXTParser.extractDeviceInfo(txtRecord)
 // 优先使用设备名称
                if let friendlyName = deviceInfo.name ?? deviceInfo.hostname {
                    deviceName = friendlyName
                }

 // 添加设备类型信息
                if let deviceType = deviceInfo.type ?? deviceInfo.model {
                    deviceName += " (\(deviceType))"
                }
            }

 // 清理设备名称
            deviceName = cleanDeviceName(deviceName)

        }

        logger.info("提取设备名称: \(deviceName)")
        return deviceName
    }

 /// 解析 TXT 记录（已废弃，请使用 BonjourTXTParser）
    @available(*, deprecated, message: "Use BonjourTXTParser.parse instead")
    private func parseTXTRecord(_ txtRecord: NWTXTRecord) -> [String: String]? {
        let dict = BonjourTXTParser.parse(txtRecord)
        return dict.isEmpty ? nil : dict
    }

 /// 清理设备名称
    private func cleanDeviceName(_ name: String) -> String {
        var cleaned = name

        cleaned = cleaned.replacingOccurrences(of: "._tcp", with: "")
        cleaned = cleaned.replacingOccurrences(of: "._udp", with: "")
        cleaned = cleaned.replacingOccurrences(of: ".local", with: "")

        cleaned = cleaned.trimmingCharacters(in: .whitespaces)

        if cleaned.count > 50 {
            cleaned = String(cleaned.prefix(47)) + "..."
        }

        return cleaned
    }

    private func resolveNetServiceEndpoint(
        domain: String,
        type: String,
        name: String,
        timeoutSeconds: TimeInterval
    ) async -> NetServiceResolvedEndpoint? {
        let resolved: NetServiceResolvedEndpoint?
        do {
            resolved = try await netServiceResolveLimiter.withPermit {
                try await Self.resolveNetServiceEndpointOnMain(
                    domain: domain,
                    type: type,
                    name: name,
                    timeoutSeconds: timeoutSeconds
                )
            }
        } catch is CancellationError {
            return nil
        } catch {
            logger.debug(
                "ℹ️ NetService 解析失败: name=<redacted> type=\(type, privacy: .public) errorClass=\(String(reflecting: Swift.type(of: error)), privacy: .public)"
            )
            return nil
        }

        if resolved == nil {
            logger.debug("ℹ️ NetService 解析失败: name=<redacted> type=\(type, privacy: .public)")
        }
        return resolved
    }

    @MainActor
    private static func resolveNetServiceEndpointOnMain(
        domain: String,
        type: String,
        name: String,
        timeoutSeconds: TimeInterval
    ) async throws -> NetServiceResolvedEndpoint {
        let cancellationHandle = NetServiceResolveCancellationHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NetServiceResolvedEndpoint, Error>) in
                let service = NetService(
                    domain: domain.isEmpty ? "local." : domain,
                    type: type,
                    name: name
                )
                let context = NetServiceResolveContext(
                    service: service,
                    timeoutSeconds: timeoutSeconds,
                    continuation: continuation
                )
                guard cancellationHandle.install(context), !Task.isCancelled else {
                    cancellationHandle.cancel()
                    return
                }
                context.start()
            }
        } onCancel: {
            cancellationHandle.cancel()
        }
    }

    private func resolveViaNetServiceIfNeeded(
        result: NWBrowser.Result,
        deviceIndex: Int,
        serviceType: String,
        replaceExisting: Bool
    ) {
        guard deviceIndex >= 0 && deviceIndex < discoveredDevices.count else { return }
        guard case .service(let name, let type, let domain, _) = result.endpoint else { return }
        let route = DiscoveryHydrationRoute(
            serviceName: name,
            serviceType: type,
            domain: domain
        )

        if replaceExisting {
            invalidateDiscoveryHydration(route: route, clearCooldown: true)
        }

        let d = discoveredDevices[deviceIndex]
        let hasPort = (d.portMap[serviceType] ?? 0) > 0
        let hasAddr = (d.ipv4 != nil) || (d.ipv6 != nil)
        guard !hasPort || !hasAddr else {
            invalidateDiscoveryHydration(route: route, clearCooldown: true)
            return
        }
        let routeIdentifier = Self.bonjourIdentifier(for: route)
        guard let stableDeviceIdentity = Self.stableDiscoveryHydrationIdentity(
            for: d,
            bonjourIdentifier: routeIdentifier
        ) else {
            return
        }

        if let owner = netServiceResolveTasks[route] {
            if !replaceExisting,
               owner.ticket.stableDeviceIdentity == stableDeviceIdentity,
               owner.ticket.serviceType == serviceType {
                return
            }
            invalidateDiscoveryHydration(route: route, clearCooldown: true)
        }
        let now = Date()
        guard Self.canAdmitHydrationTaskOwner(
            currentCount: netServiceResolveTasks.count,
            limit: Self.maximumHydrationTaskOwners
        ) else {
            logHydrationCapacityRejectionIfNeeded(now: now)
            return
        }
        pruneTXTResolveCooldown(now: now)
        if let last = txtResolveCooldown[route], now.timeIntervalSince(last) < 2.0 { return }
        txtResolveCooldown[route] = now

        let taskToken = UUID()
        let ticket = discoveryHydrationGenerationState.issue(
            route: route,
            stableDeviceIdentity: stableDeviceIdentity,
            serviceType: serviceType
        )

        let task = Task { @MainActor [weak self, domain, type, name, serviceType, route, ticket] in
            guard let self else { return }
            defer {
                self.finishNetServiceResolveTask(
                    route: route,
                    token: taskToken,
                    ticket: ticket
                )
            }
            guard let resolved = await self.resolveNetServiceEndpoint(
                domain: domain,
                type: type,
                name: name,
                timeoutSeconds: 1.2
            ) else {
                return
            }

            guard self.netServiceResolveTasks[route]?.token == taskToken,
                  let currentIndex = self.currentHydrationDeviceIndex(for: ticket) else {
                return
            }

            let dd = self.discoveredDevices[currentIndex]
            guard let currentStableIdentity = Self.stableDiscoveryHydrationIdentity(
                for: dd,
                bonjourIdentifier: Self.bonjourIdentifier(for: route)
            ), self.discoveryHydrationGenerationState.accepts(
                ticket,
                currentStableDeviceIdentity: currentStableIdentity,
                hasService: dd.services.contains(serviceType)
            ) else {
                return
            }
            var newPortMap = dd.portMap
            if (newPortMap[serviceType] ?? 0) == 0, resolved.port > 0 {
                newPortMap[serviceType] = resolved.port
            }

            let newIPv4 = dd.ipv4 ?? resolved.ipv4
            let newIPv6 = dd.ipv6 ?? resolved.ipv6
            let bonjourUniqueIdentifier = Self.bonjourIdentifier(for: route)
            let preferredIdentifier = P2PDiscoveryBonjourPolicy.preferredUniqueIdentifier(
                deviceId: dd.deviceId,
                pubKeyFP: dd.pubKeyFP,
                bonjourIdentifier: bonjourUniqueIdentifier,
                ipv4: newIPv4,
                ipv6: newIPv6
            )

            let updated = DiscoveredDevice(
                id: dd.id,
                name: dd.name,
                ipv4: newIPv4,
                ipv6: newIPv6,
                platformName: dd.platformName,
                osVersion: dd.osVersion,
                modelName: dd.modelName,
                chip: dd.chip,
                services: dd.services,
                portMap: newPortMap,
                remoteVideoFormats: dd.remoteVideoFormats,
                connectionTypes: dd.connectionTypes,
                uniqueIdentifier: preferredIdentifier ?? dd.uniqueIdentifier,
                routeIdentifiers: DiscoveredDevice.mergedRouteIdentifiers(
                    dd.routeIdentifiers,
                    [bonjourUniqueIdentifier].compactMap { $0 }
                ),
                signalStrength: dd.signalStrength,
                networkLinkStatus: dd.networkLinkStatus,
                source: dd.source,
                isLocalDevice: dd.isLocalDevice,
                deviceId: dd.deviceId,
                pubKeyFP: dd.pubKeyFP,
                macSet: dd.macSet
            )
            self.discoveredDevices[currentIndex] = updated
            self.discoveryCapacityState.recordActivity(for: updated.id, at: Date())
        }
        netServiceResolveTasks[route] = NetServiceResolveTaskOwner(
            token: taskToken,
            ticket: ticket,
            task: task
        )
    }

    private func pruneTXTResolveCooldown(now: Date) {
        txtResolveCooldown = txtResolveCooldown.filter {
            now.timeIntervalSince($0.value) <= Self.txtResolveCooldownRetentionSeconds
        }
        let overflow = txtResolveCooldown.count - Self.maximumTXTResolveCooldownEntries + 1
        guard overflow > 0 else { return }
        for key in txtResolveCooldown
            .sorted(by: { $0.value < $1.value })
            .prefix(overflow)
            .map(\.key) {
            txtResolveCooldown.removeValue(forKey: key)
        }
    }

    private func finishNetServiceResolveTask(
        route: DiscoveryHydrationRoute,
        token: UUID,
        ticket: DiscoveryHydrationTicket
    ) {
        guard netServiceResolveTasks[route]?.token == token else { return }
        netServiceResolveTasks.removeValue(forKey: route)
        discoveryHydrationGenerationState.retire(ticket)
    }

    private func invalidateDiscoveryHydration(for endpoint: NWEndpoint) {
        guard case .service(let name, let type, let domain, _) = endpoint else { return }
        invalidateDiscoveryHydration(
            route: DiscoveryHydrationRoute(
                serviceName: name,
                serviceType: type,
                domain: domain
            ),
            clearCooldown: true
        )
    }

    private func invalidateDiscoveryHydration(
        route: DiscoveryHydrationRoute,
        clearCooldown: Bool
    ) {
        discoveryHydrationGenerationState.invalidate(route: route)
        netServiceResolveTasks.removeValue(forKey: route)?.task.cancel()
        if clearCooldown {
            txtResolveCooldown.removeValue(forKey: route)
        }
    }

    private func cancelNetServiceResolveTasks() {
        discoveryHydrationGenerationState.invalidateAll()
        let tasks = netServiceResolveTasks.values.map(\.task)
        netServiceResolveTasks.removeAll(keepingCapacity: false)
        lastHydrationCapacityLogAt = nil
        tasks.forEach { $0.cancel() }
    }
 /// 将网络发现的设备映射为 P2P 设备（供上层统一使用）
 /// Swift 6.2.1：公钥数据在发现阶段暂不可用，将在安全握手时获取
    private static func mapToP2PDevice(_ d: DiscoveredDevice) -> P2PDevice {
        let address = d.ipv4 ?? d.ipv6 ?? ""
        let portInt = P2PDiscoveryBonjourPolicy.tcpControlPort(from: d.portMap) ?? 0
        let endpoints: [String] = portInt > 0 ? ["\(address):\(portInt)"] : (address.isEmpty ? [] : [address])
        let stableId: String = {
            if let persistent = d.deviceId, !persistent.isEmpty {
                return persistent
            }
            return d.id.uuidString
        }()
        return P2PDevice(
            id: stableId,
            name: d.name,
            type: P2PDeviceType.remoteType(
                platformName: d.platformName,
                modelName: d.modelName
            ),
            address: address,
            port: UInt16(portInt),
            osVersion: d.osVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            capabilities: Array(Set(d.services)).sorted(),
            publicKey: Data(), // 公钥在协议握手主路径中获取并完成绑定
            lastSeen: Date(),
            endpoints: endpoints,
            lastMessageTimestamp: nil,
            isVerified: false,
            verificationFailedReason: d.pubKeyFP == nil ? "等待公钥交换" : nil,
            persistentDeviceId: d.deviceId,
            pubKeyFingerprint: d.pubKeyFP,
            macAddresses: d.macSet.isEmpty ? nil : d.macSet
        )
    }
}

fileprivate func P2P_ExtractIPAddress(from data: Data) -> String {
    return data.withUnsafeBytes { bytes in
        guard bytes.count >= MemoryLayout<sockaddr>.size,
              let sockaddr = bytes.bindMemory(to: sockaddr.self).baseAddress else {
            return "未知地址"
        }
        switch Int32(sockaddr.pointee.sa_family) {
        case AF_INET:
            guard bytes.count >= MemoryLayout<sockaddr_in>.size,
                  let addr = bytes.bindMemory(to: sockaddr_in.self).baseAddress,
                  let cstr = inet_ntoa(addr.pointee.sin_addr) else {
                return "未知地址"
            }
            return String(cString: cstr)
        case AF_INET6:
            guard bytes.count >= MemoryLayout<sockaddr_in6>.size,
                  let addr = bytes.bindMemory(to: sockaddr_in6.self).baseAddress else {
                return "未知地址"
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var sin6_addr = addr.pointee.sin6_addr
            guard inet_ntop(AF_INET6, &sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return "未知地址"
            }
            let data = Data(bytes: buffer, count: Int(INET6_ADDRSTRLEN))
            let trimmed = data.prefix { $0 != 0 }
            return String(decoding: trimmed, as: UTF8.self)
        default:
            return "未知地址"
        }
    }
}


extension P2PDiscoveryService {
    public func exchangeHandshakeConfiguration(
        for device: DiscoveredDevice, action: HandshakeConfigurationRequest.Action,
        profile: HandshakeProfile? = nil, previous: HandshakeConfigurationResponse? = nil,
        usbUDID: String? = nil, fileDecision: RemoteFileApprovalDecision? = nil
    ) async throws -> (response: HandshakeConfigurationResponse, transport: String) {
        let device = usbUDID == nil ? resolveLatestConnectableDevice(from: device) : device
        guard let target = Self.uniqueStableProtocolIdentityCandidate(from: Self.stableProtocolIdentityCandidates(for: device)) else {
            throw HandshakeConfigurationError.identityMismatch
        }
        let pins = await DefaultHandshakeTrustProvider().currentPathTrustedFingerprints(for: target)
        let advertised = authenticatedConnection(to: device)?.authenticatedProtocolFingerprint ?? device.pubKeyFP?.lowercased()
        let fingerprint: String
        if let advertised {
            guard pins.contains(advertised) else { throw HandshakeConfigurationError.identityMismatch }
            fingerprint = advertised
        } else if pins.count == 1, let pinned = pins.first { fingerprint = pinned }
        else { throw HandshakeConfigurationError.peerUntrusted }
        let identity = try await NativeHandshakeConfiguration.identity()
        if let previous {
            guard previous.responder.deviceID == HandshakeConfigurationWire.canonicalDeviceID(target), previous.responder.fingerprint == fingerprint else {
                throw HandshakeConfigurationError.identityMismatch
            }
        }
        var request = HandshakeConfigurationRequest(action: action, requester: identity,
            targetDeviceID: target, targetFingerprint: fingerprint, profile: profile,
            expectedRevision: action == .apply ? previous?.snapshot?.revision : nil,
            challenge: action.isReadOnly || action == .fileDecide ? nil : previous?.challenge, fileDecision: fileDecision)
        request.signature = try await NativeHandshakeConfiguration.sign(request.signingData())
        try request.validate()
        let usb: String?
        if let usbUDID { usb = usbUDID } else { usb = try await preferredUSBUDID(for: device) }
        var endpoints: [NWEndpoint]
        if usb != nil { endpoints = [.unix(path: USBMultiplexTransport.socketPath)] }
        else {
            endpoints = try await liveBonjourEndpointAttemptsAwaitingHydration(for: device, serviceTypes: [BonjourInteropContract.controlServiceType])
            if !ApplePeerConnectivityPolicy.requiresLiveBonjourRoute(platform: P2PDiscoveryBonjourPolicy.advertisementPlatform(for: device)) {
                endpoints += makeHostFallbackEndpoints(device: device, portValue: resolvedTCPControlPort(for: device))
            }
        }
        guard !endpoints.isEmpty else { throw P2PDiscoveryError.noLiveControlRoute }
        // A mutation is never automatically resent to another endpoint after an
        // uncertain reply. Its single-use challenge cannot turn a retry into success.
        if !action.isReadOnly { endpoints = Array(endpoints.prefix(1)) }
        let exchange: BootstrapControlExchangeResult
        do {
            exchange = try await exchangeBootstrapControlMessage(.handshakeConfigurationRequest(request),
                endpoints: Array(endpoints.prefix(3)), timeoutSeconds: action.isReadOnly ? 12 : 110,
                targetHasStrongAuthority: true, usbRoute: usb.map { .apple(udid: $0) })
        } catch {
            if !action.isReadOnly { throw HandshakeConfigurationError.outcomeUnknown }
            throw error
        }
        guard case .handshakeConfigurationResponse(let response) = exchange.response else {
            throw HandshakeConfigurationError.peerUnsupported
        }
        try response.validate(for: request)
        guard try await NativeHandshakeConfiguration.trusted(response.responder),
              try await NativeHandshakeConfiguration.verify(response.signingData(), signature: response.signature, identity: response.responder) else {
            throw HandshakeConfigurationError.signatureInvalid
        }
        return (response, usb == nil ? "network" : "usb")
    }
}
