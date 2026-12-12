import Foundation
import XCTest
@testable import SkyBridgeUI
@testable import SkyBridgeCore

@MainActor
final class FileTransferBatchTests: XCTestCase {
    private struct Peer: Equatable, Identifiable {
        var id: String { identity + "/" + String(session) }
        let identity: String
        let session: Int
    }
    private let a = Peer(identity: "A", session: 1)
    private let b = Peer(identity: "B", session: 2)
    private let one = URL(fileURLWithPath: "/one")
    private let two = URL(fileURLWithPath: "/two")
    private let three = URL(fileURLWithPath: "/three")
    private let four = URL(fileURLWithPath: "/four")
    private func samePeer(_ a: Peer, _ b: Peer) -> Bool { a.identity == b.identity }

    func testOfflineAndUnselectedDraftIsRetained() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one, two, one])
        await batch.startSending(to: a, using: { _, _, _ in XCTFail("No user-selected authenticated recipient") },
                         describeError: { $0.localizedDescription })?.value
        XCTAssertEqual(batch.files, [one, two])
        XCTAssertEqual(batch.confirmedCount, 0)
    }

    func testStaleButtonAndDoubleClickCannotRedirectOrStartSecondSend() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one])
        XCTAssertTrue(batch.select(b, samePeer: samePeer))
        XCTAssertNil(batch.startSending(to: a, using: { _, _, _ in XCTFail("Stale button") },
                                        describeError: { $0.localizedDescription }))
        var delivered: [Peer] = []
        let sending = batch.startSending(to: b, using: { _, target, _ in delivered.append(target) },
                                         describeError: { $0.localizedDescription })
        XCTAssertTrue(batch.isSending)
        XCTAssertFalse(batch.select(a, samePeer: samePeer))
        XCTAssertNil(batch.startSending(to: b, using: { _, _, _ in XCTFail("Duplicate send") },
                                        describeError: { $0.localizedDescription }))
        await sending?.value
        XCTAssertEqual(delivered, [b])
    }

    func testInterruptionStopsBatchAndRequiresExplicitSamePeerReconnect() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one, two, three])
        XCTAssertTrue(batch.select(a, samePeer: samePeer))
        var targets: [Peer] = []
        var attemptIDs: [String] = []
        await batch.startSending(to: a, using: { url, selected, attempt in
            targets.append(selected)
            attemptIDs.append(attempt.transferID)
            if url == self.one {
                XCTAssertFalse(batch.select(self.b, samePeer: self.samePeer))
                batch.add([self.four]) // An already-open picker returns during this batch.
            } else {
                throw CancellationError()
            }
        }, describeError: { $0.localizedDescription })?.value
        XCTAssertEqual(targets, [a, a])
        XCTAssertEqual(batch.confirmedCount, 1)
        XCTAssertEqual(batch.files, [two, three, four])
        XCTAssertFalse(batch.select(b, samePeer: samePeer))
        let renewedA = Peer(identity: "A", session: 3)
        XCTAssertTrue(batch.select(renewedA, samePeer: samePeer))
        var remaining: [URL] = []
        await batch.startSending(to: renewedA, using: { url, selected, attempt in
            XCTAssertEqual(selected, renewedA)
            if remaining.isEmpty {
                XCTAssertEqual(attempt.transferID, attemptIDs.last)
            } else {
                XCTAssertFalse(attemptIDs.contains(attempt.transferID))
            }
            remaining.append(url)
        }, describeError: { $0.localizedDescription })?.value
        XCTAssertEqual(remaining, [two, three, four])
        XCTAssertEqual(batch.confirmedCount, 4)
        XCTAssertTrue(batch.files.isEmpty)
    }

    func testLostReceiptNeverBecomesSuccessOrAutomaticRetry() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one, two])
        XCTAssertTrue(batch.select(a, samePeer: samePeer))
        await batch.startSending(to: a, using: { url, _, _ in
            XCTAssertEqual(url, self.one)
            throw FileTransferError.deliveryConfirmationUnknown
        }, describeError: { $0.localizedDescription })?.value
        XCTAssertTrue(batch.awaitingReceiptCheck)
        XCTAssertEqual(batch.confirmedCount, 0)
        XCTAssertEqual(batch.files, [one, two])
        XCTAssertFalse(batch.select(b, samePeer: samePeer))
        await batch.startSending(to: a, using: { _, _, _ in XCTFail("A missing receipt cannot authorize replay") },
                         describeError: { $0.localizedDescription })?.value
        batch.authorizeRetryOfUnconfirmedFile()
        var sent: [URL] = []
        await batch.startSending(to: a, using: { url, _, _ in sent.append(url) }, describeError: { $0.localizedDescription })?.value
        XCTAssertEqual(sent, [one, two])
        XCTAssertEqual(batch.confirmedCount, 2)
    }

    func testUnusableCompletionProofPreservesFailureAndRequiresReceiptCheck() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one, two])
        XCTAssertTrue(batch.select(a, samePeer: samePeer))
        await batch.startSending(to: a, using: { _, _, attempt in
            attempt.recordUnverifiedCommitResponse(FileTransferError.integrityCheckFailed)
            throw FileTransferError.integrityCheckFailed
        }, describeError: { $0.localizedDescription })?.value
        XCTAssertTrue(batch.awaitingReceiptCheck)
        if case .interrupted(_, let reason, true) = batch.state {
            XCTAssertEqual(reason, FileTransferError.integrityCheckFailed.localizedDescription)
        } else { XCTFail("An invalid completion proof must remain unresolved.") }
        XCTAssertNil(batch.startSending(to: a, using: { _, _, _ in XCTFail("No replay") },
                                       describeError: { $0.localizedDescription }))
        let refused = FileTransferManager.OutboundFileAttempt()
        refused.recordUnverifiedCommitResponse(FileTransferError.receiptWaitFailed(stage: .receiverRejected, details: nil))
        refused.recordUnverifiedCommitResponse(WebRTCFileTransferWaitError.remoteRejected("declined"))
        XCTAssertFalse(refused.requiresReceiptCheck)
    }

    func testExplicitRemovalOfUnconfirmedItemDoesNotCountAsReceipt() async {
        let batch = FileTransferBatch<Peer>()
        batch.add([one, two])
        XCTAssertTrue(batch.select(a, samePeer: samePeer))
        await batch.startSending(to: a, using: { _, _, _ in throw FileTransferError.deliveryConfirmationUnknown },
                         describeError: { $0.localizedDescription })?.value
        batch.remove(one)
        XCTAssertFalse(batch.awaitingReceiptCheck)
        XCTAssertEqual(batch.confirmedCount, 0)
        XCTAssertEqual(batch.files, [two])
        XCTAssertFalse(batch.select(b, samePeer: samePeer))
    }
}
