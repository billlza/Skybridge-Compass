// macOS-exclusive: built on macOS-only APIs (AppKit / IOKit / ScreenCaptureKit / CoreWLAN /
// MetalFX / ServiceManagement / ApplicationServices / CoreGraphics display services).
// Excluded from other platforms so SkyBridgeCore can be the single shared core for iOS as
// well. No behaviour changes on macOS.
#if os(macOS)
import Foundation

/// XPC 客户端（连接提权的 PowerMetrics Helper）。
/// 如果服务不存在/不可达，所有API立即返回 nil，不阻塞主线程。
@available(macOS 14.0, *)
actor PowerMetricsServiceClient {
 // nonisolated 对于 Sendable 类型是安全的，不需要 unsafe
    nonisolated static let shared = PowerMetricsServiceClient()
    private init() {}

 // 服务名需与后续Helper保持一致
    private let serviceName = "com.skybridge.PowerMetricsHelper"
    private var connection: NSXPCConnection?
    private var lastSnapshot: PowerMetricsSnapshot?
    private var lastServiceInfo: PowerMetricsServiceInfo?
    private var lastFetchTime: Date = .distantPast
    private var lastServiceInfoFetchTime: Date = .distantPast
    private let minFetchInterval: TimeInterval = 1.0
    private let fetchTimeout: TimeInterval = 3.0
    private let serviceInfoTimeout: TimeInterval = 2.0
    private let retryBackoff: TimeInterval = 5.0
    private let maxCachedSnapshotAge: TimeInterval = 8.0
    private let maxCachedServiceInfoAge: TimeInterval = 30.0
    private var nextRetryAt: Date = .distantPast

    func fetchLatestSnapshot() async -> PowerMetricsSnapshot? {
        let now = Date()
        if now.timeIntervalSince(lastFetchTime) < minFetchInterval {
            return freshCachedSnapshot(now: now)
        }
        lastFetchTime = now

        // If we've already detected the helper is unavailable, skip repeated connection attempts.
        if now < nextRetryAt {
            return nil
        }

 // 若系统无服务则直接返回nil
        guard let conn = ensureConnection() else { return nil }
        let connectionID = ObjectIdentifier(conn)
        guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            Task { await self?.invalidate(connectionID) }
        }) as? PowerMetricsXPCProtocol else {
            invalidate(connectionID)
            return nil
        }

        let snapshot = await fetchSnapshotWithTimeout(proxy: proxy, timeout: fetchTimeout)
        if let snapshot, connection === conn {
            lastSnapshot = snapshot
            nextRetryAt = .distantPast
            return snapshot
        }
        return freshCachedSnapshot(now: now)
    }

    func fetchServiceInfo() async -> PowerMetricsServiceInfo? {
        let now = Date()
        if let cached = freshCachedServiceInfo(now: now) {
            return cached
        }

        if now < nextRetryAt {
            return nil
        }

        guard let conn = ensureConnection() else { return nil }
        let connectionID = ObjectIdentifier(conn)
        guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            Task { await self?.invalidate(connectionID) }
        }) as? PowerMetricsXPCProtocol else {
            invalidate(connectionID)
            return nil
        }

        let info = await fetchServiceInfoWithTimeout(proxy: proxy, timeout: serviceInfoTimeout)
        if let info, connection === conn {
            lastServiceInfo = info
            lastServiceInfoFetchTime = now
            nextRetryAt = .distantPast
            return info
        }
        return freshCachedServiceInfo(now: now)
    }

    private struct SendableProxy: @unchecked Sendable {
        let value: PowerMetricsXPCProtocol
    }

    private func fetchSnapshotWithTimeout(proxy: PowerMetricsXPCProtocol, timeout: TimeInterval) async -> PowerMetricsSnapshot? {
        let proxy = SendableProxy(value: proxy)
        return await request(timeout: timeout) { proxy.value.fetchSnapshot(completion: $0) }
    }

    private func fetchServiceInfoWithTimeout(proxy: PowerMetricsXPCProtocol, timeout: TimeInterval) async -> PowerMetricsServiceInfo? {
        let proxy = SendableProxy(value: proxy)
        return await request(timeout: timeout) { proxy.value.fetchServiceInfo(completion: $0) }
    }

    private func request<Value: Decodable & Sendable>(timeout: TimeInterval,
        send: @escaping @Sendable (@escaping @Sendable (Data?) -> Void) -> Void) async -> Value? {
        let data = await withTaskGroup(of: Data?.self) { group in
            let reply = PowerMetricsReply()
            group.addTask {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        if reply.install(continuation) { send { reply.finish($0) } }
                    }
                } onCancel: { reply.finish(nil) }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
        return data.flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private func ensureConnection() -> NSXPCConnection? {
        if Date() < nextRetryAt {
            return nil
        }
        if let c = connection { return c }
        let c = NSXPCConnection(machServiceName: serviceName, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: PowerMetricsXPCProtocol.self)
        let connectionID = ObjectIdentifier(c)
        c.invalidationHandler = { [weak self] in
            Task { await self?.invalidate(connectionID) }
        }
        c.resume()
        connection = c
        return c
    }

    private func invalidate(_ id: ObjectIdentifier) {
        guard let current = connection, ObjectIdentifier(current) == id else { return }
        connection = nil
        nextRetryAt = Date().addingTimeInterval(retryBackoff)
        lastServiceInfo = nil
        lastSnapshot = nil
        current.invalidate()
    }

    private func freshCachedSnapshot(now: Date) -> PowerMetricsSnapshot? {
        guard let snapshot = lastSnapshot else { return nil }
        let age = now.timeIntervalSince(snapshot.timestamp)
        guard age >= 0, age <= maxCachedSnapshotAge else { return nil }
        return snapshot
    }

    private func freshCachedServiceInfo(now: Date) -> PowerMetricsServiceInfo? {
        guard let info = lastServiceInfo else { return nil }
        let age = now.timeIntervalSince(lastServiceInfoFetchTime)
        guard age >= 0, age <= maxCachedServiceInfoAge else { return nil }
        return info
    }
}

/// A cancelled timeout may finish before the XPC request installs its continuation.
final class PowerMetricsReply: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var response: Data?
    private var continuation: CheckedContinuation<Data?, Never>?

    func install(_ continuation: CheckedContinuation<Data?, Never>) -> Bool {
        lock.lock()
        if completed {
            let result = response
            lock.unlock()
            continuation.resume(returning: result)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func finish(_ data: Data?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        response = data
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: data)
    }
}

// XPC 协议（由Helper实现）
@objc protocol PowerMetricsXPCProtocol {
    func fetchSnapshot(completion: @escaping (Data?) -> Void)
    func fetchServiceInfo(completion: @escaping (Data?) -> Void)
}
#endif
