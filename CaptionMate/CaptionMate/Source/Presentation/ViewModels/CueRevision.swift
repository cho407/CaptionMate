// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CaptionMateKit
import Foundation

/// A proposal belongs to one open document and one exact source cue, never just a row number.
struct CueRevision: Identifiable {
    enum Outcome: Equatable {
        case listening, noSpeech, unchanged, failed
        case proposed(CaptionSegment)
    }

    let id = UUID()
    let documentID: UUID
    let source: URL
    let index: Int
    let original: CaptionSegment
    var outcome = Outcome.listening

    @MainActor func isCurrent(in model: ContentViewModel) -> Bool {
        model.transcriptionResult?.documentID == documentID && model.audioState.importedAudioURL == source &&
            model.transcriptionState.confirmedSegments.indices.contains(index) &&
            model.transcriptionState.confirmedSegments[index] == original
    }

    /// Each decoder sees only the selected PCM. Long, manually merged cues must not turn
    /// a one-line correction into an allocation proportional to the entire recording.
    func recognize(decode: ([Float]) async throws -> Transcript) async throws -> Outcome {
        var position = original.start
        var text = ""
        var words: [CaptionWord] = []
        while position < original.end {
            try Task.checkCancellation()
            let limit = min(position + 30, original.end)
            guard limit > position else { throw MediaImportError.unreadableFile }
            let samples = try await AudioWindowReader.samples(at: source.path, start: position, end: limit)
            try Task.checkCancellation()
            if samples.isEmpty { break }
            let transcript = try await decode(samples)
            try Task.checkCancellation()
            for cue in transcript.segments {
                let phrase = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !phrase.isEmpty else { continue }
                if !text.isEmpty { text += " " }
                text += phrase
                if let alignment = cue.words {
                    for var word in alignment {
                        word.start += position
                        word.end += position
                        words.append(word)
                    }
                }
            }
            position = limit
        }
        guard !text.isEmpty else { return .noSpeech }
        guard text != original.text.trimmingCharacters(in: .whitespacesAndNewlines) else { return .unchanged }
        // Do not reuse token scores or partial word timings from the old transcription.
        var cue = CaptionSegment(id: original.id, seek: original.seek, start: original.start, end: original.end, text: text)
        if SpeakerAssignmentMapper.hasAlignedWords(in: cue, words: words) { cue.words = words }
        return .proposed(cue)
    }
}
