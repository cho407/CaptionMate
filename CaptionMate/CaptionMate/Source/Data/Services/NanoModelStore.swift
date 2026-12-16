// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Foundation

enum NanoModelStore {
    static let id = "cohere_transcribe-2.0-nano"
    static let name = "Cohere Transcribe 2 Nano"
    static let languages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
    static let bytes = artifacts.reduce(Int64(0)) { $0 + $1.bytes }
    private static let repository = "https://huggingface.co/symphonics/cohere-transcribe-2.0-nano-CoreML"

    static func isInstalled(at folder: URL) -> Bool {
        artifacts.allSatisfy { file in
            guard let url = ModelCatalogService.modelFile(at: folder, path: file.path) else { return false }
            return file.isPresent(at: url)
        }
    }

    static func verify(at folder: URL) throws {
        for artifact in artifacts {
            try Task.checkCancellation()
            guard let url = ModelCatalogService.modelFile(at: folder, path: artifact.path) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try artifact.verify(url)
        }
    }

    static func download(to folder: URL, report: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let manager = FileManager.default
        try Task.checkCancellation()
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let progress = Progress(totalUnitCount: bytes)
        let observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
            report(progress)
        }
        defer { observation.invalidate() }
        let root = URL(string: "\(repository)/resolve/\(revision)/")!
        try await ModelInstallation.download(artifacts, from: root, to: folder, progress: progress)
        return folder
    }
}
