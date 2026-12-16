//
//  Copyright 2025 Harrison Cho
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation

struct LocalModelFolderInfo: Equatable, Sendable {
    let name: String
    let size: Int64
}

enum ModelCatalogServiceError: LocalizedError, Equatable {
    case unsafeModelName(String)

    var errorDescription: String? {
        switch self {
        case let .unsafeModelName(model):
            return "Unsafe model folder name: \(model)"
        }
    }
}

enum ModelCatalogService {
    enum Quality: String {
        case fast = "Fast"
        case balanced = "Balanced"
        case accurate = "High Accuracy"
    }

    // The September 2024 checkpoint is OpenAI Turbo. Argmax's older `_turbo`
    // suffix alone denotes a different optimization of the full decoder.
    static func supportsTranslation(_ model: String) -> Bool {
        model.hasPrefix("openai_whisper-") && !model.contains(".en") && !model.contains("v20240930")
    }

    static func qualityChoices(available: [String], recommended: String, translating: Bool)
        -> [(quality: Quality, model: String)] {
        var choices: [(quality: Quality, model: String)] = []
        func add(_ quality: Quality, _ candidates: [String]) {
            for model in candidates where available.contains(model) && model.hasPrefix("openai_whisper-") &&
                !model.contains(".en") && (!translating || supportsTranslation(model)) &&
                !choices.contains(where: { $0.model == model }) {
                choices.append((quality, model))
                return
            }
        }
        add(.balanced, [recommended, "openai_whisper-large-v3-v20240930_626MB", "openai_whisper-small"])
        add(.fast, ["openai_whisper-base", "openai_whisper-tiny"])
        add(.accurate, ["openai_whisper-large-v3", "openai_whisper-large-v3_947MB", "openai_whisper-medium"])
        return choices
    }

    private struct RemoteSizeCache: Codable {
        let updatedAt: Date
        let sizes: [String: Int64]
    }

    private struct HuggingFaceTreeEntry: Decodable {
        struct LFSMetadata: Decodable {
            let size: Int64?
        }

        let type: String?
        let size: Int64?
        let lfs: LFSMetadata?
    }

    static let whisperRepository = "argmaxinc/whisperkit-coreml"
    private static let remoteSizeCacheMaxAge: TimeInterval = 60 * 60 * 24
    static let maxRemoteTreeResponseBytes: Int64 = 512 * 1024
    // Keep untrusted byte counts out of the disk reservations and weighted progress arithmetic.
    static let maxModelBytes: Int64 = 16 * 1024 * 1024 * 1024

    private static let invalidVariantCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    ).inverted

    static func isWhisperVariant(_ model: String) -> Bool {
        model.utf8.count <= 128 && !model.contains("..") && !model.hasSuffix(".") && !model.hasSuffix("-") &&
            (model.hasPrefix("openai_whisper-") || model.hasPrefix("distil-whisper_distil-")) &&
            model.rangeOfCharacter(from: invalidVariantCharacters) == nil
    }

    static func mergedModelList(localModels: [String], remoteModels: [String]) -> [String] {
        var seen = Set<String>()
        var models = localModels.filter { seen.insert($0).inserted }
        #if arch(arm64)
        if seen.insert(NanoModelStore.id).inserted { models.append(NanoModelStore.id) }
        #endif
        for name in remoteModels where isWhisperVariant(name) && seen.insert(name).inserted {
            models.append(name)
        }
        return models
    }

    static func localModelDirectoryURL(
        modelStorage: String,
        fileManager: FileManager = .default
    ) -> URL? {
        guard var directory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        for component in modelStorage.components(separatedBy: "/") {
            guard isSafeModelFolderName(component) else { return nil }
            directory.appendPathComponent(component, isDirectory: true)
            guard isDirectory(directory, allowMissing: true, fileManager: fileManager) else { return nil }
        }
        return directory
    }

    static func loadLocalModelFolders(
        modelStorage: String,
        fileManager: FileManager = .default
    ) throws -> (directoryURL: URL, folders: [LocalModelFolderInfo]) {
        try Task.checkCancellation()
        guard let directoryURL = localModelDirectoryURL(
            modelStorage: modelStorage,
            fileManager: fileManager
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }

        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        }

        let folderURLs = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        .filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        let folders: [LocalModelFolderInfo] = try folderURLs.compactMap { url in
            try Task.checkCancellation()
            guard isSafeModelFolderName(url.lastPathComponent),
                  hasModelComponents(at: url, fileManager: fileManager) else { return nil }
            let size = folderSize(url: url, fileManager: fileManager)

            return LocalModelFolderInfo(
                name: url.lastPathComponent,
                size: size
            )
        }

        return (directoryURL, folders)
    }

    // attributesOfItem inspects the link itself, including a broken link. Never walk
    // through a model-supplied directory link to discover, load or replace files.
    static func isDirectory(_ url: URL, allowMissing: Bool = false, fileManager: FileManager = .default) -> Bool {
        do {
            return try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return allowMissing
        } catch {
            return false
        }
    }

    static func modelFile(at folder: URL, path: String, fileManager: FileManager = .default) -> URL? {
        var url = folder
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".", component != "..",
                  isDirectory(url, fileManager: fileManager) else { return nil }
            url.appendPathComponent(String(component), isDirectory: false)
        }
        return url
    }

    // A stopped download can leave configuration files and empty model bundles.
    // Check the runtime inputs without compiling or mapping weights during discovery.
    static func hasModelComponents(at folder: URL, fileManager: FileManager = .default) -> Bool {
        if folder.lastPathComponent == NanoModelStore.id { return NanoModelStore.isInstalled(at: folder) }
        func nonempty(_ path: String) -> Bool {
            guard let file = modelFile(at: folder, path: path, fileManager: fileManager),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize else { return false }
            return size > 0 && size <= maxModelBytes
        }
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let bundle = "\(name).mlmodelc"
            if fileManager.fileExists(atPath: folder.appendingPathComponent(bundle).path) {
                guard nonempty("\(bundle)/coremldata.bin"), nonempty("\(bundle)/model.mil"),
                      nonempty("\(bundle)/weights/weight.bin") else { return false }
            } else {
                // Match the SDK's fallback for unpackaged Core ML sources.
                guard nonempty("\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel") else { return false }
            }
        }
        return true
    }

    static func orderedLocalModelFolders(
        _ folders: [LocalModelFolderInfo],
        formattingNamesWith formatter: ([String]) -> [String]
    ) -> [LocalModelFolderInfo] {
        let foldersByName = Dictionary(
            folders.map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let whisper = formatter(folders.map(\.name).filter { $0 != NanoModelStore.id })
        var ordered = whisper.compactMap { foldersByName[$0] }
        if let nano = foldersByName[NanoModelStore.id] { ordered.append(nano) }
        return ordered
    }

    static func modelFolderURL(for model: String, in localModelPath: String) throws -> URL {
        guard localModelPath.hasPrefix("/"), !localModelPath.split(separator: "/").contains(".."),
              isSafeModelFolderName(model) else {
            throw ModelCatalogServiceError.unsafeModelName(model)
        }

        let rootURL = URL(fileURLWithPath: localModelPath, isDirectory: true)
            .standardizedFileURL
        let folderURL = rootURL
            .appendingPathComponent(model, isDirectory: true)
            .standardizedFileURL

        guard rootURL.path != "/", folderURL.deletingLastPathComponent().standardizedFileURL == rootURL,
              isDirectory(rootURL, allowMissing: true), isDirectory(folderURL, allowMissing: true) else {
            throw ModelCatalogServiceError.unsafeModelName(model)
        }

        return folderURL
    }

    static func folderSize(url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            if Task.isCancelled { break }
            let values = try? fileURL.resourceValues(forKeys: [
                .isDirectoryKey,
                .fileAllocatedSizeKey,
                .fileSizeKey,
            ])
            guard values?.isDirectory != true else { continue }
            totalSize += Int64(values?.fileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return totalSize
    }

    static func estimatedDownloadSize(for model: String) -> Int64 {
        if model == NanoModelStore.id { return NanoModelStore.bytes }
        if let encodedSize = sizeEncodedInModelName(model) {
            return encodedSize
        }

        let lowercasedModel = model.lowercased()
        if lowercasedModel.contains("large-v3_turbo") {
            return 3_200_000_000
        }
        if lowercasedModel.contains("large") {
            return 3_100_000_000
        }
        if lowercasedModel.contains("medium") {
            return 1_500_000_000
        }
        if lowercasedModel.contains("small") {
            return lowercasedModel.contains(".en") ? 466_000_000 : 465_000_000
        }
        if lowercasedModel.contains("base") {
            return lowercasedModel.contains(".en") ? 295_000_000 : 147_000_000
        }
        if lowercasedModel.contains("tiny") {
            return lowercasedModel.contains(".en") ? 153_000_000 : 76_600_000
        }
        return 150_000_000
    }

    static func cachedRemoteSizes(repoName: String, userDefaults: UserDefaults = .standard) -> [String: Int64] {
        guard let data = userDefaults.data(forKey: remoteSizeCacheKey(repoName: repoName)) else {
            return [:]
        }

        if let cache = try? JSONDecoder().decode(RemoteSizeCache.self, from: data) {
            guard (0...remoteSizeCacheMaxAge).contains(Date().timeIntervalSince(cache.updatedAt)) else { return [:] }
            return validRemoteSizes(cache.sizes)
        }

        guard let sizes = try? JSONDecoder().decode([String: Int64].self, from: data) else { return [:] }
        return validRemoteSizes(sizes)
    }

    private static func validRemoteSizes(_ sizes: [String: Int64]) -> [String: Int64] {
        sizes.filter { isWhisperVariant($0.key) && (1...maxModelBytes).contains($0.value) }
    }

    static func saveCachedRemoteSizes(
        _ sizes: [String: Int64],
        repoName: String,
        userDefaults: UserDefaults = .standard
    ) {
        let cache = RemoteSizeCache(updatedAt: Date(), sizes: validRemoteSizes(sizes))
        guard let data = try? JSONEncoder().encode(cache) else { return }
        userDefaults.set(data, forKey: remoteSizeCacheKey(repoName: repoName))
    }

    private static let catalogSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: configuration)
    }()

    private final class CatalogRedirects: NSObject, URLSessionTaskDelegate {
        static let shared = CatalogRedirects()

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, url.scheme == "https", url.host == "huggingface.co",
                  url.port == nil, url.user == nil, url.password == nil else { return nil }
            return request
        }
    }

    // Both Content-Length and the decoded body are untrusted. Stop the transfer,
    // not just the JSON decoder, even on chunked and compressed responses.
    private static func catalogData(from url: URL, limit: Int64, session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(from: url, delegate: CatalogRedirects.shared)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }

        var data = Data(capacity: Int(max(0, response.expectedContentLength)))
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    static func remoteConfiguration(session: URLSession = catalogSession) async throws -> Data {
        let url = URL(string: "https://huggingface.co/\(whisperRepository)/resolve/main/config.json")!
        return try await catalogData(from: url, limit: 128 * 1024, session: session)
    }

    static func remoteFolderSize(
        repoName: String,
        model: String,
        session: URLSession = catalogSession
    ) async throws -> Int64 {
        guard repoName == whisperRepository, isWhisperVariant(model),
              let url = URL(string: "https://huggingface.co/api/models/\(repoName)/tree/main/\(model)?recursive=true") else {
            throw URLError(.badURL)
        }
        let data = try await catalogData(from: url, limit: maxRemoteTreeResponseBytes, session: session)
        let entries = try JSONDecoder().decode([HuggingFaceTreeEntry].self, from: data)
        var total: Int64 = 0
        for entry in entries where entry.type != "directory" {
            guard entry.type == "file", let size = entry.lfs?.size ?? entry.size,
                  size >= 0, size <= maxModelBytes - total else { throw URLError(.cannotParseResponse) }
            total += size
        }
        guard total > 0 else { throw URLError(.cannotParseResponse) }
        return total
    }

    static func fetchRemoteFolderSizes(
        repoName: String,
        models: [String],
        maxConcurrentRequests: Int = 3,
        fetchSize: @escaping @Sendable (_ repoName: String, _ model: String) async throws -> Int64 = { repoName, model in
            try await remoteFolderSize(repoName: repoName, model: model)
        },
        onResult: @escaping @Sendable (_ model: String, _ result: Result<Int64, Error>) async -> Void
    ) async {
        guard !Task.isCancelled, !models.isEmpty else { return }

        let requestLimit = min(max(maxConcurrentRequests, 1), 3)
        await withTaskGroup(of: (String, Result<Int64, Error>).self) { group in
            var nextIndex = 0

            func enqueueNextModel() {
                guard nextIndex < models.count, !Task.isCancelled else { return }

                let model = models[nextIndex]
                nextIndex += 1
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let size = try await fetchSize(repoName, model)
                        return (model, .success(size))
                    } catch {
                        return (model, .failure(error))
                    }
                }
            }

            for _ in 0 ..< min(requestLimit, models.count) {
                enqueueNextModel()
            }

            while let (model, result) = await group.next() {
                guard !Task.isCancelled else { break }
                await onResult(model, result)
                if case let .failure(error as URLError) = result, error.code == .notConnectedToInternet {
                    break
                }
                enqueueNextModel()
            }
            group.cancelAll()
        }
    }

    private static func sizeEncodedInModelName(_ model: String) -> Int64? {
        guard let separator = model.lastIndex(of: "_"),
              model.hasSuffix("GB") || model.hasSuffix("MB") else { return nil }
        let multiplier: Int64 = model.hasSuffix("GB") ? 1_000_000_000 : 1_000_000
        let digits = model[model.index(after: separator)...].dropLast(2)
        guard let value = Int64(digits), value > 0, value <= maxModelBytes / multiplier else { return nil }
        return value * multiplier
    }

    private static func remoteSizeCacheKey(repoName: String) -> String {
        "remoteModelSizes.\(repoName)"
    }

    private static func isSafeModelFolderName(_ model: String) -> Bool {
        guard !model.isEmpty, !model.hasPrefix("."), model.utf8.count <= 255,
              model == model.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }

        let disallowedCharacters = CharacterSet(charactersIn: "/\\:")
            .union(.controlCharacters)
        return model.rangeOfCharacter(from: disallowedCharacters) == nil
    }
}
