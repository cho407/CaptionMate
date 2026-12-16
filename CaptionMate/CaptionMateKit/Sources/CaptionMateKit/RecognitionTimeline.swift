// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

/// Adapt the engine's value types in place. No second copy of the transcript or token arrays.
public protocol SpeechInterval {
    var start: Float { get set }
    var end: Float { get set }
}

public protocol RecognizedCue: SpeechInterval {
    associatedtype Word: SpeechInterval
    var words: [Word]? { get set }
}

public enum RecognitionTimeline {
    /// Only machine results are bounded. Imported subtitles and manual edits have their own time base.
    /// Do not invent time for words entirely in padding. The full cue text remains authoritative.
    public static func trimPadding<Cue: RecognizedCue>(_ cues: inout [Cue], duration: Float) {
        guard duration.isFinite, duration > 0 else { return }
        if cues.contains(where: { $0.start >= duration }) {
            cues.removeAll { $0.start >= duration }
        }
        for index in cues.indices {
            if cues[index].end > duration { cues[index].end = duration }
            guard var words = cues[index].words else { continue }
            if words.contains(where: { $0.start >= duration }) { words.removeAll { $0.start >= duration } }
            // Decoder alignment may extend past the timestamp tokens. Clip to
            // the parent, never move a word into the next caption or give an
            // unsupported fragment an invented duration. Fall back to cue text.
            var previous = cues[index].start
            for position in words.indices {
                let word = words[position]
                let start = max(previous, word.start)
                let end = min(cues[index].end, word.end)
                guard word.start.isFinite, word.end.isFinite, end > start else {
                    words = []
                    break
                }
                if start != word.start { words[position].start = start }
                if end != word.end { words[position].end = end }
                previous = end
            }
            cues[index].words = words.isEmpty ? nil : words
        }
    }
}
