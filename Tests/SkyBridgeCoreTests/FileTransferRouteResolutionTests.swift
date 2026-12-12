import XCTest
import Network
@testable import SkyBridgeCore

@MainActor
final class FileTransferRouteResolutionTests: XCTestCase {
    func testBonjourConnectionUsesIdentityExchangePeerForPublishedFileRoute() async throws {
        let peerID = UUID().uuidString.lowercased()
        let routeID = "bonjour:test-\(UUID().uuidString)._skybridge._tcp.local."
        let socket = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { socket.cancel() }
        let connection = P2PConnection(
            device: P2PDevice(
                id: routeID, name: "Same display name", type: .iOS,
                address: "127.0.0.1", port: 9, osVersion: "test",
                capabilities: [], publicKey: Data(), lastSeen: Date()
            ),
            connection: socket
        )
        // Model the already accepted encrypted identity exchange, not a new handshake.
        connection.testingSetClassicTransferRemoteIdentity(deviceId: peerID)
        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: peerID, displayName: "Same display name", address: "127.0.0.1",
            cryptoKind: "PQC", suite: "X-Wing",
            routeDescriptor: .init(
                peerId: peerID, deviceName: "Same display name",
                displayAddress: "127.0.0.1", transferAddress: "127.0.0.1",
                transferPort: 8080, routeSource: .inbound
            )
        )
        defer { ConnectionPresenceService.shared.markDisconnected(peerId: peerID) }
        let historyStore = CodablePersistenceStore<[PersistedFileTransferHistoryEntry]>(
            location: .protectedApplicationSupport(path: "FileTransferRouteTests/\(UUID().uuidString).json"),
            rootDirectoryName: "SkyBridgeStateTests"
        )
        defer { XCTAssertNoThrow(try historyStore.remove()) }
        let manager = FileTransferManager(historyStore: historyStore)
        let oldSelection = await manager.resolveActivePeerRoutes(
            matchingPeerIds: [connection.device.deviceId], preferredDeviceName: "Same display name"
        )
        XCTAssertTrue(oldSelection.isEmpty, "A route label must not gain identity through a name match.")
        let selected = await manager.resolveActivePeerRoutes(
            matchingPeerIds: [connection.classicTransferResolvedPeerDeviceId()]
        )
        XCTAssertEqual(connection.classicTransferResolvedPeerDeviceId(), "id:\(peerID)")
        XCTAssertEqual(selected.map(\.deviceId), ["id:\(peerID)"])
        XCTAssertEqual(selected.first?.port, 8080)
    }

    func testRouteRetryPolicyRequiresExactlyOneNormalizedTarget() {
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.hasSingleTarget(
                deviceIDs: [" Peer-A ", "peer-a", "PEER-A"]
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.hasSingleTarget(
                deviceIDs: ["peer-a", "peer-b"]
            )
        )
        XCTAssertFalse(ClassicTransferRouteRetryPolicy.hasSingleTarget(deviceIDs: []))
        XCTAssertFalse(ClassicTransferRouteRetryPolicy.hasSingleTarget(deviceIDs: ["  "]))
    }

    func testRouteRetryPolicyOnlyAllowsConnectionStageFailures() {
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: NWError.posix(.ECONNREFUSED)
            )
        )
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferError.timeout
            )
        )
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferNetworkError.localNetworkPermissionDenied
            )
        )
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferNetworkError.connectionTimeout
            )
        )
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferNetworkError.invalidEndpoint
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferNetworkError.incompleteData
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferError.receiverRejected
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferError.integrityCheckFailed
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferError.secureSessionRequired
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: FileTransferError.transferCancelled
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: NWError.posix(.ECANCELED)
            )
        )
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.shouldTryNextRoute(
                after: NWError.posix(.EACCES)
            )
        )
    }

    func testReceiptTimeoutIsDeliveryAmbiguityNotARouteRetrySignal() {
        let error = FileTransferError.receiptWaitFailed(
            stage: .headerTimeout,
            details: nil
        )
        XCTAssertTrue(
            ClassicTransferRouteRetryPolicy.deliveryConfirmationIsUnknown(after: error)
        )
        XCTAssertFalse(ClassicTransferRouteRetryPolicy.shouldTryNextRoute(after: error))
        XCTAssertFalse(
            ClassicTransferRouteRetryPolicy.deliveryConfirmationIsUnknown(
                after: FileTransferError.receiptWaitFailed(
                    stage: .receiverRejected,
                    details: "rejected"
                )
            )
        )
    }

    func testDiscoveredDeviceConnectionRouteCandidatesUseRealPeerAliasesOnly() {
        let localRecordID = UUID()
        let device = DiscoveredDevice(
            id: localRecordID,
            name: "Camera Mac",
            ipv4: " 192.168.1.9 ",
            ipv6: "fe80::1",
            services: ["_skybridge._tcp"],
            portMap: [:],
            uniqueIdentifier: "bonjour-instance",
            routeIdentifiers: [" route-a ", "BONJOUR-INSTANCE", "route-a"],
            deviceId: "peer-device"
        )

        XCTAssertEqual(
            device.connectionRouteCandidates,
            ["peer-device", "bonjour-instance", "route-a", "192.168.1.9", "fe80::1"]
        )
        XCTAssertFalse(device.connectionRouteCandidates.contains(localRecordID.uuidString))
    }

    func testPublicClassicTransferRejectsInvalidPortBeforeCreatingTransferState() async throws {
        let historyStore = CodablePersistenceStore<[PersistedFileTransferHistoryEntry]>(
            location: .protectedApplicationSupport(
                path: "FileTransferRouteTests/\(UUID().uuidString).json"
            ),
            rootDirectoryName: "SkyBridgeStateTests"
        )
        defer { XCTAssertNoThrow(try historyStore.remove()) }
        let manager = FileTransferManager(historyStore: historyStore)
        do {
            try await manager.sendFile(
                at: URL(fileURLWithPath: "/does/not/exist"),
                to: "peer",
                deviceName: "Peer",
                ipAddress: "127.0.0.1",
                port: 65_536
            )
            XCTFail("Expected invalid port to fail closed")
        } catch let error as FileTransferError {
            guard case .invalidPort = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertTrue(manager.activeTransfers.isEmpty)
        XCTAssertFalse(manager.isTransferring)
    }

    func testResolveActivePeerRoutesPrefersPublishedPresenceRouteDescriptor() async throws {
        let manager = FileTransferManager()
        let peerId = "route-priority-\(UUID().uuidString)"
        defer { ConnectionPresenceService.shared.markDisconnected(peerId: peerId) }

        ConnectionPresenceService.shared.markConnected(
            peerId: peerId,
            displayName: "Compatibility Peer",
            address: "10.0.0.9",
            cryptoKind: "Classic",
            suite: "X25519"
        )

        let preferredRoute = ConnectionPresenceService.PresenceRouteDescriptor(
            peerId: peerId,
            deviceName: "Precise Peer",
            displayAddress: "10.0.0.9",
            transferAddress: "10.0.0.42",
            transferPort: 9443,
            routeSource: .inbound
        )
        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: peerId,
            displayName: "Precise Peer",
            address: "10.0.0.9",
            cryptoKind: "Classic",
            suite: "X25519",
            routeDescriptor: preferredRoute
        )

        let routes = await manager.resolveActivePeerRoutes()
        let selected = try XCTUnwrap(routes.first(where: { $0.deviceId == peerId }))

        XCTAssertEqual(selected.ipAddress, "10.0.0.42")
        XCTAssertEqual(selected.port, 9443)
        XCTAssertEqual(selected.routeSource, "presence:inbound")
    }

    func testResolveActivePeerRoutesFailsClosedWithoutExplicitTransferPort() async throws {
        let manager = FileTransferManager()
        let peerId = "route-missing-\(UUID().uuidString)"
        defer { ConnectionPresenceService.shared.markDisconnected(peerId: peerId) }
        ServiceEndpointRegistry.shared.setFileTransferPort(nil)

        ConnectionPresenceService.shared.markConnected(
            peerId: peerId,
            displayName: "Compatibility Peer",
            address: "10.0.0.9",
            cryptoKind: "Classic",
            suite: "X25519"
        )

        let routes = await manager.resolveActivePeerRoutes()
        XCTAssertFalse(routes.contains(where: { $0.deviceId == peerId }))
    }

    func testResolveActivePeerRoutesDoesNotUseLocalListenerPortAsRemoteRoute() async throws {
        let manager = FileTransferManager()
        let peerId = "route-local-port-\(UUID().uuidString)"
        let oldTransferPort = ServiceEndpointRegistry.shared.snapshot().fileTransferPort
        ServiceEndpointRegistry.shared.setFileTransferPort(49152)
        defer {
            ConnectionPresenceService.shared.markDisconnected(peerId: peerId)
            ServiceEndpointRegistry.shared.setFileTransferPort(oldTransferPort)
        }

        ConnectionPresenceService.shared.markConnected(
            peerId: peerId,
            displayName: "iPad",
            address: "10.0.0.9",
            cryptoKind: "Apple PQC",
            suite: "X-Wing"
        )

        let routes = await manager.resolveActivePeerRoutes()
        XCTAssertFalse(routes.contains(where: { $0.deviceId == peerId }))
    }

    func testResolveActivePeerRoutesCanBindToTargetPeerWhenEndpointIsReused() async throws {
        let manager = FileTransferManager()
        let oldPeerId = "route-old-\(UUID().uuidString)"
        let targetPeerId = "route-target-\(UUID().uuidString)"
        defer {
            ConnectionPresenceService.shared.markDisconnected(peerId: oldPeerId)
            ConnectionPresenceService.shared.markDisconnected(peerId: targetPeerId)
        }

        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: oldPeerId,
            displayName: "Old iPhone",
            address: "10.0.0.42",
            cryptoKind: "Apple PQC",
            suite: "X-Wing",
            routeDescriptor: .init(
                peerId: oldPeerId,
                deviceName: "Old iPhone",
                displayAddress: "10.0.0.42",
                transferAddress: "10.0.0.42",
                transferPort: 8080,
                routeSource: .inbound,
                connectedAt: Date().addingTimeInterval(-30)
            )
        )
        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: targetPeerId,
            displayName: "Fresh iPhone",
            address: "10.0.0.42",
            cryptoKind: "Apple PQC",
            suite: "X-Wing",
            routeDescriptor: .init(
                peerId: targetPeerId,
                deviceName: "Fresh iPhone",
                displayAddress: "10.0.0.42",
                transferAddress: "10.0.0.42",
                transferPort: 8080,
                routeSource: .inbound
            )
        )

        let allRoutes = await manager.resolveActivePeerRoutes()
        XCTAssertTrue(allRoutes.contains(where: { $0.deviceId == oldPeerId }))
        XCTAssertTrue(allRoutes.contains(where: { $0.deviceId == targetPeerId }))

        let targetRoutes = await manager.resolveActivePeerRoutes(matchingPeerIds: [targetPeerId])
        XCTAssertFalse(targetRoutes.isEmpty)
        XCTAssertTrue(targetRoutes.allSatisfy { $0.deviceId == targetPeerId })
    }

    func testResolveActivePeerRoutesDoesNotMatchSameNameWhenTargetIdDiffers() async throws {
        let manager = FileTransferManager()
        let oldPeerId = "route-old-\(UUID().uuidString)"
        let targetPeerId = "route-target-\(UUID().uuidString)"
        let sharedName = "Ziang iPhone"
        defer {
            ConnectionPresenceService.shared.markDisconnected(peerId: oldPeerId)
            ConnectionPresenceService.shared.markDisconnected(peerId: targetPeerId)
        }

        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: oldPeerId,
            displayName: sharedName,
            address: "10.0.0.42",
            cryptoKind: "Apple PQC",
            suite: "X-Wing",
            routeDescriptor: .init(
                peerId: oldPeerId,
                deviceName: sharedName,
                displayAddress: "10.0.0.42",
                transferAddress: "10.0.0.42",
                transferPort: 8080,
                routeSource: .inbound,
                connectedAt: Date().addingTimeInterval(-30)
            )
        )
        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: targetPeerId,
            displayName: sharedName,
            address: "10.0.0.43",
            cryptoKind: "Apple PQC",
            suite: "X-Wing",
            routeDescriptor: .init(
                peerId: targetPeerId,
                deviceName: sharedName,
                displayAddress: "10.0.0.43",
                transferAddress: "10.0.0.43",
                transferPort: 8080,
                routeSource: .inbound
            )
        )

        let targetRoutes = await manager.resolveActivePeerRoutes(
            matchingPeerIds: [targetPeerId],
            preferredDeviceName: sharedName
        )

        XCTAssertEqual(targetRoutes.map(\.deviceId), [targetPeerId])
    }

    func testResolveActivePeerRoutesFailsClosedWhenReconnectAliasMissesEvenIfNameMatches() async throws {
        let manager = FileTransferManager()
        let authenticatedPeerId = "31BB9D78-11F6-4843-91EE-0A0C4C003632"
        let reconnectBonjourAlias = "bonjour:iPhone-\(UUID().uuidString)@local."
        let preferredName = "Reconnect iPhone \(UUID().uuidString.prefix(8))"
        defer {
            ConnectionPresenceService.shared.markDisconnected(peerId: authenticatedPeerId)
        }

        _ = ConnectionPresenceService.shared.publishConnectedAtomically(
            peerId: authenticatedPeerId,
            displayName: preferredName,
            address: "10.0.0.44",
            cryptoKind: "Apple PQC",
            suite: "X-Wing",
            routeDescriptor: .init(
                peerId: authenticatedPeerId,
                deviceName: preferredName,
                displayAddress: "10.0.0.44",
                transferAddress: "10.0.0.44",
                transferPort: 8080,
                routeSource: .outbound
            )
        )

        let routes = await manager.resolveActivePeerRoutes(
            matchingPeerIds: [reconnectBonjourAlias],
            preferredDeviceName: preferredName
        )

        XCTAssertTrue(routes.isEmpty)
    }

    func testActivePeerRoutesPreferAuthenticatedSessionOverInboundPresenceForReconnect() {
        let stalePresence = FileTransferManager.ActivePeerRoute(
            deviceId: "id:31bb9d78-11f6-4843-91ee-0a0c4c003632",
            deviceName: "iPhone",
            ipAddress: "fe80::bc:dca9:7759:5a45%en0",
            port: 8080,
            routeSource: "presence:inbound"
        )
        let freshAuthenticated = FileTransferManager.ActivePeerRoute(
            deviceId: "bonjour:iPhone@local.",
            deviceName: "iPhone",
            ipAddress: "fe80::bc:dca9:7759:5a45%en0",
            port: 8080,
            routeSource: "authenticated-session"
        )

        let sorted = FileTransferManager.sortedActivePeerRoutes([stalePresence, freshAuthenticated])

        XCTAssertEqual(sorted.first?.routeSource, "authenticated-session")
        XCTAssertEqual(sorted.first?.deviceId, "bonjour:iPhone@local.")
    }

    func testAuthorityBoundLiveBonjourTransferRouteOutranksHostFallbacks() {
        let liveEndpoint = NWEndpoint.service(
            name: "Bill’s iPad",
            type: BonjourInteropContract.fileTransferServiceType,
            domain: "local.",
            interface: nil
        )
        let liveRoute = FileTransferManager.ActivePeerRoute(
            deviceId: "ios-device-00000001",
            deviceName: "Bill’s iPad",
            ipAddress: "bonjour-service",
            port: 8080,
            routeSource: "live-bonjour-transfer",
            liveEndpoint: liveEndpoint
        )
        let hostFallback = FileTransferManager.ActivePeerRoute(
            deviceId: liveRoute.deviceId,
            deviceName: liveRoute.deviceName,
            ipAddress: "fe80::1%awdl0",
            port: 8080,
            routeSource: "authenticated-session"
        )

        let sorted = FileTransferManager.sortedActivePeerRoutes([
            hostFallback,
            liveRoute
        ])

        XCTAssertEqual(sorted.first?.routeSource, "live-bonjour-transfer")
        XCTAssertEqual(sorted.first?.liveEndpoint, liveEndpoint)
    }

    func testAdvertisedTransferServiceWaitsForLiveRouteBeforeUsingHostFallback() {
        let peerID = "ios-device-00000001"
        let hostFallback = FileTransferManager.ActivePeerRoute(
            deviceId: peerID,
            deviceName: "Bill’s iPad",
            ipAddress: "192.168.0.104",
            port: 8080,
            routeSource: "authenticated-session"
        )
        let advertisedPeer = DiscoveredDevice(
            id: UUID(),
            name: "Bill’s iPad",
            ipv4: "192.168.0.104",
            ipv6: nil,
            services: [
                BonjourInteropContract.controlServiceType,
                BonjourInteropContract.fileTransferServiceType
            ],
            portMap: [BonjourInteropContract.fileTransferServiceType: 8080],
            uniqueIdentifier: "id:\(peerID)",
            source: .skybridgeBonjour,
            deviceId: peerID
        )

        XCTAssertTrue(
            FileTransferManager.shouldAwaitLiveTransferRoute(
                routes: [hostFallback],
                matchingPeerIds: ["id:\(peerID)"],
                discoveredDevices: [advertisedPeer]
            )
        )

        let liveEndpoint = NWEndpoint.service(
            name: advertisedPeer.name,
            type: BonjourInteropContract.fileTransferServiceType,
            domain: "local.",
            interface: nil
        )
        let liveRoute = FileTransferManager.ActivePeerRoute(
            deviceId: peerID,
            deviceName: advertisedPeer.name,
            ipAddress: "bonjour-service",
            port: 8080,
            routeSource: "live-bonjour-transfer",
            liveEndpoint: liveEndpoint
        )
        XCTAssertFalse(
            FileTransferManager.shouldAwaitLiveTransferRoute(
                routes: [liveRoute, hostFallback],
                matchingPeerIds: [peerID],
                discoveredDevices: [advertisedPeer]
            )
        )

        var controlOnlyPeer = advertisedPeer
        controlOnlyPeer.services = [BonjourInteropContract.controlServiceType]
        XCTAssertFalse(
            FileTransferManager.shouldAwaitLiveTransferRoute(
                routes: [hostFallback],
                matchingPeerIds: [peerID],
                discoveredDevices: [controlOnlyPeer]
            )
        )
    }

    func testRouteAvailabilityErrorsDoNotClaimThePeerIsOffline() {
        XCTAssertEqual(
            FileTransferRouteAvailabilityError.noAuthenticatedPeer
                .localizedDescription,
            "未建立目标设备的已认证 P2P 会话"
        )
        XCTAssertEqual(
            FileTransferRouteAvailabilityError.noLiveTransferRoute
                .localizedDescription,
            "已认证设备当前没有 authority-bound 文件传输路由"
        )
    }

    func testPeerHostTokenNormalizerPreservesLinkLocalIPv6Zone() {
        // 链路本地 IPv6 (fe80::/10) 必须保留 %zone 作用域 id，否则地址不可路由，
        // 入站文件传输到 fe80::…%en0 会连接失败（修复 #6 的回归保护）。
        XCTAssertEqual(
            P2PPeerHostTokenNormalizer.normalize("fe80::bc:dca9:7759:5a45%en0"),
            "fe80::bc:dca9:7759:5a45%en0"
        )
        // 带方括号包裹时同样保留作用域。
        XCTAssertEqual(
            P2PPeerHostTokenNormalizer.normalize("[fe80::1%en0]"),
            "fe80::1%en0"
        )
        // 大写 FE80 前缀也应识别为链路本地。
        XCTAssertEqual(
            P2PPeerHostTokenNormalizer.normalize("FE80::1%en5"),
            "fe80::1%en5"
        )
        // 非链路本地 IPv6 的 '%' 不承载连接作用域，应被剥离。
        XCTAssertEqual(
            P2PPeerHostTokenNormalizer.normalize("2001:db8::1%eth0"),
            "2001:db8::1"
        )
        // IPv4 不受影响。
        XCTAssertEqual(
            P2PPeerHostTokenNormalizer.normalize("192.168.0.106"),
            "192.168.0.106"
        )
    }

    func testRecentAuthenticatedInboundTransferRouteBeatsStaleClassicRegistry() {
        let staleRegistry = FileTransferManager.ActivePeerRoute(
            deviceId: "id:31bb9d78-11f6-4843-91ee-0a0c4c003632",
            deviceName: "iPad",
            ipAddress: "192.168.0.102",
            port: 8080,
            routeSource: "classic-session-registry"
        )
        let recentInbound = FileTransferManager.ActivePeerRoute(
            deviceId: staleRegistry.deviceId,
            deviceName: "iPad",
            ipAddress: "192.168.0.106",
            port: 8080,
            routeSource: "recent-authenticated-inbound-transfer"
        )

        let sorted = FileTransferManager.sortedActivePeerRoutes([staleRegistry, recentInbound])

        XCTAssertEqual(sorted.first?.routeSource, "recent-authenticated-inbound-transfer")
        XCTAssertEqual(sorted.first?.ipAddress, "192.168.0.106")
    }

    func testActivePeerRouteDedupeKeepsAuthenticatedSourceForSameEndpoint() {
        let stalePresence = FileTransferManager.ActivePeerRoute(
            deviceId: "id:31bb9d78-11f6-4843-91ee-0a0c4c003632",
            deviceName: "iPhone",
            ipAddress: "fe80::bc:dca9:7759:5a45%en0",
            port: 8080,
            routeSource: "presence:inbound"
        )
        let freshAuthenticated = FileTransferManager.ActivePeerRoute(
            deviceId: stalePresence.deviceId,
            deviceName: "iPhone",
            ipAddress: stalePresence.ipAddress,
            port: stalePresence.port,
            routeSource: "authenticated-session"
        )

        let deduped = FileTransferManager.deduplicatedActivePeerRoutes([
            stalePresence,
            freshAuthenticated
        ])

        XCTAssertEqual(deduped.count, 1)
        XCTAssertEqual(deduped.first?.routeSource, "authenticated-session")
    }

    func testMacReconnectSmokeWaitsForNonInboundPresenceRouteBeforeFailing() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let signedAppSource = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/SkyBridgeCompassApp/LocalP2PFileTransferSmokeHarness.swift"
            ),
            encoding: .utf8
        )
        let swiftPMHostSource = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/LocalLanInteropHost/main.swift"
            ),
            encoding: .utf8
        )

        for source in [signedAppSource, swiftPMHostSource] {
            XCTAssertTrue(source.contains("disallowedRouteSource: \"presence:inbound\""))
            XCTAssertTrue(source.contains("timeoutSeconds: 15.0"))
            XCTAssertTrue(source.contains("var lastDisallowedRoute: FileTransferManager.ActivePeerRoute?"))
            XCTAssertTrue(source.contains("route.routeSource == disallowedRouteSource"))
            XCTAssertTrue(source.contains("return lastDisallowedRoute"))
            XCTAssertTrue(source.contains("mac_smoke_stale_inbound_presence_route"))
        }
    }

    func testMacReconnectSmokeUsesStrongTransferBonjourRouteWhenControlRediscoveryIsUnavailable() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let signedAppSource = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/SkyBridgeCompassApp/LocalP2PFileTransferSmokeHarness.swift"
            ),
            encoding: .utf8
        )
        let swiftPMHostSource = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/LocalLanInteropHost/main.swift"
            ),
            encoding: .utf8
        )

        for source in [signedAppSource, swiftPMHostSource] {
            XCTAssertTrue(source.contains("mac-reconnect control-discovery-timeout"))
            XCTAssertTrue(source.contains("mac-reconnect control-connect-unavailable"))
            XCTAssertTrue(source.contains("mac-reconnect already-connected"))
            XCTAssertTrue(source.contains("action=wait-remote-cleanup"))
            XCTAssertTrue(source.contains("connectToDeviceForMacReconnect"))
            XCTAssertTrue(source.contains("let maxAttempts = 6"))
            XCTAssertTrue(source.contains("isAlreadyConnectedHandshakeRejection"))
            XCTAssertTrue(source.contains("case .failed(.peerRejected(let message))"))
            XCTAssertTrue(source.contains("== \"already_connected\""))
            XCTAssertTrue(source.contains("shouldFallbackToTransferRouteAfterControlReconnectFailure"))
            XCTAssertTrue(source.contains("case .noConnectableEndpoint"))
            XCTAssertTrue(source.contains("case .noLiveControlRoute"))
            XCTAssertTrue(source.contains("macInitiatedTransfer=1"))
            XCTAssertTrue(source.contains("macReconnectControl="))
            XCTAssertTrue(source.contains("macReconnectRoute="))
            XCTAssertTrue(source.contains("performMacInitiatedTransferRouteReconnect"))
            XCTAssertTrue(source.contains("guard let stablePeerDeviceId = Self.stableBonjourTargetDeviceId(peer.deviceId)"))
            XCTAssertTrue(source.contains("targetDeviceId: stablePeerDeviceId"))
            XCTAssertTrue(source.contains("preferredName: nil"))
            XCTAssertTrue(source.contains("mac-reconnect transfer-route-target source=bonjour-transfer"))
            XCTAssertTrue(source.contains("fileTransferManager.sendFile("))
            XCTAssertTrue(source.contains("to: peer.deviceId"))
            XCTAssertTrue(source.contains("ipAddress: transferRoute.host"))
            XCTAssertTrue(source.contains("mac_smoke_reconnect_control_endpoint_missing"))
            XCTAssertTrue(source.contains("mac_smoke_reconnect_stable_identity_missing"))
            XCTAssertTrue(source.contains("mac_smoke_reconnect_transfer_route_timeout"))
        }
    }

    func testRealDeviceFileTransferRequiresMacInitiatedReconnectByDefault() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let script = try String(
            contentsOf: root.appendingPathComponent(
                "Scripts/run_real_device_file_transfer_smoke.sh"
            ),
            encoding: .utf8
        )
        let swiftPMHost = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/LocalLanInteropHost/main.swift"
            ),
            encoding: .utf8
        )

        XCTAssertTrue(
            script.contains(
                "SKYBRIDGE_SMOKE_REQUIRE_MAC_INITIATED_RECONNECT:-1"
            ),
            "The release smoke must exercise a fresh Mac-initiated reconnect by default."
        )
        XCTAssertTrue(
            script.contains(
                #"if [[ "$USER_REALISTIC" == "1" ]]; then"#
            )
        )
        XCTAssertTrue(
            script.contains(#"MAC_HOST_MODE="swiftpm-host""#),
            "The default lane must use a host whose smoke diagnostics are compiled in."
        )
        XCTAssertTrue(
            swiftPMHost.contains(
                #"ProcessInfo.processInfo.environment["SKYBRIDGE_SMOKE_REQUIRE_MAC_INITIATED_RECONNECT"] == "1""#
            )
        )
        XCTAssertTrue(swiftPMHost.contains("performMacInitiatedReconnectSmoke"))
        XCTAssertTrue(swiftPMHost.contains("p2pDiscoveryService.connectToDevice(target)"))
        XCTAssertTrue(swiftPMHost.contains("macInitiatedTransfer=1"))
        XCTAssertTrue(swiftPMHost.contains("macReconnectControl="))
        XCTAssertTrue(swiftPMHost.contains("macReconnectRoute="))
        XCTAssertTrue(
            swiftPMHost.contains("mac-reconnect transfer-route-target source=bonjour-transfer")
        )
    }

    func testP2PDiscoveryDisconnectTracksInboundControlSessions() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let source = try String(
            contentsOf: root.appendingPathComponent(
                "Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"
            ),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("private var inboundControlSessions"))
        XCTAssertTrue(source.contains("upsertInboundControlSession"))
        XCTAssertTrue(source.contains("removeInboundControlSession"))
        XCTAssertTrue(source.contains("refreshInboundControlSessionAliases"))
        XCTAssertTrue(source.contains("let inboundSessionsToDisconnect = inboundControlSessions.filter"))
        XCTAssertTrue(source.contains("session.task?.cancel()"))
        XCTAssertTrue(source.contains("session.connection.cancel()"))
        XCTAssertTrue(source.contains("await session.task?.value"))
        XCTAssertTrue(source.contains("await runSession()"))
        let sessionReturn = try XCTUnwrap(source.range(of: "await runSession()"))
        let terminalCancel = try XCTUnwrap(
            source.range(
                of: "connection.cancel()",
                range: sessionReturn.upperBound..<source.endIndex
            )
        )
        let registryRemoval = try XCTUnwrap(
            source.range(
                of: "self.removeInboundControlSession(id: inboundControlSessionId)",
                range: terminalCancel.upperBound..<source.endIndex
            )
        )
        XCTAssertLessThan(terminalCancel.lowerBound, registryRemoval.lowerBound)
        XCTAssertTrue(source.contains("ClassicTransferSessionRegistry.shared.remove(\n                ifOwned: classicTransferSessionLease"))
        XCTAssertTrue(source.contains("self.removeInboundControlSession(id: inboundControlSessionId)"))
    }

    func testInboundPresenceResolverPrefersRouteCompleteTransferCandidate() throws {
        let peerId = "id:11111111-1111-4111-8111-111111111111"
        let identityOnly = DiscoveredDevice(
            id: UUID(),
            name: "Lza iPhone",
            ipv4: "10.0.0.42",
            ipv6: nil,
            services: ["_skybridge._tcp"],
            portMap: ["_skybridge._tcp": 50873],
            connectionTypes: [.wifi],
            uniqueIdentifier: peerId,
            source: .skybridgeBonjour,
            deviceId: "11111111-1111-4111-8111-111111111111"
        )
        let transferCapable = DiscoveredDevice(
            id: UUID(),
            name: "Lza iPhone",
            ipv4: "10.0.0.42",
            ipv6: nil,
            services: [BonjourInteropContract.fileTransferServiceType],
            portMap: [BonjourInteropContract.fileTransferServiceType: 8080],
            connectionTypes: [.wifi],
            uniqueIdentifier: "bonjour:Lza iPhone@local.",
            source: .skybridgeBonjour
        )

        let route = P2PDiscoveryService.resolveInboundPresenceRoute(
            peerId: peerId,
            endpointLabel: "host:10.0.0.42",
            discoveredDevices: [identityOnly, transferCapable],
            unifiedDevices: []
        )

        XCTAssertEqual(route.displayAddress, "10.0.0.42")
        XCTAssertEqual(route.transferPort, 8080)
    }

    func testInboundPresenceResolverDoesNotSpliceStrongIdentityWithDifferentTransferRecord() throws {
        let peerId = "id:11111111-1111-4111-8111-111111111111"
        let identityOnly = DiscoveredDevice(
            id: UUID(),
            name: "Lza iPhone",
            ipv4: "10.0.0.42",
            ipv6: nil,
            services: ["_skybridge._tcp"],
            portMap: ["_skybridge._tcp": 50873],
            connectionTypes: [.wifi],
            uniqueIdentifier: peerId,
            source: .skybridgeBonjour,
            deviceId: "11111111-1111-4111-8111-111111111111"
        )
        let unrelatedTransferCapable = DiscoveredDevice(
            id: UUID(),
            name: "Other iPad",
            ipv4: "10.0.0.77",
            ipv6: nil,
            services: [BonjourInteropContract.fileTransferServiceType],
            portMap: [BonjourInteropContract.fileTransferServiceType: 8080],
            connectionTypes: [.wifi],
            uniqueIdentifier: "bonjour:Other iPad@local.",
            source: .skybridgeBonjour
        )

        let route = P2PDiscoveryService.resolveInboundPresenceRoute(
            peerId: peerId,
            endpointLabel: "host:10.0.0.77",
            discoveredDevices: [identityOnly, unrelatedTransferCapable],
            unifiedDevices: []
        )

        XCTAssertEqual(route.transferPort, -1)
    }

    func testInboundPresenceResolverTreatsBareUUIDAsStrongIdentity() throws {
        let peerId = "11111111-1111-4111-8111-111111111111"
        let identityOnly = DiscoveredDevice(
            id: UUID(),
            name: "Lza iPhone",
            ipv4: "10.0.0.42",
            ipv6: nil,
            services: ["_skybridge._tcp"],
            portMap: ["_skybridge._tcp": 50873],
            connectionTypes: [.wifi],
            uniqueIdentifier: peerId,
            source: .skybridgeBonjour,
            deviceId: peerId
        )
        let unrelatedTransferCapable = DiscoveredDevice(
            id: UUID(),
            name: "Other iPad",
            ipv4: "10.0.0.77",
            ipv6: nil,
            services: [BonjourInteropContract.fileTransferServiceType],
            portMap: [BonjourInteropContract.fileTransferServiceType: 8080],
            connectionTypes: [.wifi],
            uniqueIdentifier: "bonjour:Other iPad@local.",
            source: .skybridgeBonjour
        )

        let route = P2PDiscoveryService.resolveInboundPresenceRoute(
            peerId: peerId,
            endpointLabel: "host:10.0.0.77",
            discoveredDevices: [identityOnly, unrelatedTransferCapable],
            unifiedDevices: []
        )

        XCTAssertEqual(route.transferPort, -1)
    }

    func testInboundPresenceResolverRejectsNameOnlyMatchForStrongPeerIdentity() throws {
        let unrelatedTransferOnly = DiscoveredDevice(
            id: UUID(),
            name: "iPad",
            ipv4: "10.0.0.77",
            ipv6: nil,
            services: [BonjourInteropContract.fileTransferServiceType],
            portMap: [BonjourInteropContract.fileTransferServiceType: 8080],
            connectionTypes: [.wifi],
            uniqueIdentifier: "bonjour:iPad@local.",
            source: .skybridgeBonjour
        )

        let route = P2PDiscoveryService.resolveInboundPresenceRoute(
            peerId: "id:11111111-1111-4111-8111-111111111111",
            endpointLabel: "bonjour:iPad@local.",
            discoveredDevices: [unrelatedTransferOnly],
            unifiedDevices: []
        )

        XCTAssertEqual(route.name, "iPad")
        XCTAssertNil(route.displayAddress)
        XCTAssertEqual(route.transferPort, -1)
    }

    func testAuthenticatedClassicSessionsCanSupplyRoutesWhenPresenceIsMissing() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/FileTransfer/FileTransferManager.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("activeAuthenticatedConnectionsForClassicTransfer()"))
        XCTAssertTrue(source.contains("ClassicTransferSessionRegistry.shared.activeConnections()"))
        XCTAssertTrue(source.contains("ClassicTransferSessionRegistry.shared.activeSessions()"))
        XCTAssertTrue(source.contains("recent-authenticated-inbound-transfer"))
        XCTAssertTrue(source.contains("transfer.deviceIPAddress = inboundEndpointAddress"))
        XCTAssertTrue(source.contains("advertisedClassicTransferPort"))
        XCTAssertTrue(source.contains("deduplicatedActivePeerRoutes"))
        XCTAssertTrue(source.contains("routeSource: \"authenticated-session\""))
        XCTAssertTrue(source.contains("resolveActivePeerRoutesWithReadinessWait"))
    }

    func testIOSP2PIdentityExchangeAdvertisesFileTransferPortAndClearsProtectionRoots() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/P2PConnectionManager.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("FileTransferConstants.defaultPort"))
        XCTAssertTrue(source.contains("cancelPeerProtectionRoots(for: runtimePeerId, resetReconnectBudget: true)"))
        XCTAssertTrue(source.contains("cancelPeerProtectionRoots(for: runtimePeerId, resetReconnectBudget: false)"))
        XCTAssertTrue(source.contains("if resetReconnectBudget {"))
        XCTAssertTrue(source.contains("cancelPathRecoveryTask(deviceId: key)"))
        XCTAssertTrue(source.contains("pathRecoveryTasks.removeValue(forKey: deviceId)?.cancel()"))
        XCTAssertTrue(source.contains("bootstrapRekeyTasks[key]?.cancel()"))
    }

    func testMacInboundPairingIdentityRefreshesFileTransferRoute() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("latestPeerFileTransferPort = payload.fileTransferPort"))
        XCTAssertTrue(source.contains("ClassicTransferCapability.normalizedRemoteCapabilities"))
        XCTAssertTrue(source.contains("await publishInboundClassicTransferSession(keys: keys)"))
        XCTAssertTrue(source.contains("refreshed inbound file-transfer route from pairing identity"))
    }

    func testMacBonjourIdentityBrowsersRequestTXTRecords() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let p2pSource = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )
        let discoverySource = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/DeviceDiscovery/DeviceDiscoveryManager.swift"),
            encoding: .utf8
        )
        let optimizedDiscoverySource = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/DeviceDiscovery/DeviceDiscoveryManagerOptimized.swift"),
            encoding: .utf8
        )

        let p2pTXTDescriptor = #"NWBrowser\.Descriptor\.bonjourWithTXTRecord\(\s*type:\s*lease\.serviceType,\s*domain:\s*serviceDomain\s*\)"#
        let managerTXTDescriptor = #"NWBrowser\.Descriptor\.bonjourWithTXTRecord\(\s*type:\s*serviceType,\s*domain:\s*serviceDomain\s*\)"#
        let p2pMetadataDroppingDescriptor = #"NWBrowser\.Descriptor\.bonjour\(\s*type:\s*(?:lease\.)?serviceType,\s*domain:\s*serviceDomain\s*\)"#

        XCTAssertNotNil(p2pSource.range(of: p2pTXTDescriptor, options: .regularExpression))
        XCTAssertNotNil(discoverySource.range(of: managerTXTDescriptor, options: .regularExpression))
        XCTAssertNotNil(optimizedDiscoverySource.range(of: managerTXTDescriptor, options: .regularExpression))
        XCTAssertNil(
            p2pSource.range(of: p2pMetadataDroppingDescriptor, options: .regularExpression),
            "P2P discovery parses TXT deviceId/transferPort, so the browser must request TXT metadata."
        )
    }

    func testMacOutboundHandshakePublishesAuthenticatedPresenceBeforePairingIdentity() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PModels.swift"),
            encoding: .utf8
        )
        let authenticateStart = try XCTUnwrap(source.range(of: "public func authenticate() async throws"))
        let startMetrics = try XCTUnwrap(source.range(of: "startMetricsIfNeeded()", range: authenticateStart.lowerBound..<source.endIndex))
        let authenticateBody = String(source[authenticateStart.lowerBound..<startMetrics.upperBound])
        let publishRange = try XCTUnwrap(
            authenticateBody.range(of: "try await publishAuthenticatedPresence(")
        )
        let pairingRange = try XCTUnwrap(authenticateBody.range(of: "schedulePostAuthPairingIdentityExchange()"))

        XCTAssertLessThan(publishRange.lowerBound, pairingRange.lowerBound)
        XCTAssertTrue(authenticateBody.contains("operationOwner: receipt.owner"))
        XCTAssertFalse(authenticateBody.contains("await publishClassicTransferSessionSnapshot(keys: keys)"))

        let scheduleStart = try XCTUnwrap(source.range(of: "private func schedulePostAuthPairingIdentityExchange()"))
        let sendWithTimeout = try XCTUnwrap(
            source.range(
                of: "private func sendPostAuthPairingIdentityExchangeWithTimeout",
                range: scheduleStart.lowerBound..<source.endIndex
            )
        )
        let scheduledPath = String(source[scheduleStart.lowerBound..<sendWithTimeout.upperBound])
        XCTAssertTrue(scheduledPath.contains("sendPostAuthPairingIdentityExchangeWithTimeout()"))
        let scheduledSend = try XCTUnwrap(
            source.range(
                of: "sendPairingIdentityExchange(force: true)",
                range: sendWithTimeout.lowerBound..<source.endIndex
            )
        )
        XCTAssertLessThan(sendWithTimeout.lowerBound, scheduledSend.lowerBound)
    }

    func testMacInboundKeepsControlSessionUntilRouteMetadataArrives() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("refreshInboundRouteFromHeartbeat"))
        XCTAssertTrue(source.contains("waiting for pairing identity or heartbeat metadata"))
        XCTAssertFalse(
            source.contains("guard published else { break }"),
            "Inbound control sessions must not be dropped before pairing identity or heartbeat can advertise the file-transfer port."
        )
    }

    func testMacInboundSendsPostAuthPairingIdentityBridgeWhenSessionEstablishes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )
        let establishedStart = try XCTUnwrap(source.range(of: "case .established(let keys):"))
        let establishedEnd = try XCTUnwrap(
            source.range(of: "default:", range: establishedStart.lowerBound..<source.endIndex)
        )
        let establishedBody = String(source[establishedStart.lowerBound..<establishedEnd.lowerBound])
        let postAuthSendRange = try XCTUnwrap(
            establishedBody.range(of: "sendInboundPostAuthPairingIdentityExchange(keys: keys)")
        )
        let publishRange = try XCTUnwrap(establishedBody.range(of: "await publishInboundClassicTransferSession(keys: keys)"))

        XCTAssertTrue(source.contains("var didSendPostAuthPairingIdentityExchange = false"))
        XCTAssertTrue(source.contains("inbound post-auth pairingIdentityExchange sent"))
        XCTAssertTrue(source.contains("inbound post-auth pairingIdentityExchange fail-fast"))
        XCTAssertTrue(source.contains("inbound_post_auth_pairing_identity_unavailable"))
        XCTAssertTrue(source.contains("fileTransferPort: endpoints.fileTransferPort"))
        XCTAssertTrue(source.contains("remoteControlPort: endpoints.remoteControlPort"))
        XCTAssertLessThan(postAuthSendRange.lowerBound, publishRange.lowerBound)
    }

    func testIOSClassicFileTransferRequiresPairingIdentityBridgeConfirmation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/FileTransferManager.swift"),
            encoding: .utf8
        )
        let p2pSource = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/P2PConnectionManager.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("ensureClassicTransferIdentityBridgeReady(for: device)"))
        XCTAssertTrue(source.contains("connectionManager.prepareFileTransferPairingIdentity(with: device)"))
        XCTAssertTrue(p2pSource.contains("with: owner, requirement: .acceptedIdentity, timeout: .seconds(6), expectedOwner: exactOwner"))
        XCTAssertTrue(p2pSource.contains("if let expectedOwner { try requireCurrentAuthenticatedConnection(expectedOwner) }"))
        XCTAssertTrue(source.contains("selected != PeerIdentityAliasResolver.persistentDeviceId(from: receipt.declaredDeviceId)"))
        XCTAssertTrue(source.contains("guard let receipt = readiness.receipt else"))
        XCTAssertTrue(p2pSource.contains("pairingIdentityObservationAliases(for: deviceId)"))
        XCTAssertTrue(
            p2pSource.contains(
                "expectedConnectionGeneration: current.receipt.lease.generation"
            )
        )
        XCTAssertTrue(
            p2pSource.contains(
                "expectedSessionId: current.receipt.sessionId"
            )
        )
        XCTAssertTrue(source.contains("当前认证会话的 pairing identity exchange 未在期限内确认，拒绝启动经典文件传输"))
        XCTAssertTrue(source.contains("stage: \"identity_bridge_send_failed\""))
        XCTAssertTrue(source.contains("stage: \"identity_bridge_not_confirmed\""))
        XCTAssertTrue(source.contains("stage: \"route_resolution_missing_transfer_endpoint\""))
        XCTAssertTrue(source.contains("stage: \"route_resolution_invalid_destination\""))
        XCTAssertTrue(source.contains("stage: \"connect_no_endpoint_candidates\""))
        XCTAssertTrue(source.contains("stage: \"\\(stage)_connection_closed\""))

        let endpointStart = try XCTUnwrap(
            source.range(of: "private func makeTransferEndpointCandidates(")
        )
        let endpointEnd = try XCTUnwrap(
            source.range(
                of: "private func appendTransferHostEndpoint(",
                range: endpointStart.upperBound..<source.endIndex
            )
        )
        let endpointBody = String(
            source[endpointStart.lowerBound..<endpointEnd.lowerBound]
        )
        XCTAssertTrue(endpointBody.contains("liveBonjourServiceEndpoints("))
        XCTAssertTrue(endpointBody.contains("provenance: .liveBrowser"))
        XCTAssertTrue(endpointBody.contains("provenance: .authenticatedHost"))
        XCTAssertFalse(
            endpointBody.contains("interface: nil"),
            "Apple file-transfer routes must retain the exact live browser interface."
        )

        let bridgeStart = try XCTUnwrap(
            source.range(
                of: "private func ensureClassicTransferIdentityBridgeReady("
            )
        )
        let bridgeEnd = try XCTUnwrap(
            source.range(
                of: "private func preferredTransferDevice(",
                range: bridgeStart.upperBound..<source.endIndex
            )
        )
        let bridgeBody = String(
            source[bridgeStart.lowerBound..<bridgeEnd.lowerBound]
        )
        let requestReadiness = try XCTUnwrap(
            bridgeBody.range(of: "prepareFileTransferPairingIdentity(with: device)")
        )
        let requireReceipt = try XCTUnwrap(bridgeBody.range(of: "guard let receipt = readiness.receipt else"))
        let requireCurrent = try XCTUnwrap(
            bridgeBody.range(of: "requireCurrentPairingIdentityBootstrapReadiness(receipt)")
        )
        XCTAssertLessThan(requestReadiness.lowerBound, requireReceipt.lowerBound)
        XCTAssertLessThan(requireReceipt.lowerBound, requireCurrent.lowerBound)
        XCTAssertTrue(p2pSource.contains("requireCurrent: { try self.requireCurrentAuthenticatedConnection(current.receipt) }"))
        XCTAssertTrue(p2pSource.contains("current.receipt.lease.generation == receipt.connectionGeneration"))
        XCTAssertTrue(p2pSource.contains("current.receipt.sessionId == receipt.sessionId"))
        XCTAssertTrue(p2pSource.contains("switch pairingIdentityEvidenceState(matching: receipt)"))
        // Resolving a live endpoint is another actor hop; recheck the same receipt afterwards.
        let endpointAwait = try XCTUnwrap(source.range(of: "let endpoints = try await makeTransferEndpointCandidates(for: resolvedDevice)"))
        let postEndpointCheck = try XCTUnwrap(source.range(
            of: "requireCurrentPairingIdentityBootstrapReadiness(identityReceipt)",
            range: endpointAwait.upperBound..<source.endIndex
        ))
        let securityContext = try XCTUnwrap(source.range(
            of: "let securityContext = try classicTransferSecurityContext(",
            range: endpointAwait.upperBound..<source.endIndex
        ))
        XCTAssertLessThan(postEndpointCheck.lowerBound, securityContext.lowerBound)

        let handlerStart = try XCTUnwrap(
            p2pSource.range(of: "private func handlePairingIdentityExchangeRequest(")
        )
        let handlerEnd = try XCTUnwrap(
            p2pSource.range(
                of: "private func scheduleBootstrapRekeyIfNeeded(",
                range: handlerStart.upperBound..<p2pSource.endIndex
            )
        )
        let handler = String(p2pSource[handlerStart.lowerBound..<handlerEnd.lowerBound])
        let authorityAdmission = try XCTUnwrap(
            handler.range(of: "AuthenticatedPairingIdentityAuthorityValidator.issue(")
        )
        let pendingPromptPublication = try XCTUnwrap(
            handler.range(of: "pendingPairingContextByRequestId[requestId] =")
        )
        XCTAssertLessThan(authorityAdmission.lowerBound, pendingPromptPublication.lowerBound)
        XCTAssertFalse(
            handler.contains("lastPairingIdentityExchangeReceivedAt"),
            "Only the durable exact-session acceptance path may confirm the classic file-transfer identity bridge."
        )
    }

    func testFileTransferSmokeRejectsUnknownFailurePhaseAndPreservesConcreteIOSPhases() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try [
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/App/SkyBridgeCompassApp.swift",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/App/Smoke/LocalP2PSmokeHarness.swift",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/App/Smoke/SmokeSupport.swift",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/App/Smoke/LocalWebRTCSmokeHarness.swift",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/App/Smoke/SmokeStatusReporter.swift"
        ].map { path in
            try String(
                contentsOf: root.appendingPathComponent(path),
                encoding: .utf8
            )
        }.joined(separator: "\n")
        let smokeScript = try String(
            contentsOf: root.appendingPathComponent("Scripts/run_real_device_file_transfer_smoke.sh"),
            encoding: .utf8
        )
        let macSmokeHarness = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCompassApp/LocalP2PFileTransferSmokeHarness.swift"),
            encoding: .utf8
        )
        let localLanInteropHost = try String(
            contentsOf: root.appendingPathComponent("Sources/LocalLanInteropHost/main.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(appSource.contains("case .networkStageFailed(let stage, let endpoint, let details):"))
        XCTAssertTrue(appSource.contains("phase: \"route_resolution_invalid_destination\""))
        XCTAssertTrue(appSource.contains("phase: \"connect_failed\""))
        XCTAssertTrue(appSource.contains("phase: \"secure_session_required\""))
        XCTAssertTrue(appSource.contains("phase: \"transfer_failed\""))
        XCTAssertTrue(appSource.contains("category=\\(Self.sanitize(category))"))
        XCTAssertTrue(appSource.contains("fileTransferFailureCategory(forNetworkStage: stage)"))
        XCTAssertTrue(appSource.contains("category: \"discovery\""))
        XCTAssertTrue(appSource.contains("category: \"handshake\""))
        XCTAssertTrue(appSource.contains("category: \"secure_channel\""))
        XCTAssertTrue(appSource.contains("category: \"payload_framing\""))
        XCTAssertTrue(appSource.contains("category: \"auth_policy\""))
        XCTAssertTrue(smokeScript.contains("failed stage=file-transfer phase=unknown"))
        XCTAssertTrue(smokeScript.contains("has_file_transfer_failure_without_phase"))
        XCTAssertTrue(smokeScript.contains("Detected file-transfer missing phase"))
        XCTAssertTrue(smokeScript.contains("Detected file-transfer instrumentation gap"))
        XCTAssertTrue(macSmokeHarness.contains("private static func fileTransferFailureLine(for error: Error) -> String"))
        XCTAssertTrue(macSmokeHarness.contains("phase=\\(sanitizePhase(phase)) category=\\(sanitizePhase(category))"))
        XCTAssertTrue(macSmokeHarness.contains("private static func fileTransferFailureCategory(for error: Error, phase: String) -> String"))
        XCTAssertTrue(macSmokeHarness.contains("return \"discovery\""))
        XCTAssertTrue(macSmokeHarness.contains("return \"handshake\""))
        XCTAssertTrue(macSmokeHarness.contains("return \"secure_channel\""))
        XCTAssertTrue(macSmokeHarness.contains("return \"payload_framing\""))
        XCTAssertTrue(macSmokeHarness.contains("return \"auth_policy\""))
        XCTAssertTrue(macSmokeHarness.contains("case .receiptWaitFailed(let stage, _):"))
        XCTAssertFalse(
            macSmokeHarness.contains("failed stage=file-transfer error=\\(Self.sanitize(error.localizedDescription))"),
            "macOS smoke output must not collapse file-transfer failures into a phase-less network error."
        )
        XCTAssertTrue(localLanInteropHost.contains("private func fileTransferFailureLine(for error: Error) -> String"))
        XCTAssertTrue(localLanInteropHost.contains("phase=\\(sanitizePhase(phase)) category=\\(sanitizePhase(category))"))
        XCTAssertTrue(localLanInteropHost.contains("private func fileTransferFailureCategory(for error: Error, phase: String) -> String"))
        XCTAssertTrue(localLanInteropHost.contains("return \"discovery\""))
        XCTAssertTrue(localLanInteropHost.contains("return \"handshake\""))
        XCTAssertTrue(localLanInteropHost.contains("return \"secure_channel\""))
        XCTAssertTrue(localLanInteropHost.contains("return \"payload_framing\""))
        XCTAssertTrue(localLanInteropHost.contains("return \"auth_policy\""))
        XCTAssertTrue(localLanInteropHost.contains("case .receiptWaitFailed(let stage, _):"))
        XCTAssertFalse(
            localLanInteropHost.contains("failed stage=file-transfer error=\\(sanitize(error.localizedDescription))"),
            "LocalLanInteropHost output must classify real file-transfer failures with phase/category."
        )
    }

    func testMacInboundFileTransferSmokeReportsConcreteReceiveFailurePhase() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let listenerSource = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/FileTransfer/FileTransferListenerService.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(listenerSource.contains("fileTransferFailurePhase(for: error)"))
        XCTAssertTrue(listenerSource.contains("mac_receive_file_integrity_check_failed"))
        XCTAssertTrue(listenerSource.contains("mac_receive_file_secure_session_required"))
        XCTAssertTrue(listenerSource.contains("mac_receive_file_connection_closed"))
        XCTAssertFalse(
            listenerSource.contains("phase=mac_receive_file detail="),
            "Mac inbound failures must expose the concrete receive phase instead of collapsing every failure to mac_receive_file."
        )
    }

    func testPairingIdentityReplyBypassesRateLimitForFirstAcceptedIdentity() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let macSource = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PModels.swift"),
            encoding: .utf8
        )
        let iOSSource = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/P2PConnectionManager.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(macSource.contains("let shouldForceIdentityReply = latestRemotePairingIdentityPayloadLock.withLock"))
        XCTAssertTrue(macSource.contains("sendPairingIdentityExchange(force: shouldForceIdentityReply)"))
        XCTAssertTrue(iOSSource.contains("lastAcceptedPairingIdentityDeviceIdByPeerId"))
        XCTAssertTrue(iOSSource.contains("let hasRecentReplyForCurrentSession = !shouldForceIdentityReply"))
        XCTAssertTrue(iOSSource.contains("$0.connectionGeneration == expectedConnectionGeneration"))
        XCTAssertTrue(iOSSource.contains("$0.sessionId == expectedSessionId"))
        XCTAssertTrue(iOSSource.contains("$0.acceptedMaterialDigest == acceptedMaterialDigest"))
        XCTAssertTrue(iOSSource.contains("if !hasRecentReplyForCurrentSession {"))
    }

    func testMacInboundPairingIdentityPersistsAuthorityBeforeReply() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )
        let handlerStart = try XCTUnwrap(source.range(of: "case .pairingIdentityExchange(let payload):"))
        let handlerEnd = try XCTUnwrap(source.range(of: "case .ping(let payload):", range: handlerStart.lowerBound..<source.endIndex))
        let handler = String(source[handlerStart.lowerBound..<handlerEnd.lowerBound])
        let commitRange = try XCTUnwrap(handler.range(of: ".commitAuthorityAndKEM("))
        let replyRange = try XCTUnwrap(
            handler.range(
                of: "try await publishCurrentPairingIdentity(localIdentity.message, keys: keys)",
                range: commitRange.lowerBound..<handler.endIndex
            )
        )

        XCTAssertLessThan(commitRange.lowerBound, replyRange.lowerBound)
        XCTAssertTrue(
            handler.contains("guard let validatedAuthority = await validatedPairingIdentityAuthority(payload)")
        )
        XCTAssertTrue(handler.contains("persistedPolicyDecision(for: request)"))
        XCTAssertTrue(handler.contains("pairingIdentityExchange accepted on authenticated protocol-identity channel"))
        XCTAssertTrue(handler.contains("PairingIdentityExchangeCommitCoordinator.isCurrent("))
        XCTAssertTrue(source.contains("protocolIdentityPublicKeys = try await Self.localProtocolIdentityPublicKeysForPairing()"))
        XCTAssertTrue(source.contains("protocolIdentityPublicKeys: protocolIdentityPublicKeys"))

        let publisherStart = try XCTUnwrap(source.range(of: "func publishCurrentPairingIdentity("))
        let publisherEnd = try XCTUnwrap(source.range(of: "func sendInboundPostAuthPairingIdentityExchange(",
            range: publisherStart.upperBound..<source.endIndex))
        let publisher = String(source[publisherStart.lowerBound..<publisherEnd.lowerBound])
        XCTAssertTrue(publisher.contains("P2PAudioCapabilityPublication.send(over: connection)"))
        XCTAssertTrue(publisher.contains("live.sessionId == keys.sessionId"))
        XCTAssertTrue(publisher.contains("live.sendKey == keys.sendKey"))
        XCTAssertTrue(publisher.contains("live.receiveKey == keys.receiveKey"))
        XCTAssertTrue(publisher.contains("live.transcriptHash == keys.transcriptHash"))
        let encrypt = try XCTUnwrap(publisher.range(of: "encryptAppPayload(plaintext, with: live)"))
        let enqueue = try XCTUnwrap(publisher.range(of: "try enqueue(P2PControlFramePolicy.frame(body: padded))"))
        XCTAssertLessThan(encrypt.lowerBound, enqueue.lowerBound)
    }

    func testAuthenticatedPairingIdentityBridgeStillRespectsPersistedRejectPolicy() async throws {
        let service = PairingTrustApprovalService.shared
        let deviceId = "policy-reject-\(UUID().uuidString)"
        let fingerprint = String(repeating: "a", count: 64)
        let bindingKey = try XCTUnwrap(
            PairingTrustApprovalService.policyBindingKey(
                declaredDeviceId: deviceId,
                algorithmRawValue: ProtocolSigningAlgorithm.ed25519.rawValue,
                protocolPublicKeyFingerprint: fingerprint
            )
        )
        let request = PairingTrustApprovalService.Request(
            peerEndpoint: "127.0.0.1:9000",
            declaredDeviceId: deviceId,
            policyBindingKey: bindingKey,
            displayName: "Rejected iPad",
            model: "iPad",
            platform: "iOS",
            osVersion: "18.0",
            kemKeyCount: 2
        )

        let clearedBeforeTest = await service.clearPolicy(for: deviceId)
        XCTAssertTrue(clearedBeforeTest)

        let initialPolicy = await service.persistedPolicyDecision(for: request)
        XCTAssertNil(initialPolicy)
        let decisionTask = Task { @MainActor in
            await service.decide(for: request)
        }
        let pendingRequestDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.pendingRequest?.id != request.id,
              ContinuousClock.now < pendingRequestDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard service.pendingRequest?.id == request.id else {
            decisionTask.cancel()
            let clearedAfterTimeout = await service.clearPolicy(for: deviceId)
            XCTAssertTrue(clearedAfterTimeout)
            return XCTFail("Timed out waiting for the pairing approval request")
        }
        service.resolve(request, decision: .reject)
        let decision = await decisionTask.value
        XCTAssertEqual(decision, .reject)
        let persistedPolicy = await service.persistedPolicyDecision(for: request)
        XCTAssertEqual(persistedPolicy, .reject)
        let clearedAfterTest = await service.clearPolicy(for: deviceId)
        XCTAssertTrue(clearedAfterTest)
    }

    func testTrustBridgeKeychainInteractionFailureUsesProtectedLocalMirror() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/TrustSyncService.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("errSecInteractionNotAllowed"))
        XCTAssertTrue(source.contains("protected local trust mirror"))
        XCTAssertTrue(source.contains("path: \"P2PTrust/fallback-records.json\""))
        XCTAssertTrue(source.contains("SecItemUpdate("))
        XCTAssertFalse(source.contains("SecItemDelete(deleteQuery as CFDictionary)"))
        XCTAssertFalse(source.contains("UserDefaults.standard.set(data, forKey: FallbackStorageConstants.recordsKey)"))
    }

    func testMacSmokeOutboundTargetsInboundPeerInsteadOfFirstActivePeer() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCompassApp/LocalP2PFileTransferSmokeHarness.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("sendFileToActivePeer"))
        XCTAssertTrue(source.contains("matchingPeerIds"))
        XCTAssertTrue(source.contains("let stableInboundPeerId = stableBonjourTargetDeviceId(peer.deviceId)"))
        XCTAssertTrue(source.contains("waitForActiveRouteProbe"))
        XCTAssertTrue(source.contains("guard peerAliases.isEmpty else"))
        XCTAssertTrue(source.contains("Mac 重连后的首选文件路由仍是旧 inbound presence"))
        XCTAssertFalse(source.contains("[\n            peer.deviceId,"))
        XCTAssertFalse(source.contains("sendFileToFirstActivePeer(at: outboundURL)"))
    }

    func testMacSmokeDirectionsDoNotOverlapReceiptCommitTransition() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = try [
            "Sources/SkyBridgeCompassApp/LocalP2PFileTransferSmokeHarness.swift",
            "Sources/LocalLanInteropHost/main.swift"
        ].map {
            try String(
                contentsOf: root.appendingPathComponent($0),
                encoding: .utf8
            )
        }

        for source in sources {
            let inboundComplete = try XCTUnwrap(
                source.range(of: "file-transfer inbound-complete name=")
            )
            let handoff = try XCTUnwrap(
                source.range(
                    of: "file-transfer direction-handoff-ready delayMs=1000",
                    range: inboundComplete.upperBound..<source.endIndex
                )
            )
            let outboundStart = try XCTUnwrap(
                source.range(
                    of: "file-transfer outbound-start name=",
                    range: handoff.upperBound..<source.endIndex
                )
            )
            XCTAssertTrue(source.contains("try await Task.sleep(for: .seconds(1))"))
            XCTAssertLessThan(inboundComplete.lowerBound, handoff.lowerBound)
            XCTAssertLessThan(handoff.lowerBound, outboundStart.lowerBound)
        }
    }

    func testProductionFileTransferCallersUseCanonicalAuthenticatedManager() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let deviceDetail = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeUI/Views/DeviceDetailView.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(deviceDetail.contains("FileTransferManager.shared"))
        XCTAssertTrue(deviceDetail.contains("sendFileToActivePeer"))
        XCTAssertFalse(
            deviceDetail.contains("FileTransferEngine"),
            "Production callers must not write the legacy wire format onto the authenticated P2P control connection."
        )
        XCTAssertTrue(deviceDetail.contains("fileTransferErrorMessage = error.localizedDescription"))
        XCTAssertTrue(deviceDetail.contains("device.connectionRouteCandidates"))
        let transferFunctionStart = try XCTUnwrap(
            deviceDetail.range(of: "private func selectAndTransferFile()")
        )
        let transferFunctionSource = String(deviceDetail[transferFunctionStart.lowerBound...])
        XCTAssertFalse(transferFunctionSource.contains("device.id.uuidString"))
    }

    func testLegacyFileTransferImplementationsHaveNoApplicationProductionEntrypoint() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let legacyEngineDefinition = "Sources/SkyBridgeCore/FileTransfer/FileTransferEngine.swift"
        let resumableDefinition = "Sources/SkyBridgeCore/FileTransfer/ResumableTransferManager.swift"
        let dormantQueueView = "Sources/SkyBridgeCore/FileTransfer/TransferQueueView.swift"
        let sourceRoots = [
            root.appendingPathComponent("Sources", isDirectory: true),
            root.appendingPathComponent(
                "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources",
                isDirectory: true
            )
        ]
        let symbolAllowlists: [(symbol: String, paths: Set<String>)] = [
            ("FileTransferEngine", [legacyEngineDefinition]),
            ("ResumableTransferManager", [resumableDefinition, dormantQueueView]),
            ("TransferQueueView", [dormantQueueView])
        ]
        var violations: [String] = []

        for sourceRoot in sourceRoots {
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: sourceRoot,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ),
                "Missing production source root: \(sourceRoot.path)"
            )

            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let relativePath = fileURL.path.replacingOccurrences(of: root.path + "/", with: "")
                let source = try String(contentsOf: fileURL, encoding: .utf8)
                let sourceWithoutLineComments = source.replacingOccurrences(
                    of: #"(?m)^[\t ]*//.*$"#,
                    with: "",
                    options: .regularExpression
                )

                for rule in symbolAllowlists where !rule.paths.contains(relativePath) {
                    let escapedSymbol = NSRegularExpression.escapedPattern(for: rule.symbol)
                    if sourceWithoutLineComments.range(
                        of: #"\b"# + escapedSymbol + #"\b"#,
                        options: .regularExpression
                    ) != nil {
                        violations.append("\(rule.symbol): \(relativePath)")
                    }
                }
            }
        }

        XCTAssertEqual(
            violations.sorted(),
            [],
            "Legacy file-transfer types must remain confined to their explicit definitions/dormant view in both app source trees."
        )
    }

    func testP2PReconnectPreservesSuppliedStrongIdentityWhenRefreshingDiscoverySnapshot() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PDiscoveryService.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("var refreshed = discoveredDevices[matchIndex]"))
        XCTAssertTrue(source.contains("refreshed.deviceId = suppliedDeviceId"))
        XCTAssertTrue(source.contains("refreshed.pubKeyFP = suppliedFingerprint"))
    }

    func testNetworkFrameParsersUseUnalignedLoadsForLengthHeaders() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let files = [
            "Sources/SkyBridgeCore/P2P/P2PModels.swift",
            "Sources/SkyBridgeCore/FileTransfer/FileTransferManager.swift",
            "Sources/SkyBridgeCore/FileTransfer/FileTransferNetworkService.swift",
            "Sources/SkyBridgeCore/FileTransfer/FileTransferEngine.swift",
            "Sources/SkyBridgeCore/P2P/DiscoveryTransport.swift",
            "SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Core/Handshake/HandshakeTypes.swift"
        ]

        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let usesBytewiseNetworkOrderDecode =
                file == "Sources/SkyBridgeCore/P2P/P2PModels.swift"
                && source.contains("for b in data[tsStart..<tsEnd]")
                && source.contains("timestampNs = (timestampNs << 8) | UInt64(b)")
            XCTAssertTrue(
                source.contains("loadUnaligned") || usesBytewiseNetworkOrderDecode,
                "\(file) must parse network byte headers without alignment traps."
            )
        }
    }

    func testFileTransferViewSendsOnlyThroughExplicitBatchRecipient() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "Sources/SkyBridgeUI/FileTransfer/FileTransferView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("batch.startSending(to: target, using:"))
        XCTAssertTrue(source.contains("sendFile(at: url, to: recipient, attempt: attempt)"))
        XCTAssertFalse(source.contains("sendFileToFirstActivePeer"))
        XCTAssertFalse(source.contains("sendFileToConnectedPeer"))
        // FileTransferBatchTests exercises retained failed selections and concurrent additions.
    }

    func testP2PReceiveLoopFailureRunsFullDisconnectCleanup() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/SkyBridgeCore/P2P/P2PModels.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("P2P receive loop ended; tearing down exact connection owner"))
        XCTAssertTrue(
            source.contains("disconnectIfOwnedReceiveLease("),
            "Receive-loop EOF/errors must close only their exact receive lease."
        )
        let closeStart = try XCTUnwrap(
            source.range(of: "private func disconnectIfOwnedReceiveLease(")
        )
        let closeEnd = try XCTUnwrap(
            source.range(
                of: "private func handleInboundFrame(",
                range: closeStart.upperBound..<source.endIndex
            )
        )
        let closeBody = String(source[closeStart.lowerBound..<closeEnd.lowerBound])
        let leaseCheck = try XCTUnwrap(closeBody.range(of: "state?.id == id"))
        let generationCheck = try XCTUnwrap(
            closeBody.range(of: "$0.ownsConnectionGeneration(connectionGeneration)")
        )
        let disconnect = try XCTUnwrap(closeBody.range(of: "disconnect()"))
        XCTAssertLessThan(leaseCheck.lowerBound, disconnect.lowerBound)
        XCTAssertLessThan(generationCheck.lowerBound, disconnect.lowerBound)
    }

    func testIOSStrictInboundReconnectUsesAuthenticatedEstablishedReplacement() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let manager = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/P2PConnectionManager.swift"),
            encoding: .utf8
        )
        let driver = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Core/Handshake/HandshakeDriver.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(manager.contains("authenticatedIncomingEstablishedPolicy: strictTrustContext == nil"))
        XCTAssertTrue(manager.contains(": .replaceAuthenticated"))
        XCTAssertTrue(manager.contains("if let stablePeerId = strictTrustContext?.stablePeerId {"))
        XCTAssertTrue(manager.contains("strictInboundStablePeerIdByRuntimePeerId[peerId] = stablePeerId"))
        XCTAssertTrue(manager.contains("replaceStrictInboundStableSession("))
        XCTAssertTrue(driver.contains("case acceptAndReplaceEstablished"))
        XCTAssertTrue(driver.contains("establishedPolicy: authenticatedIncomingEstablishedPolicy"))
    }

    func testIOSConnectionStateCleanupIsConnectionAware() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Managers/P2PConnectionManager.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("lease: P2PConnectionLease<NWConnection>"))
        XCTAssertTrue(source.contains("guard connections.isCurrent(lease, for: runtimePeerId) else"))
        XCTAssertTrue(source.contains("stale-state-ignored"))
        XCTAssertTrue(source.contains("handleConnectionStateChange(state, for: device, lease: lease)"))
        XCTAssertTrue(source.contains("current.generation == lease.generation"))
        XCTAssertTrue(source.contains("&& current.connection === lease.connection"))
        XCTAssertTrue(source.contains("guard removeTrackedConnectionIfOwned(lease, for: runtimePeerId) != nil else"))
        let removalStart = try XCTUnwrap(source.range(of: "private func removeTrackedConnectionIfOwned("))
        let removalEnd = try XCTUnwrap(source.range(of: "private func receiveAudioControl(",
            range: removalStart.upperBound..<source.endIndex))
        let removal = String(source[removalStart.lowerBound..<removalEnd.lowerBound])
        let owned = try XCTUnwrap(removal.range(of: "guard let removed = connections.removeIfOwned(lease, for: peerId) else { return nil }"))
        let invalidate = try XCTUnwrap(removal.range(of: "invalidateAudio(for: peerId, generation: lease.generation, forgetPeer: true, forgetHistory: true)"))
        XCTAssertLessThan(owned.lowerBound, invalidate.lowerBound)
        XCTAssertTrue(removal.contains("audioAdmissionByRuntimePeerId[peerId]?.generation == lease.generation"))
        XCTAssertTrue(removal.contains("return removed"))
    }

    func testIOSFileTransferInboundMetadataFailuresFailClosed() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("SkyBridge Compass iOS/SkyBridgeCompassiOS/Sources/Core/FileTransfer/FileTransferNetworkService.swift"),
            encoding: .utf8
        )

        let receiveStart = try XCTUnwrap(source.range(of: "private func receiveMetadata"))
        let receiveEnd = try XCTUnwrap(
            source.range(of: "private nonisolated func getPeerName", range: receiveStart.lowerBound..<source.endIndex)
        )
        let receiveMetadataBlock = String(source[receiveStart.lowerBound..<receiveEnd.lowerBound])

        XCTAssertTrue(source.contains("private enum InboundInitialMetadataError"))
        XCTAssertTrue(receiveMetadataBlock.contains("decodeInboundInitialMetadataHeader"))
        XCTAssertTrue(receiveMetadataBlock.contains("decodeInboundInitialMetadataPayload"))
        XCTAssertTrue(receiveMetadataBlock.contains("Result<TransferHeader, InboundInitialMetadataError>"))
        XCTAssertTrue(receiveMetadataBlock.contains("Result<FileMetadata, InboundInitialMetadataError>"))
        XCTAssertTrue(receiveMetadataBlock.contains("rejectInboundMetadataConnection"))
        for reason in [
            "header_receive_failed",
            "missing_header",
            "malformed_header",
            "unsupported_resume_request",
            "unexpected_initial_message",
            "invalid_metadata_length",
            "metadata_receive_failed",
            "missing_metadata_payload",
            "malformed_metadata_json"
        ] {
            XCTAssertTrue(source.contains("\"\(reason)\""), "Missing fail-closed reason \(reason)")
        }
        XCTAssertTrue(receiveMetadataBlock.contains("activeConnections.removeValue(forKey: connectionId)"))
        XCTAssertTrue(receiveMetadataBlock.contains("connection.stateUpdateHandler = nil"))
        XCTAssertTrue(receiveMetadataBlock.contains("connection.cancel()"))
        XCTAssertFalse(receiveMetadataBlock.contains("try? JSONDecoder().decode(FileMetadata.self"))
        XCTAssertFalse(receiveMetadataBlock.contains("error.localizedDescription"))
    }
}
