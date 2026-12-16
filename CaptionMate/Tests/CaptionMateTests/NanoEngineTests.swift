// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

@testable import CaptionMate
@testable import CaptionMateKit
import Foundation
import Testing

struct NanoEngineTests {
    @Test("Automatic Nano captions have a language only when supported text is unambiguous")
    func automaticLanguage() {
        #expect(NanoTranscriptionService.inferredLanguage(in: "오늘은 자막을 편집하면서 두 사람의 대화를 살펴보겠습니다.") == "ko")
        #expect(NanoTranscriptionService.inferredLanguage(in: "2026. 12. 16. – OK") == "und")
        #expect(NanoTranscriptionService.inferredLanguage(in: "Сегодня утром мы встретились в библиотеке и читали книги.") == "und")
    }

    @Test("Empty, constant and sub-frame windows cannot produce captions; oversize windows never truncate")
    func emptyAndInvalidAudio() throws {
        #expect(try NanoFeatures.validFrames([]) == 0)
        #expect(try NanoFeatures.validFrames([0.2, -0.1]) == 0)
        #expect(try NanoFeatures.validFrames([Float](repeating: 0, count: 16_000)) == 0)
        #expect(try NanoFeatures.validFrames([Float](repeating: -0.01, count: 16_000)) == 0)
        #expect(throws: NanoError.self) { try NanoFeatures.validFrames([.nan]) }
        var audio = [Float](repeating: 0, count: 480_000)
        audio[1234] = 0.02
        #expect(try NanoFeatures.validFrames(audio) == 3000)
        audio.append(0)
        #expect(throws: NanoError.self) { try NanoFeatures.validFrames(audio) }
    }

    @Test("A cancelled load does not read model assets or hide cancellation as an invalid model")
    func cancelledLoad() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try NanoEngine(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Byte fallback, quotation marks and repeated punctuation survive CJK alignment")
    func byteFallbackAndPunctuation() throws {
        let tokens = ["▁", "《", "<0xE9>", "<0x88>", "<0xB4>", "》", "！", "！", "次", "。"]
        let pieces = NanoPiece.words(tokens.enumerated().map { NanoPiece(text: $1, probability: Float($0) / 10) }, language: nil)
        let times = [NanoTiming(index: 1, frames: 9..<22), NanoTiming(index: 5, frames: 25..<42)]
        let cues = NanoCue.assemble(pieces, times: times, duration: 0.42, language: "und")
        #expect(cues.map(\.text) == ["《鈴》！！", "次。"])
        #expect(cues.flatMap(\.words).map(\.text).joined() == "《鈴》！！次。")
        let first = try #require(cues.first?.words.first)
        #expect(abs(first.probability - 0.3) < 0.0001)
        #expect(first.start == 0.09 && first.end == 0.22)
    }

    @Test("Alignment normalization never rewrites the displayed transcript or fabricates missing times")
    func fullTextWithoutAlignment() throws {
        let pieces = NanoPiece.words(["▁Ｆ", "ＢＩ", "▁", "▁안", "녕", "?"].map { NanoPiece(text: $0, probability: 0.8) }, language: "ko")
        let fallback = NanoCue.assemble(pieces, times: [], duration: 1.125, language: "ko")
        let cue = try #require(fallback.first)
        #expect(cue.text == "ＦＢＩ  안녕?")
        #expect(cue.start == 0 && cue.end == 1.125 && cue.words.isEmpty)
        let times = [NanoTiming(index: 0, frames: 2..<45), NanoTiming(index: 1, frames: 51..<113)]
        let aligned = NanoCue.assemble(pieces, times: times, duration: 1.125, language: "ko")
        #expect(aligned.flatMap(\.words).map(\.text) == ["ＦＢＩ", "  안녕?"])
        #expect(aligned.last?.end == 1.125)
    }

    @Test("CTC keeps identical neighboring labels distinct and follows the acoustic peaks")
    func repeatedCTCLabels() throws {
        let scores: [Float] = [8, 0, 0, 7, 0, 7, 8, 0, 0, 7, 8, 0]
        let ranges = try NanoAligner.viterbi(scores: scores, columns: 2, split: 1, targets: [1, 1])
        #expect(ranges == [8..<24, 32..<40])
        // Both expanded frames share a score row. The second row strongly favors the last label.
        let dense = try NanoAligner.viterbi(scores: [0, 7, 3, 0, 9, 0], columns: 3, split: 2, targets: [1, 2, 1])
        #expect(dense == [0..<4, 4..<8, 8..<16])
    }

    @Test("Boundary refinement respects ordering and returns no invented solution for short audio")
    func acousticBoundaries() {
        var scores = [Double](repeating: -20, count: 34)
        for frame in [1, 9] { scores[2 * frame] = 0 }
        for frame in [7, 15] { scores[2 * frame + 1] = 0 }
        let result = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 6)
        #expect(result == [1..<7, 9..<15])
        // When the peak is on the last frame, the final boundary may include that whole frame.
        scores.removeLast(2)
        let atEnd = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 6)
        #expect(atEnd == [1..<7, 9..<16])
        let impossible = NanoAligner.refine(anchors: [0..<8, 8..<16], scores: scores, window: 4, penalty: 0.05, minimum: 9)
        #expect(impossible == nil)
    }
}

private final class ModelTreeProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body: String
        switch url.lastPathComponent {
        case "openai_whisper-tiny":
            body = #"[{"type":"file","size":3},{"type":"directory","size":20},{"type":"file","size":4,"lfs":{"size":8}}]"#
        case "openai_whisper-small":
            body = #"[{"type":"file","size":50},{"type":"file","lfs":{"size":-1}}]"#
        case "openai_whisper-base":
            body = #"[{"type":"file","size":10},{"type":"file","size":9223372036854775807}]"#
        default:
            // No Content-Length; if the limit is checked only on headers this is valid JSON.
            let chunk = Data(repeating: UInt8(ascii: " "), count: 16_384)
            for _ in 0 ..< Int(ModelCatalogService.maxRemoteTreeResponseBytes) / chunk.count {
                client?.urlProtocol(self, didLoad: chunk)
            }
            body = #"[{"type":"file","size":1}]"#
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

struct ModelInstallationTests {
    private let variant = "openai_whisper-tiny"
    private let repo = ModelCatalogService.whisperRepository

    @Test("Unknown-length responses, invalid sizes and repository or glob injection cannot enter the catalog")
    func boundedCatalog() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelTreeProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        func size(_ name: String) async throws -> Int64 {
            try await ModelCatalogService.remoteFolderSize(repoName: repo, model: name, session: session)
        }
        #expect(try await size(variant) == 11)
        for name in ["openai_whisper-small", "openai_whisper-base"] {
            await #expect(throws: URLError(.cannotParseResponse)) { try await size(name) }
        }
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await size("openai_whisper-medium") }
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            try await ModelCatalogService.remoteConfiguration(session: session)
        }
        for name in ["openai_whisper-*", "openai_whisper-../other", "openai_whisper-%2F", NanoModelStore.id] {
            await #expect(throws: URLError(.badURL)) { try await size(name) }
        }
        await #expect(throws: URLError(.badURL)) {
            try await ModelCatalogService.remoteFolderSize(repoName: "other/models", model: variant, session: session)
        }
        #expect(ModelCatalogService.estimatedDownloadSize(for: "\(variant)_\(Int64.max)GB") ==
                ModelCatalogService.estimatedDownloadSize(for: variant))
    }

    @Test("Offline and cancelled size sweeps stop instead of requesting every variant")
    func stoppedSweep() async {
        actor Requests {
            var models: [String] = []
            func record(_ model: String) { models.append(model) }
        }
        let requests = Requests()
        let models = [variant, "openai_whisper-base", "openai_whisper-small"]
        await ModelCatalogService.fetchRemoteFolderSizes(repoName: repo, models: models, maxConcurrentRequests: 1) { _, name in
            await requests.record(name)
            throw URLError(.notConnectedToInternet)
        } onResult: { _, _ in }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await ModelCatalogService.fetchRemoteFolderSizes(repoName: repo, models: models) { _, name in
                await requests.record(name)
                return 1
            } onResult: { _, _ in
                Issue.record("A cancelled refresh published a size")
            }
        }
        await cancelled.value
        #expect(await requests.models == [variant])
    }

    @Test("A model root or bundle link cannot redirect a discovery, load or repair")
    func linkedModelFiles() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let real = root.appendingPathComponent("original")
        try writeSnapshot(at: real)
        let link = root.appendingPathComponent(variant)
        try manager.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: ModelCatalogServiceError.self) {
            try ModelCatalogService.modelFolderURL(for: variant, in: root.path)
        }
        #expect(throws: ModelCatalogServiceError.self) {
            try ModelCatalogService.modelFolderURL(for: variant, in: "")
        }
        #expect(ModelCatalogService.hasModelComponents(at: real))
        let weights = real.appendingPathComponent("AudioEncoder.mlmodelc/weights")
        let moved = root.appendingPathComponent("external")
        try manager.moveItem(at: weights, to: moved)
        try manager.createSymbolicLink(at: weights, withDestinationURL: moved)
        #expect(!ModelCatalogService.hasModelComponents(at: real))
        #expect(try Data(contentsOf: moved.appendingPathComponent("weight.bin")) == Data("abc".utf8))
    }

    @Test("A provider may not install or clean up a different variant returned outside its staging area")
    func unexpectedProviderResult() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let other = root.appendingPathComponent("openai_whisper-base")
        try writeSnapshot(at: other)
        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, _ in other }
        }
        #expect(ModelCatalogService.hasModelComponents(at: other))
        await #expect(throws: CocoaError.self) {
            try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, folder in
                try writeSnapshot(at: folder)
                try Data("{}".utf8).write(to: folder.appendingPathComponent("AudioEncoder.mlmodelc/tokenizer.json"))
                return folder
            }
        }
        #expect(!manager.fileExists(atPath: root.appendingPathComponent(variant).path))
        await #expect(throws: URLError(.badURL)) {
            try await ModelInstallation.install(variant: variant, from: "other/models", localModelPath: root.path) { _, _ in
                throw URLError(.notConnectedToInternet)
            }
        }
    }

    @Test("Corruption and cancellation preserve prior files; a verified retry installs atomically and works offline")
    func repairAndReuse() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let destination = root.appendingPathComponent(variant)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("personal-notes")
        let original = Data("keep this".utf8)
        try original.write(to: marker)

        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, folder in
                try writeSnapshot(at: folder)
                try Data("abd".utf8).write(to: folder.appendingPathComponent("AudioEncoder.mlmodelc/weights/weight.bin"))
                return folder
            }
        }
        #expect(try Data(contentsOf: marker) == original)
        #expect(try manager.contentsOfDirectory(atPath: root.path) == [variant])

        let task = Task {
            try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, folder in
                try writeSnapshot(at: folder)
                withUnsafeCurrentTask { $0?.cancel() }
                return folder
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: marker) == original)
        #expect(try manager.contentsOfDirectory(atPath: root.path) == [variant])

        let installed = try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, folder in
            try writeSnapshot(at: folder)
            for name in ["tokenizer.json", "tokenizer_config.json"] {
                try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
            }
            return folder
        }
        #expect(ModelCatalogService.hasModelComponents(at: installed))
        #expect(try Data(contentsOf: installed.appendingPathComponent("tokenizer.json")) == Data("{}".utf8))
        let recovered = try #require(try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".recovered-") })
        #expect(try Data(contentsOf: recovered.appendingPathComponent("personal-notes")) == original)
        let offline = try await ModelInstallation.install(variant: variant, from: repo, localModelPath: root.path) { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        #expect(offline == installed)
    }

    @Test("A new vocabulary must be staged with the matching decoder, never guessed from its name")
    func checkedVocabulary() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let folder = root.appendingPathComponent(variant)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = folder.appendingPathComponent("config.json")
        try Data(#"{"vocab_size":51866}"#.utf8).write(to: config)
        let vocabulary = try WhisperVocabulary.matching(folder)
        let damaged = try #require(vocabulary.files.first)
        let url = folder.appendingPathComponent(damaged.path)
        let stored = Data(repeating: 0, count: Int(damaged.bytes))
        try stored.write(to: url)
        await #expect(throws: CocoaError(.fileReadCorruptFile)) { try await vocabulary.stage(in: folder) }
        #expect(try Data(contentsOf: url) == stored)
        try Data(#"{"vocab_size":1}"#.utf8).write(to: config)
        #expect(throws: CocoaError(.fileReadCorruptFile)) { try WhisperVocabulary.matching(folder) }
    }

    private func writeSnapshot(at folder: URL) throws {
        let manager = FileManager.default
        let metadata = folder.deletingLastPathComponent()
            .appendingPathComponent(".cache/huggingface/download/\(folder.lastPathComponent)")
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            for path in ["coremldata.bin", "model.mil", "weights/weight.bin"] {
                let relative = "\(name).mlmodelc/\(path)"
                let file = folder.appendingPathComponent(relative)
                let tag = metadata.appendingPathComponent("\(relative).metadata")
                try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.createDirectory(at: tag.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("abc".utf8).write(to: file)
                try Data("revision\n\(digest)\n1\n".utf8).write(to: tag)
            }
        }
    }
}
