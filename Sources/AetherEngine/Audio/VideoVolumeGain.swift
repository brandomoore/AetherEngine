import Foundation
import AVFoundation
import os

/// A live fader for video PCM. Unlike music normalization this must not introduce
/// lookahead latency when enabled, or keep limiting the original signal at unity.
final class VideoVolumeGain: @unchecked Sendable {
    private let target = OSAllocatedUnfairLock(initialState: Float(1))
    private var previous: Float
    private var envelope: Float = 1

    init(previous: Float = 1) { self.previous = previous }

    /// Software output retains source PCM for queue replacements. Never modify a shared block,
    /// including one that a trimmed replay buffer still references.
    func copyForOutput(_ input: CMSampleBuffer, amplitude: Float) -> CMSampleBuffer? {
        if amplitude == 1, previous == 1 { return input }
        guard let format = CMSampleBufferGetFormatDescription(input),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
              let data = input.dataBuffer else { return nil }
        let float = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.mBitsPerChannel == 32
        let packed = asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 && asbd.mBitsPerChannel == 24
        let channels = Int(asbd.mChannelsPerFrame), frames = CMSampleBufferGetNumSamples(input)
        let length = CMBlockBufferGetDataLength(data)
        guard float || packed, channels > 0, frames > 0,
              asbd.mSampleRate.isFinite, (1...768_000).contains(asbd.mSampleRate),
              Int(asbd.mBytesPerFrame) == channels * (float ? 4 : 3),
              length.isMultiple(of: Int(asbd.mBytesPerFrame)),
              length / Int(asbd.mBytesPerFrame) == frames else { return nil }
        var storage: CMBlockBuffer?
        guard CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault, sourceBuffer: data,
              blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
              dataLength: length, flags: kCMBlockBufferAlwaysCopyDataFlag, blockBufferOut: &storage) == noErr,
              let storage else { return nil }
        var address: UnsafeMutablePointer<Int8>?
        var result: CMSampleBuffer?
        guard CMBlockBufferGetDataPointer(storage, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                          dataPointerOut: &address) == noErr, let address,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
                  dataBuffer: storage, formatDescription: format, sampleCount: frames,
                  presentationTimeStamp: input.presentationTimeStamp, packetDescriptions: nil,
                  sampleBufferOut: &result) == noErr, let result else { return nil }
        if let attachments = CMCopyDictionaryOfAttachments(allocator: kCFAllocatorDefault, target: input,
                                                           attachmentMode: kCMAttachmentMode_ShouldPropagate) {
            CMSetAttachments(result, attachments: attachments, attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        if float {
            process(UnsafeMutableRawPointer(address).assumingMemoryBound(to: Float.self),
                    frames: frames, channels: channels, rate: asbd.mSampleRate)
        } else {
            processPacked24(UnsafeMutableRawPointer(address).assumingMemoryBound(to: UInt8.self),
                            frames: frames, channels: channels, rate: asbd.mSampleRate)
        }
        return result
    }

    func set(_ amplitude: Float) {
        target.withLock { $0 = amplitude }
    }

    // The producer serializes rendering. Only the target crosses threads.
    private func render(frames: Int, channels: Int, rate: Double,
                        read: (Int, Int) -> Float, write: (Int, Int, Float) -> Void) {
        let next = target.withLockIfAvailable { $0 } ?? previous
        guard frames > 0, channels > 0, rate > 0, next != 1 || previous != 1 else { return }
        let ramp = min(frames, max(1, Int(rate * 0.005)))
        let step = (next - previous) / Float(ramp)
        let release = Float(1 - exp(-1 / (rate * 0.05)))
        for frame in 0..<frames {
            if next == 1, frame >= ramp { break }
            let requested = frame < ramp ? previous + step * Float(frame + 1) : next
            var peak: Float = 0
            for channel in 0..<channels { peak = max(peak, abs(read(frame, channel))) }
            // One envelope for the entire frame, including LFE and height channels.
            let ceiling: Float = 0.89125094  // -1 dBFS
            let allowed = peak > 0 ? min(1, ceiling / (peak * requested)) : 1
            envelope = min(allowed, envelope + (allowed - envelope) * release)
            let gain = requested * envelope
            for channel in 0..<channels { write(frame, channel, read(frame, channel) * gain) }
        }
        previous = next
        if next == 1 { envelope = 1 }
    }

    func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int, rate: Double) {
        render(frames: frames, channels: channels, rate: rate,
               read: { samples[$0 * channels + $1] }, write: { samples[$0 * channels + $1] = $2 })
    }

    func process(_ planes: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frames: Int, rate: Double) {
        render(frames: frames, channels: planes.count, rate: rate,
               read: { planes[$1][$0] }, write: { planes[$1][$0] = $2 })
    }

    /// The system JOC decoder already rendered all objects into this signed 24-bit bed.
    func processPacked24(_ bytes: UnsafeMutablePointer<UInt8>, frames: Int, channels: Int, rate: Double) {
        render(frames: frames, channels: channels, rate: rate, read: { f, c in
            let p = bytes + (f * channels + c) * 3
            let value = Int32(p[0]) | Int32(p[1]) << 8 | Int32(Int8(bitPattern: p[2])) << 16
            return Float(value) / 8_388_608
        }, write: { f, c, sample in
            let p = bytes + (f * channels + c) * 3
            let value = Int32(max(-8_388_608, min(8_388_607, (sample * 8_388_608).rounded())))
            p[0] = UInt8(truncatingIfNeeded: value)
            p[1] = UInt8(truncatingIfNeeded: value >> 8)
            p[2] = UInt8(truncatingIfNeeded: value >> 16)
        })
    }
}
