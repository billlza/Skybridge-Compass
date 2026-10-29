#if os(macOS)
import SkyBridgeProtocolCore

/// Captured PCM uses playback-based credit, so its window must also hold data
/// awaiting the return trip. This policy does not resample, conceal gaps or retry
/// underruns. Both byte capacity and the native callback minimum remain binding.
struct AudioCaptureBufferPolicy: Equatable {
    let windowBytes: UInt32
    let prefillFrames: UInt64

    init(mode: AudioStreamingPCMPlaybackMode, format: AudioStreamingPCMFormat,
         receiveCapacityBytes: Int, minimumPrefillFrames: UInt32) throws {
        let frameBytes = UInt64(format.bytesPerFrame)
        guard receiveCapacityBytes > 0, minimumPrefillFrames > 0 else {
            throw AudioCaptureReceiveError.invalidWindow
        }
        switch mode {
        case .strict:
            let limit = min(receiveCapacityBytes, 6 * AudioStreamingWire.maximumPCMDataBytes)
            let window = UInt64(limit) / frameBytes * frameBytes
            guard window > 0, window / frameBytes >= UInt64(minimumPrefillFrames) else {
                throw AudioCaptureReceiveError.invalidWindow
            }
            windowBytes = UInt32(window)
            prefillFrames = min(window / frameBytes,
                max(UInt64(minimumPrefillFrames), UInt64(format.sampleRate) / 10))
        case .system:
            // One second of actual source frames precedes playback. Another
            // second remains available while consumed-frame credit is in flight.
            // A large native callback still takes precedence over the time target.
            let prefill = max(UInt64(format.sampleRate), UInt64(minimumPrefillFrames))
            let requiredBytes = (prefill + UInt64(format.sampleRate)) * frameBytes
            guard requiredBytes <= UInt64(receiveCapacityBytes),
                  requiredBytes <= UInt64(AudioStreamingWire.maximumReceiveWindowBytes) else {
                throw CoreAudioExactPcmOutputError.invalidCapacity
            }
            windowBytes = UInt32(requiredBytes)
            prefillFrames = prefill
        }
    }
}
#endif
