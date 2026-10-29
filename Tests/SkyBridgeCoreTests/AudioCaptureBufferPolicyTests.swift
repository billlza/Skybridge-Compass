#if os(macOS)
import XCTest
import SkyBridgeProtocolCore
@testable import SkyBridgeCore

final class AudioCaptureBufferPolicyTests: XCTestCase {
    private func format(_ rate: UInt32 = 48_000, channels: UInt16 = 2) throws -> AudioStreamingPCMFormat {
        try .init(sampleRate: rate, channels: channels, encoding: .float32,
                  declaredValidBits: 32, waveChannelMask: nil)
    }

    func testSystemWindowIncludesOneSecondOfFeedbackBeyondStartup() throws {
        let policy = try AudioCaptureBufferPolicy(mode: .system, format: format(),
            receiveCapacityBytes: 1_048_576, minimumPrefillFrames: 512)
        XCTAssertEqual(policy.prefillFrames, 48_000)
        XCTAssertEqual(policy.windowBytes, 768_000)
        XCTAssertEqual(UInt64(policy.windowBytes) / 8 - policy.prefillFrames, 48_000)
        let mono = try AudioCaptureBufferPolicy(mode: .system, format: format(96_000, channels: 1),
            receiveCapacityBytes: 1_048_576, minimumPrefillFrames: 512)
        XCTAssertEqual(mono.prefillFrames, 96_000)
        XCTAssertEqual(mono.windowBytes, 768_000)
    }

    func testInsufficientNativeOrProtocolCapacityCannotSilentlyShortenThePolicy() throws {
        for capacity in [96, 767_999] {
            XCTAssertThrowsError(try AudioCaptureBufferPolicy(mode: .system, format: format(),
                receiveCapacityBytes: capacity, minimumPrefillFrames: 512)) {
                XCTAssertEqual($0 as? CoreAudioExactPcmOutputError, .invalidCapacity)
            }
        }
        XCTAssertThrowsError(try AudioCaptureBufferPolicy(mode: .system, format: format(96_000),
            receiveCapacityBytes: 2_000_000, minimumPrefillFrames: 512)) {
            XCTAssertEqual($0 as? CoreAudioExactPcmOutputError, .invalidCapacity)
        }
        let maximumRate = try format(UInt32.max / 8)
        XCTAssertThrowsError(try AudioCaptureBufferPolicy(mode: .system, format: maximumRate,
            receiveCapacityBytes: Int.max, minimumPrefillFrames: UInt32.max))
    }

    func testNativePrefillMinimumAndInvalidCapacityStillApply() throws {
        let policy = try AudioCaptureBufferPolicy(mode: .system, format: format(),
            receiveCapacityBytes: 1_048_576, minimumPrefillFrames: 60_000)
        XCTAssertEqual(policy.prefillFrames, 60_000)
        XCTAssertEqual(policy.windowBytes, 864_000)
        for mode in AudioStreamingPCMPlaybackMode.allCases {
            for capacity in [0, -1] {
                XCTAssertThrowsError(try AudioCaptureBufferPolicy(mode: mode, format: format(),
                    receiveCapacityBytes: capacity, minimumPrefillFrames: 512))
            }
            XCTAssertThrowsError(try AudioCaptureBufferPolicy(mode: mode, format: format(),
                receiveCapacityBytes: 1_048_576, minimumPrefillFrames: 0))
        }
    }

    func testStrictWindowAndPrefillAreUnchanged() throws {
        let policy = try AudioCaptureBufferPolicy(mode: .strict, format: format(),
            receiveCapacityBytes: 1_048_576, minimumPrefillFrames: 512)
        XCTAssertEqual(policy.prefillFrames, 4_800)
        XCTAssertEqual(policy.windowBytes, 73_512)
        let small = try AudioCaptureBufferPolicy(mode: .strict, format: format(),
            receiveCapacityBytes: 8_001, minimumPrefillFrames: 512)
        XCTAssertEqual(small.prefillFrames, 1_000)
        XCTAssertEqual(small.windowBytes, 8_000)
    }
}
#endif
