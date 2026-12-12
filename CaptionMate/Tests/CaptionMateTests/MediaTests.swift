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

@testable import CaptionMate
import AVFoundation
import Combine
import Foundation
import Testing
import UniformTypeIdentifiers
import XCTest

@Suite(.serialized)
struct MediaTests {
    @Test("Movie import restores the adjacent sidecar and reopens from the original, never the scratch file")
    @MainActor
    func movieProjectRoundTrip() async throws {
        let directory = try makeDirectory()
        let store = CaptionMateProjectStore(rootURL: directory)
        let model = ContentViewModel(projectStore: store)
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("Interview.mp4")
        try await writeMovie(to: movie, withAudio: true)
        let sidecar = CaptionMateSidecar(
            version: CaptionMateSidecar.currentVersion, audioFileName: "Interview", language: "en",
            segments: [.init(start: 0, end: 0.2, text: "Original cue", speakerID: nil)], speakerNames: [:],
            exportSettings: .init(selectedExportPreset: model.selectedExportPreset.rawValue,
                                  frameRate: model.frameRate,
                                  includeSpeakerLabelsInExport: model.includeSpeakerLabelsInExport,
                                  speakerDiarizationSpeakerCount: model.speakerDiarizationSpeakerCount)
        )
        try CaptionMateSidecarService.write(sidecar, nextToMediaURL: movie)
        let imported = await model.processSelectedFile(movie, needsSecurityScopedAccess: false)
        try #require(imported)
        let first = try #require(model.audioState.temporaryAudioURL)
        #expect(model.audioState.importedAudioURL == first)
        #expect(model.audioState.sourceAudioURL == movie)
        #expect(model.transcriptionState.confirmedSegments.first?.text == "Original cue")
        let videoTracks = try await AVURLAsset(url: first).loadTracks(withMediaType: .video)
        #expect(videoTracks.isEmpty)
        #expect(try ContentViewModel.computeWaveform(fromAudioURL: first).contains { $0 > 0 })
        let id = try #require(model.saveCurrentProject(showMessage: false)?.id)
        let project = try store.load(id: id)
        #expect(project.sourceAudioPath == movie.path)
        #expect(project.sourceAudioBookmarkData == model.audioState.sourceAudioBookmarkData)
        model.prepareForClose()
        #expect(!FileManager.default.fileExists(atPath: first.path))
        model.openProject(id: id, showMessage: false)
        await model.waitForProjectAudioForTesting()
        let restored = try #require(model.audioState.importedAudioURL)
        #expect(restored != first && restored != movie)
        #expect(model.audioState.waveformSamples.contains { $0 > 0 })
        #expect(model.audioState.totalDuration > 0)
        #expect(!model.hasUnsavedProjectChanges)
        model.resetState()
        #expect(!FileManager.default.fileExists(atPath: restored.path))
        #expect(FileManager.default.fileExists(atPath: movie.path))
    }

    @Test("A silent movie cannot replace live audio, edited subtitles or the saved project link")
    @MainActor
    func transactionalMovieRelink() async throws {
        let directory = try makeDirectory()
        let store = CaptionMateProjectStore(rootURL: directory)
        let model = ContentViewModel(projectStore: store)
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("First.mov")
        let silent = directory.appendingPathComponent("Silent.mov")
        let replacement = directory.appendingPathComponent("Second.mov")
        try await writeMovie(to: movie, withAudio: true)
        try await writeMovie(to: silent, withAudio: false)
        try FileManager.default.copyItem(at: movie, to: replacement)
        let imported = await model.processSelectedFile(movie, needsSecurityScopedAccess: false)
        try #require(imported)
        await model.waitForProjectAudioForTesting()
        let first = try #require(model.audioState.importedAudioURL)
        model.transcriptionState.confirmedSegments = [.init(start: 0, end: 0.2, text: "Saved")]
        let id = try #require(model.saveCurrentProject(showMessage: false)?.id)
        model.updateTranscriptionSegmentText(at: 0, text: "Edited")
        let accepted = await model.processSelectedFile(silent, needsSecurityScopedAccess: false)
        #expect(!accepted)
        #expect(model.uiState.userMessage?.detail == MediaImportError.noAudioTrack.localizedDescription)
        #expect(model.audioState.importedAudioURL == first)
        model.relinkProjectAudio(id: id, to: silent, needsSecurityScopedAccess: false)
        await model.waitForProjectAudioForTesting()
        #expect(model.projectLibraryState.errorMessage == MediaImportError.noAudioTrack.localizedDescription)
        #expect(try store.load(id: id).sourceAudioPath == movie.path)
        #expect(model.audioState.importedAudioURL == first)
        #expect(FileManager.default.fileExists(atPath: first.path))
        model.audioState.waveformSamples = [-1]
        model.relinkProjectAudio(id: id, to: replacement, needsSecurityScopedAccess: false)
        #expect(model.audioState.importedAudioURL == first)
        await model.waitForProjectAudioForTesting()
        #expect(try store.load(id: id).sourceAudioPath == replacement.path)
        #expect(model.audioState.sourceAudioURL == replacement)
        #expect(model.audioState.waveformSamples.contains { $0 > 0 })
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(model.transcriptionState.confirmedSegments.first?.text == "Edited")
        #expect(model.hasUnsavedProjectChanges)

        model.relinkProjectAudio(id: id, to: movie, needsSecurityScopedAccess: false)
        let pending = try #require(model.projectMovieTaskForTesting)
        model.resetState()
        await pending.value
        #expect(try store.load(id: id).sourceAudioPath == replacement.path)
        #expect(model.audioState.importedAudioURL == nil)
    }

    @Test("A multi-file drop keeps Finder order and permits loading the second movie")
    @MainActor
    func orderedMovieDrop() async throws {
        let directory = try makeDirectory()
        let model = ContentViewModel(projectStore: .init(rootURL: directory))
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("Z.mov")
        let second = directory.appendingPathComponent("A.mov")
        try await writeMovie(to: first, withAudio: true)
        try FileManager.default.copyItem(at: first, to: second)
        let ready = XCTestExpectation(description: "Dropped audio prepared")
        let observation = model.$audioState.first { $0.sourceAudioURL != nil }.sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        let providers = [first, second].map { url in
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
                done(url.dataRepresentation, nil)
                return nil
            }
            return provider
        }
        model.handleDroppedFiles(providers: providers)
        let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        try #require(result == .completed)
        #expect(model.batchQueue.map(\.url) == [first, second])
        #expect(model.batchQueue.allSatisfy { $0.needsSecurityScopedAccess })
        #expect(model.audioState.sourceAudioURL == first)
        await model.loadBatchItem(at: 1, confirmingChanges: false)
        #expect(model.audioState.sourceAudioURL == second)
        #expect(model.currentBatchIndex == 1)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // One synthetic black frame and, optionally, a quarter-second generated mono signal.
    private func writeMovie(to url: URL, withAudio: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mp4" ? .mp4 : .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        ])
        if withAudio { writer.add(audio) }
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixels: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
        try #require(status == kCVReturnSuccess)
        let buffer = try #require(pixels)
        CVPixelBufferLockBaseAddress(buffer, [])
        CVPixelBufferGetBaseAddress(buffer)?.initializeMemory(
            as: UInt8.self, repeating: 0, count: CVPixelBufferGetDataSize(buffer)
        )
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try #require(adaptor.append(buffer, withPresentationTime: .zero))
        video.markAsFinished()
        if withAudio {
            let samples = try makeTone()
            try #require(audio.append(samples))
            audio.markAsFinished()
        }
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 4))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    private func makeTone() throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                channels: 1, interleaved: true))
        let samples = (0 ..< 4_000).map { Int16(($0 % 64 - 32) * 500) }
        let byteCount = samples.count * MemoryLayout<Int16>.size
        var storage: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: byteCount, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &storage
        )
        try #require(blockStatus == noErr)
        let block = try #require(storage)
        let copied = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        try #require(copied == noErr)
        var result: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format.formatDescription,
            sampleCount: samples.count, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &result
        )
        try #require(sampleStatus == noErr)
        return try #require(result)
    }
}
