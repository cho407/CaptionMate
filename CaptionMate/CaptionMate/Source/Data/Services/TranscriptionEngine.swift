// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CaptionMateKit
import CoreML
import Foundation

enum AudioChunking: String, CaseIterable {
    case none, vad
}

struct RecognitionRequest: Sendable {
    let path: String
    let start: Float
    let duration: TimeInterval
    let language: String?
    let translate: Bool
    let alignWords: Bool
    let temperature: Float
    let fallbackCount: Int
    let sampleLength: Int
    let promptPrefill: Bool
    let includeSpecialTokens: Bool
    let workers: Int
    let chunking: AudioChunking
}

struct RecognitionPreview: Sendable {
    let text: String
    let window: Int
    let fallbacks: Int
}

typealias PreviewHandler = @Sendable (RecognitionPreview) -> Void

/// A loaded session. Only finalized app values and provisional text cross the SDK boundary.
protocol TranscriptionEngine {
    var isMultilingual: Bool { get }
    var supportsTranslation: Bool { get }
    var tokenLimit: Int? { get }
    func transcribe(_ request: RecognitionRequest, progress: Progress,
                    preview: @escaping PreviewHandler) async throws -> Transcript
    func unload() async
}

struct ModelLoadRequest {
    let model: String
    let directory: URL
    let encoder: MLComputeUnits
    let decoder: MLComputeUnits
    let clearCache: @Sendable () -> Void
}

typealias EngineLoader = @MainActor (ModelLoadRequest, @MainActor (ModelLoadState) -> Void) async throws -> any TranscriptionEngine

struct EngineLoadFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }

    static func prewarm(_ error: Error) -> Self {
        Self("Model optimization failed: \(error.localizedDescription)")
    }
}

/// Composition point for the bundled recognizers. Model files never cross between engines.
enum SpeechModels {
    static let recommended = WhisperEngine.recommended
    static let languages = WhisperEngine.languages
    static let defaultTokenLimit = WhisperEngine.defaultTokenLimit
    static let formatNames = WhisperEngine.formatNames
    static let remoteModels = WhisperEngine.remoteModels

    @MainActor
    static func load(_ request: ModelLoadRequest, state: @MainActor (ModelLoadState) -> Void) async throws -> any TranscriptionEngine {
        if request.model == NanoModelStore.id {
            return try await NanoTranscriptionService.load(from: request.directory)
        }
        return try await WhisperEngine.load(request, state: state)
    }

    static func download(
        variant: String, from repo: String, localModelPath: String,
        progressCallback: @escaping @Sendable (Progress) -> Void
    ) async throws -> URL {
        if variant == NanoModelStore.id {
            let folder = try ModelCatalogService.modelFolderURL(for: variant, in: localModelPath)
            return try await NanoModelStore.download(to: folder, report: progressCallback)
        }
        return try await WhisperEngine.download(variant, from: repo, progress: progressCallback)
    }
}
