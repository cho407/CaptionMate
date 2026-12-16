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

    private static let remoteSizeCacheMaxAge: TimeInterval = 60 * 60 * 24
    static let maxRemoteTreeResponseBytes: Int64 = 8 * 1024 * 1024

    static func localModelDirectoryURL(
        modelStorage: String,
        fileManager: FileManager = .default
    ) -> URL? {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(modelStorage, isDirectory: true)
    }

    static func loadLocalModelFolders(
        modelStorage: String,
        fileManager: FileManager = .default
    ) throws -> (directoryURL: URL, folders: [LocalModelFolderInfo]) {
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

        let folders: [LocalModelFolderInfo] = folderURLs.compactMap { url in
            guard hasModelComponents(at: url, fileManager: fileManager) else { return nil }
            let size = folderSize(url: url, fileManager: fileManager)

            return LocalModelFolderInfo(
                name: url.lastPathComponent,
                size: size
            )
        }

        return (directoryURL, folders)
    }

    // A stopped download can leave configuration files and empty model bundles.
    // Check the runtime inputs without compiling or mapping weights during discovery.
    static func hasModelComponents(at folder: URL, fileManager: FileManager = .default) -> Bool {
        if folder.lastPathComponent == NanoModelStore.id { return NanoModelStore.isInstalled(at: folder) }
        func nonempty(_ file: URL) -> Bool {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0
        }
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let bundle = folder.appendingPathComponent("\(name).mlmodelc")
            if fileManager.fileExists(atPath: bundle.path) {
                guard nonempty(bundle.appendingPathComponent("coremldata.bin")),
                      nonempty(bundle.appendingPathComponent("model.mil")),
                      nonempty(bundle.appendingPathComponent("weights/weight.bin")) else { return false }
            } else {
                // Match the SDK's fallback for unpackaged Core ML sources.
                let source = folder.appendingPathComponent("\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel")
                guard nonempty(source) else { return false }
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
        guard isSafeModelFolderName(model) else {
            throw ModelCatalogServiceError.unsafeModelName(model)
        }

        let rootURL = URL(fileURLWithPath: localModelPath, isDirectory: true)
            .standardizedFileURL
        let folderURL = rootURL
            .appendingPathComponent(model, isDirectory: true)
            .standardizedFileURL

        guard folderURL.deletingLastPathComponent().standardizedFileURL == rootURL else {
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
            guard Date().timeIntervalSince(cache.updatedAt) <= remoteSizeCacheMaxAge else {
                return [:]
            }
            return cache.sizes
        }

        guard let sizes = try? JSONDecoder().decode([String: Int64].self, from: data) else {
            return [:]
        }
        return sizes
    }

    static func saveCachedRemoteSizes(
        _ sizes: [String: Int64],
        repoName: String,
        userDefaults: UserDefaults = .standard
    ) {
        let cache = RemoteSizeCache(updatedAt: Date(), sizes: sizes)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        userDefaults.set(data, forKey: remoteSizeCacheKey(repoName: repoName))
    }

    static func remoteFolderSize(
        repoName: String,
        model: String,
        session: URLSession = .shared
    ) async throws -> Int64 {
        guard let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://huggingface.co/api/models/\(repoName)/tree/main/\(encodedModel)?recursive=true") else {
            throw URLError(.badURL)
        }

        let (data, response) = try await session.data(from: url)
        if let httpResponse = response as? HTTPURLResponse,
           !(200 ..< 300).contains(httpResponse.statusCode) {
            throw URLError(.badServerResponse)
        }
        if let httpResponse = response as? HTTPURLResponse,
           httpResponse.expectedContentLength > maxRemoteTreeResponseBytes {
            throw URLError(.dataLengthExceedsMaximum)
        }
        guard data.count <= maxRemoteTreeResponseBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }

        let entries = try JSONDecoder().decode([HuggingFaceTreeEntry].self, from: data)
        return entries.reduce(Int64(0)) { total, entry in
            guard entry.type != "directory" else { return total }
            return total + (entry.lfs?.size ?? entry.size ?? 0)
        }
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
        guard !models.isEmpty else { return }

        let requestLimit = max(maxConcurrentRequests, 1)
        await withTaskGroup(of: (String, Result<Int64, Error>).self) { group in
            var nextIndex = 0

            func enqueueNextModel() {
                guard nextIndex < models.count else { return }

                let model = models[nextIndex]
                nextIndex += 1
                group.addTask {
                    do {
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
                await onResult(model, result)
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }
                enqueueNextModel()
            }
        }
    }

    private static func sizeEncodedInModelName(_ model: String) -> Int64? {
        guard let regex = try? NSRegularExpression(pattern: #"_(\d+)(MB|GB)$"#) else {
            return nil
        }

        let range = NSRange(model.startIndex ..< model.endIndex, in: model)
        guard let match = regex.firstMatch(in: model, range: range),
              match.numberOfRanges == 3,
              let valueRange = Range(match.range(at: 1), in: model),
              let unitRange = Range(match.range(at: 2), in: model),
              let value = Int64(model[valueRange]) else {
            return nil
        }

        let unit = String(model[unitRange])
        return unit == "GB" ? value * 1_000_000_000 : value * 1_000_000
    }

    private static func remoteSizeCacheKey(repoName: String) -> String {
        "remoteModelSizes.\(repoName)"
    }

    private static func isSafeModelFolderName(_ model: String) -> Bool {
        guard !model.isEmpty,
              model == model.trimmingCharacters(in: .whitespacesAndNewlines),
              model != ".",
              model != ".." else {
            return false
        }

        let disallowedCharacters = CharacterSet(charactersIn: "/\\:")
            .union(.controlCharacters)
        return model.rangeOfCharacter(from: disallowedCharacters) == nil
    }
}
