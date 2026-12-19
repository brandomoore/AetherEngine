import Foundation
import AVFoundation
import CoreAudio
import MediaToolbox
import os

/// Sodalite#242: runs `NormalizationGainProcessor` inside an `AVPlayerItem` through an
/// `MTAudioProcessingTap`, so `AudioAVPlayerHost` can lift a quiet track instead of stopping at
/// `AVPlayer.volume`'s 1.0.
///
/// Music and progressive video bind to a single track. OS 27 also lets the tap
/// request a preferred PCM format; older systems negotiate their own output.
///
/// The tap's C callbacks reach the processor through the tap storage. `Context` is retained by the
/// tap and released in its finalize callback, and the host keeps its own reference to read the
/// figures after the tap is gone.
final class NormalizationTap: @unchecked Sendable {

    /// What the tap found when AVPlayer prepared it.
    enum Preparation: Equatable, Sendable {
        /// Not prepared yet (AVPlayer prepares it once the item starts rendering).
        case pending
        /// Running on Float32 PCM.
        case running(sampleRate: Double, channels: Int)
        /// AVPlayer handed it a format the processor does not read; audio passes untouched.
        case unsupported(String)
    }

    final class Context: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())
        let videoGain: VideoVolumeGain?
        let onVideoFormatFailure: (@Sendable (String) -> Void)?
        let onVideoSamples: (@Sendable () -> Void)?

        struct State {
            var gainDB: Double
            var processor: NormalizationGainProcessor?
            var preparation: Preparation = .pending
            var interleaved = false
            var reportedVideoSamples = false
            /// Figures of processors an earlier preparation built (AVPlayer re-prepares on a route change).
            var carried = NormalizationGainProcessor.Statistics()
            init(gainDB: Double = 0) { self.gainDB = gainDB }
        }

        init(gainDB: Double, isVideo: Bool, onVideoFormatFailure: (@Sendable (String) -> Void)?,
             onVideoSamples: (@Sendable () -> Void)? = nil) {
            self.onVideoFormatFailure = onVideoFormatFailure
            self.onVideoSamples = onVideoSamples
            videoGain = isVideo ? VideoVolumeGain() : nil
            lock.withLock { $0.gainDB = gainDB }
        }

        var preparation: Preparation { lock.withLock { $0.preparation } }
        var statistics: NormalizationGainProcessor.Statistics? {
            lock.withLock { state in
                guard let current = state.processor?.statistics else {
                    return state.carried.frames > 0 ? state.carried : nil
                }
                return state.carried.merged(with: current)
            }
        }
        var gainDB: Double { lock.withLock { $0.gainDB } }

        func setGainDB(_ db: Double) {
            let processor = lock.withLock { state -> NormalizationGainProcessor? in
                state.gainDB = db
                return state.processor
            }
            processor?.setGainDB(db)
        }

        fileprivate func prepare(format: AudioStreamBasicDescription) {
            let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let channels = Int(format.mChannelsPerFrame)
            lock.withLock { state in
                guard format.mFormatID == kAudioFormatLinearPCM, isFloat, format.mBitsPerChannel == 32,
                      channels > 0, format.mSampleRate.isFinite, (1...768_000).contains(format.mSampleRate),
                      format.mBytesPerFrame == (nonInterleaved ? 4 : channels * 4),
                      format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else {
                    if let previous = state.processor?.statistics { state.carried = state.carried.merged(with: previous) }
                    state.processor = nil
                    let reason = "format=\(format.mFormatID) flags=\(format.mFormatFlags) bits=\(format.mBitsPerChannel) "
                        + "bytes/frame=\(format.mBytesPerFrame) channels=\(channels) rate=\(format.mSampleRate)"
                    state.preparation = .unsupported(reason)
                    onVideoFormatFailure?(reason)
                    return
                }
                if let previous = state.processor?.statistics { state.carried = state.carried.merged(with: previous) }
                state.processor = videoGain == nil
                    ? NormalizationGainProcessor(gainDB: state.gainDB, sampleRate: format.mSampleRate, channels: channels) : nil
                state.interleaved = !nonInterleaved
                state.preparation = .running(sampleRate: format.mSampleRate, channels: channels)
            }
        }

        fileprivate func unprepare() {
            // Keep the processor: its statistics are what the host reads after the track.
        }

        /// The render-thread view: the processor and layout, or nil while preparing.
        fileprivate func renderState() -> (NormalizationGainProcessor, Bool)? {
            lock.withLockIfAvailable { state in
                state.processor.map { ($0, state.interleaved) }
            } ?? nil
        }

        fileprivate func renderVideo(_ gain: VideoVolumeGain, _ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
            guard let format = lock.withLockIfAvailable({ state -> (Double, Int, Bool)? in
                guard case let .running(rate, width) = state.preparation else { return nil }
                return (rate, width, state.interleaved)
            }) ?? nil else { return }
            func reportSamples(_ count: Int) {
                guard count > 0, let onVideoSamples,
                      lock.withLockIfAvailable({ state in
                          if state.reportedVideoSamples { return false }
                          state.reportedVideoSamples = true
                          return true
                      }) == true else { return }
                onVideoSamples()
            }
            NormalizationTap.render(channels: format.1, interleaved: format.2, bufferList: buffers, frames: frames,
                                    packed: { gain.process($0, frames: $1, channels: format.1, rate: format.0); reportSamples($1) },
                                    planar: { gain.process($0, frames: $1, rate: format.0); reportSamples($1) })
        }
    }

    let context: Context
    let tap: MTAudioProcessingTap

    /// Builds the tap, or nil if MediaToolbox refuses one.
    init?(gainDB: Double, videoFormat: CMAudioFormatDescription? = nil,
          onVideoFormatFailure: (@Sendable (String) -> Void)? = nil,
          onVideoSamples: (@Sendable () -> Void)? = nil) {
        let context = Context(gainDB: gainDB, isVideo: videoFormat != nil,
                              onVideoFormatFailure: onVideoFormatFailure, onVideoSamples: onVideoSamples)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().prepare(format: format.pointee)
            },
            unprepare: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().unprepare()
            },
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(tap, frameCount, bufferList, flagsOut, nil,
                                                                frameCountOut)
                guard status == noErr else { return }
                let context = Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                if let gain = context.videoGain {
                    context.renderVideo(gain, bufferList, frames: Int(frameCountOut.pointee))
                    return
                }
                guard let (processor, interleaved) = context.renderState() else { return }
                NormalizationTap.render(channels: processor.channels, interleaved: interleaved,
                                        bufferList: bufferList, frames: Int(frameCountOut.pointee),
                                        packed: { processor.process(interleaved: $0, frames: $1) },
                                        planar: { processor.process(planes: $0, frames: $1) })
            })
        var tapOut: MTAudioProcessingTap?
        let status: OSStatus
        #if compiler(>=6.4)
        if #available(iOS 27, tvOS 27, macOS 27, visionOS 27, *), let videoFormat {
            status = MTAudioProcessingTapCreateWithPreferredFormat(kCFAllocatorDefault, &callbacks,
                kMTAudioProcessingTapCreationFlag_PreEffects, videoFormat, &tapOut)
        } else {
            status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PreEffects, &tapOut)
        }
        #else
        status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                            kMTAudioProcessingTapCreationFlag_PreEffects, &tapOut)
        #endif
        guard status == noErr, let tapOut else {
            // The tap never took the context, so the retain above is ours to give back.
            Unmanaged<Context>.passUnretained(context).release()
            return nil
        }
        self.context = context
        self.tap = tapOut
    }

    /// An audio mix that runs this tap on `track`.
    func audioMix(for track: AVAssetTrack?) -> AVAudioMix {
        let parameters = track.map { AVMutableAudioMixInputParameters(track: $0) } ?? AVMutableAudioMixInputParameters()
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    private static func render(channels: Int, interleaved: Bool,
                               bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int,
                               packed: (UnsafeMutablePointer<Float>, Int) -> Void,
                               planar: (UnsafeBufferPointer<UnsafeMutablePointer<Float>>, Int) -> Void) {
        guard frames > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        if interleaved {
            guard buffers.count == 1, let data = buffers[0].mData else { return }
            let available = Int(buffers[0].mDataByteSize) / (4 * channels)
            packed(data.assumingMemoryBound(to: Float.self), min(frames, available))
        } else {
            guard buffers.count == channels else { return }
            withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: buffers.count) { planes in
                var available = frames
                for (index, buffer) in buffers.enumerated() {
                    guard let data = buffer.mData else { return }
                    available = min(available, Int(buffer.mDataByteSize) / 4)
                    planes.initializeElement(at: index, to: data.assumingMemoryBound(to: Float.self))
                }
                planar(UnsafeBufferPointer(planes), available)
            }
        }
    }
}
