import SwiftUI
import UniformTypeIdentifiers
import SkyBridgeCore
import AVKit

/// 文件传输界面 - 符合Apple官方设计的现代化文件传输体验
public struct FileTransferView: View {

 // MARK: - 状态管理
    @StateObject private var fileTransferManager = FileTransferManager.shared
    private typealias Recipient = FileTransferManager.Recipient
    @StateObject private var batch: FileTransferBatch<Recipient>
    @ObservedObject private var devices = UnifiedOnlineDeviceManager.shared
    @ObservedObject private var presence = ConnectionPresenceService.shared
    @State private var recipients: [Recipient] = []
    @State private var choosingRecipient = false
    @State private var connectingDevice: OnlineDevice?
    @State private var pairingMessage: String?
    @State private var pairingDetails: String?
    @State private var showRetryConfirmation = false
    private let connect: (@MainActor (OnlineDevice) async throws -> FileTransferManager.Recipient?)?
    private let showInvitation: (() -> Void)?
    @State private var selectedTab = 0
    @State private var dragOver = false
    @State private var previewingFile: PreviewedFile?
    @State private var transferErrorMessage: String?

 // 威胁警报状态 - Requirements: 4.3
    @State private var showingThreatAlert = false
    @State private var threatAlertResult: FileScanResult?

    private var hasActiveTransfers: Bool {
        !fileTransferManager.activeTransfers.isEmpty
    }

    @MainActor
    public init() {
        _batch = StateObject(wrappedValue: FileTransferBatch())
        connect = nil
        showInvitation = nil
    }

    @MainActor
    public init(
        batch: FileTransferBatch<FileTransferManager.Recipient>,
        connect: (@MainActor (OnlineDevice) async throws -> FileTransferManager.Recipient?)? = nil,
        showInvitation: (() -> Void)? = nil
    ) {
        _batch = StateObject(wrappedValue: batch)
        self.connect = connect
        self.showInvitation = showInvitation
    }

    public var body: some View {
        HStack(spacing: 0) {
 // 侧边栏 - 设备和连接
            sidebarContent

 // 主内容区域
            mainContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: batch.files.isEmpty) { _, isEmpty in
            if !isEmpty && batch.recipient == nil {
                choosingRecipient = true
                devices.startDiscovery()
            }
        }
        .task {
            if !batch.files.isEmpty && batch.recipient == nil {
                choosingRecipient = true
                devices.startDiscovery()
            }
            // Capability admission can complete after the connection itself is published.
            // Poll only while this view is on screen. A refreshed row never replaces a selection.
            while !Task.isCancelled {
                recipients = await fileTransferManager.authenticatedRecipients()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .task(id: connectingDevice?.id) {
            guard let device = connectingDevice, let connect else { return }
            defer { if connectingDevice?.id == device.id { connectingDevice = nil } }
            do {
                let matched = try await connect(device)
                let choices = await fileTransferManager.authenticatedRecipients()
                try Task.checkCancellation()
                recipients = choices
                if let matched, choices.contains(where: { $0.id == matched.id }),
                   selectRecipient(matched) {
                    return
                }
                pairingMessage = batchText("fileTransfer.batch.chooseAuthenticated")
            } catch {
                guard !Task.isCancelled else { return }
                pairingMessage = pairingGuidance(error)
                pairingDetails = HandshakeErrorLocalizer.localizedMessage(for: error)
            }
        }
        .confirmationDialog(batchText("fileTransfer.batch.possiblyDelivered"), isPresented: $showRetryConfirmation) {
            Button(batchText("fileTransfer.batch.retryConfirmed")) { batch.authorizeRetryOfUnconfirmedFile() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(batchText("fileTransfer.batch.checkReceiptFirst"))
        }
        .sheet(item: $previewingFile) { previewFile in
            MediaPreviewView(fileURL: previewFile.url)
        }
        .alert(
            "文件未发送",
            isPresented: Binding(
                get: { transferErrorMessage != nil },
                set: { if !$0 { transferErrorMessage = nil } }
            )
        ) {
            Button("好的", role: .cancel) {
                transferErrorMessage = nil
            }
        } message: {
            Text(transferErrorMessage ?? "")
        }
 // 威胁警报对话框 - Requirements: 4.3
        .sheet(isPresented: $showingThreatAlert) {
            if let result = threatAlertResult {
                ThreatAlertDialog(
                    result: result,
                    onDelete: {
                        handleThreatAction(.delete, for: result)
                    },
                    onQuarantine: {
                        handleThreatAction(.quarantine, for: result)
                    },
                    onIgnore: {
                        handleThreatAction(.ignore, for: result)
                    }
                )
            }
        }
 // 监听威胁检测通知
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("FileScanThreatDetected"))) { note in
            if let info = note.userInfo,
               let result = info["scanResult"] as? FileScanResult,
               result.verdict == .unsafe {
                threatAlertResult = result
                showingThreatAlert = true
            }
        }
    }

 // MARK: - 侧边栏内容
    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            connectionStatusCard
            Divider().opacity(0.6).blendMode(.overlay)
            quickActionsCard.disabled(batch.isSending)
            Divider().opacity(0.6).blendMode(.overlay)
            recentTransfersCard
            Spacer()
        }
        .tahoeLiquidGlassCard()
        .frame(width: 240)
    }

 // MARK: - 主内容区域
    private var mainContent: some View {
        VStack(spacing: 0) {
 // 现代化标签栏
            modernTabBar

 // 主要内容
            #if os(macOS)
            if selectedTab == 0 {
                modernFileTransferTab
            } else {
                enhancedTransferHistoryTab
            }
            #else
            TabView(selection: $selectedTab) {
                modernFileTransferTab.tag(0)
                enhancedTransferHistoryTab.tag(1)
            }
            #endif
        }
    }

 // MARK: - 连接状态卡片
    private var connectionStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "wifi.circle.fill")
                    .foregroundColor(.blue)
                    .font(.title2)
                Text(batchText("fileTransfer.batch.transferStatus"))
                    .font(.headline)
                    .fontWeight(.semibold)
            }

            HStack {
                Circle()
                    .fill(hasActiveTransfers ? Color.green : Color.gray)
                    .frame(width: 10, height: 10)
                    .scaleEffect(hasActiveTransfers ? 1.2 : 1.0)
                    .animation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true), value: hasActiveTransfers)

                Text(LocalizationManager.shared.localizedString(hasActiveTransfers ? "status.transferring" : "status.idle"))
                    .font(.subheadline)
                    .foregroundColor(.skyBridgePanelSecondary)
                    .animation(.easeInOut(duration: 0.3), value: hasActiveTransfers)
            }

            if hasActiveTransfers {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(LocalizationManager.shared.localizedString("fileTransfer.totalProgress"))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                        Spacer()
                        Text("\(Int(fileTransferManager.totalProgress * 100))%")
                            .font(.caption)
                            .fontWeight(.medium)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.3), value: fileTransferManager.totalProgress)
                    }

                    ProgressView(value: fileTransferManager.totalProgress)
                        .tint(.blue)
                        .animation(.easeInOut(duration: 0.5), value: fileTransferManager.totalProgress)
                }
                .transition(.opacity.combined(with: .scale))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: hasActiveTransfers)
    }

 // MARK: - 快速操作卡片
    private var quickActionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LocalizationManager.shared.localizedString("fileTransfer.quickActions"))
                .font(.headline)
                .fontWeight(.semibold)

            VStack(spacing: 8) {
                Button(action: selectFiles) {
                    HStack {
                        Image(systemName: "doc.badge.plus")
                            .foregroundColor(.blue)
                        Text(LocalizationManager.shared.localizedString("action.selectFiles"))
                            .fontWeight(.medium)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)

                Divider()

                Button(action: selectFolder) {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                            .foregroundColor(.orange)
                        Text(batchText("fileTransfer.batch.folderContents"))
                            .fontWeight(.medium)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)

                if let showInvitation, !choosingRecipient {
                    Divider()
                    Button(action: showInvitation) {
                        Label(batchText("fileTransfer.batch.invitation"), systemImage: "qrcode")
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 8)
                }
            }
        }
    }

 // MARK: - 最近传输卡片
    private var recentTransfersCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LocalizationManager.shared.localizedString("fileTransfer.recentTransfers"))
                .font(.headline)
                .fontWeight(.semibold)

            let recentTransfers = Array(fileTransferManager.transferHistory.suffix(3).reversed())
            if recentTransfers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundColor(.gray)
                    Text(LocalizationManager.shared.localizedString("fileTransfer.recent.empty"))
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                VStack(spacing: 8) {
                    ForEach(recentTransfers) { transfer in
                        CompactTransferRowView(transfer: transfer)
                    }
                }
            }
        }
    }

 // MARK: - 现代化标签栏
    private var modernTabBar: some View {
        HStack(spacing: 0) {
            ModernTabButton(
                title: LocalizationManager.shared.localizedString("fileTransfer.tab.transfer"),
                icon: "arrow.up.arrow.down.circle",
                isSelected: selectedTab == 0
            ) {
                selectedTab = 0
            }

            ModernTabButton(
                title: LocalizationManager.shared.localizedString("fileTransfer.tab.history"),
                icon: "clock.arrow.circlepath",
                isSelected: selectedTab == 1
            ) {
                selectedTab = 1
            }
        }
        #if os(macOS)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
        #else
        .padding(.horizontal)
        .background(.thinMaterial)
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        #endif
    }

 // MARK: - 现代化文件传输标签页
    private var modernFileTransferTab: some View {
        ScrollView {
            VStack(spacing: 24) {
 // 拖拽区域
                if batch.files.isEmpty { modernDropZone.disabled(batch.isSending) }
                recipientSection
                batchResult

 // 选中的文件
                if !batch.files.isEmpty {
                    selectedFilesSection
                        .tahoeLiquidGlassCard()
                }

 // 活跃传输
                activeTransfersSection
                if !batch.files.isEmpty { modernDropZone.disabled(batch.isSending) }
            }
            .padding()
        }
        .skyBridgeContentGlassViewport()
    }

    private func batchText(_ key: String, _ arguments: CVarArg...) -> String {
        let text = LocalizationManager.shared.localizedString(key)
        return arguments.isEmpty ? text : String(format: text, locale: Locale.current, arguments: arguments)
    }

    private func canChoose(_ candidate: Recipient) -> Bool {
        batch.canSelect(candidate) { previous, next in
            previous.isSameAuthenticatedPeer(as: next)
        }
    }

    @discardableResult
    private func selectRecipient(_ candidate: Recipient) -> Bool {
        guard batch.select(candidate, samePeer: { $0.isSameAuthenticatedPeer(as: $1) }) else { return false }
        choosingRecipient = false
        pairingMessage = nil
        pairingDetails = nil
        return true
    }

    private var recipientSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(batchText("fileTransfer.batch.recipient")).font(.headline)
                    if let target = batch.recipient {
                        Text(target.deviceName)
                        Text(recipients.contains { $0.id == target.id } ? batchText("fileTransfer.batch.ready") : batchText("fileTransfer.batch.disconnected"))
                            .font(.caption).foregroundStyle(Color.skyBridgePanelSecondary)
                    }
                }
                Spacer()
                Button(choosingRecipient ? batchText("fileTransfer.batch.hideList") : (batch.recipient == nil ? batchText("fileTransfer.batch.chooseDevice") : batchText("fileTransfer.batch.changeConnection"))) {
                    choosingRecipient.toggle()
                    if choosingRecipient { devices.startDiscovery() }
                }
                .disabled(batch.isSending || connectingDevice != nil)
                .skyBridgeSecondaryButton()
                .accessibilityIdentifier("files.chooseRecipient")
            }
            if choosingRecipient {
                recipientChoices
            }
            if let target = batch.recipient, !batch.files.isEmpty {
                Button {
                    batch.startSending(to: target, using: { [fileTransferManager] url, recipient, attempt in
                        try await fileTransferManager.sendFile(at: url, to: recipient, attempt: attempt)
                    }, describeError: transferGuidance)
                } label: {
                    if batch.pendingResumeOffset != nil && !batch.awaitingReceiptCheck {
                        Label(batchText("fileTransfer.batch.resumeTo", target.deviceName), systemImage: "arrow.clockwise")
                    } else {
                        Label(batchText("fileTransfer.batch.sendTo", target.deviceName, batch.files.count), systemImage: "paperplane.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(connectingDevice != nil || batch.isSending || batch.awaitingReceiptCheck || !recipients.contains { $0.id == target.id })
                .accessibilityIdentifier("files.sendToRecipient")
            }
        }
        .padding()
        .tahoeLiquidGlassCard()
    }

    @ViewBuilder private var recipientChoices: some View {
        if recipients.isEmpty {
            if presence.activeConnections.isEmpty {
                Text(batchText("fileTransfer.batch.chooseNearby"))
                    .font(.callout).foregroundStyle(Color.skyBridgePanelSecondary)
            } else {
                ForEach(presence.activeConnections) { peer in
                    Label(batchText("fileTransfer.batch.noReceiveChannel", peer.displayName),
                          systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .accessibilityIdentifier("files.connectedWithoutReceiveChannel")
                }
            }
        } else {
            Text(batchText("fileTransfer.batch.authenticated")).font(.subheadline)
            ForEach(recipients) { peer in
                Button {
                    selectRecipient(peer)
                } label: {
                    HStack {
                        Text(peer.deviceName)
                        Spacer()
                        Text(recipientDetail(peer)).foregroundStyle(Color.skyBridgePanelSecondary)
                    }
                }
                .skyBridgeSecondaryButton()
                .disabled(connectingDevice != nil || batch.isSending || !canChoose(peer))
                .accessibilityIdentifier("files.recipient." + peer.id)
            }
        }
        if connect != nil {
            let nearby = devices.onlineDevices.filter {
                !$0.isLocalDevice && $0.connectionStatus != .offline
                    && $0.connectionStatus != .connected && devices.hasResolvedConnectableControlRoute(for: $0)
            }
            if !nearby.isEmpty {
                Text(batchText("fileTransfer.batch.nearby")).font(.subheadline)
                ForEach(nearby) { device in
                    Button {
                        guard connectingDevice == nil else { return }
                        connectingDevice = device
                        pairingMessage = nil
                        pairingDetails = nil
                    } label: {
                        HStack {
                            Text(device.name)
                            Spacer()
                            if connectingDevice?.id == device.id { ProgressView().controlSize(.small) }
                            Text(connectingDevice?.id == device.id ? batchText("fileTransfer.batch.connecting") : batchText("fileTransfer.batch.connect"))
                        }
                    }
                    .skyBridgeSecondaryButton()
                    .disabled(connectingDevice != nil || batch.isSending)
                }
            }
        }
        if let pairingMessage { Text(pairingMessage).font(.callout) }
        if let pairingDetails {
            DisclosureGroup(batchText("fileTransfer.batch.advancedConnection")) {
                Text(pairingDetails).font(.caption).textSelection(.enabled)
            }
        }
        if let showInvitation {
            Button(batchText("fileTransfer.batch.invitation"), action: showInvitation)
                .skyBridgeSecondaryButton()
                .accessibilityIdentifier("files.inviteDevice")
                .disabled(batch.isSending || connectingDevice != nil)
        }
    }

    private func recipientDetail(_ peer: Recipient) -> String {
        let transport: String
        switch peer.transport {
        case .lan: transport = batchText("fileTransfer.batch.lan")
        case .usb: transport = "USB"
        case .webRTC: transport = batchText("fileTransfer.batch.remote")
        }
        if recipients.contains(where: { $0.id != peer.id && $0.deviceName == peer.deviceName && $0.transport == peer.transport }) {
            return "\(transport) · \(peer.deviceID.suffix(8))"
        }
        return transport
    }

    @ViewBuilder private var batchResult: some View {
        switch batch.state {
        case .ready:
            EmptyView()
        case .sending(let file):
            HStack {
                ProgressView().controlSize(.small)
                Text(batchText("fileTransfer.batch.sending", file.lastPathComponent, batch.confirmedCount))
            }
        case .received:
            if let target = batch.recipient {
                Label(batchText("fileTransfer.batch.received", target.deviceName, batch.confirmedCount), systemImage: "checkmark.circle")
                    .accessibilityIdentifier("files.batchReceived")
            }
        case .interrupted(let file, let reason, let unknown):
            VStack(alignment: .leading, spacing: 8) {
                Label(unknown ? batchText("fileTransfer.batch.noReceipt", file.lastPathComponent) : batchText("fileTransfer.batch.stopped", file.lastPathComponent),
                      systemImage: "exclamationmark.triangle")
                Text(reason)
                if !unknown, let offset = batch.pendingResumeOffset {
                    Text(batchText("fileTransfer.batch.resumeProgress", Self.formatFileSize(offset)))
                }
                Text(batchText("fileTransfer.batch.retained", batch.confirmedCount))
                if unknown {
                    Button(batchText("fileTransfer.batch.checkedReceipt")) { showRetryConfirmation = true }
                        .skyBridgeSecondaryButton()
                }
            }
            .font(.callout)
            .accessibilityIdentifier("files.batchInterrupted")
        }
    }

 // MARK: - 现代化拖拽区域
    private var modernDropZone: some View {
        VStack(spacing: 20) {
            Image(systemName: dragOver ? "plus.circle.fill" : "plus.circle.dashed")
                .font(.system(size: 64))
                .foregroundColor(dragOver ? .blue : .gray)
                .animation(.easeInOut(duration: 0.2), value: dragOver)

            VStack(spacing: 8) {
                Text(LocalizationManager.shared.localizedString("fileTransfer.drop.title"))
                    .font(.title2)
                    .fontWeight(.semibold)

                Text(LocalizationManager.shared.localizedString("fileTransfer.drop.subtitle"))
                    .font(.subheadline)
                    .foregroundColor(.skyBridgePanelSecondary)
            }

            HStack(spacing: 16) {
                Button(LocalizationManager.shared.localizedString("action.selectFiles")) {
                    selectFiles()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(batchText("fileTransfer.batch.folderContents")) {
                    selectFolder()
                }
                .skyBridgeSecondaryButton()
                .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 200)
        .padding(40)
        .tahoeLiquidGlassCard()
        .onDrop(of: [.fileURL], isTargeted: $dragOver) { providers in
            handleFileDrop(providers: providers)
        }
    }

 // MARK: - 选中文件区域
    private var selectedFilesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(LocalizationManager.shared.localizedString("fileTransfer.selectedFiles"))
                    .font(.title3)
                    .fontWeight(.semibold)

                Text("(\(batch.files.count))")
                    .font(.title3)
                    .foregroundColor(.skyBridgePanelSecondary)

                Spacer()

                Button(batchText("fileTransfer.batch.clearPending")) { batch.clear() }
                    .skyBridgeSecondaryButton()
                    .accessibilityIdentifier("files.clearPending")
                    .disabled(batch.isSending)
            }

            LazyVGrid(columns: [
                GridItem(.adaptive(minimum: 300), spacing: 16)
            ], spacing: 16) {
                ForEach(batch.files, id: \.self) { fileURL in
                    ModernFileCard(fileURL: fileURL) {
                        batch.remove(fileURL)
                    } onPreview: {
#if canImport(AppKit)
                        MacFilePreviewWindowPresenter.shared.show(fileURL: fileURL)
#else
                        previewingFile = PreviewedFile(url: fileURL)
#endif
                    }
                }
            }
        }
        .padding()
    }

 // MARK: - 活跃传输区域
    private var activeTransfersSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(LocalizationManager.shared.localizedString("fileTransfer.activeTransfers"))
                .font(.title3)
                .fontWeight(.semibold)

            if fileTransferManager.activeTransfers.isEmpty {
                EmptyStateView(
                    title: LocalizationManager.shared.localizedString("fileTransfer.active.emptyTitle"),
                    subtitle: LocalizationManager.shared.localizedString("fileTransfer.active.emptySubtitle"),
                    systemImage: "arrow.up.arrow.down.circle"
                )
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(Array(fileTransferManager.activeTransfers.values), id: \.id) { transfer in
                        ModernTransferRowView(transfer: transfer) {
 // cancelTransfer 是同步方法，不需要 await
                            fileTransferManager.cancelTransfer(transfer.id)
                        }
                    }
                }
            }
        }
        .tahoeLiquidGlassCard()
    }

 // MARK: - 增强的传输历史标签页
    private var enhancedTransferHistoryTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(LocalizationManager.shared.localizedString("fileTransfer.history.title"))
                    .font(.title2)
                    .fontWeight(.bold)

                Spacer()

                Button(LocalizationManager.shared.localizedString("fileTransfer.history.clear")) {
                    fileTransferManager.clearHistory()
                }
                .skyBridgeSecondaryButton()
                .accessibilityIdentifier("files.clearHistory")
                .disabled(fileTransferManager.transferHistory.isEmpty)
            }
            .padding(.horizontal)

            if fileTransferManager.transferHistory.isEmpty {
                EmptyStateView(
                    title: LocalizationManager.shared.localizedString("fileTransfer.history.emptyTitle"),
                    subtitle: LocalizationManager.shared.localizedString("fileTransfer.history.emptySubtitle"),
                    systemImage: "clock.arrow.circlepath"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(fileTransferManager.transferHistory.reversed()) { transfer in
                            EnhancedHistoryRowView(transfer: transfer)
                        }
                    }
                    .padding(.horizontal)
                }
                .skyBridgeContentGlassViewport()
            }

            Spacer()
        }
    }

 // MARK: - 威胁处理

 /// 威胁处理操作类型
    private enum ThreatAction {
        case delete
        case quarantine
        case ignore
    }

 /// 处理威胁操作 - Requirements: 4.3
    private func handleThreatAction(_ action: ThreatAction, for result: FileScanResult) {
        let fileURL = result.fileURL

        switch action {
        case .delete:
 // 删除文件
            do {
                try FileManager.default.removeItem(at: fileURL)
                SkyBridgeLogger.ui.info("🗑️ 已删除威胁文件: \(fileURL.lastPathComponent)")
            } catch {
                SkyBridgeLogger.ui.error("❌ 删除文件失败: \(error.localizedDescription)")
            }

        case .quarantine:
 // 移动到隔离区
            let fm = FileManager.default
            let quarantineBase = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
            let quarantineDir = quarantineBase.appendingPathComponent("SkyBridge/Quarantine")

            do {
                try fm.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
                let quarantinePath = quarantineDir.appendingPathComponent(fileURL.lastPathComponent)
                try fm.moveItem(at: fileURL, to: quarantinePath)
                SkyBridgeLogger.ui.info("🔒 已隔离威胁文件: \(fileURL.lastPathComponent)")
            } catch {
                SkyBridgeLogger.ui.error("❌ 隔离文件失败: \(error.localizedDescription)")
            }

        case .ignore:
 // 忽略风险，仅记录日志
            SkyBridgeLogger.ui.warning("⚠️ 用户选择忽略威胁: \(fileURL.lastPathComponent)")
        }

 // 关闭警报
        showingThreatAlert = false
        threatAlertResult = nil
    }

 // MARK: - 辅助方法
    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    DispatchQueue.main.async {
                        if let url, url.hasDirectoryPath {
                            transferErrorMessage = batchText("fileTransfer.batch.regularFilesOnly")
                        } else if let url {
                            batch.add([url])
                        } else {
                            transferErrorMessage = error?.localizedDescription ?? batchText("fileTransfer.batch.dropFailed")
                        }
                    }
                }
            }
        }
        return true
    }

    private func selectFiles() { selectFiles(in: nil) }

    private func selectFiles(in directory: URL?) {
        let panel = NSOpenPanel()
        panel.directoryURL = directory
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if panel.runModal() == .OK {
            batch.add(panel.urls)
        }
    }

    private func selectFolder() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false

        if panel.runModal() == .OK, let url = panel.url {
            selectFiles(in: url)
        }
    }

    private func pairingGuidance(_ error: Error) -> String {
        switch error as? P2PDiscoveryError {
        case .targetAuthorityConflict:
            return batchText("fileTransfer.batch.identityConflict")
        case .peerPQCSuiteUnavailable:
            return batchText("fileTransfer.batch.incompatible")
        case .localNetworkPermissionDenied:
            return batchText("fileTransfer.batch.localNetworkPermission")
        case .deviceNotConnected, .noConnectableEndpoint, .noLiveControlRoute, .scanningFailed, .timeout:
            return batchText("fileTransfer.batch.unreachable")
        case .connectionCancelled:
            return batchText("fileTransfer.batch.cancelled")
        default:
            return batchText("fileTransfer.batch.verificationFailed")
        }
    }

    private func transferGuidance(_ error: Error) -> String {
        if let networkError = error as? FileTransferNetworkError,
           case .localNetworkPermissionDenied = networkError {
            return batchText("fileTransfer.batch.localNetworkPermission")
        }
        if let routeError = error as? FileTransferRouteAvailabilityError {
            switch routeError {
            case .noAuthenticatedPeer: return batchText("fileTransfer.batch.secureConnectionLost")
            case .noLiveTransferRoute: return batchText("fileTransfer.batch.refreshOriginal")
            }
        }
        if error is CancellationError { return batchText("fileTransfer.batch.interrupted") }
        return error.localizedDescription
    }

    private func fileIcon(for url: URL) -> String {
        let pathExtension = url.pathExtension.lowercased()

        switch pathExtension {
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "heic":
            return "photo"
        case "mp4", "mov", "avi", "mkv", "wmv":
            return "video"
        case "mp3", "wav", "aac", "flac", "m4a":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        case "doc", "docx":
            return "doc.text"
        case "xls", "xlsx":
            return "tablecells"
        case "ppt", "pptx":
            return "rectangle.on.rectangle"
        case "zip", "rar", "7z":
            return "archivebox"
        default:
            return "doc"
        }
    }

    private static func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - 支持组件

private struct ModernTabButton: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3)
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
            }
            .foregroundColor(isSelected ? .blue : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(isSelected ? Color.blue.opacity(0.1) : .clear)
            .overlay(alignment: .bottom) {
                Rectangle().fill(isSelected ? Color.blue : .clear)
                    .frame(height: 3)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .buttonStyle(PlainButtonStyle())
        .animation(.easeInOut(duration: 0.2), value: isSelected)
    }
}

private struct PreviewedFile: Identifiable {
    let url: URL

    var id: String {
        url.standardizedFileURL.path
    }
}

private struct ModernFileCard: View {
    let fileURL: URL
    let onRemove: () -> Void
    let onPreview: () -> Void
    @State private var fileSizeText: String?

    var body: some View {
        HStack(spacing: 12) {
 // 文件图标
            Image(systemName: fileIcon(for: fileURL))
                .font(.title2)
                .foregroundColor(.blue)
                .frame(width: 40, height: 40)
                .background(Color.blue.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

 // 文件信息
            VStack(alignment: .leading, spacing: 4) {
                Text(fileURL.lastPathComponent)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)

                if let fileSizeText {
                    Text(fileSizeText)
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                }
            }

            Spacer()

 // 操作按钮
            HStack(spacing: 8) {
                if FilePreviewKind.isPreviewable(fileURL) {
                    Button(action: onPreview) {
                        HStack {
                            Image(systemName: "play.circle")
                            Text(LocalizationManager.shared.localizedString("action.preview"))
                        }
                        .foregroundStyle(.primary)
                    }
                    .skyBridgeSecondaryButton()
                }

                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding()
        .task(id: fileURL) {
            fileSizeText = await loadFileSizeText(for: fileURL)
        }
    }

    private func fileIcon(for url: URL) -> String {
        let pathExtension = url.pathExtension.lowercased()

        switch pathExtension {
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "heic":
            return "photo"
        case "mp4", "mov", "avi", "mkv", "wmv":
            return "video"
        case "mp3", "wav", "aac", "flac", "m4a":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        default:
            return "doc"
        }
    }

    private static func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func loadFileSizeText(for url: URL) async -> String? {
        let fileSize = await Task.detached(priority: .utility) {
            try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
        }.value
        return fileSize.map(Self.formatFileSize)
    }
}

private struct ModernTransferRowView: View {
    @ObservedObject private var transfer: FileTransfer
    let onCancel: () -> Void
    @State private var isAnimating = false

    init(transfer: FileTransfer, onCancel: @escaping () -> Void) {
        self.transfer = transfer
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
 // 传输方向图标
                Image(systemName: transfer.direction == .outgoing ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundColor(transfer.direction == .outgoing ? .blue : .green)
                    .font(.title2)
                    .scaleEffect(isAnimating && transfer.status == .transferring ? 1.1 : 1.0)
                    .animation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true), value: isAnimating)

 // 文件信息
                VStack(alignment: .leading, spacing: 2) {
                    Text(transfer.fileName)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .lineLimit(1)

                    Text(formatFileSize(transfer.fileSize))
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                }

                Spacer()

 // 状态和进度
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(Int(transfer.progress * 100))%")
                        .font(.caption)
                        .fontWeight(.medium)
                        .contentTransition(.numericText())

                    Text(transfer.status.displayName)
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)
                }

 // 取消按钮
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
            }

 // 进度条 - 优化动画和响应性
            ProgressView(value: transfer.progress)
                .tint(.blue)
                .animation(.easeInOut(duration: 0.3), value: transfer.progress)
        }
        .padding()
        .onAppear {
            if transfer.status == .transferring {
                isAnimating = true
            } else if transfer.status == .completed {
                FileTransferManager.shared.recordProductFileTransferCompletionVisible(
                    for: transfer
                )
            }
        }
        .onChange(of: transfer.status) { _, newStatus in
            withAnimation {
                isAnimating = newStatus == .transferring
            }
            if newStatus == .completed {
                FileTransferManager.shared.recordProductFileTransferCompletionVisible(
                    for: transfer
                )
            }
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

private struct CompactTransferRowView: View {
    let transfer: FileTransfer

    private var hasOperationalWarning: Bool {
        transfer.status == .completed && transfer.error != nil
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: transfer.receiptDeliveryStatus == .unknown || hasOperationalWarning
                ? "exclamationmark.triangle.fill"
                : (transfer.status == .completed ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .foregroundColor(transfer.receiptDeliveryStatus == .unknown || hasOperationalWarning
                    ? .orange
                    : (transfer.status == .completed ? .green : .red))
                .font(.caption)

            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.fileName)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)

                if let completedAt = transfer.completedAt {
                    Text(formatDate(completedAt))
                        .font(.caption2)
                        .foregroundColor(.skyBridgePanelSecondary)
                }

                if transfer.receiptDeliveryStatus == .unknown {
                    Text(LocalizationManager.shared.localizedString("fileTransfer.receiptDeliveryUnknown"))
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }

                if hasOperationalWarning, let warning = transfer.error {
                    Text(warning)
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .onAppear {
            guard transfer.status == .completed else { return }
            FileTransferManager.shared.recordProductFileTransferCompletionVisible(
                for: transfer
            )
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

private struct EnhancedHistoryRowView: View {
    let transfer: FileTransfer
    @State private var showingScanDetails = false

    private var hasOperationalWarning: Bool {
        transfer.status == .completed && transfer.error != nil
    }

    var body: some View {
        HStack(spacing: 12) {
 // 状态图标
            Image(systemName: transfer.receiptDeliveryStatus == .unknown || hasOperationalWarning
                ? "exclamationmark.triangle.fill"
                : (transfer.status == .completed ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .foregroundColor(transfer.receiptDeliveryStatus == .unknown || hasOperationalWarning
                    ? .orange
                    : (transfer.status == .completed ? .green : .red))
                .font(.title2)

 // 文件信息
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.fileName)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)

                HStack {
                    Text(formatFileSize(transfer.fileSize))
                        .font(.caption)
                        .foregroundColor(.skyBridgePanelSecondary)

                    if let completedAt = transfer.completedAt {
                        Text("•")
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)

                        Text(formatDate(completedAt))
                            .font(.caption)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                }

                // Show saved path for inbound completed transfers so the user can locate the file easily.
                if transfer.direction == .incoming,
                   transfer.status == .completed,
                   let url = transfer.localPath {
                    Text(url.path)
                        .font(.caption2)
                        .foregroundColor(.skyBridgePanelSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if transfer.receiptDeliveryStatus == .unknown {
                    Text(LocalizationManager.shared.localizedString("fileTransfer.receiptDeliveryUnknown"))
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }


                if hasOperationalWarning, let warning = transfer.error {
                    Text(warning)
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
            }

            Spacer()

 // 扫描结果摘要 - Requirements: 4.2, 7.2
            if let scanResult = transfer.scanResult {
                Button {
                    showingScanDetails = true
                } label: {
                    HStack(spacing: 4) {
                        scanVerdictIcon(scanResult.verdict)
                            .font(.caption)

                        if !scanResult.warnings.isEmpty {
                            Text("(\(scanResult.warnings.count))")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        }

 // 扫描时长
                        Text(formatScanDuration(scanResult.scanDuration))
                            .font(.caption2)
                            .foregroundColor(.skyBridgePanelSecondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(scanVerdictBackground(scanResult.verdict), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            // Reveal received file in Finder (macOS only).
            #if os(macOS)
            if transfer.direction == .incoming,
               transfer.status == .completed,
               let url = transfer.localPath {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                        .foregroundColor(.skyBridgePanelSecondary)
                }
                .buttonStyle(.plain)
                .help("在 Finder 中显示")
            }
            #endif

 // 传输方向
            Image(systemName: transfer.direction == .outgoing ? "arrow.up" : "arrow.down")
                .foregroundColor(.skyBridgePanelSecondary)
                .font(.caption)
        }
        .padding()
        #if os(macOS)
        .skyBridgeContentGlass(cornerRadius: 12, reading: true)
        #else
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        #endif
        .sheet(isPresented: $showingScanDetails) {
            if let scanResult = transfer.scanResult {
                ScanDetailSheet(result: scanResult)
            }
        }
        .onAppear {
            guard transfer.status == .completed else { return }
            FileTransferManager.shared.recordProductFileTransferCompletionVisible(
                for: transfer
            )
        }
    }

    private func scanVerdictIcon(_ verdict: ScanVerdict) -> some View {
        Group {
            switch verdict {
            case .safe:
                Image(systemName: "checkmark.shield.fill")
                    .foregroundColor(.green)
            case .warning:
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundColor(.orange)
            case .unsafe:
                Image(systemName: "xmark.shield.fill")
                    .foregroundColor(.red)
            case .unknown:
                Image(systemName: "questionmark.circle.fill")
                    .foregroundColor(.gray)
            }
        }
    }

    private func scanVerdictBackground(_ verdict: ScanVerdict) -> Color {
        switch verdict {
        case .safe:
            return .green.opacity(0.15)
        case .warning:
            return .orange.opacity(0.15)
        case .unsafe:
            return .red.opacity(0.15)
        case .unknown:
            return .gray.opacity(0.15)
        }
    }

    private func formatScanDuration(_ duration: TimeInterval) -> String {
        if duration < 1 {
            return String(format: "%.0fms", duration * 1000)
        } else {
            return String(format: "%.1fs", duration)
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

private struct ModernSettingCard<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(.blue)
                    .font(.title3)
                Text(title)
                    .font(.headline)
                    .fontWeight(.semibold)
            }

            content
        }
        .padding()
        #if os(macOS)
        .skyBridgeContentGlass(cornerRadius: 16, reading: true)
        #else
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        #endif
    }
}

private struct ModernToggleRow: View {
    let title: String
    let description: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text(description)
                    .font(.caption)
                    .foregroundColor(.skyBridgePanelSecondary)
            }

            Spacer()

            Toggle("", isOn: $isOn)
        }
    }
}

private struct EmptyStateView: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: systemImage)
                .font(.system(size: 48))
                .foregroundColor(.gray)

            VStack(spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundColor(.skyBridgePanelSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}



// MARK: - 枚举和扩展

@MainActor
enum TransferSpeed: CaseIterable {
    case slow, normal, fast

    var displayName: String {
        switch self {
        case .slow: return LocalizationManager.shared.localizedString("transferSpeed.slow")
        case .normal: return LocalizationManager.shared.localizedString("transferSpeed.normal")
        case .fast: return LocalizationManager.shared.localizedString("transferSpeed.fast")
        }
    }
}

@MainActor
extension TransferStatus {
    var displayName: String {
        switch self {
        case .preparing:
            return LocalizationManager.shared.localizedString("transferStatus.preparing")
        case .transferring:
            return LocalizationManager.shared.localizedString("transferStatus.transferring")
        case .paused:
            return LocalizationManager.shared.localizedString("transferStatus.paused")
        case .completed:
            return LocalizationManager.shared.localizedString("transferStatus.completed")
        case .failed:
            return LocalizationManager.shared.localizedString("transferStatus.failed")
        case .cancelled:
            return LocalizationManager.shared.localizedString("transferStatus.cancelled")
        }
    }
}

private extension View {
    func tahoeLiquidGlassCard(cornerRadius: CGFloat = 24) -> some View {
        #if os(macOS)
        padding(20)
            .skyBridgeContentGlass(cornerRadius: cornerRadius, reading: true)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        #else
        skyBridgeLiquidGlassCard(cornerRadius: cornerRadius)
        #endif
    }
}

#if DEBUG
struct FileTransferView_Previews: PreviewProvider {
    static var previews: some View {
        FileTransferView(batch: FileTransferBatch())
    }
}
#endif
