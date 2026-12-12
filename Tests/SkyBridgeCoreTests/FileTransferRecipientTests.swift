#if os(macOS)
import Foundation
import Network
import SkyBridgeProtocolCore
import XCTest
@testable import SkyBridgeCore

@MainActor
final class FileTransferRecipientTests: XCTestCase {
    private func snapshot(session: String, peer: String, keyByte: UInt8 = 1, fingerprint: String? = nil, sendKey: Data? = nil) throws -> ClassicTransferSessionSnapshot {
        let keys = SessionKeys(
            sendKey: sendKey ?? Data(repeating: keyByte, count: 32), receiveKey: Data(repeating: 2, count: 32),
            negotiatedSuite: .x25519Ed25519, role: .responder, transcriptHash: Data(repeating: 3, count: 32),
            sessionId: session, createdAt: Date()
        )
        let capabilities = ["file_transfer", "fileTransferPort=8043"]
        return ClassicTransferSessionSnapshot(
            sessionId: session, matchDeviceId: peer, resolvedPeerDeviceId: peer, aliases: ["Same name"],
            endpointHostOrIP: "127.0.0.1", capabilities: capabilities, sessionKeys: keys,
            capabilityEvidence: try .init(acceptedCapabilities: capabilities, sessionID: session, transcriptHash: keys.transcriptHash),
            authenticatedFingerprint: fingerprint
        )
    }

    private func withManager(
        primaryConnections: @escaping @MainActor () -> [P2PConnection] = { [] },
        _ body: (FileTransferManager, ClassicTransferSessionRegistry, URL) async throws -> Void
    ) async throws {
        let uuid = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(uuid)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("example")
        try Data([1, 2, 3]).write(to: source)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: uuid))
        defer { defaults.removePersistentDomain(forName: uuid) }
        let registry = ClassicTransferSessionRegistry()
        let manager = FileTransferManager(
            historyStore: .init(location: .userDefaults(key: "history"), rootDirectoryName: uuid, defaults: defaults),
            resumeStore: ClassicTransferResumeStore(baseDirectory: directory.appendingPathComponent("resume")),
            environment: .init(primaryConnections: primaryConnections, discoveryConnections: { [] },
                               sessionRegistry: registry, scanSettings: { (false, .standard) },
                               audioFiles: AudioOriginalFileTransferRegistry(), makeAudioStagingURL: { directory.appendingPathComponent("audio") })
        )
        try await body(manager, registry, source)
        await manager.awaitHistoryPersistence()
    }

    private final class LifetimeMarker: Sendable {}
    @MainActor private final class ConnectionSlot { var connection: P2PConnection? }

    /// Foundation invokes the deallocator on whichever executor releases the last Data.
    private nonisolated static func trackedKey(retaining marker: LifetimeMarker) -> Data {
        let storage = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 1)
        storage.initializeMemory(as: UInt8.self, repeating: 0x13, count: 32)
        return Data(bytesNoCopy: storage, count: 32, deallocator: .custom { buffer, _ in
            buffer.deallocate()
            withExtendedLifetime(marker) {}
        })
    }

    func testRetainingRegisteredRecipientDoesNotRetainRetiredTrafficKeys() async throws {
        try await withManager { manager, registry, _ in
            weak var observed: LifetimeMarker?
            @MainActor func registerTrackedKeys() async throws -> (FileTransferManager.Recipient, ClassicTransferSessionRegistry.SessionLease) {
                let marker = LifetimeMarker()
                observed = marker
                let trackedKey = Self.trackedKey(retaining: marker)
                let value = try snapshot(session: UUID().uuidString, peer: "id:registered-peer", sendKey: trackedKey)
                let lease = await registry.upsertOwned(session: value)
                let choices = await manager.authenticatedClassicRecipients()
                return (try XCTUnwrap(choices.first), lease)
            }
            let (selected, lease) = try await registerTrackedKeys()
            XCTAssertNotNil(observed)
            _ = await registry.remove(ifOwned: lease)
            withExtendedLifetime(selected) { XCTAssertNil(observed) }
        }
    }

    func testLiveSelectionDoesNotRetainCarrierAndCannotFollowRestoredKeys() async throws {
        let slot = ConnectionSlot()
        try await withManager(primaryConnections: { slot.connection.map { [$0] } ?? [] }) { manager, _, file in
            let peer = try ProtocolIdentityBinding(deviceId: "live-selection-peer", protocolSigningAlgorithm: .ed25519,
                                                   protocolPublicKeyBytes: Data(repeating: 0x41, count: 32))
            let local = try ProtocolIdentityBinding(deviceId: "live-selection-local", protocolSigningAlgorithm: .ed25519,
                                                    protocolPublicKeyBytes: Data(repeating: 0x31, count: 32))
            let authority = AuthenticatedRemoteAuthority(protocolSigningAlgorithm: .ed25519,
                protocolPublicKeyFingerprint: peer.protocolPublicKeyFingerprint, protocolPublicKey: peer.protocolPublicKeyBytes)
            let binding = AuthenticatedHandshakePeerBinding(authority: authority,
                authenticatedRemoteSOAPeerId: PeerSessionArbiter.soaPeerId(from: peer.deviceId))
            let device = P2PDevice(id: peer.deviceId, name: "Live peer", type: .iOS, address: "127.0.0.1",
                                   port: 9, osVersion: "test", capabilities: [], publicKey: Data(), lastSeen: Date())
            let socket = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
            defer { socket.cancel() }
            slot.connection = P2PConnection(device: device, connection: socket)
            let carrierWasReleased = { [weak carrier = slot.connection] in carrier == nil }
            let session = UUID().uuidString
            @MainActor func install(_ byte: UInt8) throws {
                let connection = try XCTUnwrap(slot.connection)
                let keys = try snapshot(session: session, peer: peer.deviceId, keyByte: byte).sessionKeys
                _ = try connection.testingInstallAudioEpoch(keys: keys, peerBinding: binding, local: local, peer: peer, commitPairing: false)
                connection.testingSetAuthenticatedRemoteAuthority(authority)
                _ = try connection.testingCommitPairingRuntimeCapabilities(
                    .init(deviceId: peer.deviceId, kemPublicKeys: [], capabilities: ["fileTransferPort=8043"]),
                    keys: keys, authority: authority, sequence: nil)
                connection.testingSetStatus(.authenticated)
            }
            try install(1)
            let choices = await manager.authenticatedClassicRecipients()
            let original = try XCTUnwrap(choices.first)
            try install(2)
            try install(1)
            let refreshedChoices = await manager.authenticatedClassicRecipients()
            let current = try XCTUnwrap(refreshedChoices.first)
            XCTAssertNotEqual(original.id, current.id)
            XCTAssertTrue(original.isSameAuthenticatedPeer(as: current))
            do {
                try await manager.sendFile(at: file, to: original)
                XCTFail("A restored traffic key must not revive an old recipient.")
            } catch FileTransferError.secureSessionRequired {}
            slot.connection = nil
            withExtendedLifetime((original, current)) { XCTAssertTrue(carrierWasReleased()) }
            do {
                try await manager.sendFile(at: file, to: current)
                XCTFail("A released carrier must not be rediscovered by label or address.")
            } catch FileTransferError.secureSessionRequired {}
        }
    }

    func testPickerCannotSendToReplacementRegisteredWhileHealthCheckIsSuspended() async throws {
        try await withManager { manager, registry, source in
            let session = UUID().uuidString
            let first = try snapshot(session: session, peer: "id:original-device")
            let second = try snapshot(session: session, peer: "id:second-device")
            await registry.upsertOwned(session: first)
            let choices = await manager.authenticatedClassicRecipients()
            XCTAssertEqual(choices.map(\.deviceID), [first.resolvedPeerDeviceId])
            let selected = try XCTUnwrap(choices.first)
            manager.localServiceHealthCheck = { await registry.upsertOwned(session: second) }
            do {
                try await manager.sendFile(at: source, to: selected)
                XCTFail("A selected owner may not cross a replacement, even if its endpoint and keys match.")
            } catch FileTransferError.secureSessionRequired {}
            let refreshed = await manager.authenticatedClassicRecipients()
            XCTAssertEqual(refreshed.map(\.deviceID), [second.resolvedPeerDeviceId])
            XCTAssertNotEqual(selected.id, refreshed.first?.id)
            XCTAssertEqual(manager.transferHistory.first?.deviceId, first.resolvedPeerDeviceId)
            XCTAssertEqual(manager.transferHistory.first?.status, .failed)
        }
    }

    func testRekeyOnSameControlOwnerRetiresSelectionEvenWhenTranscriptIsReused() async throws {
        try await withManager { manager, registry, source in
            let session = UUID().uuidString
            let first = try snapshot(session: session, peer: "id:original-device")
            let lease = await registry.upsertOwned(session: first)
            let choices = await manager.authenticatedClassicRecipients()
            let selected = try XCTUnwrap(choices.first)
            let second = try snapshot(session: session, peer: first.resolvedPeerDeviceId, keyByte: 7)
            let changed = await registry.updateAuthenticatedSessionIfOwned(lease, snapshot: second)
            XCTAssertTrue(changed)
            let afterRekey = await manager.authenticatedClassicRecipients()
            XCTAssertNotEqual(afterRekey.first?.id, selected.id)
            do {
                try await manager.sendFile(at: source, to: selected)
                XCTFail("A selected recipient must never switch to replacement keys.")
            } catch FileTransferError.secureSessionRequired {}
        }
    }

    func testRegisteredInboundPeerSurvivesHeartbeatAndCanBeReconfirmedAcrossConnections() async throws {
        try await withManager { manager, registry, _ in
            let peer = "id:registered-peer"
            let fingerprint = String(repeating: "a", count: 64)
            let first = try snapshot(session: UUID().uuidString, peer: peer, fingerprint: fingerprint)
            let firstLease = await registry.upsertOwned(session: first)
            let firstChoices = await manager.authenticatedClassicRecipients()
            let original = try XCTUnwrap(firstChoices.first)
            let refreshed = await registry.refreshIfOwned(firstLease, fileTransferPort: 8043)
            XCTAssertTrue(refreshed)
            let refreshedChoices = await manager.authenticatedClassicRecipients()
            let afterHeartbeat = try XCTUnwrap(refreshedChoices.first)
            XCTAssertEqual(original.id, afterHeartbeat.id)
            XCTAssertTrue(original.isSameAuthenticatedPeer(as: afterHeartbeat))

            _ = await registry.remove(ifOwned: firstLease)
            let second = try snapshot(session: UUID().uuidString, peer: peer, keyByte: 5, fingerprint: fingerprint)
            let lease = await registry.upsertOwned(session: second)
            let secondChoices = await manager.authenticatedClassicRecipients()
            let reconnected = try XCTUnwrap(secondChoices.first)
            XCTAssertNotEqual(original.id, reconnected.id)
            XCTAssertTrue(original.isSameAuthenticatedPeer(as: reconnected))
            let rotated = try snapshot(session: second.sessionId, peer: peer, keyByte: 5, fingerprint: String(repeating: "b", count: 64))
            let replaced = await registry.updateAuthenticatedSessionIfOwned(lease, snapshot: rotated)
            XCTAssertTrue(replaced)
            let rotatedChoices = await manager.authenticatedClassicRecipients()
            let differentKey = try XCTUnwrap(rotatedChoices.first)
            XCTAssertNotEqual(reconnected.id, differentKey.id)
            XCTAssertFalse(original.isSameAuthenticatedPeer(as: differentKey))

            let stale = ClassicTransferSessionSnapshot(
                sessionId: first.sessionId, matchDeviceId: peer, resolvedPeerDeviceId: peer,
                aliases: [], endpointHostOrIP: "127.0.0.1", capabilities: first.capabilities, sessionKeys: first.sessionKeys,
                capabilityEvidence: second.capabilityEvidence, authenticatedFingerprint: fingerprint
            )
            XCTAssertNil(stale.authenticatedFingerprint)
        }
    }

    func testContinuingOnNewSessionRequiresStableDeviceIDAndMatchingProtocolKey() {
        let uuid = UUID().uuidString
        let fingerprint = String(repeating: "a", count: 64)
        func recipient(_ device: String, _ fingerprint: String?) -> FileTransferManager.Recipient {
            .init(id: UUID().uuidString, deviceID: device, deviceName: "Same name", transport: .lan,
                  protocolFingerprint: fingerprint, send: { _, _, _ in XCTFail("Comparison must be side-effect free") })
        }
        let first = recipient("id:" + uuid.lowercased(), fingerprint)
        XCTAssertTrue(first.matchesAuthenticatedPeer(deviceID: uuid, fingerprint: fingerprint))
        XCTAssertFalse(first.matchesAuthenticatedPeer(deviceID: "Same name", fingerprint: fingerprint))
        XCTAssertFalse(first.matchesAuthenticatedPeer(deviceID: uuid, fingerprint: ""))
        XCTAssertTrue(first.isSameAuthenticatedPeer(as: recipient(uuid, fingerprint)))
        XCTAssertFalse(first.isSameAuthenticatedPeer(as: recipient(uuid, String(repeating: "b", count: 64))))
        XCTAssertFalse(first.isSameAuthenticatedPeer(as: recipient(UUID().uuidString, fingerprint)))
        XCTAssertFalse(first.isSameAuthenticatedPeer(as: recipient(uuid, nil)))
        XCTAssertFalse(recipient(uuid, nil).isSameAuthenticatedPeer(as: recipient(uuid, nil)))
    }

    func testRetiredOrCancelledOwnerDuringCommitWaitMeansDeliveryUnknown() {
        XCTAssertTrue(ClassicTransferRouteRetryPolicy.stoppedAfterCompletionAttempt(FileTransferError.secureSessionRequired))
        XCTAssertTrue(ClassicTransferRouteRetryPolicy.stoppedAfterCompletionAttempt(CancellationError()))
        XCTAssertTrue(ClassicTransferRouteRetryPolicy.stoppedAfterCompletionAttempt(FileTransferError.transferCancelled))
        let cancelled = WebRTCOutboundFileTransferSupport.normalizedCompletionWaitError(WebRTCFileTransferWaitError.cancelled)
        guard case FileTransferError.deliveryConfirmationUnknown = cancelled else {
            return XCTFail("Cancelling a WebRTC completion wait cannot rule out a receiver-side commit.")
        }
        XCTAssertFalse(ClassicTransferRouteRetryPolicy.stoppedAfterCompletionAttempt(
            FileTransferError.receiptWaitFailed(stage: .receiverRejected, details: "declined")
        ))
    }
}
#endif
