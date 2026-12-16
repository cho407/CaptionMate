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

import AVFoundation
import Foundation
import UniformTypeIdentifiers

enum MediaImportError: LocalizedError {
    case noAudioTrack
    case unreadableFile

    var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return "This video has no audio track. Choose a video with sound."
        case .unreadableFile:
            return "Choose a readable audio file or a video with sound."
        }
    }
}

enum MediaImportService {
    static let temporaryDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("CaptionMateAudio", isDirectory: true)

    /// Retain access until the last reader finishes, even if a replacement cancels its task.
    final class Source: Sendable {
        let url: URL
        private let didStartAccessing: Bool

        init(_ url: URL, needsSecurityScopedAccess: Bool) {
            self.url = url
            didStartAccessing = needsSecurityScopedAccess && url.startAccessingSecurityScopedResource()
        }

        deinit {
            if didStartAccessing { url.stopAccessingSecurityScopedResource() }
        }

        var bookmarkData: Data? {
            try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        var isMovie: Bool {
            UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
        }

        var movieAsset: AVURLAsset {
            AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            ])
        }

        func validateProjectSource() throws {
            try validate()
            // Movies are checked after extraction, before the project link is committed.
            if !isMovie { try MediaImportService.validateAudio(at: url) }
        }

        func validate() throws {
            let host = url.host(percentEncoded: false) ?? ""
            guard url.isFileURL, host.isEmpty || host == "localhost",
                  isMovie || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw MediaImportError.unreadableFile
            }
        }
    }

    private static func validateAudio(at url: URL) throws {
        guard let audio = try? AVAudioFile(forReading: url), audio.length > 0 else {
            throw MediaImportError.unreadableFile
        }
    }

    /// The caller owns the returned file. No movie bytes are copied to the project or temporary storage.
    static func prepareAudio(from source: Source, in directory: URL = temporaryDirectory) async throws -> URL {
        try Task.checkCancellation()
        try source.validate()
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let isMovie = source.isMovie
        let output = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(isMovie ? "m4a" : source.url.pathExtension)
        var prepared = false
        defer {
            if !prepared { try? fileManager.removeItem(at: output) }
        }

        if isMovie {
            let asset = source.movieAsset
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try Task.checkCancellation()
            guard !tracks.isEmpty else { throw MediaImportError.noAudioTrack }
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw MediaImportError.unreadableFile
            }
            exporter.directoryForTemporaryFiles = directory
            // The async export API forwards task cancellation to the export session.
            try await exporter.export(to: output, as: .m4a)
        } else {
            // Never change permissions through a copied symbolic link to the original.
            try fileManager.copyItem(at: source.url.resolvingSymlinksInPath(), to: output)
        }
        try Task.checkCancellation()
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
        try validateAudio(at: output)
        try Task.checkCancellation()
        prepared = true
        return output
    }
}
