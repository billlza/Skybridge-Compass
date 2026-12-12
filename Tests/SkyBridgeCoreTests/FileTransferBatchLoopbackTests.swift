#if os(macOS)
import CryptoKit
import Foundation
import Network
import SkyBridgeProtocolCore
import XCTest
@testable import SkyBridgeCore

@MainActor
final class FileTransferBatchLoopbackTests: XCTestCase {
    private static let sandboxKey = "SKYBRIDGE_RECIPIENT_LOOPBACK_TEST_DIRECTORY"

    @MainActor
    private final class AcceptedConnections {
        var tasks: [Task<Void, Error>] = []
    }

    private enum FixtureError: Error { case timeout, isolation, unexpectedPrompt, missingChildResult }

    /// The ordinary receiver owns a private directory under the user's Foundation cache.
    /// Exercise it only in a child process with an isolated cache and ephemeral signing key.
    func testApprovedBatchAndInterruptedFileResumeAcrossAuthenticatedSessions() async throws {
        if let childDirectory = ProcessInfo.processInfo.environment[Self.sandboxKey] {
            let root = URL(fileURLWithPath: childDirectory, isDirectory: true).resolvingSymlinksInPath()
            let partials = try XCTUnwrap(FileTransferDirectoryLayout.classicInboundPartialDirectory()).resolvingSymlinksInPath()
            guard partials.path.hasPrefix(root.path + "/"), DeviceIdentityKeyManager.usesEphemeralIdentityStoreForCurrentProcess else {
                throw FixtureError.isolation
            }
            try await exerciseTransfer(in: root)
            try Data("verified".utf8).write(to: root.appendingPathComponent("child-result"))
            return
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skybridge-file-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest",
                           "SkyBridgeCoreTests.FileTransferBatchLoopbackTests/testApprovedBatchAndInterruptedFileResumeAcrossAuthenticatedSessions",
                           Bundle(for: Self.self).bundleURL.path]
        let inherited = ProcessInfo.processInfo.environment
        var environment = inherited.filter { ["PATH", "DEVELOPER_DIR", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key) }
        environment[Self.sandboxKey] = root.path
        environment["CFFIXED_USER_HOME"] = root.path
        environment["SKYBRIDGE_KEYCHAIN_IN_MEMORY"] = "1"
        child.environment = environment
        let logURL = root.appendingPathComponent("xctest.log")
        try Data().write(to: logURL)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        child.standardError = log
        child.standardOutput = log
        try child.run()
        do {
            try await wait(seconds: 55) { !child.isRunning }
        } catch {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            throw error
        }
        let diagnostics = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(child.terminationStatus, 0, diagnostics)
        guard child.terminationStatus == 0 else { return }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("child-result").path) else {
            XCTFail("The selected native XCTest did not exercise the transfer. " + diagnostics)
            throw FixtureError.missingChildResult
        }
    }

    private func wait(seconds: Int = 8, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            if ContinuousClock.now >= deadline { throw FixtureError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private final class FinalWrite {
        var socket: NWConnection?
        var result: Result<Void, NWError>?
    }

    func testExactFinalBytesAreReturnedOnceAndTheNextReadReportsClosure() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let write = FinalWrite()
        let payload = Data(repeating: 0x35, count: 87_492)
        defer {
            listener.cancel()
            write.socket?.cancel()
        }
        listener.newConnectionHandler = { connection in
            Task { @MainActor in
                write.socket = connection
                connection.start(queue: .main)
                connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                    Task { @MainActor in
                        if let error { write.result = .failure(error) }
                        else { write.result = .success(()) }
                    }
                })
            }
        }
        listener.start(queue: .main)
        try await wait { if case .ready = listener.state { return true }; return false }
        let port = try XCTUnwrap(listener.port)
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let channel = NetworkClassicFileTransferByteChannel(client)
        defer { channel.cancel() }
        client.start(queue: .main)
        try await wait { write.result != nil }
        try XCTUnwrap(write.result).get()
        let final = try await channel.receive(length: payload.count, timeout: 2, zeroByteDisconnectError: nil)
        XCTAssertEqual(final, payload)
        do {
            _ = try await channel.receive(length: 8, timeout: 2, zeroByteDisconnectError: nil)
            XCTFail("No frame follows the last byte of the stream.")
        } catch FileTransferError.connectionClosed {
            XCTAssertTrue(ClassicTransferRecoverableDisconnectPolicy.shouldPreserveInboundPartial(
                receivedBytes: Int64(final.count), after: FileTransferError.connectionClosed))
        }
    }

    private func exerciseTransfer(in root: URL) async throws {
        let senderID = try await SelfIdentityProvider.shared.protocolIdentityDeviceId(allowCreate: true)
        let receiverID = UUID().uuidString
        let sessionID = UUID().uuidString
        let transcript = Data(repeating: 0x66, count: 32)
        let senderKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let receiverKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let sourceDirectory = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let senderRegistry = ClassicTransferSessionRegistry()
        let receiverRegistry = ClassicTransferSessionRegistry()
        // Each manager needs its own registry because both endpoints live in one process.
        func manager(for registry: ClassicTransferSessionRegistry, name: String) throws -> FileTransferManager {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name + "-" + sessionID))
            let resumeBase = root.appendingPathComponent(name + "-resume")
            try FileManager.default.createDirectory(at: resumeBase, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return FileTransferManager(
                historyStore: .init(location: .userDefaults(key: "history"), rootDirectoryName: name, defaults: defaults),
                resumeStore: .init(baseDirectory: resumeBase,
                                   partialDirectory: try XCTUnwrap(FileTransferDirectoryLayout.classicInboundPartialDirectory())),
                environment: .init(primaryConnections: { [] }, discoveryConnections: { [] }, sessionRegistry: registry,
                                   scanSettings: { (false, .standard) }, audioFiles: AudioOriginalFileTransferRegistry(),
                                   makeAudioStagingURL: { throw FixtureError.isolation })
            )
        }
        let sending = try manager(for: senderRegistry, name: "sender")
        let receiving = try manager(for: receiverRegistry, name: "receiver")
        receiving.setReceiveBaseDirectory(destination)
        let accepted = AcceptedConnections()
        listener.newConnectionHandler = { connection in
            Task { @MainActor in
                connection.start(queue: .main)
                accepted.tasks.append(Task {
                    defer { connection.cancel() }
                    try await receiving.receiveFile(from: connection, peerContext: .init(
                        declaredSenderDeviceId: senderID, endpointHostOrIP: "127.0.0.1", peerLabel: nil, transferId: "pending-metadata"))
                })
            }
        }
        listener.start(queue: .main)
        try await wait { if case .ready = listener.state { return true }; return false }
        let port = try XCTUnwrap(listener.port).rawValue
        func register(_ registry: ClassicTransferSessionRegistry, peer: String, role: HandshakeRole,
                      renewed: Bool = false) async throws -> ClassicTransferSessionRegistry.SessionLease {
            let initiating = role == .initiator
            let session = renewed ? sessionID + "-reconnected" : sessionID
            let digest = renewed ? Data(repeating: 0x67, count: 32) : transcript
            let a = renewed ? Data(SHA256.hash(data: senderKey)) : senderKey
            let b = renewed ? Data(SHA256.hash(data: receiverKey)) : receiverKey
            let capabilities = try ClassicTransferPeerCapabilities(acceptedCapabilities: [ClassicTransferApprovalContract.capability, "classic_resume"],
                sessionID: session, transcriptHash: digest)
            let keys = SessionKeys(sendKey: initiating ? a : b, receiveKey: initiating ? b : a,
                                   negotiatedSuite: .x25519Ed25519, role: role, transcriptHash: digest, sessionId: session)
            return await registry.upsertOwned(session: .init(
                sessionId: session, matchDeviceId: peer, resolvedPeerDeviceId: "id:" + peer.lowercased(),
                aliases: [], endpointHostOrIP: "127.0.0.1", capabilities: ["fileTransferPort=" + String(port), "classic_resume"],
                sessionKeys: keys, capabilityEvidence: capabilities, authenticatedFingerprint: String(repeating: initiating ? "a" : "b", count: 64)
            ))
        }
        let originalSenderLease = try await register(senderRegistry, peer: receiverID, role: .initiator)
        let originalReceiverLease = try await register(receiverRegistry, peer: senderID, role: .responder)
        let choices = await sending.authenticatedClassicRecipients()
        let recipient = try XCTUnwrap(choices.first)
        XCTAssertEqual(choices.count, 1)

        // An unusable file endpoint can be discarded before metadata is offered.
        // The CLI has already observed the transfer ID and binds every later event to it.
        let routedFile = sourceDirectory.appendingPathComponent("same-peer-second-endpoint.bin")
        let routedBytes = Data([0x4d, 0x31, 0x02])
        try routedBytes.write(to: routedFile)
        let staleRoute = FileTransferManager.ActivePeerRoute(
            deviceId: receiverID, deviceName: "Receiver", ipAddress: "127.0.0.1",
            port: Int(port), routeSource: "bonjour", liveEndpoint: .service(
                name: "Receiver", type: "_skybridge._tcp", domain: "local.", interface: nil)
        )
        let liveRoute = FileTransferManager.ActivePeerRoute(
            deviceId: receiverID, deviceName: "Receiver", ipAddress: "127.0.0.1",
            port: Int(port), routeSource: "authenticated-session"
        )
        var observedIDs: [String] = []
        let routedSend = Task {
            try await sending.sendFile(at: routedFile, over: [staleRoute, liveRoute]) {
                observedIDs.append($0.id)
            }
        }
        defer { routedSend.cancel() }
        let approvals = InboundFileTransferApprovalService.shared
        try await wait { approvals.pendingRequest?.fileName == routedFile.lastPathComponent }
        let offer = try XCTUnwrap(approvals.pendingRequest)
        XCTAssertEqual(observedIDs, [offer.transferId, offer.transferId])
        approvals.resolve(offer, decision: .allowOnce)
        try await routedSend.value
        try await XCTUnwrap(accepted.tasks.last).value
        XCTAssertEqual(sending.transferHistory.filter { $0.fileName == routedFile.lastPathComponent }.count, 1)
        XCTAssertTrue(try XCTUnwrap(sending.transferHistory.first { $0.id == offer.transferId }).receiverReceiptVerified)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(routedFile.lastPathComponent)), routedBytes)

        for (index, bytes) in [Data(), Data((0..<8096).map { UInt8(truncatingIfNeeded: $0) })].enumerated() {
            let filename = "selection-\(index).bin"
            let file = sourceDirectory.appendingPathComponent(filename)
            try bytes.write(to: file)
            let sendTask = Task { try await sending.sendFile(at: file, to: recipient) }
            defer { sendTask.cancel() }
            try await wait { approvals.pendingRequest != nil }
            let request = try XCTUnwrap(approvals.pendingRequest)
            guard request.fileName == filename, request.fileSize == Int64(bytes.count),
                  request.destinationDirectoryPath == destination.path || URL(fileURLWithPath: request.destinationDirectoryPath).resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
            else { throw FixtureError.unexpectedPrompt }
            approvals.resolve(request, decision: .allowOnce)
            try await sendTask.value
            try await XCTUnwrap(accepted.tasks.last).value
            let sent = try XCTUnwrap(sending.transferHistory.first(where: { $0.id == request.transferId }))
            let received = try XCTUnwrap(receiving.transferHistory.first(where: { $0.id == request.transferId }))
            XCTAssertEqual(sent.status, .completed)
            XCTAssertTrue(sent.receiverReceiptVerified)
            XCTAssertEqual(received.status, .completed)
            XCTAssertEqual(received.receiptDeliveryStatus, .delivered)
            let output = try Data(contentsOf: destination.appendingPathComponent(filename))
            XCTAssertEqual(output, bytes)
            XCTAssertEqual(sent.fileHash, SHA256.hash(data: output).map { String(format: "%02x", $0) }.joined())
        }
        let chunkSize = 64 * 1024
        let payload = Data((0..<(24 * chunkSize + 13)).map { UInt8(truncatingIfNeeded: $0 / 257) })
        let partialSource = sourceDirectory.appendingPathComponent("resume.bin")
        try payload.write(to: partialSource)
        sending.updateSettings(chunkSize: chunkSize, enableCompression: false, maxTransferSpeedBytesPerSecond: 512 * 1024,
                               automaticResumeEnabled: false)
        let attempt = FileTransferManager.OutboundFileAttempt()
        let interrupted = Task { try await sending.sendFile(at: partialSource, to: recipient, attempt: attempt) }
        try await wait { approvals.pendingRequest?.transferId == attempt.transferID }
        let request = try XCTUnwrap(approvals.pendingRequest)
        approvals.resolve(request, decision: .allowOnce)
        try await wait { (receiving.activeTransfers[attempt.transferID]?.transferredBytes ?? 0) >= Int64(2 * chunkSize) }
        // Retiring the authenticated control owner makes the sender close the real
        // data socket at the next frame. The receiver retains its own committed prefix.
        _ = await senderRegistry.remove(ifOwned: originalSenderLease)
        do {
            try await interrupted.value
            XCTFail("A retired sender owner must not finish.")
        } catch FileTransferError.secureSessionRequired {}
        let firstReceipt = await (try XCTUnwrap(accepted.tasks.last)).result
        if case .success = firstReceipt { XCTFail("The old data socket must terminate before commit.") }
        let recordStore = ClassicTransferResumeStore(baseDirectory: root.appendingPathComponent("receiver-resume"),
                                                    partialDirectory: try XCTUnwrap(FileTransferDirectoryLayout.classicInboundPartialDirectory()))
        let record = try await recordStore.load(transferID: attempt.transferID)
        let retained = try XCTUnwrap(record, "The receiver must persist its approved prefix before reconnecting: \(firstReceipt)")
        let offered = try XCTUnwrap(attempt.requestedResumeOffset)
        XCTAssertGreaterThan(offered, 0)
        XCTAssertLessThan(offered, Int64(payload.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("resume.bin").path))
        _ = await receiverRegistry.remove(ifOwned: originalReceiverLease)
        _ = try await register(senderRegistry, peer: receiverID, role: .initiator, renewed: true)
        _ = try await register(receiverRegistry, peer: senderID, role: .responder, renewed: true)
        let refreshed = await sending.authenticatedClassicRecipients()
        let renewed = try XCTUnwrap(refreshed.first)
        XCTAssertNotEqual(renewed.id, recipient.id)
        XCTAssertTrue(renewed.isSameAuthenticatedPeer(as: recipient))
        sending.updateSettings(chunkSize: 128 * 1024, enableCompression: true, maxTransferSpeedBytesPerSecond: 0)
        // The paused file must retain its initial content commitment even if a same-sized
        // replacement appears under the original path before the user reconnects.
        let openConnections = accepted.tasks.count
        var changed = payload
        changed[0] ^= 0xff
        try changed.write(to: partialSource)
        do {
            try await sending.sendFile(at: partialSource, to: renewed, attempt: attempt)
            XCTFail("A different source must not send a resume request.")
        } catch PreparedOutboundFileReadError.contentChanged {}
        XCTAssertEqual(accepted.tasks.count, openConnections)
        try payload.write(to: partialSource)
        try await sending.sendFile(at: partialSource, to: renewed, attempt: attempt)
        try await XCTUnwrap(accepted.tasks.last).value
        let offset = try XCTUnwrap(attempt.lastAcceptedOffset)
        XCTAssertGreaterThan(offset, 0)
        XCTAssertEqual(offset, min(offered, retained.resumeOffset))
        XCTAssertEqual(offset % Int64(chunkSize), 0)
        XCTAssertNil(approvals.pendingRequest)
        let finalRows = sending.transferHistory.filter { $0.id == request.transferId }
        XCTAssertEqual(finalRows.count, 1)
        XCTAssertEqual(finalRows.first?.status, .completed)
        XCTAssertEqual(finalRows.first?.receiverReceiptVerified, true)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("resume.bin")), payload)
        await sending.awaitHistoryPersistence()
        await receiving.awaitHistoryPersistence()
    }
}
#endif
