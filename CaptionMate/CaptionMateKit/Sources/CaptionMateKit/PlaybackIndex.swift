// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

/// Maintains source indices even for overlapping speakers and out-of-order subtitle imports.
public struct PlaybackIndex {
    private struct Span {
        let index: Int
        let start: Float
        let end: Float
        var furthestEnd: Float
    }
    private let spans: [Span]

    public init<Cue: SpeechInterval>(_ cues: [Cue]) {
        var entries: [Span] = []
        entries.reserveCapacity(cues.count)
        var ordered = true
        for (index, cue) in cues.enumerated() where cue.start.isFinite && cue.end.isFinite && cue.end > cue.start {
            if let last = entries.last, last.start > cue.start { ordered = false }
            entries.append(Span(index: index, start: cue.start, end: cue.end, furthestEnd: cue.end))
        }
        if !ordered { entries.sort { $0.start < $1.start } }
        for index in entries.indices.dropFirst() {
            entries[index].furthestEnd = max(entries[index - 1].furthestEnd, entries[index].end)
        }
        spans = entries
    }

    public func index(at seconds: Double) -> Int? {
        let time = Float(seconds)
        var low = 0
        var high = spans.count
        while low < high {
            let mid = low + (high - low) / 2
            if spans[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        while low > 0 && spans[low - 1].furthestEnd > time {
            low -= 1
            if spans[low].end > time { return spans[low].index }
        }
        return nil
    }
}
