// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Each transfer owns one private Hub root. Nothing in the live catalog is a
/// scratch file, even when a retry encounters an old, incomplete installation.
enum ModelInstallation {
    static func install(
        variant: String, from repo: String, localModelPath: String,
        fetch: (_ downloadBase: URL, _ expectedFolder: URL) async throws -> URL
    ) async throws -> URL {
        try Task.checkCancellation()
        let isNano = variant == NanoModelStore.id
        guard isNano || (repo == ModelCatalogService.whisperRepository && ModelCatalogService.isWhisperVariant(variant)) else {
            throw URLError(.badURL)
        }
        let destination = try ModelCatalogService.modelFolderURL(for: variant, in: localModelPath)
        let manager = FileManager.default
        let root = destination.deletingLastPathComponent()
        let hadFolder = manager.fileExists(atPath: destination.path)
        if hadFolder, try isUsable(destination) { return destination }

        let staging = root.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let relativePath = isNano ? variant : "models/\(repo)/\(variant)"
        let expected = staging.appendingPathComponent(relativePath, isDirectory: true)
        let downloaded = try await fetch(staging, expected)
        try Task.checkCancellation()
        guard downloaded.standardizedFileURL.path == expected.standardizedFileURL.path,
              expected.resolvingSymlinksInPath().path == staging.resolvingSymlinksInPath().appendingPathComponent(relativePath).path,
              ModelCatalogService.hasModelComponents(at: expected) else { throw CocoaError(.fileReadCorruptFile) }
        if !isNano { try verifyWhisperSnapshot(at: expected) }

        try Task.checkCancellation()
        if hadFolder {
            // Another operation may have installed a model during this download.
            // Never silently replace a now-usable folder or follow a new symlink.
            guard ModelCatalogService.isDirectory(destination) else { throw CocoaError(.fileWriteFileExists) }
            if try isUsable(destination) { return destination }
            try Task.checkCancellation()
            // A partial directory from a previous release can also contain user files.
            // Retain it alongside the repaired model, outside catalog discovery.
            _ = try manager.replaceItemAt(destination, withItemAt: expected,
                                          backupItemName: ".recovered-\(variant)-\(UUID().uuidString)",
                                          options: [.withoutDeletingBackupItem, .usingNewMetadataOnly])
        } else {
            try manager.moveItem(at: expected, to: destination)
        }
        return destination
    }

    private static func isUsable(_ folder: URL) throws -> Bool {
        guard ModelCatalogService.hasModelComponents(at: folder) else { return false }
        guard folder.lastPathComponent == NanoModelStore.id else { return true }
        do {
            try NanoModelStore.verify(at: folder)
            return true
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            // Same-sized corrupt Nano files can be repaired; an I/O error is not corruption.
            return false
        }
    }

    // WhisperKit 1.1.1 checks the transfer length and writes the Hub ETag on
    // line two of each metadata file. Validate LFS SHA-256s once, before publish;
    // these detect damaged transfers, not a change by the repository owner.
    private static func verifyWhisperSnapshot(at folder: URL) throws {
        let root = folder.resolvingSymlinksInPath()
        let metadata = root.deletingLastPathComponent()
            .appendingPathComponent(".cache/huggingface/download/\(folder.lastPathComponent)")
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else {
            throw CocoaError(.fileReadUnknown)
        }
        let prefix = root.path + "/"
        var total: Int64 = 0
        var revision: Substring?
        for case let file as URL in files {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: keys)
            if values.isDirectory == true { continue }
            // Directory enumeration can add /private to /var and /tmp paths.
            let path = file.resolvingSymlinksInPath().path
            guard values.isRegularFile == true, let size = values.fileSize, size >= 0,
                  size <= ModelCatalogService.maxModelBytes - total, path.hasPrefix(prefix) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            total += Int64(size)
            let relative = path.dropFirst(prefix.count)
            let tagFile = metadata.appendingPathComponent("\(relative).metadata")
            // The adapter verifies and stages these two OpenAI files separately
            // when the Whisper snapshot does not bundle its own tokenizer.
            if (relative == "tokenizer.json" || relative == "tokenizer_config.json"),
               size > 0, !FileManager.default.fileExists(atPath: tagFile.path) { continue }
            let info = try tagFile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let length = info.fileSize, length <= 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let lines = try String(contentsOf: tagFile, encoding: .utf8).split(separator: "\n")
            guard lines.count >= 2, revision == nil || revision == lines[0],
                  lines[1].count == 40 || lines[1].count == 64, lines[1].allSatisfy(\.isHexDigit) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            revision = lines[0]
            if lines[1].count == 64 { try verifySHA256(of: file, expected: String(lines[1])) }
        }
        guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    static func verifySHA256(of file: URL, expected: String) throws {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        // FileHandle autoreleases its buffers. Drain each one rather than
        // retaining a checkpoint's worth of data until the worker exits.
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool { try input.read(upToCount: 1024 * 1024) }
            guard let chunk, !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    struct Artifact: Sendable {
        let path: String
        let bytes: Int64
        let sha256: String

        func isPresent(at url: URL) -> Bool {
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return info.isRegularFile == true && info.fileSize == Int(bytes)
        }

        func verify(_ url: URL) throws {
            try Task.checkCancellation()
            guard isPresent(at: url) else { throw CocoaError(.fileReadCorruptFile) }
            try ModelInstallation.verifySHA256(of: url, expected: sha256)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    // One delegate per task. Only didCreateTask writes the observation tokens;
    // the callbacks use the immutable manifest limit, never the delegate's state.
    private final class Transfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: Progress
        let bytes: Int64
        private var observations: (NSKeyValueObservation, NSKeyValueObservation)?

        init(progress: Progress, bytes: Int64) {
            self.progress = progress
            self.bytes = bytes
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let limit = bytes
            observations = (
                task.observe(\.countOfBytesExpectedToReceive) { task, _ in
                    if task.countOfBytesExpectedToReceive > limit { task.cancel() }
                },
                task.observe(\.countOfBytesReceived) { task, _ in
                    if task.countOfBytesReceived > limit { task.cancel() }
                }
            )
            progress.addChild(task.progress, withPendingUnitCount: bytes)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, url.scheme == "https", url.port == nil,
                  url.user == nil, url.password == nil, let host = url.host,
                  host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co") else {
                return nil
            }
            return request
        }
    }

    /// Transfer only declared files into a private staging directory. Shared by
    /// the Nano checkpoint and the OpenAI vocabulary that completes Whisper.
    static func download(_ artifacts: [Artifact], from root: URL, to folder: URL, progress: Progress) async throws {
        let manager = FileManager.default
        for file in artifacts {
            try Task.checkCancellation()
            guard !progress.isCancelled else { throw CancellationError() }
            let target = folder.appendingPathComponent(file.path)
            if manager.fileExists(atPath: target.path) {
                try file.verify(target)
                progress.completedUnitCount += file.bytes
                continue
            }
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var request = URLRequest(url: root.appendingPathComponent(file.path))
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (local, response) = try await session.download(
                for: request, delegate: Transfer(progress: progress, bytes: file.bytes)
            )
            defer { try? manager.removeItem(at: local) }
            try Task.checkCancellation()
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try file.verify(local)
            try manager.moveItem(at: local, to: target)
        }
        guard !progress.isCancelled else { throw CancellationError() }
    }
}
