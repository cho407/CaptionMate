// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Foundation

/// A Core ML checkpoint alone is not a complete offline installation. Select the
/// OpenAI vocabulary from the logits width, not a (possibly quantized) model name.
struct WhisperVocabulary {
    private let model: String
    private let revision: String
    let files: [ModelInstallation.Artifact]

    // OpenAI's large-v3-turbo tokenizer has the same JSON as large-v3 but a
    // different serialization. Accept either verified copy when upgrading.
    private static let turbo = ModelInstallation.Artifact(
        path: "tokenizer.json", bytes: 2710337,
        sha256: "297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd"
    )

    static func matching(_ folder: URL) throws -> Self {
        struct Config: Decodable { let vocab_size: Int }
        let url = folder.appendingPathComponent("config.json")
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let count = attributes.fileSize, count <= 128 * 1024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
        switch config.vocab_size {
        case 51864:
            return Self(
                model: "tiny.en", revision: "87c7102498dcde7456f24cfd30239ca606ed9063",
                files: [
                    .init(path: "tokenizer.json", bytes: 2405679,
                          sha256: "5eb60cec1e77aeeb6869a2bb5a8e01a84c3fe5d072d75369343021fe6f5310d0"),
                    .init(path: "tokenizer_config.json", bytes: 805,
                          sha256: "14f84bdf4b9ecdbd4738ddc81c17a1baedfc02bb93c6e049c951e15a1b40b70d")
                ]
            )
        case 51865:
            return Self(
                model: "tiny", revision: "169d4a4341b33bc18d8881c4b69c2e104e1cc0af",
                files: [
                    .init(path: "tokenizer.json", bytes: 2480466,
                          sha256: "27fc476bfe7f17299480be2273fc0608e4d5a99aba2ab5dec5374b4482d1a566"),
                    .init(path: "tokenizer_config.json", bytes: 282683,
                          sha256: "2a4c4281cf9f51ac6ccc406fdc711a087afe6530f671fa7b80953edc498275ce")
                ]
            )
        case 51866:
            return Self(
                model: "large-v3", revision: "06f233fe06e710322aca913c1bc4249a0d71fce1",
                files: [
                    .init(path: "tokenizer.json", bytes: 2480617,
                          sha256: "6d8cbd7cd0d8d5815e478dac67b85a26bbe77c1f5e0c6d76d1ce2abc0e5f21ca"),
                    .init(path: "tokenizer_config.json", bytes: 282843,
                          sha256: "844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389")
                ]
            )
        default: throw CocoaError(.fileReadCorruptFile)
        }
    }

    /// Prefer the private copy; an upgrade can still use a complete vocabulary
    /// left by WhisperKit in its original Hub cache. Never download on load.
    func localDirectory(for folder: URL, documents: URL) throws -> URL {
        func verified(_ directory: URL) throws -> Bool {
            guard ModelCatalogService.isDirectory(directory) else { return false }
            for file in files {
                let url = directory.appendingPathComponent(file.path)
                if file.isPresent(at: url) {
                    try file.verify(url)
                } else if model == "large-v3", file.path == "tokenizer.json", Self.turbo.isPresent(at: url) {
                    try Self.turbo.verify(url)
                } else {
                    return false
                }
            }
            return true
        }
        if try verified(folder) { return folder }
        let names: [String]
        switch model {
        case "large-v3": names = [model, "large-v3-turbo"]
        case "tiny.en": names = [model, "base.en", "small.en", "medium.en"]
        default: names = [model, "base", "small", "medium", "large", "large-v2"]
        }
        for name in names {
            let relative = "models/openai/whisper-\(name)"
            for base in [documents.appendingPathComponent("huggingface"), folder] {
                guard let cache = ModelCatalogService.modelFile(at: base, path: relative) else { continue }
                if try verified(cache) { return cache }
            }
        }
        throw CocoaError(.fileReadNoSuchFile)
    }

    func stage(in folder: URL) async throws {
        let source = URL(string: "https://huggingface.co/openai/whisper-\(model)/resolve/\(revision)/")!
        let progress = Progress(totalUnitCount: files.reduce(Int64(0)) { $0 + $1.bytes })
        try await ModelInstallation.download(files, from: source, to: folder, progress: progress)
    }
}
