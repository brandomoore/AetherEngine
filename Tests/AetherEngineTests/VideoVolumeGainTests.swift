import Testing
@testable import AetherEngine

struct VideoVolumeGainTests {
    @Test func bitstreamOutputRefusesPCMProcessing() {
        let output = AudioOutput(retainsAudioForLiveSync: true, supportsVideoGain: true)
        defer { output.stop() }
        output.volume = 0
        output.keepsBurstsAcrossPause = true
        #expect(!output.setVideoGain(2))
        #expect(output.appliedVideoGain == 1)
        #expect(!output.setPresentationOffsetLive(seconds: 0.1))
        output.keepsBurstsAcrossPause = false
        #expect(output.setVideoGain(2))
    }

    @Test func linkedGainKeepsChannelRatiosAndLimitsPeaksWithoutDelayingSamples() {
        let stage = VideoVolumeGain()
        let bed: [Float] = [0.1, -0.05, 0, 0.02, 0.03, -0.01, 0.04, -0.02]
        func process(_ frame: [Float], gain: Float) -> [Float] {
            var samples = Array(repeating: frame, count: 512).flatMap { $0 }
            stage.set(gain)
            samples.withUnsafeMutableBufferPointer {
                stage.process($0.baseAddress!, frames: 512, channels: frame.count, rate: 48_000)
            }
            return samples
        }
        let raised = process(bed, gain: 4)
        #expect(raised[0] > bed[0] && raised[0] < bed[0] * 1.02)
        #expect(Array(raised.suffix(8)) == bed.map { $0 * 4 })
        var hot = bed
        hot[7] = -0.9
        let limited = process(hot, gain: 4)
        #expect(limited.map(abs).max()! < 0.892)
        for c in hot.indices {
            #expect(abs(limited[c] / limited[7] - hot[c] / hot[7]) < 1e-5)
        }
        #expect(Array(process(hot, gain: 1).suffix(8)) == hot)
    }

    @Test func signed24HeightBedRetainsEverySpeakerAndOffIsByteExact() {
        let frame = (0..<12).map { ($0.isMultiple(of: 2) ? 1 : -1) * ($0 + 1) * 321 }
        func pack(_ frame: [Int]) -> [UInt8] {
            frame.flatMap { n in (0..<3).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) } }
        }
        let source = pack(frame), stage = VideoVolumeGain()
        var bytes = Array(repeating: source, count: 512).flatMap { $0 }
        stage.processPacked24(&bytes, frames: 512, channels: 12, rate: 48_000)
        #expect(bytes == Array(repeating: source, count: 512).flatMap { $0 })
        stage.set(2)
        stage.processPacked24(&bytes, frames: 512, channels: 12, rate: 48_000)
        #expect(Array(bytes.suffix(source.count)) == pack(frame.map { $0 * 2 }))
    }
}
