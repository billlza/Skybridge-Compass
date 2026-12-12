import CryptoKit
import CFNetwork
import os
import struct SkyBridgeProtocolCore.AudioAccountIdentity
import class SkyBridgeProtocolCore.AccountAudioAuthorization
import enum SkyBridgeProtocolCore.AudioMembershipError
import enum SkyBridgeProtocolCore.AudioMembershipLeaseFailure
import struct SkyBridgeProtocolCore.CrossNetworkFileTransferMessage
import XCTest
@testable import SkyBridgeCompass_iOS

@available(iOS 17.0, *)
final class WebRTCRemoteMediaAdmissionStateTests: XCTestCase {
    func testFileChunkQueuesWholeRecordAfterAdmissionWithoutWaitingInsidePartialFrame() async throws {
        struct Full: Error {}
        let record = Data((0..<87_641).map { UInt8(truncatingIfNeeded: $0) })
        var fragments = [Data]()
        var capacityChecks = 0
        try await WebRTCSession.enqueueFramedRecord(
            record, fragmentBytes: 8192, isFileChunk: true,
            waitForCapacity: {
                capacityChecks += 1
                if fragments.count >= 4 { throw Full() }
            },
            sendFragment: { fragments.append($0) },
            onFailure: { _, _, _ in XCTFail("Admitted file record was abandoned") }
        )
        XCTAssertEqual(capacityChecks, 1)
        XCTAssertEqual(fragments.map(\.count).max(), 8192)
        XCTAssertEqual(fragments.reduce(into: Data()) { $0.append($1) }, record)
    }

    func testFileFrameReportsExactOwnershipOnStallWriteFailureAndOverBudgetRecord() async throws {
        struct Full: Error {}
        for (bytes, firstCheckFails, expectedQueued) in [(87_641, true, 0), (87_641, false, 32_768), (131_073, false, 8192)] {
            var submitted = 0
            var failedAt: Int?
            do {
                try await WebRTCSession.enqueueFramedRecord(
                    Data(repeating: 1, count: bytes), fragmentBytes: 8192, isFileChunk: true,
                    waitForCapacity: { if firstCheckFails || submitted > 0 { throw Full() } },
                    sendFragment: { if submitted == 32_768 { throw Full() }; submitted += $0.count },
                    onFailure: { queued, total, _ in failedAt = queued; XCTAssertEqual(total, bytes) }
                )
                XCTFail("Expected the original queue or write error")
            } catch is Full {}
            XCTAssertEqual(failedAt, expectedQueued)
            XCTAssertEqual(submitted, expectedQueued)
        }
    }

    func testTracksAreDisabledUntilExactStreamAdmissionAndRevocationDisablesThemAgain() {
        var state = WebRTCRemoteMediaAdmissionState()
        XCTAssertFalse(state.videoEnabled)
        XCTAssertFalse(state.audioEnabled)

        XCTAssertTrue(state.setVideoEnabled(true))
        XCTAssertTrue(state.setAudioEnabled(true))
        XCTAssertTrue(state.videoEnabled)
        XCTAssertTrue(state.audioEnabled)

        XCTAssertTrue(state.setVideoEnabled(false))
        XCTAssertTrue(state.setAudioEnabled(false))
        XCTAssertFalse(state.videoEnabled)
        XCTAssertFalse(state.audioEnabled)
    }

    func testReplacementTracksInheritCurrentAdmissionAndCloseCannotReopenMedia() {
        var state = WebRTCRemoteMediaAdmissionState()
        XCTAssertTrue(state.setVideoEnabled(true))
        XCTAssertTrue(state.setAudioEnabled(true))

        let replacementVideoEnabled = state.videoEnabled
        let replacementAudioEnabled = state.audioEnabled
        XCTAssertTrue(replacementVideoEnabled)
        XCTAssertTrue(replacementAudioEnabled)

        state.close()
        XCTAssertTrue(state.isClosed)
        XCTAssertFalse(state.videoEnabled)
        XCTAssertFalse(state.audioEnabled)
        XCTAssertFalse(state.setVideoEnabled(true))
        XCTAssertFalse(state.setAudioEnabled(true))
        XCTAssertFalse(state.videoEnabled)
        XCTAssertFalse(state.audioEnabled)
    }

    func testSessionWiresEveryNewOrReplacementTrackThroughTheAdmissionState() throws {
        let source = try String(
            contentsOfFile: repositoryRoot()
                .appendingPathComponent(
                    "SkyBridgeCompassiOS/Sources/Core/RemoteConnection/WebRTC/WebRTCSession.swift"
                )
                .path,
            encoding: .utf8
        )

        XCTAssertFalse(source.contains("remoteVideoAdmissionEnabled"))
        XCTAssertFalse(source.contains("remoteAudioAdmissionEnabled"))
        XCTAssertTrue(source.contains("track.isEnabled = remoteMediaAdmission.videoEnabled"))
        XCTAssertEqual(
            source.components(separatedBy: "track?.isEnabled = self.remoteMediaAdmission.audioEnabled").count - 1,
            2
        )
        XCTAssertTrue(source.contains("audioTransceiver.receiver.track?.isEnabled = remoteMediaAdmission.audioEnabled"))
        XCTAssertTrue(source.contains("remoteMediaAdmission.close()"))
    }

    private func repositoryRoot() -> URL {
        var current = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(
            atPath: current.appendingPathComponent("project.yml").path
        ) {
            let parent = current.deletingLastPathComponent()
            precondition(parent.path != current.path, "Could not locate repository root")
            current = parent
        }
        return current
    }
}

@available(iOS 17.0, *)
final class WebRTCSignalingFaultInjectionTests: XCTestCase {
    @MainActor
    func testAuthenticatedKeysBelongToTheRoomIncarnationWithAnIndependentWireID() {
        let room = "signaling-room"
        let session = makeFileTransferOwnerSession(sessionID: room)
        let keys = SessionKeys(sendKey: Data(repeating: 1, count: 32), receiveKey: Data(repeating: 2, count: 32),
                               negotiatedSuite: .qperiaptABI2PolicyBound, role: .responder,
                               transcriptHash: Data(repeating: 3, count: 32))
        typealias Owner = CrossNetworkWebRTCManager.SessionIncarnation
        let owner = Owner(sessionId: room, sessionObjectIdentifier: ObjectIdentifier(session), lifecycleEpoch: 7)
        let replacement = Owner(sessionId: room, sessionObjectIdentifier: ObjectIdentifier(session), lifecycleEpoch: 8)
        XCTAssertNotEqual(room, keys.sessionId)
        XCTAssertEqual(owner.authenticatedKeys(keys, installedFor: owner, roomID: room)?.sessionId, keys.sessionId)
        XCTAssertNil(owner.authenticatedKeys(keys, installedFor: owner, roomID: keys.sessionId))
        XCTAssertNil(replacement.authenticatedKeys(keys, installedFor: owner, roomID: room))
        XCTAssertNil(owner.authenticatedKeys(keys, installedFor: nil, roomID: room))
    }

    @MainActor
    func testFileTransferOwnerRejectsSameSessionIDReplacement() {
        let sessionID = "ios-file-owner-replacement"
        let sessionA = makeFileTransferOwnerSession(sessionID: sessionID)
        let sessionB = makeFileTransferOwnerSession(sessionID: sessionID)
        let keys = makeFileTransferOwnerKeys(sessionID: sessionID, byte: 0x31)
        let lifecycleToken = UUID()
        let ownerA = CrossNetworkWebRTCManager.WebRTCFileTransferOperationOwner(
            sessionID: sessionID,
            session: sessionA,
            lifecycleEpoch: 7,
            fileTransferLifecycleToken: lifecycleToken,
            keys: keys
        )
        let ownerB = CrossNetworkWebRTCManager.WebRTCFileTransferOperationOwner(
            sessionID: sessionID,
            session: sessionB,
            lifecycleEpoch: 8,
            fileTransferLifecycleToken: UUID(),
            keys: keys
        )

        XCTAssertFalse(
            CrossNetworkWebRTCManager.isSameWebRTCFileTransferOperationOwner(
                ownerA,
                ownerB
            )
        )
    }

    @MainActor
    func testFileTransferOwnerRejectsOldAcknowledgementAfterSameSessionRekey() {
        let sessionID = "ios-file-owner-rekey"
        let session = makeFileTransferOwnerSession(sessionID: sessionID)
        let lifecycleToken = UUID()
        let ownerBeforeRekey = CrossNetworkWebRTCManager.WebRTCFileTransferOperationOwner(
            sessionID: sessionID,
            session: session,
            lifecycleEpoch: 11,
            fileTransferLifecycleToken: lifecycleToken,
            keys: makeFileTransferOwnerKeys(sessionID: sessionID, byte: 0x41)
        )
        let ownerAfterRekey = CrossNetworkWebRTCManager.WebRTCFileTransferOperationOwner(
            sessionID: sessionID,
            session: session,
            lifecycleEpoch: 11,
            fileTransferLifecycleToken: lifecycleToken,
            keys: makeFileTransferOwnerKeys(sessionID: sessionID, byte: 0x42)
        )

        XCTAssertFalse(
            CrossNetworkWebRTCManager.isSameWebRTCFileTransferOperationOwner(
                ownerBeforeRekey,
                ownerAfterRekey
            )
        )
    }

    func testFileTransferPresentationTokenCASPreventsStaleARemovingB() {
        let tokenA = UUID()
        let tokenB = UUID()

        XCTAssertFalse(
            WebRTCOutboundPresentationOwnershipPolicy.owns(
                currentToken: tokenB,
                expectedToken: tokenA
            )
        )
        XCTAssertTrue(
            WebRTCOutboundPresentationOwnershipPolicy.owns(
                currentToken: tokenB,
                expectedToken: tokenB
            )
        )
    }

    private func makeFileTransferOwnerSession(sessionID: String) -> WebRTCSession {
        WebRTCSession(
            sessionId: sessionID,
            localDeviceId: "ios-file-owner-local",
            role: .answerer,
            ice: .init(
                stunURL: "stun:127.0.0.1:3478",
                turnURLs: [],
                turnUsername: "",
                turnPassword: ""
            )
        )
    }

    private func makeFileTransferOwnerKeys(sessionID: String, byte: UInt8) -> SessionKeys {
        SessionKeys(
            sendKey: Data(repeating: byte, count: 32),
            receiveKey: Data(repeating: byte &+ 1, count: 32),
            negotiatedSuite: .x25519Ed25519,
            role: .responder,
            transcriptHash: Data(repeating: byte &+ 2, count: 32),
            sessionId: sessionID
        )
    }

    func testSignalServerRejectedDescriptionRedactsResponseBody() {
        let error = SignalServerClientCompat.ClientError.serverRejected(
            503,
            #"{"error":"session_inactive","message":"session-token-secret","sessionToken":"abc"}"#
        )
        let description = error.localizedDescription

        XCTAssertTrue(description.contains("503"))
        XCTAssertTrue(description.contains("<redacted-server-error-body>"))
        XCTAssertFalse(description.contains("session_inactive"))
        XCTAssertFalse(description.contains("session-token-secret"))
        XCTAssertFalse(description.contains("sessionToken"))
    }

    func testAuthenticatedRequestUsesBearerAndTenantFromOneSessionSnapshot() async throws {
        AuthenticatedRequestURLProtocol.reset()
        let firstToken = try makeAuthTestJWT(
            subject: "user-a",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let secondToken = try makeAuthTestJWT(
            subject: "user-b",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let sessionLoader = SequentialAuthSessionLoader(
            sessions: [
                makeAuthTestSession(token: firstToken, userID: "user-a", tenantID: "tenant-a"),
                makeAuthTestSession(token: secondToken, userID: "user-b", tenantID: "tenant-b")
            ]
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await sessionLoader.load() },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())

        let sessionLoadCount = await sessionLoader.loadCount()
        XCTAssertEqual(sessionLoadCount, 1)
        let request = try XCTUnwrap(AuthenticatedRequestURLProtocol.requests().first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(firstToken)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-a")
    }

    func testOwnedSessionResolverSuppliesTheOnlyCredentialSourceForAccountGET() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-a", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-a")
        let intent = IOSAuthenticationIntent()
        let dependencies = ownerOnlyAuthenticationDependencies {
            .init(session: session, requireCurrent: { try intent.requireCurrent() })
        }
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        let snapshot = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
        XCTAssertEqual(snapshot.accountScope, "tenant-a/user-123")
        let requests = AuthenticatedRequestURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-a")
    }

    func testOwnedResolverFailureCannotFallbackToPersistedCredentials() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let dependencies = ownerOnlyAuthenticationDependencies { throw IOSAuthenticationSessionError.changed }
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        do { _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding()); XCTFail("Owner failure bypassed") }
        catch { XCTAssertEqual(error as? IOSAuthenticationSessionError, .changed) }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
    }

    func testOwnedSessionRevokedBeforeSubmissionSendsNoHTTP() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-a", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-a")
        let intent = IOSAuthenticationIntent(); intent.invalidate()
        let dependencies = ownerOnlyAuthenticationDependencies {
            .init(session: session, requireCurrent: { try intent.requireCurrent() })
        }
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        do { _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding()); XCTFail("Revoked owner sent request") }
        catch { XCTAssertEqual(error as? IOSAuthenticationSessionError, .changed) }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
    }

    func testOwnedSessionRevokedDuringHTTPRejectsTheCompletedRegistryResponse() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-a", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-a")
        let intent = IOSAuthenticationIntent()
        let dependencies = ownerOnlyAuthenticationDependencies {
            .init(session: session, requireCurrent: {
                // The URLProtocol records the request before delivering its 200
                // response. This deterministically revokes only after submission.
                if !AuthenticatedRequestURLProtocol.requests().isEmpty { intent.invalidate() }
                try intent.requireCurrent()
            })
        }
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        do { _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding()); XCTFail("Late registry response escaped") }
        catch { XCTAssertEqual(error as? IOSAuthenticationSessionError, .changed) }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 1)
    }

    func testOwnedResolverCannotIssueFreshMembershipWithExpiredBearer() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-a", expiration: 1)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-a")
        let dependencies = ownerOnlyAuthenticationDependencies { .init(session: session, requireCurrent: {}) }
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        do { _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding()); XCTFail("Expired bearer used") }
        catch {
            guard case SignalServerClientCompat.ClientError.expiredAuthentication = error else {
                return XCTFail("Unexpected expired-bearer failure: \(error)")
            }
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
    }

    func testOwnedSessionFailuresKeepStorageBusyAndSignedOutDistinct() {
        XCTAssertEqual(SignalServerClientCompat.presenceFailure(for: IOSAuthenticationSessionError.missing), .notAuthenticated)
        XCTAssertEqual(SignalServerClientCompat.presenceFailure(for: IOSAuthenticationSessionError.changed), .notAuthenticated)
        XCTAssertEqual(SignalServerClientCompat.presenceFailure(for: IOSAuthenticationSessionError.publicationInProgress),
                       .localAuthenticationUnavailable(code: "authentication_update_in_progress"))
        XCTAssertEqual(SignalServerClientCompat.presenceFailure(for: KeychainError.unexpectedError(-50)),
                       .localAuthenticationUnavailable(code: "authentication_storage_unavailable"))
    }

    private func ownerOnlyAuthenticationDependencies(
        _ resolve: @escaping @Sendable () async throws -> SignalServerClientCompat.ResolvedAuthenticationSession
    ) -> SignalServerClientCompat.AuthenticationDependencies {
        .init(accessTokenOverride: { "" }, tenantIDOverride: { "" },
              loadPersistedSession: { throw AuthRequestTestError.unexpectedRefresh },
              refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
              validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
              replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh },
              resolveSession: resolve)
    }

    func testFrozenAccountRequestUsesOnlyCapturedAuthorityBearerAndTenant() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent(), epoch = AccountAudioAuthorization()
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example:8443",
                                               tenantID: "tenant-frozen", userID: "user-123")
        let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
            authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
            audioAuthorization: epoch)
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession,
            authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
            frozenAccountRequest: frozen)

        let snapshot = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())

        let requests = AuthenticatedRequestURLProtocol.requests()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.scheme, "https")
        XCTAssertEqual(request.url?.host, "frozen-audio.example")
        XCTAssertEqual(request.url?.port, 8443)
        XCTAssertEqual(request.url?.path, "/api/devices/list")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-frozen")
        XCTAssertEqual(snapshot.accountScope, "tenant-frozen/user-123")
        XCTAssertEqual(AuthenticatedRequestURLProtocol.deliveredCompleteBodyCount(), 1)
        XCTAssertTrue(probe.calls.isEmpty, "Frozen requests must not even read another credential source")
        XCTAssertTrue(epoch.isCurrent)
    }

    func testFrozenAccountRequestRejectsTenantOrUserScopeMismatchBeforeHTTP() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent()
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        for (tenant, user) in [("other-tenant", "user-123"), ("tenant-frozen", "other-user")] {
            let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
                                                   tenantID: tenant, userID: user)
            do {
                let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
                    authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
                    audioAuthorization: AccountAudioAuthorization())
                let client = SignalServerClientCompat(urlSession: urlSession,
                    authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
                    frozenAccountRequest: frozen)
                _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
                XCTFail("Mismatching frozen account reached HTTP: \(tenant)/\(user)")
            } catch {
                XCTAssertEqual(error as? AudioMembershipError, .scopeMismatch)
            }
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testFrozenAudioEpochRevokedAfterCapturePreventsHTTPSubmission() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent(), epoch = AccountAudioAuthorization()
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
                                               tenantID: "tenant-frozen", userID: "user-123")
        let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
            authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
            audioAuthorization: epoch)
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession,
            authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
            frozenAccountRequest: frozen)
        epoch.revoke()

        do {
            _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
            XCTFail("A frozen value revived a revoked audio epoch")
        } catch {
            XCTAssertEqual(error as? AudioMembershipLeaseFailure, .accountChanged)
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
        XCTAssertTrue(probe.calls.isEmpty)
        XCTAssertTrue(intent.isCurrent, "Only audio authority was revoked in this case")
    }

    func testFrozenAudioEpochRevokedAtCompletedHTTPBoundaryRejectsRegistryResponse() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent(), epoch = AccountAudioAuthorization()
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
                                               tenantID: "tenant-frozen", userID: "user-123")
        let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
            authentication: .init(session: session, requireCurrent: {
                // The marker is set only after URLProtocol hands over the entire
                // response body. This validation next runs after boundedResponse
                // has consumed EOF; merely starting a request cannot revoke here.
                if AuthenticatedRequestURLProtocol.deliveredCompleteBodyCount() == 1 { epoch.revoke() }
                try intent.requireCurrent()
            }), audioAuthorization: epoch)
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession,
            authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
            frozenAccountRequest: frozen)

        do {
            _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
            XCTFail("A completed HTTP response escaped its revoked audio epoch")
        } catch {
            XCTAssertEqual(error as? AudioMembershipLeaseFailure, .accountChanged)
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 1)
        XCTAssertEqual(AuthenticatedRequestURLProtocol.deliveredCompleteBodyCount(), 1)
        XCTAssertFalse(epoch.isCurrent)
        XCTAssertTrue(intent.isCurrent)
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testFrozenAccountRequestRejectsExpiredBearerWithoutRefreshingOrSendingHTTP() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 1)
        let session = makeAuthTestSession(token: token, refreshToken: "must-not-refresh",
                                          userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent()
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
                                               tenantID: "tenant-frozen", userID: "user-123")
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        do {
            let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
                authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
                audioAuthorization: AccountAudioAuthorization())
            let client = SignalServerClientCompat(urlSession: urlSession,
                authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
                frozenAccountRequest: frozen)
            _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
            XCTFail("An expired frozen bearer was refreshed or submitted")
        } catch {
            guard case SignalServerClientCompat.ClientError.expiredAuthentication = error else {
                return XCTFail("Unexpected expired frozen bearer error: \(error)")
            }
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testMalformedBearerExpiryIsNeverClassifiedAsNaturalExpiration() throws {
        func segment(_ object: [String: Any]) throws -> String {
            try JSONSerialization.data(withJSONObject: object).base64EncodedString()
                .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
        }
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
            tenantID: "tenant-frozen", userID: "user-123")
        for expiry in [nil, "not-a-time", NSNull()] as [Any?] {
            var claims: [String: Any] = ["sub": "user-123", "app_metadata": ["tenant_id": "tenant-frozen"]]
            if let expiry { claims["exp"] = expiry }
            let token = try segment(["alg": "ES256"]) + "." + segment(claims) + ".AQID"
            let session = makeAuthTestSession(token: token, refreshToken: nil,
                userID: "user-123", tenantID: "tenant-frozen")
            XCTAssertThrowsError(try SignalServerClientCompat.FrozenAccountRequest(account: account,
                authentication: .init(session: session, requireCurrent: {}),
                audioAuthorization: AccountAudioAuthorization())) { error in
                guard case SignalServerClientCompat.ClientError.invalidAuthenticationClaims = error else {
                    return XCTFail("Malformed expiry misclassified: \(error)")
                }
            }
        }
    }

    func testFrozenAccountRequestRejectsNonHTTPSAndAmbiguousAuthoritiesBeforeHTTP() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent()
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let authorities = ["http://127.0.0.1:50978", "http://frozen-audio.example", "/relative",
                           "https:///", "https://user:password@frozen-audio.example",
                           "https://frozen-audio.example?other=account", "https://frozen-audio.example#fragment"]
        for authority in authorities {
            let account = try AudioAccountIdentity(authority: authority, tenantID: "tenant-frozen", userID: "user-123")
            do {
                let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
                    authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
                    audioAuthorization: AccountAudioAuthorization())
                let client = SignalServerClientCompat(urlSession: urlSession,
                    authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
                    frozenAccountRequest: frozen)
                _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
                XCTFail("Invalid frozen authority reached HTTP: \(authority)")
            } catch {
                guard case SignalServerClientCompat.ClientError.invalidBaseURL = error else {
                    XCTFail("Unexpected authority error for \(authority): \(error)")
                    continue
                }
            }
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testFrozenRequestWithoutAudioEpochStillRejectsEndedAuthenticationOwner() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-frozen", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-frozen")
        let intent = IOSAuthenticationIntent()
        let account = try AudioAccountIdentity(authority: "https://frozen-audio.example",
                                               tenantID: "tenant-frozen", userID: "user-123")
        let frozen = try SignalServerClientCompat.FrozenAccountRequest(account: account,
            authentication: .init(session: session, requireCurrent: { try intent.requireCurrent() }),
            audioAuthorization: nil)
        let probe = FrozenAuthenticationDependencyProbe()
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession,
            authenticationDependencies: try frozenUnusedAuthenticationDependencies(probe),
            frozenAccountRequest: frozen)
        intent.invalidate()

        do {
            _ = try await client.listAccountDevices(binding: makeAuthTestProtocolBinding())
            XCTFail("An ended account owner was bypassed when audio authorization was omitted")
        } catch {
            XCTAssertEqual(error as? IOSAuthenticationSessionError, .changed)
        }
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 0)
        XCTAssertTrue(probe.calls.isEmpty)
    }

    func testAccountDeviceGETCarriesVersionHeadersAndTheExactAuthenticatedBinding() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(subject: "user-123", tenantID: "tenant-a", expiration: 4_102_444_800)
        let session = makeAuthTestSession(token: token, userID: "user-123", tenantID: "tenant-a")
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" }, tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(urlSession: urlSession, authenticationDependencies: dependencies)
        let binding = try makeAuthTestProtocolBinding()
        let snapshot = try await client.listAccountDevices(binding: binding)
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 1)
        let request = try XCTUnwrap(AuthenticatedRequestURLProtocol.requests().first)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-a")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Client-Version"),
                       try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Protocol-Version"), "1")
        XCTAssertEqual(snapshot.callerDeviceId, binding.deviceId)
        let record = try XCTUnwrap(snapshot.devices.first)
        XCTAssertTrue(record.isCaller)
        XCTAssertEqual(record.protocolPublicKeyFingerprint, binding.protocolPublicKeyFingerprint)
    }

    func testRegisterCurrentDeviceBindsTheExactAuthenticatedAuthority() async throws {
        AuthenticatedRequestURLProtocol.reset()
        let token = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let substitutedToken = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let sessionLoader = SequentialAuthSessionLoader(
            sessions: [
                makeAuthTestSession(
                    token: token,
                    userID: "user-123",
                    tenantID: "tenant-a"
                ),
                makeAuthTestSession(
                    token: substitutedToken,
                    userID: "user-456",
                    tenantID: "tenant-b"
                )
            ]
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await sessionLoader.load() },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let binding = try makeAuthTestProtocolBinding()

        let registered = try await client.registerCurrentDevice(
            binding: binding,
            deviceName: "Test iPad",
            expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                tenantID: "tenant-a",
                userID: "user-123"
            )
        )

        XCTAssertEqual(registered.tenantID, "tenant-a")
        XCTAssertEqual(registered.userID, "user-123")
        XCTAssertEqual(registered.deviceID, binding.deviceId)
        XCTAssertEqual(registered.protocolSigningAlgorithm, binding.protocolSigningAlgorithm)
        XCTAssertEqual(
            registered.protocolPublicKeyFingerprint,
            binding.protocolPublicKeyFingerprint
        )
        XCTAssertEqual(registered.status, "active")
        XCTAssertTrue(registered.activated)
        let sessionLoadCount = await sessionLoader.loadCount()
        XCTAssertEqual(sessionLoadCount, 1)
        let request = try XCTUnwrap(AuthenticatedRequestURLProtocol.requests().last)
        XCTAssertEqual(request.url?.path, "/api/devices/register-current")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-a")
        let requestBody = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: requestBody) as? [String: Any]
        )
        XCTAssertEqual(object["deviceId"] as? String, binding.deviceId)
        XCTAssertEqual(
            object["protocolSigningAlgorithm"] as? String,
            binding.protocolSigningAlgorithm.rawValue
        )
        XCTAssertEqual(
            object["protocolPublicKeyFingerprint"] as? String,
            binding.protocolPublicKeyFingerprint
        )
        XCTAssertEqual(object["deviceName"] as? String, "Test iPad")
    }

    func testRegisterCurrentDeviceRejectsAResponseAuthoritySubstitution() async throws {
        AuthenticatedRequestURLProtocol.reset()
        AuthenticatedRequestURLProtocol.setRegistrationFingerprintOverride(
            String(repeating: "0", count: 64)
        )
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-123",
            tenantID: "tenant-a"
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        do {
            _ = try await client.registerCurrentDevice(
                binding: makeAuthTestProtocolBinding(),
                deviceName: "Test iPad",
                expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                    tenantID: "tenant-a",
                    userID: "user-123"
                )
            )
            XCTFail("A substituted registration authority must fail closed")
        } catch SignalServerClientCompat.ClientError.malformedResponse(let reason) {
            XCTAssertTrue(reason.contains("changed the authenticated authority"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRegisterCurrentDeviceRejectsScopeChangeBeforeNetworkRequest() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        do {
            _ = try await client.registerCurrentDevice(
                binding: makeAuthTestProtocolBinding(),
                deviceName: "Test iPad",
                expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                    tenantID: "tenant-a",
                    userID: "user-123"
                )
            )
            XCTFail("A changed authentication scope must fail before sending a request")
        } catch SignalServerClientCompat.ClientError.authenticationSessionChanged {
            XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIdentityRotationChallengeRejectsScopeChangeBeforeNetworkRequest() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let oldIdentity = try makeAuthTestProtocolBinding()
        let newIdentity = try ProtocolIdentityBindingCompat(
            deviceId: oldIdentity.deviceId,
            protocolSigningAlgorithm: .ed25519,
            protocolPublicKeyBytes: Data(repeating: 0x5A, count: 32)
        )

        do {
            _ = try await client.requestIdentityRotationChallenge(
                oldIdentity: oldIdentity,
                newIdentity: newIdentity,
                idempotencyKey: UUID().uuidString.lowercased(),
                expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                    tenantID: "tenant-a",
                    userID: "user-123"
                )
            )
            XCTFail("A changed rotation scope must fail before sending a request")
        } catch SignalServerClientCompat.ClientError.authenticationSessionChanged {
            XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIdentityRotationChallengeRejectsResponseScopeSubstitution() async throws {
        AuthenticatedRequestURLProtocol.reset()
        AuthenticatedRequestURLProtocol.setRotationChallengeScopeOverride(
            tenantID: "tenant-b",
            userID: "user-456"
        )
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-123",
            tenantID: "tenant-a"
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let oldIdentity = try makeAuthTestProtocolBinding()
        let newIdentity = try ProtocolIdentityBindingCompat(
            deviceId: oldIdentity.deviceId,
            protocolSigningAlgorithm: .ed25519,
            protocolPublicKeyBytes: Data(repeating: 0x5A, count: 32)
        )

        do {
            _ = try await client.requestIdentityRotationChallenge(
                oldIdentity: oldIdentity,
                newIdentity: newIdentity,
                idempotencyKey: UUID().uuidString.lowercased(),
                expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                    tenantID: "tenant-a",
                    userID: "user-123"
                )
            )
            XCTFail("A substituted response scope must fail before transcript signing")
        } catch SignalServerClientCompat.ClientError.malformedResponse(let reason) {
            XCTAssertTrue(reason.contains("changed the requested authority"))
            XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 1)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIdentityRotationCommitRejectsScopeChangeBeforeNetworkRequest() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { session },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let oldIdentity = try makeAuthTestProtocolBinding()
        let newIdentity = try ProtocolIdentityBindingCompat(
            deviceId: oldIdentity.deviceId,
            protocolSigningAlgorithm: .ed25519,
            protocolPublicKeyBytes: Data(repeating: 0x5A, count: 32)
        )
        let transcript = try DeviceIdentityRotationTranscriptCompat(
            rotationID: UUID().uuidString.lowercased(),
            nonce: Data(repeating: 0xC3, count: 32),
            expiresAtMilliseconds: 4_102_444_800_000,
            tenantID: "tenant-a",
            userID: "user-123",
            deviceID: oldIdentity.deviceId,
            oldGeneration: 7,
            oldIdentity: oldIdentity,
            newIdentity: newIdentity
        )
        let challenge = try SignalServerClientCompat.IdentityRotationChallenge(
            transcript: transcript,
            issuedAtMilliseconds: 2_000_000_000_000,
            clientVersion: "1.0.0",
            protocolVersion: "1"
        )

        do {
            _ = try await client.commitIdentityRotation(
                challenge: challenge,
                oldSignature: Data(repeating: 0x11, count: 64),
                newSignature: Data(repeating: 0x22, count: 64),
                expectedScope: SignalServerClientCompat.IdentityRotationAuthenticationScope(
                    tenantID: "tenant-a",
                    userID: "user-123"
                )
            )
            XCTFail("A changed commit scope must fail before sending a request")
        } catch SignalServerClientCompat.ClientError.authenticationSessionChanged {
            XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testActivationCoordinatorRegistersOnceAndInvalidatesOnPrincipalChange() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-123",
            tenantID: "tenant-a"
        )
        let replacementToken = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let replacementSession = makeAuthTestSession(
            token: replacementToken,
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let repository = AuthSessionRepositoryProbe(session: session)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let binding = try makeAuthTestProtocolBinding()
        var recoveryCount = 0
        let coordinator = IOSCurrentPathDeviceActivationCoordinator(
            signalServer: client,
            recoverPendingRotation: {
                recoveryCount += 1
                return false
            },
            loadBinding: { binding },
            deviceName: { "Test iPad" }
        )

        let principalA = CurrentPathAuthenticationPrincipal(
            userID: "user-123",
            tenantID: "tenant-a"
        )
        let firstActivation = try await coordinator.activateCurrentIdentityIfNeeded(
            authenticationPrincipal: principalA
        )
        let repeatedActivation = try await coordinator.activateCurrentIdentityIfNeeded(
            authenticationPrincipal: principalA
        )
        XCTAssertTrue(firstActivation)
        XCTAssertFalse(repeatedActivation)
        XCTAssertEqual(recoveryCount, 2)
        XCTAssertEqual(
            AuthenticatedRequestURLProtocol.requests().filter {
                $0.url?.path == "/api/devices/register-current"
            }.count,
            1
        )

        await coordinator.syncIfNeeded(authenticationPrincipal: principalA)
        XCTAssertEqual(
            AuthenticatedRequestURLProtocol.requests().filter {
                $0.url?.path == "/api/devices/register-current"
            }.count,
            1
        )

        let didReplaceSession = await repository.replace(
            expected: session,
            with: replacementSession
        )
        XCTAssertTrue(didReplaceSession)
        AuthenticatedRequestURLProtocol.setRegistrationUserIDOverride("user-456")
        await coordinator.syncIfNeeded(
            authenticationPrincipal: CurrentPathAuthenticationPrincipal(
                userID: "user-456",
                tenantID: "tenant-b"
            )
        )
        XCTAssertEqual(
            AuthenticatedRequestURLProtocol.requests().filter {
                $0.url?.path == "/api/devices/register-current"
            }.count,
            2
        )
        let replacementRequest = try XCTUnwrap(
            AuthenticatedRequestURLProtocol.requests().last
        )
        XCTAssertEqual(
            replacementRequest.value(forHTTPHeaderField: "Authorization"),
            "Bearer \(replacementToken)"
        )
        XCTAssertEqual(
            replacementRequest.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"),
            "tenant-b"
        )
    }

    @MainActor
    func testActivationCoordinatorWaitsForCancelledPrincipalTaskBeforeReregistering() async throws {
        AuthenticatedRequestURLProtocol.reset()
        AuthenticatedRequestURLProtocol.blockNextRegistration()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let token = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-a",
            expiration: 4_102_444_800
        )
        let session = makeAuthTestSession(
            token: token,
            userID: "user-123",
            tenantID: "tenant-a"
        )
        let replacementToken = try makeAuthTestJWT(
            subject: "user-456",
            tenantID: "tenant-b",
            expiration: 4_102_444_800
        )
        let replacementSession = makeAuthTestSession(
            token: replacementToken,
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let repository = AuthSessionRepositoryProbe(session: session)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let coordinator = IOSCurrentPathDeviceActivationCoordinator(
            signalServer: SignalServerClientCompat(
                urlSession: urlSession,
                authenticationDependencies: dependencies
            ),
            recoverPendingRotation: { false },
            loadBinding: { try makeAuthTestProtocolBinding() },
            deviceName: { "Test iPad" }
        )

        let first = Task { @MainActor in
            await coordinator.syncIfNeeded(
                authenticationPrincipal: CurrentPathAuthenticationPrincipal(
                    userID: "user-123",
                    tenantID: "tenant-a"
                )
            )
        }
        defer { first.cancel() }
        try await waitForAuthenticatedRegistrationRequestCount(1)

        let didReplaceSession = await repository.replace(
            expected: session,
            with: replacementSession
        )
        XCTAssertTrue(didReplaceSession)
        AuthenticatedRequestURLProtocol.setRegistrationUserIDOverride("user-456")
        let replacementPrincipal = CurrentPathAuthenticationPrincipal(
            userID: "user-456",
            tenantID: "tenant-b"
        )
        let second = Task { @MainActor in
            await coordinator.syncIfNeeded(
                authenticationPrincipal: replacementPrincipal
            )
        }
        let third = Task { @MainActor in
            await coordinator.syncIfNeeded(
                authenticationPrincipal: replacementPrincipal
            )
        }
        await second.value
        await third.value
        await first.value

        XCTAssertEqual(AuthenticatedRequestURLProtocol.blockedRegistrationStopCount(), 1)
        XCTAssertEqual(
            AuthenticatedRequestURLProtocol.requests().filter {
                $0.url?.path == "/api/devices/register-current"
            }.count,
            2
        )
        XCTAssertEqual(
            AuthenticatedRequestURLProtocol.recordedRegistrationEvents(),
            [
                "start:tenant-a",
                "stop:tenant-a",
                "start:tenant-b",
                "finish:tenant-b"
            ]
        )
    }

    @MainActor
    func testAuthorityReadinessGateCoalescesConcurrentRecovery() async throws {
        let probe = BlockingAuthorityRecoveryProbe()
        let gate = IOSCurrentPathAuthorityReadinessGate(
            recoverPendingRotation: { await probe.recover() }
        )
        let first = Task { @MainActor in try await gate.ensureReady() }
        let second = Task { @MainActor in try await gate.ensureReady() }
        defer {
            first.cancel()
            second.cancel()
        }

        try await waitForAuthorityRecoveryCount(1, probe: probe)
        let countBeforeRelease = await probe.recoveryCount()
        XCTAssertEqual(countBeforeRelease, 1)
        await probe.release()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        let finalCount = await probe.recoveryCount()
        XCTAssertEqual(finalCount, 1)
    }

    @MainActor
    private func waitForAuthenticatedRegistrationRequestCount(
        _ expectedCount: Int
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while AuthenticatedRequestURLProtocol.requests().filter({
            $0.url?.path == "/api/devices/register-current"
        }).count < expectedCount {
            guard clock.now < deadline else {
                throw AuthRequestTestError.timedOutWaitingForRegistrationRequest
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func waitForAuthorityRecoveryCount(
        _ expectedCount: Int,
        probe: BlockingAuthorityRecoveryProbe
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while await probe.recoveryCount() < expectedCount {
            guard clock.now < deadline else {
                throw AuthRequestTestError.timedOutWaitingForAuthorityRecovery
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testConcurrentAuthenticatedRequestsCoalesceOneIdentityBoundRefresh() async throws {
        AuthenticatedRequestURLProtocol.reset()
        let expiredToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 1
        )
        let refreshedToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 4_102_444_800
        )
        let original = makeAuthTestSession(
            token: expiredToken,
            refreshToken: "refresh-original",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let refreshed = makeAuthTestSession(
            token: refreshedToken,
            refreshToken: "refresh-next",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let repository = AuthSessionRepositoryProbe(session: original)
        let refreshProbe = BlockingAuthRefreshProbe(response: refreshed)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { token in try await refreshProbe.refresh(token: token) },
            validateRefreshedAccessToken: { _ in },
            replacePersistedSession: { expected, replacement in
                await repository.replace(expected: expected, with: replacement)
            }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )
        let binding = try makeAuthTestProtocolBinding()

        async let first = client.requestAdmissionChallenge(binding: binding)
        async let second = client.requestAdmissionChallenge(binding: binding)
        async let third = client.requestAdmissionChallenge(binding: binding)
        try await waitForAuthSessionLoads(repository, minimumCount: 3)
        await refreshProbe.release()
        _ = try await (first, second, third)

        let refreshCount = await refreshProbe.refreshCount()
        let replaceCount = await repository.replaceCount()
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(replaceCount, 1)
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 3)
        for request in AuthenticatedRequestURLProtocol.requests() {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(refreshedToken)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-123")
        }
    }

    func testIndependentSignalClientsShareSingleFlightRefreshAndReplayExactCAS() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let expiredToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 1
        )
        let refreshedToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 4_102_444_800
        )
        let original = makeAuthTestSession(
            token: expiredToken,
            refreshToken: "refresh-original",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let refreshed = makeAuthTestSession(
            token: refreshedToken,
            refreshToken: "refresh-next",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let repository = AuthSessionRepositoryProbe(session: original)
        let refreshProbe = SingleFlightAuthRefreshProbe(response: refreshed)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { token in try await refreshProbe.refresh(token: token) },
            validateRefreshedAccessToken: { _ in },
            replacePersistedSession: { expected, replacement in
                await repository.replace(expected: expected, with: replacement)
            }
        )
        let firstURLSession = makeAuthenticatedRequestTestURLSession()
        let secondURLSession = makeAuthenticatedRequestTestURLSession()
        defer {
            firstURLSession.invalidateAndCancel()
            secondURLSession.invalidateAndCancel()
        }
        let firstClient = SignalServerClientCompat(
            urlSession: firstURLSession,
            authenticationDependencies: dependencies
        )
        let secondClient = SignalServerClientCompat(
            urlSession: secondURLSession,
            authenticationDependencies: dependencies
        )
        let binding = try makeAuthTestProtocolBinding()
        let firstRequest = Task {
            try await firstClient.requestAdmissionChallenge(binding: binding)
        }
        let secondRequest = Task {
            try await secondClient.requestAdmissionChallenge(binding: binding)
        }
        defer {
            firstRequest.cancel()
            secondRequest.cancel()
            Task { await refreshProbe.release() }
        }

        try await waitForAuthRefreshCallerCount(2, probe: refreshProbe)
        await refreshProbe.release()
        _ = try await (firstRequest.value, secondRequest.value)

        let refreshCallerCount = await refreshProbe.callerCount()
        let refreshExchangeCount = await refreshProbe.exchangeCount()
        let replaceAttemptCount = await repository.replaceAttemptCount()
        let replaceCount = await repository.replaceCount()
        let exactReplayCount = await repository.exactReplayCount()
        XCTAssertEqual(refreshCallerCount, 2)
        XCTAssertEqual(refreshExchangeCount, 1)
        XCTAssertEqual(replaceAttemptCount, 2)
        XCTAssertEqual(replaceCount, 1)
        XCTAssertEqual(exactReplayCount, 1)
        let persisted = await repository.currentSession()
        XCTAssertEqual(persisted.accessToken, refreshedToken)
        XCTAssertEqual(persisted.refreshToken, "refresh-next")
        XCTAssertEqual(AuthenticatedRequestURLProtocol.requests().count, 2)
        for request in AuthenticatedRequestURLProtocol.requests() {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(refreshedToken)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id"), "tenant-123")
        }
    }

    func testConcurrentNewLoginIsNotAcceptedAsExactRefreshReplacement() async throws {
        AuthenticatedRequestURLProtocol.reset()
        defer { AuthenticatedRequestURLProtocol.reset() }
        let expiredToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 1
        )
        let refreshedToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 4_102_444_800
        )
        let newLoginToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 4_102_444_900
        )
        let original = makeAuthTestSession(
            token: expiredToken,
            refreshToken: "refresh-original",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let refreshed = makeAuthTestSession(
            token: refreshedToken,
            refreshToken: "refresh-next",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let newLogin = makeAuthTestSession(
            token: newLoginToken,
            refreshToken: "refresh-new-login",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let repository = AuthSessionRepositoryProbe(session: original)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { token in
                guard token == "refresh-original" else {
                    throw AuthRequestTestError.unexpectedRefresh
                }
                await repository.install(newLogin)
                return refreshed
            },
            validateRefreshedAccessToken: { _ in },
            replacePersistedSession: { expected, replacement in
                await repository.replace(expected: expected, with: replacement)
            }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("A concurrent new login must not be accepted as an idempotent refresh replay")
        } catch SignalServerClientCompat.ClientError.authenticationSessionChanged {
            // Exact replacement replay is allowed; every other persisted session stays fail-closed.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let replaceAttemptCount = await repository.replaceAttemptCount()
        let replaceCount = await repository.replaceCount()
        let exactReplayCount = await repository.exactReplayCount()
        let persisted = await repository.currentSession()
        XCTAssertEqual(replaceAttemptCount, 1)
        XCTAssertEqual(replaceCount, 0)
        XCTAssertEqual(exactReplayCount, 0)
        XCTAssertEqual(persisted, newLogin)
        XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
    }

    func testIdentityDriftingRefreshIsRejectedBeforePersistenceOrRequestSend() async throws {
        AuthenticatedRequestURLProtocol.reset()
        let expiredToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 1
        )
        let driftedToken = try makeAuthTestJWT(
            subject: "attacker-user",
            tenantID: "tenant-123",
            expiration: 4_102_444_800
        )
        let original = makeAuthTestSession(
            token: expiredToken,
            refreshToken: "refresh-original",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let drifted = makeAuthTestSession(
            token: driftedToken,
            refreshToken: "refresh-next",
            userID: "user-123",
            tenantID: "tenant-123"
        )
        let repository = AuthSessionRepositoryProbe(session: original)
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { token in
                guard token == "refresh-original" else {
                    throw AuthRequestTestError.unexpectedRefresh
                }
                return drifted
            },
            validateRefreshedAccessToken: { _ in },
            replacePersistedSession: { expected, replacement in
                await repository.replace(expected: expected, with: replacement)
            }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("An identity-drifting refresh must fail closed")
        } catch SignalServerClientCompat.ClientError.userIdentityMismatch {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let replaceCount = await repository.replaceCount()
        XCTAssertEqual(replaceCount, 0)
        XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
    }

    func testExpiredJWTWithoutRefreshTokenIsRejectedBeforeRequestSend() async throws {
        AuthenticatedRequestURLProtocol.reset()
        let expiredToken = try makeAuthTestJWT(
            subject: "user-123",
            tenantID: "tenant-123",
            expiration: 1
        )
        let repository = AuthSessionRepositoryProbe(
            session: makeAuthTestSession(
                token: expiredToken,
                userID: "user-123",
                tenantID: "tenant-123"
            )
        )
        let dependencies = SignalServerClientCompat.AuthenticationDependencies(
            accessTokenOverride: { "" },
            tenantIDOverride: { "" },
            loadPersistedSession: { await repository.load() },
            refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
            validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
            replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
        )
        let urlSession = makeAuthenticatedRequestTestURLSession()
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: dependencies
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("An expired JWT without a refresh credential must fail closed")
        } catch SignalServerClientCompat.ClientError.expiredAuthentication {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(AuthenticatedRequestURLProtocol.requests().isEmpty)
    }

    func testSignalingResponseHardLimitRejectsOversizedBody() async throws {
        let urlSession = makeSignalingBoundaryURLSession(OversizedSignalingURLProtocol.self)
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: try makeSignalingBoundaryAuthenticationDependencies(),
            requestTimeoutSeconds: 2,
            resourceTimeoutSeconds: 2,
            maximumResponseBytes: 128
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("An oversized signaling response must fail closed")
        } catch SignalServerClientCompat.ClientError.responseTooLarge(let path, let limitBytes) {
            XCTAssertEqual(path, "/api/webrtc/admission/challenge")
            XCTAssertEqual(limitBytes, 128)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSignalingInvalidResponseLimitFailsBeforeNetworkIO() async throws {
        let urlSession = makeSignalingBoundaryURLSession(OversizedSignalingURLProtocol.self)
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: try makeSignalingBoundaryAuthenticationDependencies(),
            requestTimeoutSeconds: 2,
            resourceTimeoutSeconds: 2,
            maximumResponseBytes: 0
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("Invalid signaling limits must fail before network I/O")
        } catch SignalServerClientCompat.ClientError.invalidRequestLimits {
            // Expected. Limit validation runs before auth resolution and URL loading.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSignalingRequestTimeoutIsMappedExplicitly() async throws {
        let urlSession = makeSignalingBoundaryURLSession(TimedOutSignalingURLProtocol.self)
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: try makeSignalingBoundaryAuthenticationDependencies(),
            requestTimeoutSeconds: 2,
            resourceTimeoutSeconds: 2
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("A timed-out signaling request must fail closed")
        } catch SignalServerClientCompat.ClientError.requestTimedOut(let path) {
            XCTAssertEqual(path, "/api/webrtc/admission/challenge")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSignalingResourceDeadlineCancelsHangingResponse() async throws {
        HangingSignalingURLProtocol.reset()
        let urlSession = makeSignalingBoundaryURLSession(HangingSignalingURLProtocol.self)
        defer { urlSession.invalidateAndCancel() }
        let client = SignalServerClientCompat(
            urlSession: urlSession,
            authenticationDependencies: try makeSignalingBoundaryAuthenticationDependencies(),
            requestTimeoutSeconds: 2,
            resourceTimeoutSeconds: 0.05
        )

        do {
            _ = try await client.requestAdmissionChallenge(binding: makeAuthTestProtocolBinding())
            XCTFail("A hanging signaling response must hit the hard resource deadline")
        } catch SignalServerClientCompat.ClientError.resourceDeadlineExceeded(let path) {
            XCTAssertEqual(path, "/api/webrtc/admission/challenge")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        try await waitForHangingSignalingRequestCancellation()
    }

    func testInboundFrameParserReassemblesValidFragmentedPayload() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 1024)
        let payload = Data("hello-webrtc".utf8)
        let framed = framedPayload(payload)

        parser.append(Data(framed.prefix(3)))
        XCTAssertFalse(parser.canProbeDirectCompatibility)
        XCTAssertNil(parser.nextPayload(sessionId: "S1", logLabel: "test"))

        parser.append(Data(framed.dropFirst(3)))
        XCTAssertEqual(parser.nextPayload(sessionId: "S1", logLabel: "test"), payload)
        XCTAssertTrue(parser.canProbeDirectCompatibility)
    }

    func testInboundFrameParserTerminatesAfterInvalidLengthPrefix() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 1024)
        parser.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))

        XCTAssertNil(parser.nextPayload(sessionId: "S2", logLabel: "test"))
        XCTAssertEqual(
            parser.terminalFailure,
            .invalidLength(length: Int(UInt32.max), maximum: 1024)
        )
        XCTAssertFalse(parser.canProbeDirectCompatibility)

        parser.append(framedPayload(Data("must-not-recover".utf8)))
        XCTAssertNil(parser.nextPayload(sessionId: "S2", logLabel: "test"))
    }

    func testInboundFrameParserAcceptsExactMaxFrameAndStickyNextFrame() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 8192)
        let exactMaxPayload = Data((0..<8192).map { UInt8($0 % 251) })
        let nextPayload = Data("next".utf8)
        var combined = framedPayload(exactMaxPayload)
        combined.append(framedPayload(nextPayload))

        parser.append(Data(combined.prefix(2)))
        XCTAssertNil(parser.nextPayload(sessionId: "S2-exact", logLabel: "test"))

        parser.append(Data(combined.dropFirst(2)))
        XCTAssertEqual(parser.nextPayload(sessionId: "S2-exact", logLabel: "test"), exactMaxPayload)
        XCTAssertEqual(parser.nextPayload(sessionId: "S2-exact", logLabel: "test"), nextPayload)

        var oversizedParser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 8192)
        oversizedParser.append(framedPayload(Data(repeating: 0xA5, count: 8193)))
        XCTAssertNil(oversizedParser.nextPayload(sessionId: "S2-oversized", logLabel: "test"))
        XCTAssertEqual(
            oversizedParser.terminalFailure,
            .invalidLength(length: 8193, maximum: 8192)
        )
        XCTAssertFalse(oversizedParser.canProbeDirectCompatibility)
    }

    func testInboundFrameParserOnlyAllowsDirectProbeWhenNoPartialFrameIsBuffered() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 1024)
        let payload = Data("frame".utf8)
        let framed = framedPayload(payload)

        XCTAssertTrue(parser.canProbeDirectCompatibility)
        parser.append(Data(framed.prefix(2)))
        XCTAssertFalse(parser.canProbeDirectCompatibility)
        XCTAssertNil(parser.nextPayload(sessionId: "S3", logLabel: "test"))
    }

    func testInboundFrameParserDropsSBP2WithoutInterpretingItAsLength() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 1024)
        let directSBP2 = Data([0x53, 0x42, 0x50, 0x32, 0x00, 0x00, 0x00, 0x10])

        parser.append(directSBP2)
        XCTAssertNil(parser.nextPayload(sessionId: "S4", logLabel: "test"))
        XCTAssertTrue(parser.canProbeDirectCompatibility)

        let payload = Data("recovered".utf8)
        parser.append(framedPayload(payload))
        XCTAssertEqual(parser.nextPayload(sessionId: "S4", logLabel: "test"), payload)
    }

    func testInboundFrameParserDropsSBC2WrongChannelWithoutInterpretingItAsLength() {
        var parser = CrossNetworkWebRTCManager.InboundFrameParser(maxInboundFrameBytes: 1024)
        let sbc2ChunkOnControlChannel = Data([0x53, 0x42, 0x43, 0x32, 0x00, 0x00, 0x00, 0x01])

        parser.append(sbc2ChunkOnControlChannel)
        XCTAssertNil(parser.nextPayload(sessionId: "S5", logLabel: "test"))
        XCTAssertTrue(parser.canProbeDirectCompatibility)

        let payload = Data("recovered-after-sbc2".utf8)
        parser.append(framedPayload(payload))
        XCTAssertEqual(parser.nextPayload(sessionId: "S5", logLabel: "test"), payload)
    }

    func testInvalidWebSocketURLFailsFastWithoutRetry() async {
        await Task { @MainActor in
            let probe = RetryProbe()
            let controller = SignalingRetryController(
                retryDelay: .milliseconds(10),
                attemptTimeout: .seconds(1),
                sleep: { duration in
                    await probe.recordSleep(duration)
                }
            )

            XCTAssertNil(SignalingRetryController.validatedWebSocketURL("http://example.com/ws"))
            XCTAssertNil(SignalingRetryController.validatedWebSocketURL("wss://"))
            XCTAssertNotNil(SignalingRetryController.validatedWebSocketURL("wss://example.com/ws"))

            do {
                try await controller.sendWithRetry(
                    retries: 3,
                    reconnectIfNeeded: {
                        await probe.recordReconnect()
                    },
                    send: {
                        throw SignalingRetryControllerError.invalidWebSocketURL("wss://")
                    }
                )
                XCTFail("Expected invalid URL error")
            } catch let error as SignalingRetryControllerError {
                XCTAssertEqual(error, .invalidWebSocketURL("wss://"))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            let reconnectCount = await probe.reconnectCount()
            let sleepCount = await probe.sleepCount()
            XCTAssertEqual(reconnectCount, 0)
            XCTAssertEqual(sleepCount, 0)
        }.value
    }

    func testReconnectBackoffAfterNotConnectedThenSuccess() async throws {
        try await Task { @MainActor in
            let probe = RetryProbe()
            let controller = SignalingRetryController(
                retryDelay: .milliseconds(10),
                attemptTimeout: .seconds(1),
                sleep: { duration in
                    await probe.recordSleep(duration)
                }
            )

            try await controller.sendWithRetry(
                retries: 2,
                reconnectIfNeeded: {
                    await probe.recordReconnect()
                },
                send: {
                    let attempt = await probe.nextAttempt()
                    if attempt == 1 {
                        throw WebSocketSignalingClient.SignalingError.notConnected
                    }
                }
            )

            let attemptCount = await probe.attemptCount()
            let reconnectCount = await probe.reconnectCount()
            let sleepCount = await probe.sleepCount()
            XCTAssertEqual(attemptCount, 2)
            XCTAssertEqual(reconnectCount, 1)
            XCTAssertEqual(sleepCount, 1)
        }.value
    }

    func testReconnectFailureIsSurfacedWithoutSendingAnotherAttempt() async {
        await Task { @MainActor in
            let probe = RetryProbe()
            let controller = SignalingRetryController(
                retryDelay: .milliseconds(10),
                attemptTimeout: .seconds(1),
                sleep: { duration in
                    await probe.recordSleep(duration)
                }
            )

            do {
                try await controller.sendWithRetry(
                    retries: 2,
                    reconnectIfNeeded: {
                        await probe.recordReconnect()
                        throw WebRTCSignalingFaultInjectionTestError.reconnectFailed
                    },
                    send: {
                        _ = await probe.nextAttempt()
                        throw WebSocketSignalingClient.SignalingError.notConnected
                    }
                )
                XCTFail("Expected reconnect failure")
            } catch WebRTCSignalingFaultInjectionTestError.reconnectFailed {
                // Expected: a failed reconnect is a real signaling failure.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            let attemptCount = await probe.attemptCount()
            let reconnectCount = await probe.reconnectCount()
            let sleepCount = await probe.sleepCount()
            XCTAssertEqual(attemptCount, 1)
            XCTAssertEqual(reconnectCount, 1)
            XCTAssertEqual(sleepCount, 0)
        }.value
    }

    func testCancellationDuringRetryBackoffDoesNotStartAnotherAttempt() async {
        let probe = RetryProbe()
        let sleepStarted = AsyncOneShotTestLatch()
        let controller = SignalingRetryController(
            retryDelay: .seconds(5),
            attemptTimeout: .seconds(1),
            sleep: { duration in
                await probe.recordSleep(duration)
                await sleepStarted.signal()
                try await Task.sleep(for: duration)
            }
        )
        let retryTask = Task { @MainActor in
            try await controller.sendWithRetry(
                retries: 3,
                reconnectIfNeeded: {
                    await probe.recordReconnect()
                },
                send: {
                    _ = await probe.nextAttempt()
                    throw WebSocketSignalingClient.SignalingError.notConnected
                }
            )
        }

        let didStartBackoff = await sleepStarted.wait(timeout: .seconds(2))
        XCTAssertTrue(didStartBackoff, "Retry task did not enter its injected backoff before the test deadline")
        guard didStartBackoff else {
            retryTask.cancel()
            _ = await retryTask.result
            return
        }
        let sleepCountBeforeCancellation = await probe.sleepCount()
        XCTAssertEqual(sleepCountBeforeCancellation, 1)

        retryTask.cancel()
        do {
            _ = try await retryTask.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation must not be converted into another retry.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let attemptCount = await probe.attemptCount()
        let reconnectCount = await probe.reconnectCount()
        let sleepCount = await probe.sleepCount()
        XCTAssertEqual(attemptCount, 1)
        XCTAssertEqual(reconnectCount, 1)
        XCTAssertEqual(sleepCount, 1)
    }

    @MainActor
    func testOwnerReplacementDuringRetryBackoffDoesNotStartAnotherAttempt() async {
        let probe = RetryProbe()
        let sleepStarted = AsyncOneShotTestLatch()
        let releaseSleep = AsyncOneShotTestLatch()
        let attemptState = SignalingAttemptState()
        let controller = SignalingRetryController(
            retryDelay: .seconds(5),
            attemptTimeout: .seconds(1),
            sleep: { duration in
                await probe.recordSleep(duration)
                await sleepStarted.signal()
                guard await releaseSleep.wait(timeout: .seconds(2)) else {
                    throw CancellationError()
                }
            }
        )
        let retryTask = Task { @MainActor in
            try await controller.sendWithRetry(
                retries: 3,
                validateCurrentAttempt: {
                    guard attemptState.isCurrent else { throw CancellationError() }
                },
                reconnectIfNeeded: {},
                send: {
                    _ = await probe.nextAttempt()
                    throw WebRTCSignalingFaultInjectionTestError.sendFailed
                }
            )
        }

        let didStartBackoff = await sleepStarted.wait(timeout: .seconds(2))
        XCTAssertTrue(didStartBackoff)
        attemptState.isCurrent = false
        await releaseSleep.signal()

        do {
            _ = try await retryTask.value
            XCTFail("Expected stale signaling owner cancellation")
        } catch is CancellationError {
            // Expected: validation runs after backoff and before a second send.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let attemptCount = await probe.attemptCount()
        let reconnectCount = await probe.reconnectCount()
        let sleepCount = await probe.sleepCount()
        XCTAssertEqual(attemptCount, 1)
        XCTAssertEqual(reconnectCount, 0)
        XCTAssertEqual(sleepCount, 1)
    }

    @MainActor
    func testOwnerReplacementBetweenControllerAndChildValidationDoesNotSend() async {
        let probe = RetryProbe()
        let attemptState = SignalingAttemptState()
        let controller = SignalingRetryController(
            retryDelay: .milliseconds(10),
            attemptTimeout: .seconds(1),
            sleep: { _ in }
        )

        do {
            _ = try await controller.sendWithRetry(
                retries: 0,
                validateCurrentAttempt: {
                    attemptState.validationCount += 1
                    if attemptState.validationCount == 2 {
                        attemptState.isCurrent = false
                    }
                    guard attemptState.isCurrent else { throw CancellationError() }
                },
                reconnectIfNeeded: {},
                send: {
                    _ = await probe.nextAttempt()
                }
            )
            XCTFail("Expected stale signaling owner cancellation")
        } catch is CancellationError {
            // Expected: the child validates the exact owner before invoking send.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(attemptState.validationCount, 2)
        let attemptCount = await probe.attemptCount()
        XCTAssertEqual(attemptCount, 0)
    }

    @MainActor
    func testSendThatSelfCancelsCannotReturnSent() async {
        let probe = RetryProbe()
        let controller = SignalingRetryController(
            retryDelay: .milliseconds(10),
            attemptTimeout: .seconds(1),
            sleep: { _ in }
        )

        do {
            let outcome = try await controller.sendWithRetry(
                retries: 0,
                reconnectIfNeeded: {},
                send: {
                    _ = await probe.nextAttempt()
                    withUnsafeCurrentTask { task in
                        task?.cancel()
                    }
                }
            )
            XCTFail("A cancelled send child must not return \(outcome)")
        } catch is CancellationError {
            // Expected: cancellation is checked after the external send returns.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let attemptCount = await probe.attemptCount()
        XCTAssertEqual(attemptCount, 1)
    }

    @MainActor
    func testRequiredSetupFailureIsSupersededWhenHandshakeCompletesDuringSend() async throws {
        let probe = RetryProbe()
        let sendStarted = AsyncOneShotTestLatch()
        let releaseSend = AsyncOneShotTestLatch()
        let attemptState = SignalingAttemptState()
        let controller = SignalingRetryController(
            retryDelay: .milliseconds(10),
            attemptTimeout: .seconds(1),
            sleep: { duration in
                await probe.recordSleep(duration)
            }
        )
        let sendTask = Task { @MainActor in
            try await controller.sendWithRetry(
                retries: 2,
                validateCurrentAttempt: {
                    guard attemptState.isCurrent else { throw CancellationError() }
                },
                shouldSupersedeCurrentAttempt: {
                    attemptState.handshakeComplete
                },
                reconnectIfNeeded: {
                    await probe.recordReconnect()
                },
                send: {
                    _ = await probe.nextAttempt()
                    await sendStarted.signal()
                    guard await releaseSend.wait(timeout: .seconds(2)) else {
                        throw CancellationError()
                    }
                    throw WebRTCSignalingFaultInjectionTestError.sendFailed
                }
            )
        }

        let didStartSend = await sendStarted.wait(timeout: .seconds(2))
        XCTAssertTrue(didStartSend)
        attemptState.handshakeComplete = true
        await releaseSend.signal()

        let outcome = try await sendTask.value
        XCTAssertEqual(outcome, .superseded)
        let attemptCount = await probe.attemptCount()
        let reconnectCount = await probe.reconnectCount()
        let sleepCount = await probe.sleepCount()
        XCTAssertEqual(attemptCount, 1)
        XCTAssertEqual(reconnectCount, 0)
        XCTAssertEqual(sleepCount, 0)
    }

    func testTimeoutCancelsHangingSendAttempt() async {
        await Task { @MainActor in
            let cancelFlag = CancellationFlag()
            let controller = SignalingRetryController(
                retryDelay: .milliseconds(10),
                attemptTimeout: .milliseconds(40),
                sleep: { _ in }
            )

            do {
                try await controller.sendWithRetry(
                    retries: 0,
                    reconnectIfNeeded: {},
                    send: {
                        try await withTaskCancellationHandler {
                            try await Task.sleep(for: .seconds(2))
                        } onCancel: {
                            cancelFlag.markCancelled()
                        }
                    }
                )
                XCTFail("Expected timeout error")
            } catch let error as SignalingRetryControllerError {
                XCTAssertEqual(error, .attemptTimedOut)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(cancelFlag.isCancelled)
        }.value
    }

    func testQRCodeBootstrapUsesLongerNetworkStartupTimeouts() async {
        await Task { @MainActor in
            XCTAssertGreaterThanOrEqual(
                CrossNetworkWebRTCManager.testOnlyCurrentPathRequestTimeoutSeconds(),
                30
            )
            XCTAssertGreaterThanOrEqual(
                CrossNetworkWebRTCManager.testOnlyWebRTCStartupJoinHeartbeatAttempts(),
                60
            )
            XCTAssertGreaterThanOrEqual(
                SignalingRetryController.testOnlyDefaultAttemptTimeoutSeconds(),
                15
            )
            XCTAssertGreaterThanOrEqual(
                WebSocketSignalingClient.testOnlyDefaultConnectionTimeoutSeconds(),
                15
            )
        }.value
    }

    func testSignalingFailureClassificationStaysInPolicy() {
        XCTAssertEqual(
            CrossNetworkWebRTCManager.classifySignalingFailureReason("token expired"),
            .tokenExpired
        )
        XCTAssertEqual(
            CrossNetworkWebRTCManager.classifySignalingFailureReason("socket is not connected"),
            .transientNetwork
        )
        XCTAssertEqual(
            CrossNetworkWebRTCManager.classifySignalingFailureReason("malformed signaling payload"),
            .protocolViolation
        )
        XCTAssertTrue(CrossNetworkWebRTCManager.isFatalPreTransportFailure(.authBindRejected))
        XCTAssertTrue(CrossNetworkWebRTCManager.isFatalPostTransportFailure(.protocolViolation))
        XCTAssertFalse(CrossNetworkWebRTCManager.isFatalPreTransportFailure(.tokenExpired))
        XCTAssertFalse(CrossNetworkWebRTCManager.isFatalPostTransportFailure(.transientNetwork))
    }

    func testWebSocketSignalingClientParsesServerFramesAndRedactsTokenizedURL() async {
        await Task { @MainActor in
            let raw = #"{"type":"bound","sessionId":"ROOM1234","role":"initiator","clientId":"client-1"}"#
            let parsed = WebSocketSignalingClient.parseInboundText(raw)

            switch parsed {
            case .serverFrame(let frame):
                XCTAssertEqual(frame.type, "bound")
                XCTAssertEqual(frame.sessionId, "ROOM1234")
                XCTAssertFalse(frame.isError)
            default:
                XCTFail("Expected server frame, got \(parsed)")
            }

            let url = URL(string: "wss://api.example.com/ws?shard=ROOM1234&st=secret-token&cv=1.0&pv=1")!
            let redacted = WebSocketSignalingClient.redactedURLString(url)
            XCTAssertFalse(redacted.contains("secret-token"))
            XCTAssertFalse(redacted.contains("ROOM1234"))
            XCTAssertTrue(redacted.contains("st=%3Credacted%3E") || redacted.contains("st=<redacted>"))
            XCTAssertTrue(redacted.contains("shard=%3Credacted%3E") || redacted.contains("shard=<redacted>"))
        }.value
    }

    func testCurrentPathWebSocketHeadersCarrySessionTokenOutsideURL() {
        let headers = CrossNetworkWebRTCManager.currentPathSignalingWebSocketHeaders(
            sessionID: "room123",
            sessionToken: "session-token",
            clientVersion: "1.2.3",
            protocolVersion: "2"
        )
        XCTAssertEqual(headers?["X-SkyBridge-Session-Id"], "ROOM123")
        XCTAssertEqual(headers?["X-SkyBridge-Session"], "session-token")
        XCTAssertEqual(headers?["X-SkyBridge-Client-Version"], "1.2.3")
        XCTAssertEqual(headers?["X-SkyBridge-Protocol-Version"], "2")

        XCTAssertNil(CrossNetworkWebRTCManager.currentPathSignalingWebSocketHeaders(
            sessionID: "room123",
            sessionToken: "session-token\r\nInjected: value",
            clientVersion: "1.2.3",
            protocolVersion: "2"
        ))
    }

    func testWebSocketSignalingClientAllocatesDistinctHandleGenerationsPerAttempt() async {
        await Task { @MainActor in
            let client = WebSocketSignalingClient(
                url: URL(string: "wss://signal.example.com/ws")!,
                sessionId: "ROOM1234",
                generation: 41
            )

            let first = await client.testOnlyReserveNextHandleId(for: .urlSession)
            let second = await client.testOnlyReserveNextHandleId(for: .urlSession)

            XCTAssertEqual(first.generation, 41)
            XCTAssertEqual(second.generation, 42)
            XCTAssertNotEqual(first, second)
        }.value
    }

    func testNoProxyConfigurationDisablesSystemProxyMechanisms() {
        let dictionary = WebSocketSignalingClient.testOnlyNoProxyConnectionProxyDictionary()

        XCTAssertEqual(dictionary[kCFProxyTypeKey as String] as? String, kCFProxyTypeNone as String)
        XCTAssertEqual(dictionary[kCFNetworkProxiesHTTPEnable as String] as? Bool, false)
        XCTAssertEqual(dictionary["HTTPSEnable"] as? Bool, false)
        XCTAssertEqual(dictionary["SOCKSEnable"] as? Bool, false)
        XCTAssertEqual(dictionary["ProxyAutoConfigEnable"] as? Bool, false)
        XCTAssertEqual(dictionary["ProxyAutoDiscoveryEnable"] as? Bool, false)
    }

    func testAutoPolicyUsesNativeProxyBypassBeforeURLSessionFallback() async {
        await Task { @MainActor in
            let client = WebSocketSignalingClient(
                url: URL(string: "wss://signal.example.com/ws")!,
                sessionId: "ROOM1234",
                generation: 1
            )

            let labels = await client.testOnlyTransportAttemptLabels()

            XCTAssertEqual(labels, [
                "native-proxy-bypass",
                "urlsession-proxy-bypass",
                "native",
                "urlsession",
            ])
        }.value
    }

    func testExplicitTestTransportPolicyDoesNotDependOnProcessEnvironment() async {
        await Task { @MainActor in
            let url = URL(string: "wss://signal.example.com/ws")!
            let native = WebSocketSignalingClient(
                url: url,
                sessionId: "ROOM1234",
                generation: 1,
                selectionPolicy: .native,
                nativeFallbackEnabled: false
            )
            let urlSession = WebSocketSignalingClient(
                url: url,
                sessionId: "ROOM1234",
                generation: 1,
                selectionPolicy: .urlSession,
                nativeFallbackEnabled: false
            )
            let automaticWithoutNative = WebSocketSignalingClient(
                url: url,
                sessionId: "ROOM1234",
                generation: 1,
                selectionPolicy: .auto,
                nativeFallbackEnabled: false
            )

            let nativeLabels = await native.testOnlyTransportAttemptLabels()
            let urlSessionLabels = await urlSession.testOnlyTransportAttemptLabels()
            let automaticWithoutNativeLabels =
                await automaticWithoutNative.testOnlyTransportAttemptLabels()

            XCTAssertEqual(nativeLabels, ["native"])
            XCTAssertEqual(urlSessionLabels, ["urlsession"])
            XCTAssertEqual(
                automaticWithoutNativeLabels,
                ["urlsession-proxy-bypass", "urlsession"]
            )
        }.value
    }

    func testSignalingTransportOverridesAreTestOnlyAndInboundCallbacksAreSerialized() throws {
        let clientSource = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Core/RemoteConnection/WebRTC/WebSocketSignalingClient.swift"
        )
        let nativeSource = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Core/RemoteConnection/WebRTC/NativeWebSocketClient.swift"
        )
        let managerSource = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Managers/CrossNetworkWebRTCManager.swift"
        )

        XCTAssertTrue(clientSource.contains("#if DEBUG || SKYBRIDGE_TESTING"))
        XCTAssertTrue(clientSource.contains("selectionPolicy: .auto"))
        XCTAssertTrue(clientSource.contains("nativeFallbackEnabled: true"))
        XCTAssertTrue(clientSource.contains("public var onEnvelope: (@Sendable (WebRTCSignalingEnvelope) async -> Void)?"))
        XCTAssertTrue(clientSource.contains("await onEnvelope?(env)"))
        XCTAssertTrue(nativeSource.contains("public var onText: (@Sendable (String) async -> Void)?"))
        XCTAssertTrue(nativeSource.contains("await callbacks.onText?(text)"))
        assertSourceOrder(
            in: nativeSource,
            first: "await callbacks.onText?(text)",
            second: "continueReceiveIfNeeded(on: conn, generation: generation)"
        )
        XCTAssertTrue(managerSource.contains(
            "#if DEBUG || SKYBRIDGE_TESTING\n        await newSignaling.setOnTrace"
        ))
    }

    func testNativeWebSocketParametersHonorPreferNoProxies() {
        let directParameters = NativeWebSocketClient.testOnlyBuildParameters(
            tls: true,
            pingInterval: 30,
            preferNoProxies: true
        )
        XCTAssertTrue(directParameters.preferNoProxies)

        let defaultParameters = NativeWebSocketClient.testOnlyBuildParameters(
            tls: true,
            pingInterval: 30,
            preferNoProxies: false
        )
        XCTAssertFalse(defaultParameters.preferNoProxies)
    }

    @MainActor
    func testConnectingSessionCanScheduleSignalingRecoveryBeforeTransportReady() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: false,
                isSessionConnecting: true,
                suppressRecovery: false
            )
        )
        XCTAssertTrue(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: true,
                isSessionConnecting: false,
                suppressRecovery: false
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: false,
                isSessionConnecting: false,
                suppressRecovery: false
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: true,
                isSessionConnecting: true,
                suppressRecovery: true
            )
        )
    }

    func testInitialWebRTCHandshakeStartsFromOffererOnly() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyShouldInitiateInitialWebRTCHandshake(role: .offerer)
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyShouldInitiateInitialWebRTCHandshake(role: .answerer)
        )
    }

    func testInitialWebRTCHandshakeUsesClassicForAuthorityBoundQRAndCodeSessions() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyShouldUseClassicAuthorityBootstrapForInitialWebRTCHandshake(
                sessionId: "qr-session",
                authorityBoundBootstrapSessionIds: ["qr-session"],
                expectedRemoteAuthorityAlgorithm: nil,
                localConnectionSessionId: nil
            )
        )
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyShouldUseClassicAuthorityBootstrapForInitialWebRTCHandshake(
                sessionId: "local-session",
                authorityBoundBootstrapSessionIds: [],
                expectedRemoteAuthorityAlgorithm: nil,
                localConnectionSessionId: "local-session"
            )
        )
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyShouldUseClassicAuthorityBootstrapForInitialWebRTCHandshake(
                sessionId: "answerer-session",
                authorityBoundBootstrapSessionIds: [],
                expectedRemoteAuthorityAlgorithm: .ed25519,
                localConnectionSessionId: nil
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyShouldUseClassicAuthorityBootstrapForInitialWebRTCHandshake(
                sessionId: "pqc-session",
                authorityBoundBootstrapSessionIds: [],
                expectedRemoteAuthorityAlgorithm: .mlDSA65,
                localConnectionSessionId: nil
            )
        )
    }

    @MainActor
    func testRedeemedQRSessionArtifactsReuseRequiresMatchingOriginAndAuthority() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyShouldReuseRedeemedQRSessionArtifacts(
                canonicalQRSignalingOrigin: "https://signal.example.com",
                qrDeviceId: "device-a",
                qrProtocolSigningAlgorithm: .ed25519,
                qrProtocolPublicKeyFingerprint: "fingerprint-a",
                qrProtocolPublicKeyBytes: Data([0xAA, 0xBB]),
                signalingToken: " session-token ",
                turnAdmissionToken: " turn-token ",
                cachedSignalingOrigin: "https://signal.example.com",
                cachedAuthorityDeviceId: "device-a",
                cachedAuthorityProtocolSigningAlgorithm: .ed25519,
                cachedAuthorityProtocolPublicKeyFingerprint: "fingerprint-a",
                cachedAuthorityProtocolPublicKeyBytes: Data([0xAA, 0xBB])
            )
        )

        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyShouldReuseRedeemedQRSessionArtifacts(
                canonicalQRSignalingOrigin: "https://signal.example.com",
                qrDeviceId: "device-a",
                qrProtocolSigningAlgorithm: .ed25519,
                qrProtocolPublicKeyFingerprint: "fingerprint-a",
                qrProtocolPublicKeyBytes: Data([0xAA, 0xBB]),
                signalingToken: "session-token",
                turnAdmissionToken: "turn-token",
                cachedSignalingOrigin: "https://other.example.com",
                cachedAuthorityDeviceId: "device-a",
                cachedAuthorityProtocolSigningAlgorithm: .ed25519,
                cachedAuthorityProtocolPublicKeyFingerprint: "fingerprint-a",
                cachedAuthorityProtocolPublicKeyBytes: Data([0xAA, 0xBB])
            )
        )

        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyShouldReuseRedeemedQRSessionArtifacts(
                canonicalQRSignalingOrigin: "https://signal.example.com",
                qrDeviceId: "device-a",
                qrProtocolSigningAlgorithm: .ed25519,
                qrProtocolPublicKeyFingerprint: "fingerprint-a",
                qrProtocolPublicKeyBytes: Data([0xAA, 0xBB]),
                signalingToken: "session-token",
                turnAdmissionToken: "turn-token",
                cachedSignalingOrigin: "https://signal.example.com",
                cachedAuthorityDeviceId: "device-a",
                cachedAuthorityProtocolSigningAlgorithm: .ed25519,
                cachedAuthorityProtocolPublicKeyFingerprint: "fingerprint-b",
                cachedAuthorityProtocolPublicKeyBytes: Data([0xAA, 0xBB])
            )
        )
    }

    @MainActor
    func testActualNativeRenderEvidenceRequiresRendererCallback() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.testOnlyIsActualNativeRenderEvidence("rtc-mtl-video-view")
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyIsActualNativeRenderEvidence("heartbeat-renderer")
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyIsActualNativeRenderEvidence("fallback-screen-data-confirmed")
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyIsActualNativeRenderEvidence("receiver-stats")
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.testOnlyIsActualNativeRenderEvidence(
                "receiver-packet-confirmed:fallback-screen-data-confirmed"
            )
        )
    }

    @MainActor
    func testSessionScopedSignalingURLFollowsCurrentPathEndpoint() {
        let resolved = CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
            signalingOrigin: "https://signal.example.com:8443",
            signalingWebSocketPath: "/tenant/ws"
        )
        XCTAssertEqual(resolved, "wss://signal.example.com:8443/tenant/ws")
    }

    @MainActor
    func testSessionScopedSignalingURLRejectsPublicCleartextButAllowsLoopback() {
        XCTAssertNil(
            CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
                signalingOrigin: "http://signal.example.com:8080",
                signalingWebSocketPath: "/tenant/ws"
            )
        )

        XCTAssertEqual(
            CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
                signalingOrigin: "http://127.0.0.1:8787",
                signalingWebSocketPath: "/tenant/ws"
            ),
            "ws://127.0.0.1:8787/tenant/ws"
        )

        XCTAssertEqual(
            try CurrentPathSecurityCompat.canonicalOrigin("http://[::1]:8787"),
            "http://[::1]:8787"
        )
    }

    @MainActor
    func testSessionScopedSignalingURLFailsClosedForInvalidOrigin() {
        let resolved = CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
            signalingOrigin: "not a url",
            signalingWebSocketPath: "/tenant/ws"
        )
        XCTAssertNil(resolved)
    }

    @MainActor
    func testSessionScopedSignalingURLFailsClosedForInvalidWebSocketPath() {
        let resolved = CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
            signalingOrigin: "https://signal.example.com:8443",
            signalingWebSocketPath: "tenant/ws?fallback=/ws"
        )
        XCTAssertNil(resolved)
    }

    @MainActor
    func testSessionScopedSignalingURLRejectsUnsafeWebSocketPaths() {
        for unsafePath in [
            "/../ws",
            "/tenant//ws",
            "/%2e%2e/ws",
            "/%2F/ws",
            "/tenant\\ws",
            "/租户/ws",
            "/" + String(repeating: "a", count: CurrentPathSignalingWebSocketPolicyCompat.maxWebSocketPathLength)
        ] {
            XCTAssertNil(
                CrossNetworkWebRTCManager.resolvedSignalingWebSocketURLString(
                    signalingOrigin: "https://signal.example.com:8443",
                    signalingWebSocketPath: unsafePath
                ),
                "expected unsafe websocket path to fail closed: \(unsafePath)"
            )
        }
    }

    @MainActor
    func testCurrentPathSignalingQueryTokenModeKeepsSessionCredentialsOutOfHeaders() throws {
        let url = try XCTUnwrap(
            CurrentPathSignalingWebSocketPolicyCompat.webSocketURL(
                signalingServerOrigin: "https://signal.example.com:8443",
                wsPath: "/tenant/ws",
                sessionID: "session-1",
                sessionToken: "token-1",
                clientVersion: "1.2.3",
                protocolVersion: "2",
                credentialTransport: .queryToken
            )
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            }
        )

        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(components.path, "/tenant/ws")
        XCTAssertEqual(queryItems["shard"], "SESSION-1")
        XCTAssertEqual(queryItems["st"], "token-1")
        XCTAssertEqual(queryItems["cv"], "1.2.3")
        XCTAssertEqual(queryItems["pv"], "2")

        let headers = try XCTUnwrap(
            CurrentPathSignalingWebSocketPolicyCompat.webSocketHeaders(
                sessionID: "session-1",
                sessionToken: "token-1",
                clientVersion: "1.2.3",
                protocolVersion: "2",
                credentialTransport: .queryToken
            )
        )
        XCTAssertEqual(headers["X-SkyBridge-Client-Version"], "1.2.3")
        XCTAssertEqual(headers["X-SkyBridge-Protocol-Version"], "2")
        XCTAssertNil(headers["X-SkyBridge-Session-Id"])
        XCTAssertNil(headers["X-SkyBridge-Session"])
    }

    @MainActor
    func testCurrentPathWebSocketPathValidationDistinguishesMissingFromInvalid() {
        XCTAssertThrowsError(
            try CrossNetworkWebRTCManager.instance.validateCurrentPathWebSocketPath(nil)
        ) { error in
            XCTAssertEqual(
                (error as NSError).localizedDescription,
                "missing current-path signaling websocket path"
            )
        }

        XCTAssertThrowsError(
            try CrossNetworkWebRTCManager.instance.validateCurrentPathWebSocketPath("tenant/ws")
        ) { error in
            XCTAssertEqual(
                (error as NSError).localizedDescription,
                "invalid current-path signaling websocket path"
            )
        }
    }

    func testCurrentPathArtifactsValidateEndpointBeforeCachingTokens() throws {
        let source = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Managers/CrossNetworkWebRTCManager.swift"
        )

        assertEndpointValidationPrecedesTokenCaching(
            in: source,
            sectionStart: "public func connect(withCode rawCode: String)",
            sectionEnd: "public func generateConnectionCode()",
            endpointVariable: "let signalingEndpoint = try validatedCurrentPathSignalingEndpoint(\n                origin: lookup.signalingServerOrigin,\n                wsPath: lookup.wsPath\n            )",
            tokenWrite: "webrtcSignalingAuthTokenBySessionId[lookup.sessionID] = lookup.sessionToken"
        )
        assertEndpointValidationPrecedesTokenCaching(
            in: source,
            sectionStart: "public func generateConnectionCode()",
            sectionEnd: "private func scheduleConnectionCodeLeaseInvalidation",
            endpointVariable: "let signalingEndpoint = try validatedCurrentPathSignalingEndpoint(\n                origin: lease.signalingServerOrigin,\n                wsPath: lease.wsPath\n            )",
            tokenWrite: "webrtcSignalingAuthTokenBySessionId[lease.sessionID] = lease.sessionToken"
        )
        assertEndpointValidationPrecedesTokenCaching(
            in: source,
            sectionStart: "public func generateConnectLink",
            sectionEnd: "public func disconnect",
            endpointVariable: "let signalingEndpoint = try validatedCurrentPathSignalingEndpoint(\n                origin: lease.signalingServerOrigin,\n                wsPath: lease.wsPath\n            )",
            tokenWrite: "let ownedRegistrationReceipt = try installTemporaryConnectLinkRegistration("
        )
        assertEndpointValidationPrecedesTokenCaching(
            in: source,
            sectionStart: "private func parseSkybridgeConnectLink",
            sectionEnd: "nonisolated private static func normalizedNonEmptyToken",
            endpointVariable: "let signalingEndpoint = try validatedCurrentPathSignalingEndpoint(\n            origin: redeemed.signalingServerOrigin,\n            wsPath: redeemed.wsPath\n        )",
            tokenWrite: "webrtcSignalingAuthTokenBySessionId[qr.sessionID] = redeemed.sessionToken"
        )
        XCTAssertTrue(
            source.contains(
                "temporaryConnectLinkRegistrationOwnerBySessionId[sessionId] == nil"
            )
        )
        XCTAssertTrue(
            source.contains(
                "webrtcSignalingAuthTokenBySessionId[sessionId] = lease.sessionToken"
            )
        )
        XCTAssertTrue(source.contains("try commitTemporaryConnectLinkRegistration("))
        XCTAssertTrue(
            source.contains("CrossNetworkTemporaryRegistrationRollback.removeOwnedValue(")
        )
        XCTAssertFalse(source.contains("cacheCurrentPathSignalingEndpoint("))
    }

    func testStrictPQCRekeyRequiresSignedCurrentPathKEMLookup() throws {
        let source = try repositorySource(
            "SkyBridgeCompassiOS/Sources/Managers/CrossNetworkWebRTCManager.swift"
        )
        guard let startRange = source.range(of: "func maybeStartPQCRekeyOverWebRTC("),
              let endRange = source.range(of: "\n}\n\n@available(iOS 17.0, *)\nprivate extension CrossNetworkWebRTCManager", range: startRange.upperBound..<source.endIndex) else {
            XCTFail("Missing WebRTC rekey source section")
            return
        }
        let section = String(source[startRange.lowerBound..<endRange.lowerBound])

        XCTAssertTrue(section.contains("reason: \"missing_current_path_authority\""))
        XCTAssertTrue(section.contains("let requiresSignedCurrentPathKEM = strictPQCRequested"))
        XCTAssertTrue(section.contains("|| currentPathExpectedRemoteAuthorityBySessionId[sessionId] != nil"))
        XCTAssertTrue(section.contains("trustedKeysByCandidateId[candidateId] = await trustedCurrentPathKEMPublicKeys("))
        XCTAssertTrue(section.contains("trustedKeysByCandidateId[candidateId] = await KEMTrustStore.shared.kemPublicKeys(for: candidateId)"))
        assertSourceOrder(
            in: section,
            first: "if requiresSignedCurrentPathKEM {",
            second: "trustedKeysByCandidateId[candidateId] = await KEMTrustStore.shared.kemPublicKeys(for: candidateId)"
        )
    }

    func testCurrentPathLeaseDecodingPreservesSignalingWebSocketPath() throws {
        let registerData = try JSONSerialization.data(
            withJSONObject: [
                "sessionId": "SESSION123",
                "sessionToken": "session-token",
                "qrBootstrapToken": "qr-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws"
            ],
            options: [.sortedKeys]
        )
        let sessionLease = try SignalServerClientCompat.testOnlyDecodeRegisterSessionResponse(registerData)
        XCTAssertEqual(sessionLease.signalingServerOrigin, "https://signal.example.com")
        XCTAssertEqual(sessionLease.wsPath, "/tenant/ws")

        let lookupData = try JSONSerialization.data(
            withJSONObject: [
                "found": true,
                "sessionId": "SESSION123",
                "sessionToken": "responder-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws",
                "initiatorDeviceId": "device-123",
                "initiatorProtocolSigningAlgorithm": ProtocolSigningAlgorithm.ed25519.rawValue,
                "initiatorProtocolPublicKeyFingerprint": "fingerprint-123",
                "initiatorDeviceName": "SkyBridge Mac"
            ],
            options: [.sortedKeys]
        )
        let lookup = try SignalServerClientCompat.testOnlyDecodeLookupConnectionCodeResponse(lookupData)
        XCTAssertEqual(lookup.signalingServerOrigin, "https://signal.example.com")
        XCTAssertEqual(lookup.wsPath, "/tenant/ws")
    }

    func testCurrentPathLeaseDecodingRejectsIncompleteResponses() throws {
        let registerCodeMissingToken = try JSONSerialization.data(
            withJSONObject: [
                "code": "ABC12345",
                "sessionId": "SESSION123",
                "turnAdmissionToken": "turn-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws"
            ],
            options: [.sortedKeys]
        )
        assertSignalServerCompatMalformedResponse("register code missing token") {
            _ = try SignalServerClientCompat.testOnlyDecodeRegisterCodeResponse(registerCodeMissingToken)
        }

        let registerSessionZeroExpiry = try JSONSerialization.data(
            withJSONObject: [
                "sessionId": "SESSION123",
                "sessionToken": "session-token",
                "qrBootstrapToken": "qr-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 0,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws"
            ],
            options: [.sortedKeys]
        )
        assertSignalServerCompatMalformedResponse("register session zero expiry") {
            _ = try SignalServerClientCompat.testOnlyDecodeRegisterSessionResponse(registerSessionZeroExpiry)
        }

        let lookupUnknownAlgorithm = try JSONSerialization.data(
            withJSONObject: [
                "found": true,
                "sessionId": "SESSION123",
                "sessionToken": "responder-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws",
                "initiatorDeviceId": "device-123",
                "initiatorProtocolSigningAlgorithm": "P-256-ECDSA",
                "initiatorProtocolPublicKeyFingerprint": "fingerprint-123",
                "initiatorDeviceName": "SkyBridge Mac"
            ],
            options: [.sortedKeys]
        )
        assertSignalServerCompatMalformedResponse("lookup unknown protocol signing algorithm") {
            _ = try SignalServerClientCompat.testOnlyDecodeLookupConnectionCodeResponse(lookupUnknownAlgorithm)
        }
    }

    func testCurrentPathSessionRefreshRequiresSignalingWebSocketPath() throws {
        let validRefreshData = try JSONSerialization.data(
            withJSONObject: [
                "sessionId": "SESSION123",
                "role": "responder",
                "sessionToken": "session-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com",
                "wsPath": "/tenant/ws",
                "serverBuildFingerprint": "test-build",
                "sessionTokenGeneration": "session-generation",
                "mediaTokenGeneration": "media-generation"
            ],
            options: [.sortedKeys]
        )
        let refresh = try SignalServerClientCompat.testOnlyDecodeSessionRefreshResponse(
            validRefreshData,
            sessionId: "SESSION123",
            role: "responder"
        )
        XCTAssertEqual(refresh.signalingServerOrigin, "https://signal.example.com")
        XCTAssertEqual(refresh.wsPath, "/tenant/ws")

        let missingPathData = try JSONSerialization.data(
            withJSONObject: [
                "sessionId": "SESSION123",
                "role": "responder",
                "sessionToken": "session-token",
                "turnAdmissionToken": "turn-token",
                "mediaAdmissionToken": "media-token",
                "expiresIn": 300,
                "signalingServerOrigin": "https://signal.example.com"
            ],
            options: [.sortedKeys]
        )
        XCTAssertThrowsError(
            try SignalServerClientCompat.testOnlyDecodeSessionRefreshResponse(
                missingPathData,
                sessionId: "SESSION123",
                role: "responder"
            )
        )
    }

    @MainActor
    func testSignalingRecoveryIsSuppressedDuringLocalTeardown() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: true,
                isSessionConnecting: false,
                suppressRecovery: false
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: true,
                isSessionConnecting: false,
                suppressRecovery: true
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldScheduleSignalingRecovery(
                isTransportEstablished: false,
                isSessionConnecting: false,
                suppressRecovery: false
            )
        )
    }

    @MainActor
    func testPostTransportICEFailuresDeferToSharedRecovery() {
        XCTAssertTrue(
            CrossNetworkWebRTCManager.shouldDeferSignalingSendRecovery(
                isHandshakeComplete: true,
                suppressRecovery: false,
                messageType: .iceCandidate
            )
        )
        XCTAssertTrue(
            CrossNetworkWebRTCManager.shouldDeferSignalingSendRecovery(
                isHandshakeComplete: true,
                suppressRecovery: false,
                messageType: .offer
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldDeferSignalingSendRecovery(
                isHandshakeComplete: true,
                suppressRecovery: false,
                messageType: .leave
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldDeferSignalingSendRecovery(
                isHandshakeComplete: true,
                suppressRecovery: true,
                messageType: .iceCandidate
            )
        )
        XCTAssertFalse(
            CrossNetworkWebRTCManager.shouldDeferSignalingSendRecovery(
                isHandshakeComplete: false,
                suppressRecovery: false,
                messageType: .iceCandidate
            )
        )
    }
}

private enum WebRTCSignalingFaultInjectionTestError: Error {
    case reconnectFailed
    case sendFailed
    case timedOut
}

@available(iOS 17.0, *)
private func framedPayload(_ payload: Data) -> Data {
    var framed = Data()
    var length = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
    framed.append(payload)
    return framed
}

@available(iOS 17.0, *)
private func repositorySource(_ relativePath: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourceURL = root.appendingPathComponent(relativePath)
    return try readRepositorySourceForSourceShapeTests(at: sourceURL)
}

@available(iOS 17.0, *)
private func assertEndpointValidationPrecedesTokenCaching(
    in source: String,
    sectionStart: String,
    sectionEnd: String,
    endpointVariable: String,
    tokenWrite: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard let startRange = source.range(of: sectionStart),
          let endRange = source.range(of: sectionEnd, range: startRange.upperBound..<source.endIndex) else {
        XCTFail("Missing source section \(sectionStart)", file: file, line: line)
        return
    }
    let section = source[startRange.lowerBound..<endRange.lowerBound]
    guard let endpointRange = section.range(of: endpointVariable),
          let tokenRange = section.range(of: tokenWrite) else {
        XCTFail("Missing endpoint validation or token write in \(sectionStart)", file: file, line: line)
        return
    }
    XCTAssertLessThan(endpointRange.lowerBound, tokenRange.lowerBound, file: file, line: line)
}

@available(iOS 17.0, *)
private func assertSignalServerCompatMalformedResponse(
    _ label: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    operation: () throws -> Void
) {
    XCTAssertThrowsError(try operation(), file: file, line: line) { error in
        guard case SignalServerClientCompat.ClientError.malformedResponse = error else {
            XCTFail("Expected malformed response for \(label), got \(error)", file: file, line: line)
            return
        }
    }
}

@available(iOS 17.0, *)
private func assertSourceOrder(
    in source: String,
    first: String,
    second: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard let firstRange = source.range(of: first),
          let secondRange = source.range(of: second) else {
        XCTFail("Missing source fragments for order assertion", file: file, line: line)
        return
    }
    XCTAssertLessThan(firstRange.lowerBound, secondRange.lowerBound, file: file, line: line)
}

@available(iOS 17.0, *)
private actor RetryProbe {
    private var attempts: Int = 0
    private var reconnects: Int = 0
    private var sleeps: Int = 0

    func nextAttempt() -> Int {
        attempts += 1
        return attempts
    }

    func recordReconnect() {
        reconnects += 1
    }

    func recordSleep(_ duration: Duration) {
        _ = duration
        sleeps += 1
    }

    func attemptCount() -> Int { attempts }
    func reconnectCount() -> Int { reconnects }
    func sleepCount() -> Int { sleeps }
}

@available(iOS 17.0, *)
@MainActor
private final class SignalingAttemptState {
    var isCurrent = true
    var handshakeComplete = false
    var validationCount = 0
}

@available(iOS 17.0, *)
private actor AsyncOneShotTestLatch {
    private var isSignaled = false
    private var waiter: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?

    func signal() {
        guard !isSignaled else { return }
        isSignaled = true
        timeoutTask?.cancel()
        timeoutTask = nil
        let waitingContinuation = waiter
        waiter = nil
        waitingContinuation?.resume(returning: true)
    }

    func wait(timeout: Duration) async -> Bool {
        if isSignaled { return true }
        precondition(waiter == nil, "AsyncOneShotTestLatch supports exactly one waiter")

        return await withCheckedContinuation { continuation in
            if isSignaled {
                continuation.resume(returning: true)
                return
            }

            waiter = continuation
            timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch is CancellationError {
                    return
                } catch {
                    await self?.timeOutWaiterIfNeeded()
                    return
                }
                await self?.timeOutWaiterIfNeeded()
            }
        }
    }

    private func timeOutWaiterIfNeeded() {
        guard !isSignaled, let waitingContinuation = waiter else { return }
        timeoutTask = nil
        waiter = nil
        waitingContinuation.resume(returning: false)
    }
}

@available(iOS 17.0, *)
private final class FrozenAuthenticationDependencyProbe: Sendable {
    private let recorded = OSAllocatedUnfairLock(initialState: [String: Int]())

    func record(_ name: String) { recorded.withLock { $0[name, default: 0] += 1 } }
    var calls: [String: Int] { recorded.withLock { $0 } }
}

private enum FrozenAuthenticationDependencyError: Error {
    case unexpectedAccess(String)
}

@available(iOS 17.0, *)
private func frozenUnusedAuthenticationDependencies(_ probe: FrozenAuthenticationDependencyProbe) throws
    -> SignalServerClientCompat.AuthenticationDependencies {
    let otherToken = try makeAuthTestJWT(subject: "other-user", tenantID: "other-tenant", expiration: 4_102_444_800)
    return .init(
        accessTokenOverride: { probe.record("environment-bearer"); return otherToken },
        tenantIDOverride: { probe.record("environment-tenant"); return "other-tenant" },
        loadPersistedSession: {
            probe.record("persisted-session"); throw FrozenAuthenticationDependencyError.unexpectedAccess("persisted-session")
        },
        refreshSession: { _ in
            probe.record("refresh"); throw FrozenAuthenticationDependencyError.unexpectedAccess("refresh")
        },
        validateRefreshedAccessToken: { _ in
            probe.record("validate-refresh"); throw FrozenAuthenticationDependencyError.unexpectedAccess("validate-refresh")
        },
        replacePersistedSession: { _, _ in
            probe.record("replace-session"); throw FrozenAuthenticationDependencyError.unexpectedAccess("replace-session")
        },
        resolveSession: {
            probe.record("resolver"); throw FrozenAuthenticationDependencyError.unexpectedAccess("resolver")
        })
}

private enum AuthRequestTestError: Error {
    case unexpectedRefresh
    case timedOutWaitingForConcurrentLoads
    case timedOutWaitingForRefreshCallers
    case timedOutWaitingForRequestCancellation
    case timedOutWaitingForRegistrationRequest
    case timedOutWaitingForAuthorityRecovery
    case missingRequestBody
    case requestBodyTooLarge
    case malformedRequestBody
}

@available(iOS 17.0, *)
private func makeAuthTestJWT(
    subject: String,
    tenantID: String,
    expiration: TimeInterval
) throws -> String {
    func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    let header = try JSONSerialization.data(
        withJSONObject: ["alg": "ES256", "typ": "JWT"],
        options: [.sortedKeys]
    )
    let payload = try JSONSerialization.data(
        withJSONObject: [
            "sub": subject,
            "app_metadata": ["tenant_id": tenantID],
            "exp": expiration
        ],
        options: [.sortedKeys]
    )
    return "\(base64URL(header)).\(base64URL(payload)).test-signature"
}

@available(iOS 17.0, *)
private func makeAuthTestSession(
    token: String,
    refreshToken: String? = nil,
    userID: String,
    tenantID: String
) -> AuthSession {
    AuthSession(
        accessToken: token,
        refreshToken: refreshToken,
        userIdentifier: userID,
        displayName: "Test User",
        nebulaId: tenantID,
        issuedAt: Date(timeIntervalSince1970: 1_900_000_000)
    )
}

@available(iOS 17.0, *)
private func makeAuthTestProtocolBinding() throws -> ProtocolIdentityBindingCompat {
    try ProtocolIdentityBindingCompat(
        deviceId: "test-device-0001",
        protocolSigningAlgorithm: .ed25519,
        protocolPublicKeyBytes: Data(repeating: 0xA5, count: 32)
    )
}

@available(iOS 17.0, *)
private func makeAuthenticatedRequestTestURLSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AuthenticatedRequestURLProtocol.self]
    return URLSession(configuration: configuration)
}

@available(iOS 17.0, *)
private func waitForAuthSessionLoads(
    _ repository: AuthSessionRepositoryProbe,
    minimumCount: Int
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while await repository.loadCount() < minimumCount {
        guard clock.now < deadline else {
            throw AuthRequestTestError.timedOutWaitingForConcurrentLoads
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@available(iOS 17.0, *)
private func waitForAuthRefreshCallerCount(
    _ expectedCount: Int,
    probe: SingleFlightAuthRefreshProbe
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while await probe.callerCount() < expectedCount {
        guard clock.now < deadline else {
            throw AuthRequestTestError.timedOutWaitingForRefreshCallers
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@available(iOS 17.0, *)
private actor SequentialAuthSessionLoader {
    private let sessions: [AuthSession]
    private var loads = 0

    init(sessions: [AuthSession]) {
        precondition(!sessions.isEmpty)
        self.sessions = sessions
    }

    func load() -> AuthSession? {
        defer { loads += 1 }
        return sessions[min(loads, sessions.count - 1)]
    }

    func loadCount() -> Int { loads }
}

@available(iOS 17.0, *)
private actor AuthSessionRepositoryProbe {
    private var session: AuthSession
    private var loads = 0
    private var replacements = 0
    private var replacementAttempts = 0
    private var exactReplays = 0

    init(session: AuthSession) {
        self.session = session
    }

    func load() -> AuthSession? {
        loads += 1
        return session
    }

    func replace(expected: AuthSession, with replacement: AuthSession) -> Bool {
        replacementAttempts += 1
        if session == replacement {
            exactReplays += 1
            return true
        }
        guard session == expected else { return false }
        session = replacement
        replacements += 1
        return true
    }

    func install(_ replacement: AuthSession) {
        session = replacement
    }

    func loadCount() -> Int { loads }
    func replaceCount() -> Int { replacements }
    func replaceAttemptCount() -> Int { replacementAttempts }
    func exactReplayCount() -> Int { exactReplays }
    func currentSession() -> AuthSession { session }
}

@available(iOS 17.0, *)
private actor AuthRefreshReleaseGate {
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            if isReleased {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func release() {
        guard !isReleased else { return }
        isReleased = true
        let waiting = waiters
        waiters.removeAll(keepingCapacity: false)
        for continuation in waiting {
            continuation.resume()
        }
    }
}

@available(iOS 17.0, *)
private actor SingleFlightAuthRefreshProbe {
    private let response: AuthSession
    private let releaseGate = AuthRefreshReleaseGate()
    private var inFlight: Task<AuthSession, Never>?
    private var callers = 0
    private var exchanges = 0

    init(response: AuthSession) {
        self.response = response
    }

    func refresh(token: String) async throws -> AuthSession {
        guard token == "refresh-original" else {
            throw AuthRequestTestError.unexpectedRefresh
        }
        callers += 1
        if let inFlight {
            return await inFlight.value
        }

        exchanges += 1
        let response = response
        let releaseGate = releaseGate
        let task = Task {
            await releaseGate.wait()
            return response
        }
        inFlight = task
        return await task.value
    }

    func release() async {
        await releaseGate.release()
    }

    func callerCount() -> Int { callers }
    func exchangeCount() -> Int { exchanges }
}

@available(iOS 17.0, *)
private actor BlockingAuthRefreshProbe {
    private let response: AuthSession
    private var count = 0
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(response: AuthSession) {
        self.response = response
    }

    func refresh(token: String) async throws -> AuthSession {
        guard token == "refresh-original" else {
            throw AuthRequestTestError.unexpectedRefresh
        }
        count += 1
        if !isReleased {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }
        return response
    }

    func release() {
        isReleased = true
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }

    func refreshCount() -> Int { count }
}

@available(iOS 17.0, *)
private actor BlockingAuthorityRecoveryProbe {
    private var count = 0
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    func recover() async -> Bool {
        count += 1
        if !isReleased {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }
        return true
    }

    func release() {
        isReleased = true
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }

    func recoveryCount() -> Int { count }
}

@available(iOS 17.0, *)
private final class AuthenticatedRequestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let maximumRequestBodyBytes = 64 * 1_024
    private static let lock = NSLock()
    nonisolated(unsafe) private static var capturedRequests: [URLRequest] = []
    private static let completeBodyDeliveryCount = OSAllocatedUnfairLock(initialState: 0)
    nonisolated(unsafe) private static var registrationFingerprintOverride: String?
    nonisolated(unsafe) private static var registrationUserIDOverride: String?
    nonisolated(unsafe) private static var rotationChallengeTenantIDOverride: String?
    nonisolated(unsafe) private static var rotationChallengeUserIDOverride: String?
    nonisolated(unsafe) private static var blockedRegistrationBudget = 0
    nonisolated(unsafe) private static var registrationStopCount = 0
    nonisolated(unsafe) private static var registrationEvents: [String] = []
    private let instanceLock = NSLock()
    private var isBlockingRegistration = false
    private var blockingRegistrationTenantID: String?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let missingAccountVersions = request.url?.path == "/api/devices/list" &&
            (request.value(forHTTPHeaderField: "X-SkyBridge-Client-Version") == nil ||
             request.value(forHTTPHeaderField: "X-SkyBridge-Protocol-Version") == nil)
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: missingAccountVersions ? 426 : 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let tenantID = request.value(forHTTPHeaderField: "X-SkyBridge-Tenant-Id") ?? "missing"
        let body: [String: Any]
        var capturedRequest = request
        if request.url?.path == "/api/devices/list" {
            // Match the deployed server: GET without version headers is rejected, even
            // when the same client's version-bearing POST heartbeat is accepted.
            if missingAccountVersions {
                body = ["error": "client_version_too_old"]
            } else {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func value(_ name: String) -> String { query.first { $0.name == name }?.value ?? "missing" }
                body = ["generatedAt": 2_000_000_000_000 as Int64, "callerDeviceId": value("deviceId"),
                    "truncated": false, "devices": [[
                        "deviceId": value("deviceId"), "status": "active",
                        "protocolSigningAlgorithm": value("protocolSigningAlgorithm"),
                        "protocolPublicKeyFingerprint": value("protocolPublicKeyFingerprint"),
                        "online": true, "isCaller": true
                    ]]]
            }
        } else if request.url?.path == "/api/devices/identity-rotation/challenge" {
            do {
                let requestData = try Self.requestBodyData(from: request)
                capturedRequest.httpBodyStream = nil
                capturedRequest.httpBody = requestData
                body = try Self.makeIdentityRotationChallengeResponse(
                    request: request,
                    requestData: requestData,
                    authenticatedTenantID: tenantID
                )
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
        } else if request.url?.path == "/api/devices/register-current" {
            let requestData: Data
            let requestDeviceID: String
            let requestSigningAlgorithm: String
            let requestFingerprint: String
            let requestDeviceName: String
            do {
                requestData = try Self.requestBodyData(from: request)
                guard let decoded = try JSONSerialization.jsonObject(with: requestData)
                    as? [String: Any],
                      let deviceID = decoded["deviceId"] as? String,
                      let signingAlgorithm = decoded["protocolSigningAlgorithm"] as? String,
                      let fingerprint = decoded["protocolPublicKeyFingerprint"] as? String,
                      let deviceName = decoded["deviceName"] as? String else {
                    throw AuthRequestTestError.malformedRequestBody
                }
                requestDeviceID = deviceID
                requestSigningAlgorithm = signingAlgorithm
                requestFingerprint = fingerprint
                requestDeviceName = deviceName
                capturedRequest.httpBodyStream = nil
                capturedRequest.httpBody = requestData
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            Self.lock.lock()
            let overriddenFingerprint = Self.registrationFingerprintOverride
            let overriddenUserID = Self.registrationUserIDOverride
            Self.lock.unlock()
            body = [
                "registered": true,
                "activated": true,
                "device": [
                    "tenant_id": tenantID,
                    "user_id": overriddenUserID ?? "user-123",
                    "device_id": requestDeviceID,
                    "protocol_signing_algorithm": requestSigningAlgorithm,
                    "protocol_public_key_fingerprint": overriddenFingerprint
                        ?? requestFingerprint,
                    "device_name": requestDeviceName,
                    "status": "active",
                    "approval_method": "authenticated-bootstrap"
                ]
            ]
        } else {
            body = [
                "challengeId": "challenge-123",
                "nonce": "nonce-123",
                "tenantId": tenantID,
                "userId": "user-123",
                "deviceId": "test-device-0001",
                "clientIpHash": "client-ip-hash",
                "clientVersion": "1.0.0",
                "protocolVersion": "1",
                "state": "pending",
                "issuedAt": 2_000_000_000_000 as Int64,
                "expiresAt": 2_000_000_060_000 as Int64
            ]
        }
        Self.lock.lock()
        let shouldBlockRegistration = request.url?.path == "/api/devices/register-current"
            && Self.blockedRegistrationBudget > 0
        if request.url?.path == "/api/devices/register-current" {
            Self.registrationEvents.append("start:\(tenantID)")
        }
        if shouldBlockRegistration {
            Self.blockedRegistrationBudget -= 1
            instanceLock.lock()
            isBlockingRegistration = true
            blockingRegistrationTenantID = tenantID
            instanceLock.unlock()
        }
        Self.capturedRequests.append(capturedRequest)
        Self.lock.unlock()
        if shouldBlockRegistration {
            return
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            Self.completeBodyDeliveryCount.withLock { $0 += 1 }
            if request.url?.path == "/api/devices/register-current" {
                Self.lock.lock()
                Self.registrationEvents.append("finish:\(tenantID)")
                Self.lock.unlock()
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        Self.lock.lock()
        instanceLock.lock()
        let wasBlockingRegistration = isBlockingRegistration
        let stoppedTenantID = blockingRegistrationTenantID
        isBlockingRegistration = false
        blockingRegistrationTenantID = nil
        instanceLock.unlock()
        if wasBlockingRegistration {
            Self.registrationStopCount += 1
            if let stoppedTenantID {
                Self.registrationEvents.append("stop:\(stoppedTenantID)")
            }
        }
        Self.lock.unlock()
    }

    private static func requestBodyData(from request: URLRequest) throws -> Data {
        if let body = request.httpBody {
            guard !body.isEmpty else { throw AuthRequestTestError.missingRequestBody }
            guard body.count <= maximumRequestBodyBytes else {
                throw AuthRequestTestError.requestBodyTooLarge
            }
            return body
        }
        guard let stream = request.httpBodyStream else {
            throw AuthRequestTestError.missingRequestBody
        }
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let bytesRead = stream.read(&buffer, maxLength: buffer.count)
            if bytesRead < 0 {
                throw stream.streamError ?? URLError(.cannotDecodeContentData)
            }
            if bytesRead == 0 {
                break
            }
            guard body.count <= maximumRequestBodyBytes - bytesRead else {
                throw AuthRequestTestError.requestBodyTooLarge
            }
            body.append(buffer, count: bytesRead)
        }
        guard !body.isEmpty else { throw AuthRequestTestError.missingRequestBody }
        return body
    }

    private static func makeIdentityRotationChallengeResponse(
        request: URLRequest,
        requestData: Data,
        authenticatedTenantID: String
    ) throws -> [String: Any] {
        guard let decoded = try JSONSerialization.jsonObject(with: requestData)
                as? [String: Any],
              let requestID = request.value(forHTTPHeaderField: "Idempotency-Key"),
              let deviceID = decoded["deviceId"] as? String,
              let oldAlgorithmRaw = decoded["protocolSigningAlgorithm"] as? String,
              let oldAlgorithm = ProtocolSigningAlgorithm(rawValue: oldAlgorithmRaw),
              let oldFingerprint = decoded["protocolPublicKeyFingerprint"] as? String,
              let oldPublicKeyBase64 = decoded["protocolPublicKeyBytes"] as? String,
              let oldPublicKey = Data(base64Encoded: oldPublicKeyBase64),
              let newAlgorithmRaw = decoded["newProtocolSigningAlgorithm"] as? String,
              let newAlgorithm = ProtocolSigningAlgorithm(rawValue: newAlgorithmRaw),
              let newFingerprint = decoded["newProtocolPublicKeyFingerprint"] as? String,
              let newPublicKeyBase64 = decoded["newProtocolPublicKeyBytes"] as? String,
              let newPublicKey = Data(base64Encoded: newPublicKeyBase64),
              let clientVersion = decoded["clientVersion"] as? String,
              let protocolVersion = decoded["protocolVersion"] as? String else {
            throw AuthRequestTestError.malformedRequestBody
        }

        lock.lock()
        let tenantID = rotationChallengeTenantIDOverride ?? authenticatedTenantID
        let userID = rotationChallengeUserIDOverride ?? "user-123"
        lock.unlock()

        let oldIdentity = try ProtocolIdentityBindingCompat(
            deviceId: deviceID,
            protocolSigningAlgorithm: oldAlgorithm,
            protocolPublicKeyBytes: oldPublicKey,
            protocolPublicKeyFingerprint: oldFingerprint
        )
        let newIdentity = try ProtocolIdentityBindingCompat(
            deviceId: deviceID,
            protocolSigningAlgorithm: newAlgorithm,
            protocolPublicKeyBytes: newPublicKey,
            protocolPublicKeyFingerprint: newFingerprint
        )
        let rotationID = "11111111-2222-4333-8444-555555555555"
        let issuedAt: Int64 = 2_000_000_000_000
        let expiresAt: Int64 = issuedAt + 60_000
        let nonce = Data(repeating: 0xC3, count: 32)
        let transcript = try DeviceIdentityRotationTranscriptCompat(
            rotationID: rotationID,
            nonce: nonce,
            expiresAtMilliseconds: expiresAt,
            tenantID: tenantID,
            userID: userID,
            deviceID: deviceID,
            oldGeneration: 7,
            oldIdentity: oldIdentity,
            newIdentity: newIdentity
        )
        let canonicalNonce = nonce.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        return [
            "requestId": requestID,
            "rotationId": rotationID,
            "nonce": canonicalNonce,
            "state": "issued",
            "issuedAt": issuedAt,
            "expiresAt": expiresAt,
            "transcriptVersion": Int(DeviceIdentityRotationTranscriptCompat.version),
            "transcriptHash": transcript.sha256Hex,
            "transcriptBase64": transcript.encoded.base64EncodedString(),
            "tenantId": tenantID,
            "userId": userID,
            "deviceId": deviceID,
            "oldGeneration": 7,
            "oldProtocolSigningAlgorithm": oldAlgorithm.rawValue,
            "oldProtocolPublicKeyFingerprint": oldFingerprint,
            "newProtocolSigningAlgorithm": newAlgorithm.rawValue,
            "newProtocolPublicKeyFingerprint": newFingerprint,
            "clientVersion": clientVersion,
            "protocolVersion": protocolVersion
        ]
    }

    static func reset() {
        lock.lock()
        capturedRequests.removeAll(keepingCapacity: false)
        completeBodyDeliveryCount.withLock { $0 = 0 }
        registrationFingerprintOverride = nil
        registrationUserIDOverride = nil
        rotationChallengeTenantIDOverride = nil
        rotationChallengeUserIDOverride = nil
        blockedRegistrationBudget = 0
        registrationStopCount = 0
        registrationEvents.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    static func blockNextRegistration() {
        lock.lock()
        blockedRegistrationBudget += 1
        lock.unlock()
    }

    static func blockedRegistrationStopCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return registrationStopCount
    }

    static func recordedRegistrationEvents() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return registrationEvents
    }

    static func setRegistrationFingerprintOverride(_ value: String?) {
        lock.lock()
        registrationFingerprintOverride = value
        lock.unlock()
    }

    static func setRegistrationUserIDOverride(_ value: String?) {
        lock.lock()
        registrationUserIDOverride = value
        lock.unlock()
    }

    static func setRotationChallengeScopeOverride(
        tenantID: String?,
        userID: String?
    ) {
        lock.lock()
        rotationChallengeTenantIDOverride = tenantID
        rotationChallengeUserIDOverride = userID
        lock.unlock()
    }

    static func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequests
    }

    static func deliveredCompleteBodyCount() -> Int {
        completeBodyDeliveryCount.withLock { $0 }
    }
}

@available(iOS 17.0, *)
private func makeSignalingBoundaryAuthenticationDependencies() throws
    -> SignalServerClientCompat.AuthenticationDependencies {
    let token = try makeAuthTestJWT(
        subject: "boundary-user",
        tenantID: "boundary-tenant",
        expiration: 4_102_444_800
    )
    let session = makeAuthTestSession(
        token: token,
        userID: "boundary-user",
        tenantID: "boundary-tenant"
    )
    return SignalServerClientCompat.AuthenticationDependencies(
        accessTokenOverride: { "" },
        tenantIDOverride: { "" },
        loadPersistedSession: { session },
        refreshSession: { _ in throw AuthRequestTestError.unexpectedRefresh },
        validateRefreshedAccessToken: { _ in throw AuthRequestTestError.unexpectedRefresh },
        replacePersistedSession: { _, _ in throw AuthRequestTestError.unexpectedRefresh }
    )
}

@available(iOS 17.0, *)
private func makeSignalingBoundaryURLSession(_ protocolClass: AnyClass) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [protocolClass]
    return URLSession(configuration: configuration)
}

@available(iOS 17.0, *)
private func waitForHangingSignalingRequestCancellation() async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while !HangingSignalingURLProtocol.wasStopped {
        guard clock.now < deadline else {
            throw AuthRequestTestError.timedOutWaitingForRequestCancellation
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@available(iOS 17.0, *)
private class SignalingBoundaryURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    func makeResponse(contentLength: Int? = nil) -> HTTPURLResponse? {
        guard let url = request.url else { return nil }
        var headers = ["Content-Type": "application/json"]
        if let contentLength {
            headers["Content-Length"] = String(contentLength)
        }
        return HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
    }

    override func stopLoading() {}
}

@available(iOS 17.0, *)
private final class OversizedSignalingURLProtocol: SignalingBoundaryURLProtocol, @unchecked Sendable {
    override func startLoading() {
        // Intentionally omit Content-Length: the incremental byte cap must remain
        // authoritative when the peer does not declare a response size.
        guard let response = makeResponse() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: 1_024))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@available(iOS 17.0, *)
private final class TimedOutSignalingURLProtocol: SignalingBoundaryURLProtocol, @unchecked Sendable {
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }
}

@available(iOS 17.0, *)
private final class HangingSignalingURLProtocol: SignalingBoundaryURLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stopped = false

    override func startLoading() {
        guard let response = makeResponse() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() {
        Self.lock.lock()
        Self.stopped = true
        Self.lock.unlock()
    }

    static func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    static var wasStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Bool = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

@available(iOS 17.0, *)
final class WebRTCJoinReceiptTests: XCTestCase {
    func testOptionalJoinReceiptFieldsPreserveOldWireBytesAndDecodeIdentically() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let old = WebRTCSignalingEnvelope.Payload(sdp: "previous")
        XCTAssertEqual(try encoder.encode(old), Data(#"{"sdp":"previous"}"#.utf8))
        let wire = Data(#"{"joinReceiptNonce":"AQID","joinReceiptSignature":"BAUG","joinReceiptVersion":1}"#.utf8)
        let decoded = try JSONDecoder().decode(WebRTCSignalingEnvelope.Payload.self, from: wire)
        XCTAssertEqual(decoded.joinReceiptVersion, 1)
        XCTAssertEqual(decoded.joinReceiptNonce, Data([1,2,3]))
        XCTAssertEqual(decoded.joinReceiptSignature, Data([4,5,6]))
        XCTAssertEqual(try encoder.encode(decoded), wire)
    }

    func testTransportReadyAndCachedKeysCannotOpenTheLinuxReceiptGate() throws {
        typealias Admission = WebRTCJoinReceipt.Admission
        let state = try Admission.initial(offerer: true, algorithm: .mlDSA65, platform: "Ubuntu", version: 1)
        XCTAssertEqual(state, .awaiting)
        XCTAssertFalse(state.readyToInitiate)
        XCTAssertTrue(Admission.verified.readyToInitiate)
        XCTAssertThrowsError(try Admission.initial(offerer: true, algorithm: .mlDSA65, platform: "Ubuntu", version: nil))
        XCTAssertThrowsError(try Admission.initial(offerer: true, algorithm: .mlDSA65, platform: "Ubuntu", version: 2))
        XCTAssertEqual(try Admission.initial(offerer: false, algorithm: .mlDSA65, platform: "Ubuntu", version: 1), .notRequired)
        XCTAssertEqual(try Admission.initial(offerer: true, algorithm: .mlDSA65, platform: "macOS", version: nil), .notRequired)
    }

    #if HAS_APPLE_PQC_SDK
    @available(iOS 26.0, *)
    func testSignedReceiptRejectsChangedInventoryAndAnotherAuthority() async throws {
        let signer = try MLDSA65.PrivateKey()
        let unrelated = try MLDSA65.PrivateKey()
        let sender = "123e4567-e89b-12d3-a456-426614174000"
        let receiver = "123e4567-e89b-12d3-a456-426614174001"
        var join = WebRTCSignalingEnvelope.Payload(protocolSigningAlgorithm: .mlDSA65,
            protocolPublicKeyFingerprint: String(repeating: "ab", count: 32),
            kemPublicKeys: [.init(suiteWireId: 0x12, publicKey: Data(repeating: 0x97, count: 1216))])
        join.joinReceiptNonce = Data(0..<32)
        let message = try WebRTCJoinReceipt.transcript(sessionID: "room", sender: sender, receiver: receiver, join: join)
        let signature = try signer.signature(for: message)
        try await WebRTCJoinReceipt.verify(signature, sessionID: "room", sender: sender, receiver: receiver,
                                           join: join, validatingPublicKey: signer.publicKey.rawRepresentation)
        for altered in [false, true] {
            if altered { join.kemPublicKeys = [.init(suiteWireId: 0x12, publicKey: Data(repeating: 0x96, count: 1216))] }
            do {
                try await WebRTCJoinReceipt.verify(signature, sessionID: "room", sender: sender, receiver: receiver,
                    join: join, validatingPublicKey: (altered ? signer : unrelated).publicKey.rawRepresentation)
                XCTFail("A receipt from another authority or another KEM inventory was accepted")
            } catch CurrentPathJoinBootstrapError.invalidReceipt {
                continue
            }
        }
    }
    #endif

    func testLinuxReceiptCommitsToThisRoomReceiverNonceAndKEM() throws {
        let a = "123e4567-e89b-12d3-a456-426614174000"
        let b = "123e4567-e89b-12d3-a456-426614174001"
        var join = WebRTCSignalingEnvelope.Payload(protocolSigningAlgorithm: .mlDSA65,
            protocolPublicKeyFingerprint: String(repeating: "ab", count: 32),
            kemPublicKeys: [.init(suiteWireId: 0x12, publicKey: Data(repeating: 0x97, count: 1216))])
        join.joinReceiptNonce = Data(0..<32)
        let bytes = try WebRTCJoinReceipt.transcript(sessionID: "room-vector", sender: a, receiver: b, join: join)
        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), "53915a7c1df929556aa44f9ed264dd5270e7efe2d9e1717b5011f3b32bcb2b28")
        XCTAssertNotEqual(try WebRTCJoinReceipt.transcript(sessionID: "room-other", sender: a, receiver: b, join: join), bytes)
        XCTAssertNotEqual(try WebRTCJoinReceipt.transcript(sessionID: "room-vector", sender: b, receiver: a, join: join), bytes)
        join.joinReceiptNonce = Data(repeating: 0, count: 32)
        XCTAssertNotEqual(try WebRTCJoinReceipt.transcript(sessionID: "room-vector", sender: a, receiver: b, join: join), bytes)
        join.kemPublicKeys = (join.kemPublicKeys ?? []) + (join.kemPublicKeys ?? [])
        XCTAssertThrowsError(try WebRTCJoinReceipt.transcript(sessionID: "room-vector", sender: a, receiver: b, join: join))
    }
}
