import AVFoundation

@MainActor
protocol StreamingGainOutput: AnyObject {
    var appliedAmplitude: Float? { get }
    var nativeVolume: Float? { get }
    func setVolume(_ volume: Float)
    func set(_ amplitude: Float)
    func stop()
}

#if compiler(>=6.4)
/// AVPlayer keeps the picture and the master clock. Preroll decoded audio alongside
/// native playback before silencing just the native player's audio.
@available(iOS 27, tvOS 27, macOS 27, visionOS 27, *)
@MainActor
final class StreamingVideoGain: StreamingGainOutput {
    private let item: AVPlayerItem
    private weak var player: AVPlayer?
    private let format: AVAudioFormat
    private let output: AVPlayerItemSampleBufferOutput
    private let renderer = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private let gain = VideoVolumeGain()
    private var amplitude: Float
    private var enqueuedAmplitude: Float?
    private var task: Task<Void, Never>?
    private var jumpObserver: NSObjectProtocol?
    private var firstPTS: Double?
    private var queuedUntil: Double?
    private var lastRate: Float?
    private var firstBuffer = true
    private var lastData = ContinuousClock.now
    private var waitingForClockSince: ContinuousClock.Instant?
    private let changed: @MainActor () -> Void
    private let failed: @MainActor (String) -> Void

    private(set) var nativeVolume: Float?
    var appliedAmplitude: Float? { nativeVolume == nil ? nil : enqueuedAmplitude }

    init?(player: AVPlayer, item: AVPlayerItem, sampleRate: Double, layout: AudioChannelLayoutTag,
          amplitude: Float, changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) {
        guard let channels = AVAudioChannelLayout(layoutTag: layout) else { return nil }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   interleaved: true, channelLayout: channels)
        self.format = format
        self.player = player
        self.item = item
        self.changed = changed
        self.failed = failed
        self.amplitude = amplitude
        gain.set(amplitude)
        let config = AVPlayerItemSampleBufferOutputAudioConfiguration()
        config.requestedAudioFormat = format.formatDescription
        output = AVPlayerItemSampleBufferOutput(configuration: config)
        renderer.isMuted = true
        renderer.allowedAudioSpatializationFormats = .multichannel
        AudioRatePolicy.apply(to: renderer)
        sync.delaysRateChangeUntilHasSufficientMediaData = false
        sync.addRenderer(renderer)
        item.add(output)
        jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification,
                                                             object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetQueue() }
        }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.feed() else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    func set(_ amplitude: Float) {
        self.amplitude = amplitude
    }

    func setVolume(_ volume: Float) {
        if nativeVolume != nil { nativeVolume = volume; renderer.volume = volume }
        else { player?.volume = volume }
    }

    private func restoreNative() {
        renderer.isMuted = true
        if let nativeVolume {
            player?.volume = nativeVolume
            self.nativeVolume = nil
        }
    }

    func stop() {
        guard task != nil else { return }
        task?.cancel()
        task = nil
        if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver); self.jumpObserver = nil }
        restoreNative()
        sync.rate = 0
        renderer.flush()
        if item.outputs.contains(output) { item.remove(output) }
    }

    isolated deinit { stop() }

    private var queueGeneration = 0

    private func resetQueue() {
        let wasActive = nativeVolume != nil
        restoreNative()
        renderer.flush()
        queueGeneration += 1
        firstPTS = nil
        queuedUntil = nil
        lastRate = nil
        enqueuedAmplitude = nil
        if wasActive { changed() }
    }

    private func feed() async -> Duration? {
        guard let player, player.currentItem === item, item.audioMix == nil, !player.isExternalPlaybackActive,
              item.status != .failed, renderer.status != .failed, item.outputs.contains(output) else {
            failed("Playback route or renderer changed")
            return nil
        }
        guard let base = item.timebase else { return waitForClock() }
        let time = CMTimebaseGetTime(base)
        let now = time.seconds
        let rate = Float(CMTimebaseGetEffectiveRate(base))
        guard now.isFinite, now >= 0 else { return waitForClock() }
        guard rate.isFinite, rate >= 0 else {
            failed("Unsupported playback clock")
            return nil
        }
        if waitingForClockSince != nil {
            waitingForClockSince = nil
            lastData = .now
        }
        let drift = abs(sync.currentTime().seconds - now)
        if rate != lastRate || drift > 0.040 {
            sync.setRate(rate, time: time)
            lastRate = rate
        }
        let muted = nativeVolume == nil || player.isMuted
        if renderer.isMuted != muted { renderer.isMuted = muted }

        // A seek may move outside the queued range before the output delivers its
        // restart marker. Never leave pre-seek audio running across that jump.
        if let end = queuedUntil, now < end - 1 || now > end + 0.4 {
            resetQueue()
        }
        if let first = firstPTS, let end = queuedUntil, appliedAmplitude == nil,
           renderer.status == .rendering, first <= now + 0.020, end > now {
            nativeVolume = player.volume
            renderer.volume = player.volume
            player.volume = 0
            renderer.isMuted = player.isMuted
            changed()
        }
        if (queuedUntil ?? -.infinity) < now + 0.28, renderer.isReadyForMoreMediaData,
           let result = output.nextAvailableSampleBuffer() {
            if result.sequenceWasRestarted && !firstBuffer {
                resetQueue()
                lastData = .now
            }
            firstBuffer = false
            if result.sampleBuffer.sampleCount == 0 { return .milliseconds(5) }
            let sample = result.sampleBuffer
            let start = sample.withUnsafeSampleBuffer { $0.outputPresentationTimeStamp.seconds }
            guard start.isFinite else { failed("Invalid audio timestamp"); return nil }
            let end = start + Double(sample.sampleCount) / format.sampleRate
            // Drop expired or overlapping frames without replaying earlier audio.
            let floor = max(now, queuedUntil ?? -.infinity)
            guard end > floor else { return .milliseconds(1) }
            let skip = min(sample.sampleCount, Int(max(0, (floor - start) * format.sampleRate).rounded()))
            guard skip < sample.sampleCount else { return .milliseconds(1) }
            let level = amplitude
            let epoch = queueGeneration
            gain.set(level)
            guard let processed = await Self.copyBoosted(sample, format: format.formatDescription, gain: gain, skip: skip) else {
                if !Task.isCancelled { failed("Decoded PCM does not match the requested speaker format") }
                return nil
            }
            guard !Task.isCancelled else { return nil }
            guard epoch == queueGeneration else { return .zero }
            processed.withUnsafeSampleBuffer { renderer.enqueue($0) }
            let old = appliedAmplitude
            enqueuedAmplitude = level
            if old != appliedAmplitude { changed() }
            if firstPTS == nil { firstPTS = start + Double(skip) / format.sampleRate }
            queuedUntil = end
            lastData = .now
            return .zero
        }
        if rate == 0 { lastData = .now }
        if ContinuousClock.now - lastData > .seconds(3) {
            failed("No playable decoded audio")
            return nil
        }
        return .milliseconds(rate == 0 ? 80 : 15)
    }

    // A ready live item can still have an unanchored timebase during preroll.
    // Keep native audio in charge until its item clock is usable.
    private func waitForClock() -> Duration? {
        if let since = waitingForClockSince {
            if ContinuousClock.now - since >= .seconds(3) {
                failed("No playable item clock")
                return nil
            }
        } else {
            waitingForClockSince = .now
            resetQueue()
        }
        return .milliseconds(20)
    }

    /// Never mutate the decoder's shared storage. Preserve any supplied speaker
    /// layout; when AVFoundation supplies only the requested ASBD, use the
    /// corresponding standard AudioUnit mono/stereo/5.1/7.1 layout.
    @concurrent
    static func copyBoosted(_ input: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
                            format: CMAudioFormatDescription, gain: VideoVolumeGain, skip: Int) async
        -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>? {
        input.withUnsafeSampleBuffer { sample in
            guard let desc = sample.formatDescription,
                  let actual = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                  let expected = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  actual.mFormatID == expected.mFormatID, actual.mFormatFlags == expected.mFormatFlags,
                  actual.mSampleRate == expected.mSampleRate, actual.mChannelsPerFrame == expected.mChannelsPerFrame,
                  actual.mBytesPerFrame == expected.mBytesPerFrame, actual.mBitsPerChannel == 32,
                  let data = sample.dataBuffer, skip >= 0, skip < sample.numSamples,
                  sample.numSamples <= Int(expected.mSampleRate),
                  data.dataLength == sample.numSamples * Int(expected.mBytesPerFrame) else { return nil }
            let frames = sample.numSamples - skip, channels = Int(expected.mChannelsPerFrame)
            let outputFormat = CMAudioFormatDescriptionGetChannelLayout(desc, sizeOut: nil) == nil ? format : desc
            let seconds = sample.outputPresentationTimeStamp.seconds + Double(skip) / expected.mSampleRate
            var samples = [Float](repeating: 0, count: frames * channels)
            return samples.withUnsafeMutableBufferPointer { values in
                guard let first = values.baseAddress,
                      CMBlockBufferCopyDataBytes(data, atOffset: skip * Int(expected.mBytesPerFrame),
                                                 dataLength: values.count * 4, destination: first) == noErr else { return nil }
                gain.process(first, frames: frames, channels: channels, rate: expected.mSampleRate)
                return .init(audioDataBuffer: CMReadOnlyDataBlockBuffer(Data(buffer: values)),
                             formatDescription: outputFormat, sampleCount: frames,
                             presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: Int32(expected.mSampleRate)))
            }
        }
    }
}
#endif
