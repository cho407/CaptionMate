// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CoreML
import Foundation

/// A single-input acoustic graph. Bind ports once, including renamed ports from compatible conversions.
/// Each prediction owns its input provider; concurrent audio windows never share scratch buffers.
public struct AcousticModel {
    public enum Stage { case spectrogram, encoder }
    public enum Failure: LocalizedError {
        case incompatibleTensor(String)
        public var errorDescription: String? {
            switch self {
            case let .incompatibleTensor(name): return "Incompatible Core ML tensor: \(name)"
            }
        }
    }

    public let model: MLModel
    public let inputShape: [Int]
    public let outputShape: [Int]
    private let inputNames: Set<String>
    private let outputName: String

    public static func load(_ stage: Stage, from url: URL, computeUnits: MLComputeUnits) async throws -> Self {
        try Task.checkCancellation()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        let model = try await MLModel.load(contentsOf: url, configuration: configuration)
        try Task.checkCancellation()
        return try Self(model: model, stage: stage)
    }

    public init(model: MLModel, stage: Stage) throws {
        let description = model.modelDescription
        let mel = stage == .spectrogram
        let input = try Self.port(description.inputDescriptionsByName,
                                  name: mel ? "audio" : "melspectrogram_features", rank: mel ? 1 : 4)
        let output = try Self.port(description.outputDescriptionsByName,
                                   name: mel ? "melspectrogram_features" : "encoder_output_embeds", rank: 4)
        self.model = model
        inputNames = [input.name]
        outputName = output.name
        inputShape = input.shape
        outputShape = output.shape
    }

    private static func port(_ ports: [String: MLFeatureDescription], name: String, rank: Int) throws
        -> (name: String, shape: [Int]) {
        guard let port = ports[name] ?? (ports.count == 1 ? ports.values.first : nil),
              let array = port.multiArrayConstraint, array.shape.count == rank,
              array.dataType == .float16 || array.dataType == .float32 else {
            throw Failure.incompatibleTensor(name)
        }
        let shape = array.shape.map(\.intValue)
        guard shape.allSatisfy({ $0 > 0 }), rank == 1 || (shape[0] == 1 && shape[2] == 1) else {
            throw Failure.incompatibleTensor(name)
        }
        return (port.name, shape)
    }

    public func predict(_ tensor: MLMultiArray) async throws -> MLMultiArray {
        try Task.checkCancellation()
        let features = try await model.prediction(from: TensorInput(names: inputNames, tensor: tensor))
        try Task.checkCancellation()
        guard let value = features.featureValue(for: outputName)?.multiArrayValue else {
            throw Failure.incompatibleTensor(outputName)
        }
        return value
    }
}

private final class TensorInput: MLFeatureProvider {
    let featureNames: Set<String>
    let value: MLFeatureValue

    init(names: Set<String>, tensor: MLMultiArray) {
        featureNames = names
        value = MLFeatureValue(multiArray: tensor)
    }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        featureNames.contains(featureName) ? value : nil
    }
}
