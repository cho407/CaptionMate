// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import Accelerate
import CoreML
import Foundation

struct NanoDecoder {
    private struct Metadata: Decodable {
        let layers, hidden, vocab, maxLen, encoderFrames, melFrames: Int
        let eosTokenId, decoderStartTokenId: Int
        let maskValue: Float
    }

    private struct Vocabulary: Decodable {
        struct Special: Decodable { let allSpecial: Set<Int> }
        let vocab: [String]
        let specialIds: Special
        let languageTokens: [String: Int]
    }

    private let crossKV: MLModel
    private let step: MLModel
    private let metadata: Metadata
    private let vocabulary: Vocabulary
    private let prefix: [Int]
    private let embedding: Data

    init(_ assets: NanoAssets) throws {
        let meta: Metadata = try assets.decode("decoder_meta.json")
        let tokens: Vocabulary = try assets.decode("assets/decoder_tokenizer.json")
        let data = try assets.read("embed_tokens.f16.bin")
        guard meta.layers == 4, meta.hidden == 1024, meta.vocab == 16384, meta.maxLen == 448,
              meta.encoderFrames == 375, meta.melFrames == 3000, tokens.vocab.count == meta.vocab,
              tokens.vocab.indices.contains(meta.decoderStartTokenId),
              tokens.vocab.indices.contains(meta.eosTokenId), data.count == meta.vocab * meta.hidden * 2 else {
            throw NanoError.incompatible("decoder metadata or embeddings")
        }
        metadata = meta
        vocabulary = tokens
        embedding = data
        let fixed = ["<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|verbatim|>"]
        prefix = try [meta.decoderStartTokenId] + fixed.map { piece in
            guard let id = tokens.vocab.firstIndex(of: piece) else { throw NanoError.incompatible(piece) }
            return id
        }
        crossKV = try assets.load("CohereCrossKV", units: .cpuAndNeuralEngine)
        // The stateful decoder fails with Core ML -14 on some ANE runtimes.
        let model = try assets.load("CohereDecoderStepCS", units: .cpuOnly)
        let states = model.modelDescription.stateDescriptionsByName
        for layer in 0..<meta.layers {
            for name in ["cross_k_\(layer)", "cross_v_\(layer)"] {
                guard states[name]?.stateConstraint?.bufferShape == [1, 8, 375, 128] else {
                    throw NanoError.incompatible(name)
                }
            }
        }
        step = model
    }

    func prompt(language: String?) throws -> [Int] {
        let code = language ?? "unklang"
        guard let id = vocabulary.languageTokens[code], vocabulary.vocab.indices.contains(id), language != "unklang" else {
            throw NanoError.unsupportedLanguage(code)
        }
        return prefix + [id]
    }

    private func makeState(_ encoded: MLMultiArray) throws -> MLState {
        let projected = try crossKV.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "encoder_out": try encoded.nanoFloat32(),
        ]))
        try Task.checkCancellation()
        let state = step.makeState()
        for key in ["cross_k", "cross_v"] {
            let source = try projected.nanoOutput(key, shape: [4, 1, 8, 375, 128])
            guard source.dataType == .float16 else { throw NanoError.incompatible(key) }
            let shape = Array(source.shape.dropFirst())
            let strides = Array(source.strides.dropFirst())
            let layerBytes = source.strides[0].intValue * 2
            // A non-owning view lets Core ML copy directly to potentially strided MLState storage.
            try source.withUnsafeBytes { bytes in
                for layer in 0..<metadata.layers {
                    let pointer = UnsafeMutableRawPointer(mutating: bytes.baseAddress! + layer * layerBytes)
                    let view = try MLMultiArray(dataPointer: pointer, shape: shape, dataType: .float16,
                                                strides: strides, deallocator: nil)
                    state.withMultiArray(for: "\(key)_\(layer)") { view.transfer(to: $0) }
                }
            }
        }
        return state
    }

    func decode(_ encoded: MLMultiArray, frames: Int, prompt: [Int]) throws -> [NanoPiece] {
        let state = try makeState(encoded)
        let embeds = try MLMultiArray(shape: [1, 1, 1024], dataType: .float32)
        let positions = try MLMultiArray(shape: [1, 448], dataType: .float32)
        let selfMask = try MLMultiArray(shape: [1, 448], dataType: .float32)
        let crossMask = try MLMultiArray(shape: [1, 375], dataType: .float32)
        let scratch = try MLMultiArray(shape: [1, 1, 16384], dataType: .float32)
        positions.withUnsafeMutableBytes { bytes, _ in bytes.bindMemory(to: Float.self).initialize(repeating: 0) }
        selfMask.withUnsafeMutableBytes { bytes, _ in bytes.bindMemory(to: Float.self).initialize(repeating: metadata.maskValue) }
        crossMask.withUnsafeMutableBytes { bytes, _ in
            let values = bytes.bindMemory(to: Float.self)
            for i in values.indices { values[i] = i * 8 < frames ? 0 : metadata.maskValue }
        }
        let inputs = try MLDictionaryFeatureProvider(dictionary: [
            "inputs_embeds": embeds, "pos_onehot": positions, "self_mask": selfMask, "cross_mask": crossMask,
        ])

        var pieces: [NanoPiece] = []
        var token = prompt[0]
        for position in 0..<metadata.maxLen {
            try Task.checkCancellation()
            if position < prompt.count { token = prompt[position] }
            try embedding.withUnsafeBytes { input in
                try embeds.withUnsafeMutableBytes { output, _ in
                    try nanoUnpack(input.baseAddress! + token * metadata.hidden * 2,
                                   into: output.baseAddress!, count: metadata.hidden)
                }
            }
            positions.withUnsafeMutableBytes { bytes, _ in
                let values = bytes.bindMemory(to: Float.self)
                if position > 0 { values[position - 1] = 0 }
                values[position] = 1
            }
            selfMask.withUnsafeMutableBytes { bytes, _ in bytes.bindMemory(to: Float.self)[position] = 0 }
            let next: (id: Int, probability: Float)? = try autoreleasepool {
                let output = try step.prediction(from: inputs, using: state)
                try Task.checkCancellation()
                guard position >= prompt.count - 1 else { return nil }
                let logits = try output.nanoOutput("logits", shape: scratch.shape)
                logits.transfer(to: scratch)
                return try Self.argmax(scratch)
            }
            guard let next else { continue }
            token = next.id
            if token == metadata.eosTokenId || vocabulary.vocab[token] == "<|nospeech|>" { return pieces }
            if !vocabulary.specialIds.allSpecial.contains(token) {
                pieces.append(NanoPiece(text: vocabulary.vocab[token], probability: next.probability))
            }
        }
        // Do not return a truncated transcript as a successfully completed window.
        throw NanoError.contextLimit
    }

    private static func argmax(_ scratch: MLMultiArray) throws -> (Int, Float) {
        try scratch.withUnsafeMutableBytes { bytes, _ in
            var values = bytes.bindMemory(to: Float.self)
            let (index, maximum) = vDSP.indexOfMaximum(values)
            vDSP.add(-maximum, values, result: &values)
            var count = Int32(values.count)
            vvexpf(values.baseAddress!, values.baseAddress!, &count)
            let sum = vDSP.sum(values)
            guard sum.isFinite, sum >= 1 else { throw NanoError.invalidScores }
            return (Int(index), 1 / sum)
        }
    }
}

/// Convert IEEE half storage on both Apple silicon and Intel, where Swift.Float16 is unavailable.
func nanoUnpack(_ input: UnsafeRawPointer, into output: UnsafeMutableRawPointer, count: Int) throws {
    var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input), height: 1,
                               width: vImagePixelCount(count), rowBytes: count * 2)
    var destination = vImage_Buffer(data: output, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
    guard vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
        throw NanoError.incompatible("FP16 tensor")
    }
}
