// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Foundation

/// An editor snapshot. Copies retain their document identity; a reopened file never does.
public struct Transcript: Codable, Sendable {
    public let documentID = UUID()
    public var text: String
    public var segments: [CaptionSegment]
    public let language: String
    public let timings: TranscriptTimings
    public let seekTime: Float?

    public init(text: String, segments: [CaptionSegment], language: String,
                timings: TranscriptTimings = .init(), seekTime: Float? = nil) {
        self.text = text
        self.segments = segments
        self.language = language
        self.timings = timings
        self.seekTime = seekTime
    }

    private enum CodingKeys: CodingKey { case text, segments, language, timings, seekTime }

    public func encode(to encoder: Encoder) throws {
        var output = encoder.container(keyedBy: CodingKeys.self)
        try output.encode(text, forKey: .text)
        try output.encode(segments, forKey: .segments)
        try output.encode(language, forKey: .language)
        try output.encode(timings, forKey: .timings)
        // Legacy readers require an explicit null for a missing seek offset.
        try output.encode(seekTime, forKey: .seekTime)
    }
}

public struct CaptionWord: Hashable, Codable, Sendable, SpeechInterval {
    public var word: String
    public var tokens: [Int]
    public var start: Float
    public var end: Float
    public var probability: Float
    public var duration: Float { end - start }

    public init(word: String, tokens: [Int] = [], start: Float, end: Float, probability: Float) {
        self.word = word
        self.tokens = tokens
        self.start = start
        self.end = end
        self.probability = probability
    }
}

public struct CaptionSegment: Hashable, Codable, Sendable, RecognizedCue {
    public var id: Int
    public var seek: Int
    public var start: Float
    public var end: Float
    public var text: String
    public var duration: Float { end - start }
    public var words: [CaptionWord]?

    // Preserve decoder metadata for JSON interchange without retaining the decoder.
    public var tokens: [Int]
    public var tokenLogProbs: [[Int: Float]]
    public var temperature: Float
    public var avgLogprob: Float
    public var compressionRatio: Float
    public var noSpeechProb: Float

    public init(id: Int = 0, seek: Int = 0, start: Float = 0, end: Float = 0, text: String = "",
                tokens: [Int] = [], tokenLogProbs: [[Int: Float]] = [[:]], temperature: Float = 1,
                avgLogprob: Float = 0, compressionRatio: Float = 1, noSpeechProb: Float = 0,
                words: [CaptionWord]? = nil) {
        self.id = id
        self.seek = seek
        self.start = start
        self.end = end
        self.text = text
        self.tokens = tokens
        self.tokenLogProbs = tokenLogProbs
        self.temperature = temperature
        self.avgLogprob = avgLogprob
        self.compressionRatio = compressionRatio
        self.noSpeechProb = noSpeechProb
        self.words = words
    }
}

/// Names and units form part of the existing JSON export format.
public struct TranscriptTimings: Codable, Sendable {
    public var pipelineStart: Double = .greatestFiniteMagnitude
    public var firstTokenTime: Double = .greatestFiniteMagnitude
    public var inputAudioSeconds: Double = 0.001
    public var modelLoading: Double = 0
    public var prewarmLoadTime: Double = 0
    public var encoderLoadTime: Double = 0
    public var decoderLoadTime: Double = 0
    public var encoderSpecializationTime: Double = 0
    public var decoderSpecializationTime: Double = 0
    public var tokenizerLoadTime: Double = 0
    public var audioLoading: Double = 0
    public var audioProcessing: Double = 0
    public var logmels: Double = 0
    public var encoding: Double = 0
    public var decodingInit: Double = 0
    public var decodingLoop: Double = 0
    public var decodingPredictions: Double = 0
    public var decodingFiltering: Double = 0
    public var decodingSampling: Double = 0
    public var decodingFallback: Double = 0
    public var decodingWindowing: Double = 0
    public var decodingKvCaching: Double = 0
    public var decodingWordTimestamps: Double = 0
    public var decodingNonPrediction: Double = 0
    public var totalAudioProcessingRuns: Double = 0
    public var totalLogmelRuns: Double = 0
    public var totalEncodingRuns: Double = 0
    public var totalDecodingLoops: Double = 0
    public var totalKVUpdateRuns: Double = 0
    public var totalTimestampAlignmentRuns: Double = 0
    public var totalDecodingFallbacks: Double = 0
    public var totalDecodingWindows: Double = 0
    public var fullPipeline: Double = 0

    public init() {}

    public var tokensPerSecond: Double { fullPipeline > 0 ? totalDecodingLoops / fullPipeline : 0 }
    public var speedFactor: Double { fullPipeline > 0 ? inputAudioSeconds / fullPipeline : 0 }
    public var realTimeFactor: Double { inputAudioSeconds > 0 ? fullPipeline / inputAudioSeconds : 0 }
}
