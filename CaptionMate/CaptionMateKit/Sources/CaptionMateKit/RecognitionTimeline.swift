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
            guard var words = cues[index].words, words.contains(where: {
                $0.start >= duration || $0.end > duration
            }) else { continue }
            words.removeAll { $0.start >= duration }
            for position in words.indices where words[position].end > duration {
                words[position].end = duration
            }
            cues[index].words = words.isEmpty ? nil : words
        }
    }
}
