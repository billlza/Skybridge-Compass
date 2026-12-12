import SwiftUI
import SkyBridgeProtocolCore
#if canImport(UIKit)
import QuartzCore
import UIKit
#endif

/// 主内容视图 - 应用入口
@available(iOS 17.0, *)
struct ContentView: View {
    @EnvironmentObject private var appState: AppStateManager
    @EnvironmentObject private var authManager: AuthenticationManager
    @EnvironmentObject private var themeConfiguration: ThemeConfiguration
    @EnvironmentObject private var connectionManager: P2PConnectionManager
    @StateObject private var crossNetworkManager = CrossNetworkWebRTCManager.instance
    @StateObject private var inboundFileTransferApproval = InboundFileTransferApprovalService.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var pairingTrustError: String?
    @StateObject private var handshakeApproval = HandshakeConfigurationApproval.shared

    var body: some View {
        Group {
            if authManager.isRestoringSession {
                ZStack {
                    Color(uiColor: .systemBackground)
                        .ignoresSafeArea()
                    ProgressView()
                        .controlSize(.large)
                }
                .accessibilityIdentifier("content.restoringSession")
            } else if authManager.isAuthenticated {
                // 已认证 - 显示主控制台
                DashboardView()
                    .accessibilityIdentifier("content.dashboard")
            } else {
                // 未认证 - 显示登录界面
                AuthenticationView()
                    .accessibilityIdentifier("content.authentication")
            }
        }
        .background(
            PairingTrustPromptWindowPresenter(
                request: connectionManager.pendingPairingTrustRequest ?? crossNetworkManager.pendingNumberComparison,
                sceneIsActive: scenePhase == .active,
                onDecision: { req, decision in
                    Task { @MainActor in
                        do {
                            if req.purpose == .webRTCNumberComparison {
                                try crossNetworkManager.resolveNumberComparison(req, decision: decision)
                                return
                            }
                            try await connectionManager.resolvePairingTrustRequest(
                                req,
                                decision: decision
                            )
                        } catch {
                            pairingTrustError = error.localizedDescription
                        }
                    }
                }
            )
            .frame(width: 0, height: 0)
        )
        .alert(
            "配对/信任更新失败",
            isPresented: Binding(
                get: { pairingTrustError != nil },
                set: { if !$0 { pairingTrustError = nil } }
            )
        ) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(pairingTrustError ?? "未知错误")
        }
        .alert(
            RuntimeLocalization.string("idleConnection.prompt.title"),
            isPresented: Binding(
                get: { crossNetworkManager.idleConnectionPrompt != nil },
                set: { presenting in
                    if !presenting {
                        crossNetworkManager.dismissIdleConnectionPrompt()
                    }
                }
            )
        ) {
            Button(RuntimeLocalization.string("idleConnection.keep"), role: .cancel) {
                crossNetworkManager.dismissIdleConnectionPrompt()
            }
            Button(RuntimeLocalization.string("idleConnection.disconnect"), role: .destructive) {
                Task {
                    await crossNetworkManager.disconnect()
                    await MainActor.run {
                        crossNetworkManager.dismissIdleConnectionPrompt()
                    }
                }
            }
        } message: {
            Text(
                String(
                    format: RuntimeLocalization.string("idleConnection.prompt.message"),
                    crossNetworkManager.idleConnectionPrompt?.deviceName
                        ?? RuntimeLocalization.string("idleConnection.notification.defaultDevice")
                )
            )
        }
        .sheet(item: Binding(get: { handshakeApproval.pending }, set: { value in
            if value == nil, let pending = handshakeApproval.pending { handshakeApproval.resolve(pending.id, decision: .reject) }
        })) { request in
            NavigationStack {
                Form {
                    Section(request.profile == nil ? "已配对设备请求在 CLI 审批文件" : "已配对设备请求管理握手配置") {
                        if let profile = request.profile { Text("请求切换到 \(profile.title)") }
                        else { Text("允许此身份在其 CLI 查看并逐次允许或拒绝它发送的文件。不会自动接收，也不能审批其他设备的文件。") }
                        Text(request.identity.deviceID).font(.caption).textSelection(.enabled)
                        Text(request.identity.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        if request.profile != nil { Text("授权仅限 Q-Periapt、X-Wing 和 ML-KEM。不会更换配对身份或启用 Classic；现有连接继续使用原套件。") }
                    }
                    Button(request.profile == nil ? "允许 10 分钟" : "仅允许本次") { handshakeApproval.resolve(request.id, decision: .allowOnce) }
                    Button("始终允许此配对身份") { handshakeApproval.resolve(request.id, decision: .alwaysAllow) }
                    Button("拒绝", role: .cancel) { handshakeApproval.resolve(request.id, decision: .reject) }
                }.navigationTitle(request.profile == nil ? "CLI 文件审批授权" : "握手配置授权")
            }
        }
        .sheet(
            item: Binding(
                get: { inboundFileTransferApproval.pendingRequest },
                set: { request in
                    if request == nil {
                        inboundFileTransferApproval.rejectPendingRequestBecausePresentationEnded()
                    }
                }
            )
        ) { request in
            InboundFileTransferApprovalView(
                pendingRequest: request,
                onApprove: { inboundFileTransferApproval.approve(request) },
                onReject: { inboundFileTransferApproval.reject(request) }
            )
        }
    }
}

#if canImport(UIKit)
@available(iOS 17.0, *)
struct PairingTrustPromptWindowPresenter: UIViewControllerRepresentable {
    let request: P2PConnectionManager.PairingTrustRequest?
    let sceneIsActive: Bool
    let onDecision: @MainActor (P2PConnectionManager.PairingTrustRequest, P2PConnectionManager.PairingTrustDecision) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let hostViewController = UIViewController()
        let hostView = PairingTrustPromptHostView()
        hostViewViewControllerAttach(
            hostView,
            to: hostViewController,
            coordinator: context.coordinator
        )
        return hostViewController
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.update(
            request: request,
            hostViewController: uiViewController,
            sceneIsActive: sceneIsActive,
            onDecision: onDecision
        )
    }

    @MainActor
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        (uiViewController.viewIfLoaded as? PairingTrustPromptHostView)?.onWindowSceneChange = nil
        coordinator.retireWindow()
    }

    @MainActor
    private func hostViewViewControllerAttach(
        _ hostView: PairingTrustPromptHostView,
        to hostViewController: UIViewController,
        coordinator: Coordinator
    ) {
        hostViewController.view = hostView
        coordinator.attach(hostViewController: hostViewController)
        hostView.onWindowSceneChange = { [weak coordinator] scene in
            coordinator?.hostWindowSceneDidChange(scene)
        }
    }

    @MainActor
    final class Coordinator {
        private struct PendingPresentation {
            let request: P2PConnectionManager.PairingTrustRequest
            let onDecision: @MainActor (
                P2PConnectionManager.PairingTrustRequest,
                P2PConnectionManager.PairingTrustDecision
            ) -> Void
        }

        private var window: UIWindow?
        private var hostingController: PairingTrustPromptHostingController?
        private weak var hostViewController: UIViewController?
        private var pendingPresentation: PendingPresentation?
        private var sceneIsActive = false
        private var currentRequestId: UUID?
        private var presentationToken: UUID?
        private var settledRequestId: UUID?
        private weak var previousKeyWindow: UIWindow?
        private let sceneActivationEvaluator: @MainActor (UIWindowScene) -> Bool

        init(
            sceneActivationEvaluator: @escaping @MainActor (UIWindowScene) -> Bool = {
                $0.activationState == .foregroundActive
            }
        ) {
            self.sceneActivationEvaluator = sceneActivationEvaluator
        }

        func attach(hostViewController: UIViewController) {
            self.hostViewController = hostViewController
        }

        func hostWindowSceneDidChange(_ scene: UIWindowScene?) {
            if let window,
               window.windowScene !== scene {
                retirePresentationWindow()
            }
            guard let scene else {
                return
            }
            guard sceneIsActive, sceneActivationEvaluator(scene) else {
                suspendWindowForInactiveScene()
                return
            }
            presentPendingPresentationIfPossible()
        }

        func update(
            request: P2PConnectionManager.PairingTrustRequest?,
            hostViewController: UIViewController,
            sceneIsActive: Bool,
            onDecision: @escaping @MainActor (P2PConnectionManager.PairingTrustRequest, P2PConnectionManager.PairingTrustDecision) -> Void
        ) {
            attach(hostViewController: hostViewController)
            self.sceneIsActive = sceneIsActive
            retirePresentationWindowIfHostSceneChanged()

            guard let request else {
                settledRequestId = nil
                dismissWindow()
                return
            }

            guard settledRequestId != request.id else {
                suspendWindowForInactiveScene()
                return
            }
            if settledRequestId != nil {
                settledRequestId = nil
            }

            pendingPresentation = PendingPresentation(
                request: request,
                onDecision: onDecision
            )
            guard sceneIsActive else {
                suspendWindowForInactiveScene()
                return
            }
            presentPendingPresentationIfPossible()
        }

        private func presentPendingPresentationIfPossible() {
            guard sceneIsActive,
                  let pendingPresentation,
                  let scene = hostViewController?.viewIfLoaded?.window?.windowScene,
                  sceneActivationEvaluator(scene) else {
                return
            }

            let request = pendingPresentation.request

            ensureWindow(for: scene)

            let token: UUID
            if currentRequestId == request.id, let existingToken = presentationToken {
                if hostingController?.rootView.presentation?.request == request {
                    presentWindowIfReady()
                    return
                }
                token = existingToken
            } else {
                token = UUID()
            }
            currentRequestId = request.id
            presentationToken = token
            let presentation = PairingTrustPromptWindowPresentation(
                request: request,
                onDecision: { [weak self] decision in
                    guard let self,
                          self.canClaimDecision(requestId: request.id, token: token),
                          let current = self.pendingPresentation, current.request == request else {
                        return
                    }
                    self.settledRequestId = request.id
                    self.dismissWindow()
                    current.onDecision(request, decision)
                }
            )
            hostingController?.rootView = PairingTrustPromptWindowContent(
                presentation: presentation
            )
            presentWindowIfReady()
        }

        func dismissWindow() {
            pendingPresentation = nil
            let hadPresentation = currentRequestId != nil || presentationToken != nil
            currentRequestId = nil
            presentationToken = nil

            guard let dismissedWindow = window,
                  let dismissedHostingController = hostingController,
                  hadPresentation || dismissedHostingController.rootView.presentation != nil else {
                return
            }

            dismissedWindow.isUserInteractionEnabled = false
            dismissedWindow.accessibilityElementsHidden = true
            dismissedWindow.alpha = 0
            relinquishPromptKeyWindowIfNeeded()

            // Keep the additional window and hosting controller alive. Toggling UIWindow.isHidden
            // while UIKit is still presenting this controller can leave appearance calls unbalanced.
            // A newer request invalidates this cleanup by changing the request/token state.
            DispatchQueue.main.async { [weak self, weak dismissedWindow, weak dismissedHostingController] in
                guard let self,
                      let dismissedWindow,
                      let dismissedHostingController,
                      self.window === dismissedWindow,
                      self.hostingController === dismissedHostingController,
                      self.currentRequestId == nil,
                      self.presentationToken == nil else {
                    return
                }
                dismissedHostingController.rootView = PairingTrustPromptWindowContent(
                    presentation: nil
                )
            }
        }

        func retireWindow() {
            pendingPresentation = nil
            settledRequestId = nil
            sceneIsActive = false
            hostViewController = nil
            retirePresentationWindow()
        }

        private func retirePresentationWindow() {
            currentRequestId = nil
            presentationToken = nil
            relinquishPromptKeyWindowIfNeeded()

            guard let retiringWindow = window else {
                precondition(
                    hostingController == nil,
                    "The pairing prompt window and hosting controller must share one lifetime."
                )
                return
            }
            guard let retiringHostingController = hostingController else {
                preconditionFailure(
                    "A pairing prompt window must never exist without its hosting controller."
                )
            }
            window = nil
            hostingController = nil

            retiringWindow.isUserInteractionEnabled = false
            retiringWindow.accessibilityElementsHidden = true
            retiringWindow.alpha = 0
            retiringHostingController.retire(from: retiringWindow)
        }

#if DEBUG || SKYBRIDGE_TESTING
        var testOnlyHostingControllerIdentifier: ObjectIdentifier? {
            hostingController.map(ObjectIdentifier.init)
        }

        var testOnlyWindowIdentifier: ObjectIdentifier? {
            window.map(ObjectIdentifier.init)
        }

        var testOnlyWindowObject: UIWindow? {
            window
        }

        var testOnlyHostingControllerObject: UIViewController? {
            hostingController
        }

        var testOnlyIsWindowHidden: Bool? {
            window?.isHidden
        }

        var testOnlyIsWindowKey: Bool? {
            window?.isKeyWindow
        }

        var testOnlyIsWindowConcealed: Bool {
            guard let window else { return true }
            return window.alpha == 0
                && !window.isUserInteractionEnabled
                && window.accessibilityElementsHidden
        }

        var testOnlyHasPromptContent: Bool {
            hostingController?.rootView.presentation != nil
        }

        func testOnlyDecisionHandler() -> (@MainActor (P2PConnectionManager.PairingTrustDecision) -> Void)? {
            hostingController?.rootView.presentation?.onDecision
        }
#endif

        private func presentWindowIfReady() {
            guard let window,
                  currentRequestId != nil,
                  presentationToken != nil,
                  let scene = window.windowScene,
                  sceneActivationEvaluator(scene) else {
                return
            }

            window.accessibilityElementsHidden = false
            window.alpha = 1
            window.isUserInteractionEnabled = true
            if window.isHidden {
                if let currentKeyWindow = window.windowScene?.windows.first(where: \.isKeyWindow),
                   currentKeyWindow !== window {
                    previousKeyWindow = currentKeyWindow
                }
                window.makeKeyAndVisible()
            } else if !window.isKeyWindow {
                if let currentKeyWindow = window.windowScene?.windows.first(where: \.isKeyWindow),
                   currentKeyWindow !== window {
                    previousKeyWindow = currentKeyWindow
                }
                window.makeKey()
            }
        }

        private func suspendWindowForInactiveScene() {
            guard let window else { return }
            currentRequestId = nil
            presentationToken = nil
            window.isUserInteractionEnabled = false
            window.accessibilityElementsHidden = true
            window.alpha = 0
            relinquishPromptKeyWindowIfNeeded()
        }

        private func retirePresentationWindowIfHostSceneChanged() {
            guard let window else { return }
            guard let hostScene = hostViewController?.viewIfLoaded?.window?.windowScene,
                  window.windowScene === hostScene else {
                retirePresentationWindow()
                return
            }
        }

        private func canClaimDecision(requestId: UUID, token: UUID) -> Bool {
            guard currentRequestId == requestId,
                  presentationToken == token,
                  sceneIsActive,
                  let window,
                  !window.isHidden,
                  window.alpha > 0,
                  window.isUserInteractionEnabled,
                  !window.accessibilityElementsHidden,
                  window.isKeyWindow,
                  let scene = window.windowScene,
                  hostViewController?.viewIfLoaded?.window?.windowScene === scene,
                  sceneActivationEvaluator(scene) else {
                return false
            }
            return true
        }

        private func relinquishPromptKeyWindowIfNeeded() {
            guard let promptWindow = window, promptWindow.isKeyWindow else {
                previousKeyWindow = nil
                return
            }

            let owningScene = promptWindow.windowScene
            let cachedWindow: UIWindow?
            if let candidate = previousKeyWindow,
               candidate !== promptWindow,
               candidate.windowScene === owningScene,
               !candidate.isHidden {
                cachedWindow = candidate
            } else {
                cachedWindow = nil
            }
            let fallbackWindow = owningScene?.windows.first { candidate in
                candidate !== promptWindow
                    && !candidate.isHidden
                    && candidate.alpha > 0
                    && candidate.windowLevel == .normal
                    && candidate.rootViewController != nil
            }

            promptWindow.resignKey()
            (cachedWindow ?? fallbackWindow)?.makeKey()
            previousKeyWindow = nil
        }

        private func ensureWindow(for scene: UIWindowScene) {
            if let window,
               window.windowScene === scene,
               hostingController != nil {
                return
            }

            retirePresentationWindow()

            let hostingController = PairingTrustPromptHostingController()
            hostingController.view.backgroundColor = .clear

            let promptWindow = UIWindow(windowScene: scene)
            promptWindow.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
            promptWindow.backgroundColor = .clear
            promptWindow.rootViewController = hostingController
            promptWindow.isUserInteractionEnabled = false
            promptWindow.accessibilityElementsHidden = true
            promptWindow.alpha = 0
            promptWindow.isHidden = true

            self.hostingController = hostingController
            window = promptWindow
        }

    }
}

@available(iOS 17.0, *)
private final class PairingTrustPromptHostView: UIView {
    var onWindowSceneChange: (@MainActor (UIWindowScene?) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowSceneChange?(window?.windowScene)
    }
}

@available(iOS 17.0, *)
private struct PairingTrustPromptWindowPresentation {
    let request: P2PConnectionManager.PairingTrustRequest
    let onDecision: @MainActor (P2PConnectionManager.PairingTrustDecision) -> Void
}

@available(iOS 17.0, *)
private struct PairingTrustPromptWindowContent: View {
    let presentation: PairingTrustPromptWindowPresentation?

    @ViewBuilder
    var body: some View {
        if let presentation {
            ZStack {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture {
                        presentation.onDecision(.reject)
                    }

                PairingTrustRequestSheet(
                    request: presentation.request,
                    onDecision: presentation.onDecision
                )
                .frame(maxWidth: 540, maxHeight: 660)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(radius: 24)
                .padding(20)
                .accessibilityIdentifier("pairing.overlay")
            }
        } else {
            Color.clear
                .accessibilityHidden(true)
        }
    }
}

@available(iOS 17.0, *)
@MainActor
private final class PairingTrustPromptHostingController:
    UIHostingController<PairingTrustPromptWindowContent>
{
    private enum AppearanceState {
        case detached
        case appearing
        case visible
        case disappearing
    }

    private struct PendingRetirement {
        let token: UUID
        let window: UIWindow
    }

    private var appearanceState = AppearanceState.detached
    private var pendingRetirement: PendingRetirement?
    private var scheduledRetirementToken: UUID?

    init() {
        super.init(rootView: PairingTrustPromptWindowContent(presentation: nil))
    }

    @available(*, unavailable)
    required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("PairingTrustPromptHostingController is programmatic-only.")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appearanceState = .appearing
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appearanceState = .visible
        scheduleRetirementAdvanceIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        appearanceState = .disappearing
        guard !animated, let token = pendingRetirement?.token else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.appearanceState == .disappearing,
                  let retirement = self.pendingRetirement,
                  retirement.token == token,
                  retirement.window.isHidden else {
                return
            }
            // Secondary UIWindow teardown does not consistently deliver viewDidDisappear for a
            // non-animated hide. Once the next main turn observes the window as hidden, UIKit's
            // synchronous disappearance transaction has ended and the graph can advance safely.
            self.appearanceState = .detached
            self.scheduleRetirementAdvanceIfNeeded()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        appearanceState = .detached
        scheduleRetirementAdvanceIfNeeded()
    }

    func retire(from window: UIWindow) {
        precondition(
            pendingRetirement == nil,
            "A pairing prompt hosting controller may only retire once."
        )
        precondition(
            window.rootViewController === self,
            "The retiring pairing prompt window must own this hosting controller."
        )

        pendingRetirement = PendingRetirement(token: UUID(), window: window)
        scheduleRetirementAdvanceIfNeeded()
    }

    private func scheduleRetirementAdvanceIfNeeded() {
        guard let retirement = pendingRetirement,
              scheduledRetirementToken != retirement.token else {
            return
        }
        scheduledRetirementToken = retirement.token
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledRetirementToken = nil
            self.advanceRetirement(token: retirement.token)
        }
    }

    private func advanceRetirement(token: UUID) {
        guard let retirement = pendingRetirement,
              retirement.token == token else {
            return
        }

        switch appearanceState {
        case .appearing, .disappearing:
            return
        case .visible:
            if !retirement.window.isHidden {
                retirement.window.isHidden = true
                scheduleRetirementAdvanceIfNeeded()
                return
            }
            // Some secondary-window hides do not start a controller disappearance transaction.
            // Reaching this branch on a later main turn proves that appearance completed before
            // the hide and UIKit kept the controller stable while the window became hidden.
            appearanceState = .detached
            completeRetirement(token: token)
        case .detached:
            guard retirement.window.isHidden else {
                // A visible UIWindow whose root has not reached viewDidAppear is still entering
                // UIKit's appearance transaction. viewDidAppear will continue retirement on the
                // following main-queue turn.
                return
            }
            completeRetirement(token: token)
        }
    }

    private func completeRetirement(token: UUID) {
        guard let retirement = pendingRetirement,
              retirement.token == token else {
            return
        }
        pendingRetirement = nil
        rootView = PairingTrustPromptWindowContent(presentation: nil)
        retirement.window.rootViewController = nil
    }
}
#endif

@available(iOS 17.0, *)
extension P2PConnectionManager.PairingTrustRequest {
    var pairingNumberForDisplay: String? {
        guard purpose != .kemIdentityExchange, let code = verificationCode,
              code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return code
    }

    var permitsUserApproval: Bool {
        purpose == .kemIdentityExchange || ((purpose == .protocolIdentityBinding || purpose == .webRTCNumberComparison) && pairingNumberForDisplay != nil)
    }
}

@available(iOS 17.0, *)
private struct PairingTrustRequestSheet: View {
    @State private var rememberedRequestID: UUID?
    let request: P2PConnectionManager.PairingTrustRequest
    let onDecision: @MainActor (P2PConnectionManager.PairingTrustDecision) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(request.deviceName).font(.title2.weight(.semibold))
                    if request.purpose != .kemIdentityExchange {
                        if let number = request.pairingNumberForDisplay {
                            Text(number)
                                .font(.system(size: 34, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                                .accessibilityIdentifier("pairing.verificationCode")
                        } else {
                            Text(RuntimeLocalization.string("pairing.number.unavailable"))
                        }
                    }
                } footer: {
                    if request.purpose == .protocolIdentityBinding || request.purpose == .webRTCNumberComparison {
                        Text(RuntimeLocalization.string("pairing.verification.help"))
                    }
                }

                if request.purpose.isInformationalComparison {
                    Section {
                        Text(RuntimeLocalization.string("pairing.candidate.waiting"))
                    } footer: {
                        Text(RuntimeLocalization.string(
                            request.purpose == .protocolIdentityBindingFinalAcknowledgement
                                ? "pairing.confirm.waiting.info" : "pairing.candidate.info"
                        ))
                    }
                } else if request.purpose == .webRTCNumberComparison {
                    Section {
                        Button(RuntimeLocalization.string("pairing.number.matchOnce")) {
                            guard request.permitsUserApproval else { return }
                            onDecision(.allowOnce)
                        }
                        .disabled(!request.permitsUserApproval)
                        .accessibilityIdentifier("pairing.allowOnce")
                        Button(RuntimeLocalization.string("pairing.number.matchRemember")) {
                            guard request.permitsUserApproval else { return }
                            onDecision(.alwaysAllow)
                        }
                        .disabled(!request.permitsUserApproval)
                        .accessibilityIdentifier("pairing.alwaysAllow")
                        Button(RuntimeLocalization.string("pairing.number.mismatch"), role: .destructive) {
                            onDecision(.reject)
                        }
                        .accessibilityIdentifier("pairing.reject")
                    } footer: {
                        Text(RuntimeLocalization.string("pairing.remember.help"))
                    }
                } else {
                    Section {
                        Toggle(RuntimeLocalization.string("pairing.remember.device"), isOn: Binding(
                            get: { rememberedRequestID == request.id },
                            set: { rememberedRequestID = $0 ? request.id : nil }
                        ))
                        .accessibilityIdentifier("pairing.remember")
                    } footer: {
                        Text(RuntimeLocalization.string("pairing.remember.help"))
                    }

                    Section {
                        Button {
                            guard request.permitsUserApproval else { return }
                            onDecision(rememberedRequestID == request.id ? .alwaysAllow : .allowOnce)
                        } label: {
                            Text(RuntimeLocalization.string(request.purpose == .kemIdentityExchange
                                ? "pairing.allow.legacy" : "pairing.confirm.match"))
                        }
                        .disabled(!request.permitsUserApproval)
                        .accessibilityIdentifier(rememberedRequestID == request.id ? "pairing.alwaysAllow" : "pairing.allowOnce")

                        Button(role: .destructive) { onDecision(.reject) } label: {
                            Text(RuntimeLocalization.string("拒绝"))
                        }
                        .accessibilityIdentifier("pairing.reject")
                    }
                }

                DisclosureGroup(RuntimeLocalization.string("pairing.advanced.device")) {
                    LabeledContent(RuntimeLocalization.string("平台"), value: request.platform.displayName)
                    if !request.modelName.isEmpty {
                        LabeledContent(RuntimeLocalization.string("型号"), value: request.modelName)
                    }
                    LabeledContent(RuntimeLocalization.string("系统"), value: request.osVersion)
                    LabeledContent(RuntimeLocalization.string("Peer ID"), value: request.peerId)
                    if !request.declaredDeviceId.isEmpty {
                        LabeledContent(RuntimeLocalization.string("声明的 Device ID"), value: request.declaredDeviceId)
                    }
                    if let fingerprint = request.protocolIdentityFingerprint, !fingerprint.isEmpty {
                        LabeledContent(RuntimeLocalization.string("pairing.identity.fingerprint"), value: fingerprint)
                    }
                    if request.kemKeyCount > 0 {
                        LabeledContent(RuntimeLocalization.string("KEM Keys"), value: String(request.kemKeyCount))
                    }
                }
            }
            .accessibilityIdentifier("pairing.sheet")
            .navigationTitle(RuntimeLocalization.string(
                request.purpose.isInformationalComparison ? "设备确认码" : "pairing.title"
            ))
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(RuntimeLocalization.string("关闭")) { onDecision(.reject) }
                }
            }
        }
    }
}

// MARK: - Preview
#if DEBUG
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(AppStateManager())
            .environmentObject(AuthenticationManager.instance)
            .environmentObject(ThemeConfiguration.instance)
            .environmentObject(LocalizationManager.instance)
            .environmentObject(P2PConnectionManager.instance)
    }
}
#endif
