// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

enum NanoModelStore {
    static let id = "cohere_transcribe-2.0-nano"
    static let name = "Cohere Transcribe 2 Nano"
    static let languages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
    static let bytes = artifacts.reduce(Int64(0)) { $0 + $1.bytes }
    private static let repository = "https://huggingface.co/symphonics/cohere-transcribe-2.0-nano-CoreML"

    struct Artifact: Sendable {
        let path: String
        let bytes: Int64
        let sha256: String

        func isPresent(at url: URL) -> Bool {
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return info.isRegularFile == true && info.fileSize == Int(bytes)
        }

        func verify(_ url: URL) throws {
            guard isPresent(at: url) else { throw CocoaError(.fileReadCorruptFile) }
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var hash = SHA256()
            while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    static func isInstalled(at folder: URL) -> Bool {
        artifacts.allSatisfy { $0.isPresent(at: folder.appendingPathComponent($0.path)) }
    }

    static func verify(at folder: URL) throws {
        for artifact in artifacts { try artifact.verify(folder.appendingPathComponent(artifact.path)) }
    }

    private final class Transfer: NSObject, URLSessionTaskDelegate {
        let progress: Progress
        let bytes: Int64

        init(progress: Progress, bytes: Int64) {
            self.progress = progress
            self.bytes = bytes
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            progress.addChild(task.progress, withPendingUnitCount: bytes)
        }
    }

    static func download(to folder: URL, report: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let manager = FileManager.default
        let staging = folder.deletingLastPathComponent().appendingPathComponent(".nano-\(UUID().uuidString)")
        try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let progress = Progress(totalUnitCount: bytes)
        let observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
            report(progress)
        }
        defer { observation.invalidate() }
        let root = URL(string: "\(repository)/resolve/\(revision)/")!
        for file in artifacts {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(file.path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (local, response) = try await URLSession.shared.download(
                from: root.appendingPathComponent(file.path), delegate: Transfer(progress: progress, bytes: file.bytes)
            )
            defer { try? manager.removeItem(at: local) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try file.verify(local)
            try manager.moveItem(at: local, to: target)
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: folder.path) {
            _ = try manager.replaceItemAt(folder, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: folder)
        }
        return folder
    }
}
