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

//
//  ExportService.swift
//  CaptionMate
//
//  Created by 조형구 on 3/28/25.
//

import CaptionMateKit
import Foundation

// MARK: - ExportService

enum ExportOutcome {
    case success(path: String)
    case cancelled
    case failure(Error)
}

struct ExportService {
    /// Only replace a known export suffix. Preserve dotted stems such as "interview.v2".
    static func fileName(_ name: String, for format: SubtitleFileType) -> String {
        let fileName = name as NSString
        let stem = SubtitleFileType(rawValue: fileName.pathExtension.lowercased()) == nil
            ? name : fileName.deletingPathExtension
        return "\(stem).\(format.rawValue)"
    }

    /// Writers append their own extension. Never silently redirect an approved overwrite elsewhere.
    static func validateDestination(_ url: URL, format: SubtitleFileType) throws {
        let stem = url.deletingPathExtension().lastPathComponent
        guard url.isFileURL, !url.hasDirectoryPath, url.pathExtension == format.rawValue,
              !stem.isEmpty, stem != ".", stem != "..",
              stem == stem.trimmingCharacters(in: .whitespacesAndNewlines),
              stem.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil else {
            throw AdditionalResultWriterError.unsafeOutputFileName(url.lastPathComponent)
        }
    }

    // Keep synchronous writers and recovery encoding off the main actor.
    static func exportTranscriptionResult(
        result: Transcript, to url: URL, options: SubtitleExportOptions
    ) async -> ExportOutcome {
        write(result, to: url, fileType: options.format, frameRate: options.frameRate)
    }

    static func writeRecovery(_ sidecar: CaptionMateSidecar, nextTo url: URL) async throws -> URL {
        try CaptionMateSidecarService.write(sidecar, nextToMediaURL: url)
    }

    static func outputURL(for path: String) -> URL {
        if let url = URL(string: path), url.isFileURL { return url }
        return URL(fileURLWithPath: path)
    }

    static func write(
        _ result: Transcript, to saveURL: URL, fileType: SubtitleFileType, frameRate: Double
    ) -> ExportOutcome {
        guard !Task.isCancelled else { return .cancelled }
        do {
            try validateDestination(saveURL, format: fileType)
        } catch {
            return .failure(error)
        }

        // 저장 경로에서 outputDir와 파일 이름을 분리
        let outputDir = saveURL.deletingLastPathComponent().path
        let baseFileName = saveURL.deletingPathExtension().lastPathComponent

        // 선택된 파일 형식에 따라 적절한 writer 생성
        let writer: any ResultWriting
        switch fileType {
        case .srt:
            writer = WriteSRT(outputDir: outputDir)
        case .fcpxml:
            writer = WriteFCPXML(outputDir: outputDir, frameRate: frameRate)
        case .vtt:
            writer = WriteVTT(outputDir: outputDir)
        case .json:
            writer = WriteJSON(outputDir: outputDir)
        case .txt:
            writer = WritePlainText(outputDir: outputDir)
        case .doc:
            writer = WriteDOC(outputDir: outputDir)
        }

        switch writer.write(result: result, to: baseFileName, options: nil) {
        case let .success(path):
            return .success(path: path)
        case .failure(is CancellationError):
            return .cancelled
        case let .failure(error):
            return .failure(error)
        }
    }
}
