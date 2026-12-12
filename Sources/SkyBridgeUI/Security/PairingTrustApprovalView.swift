import SkyBridgeCore
import SwiftUI

@available(macOS 14.0, *)
public struct PairingTrustApprovalSheet: View {
    public let request: PairingTrustApprovalService.Request
    public let onDecision: (PairingTrustApprovalService.Decision) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var service = PairingTrustApprovalService.shared
    @State private var rememberedRequestID: UUID?

    public init(
        request: PairingTrustApprovalService.Request,
        onDecision: @escaping (PairingTrustApprovalService.Decision) -> Void
    ) {
        self.request = request
        self.onDecision = onDecision
    }

    private var presentation: PairingApprovalPresentation {
        PairingApprovalPresentation(
            isCurrent: service.pendingRequest?.id == request.id,
            binding: request.policyBindingKey,
            suite: service.pendingVerificationSuite,
            code: service.pendingVerificationCode,
            hasDecision: service.pendingDecision != nil,
            rejected: service.pendingDecision == .reject,
            webRTCComparison: request.webRTCMode == .numberComparison,
            webRTCSessionOnly: request.webRTCMode == .sessionOnly
        )
    }

    var completionText: String {
        guard service.pendingRequest?.id == request.id else { return PairingApprovalPresentation.inactive.instructions }
        return service.pendingResolutionNotice ?? presentation.instructions
    }

    private var mayRemember: Bool {
        guard request.webRTCMode != .sessionOnly, let key = request.policyBindingKey else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section {
                        Label {
                            Text(request.displayName)
                                .font(.title2.weight(.semibold))
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: "lock.shield.fill").foregroundStyle(Color.accentColor)
                        }

                        if let number = presentation.number {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("本次配对号码").font(.subheadline).foregroundStyle(.secondary)
                                Text(number)
                                    .font(.system(size: 38, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                    .accessibilityLabel(Text(number.map(String.init).joined(separator: " ")))
                            }
                            .padding(.vertical, 4)
                        }

                        Text(completionText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if presentation.awaitsDecision && mayRemember {
                        Section {
                            Toggle("记住这台设备", isOn: Binding(
                                get: { rememberedRequestID == request.id },
                                set: { rememberedRequestID = $0 ? request.id : nil }
                            ))
                            .disabled(service.isPendingResolutionInFlight)
                            Text("默认仅允许本次请求。记住后，此 Mac 可以自动批准来自同一设备身份的同类请求。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    DisclosureGroup("高级设备详情") {
                        if let platform = request.platform, !platform.isEmpty {
                            LabeledContent("平台", value: platform)
                        }
                        if let model = request.model, !model.isEmpty {
                            LabeledContent("型号", value: model)
                        }
                        if let os = request.osVersion, !os.isEmpty {
                            LabeledContent("系统", value: os)
                        }
                        LabeledContent("设备 ID", value: request.declaredDeviceId)
                        LabeledContent("连接地址", value: request.peerEndpoint)
                        if let algorithm = request.protocolIdentityAlgorithm, !algorithm.isEmpty {
                            LabeledContent("签名算法", value: algorithm)
                        }
                        if let fingerprint = request.protocolIdentityFingerprint, !fingerprint.isEmpty {
                            LabeledContent("身份指纹") {
                                Text(fingerprint)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let suite = service.pendingVerificationSuite, service.pendingRequest?.id == request.id {
                            LabeledContent("协议套件", value: suite)
                        }
                        if request.kemKeyCount > 0 {
                            LabeledContent("KEM 公钥数", value: String(request.kemKeyCount))
                        }
                    }
                }

                Divider()
                HStack {
                    if service.isPendingResolutionInFlight {
                        ProgressView("正在处理确认…").controlSize(.small)
                    }
                    Spacer()
                    if presentation.awaitsDecision {
                        Button(request.webRTCMode == .numberComparison ? "号码不一致，拒绝" : "拒绝", role: .destructive) { resolve(.reject) }
                        Button(request.webRTCMode == .sessionOnly ? "仅允许本次连接" : presentation == .legacyRequest ? "允许配对" : "号码一致，确认") {
                            resolve(mayRemember && rememberedRequestID == request.id ? .alwaysAllow : .allowOnce)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!presentation.permitsApproval)
                    } else {
                        Button("关闭") { close() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
                .disabled(service.isPendingResolutionInFlight)
                .padding()
            }
            .navigationTitle("设备配对")
        }
        .frame(minWidth: 480, minHeight: 365)
        .interactiveDismissDisabled(service.isPendingResolutionInFlight)
    }

    private func close() {
        guard service.pendingRequest?.id == request.id, !service.isPendingResolutionInFlight else { return }
        service.userDismissedCurrentPrompt()
        dismiss()
    }

    private func resolve(_ decision: PairingTrustApprovalService.Decision) {
        guard !service.isPendingResolutionInFlight, presentation.awaitsDecision,
              decision == .reject || presentation.permitsApproval else { return }
        onDecision(decision)
    }
}
