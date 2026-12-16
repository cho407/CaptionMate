// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import CoreML
import Foundation

public struct NanoWord: Sendable {
    public let start: Float
    public let end: Float
    public let text: String
    /// Mean greedy softmax probability of the contributing decoder tokens.
    public let probability: Float
}

public struct NanoCue: Sendable {
    public let start: Float
    public let end: Float
    public let text: String
    public let words: [NanoWord]
    /// A requested ISO language code, or "und": automatic mode emits no language label.
    public let language: String
}

/// One independent 16 kHz mono window. The caller owns window selection and time offsets.
public actor NanoEngine {
    private let features: NanoFeatures
    private let encoder: MLModel
    private let boundaryHead: MLModel
    private let decoder: NanoDecoder
    private let tokenizer: NanoCTCTokenizer
    private let aligner: NanoAligner

    /// Loads the pinned, precompiled Symphonics conversion. Call off the main thread.
    public init(directory: URL) throws {
        try Task.checkCancellation()
        guard directory.isFileURL else { throw NanoError.incompatible("model directory") }
        let assets = NanoAssets(directory: directory)
        features = try NanoFeatures(assets)
        aligner = try NanoAligner(assets)
        tokenizer = try NanoCTCTokenizer(assets)
        encoder = try assets.load("CohereEncoder", units: .cpuAndNeuralEngine)
        boundaryHead = try assets.load("CohereBoundaryHead", units: .cpuOnly)
        decoder = try NanoDecoder(assets)
        try Task.checkCancellation()
    }

    public func transcribe(samples: [Float], language: String?) throws -> [NanoCue] {
        let frames = try NanoFeatures.validFrames(samples)
        guard frames > 0 else { return [] }
        let prompt = try decoder.prompt(language: language)
        let output = try autoreleasepool {
            let mel = try features.extract(samples, frames: frames)
            let mask = try MLMultiArray(shape: [1, 3000], dataType: .float32)
            mask.withUnsafeMutableBytes { bytes, _ in
                let values = bytes.bindMemory(to: Float.self)
                for i in values.indices { values[i] = i < frames ? 1 : 0 }
            }
            try Task.checkCancellation()
            let encoded = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "input_features": mel, "attention_mask": mask,
            ]))
            try Task.checkCancellation()
            let hidden = try encoded.nanoOutput("encoder_out", shape: [1, 375, 1024])
            let tokens = try decoder.decode(hidden, frames: frames, prompt: prompt)
            let words = NanoPiece.words(tokens, language: language)
            guard !words.isEmpty else { return [NanoCue]() }
            let labels = try words.map { word in
                try Task.checkCancellation()
                return tokenizer.labels(for: word.text)
            }
            let boundary = try boundaryHead.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "boundary_hidden": try encoded.nanoOutput("boundary_hidden", shape: [1, 375, 768]).nanoFloat32(),
                "input_features": mel, "attention_mask": mask,
            ]))
            try Task.checkCancellation()
            let times = try aligner.align(labels, frames: frames,
                                          logits: encoded.nanoOutput("ts_logits", shape: [1, 375, 14965]),
                                          boundaries: boundary.nanoOutput("boundary_logits", shape: [1, 3000, 2]))
            return NanoCue.assemble(words, times: times, duration: Float(samples.count) / 16_000,
                                    language: language ?? "und")
        }
        try Task.checkCancellation()
        return output
    }
}

enum NanoError: LocalizedError {
    case incompatible(String)
    case unsupportedLanguage(String)
    case invalidAudio
    case contextLimit
    case invalidScores

    var errorDescription: String? {
        switch self {
        case let .incompatible(name): return "Incompatible Cohere Nano model: \(name)."
        case let .unsupportedLanguage(code): return "Cohere Nano does not support language \(code)."
        case .invalidAudio: return "Cohere Nano expects up to 30 seconds of finite 16 kHz mono audio."
        case .contextLimit: return "Cohere Nano reached its decoder limit before finishing this audio window."
        case .invalidScores: return "Cohere Nano produced invalid prediction scores."
        }
    }
}

struct NanoAssets {
    let directory: URL

    func read(_ path: String) throws -> Data {
        try Task.checkCancellation()
        return try Data(contentsOf: directory.appendingPathComponent(path), options: .mappedIfSafe)
    }

    func decode<T: Decodable>(_ path: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: read(path))
    }

    func load(_ name: String, units: MLComputeUnits) throws -> MLModel {
        try Task.checkCancellation()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try MLModel(contentsOf: directory.appendingPathComponent("\(name).mlmodelc"), configuration: configuration)
    }
}

extension MLFeatureProvider {
    func nanoOutput(_ name: String, shape: [NSNumber]) throws -> MLMultiArray {
        guard let tensor = featureValue(for: name)?.multiArrayValue, tensor.shape == shape else {
            throw NanoError.incompatible(name)
        }
        return tensor
    }
}

extension MLMultiArray {
    /// The encoder emits FP16, but the boundary and cross-attention graphs consume FP32.
    func nanoFloat32() throws -> MLMultiArray {
        if dataType == .float32 { return self }
        let output = try MLMultiArray(shape: shape, dataType: .float32)
        transfer(to: output)
        return output
    }
}
