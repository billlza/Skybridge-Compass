/// The responder first displays its number, then receives an approval request only after
/// the peer confirms. A legacy key exchange issues its verification number after approval.
enum PairingApprovalPresentation: Equatable {
    case inactive
    case waitingForPairingCode
    case compareCode(String)
    case displayForPeer(String?)
    case approvedPairing(String?)
    case webRTCSessionOnly(approved: Bool)
    case legacyRequest
    case legacyVerification(String?)
    case rejected

    init(isCurrent: Bool, binding: String?, suite: String?, code: String?, hasDecision: Bool, rejected: Bool, webRTCComparison: Bool = false, webRTCSessionOnly: Bool = false) {
        guard isCurrent else { self = .inactive; return }
        guard !rejected else { self = .rejected; return }
        let number = code.flatMap { value in
            value.utf8.count == 6 && value.utf8.allSatisfy { (48...57).contains($0) } ? value : nil
        }
        if webRTCSessionOnly { self = .webRTCSessionOnly(approved: hasDecision) }
        else if webRTCComparison {
            let currentNumber = suite == "webrtc_pairing_sas_v1" ? number : nil
            if hasDecision { self = .approvedPairing(currentNumber) }
            else if let currentNumber { self = .compareCode(currentNumber) }
            else { self = .waitingForPairingCode }
        } else if binding?.hasPrefix("PIB-1|") == true {
            self = .displayForPeer(suite == "PIB-1-v3-candidate" ? number : nil)
        } else if let binding, binding.hasPrefix("PIB-1") {
            // Only the matching role's transcript may enable its decision. A later
            // session verification number must never substitute for this pairing number.
            let matching = (binding.hasPrefix("PIB-1-peer|") && suite == "PIB-1-v3")
                || (binding.hasPrefix("PIB-1-requester|") && suite == "PIB-1")
            let pairingNumber = matching ? number : nil
            if hasDecision {
                self = .approvedPairing(pairingNumber)
            } else if let pairingNumber {
                self = .compareCode(pairingNumber)
            } else {
                self = .waitingForPairingCode
            }
        } else {
            self = hasDecision ? .legacyVerification(number) : .legacyRequest
        }
    }

    var permitsApproval: Bool {
        switch self {
        case .compareCode, .legacyRequest, .webRTCSessionOnly(false): true
        default: false
        }
    }

    var awaitsDecision: Bool {
        permitsApproval || self == .waitingForPairingCode
    }

    var number: String? {
        switch self {
        case .compareCode(let code): code
        case .displayForPeer(let code), .approvedPairing(let code), .legacyVerification(let code): code
        default: nil
        }
    }

    var instructions: String {
        switch self {
        case .inactive:
            "这次配对请求已结束。"
        case .waitingForPairingCode, .displayForPeer(nil):
            "正在获取本次配对号码。"
        case .compareCode:
            "请核对两台设备显示的 6 位号码。完全一致时才能确认。号码不同或设备不在身边时，请拒绝。"
        case .displayForPeer:
            "请先在另一台设备上核对并确认这个号码。如果此 Mac 随后询问，请在这里确认同一个号码。"
        case .approvedPairing:
            "此 Mac 已批准这次请求。如果另一台设备仍在等待，请在那里核对号码并确认。"
        case .webRTCSessionOnly(false):
            "对方未提供双端号码核对。仅在你正在连接这台设备时允许本次连接。"
        case .webRTCSessionOnly(true): "已允许本次连接。下次连接仍需确认。"
        case .legacyRequest:
            "仅在你正在配对这台设备时允许。此 Mac 会在连接验证后显示验证码。"
        case .legacyVerification(nil):
            "此 Mac 已允许这次请求，正在等待连接生成验证码。"
        case .legacyVerification:
            "请在另一台设备的身份验证页面输入上方的 6 位号码。"
        case .rejected:
            "本次配对已被拒绝。"
        }
    }
}
