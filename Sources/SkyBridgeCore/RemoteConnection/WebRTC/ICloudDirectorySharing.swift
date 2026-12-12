import Foundation

/// A short-lived read-only projection. It intentionally has no identity, endpoint, or pairing fields.
public struct SharedICloudDevice: Codable, Equatable, Sendable {
    public let name: String
    public let model: String
    public let online: Bool
    public let lastSeenMs: Int64

    public init(name: String, model: String, online: Bool, lastSeen: Date) throws {
        func displayText(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                text.utf8.count <= 256 && text.rangeOfCharacter(from: .controlCharacters) == nil
        }
        let millis = lastSeen.timeIntervalSince1970 * 1000
        guard displayText(name), displayText(model), millis.isFinite, millis >= 0,
              millis <= Date().addingTimeInterval(300).timeIntervalSince1970 * 1000 else {
            throw ICloudDirectorySharing.Error.invalidDirectory
        }
        self.name = name
        self.model = model
        self.online = online
        self.lastSeenMs = Int64(millis)
    }
}

@MainActor
public final class ICloudDirectorySharing {
    nonisolated static let capability = "skybridge.icloud-directory.v1"
    nonisolated static let requestKind = "skybridge.icloud-directory.request.v1"
    public static let shared = ICloudDirectorySharing()
    enum Error: Swift.Error { case invalidRequest, invalidDirectory }
    enum Status: String, Codable { case shared, declined, unavailable, busy }
    struct Reply: Encodable {
        let kind = "skybridge.icloud-directory.response.v1"
        let requestId: UUID
        let status: Status
        let devices: [SharedICloudDevice]
    }
    struct Request: Decodable {
        let kind: String
        let requestId: UUID

        static func decode(_ bytes: Data) throws -> Request? {
            guard bytes.count <= 512, let map = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  map["kind"] as? String == ICloudDirectorySharing.requestKind else { return nil }
            guard Set(map.keys) == ["kind", "requestId"] else { throw Error.invalidRequest }
            return try JSONDecoder().decode(Self.self, from: bytes)
        }
    }

    public typealias Open = @MainActor (String, @escaping @MainActor (Bool) -> Void) -> (@MainActor () -> Void)?
    public typealias Read = @MainActor () async throws -> [SharedICloudDevice]
    private var open: Open?
    private var read: Read?
    private var pending: UUID?
    private var awaitingDecision = false
    private var cancelPrompt: (@MainActor () -> Void)?
    private var recent: [(UUID, ContinuousClock.Instant)] = []
    var available: Bool { open != nil && read != nil }

    public func install(open: @escaping Open, read: @escaping Read) {
        self.open = open
        self.read = read
    }

    /// Returns immediately so the caller can process heartbeats and other authenticated traffic during consent.
    func receive(_ request: Request, peer: String, isCurrent: @escaping @MainActor () -> Bool,
                 send: @escaping @MainActor (Reply) async throws -> Void) {
        guard isCurrent(), let open, let read else { return }
        let now = ContinuousClock.now
        recent.removeAll { $0.1.duration(to: now) >= .seconds(90) }
        guard !recent.contains(where: { $0.0 == request.requestId }), recent.count < 128 else { return }
        recent.append((request.requestId, now))
        let answer: @MainActor (Status, [SharedICloudDevice]) -> Void = { status, devices in
            Task { @MainActor in
                guard isCurrent() else { return }
                do { try await send(Reply(requestId: request.requestId, status: status, devices: devices)) }
                catch { SkyBridgeLogger.discovery.error("iCloud directory response delivery failed") }
            }
        }
        guard pending == nil else { answer(.busy, []); return }
        pending = request.requestId
        awaitingDecision = true
        let finish: @MainActor (Bool) -> Void = { [weak self] allowed in
            guard let self, pending == request.requestId, awaitingDecision else { return }
            awaitingDecision = false
            cancelPrompt = nil
            guard allowed, isCurrent() else {
                pending = nil
                if isCurrent() { answer(.declined, []) }
                return
            }
            Task { @MainActor in
                defer { if self.pending == request.requestId { self.pending = nil } }
                guard self.pending == request.requestId, isCurrent() else { return }
                do {
                    let devices = try await read()
                    guard self.pending == request.requestId, isCurrent() else { return }
                    guard devices.count <= 128 else { throw Error.invalidDirectory }
                    answer(.shared, devices)
                } catch {
                    if self.pending == request.requestId, isCurrent() { answer(.unavailable, []) }
                }
            }
        }
        guard let close = open(peer, finish) else {
            pending = nil
            awaitingDecision = false
            answer(.unavailable, [])
            return
        }
        guard pending == request.requestId else { close(); return }
        cancelPrompt = close
        Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let until = clock.now.advanced(by: .seconds(75))
            while self?.pending == request.requestId {
                if clock.now >= until || !isCurrent() {
                    let dismiss = self?.cancelPrompt
                    self?.pending = nil
                    self?.awaitingDecision = false
                    self?.cancelPrompt = nil
                    dismiss?()
                    if isCurrent() { answer(.unavailable, []) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
