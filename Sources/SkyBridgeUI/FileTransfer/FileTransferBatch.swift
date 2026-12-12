import Foundation
import Combine
import SkyBridgeCore

/// A window owns the draft across navigation. Only a verified receipt retires a sent file.
@MainActor
public final class FileTransferBatch<Recipient: Identifiable>: ObservableObject {
    enum State {
        case ready
        case sending(URL)
        case interrupted(URL, String, receiptUnknown: Bool)
        case received
    }

    @Published private(set) var files: [URL] = []
    @Published private(set) var recipient: Recipient?
    @Published private(set) var confirmedCount = 0
    @Published private(set) var state = State.ready
    private var batchOwner: Recipient?
    private var currentAttempt: FileTransferManager.OutboundFileAttempt?

    public init() {}

    var isSending: Bool {
        if case .sending = state { return true }
        return false
    }

    var pendingResumeOffset: Int64? { currentAttempt?.requestedResumeOffset }

    var awaitingReceiptCheck: Bool {
        if case .interrupted(_, _, true) = state { return true }
        return false
    }

    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if case .received = state { clear() }
        for url in urls where !files.contains(url) { files.append(url) }
    }

    func remove(_ file: URL) {
        guard !isSending else { return }
        files.removeAll { $0 == file }
        if files.isEmpty { clear() }
        else if case .interrupted(let interrupted, _, _) = state, file == interrupted {
            currentAttempt = nil
            state = .ready
        }
    }

    func clear() {
        guard !isSending else { return }
        files = []
        recipient = nil
        batchOwner = nil
        currentAttempt = nil
        confirmedCount = 0
        state = .ready
    }

    func canSelect(_ next: Recipient, samePeer: (Recipient, Recipient) -> Bool) -> Bool {
        !isSending && (batchOwner.map { samePeer($0, next) } ?? true)
    }

    @discardableResult
    func select(_ next: Recipient, samePeer: (Recipient, Recipient) -> Bool) -> Bool {
        guard canSelect(next, samePeer: samePeer) else { return false }
        if case .received = state { clear() }
        recipient = next
        return true
    }

    func authorizeRetryOfUnconfirmedFile() {
        guard awaitingReceiptCheck else { return }
        currentAttempt = nil
        state = .ready
    }

    /// Commit the recipient and queue in the button action, before any asynchronous work.
    @discardableResult
    func startSending(
        to displayedRecipient: Recipient,
        using sendFile: @escaping @MainActor (URL, Recipient, FileTransferManager.OutboundFileAttempt) async throws -> Void,
        describeError: @escaping @MainActor (Error) -> String
    ) -> Task<Void, Never>? {
        guard !isSending, !awaitingReceiptCheck, let target = recipient,
              target.id == displayedRecipient.id, let first = files.first else { return nil }
        let scheduled = files
        batchOwner = target
        state = .sending(first)
        return Task { @MainActor in
            for file in scheduled {
                state = .sending(file)
                let attempt = currentAttempt ?? FileTransferManager.OutboundFileAttempt()
                currentAttempt = attempt
                do {
                    try Task.checkCancellation()
                    try await sendFile(file, target, attempt)
                } catch {
                    let unknown: Bool
                    if case FileTransferError.deliveryConfirmationUnknown = error { unknown = true }
                    else { unknown = attempt.requiresReceiptCheck }
                    state = .interrupted(file, describeError(error), receiptUnknown: unknown)
                    return
                }
                currentAttempt = nil
                confirmedCount += 1
                files.removeAll { $0 == file }
            }
            if files.isEmpty { batchOwner = nil }
            state = files.isEmpty ? .received : .ready
        }
    }
}
