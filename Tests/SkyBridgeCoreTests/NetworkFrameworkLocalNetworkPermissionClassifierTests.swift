import Network
import XCTest
@testable import SkyBridgeCore
import dnssd

final class NetworkFrameworkLocalNetworkPermissionClassifierTests: XCTestCase {
    func testFileCallbackReportsPolicyDenialWithoutMisclassifyingAnOrdinaryDisconnectedSocket() {
        let denied = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        guard case .localNetworkPermissionDenied? = NetworkClassicFileTransferByteChannel
            .socketFailure(denied, path: nil) as? FileTransferNetworkError else {
            return XCTFail("A terminal callback carrying an explicit denial must report that cause")
        }
        let disconnected = NWError.posix(.ENOTCONN)
        XCTAssertEqual(NetworkClassicFileTransferByteChannel.socketFailure(disconnected, path: nil) as? NWError, disconnected)
    }

    func testFileByteDeadlineReportsKnownNativeFailureAfterTheSocketWasReady() {
        let denied = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        for state in [NWConnection.State.failed(denied), .waiting(denied)] {
            guard case .localNetworkPermissionDenied? = NetworkClassicFileTransferByteChannel
                .failureAtDeadline(state: state, path: nil) as? FileTransferNetworkError else {
                return XCTFail("A known local network denial must survive the byte-operation deadline")
            }
        }
        let aborted = NWError.posix(.ECONNABORTED)
        XCTAssertEqual(NetworkClassicFileTransferByteChannel.failureAtDeadline(state: .failed(aborted), path: nil) as? NWError, aborted)
        guard case .timeout? = NetworkClassicFileTransferByteChannel.failureAtDeadline(state: .ready, path: nil) as? FileTransferError else {
            return XCTFail("An open socket with no terminal reason still expires at its existing deadline")
        }
    }

    func testLocalNetworkUnsatisfiedReasonIsClassifiedAsPermissionDenied() {
        XCTAssertTrue(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                unsatisfiedReason: .localNetworkDenied
            )
        )
        XCTAssertFalse(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                unsatisfiedReason: .wifiDenied
            )
        )
        XCTAssertFalse(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                unsatisfiedReason: nil
            )
        )
    }

    func testNetworkFrameworkTextFallbackRecognizesOnlyLocalNetworkDenial() {
        XCTAssertTrue(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                errorDescriptions: ["Local network prohibited by privacy settings"]
            )
        )
        XCTAssertTrue(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                errorDescriptions: ["unsatisfiedReason=LocalNetworkDenied"]
            )
        )
        XCTAssertFalse(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                errorDescriptions: ["The Internet connection appears to be offline"]
            )
        )
    }

    func testDNSServicePolicyDenialIsClassifiedWithoutLocalizedText() {
        XCTAssertTrue(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                error: .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)),
                path: nil
            )
        )
        XCTAssertFalse(
            NetworkFrameworkLocalNetworkPermissionClassifier.isDenied(
                error: .dns(DNSServiceErrorType(kDNSServiceErr_Timeout)),
                path: nil
            )
        )
    }
}
