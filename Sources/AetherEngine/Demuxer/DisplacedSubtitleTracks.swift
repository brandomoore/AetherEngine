import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Text subtitle tracks an MP4 stores far from the picture they belong to.
///
/// libavformat hands MP4 samples out in time order. One line whose bytes sit gigabytes from the video
/// playing at that moment therefore pulls the whole read there and back, and over a network each of
/// those trips is a new connection in front of the next video sample. The index already says where
/// every line is, so such a track can leave the main read and be collected with a few small requests.
enum DisplacedSubtitleTracks {

    struct Sample: Equatable, Sendable {
        let streamIndex: Int32
        let position: Int64
        let size: Int
        let ptsSeconds: Double
        let durationSeconds: Double
    }

    /// One request's worth of neighbouring samples.
    struct Run: Equatable, Sendable {
        var start: Int64
        var end: Int64
        var samples: [Sample]
        var length: Int { Int(end - start) }
    }

    struct Plan: Equatable, Sendable {
        var streams: Set<Int32> = []
        var runs: [Run] = []
        static let none = Plan()
    }

    /// Past this distance the reader cannot answer from what it already holds and has to reposition.
    static let minimumDistanceBytes: Int64 = 32 * 1024 * 1024
    /// Two lines closer than this cost less as one request than as two.
    static let mergeGapBytes: Int64 = 64 * 1024
    static let maxRuns = 64
    static let maxBytes = 4 * 1024 * 1024

    /// A track leaves the main read only when all of it can be collected inside the bounds. Tracks
    /// needing the fewest requests go first, so one scattered track cannot keep a cheap one in.
    static func plan(tracks: [Int32: [Sample]]) -> Plan {
        let ordered = tracks.map { (stream: $0.key, samples: $0.value, runs: runs(for: $0.value).count) }
            .sorted { ($0.runs, $0.stream) < ($1.runs, $1.stream) }
        var plan = Plan.none
        var samples: [Sample] = []
        for track in ordered {
            let merged = runs(for: samples + track.samples)
            guard merged.count <= maxRuns, merged.reduce(0, { $0 + $1.length }) <= maxBytes else { continue }
            samples += track.samples
            plan.streams.insert(track.stream)
            plan.runs = merged
        }
        // The lines wanted first are fetched first.
        plan.runs.sort { ($0.samples.map(\.ptsSeconds).min() ?? 0) < ($1.samples.map(\.ptsSeconds).min() ?? 0) }
        return plan
    }

    static func runs(for samples: [Sample]) -> [Run] {
        var result: [Run] = []
        for sample in samples.sorted(by: { $0.position < $1.position }) {
            let end = sample.position + Int64(sample.size)
            if let last = result.last, sample.position - last.end <= mergeGapBytes {
                result[result.count - 1].end = max(last.end, end)
                result[result.count - 1].samples.append(sample)
            } else {
                result.append(Run(start: sample.position, end: end, samples: [sample]))
            }
        }
        return result
    }

    /// The samples of `run` cut out of the bytes that answered it, nil when the body does not cover it.
    static func packets(of run: Run, body: Data, bodyStart: Int64) -> [(sample: Sample, payload: Data)]? {
        guard bodyStart <= run.start, bodyStart + Int64(body.count) >= run.end else { return nil }
        return run.samples.map { sample in
            let from = body.startIndex + Int(sample.position - bodyStart)
            return (sample, Data(body[from..<(from + sample.size)]))
        }
    }
}

extension DisplacedSubtitleTracks {
    /// The non-empty lines of `stream` when any of its samples sits `minimumDistance` or more bytes
    /// from the video sample at the same time, nil otherwise. The caller holds the format context.
    static func displacedSamples(
        of stream: UnsafeMutablePointer<AVStream>, index: Int32,
        video: UnsafeMutablePointer<AVStream>, minimumDistance: Int64
    ) -> [Sample]? {
        let timeBase = stream.pointee.time_base
        let videoTimeBase = video.pointee.time_base
        let count = avformat_index_get_entries_count(stream)
        guard count > 0, timeBase.num > 0, timeBase.den > 0,
              videoTimeBase.num > 0, videoTimeBase.den > 0 else { return nil }
        var isDisplaced = false
        for i in 0..<count {
            guard let entry = avformat_index_get_entry(stream, i)?.pointee,
                  Demuxer.isPlausibleIndexTimestamp(entry.timestamp, timeBase: timeBase),
                  entry.pos >= 0, entry.size > 0 else { return nil }
            guard !isDisplaced else { continue }
            let time = av_rescale_q(entry.timestamp, timeBase, videoTimeBase)
            let match = max(0, av_index_search_timestamp(video, time, AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY))
            guard let picture = avformat_index_get_entry(video, match)?.pointee, picture.pos >= 0 else { return nil }
            isDisplaced = abs(picture.pos - entry.pos) >= minimumDistance
        }
        guard isDisplaced else { return nil }
        let seconds = Double(timeBase.num) / Double(timeBase.den)
        return (0..<count).compactMap { i in
            // A sample is a two-byte text length and then the text: two bytes only end the line before.
            guard let entry = avformat_index_get_entry(stream, i)?.pointee, entry.size > 2 else { return nil }
            // libavformat's own packet duration: up to the next sample, or the end of the track.
            let end = (i + 1 < count ? avformat_index_get_entry(stream, i + 1)?.pointee.timestamp : nil)
                ?? stream.pointee.duration
            return Sample(streamIndex: index, position: entry.pos, size: Int(entry.size),
                          ptsSeconds: Double(entry.timestamp) * seconds,
                          durationSeconds: max(0, Double(end) - Double(entry.timestamp)) * seconds)
        }
    }
}
