// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CaptionMateKit
import CoreML
import Foundation
import os
import WhisperKit

/// WhisperKit still owns tokenization, decoding and VAD. Only the graph lifecycle crosses this bridge.
private class WhisperGraph: WhisperMLModel {
    let stage: AcousticModel.Stage
    private let storage = OSAllocatedUnfairLock<AcousticModel?>(uncheckedState: nil)
    var graph: AcousticModel? { storage.withLockUnchecked { $0 } }

    init(_ stage: AcousticModel.Stage) { self.stage = stage }

    var model: MLModel? {
        get { graph?.model }
        set {
            // The SDK protocol exposes a setter as well as its throwing loader.
            let replacement = newValue.flatMap { try? AcousticModel(model: $0, stage: stage) }
            storage.withLockUnchecked { $0 = replacement }
        }
    }

    func loadModel(at url: URL, computeUnits: MLComputeUnits, prewarmMode: Bool) async throws {
        let loaded = try await AcousticModel.load(stage, from: url, computeUnits: computeUnits)
        storage.withLockUnchecked { $0 = prewarmMode ? nil : loaded }
    }

    func predict(_ input: Any) async throws -> MLMultiArray {
        guard let graph else { throw WhisperError.modelsUnavailable() }
        guard let tensor = input as? MLMultiArray else {
            throw WhisperError.audioProcessingFailed("Expected a Core ML audio tensor.")
        }
        return try await graph.predict(tensor)
    }
}

private final class Spectrogram: WhisperGraph, FeatureExtracting {
    var windowSamples: Int? { graph?.inputShape[0] }
    var melCount: Int? { graph?.outputShape[1] }

    func logMelSpectrogram(fromAudio audio: any AudioProcessorOutputType) async throws -> (any FeatureExtractorOutputType)? {
        try await predict(audio)
    }
}

private final class Encoder: WhisperGraph, AudioEncoding {
    var embedSize: Int? { graph?.outputShape[1] }

    func encodeFeatures(_ features: any FeatureExtractorOutputType) async throws -> (any AudioEncoderOutputType)? {
        try await predict(features)
    }
}

extension WhisperTranscriptionService {
    /// Validate the full graph before enabling Start. A mixed set of otherwise valid
    /// checkpoints can have incompatible mel channels or decoder context dimensions.
    static func load(_ engine: WhisperKit) async throws {
        try await engine.loadModels()
        guard let mel = (engine.featureExtractor as? Spectrogram)?.graph,
              let encoder = (engine.audioEncoder as? Encoder)?.graph,
              mel.outputShape == encoder.inputShape,
              encoder.outputShape[1] == engine.textDecoder.embedSize,
              encoder.outputShape[3] == engine.textDecoder.windowSize else {
            await engine.unloadModels()
            throw AcousticModel.Failure.incompatibleTensor("MelSpectrogram → AudioEncoder → TextDecoder")
        }
    }

    static func configuration(compute: ModelComputeOptions) -> WhisperKitConfig {
        WhisperKitConfig(computeOptions: compute, featureExtractor: Spectrogram(.spectrogram),
                         audioEncoder: Encoder(.encoder), verbose: false, prewarm: false,
                         load: false, download: false)
    }
}
