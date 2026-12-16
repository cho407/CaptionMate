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
    @Test("Studio receives only the video ID, not share parameters or fragments", arguments: [
        "https://www.youtube.com/watch?list=example&v=AbC_d-01234&t=90",
        "https://m.youtube.com/watch?v=AbC_d-01234#t=11",
        "https://youtube.com/shorts/AbC_d-01234?feature=share",
        "  HTTPS://YOUTU.BE/AbC_d-01234?si=private\n",
        "youtube.com/watch?v=AbC_d-01234",
        "youtu.be/AbC_d-01234",
    ])
    func studioDestination(_ link: String) {
        #expect(YouTubeStudioLink.subtitlesURL(for: link)?.absoluteString ==
            "https://studio.youtube.com/video/AbC_d-01234/translations")
    }

    @Test("Studio rejects untrusted authorities, non-video routes and ambiguous or malformed IDs", arguments: [
        "http://youtube.com/watch?v=AbC_d-01234",
        "file://youtu.be/AbC_d-01234",
        "https://youtube.com.example.org/watch?v=AbC_d-01234",
        "https://notyoutube.com/watch?v=AbC_d-01234",
        "https://user@youtube.com/watch?v=AbC_d-01234",
        "https://youtube.com@evil.test/watch?v=AbC_d-01234",
        "https://youtu.be:443/AbC_d-01234",
        "https://%79outube.com/watch?v=AbC_d-01234",
        "https://ｙoutube.com/watch?v=AbC_d-01234",
        "https://youtube.com/playlist?list=AbC_d-01234",
        "https://youtube.com/watch#v=AbC_d-01234",
        "https://youtube.com/watch?v=AbC_d-01234&v=otherID1234",
        "https://youtube.com/watch?v=AbC_d-01234&%76=otherID1234",
        "https://youtube.com/shorts/AbC_d-01234?v=otherID1234",
        "https://youtube.com/shorts/AbC_d-01234/extra",
        "https://youtu.be/AbC_d-0123",
        "https://youtu.be/AbC_d-012345",
        "https://youtu.be/AbC.d-01234",
        "https://youtube.com/watch?v=AbC_d-0123%34",
        "https://youtube.com/watch?v=AbC_d-0123é",
        "https://youtube.com/watch?v=AbC_d-0123/",
    ])
    func invalidStudioDestination(_ link: String) {
        #expect(YouTubeStudioLink.subtitlesURL(for: link) == nil)
    }

    @Test("Dropping one YouTube link offers Studio without replacing a batch; other URL drops never open it",
          arguments: ["https://youtu.be/AbC_d-01234", "https://youtube.com.example.org/watch?v=AbC_d-01234", "mixed"])
    @MainActor
    func dropStudioLink(_ input: String) async throws {
        let directory = try makeDirectory()
        let model = ContentViewModel(projectStore: .init(rootURL: directory))
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("Interview.mp4")
        model.setBatchQueue([movie], needsSecurityScopedAccess: false)
        let url = try #require(URL(string: input == "mixed" ? "https://youtu.be/AbC_d-01234" : input))
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { done in
            done(url.dataRepresentation, nil)
            return nil
        }
        let ready = XCTestExpectation(description: "Drop handled")
        let observation = model.$uiState.first { $0.studioImport != nil || $0.userMessage?.title == "Import Failed" }
            .sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        model.handleDroppedFiles(providers: input == "mixed" ? [fileProvider(movie), provider] : [provider])
        let outcome = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        try #require(outcome == .completed)
        #expect(model.batchQueue.map(\.url) == [movie])
        if input == "https://youtu.be/AbC_d-01234" {
            #expect(model.uiState.studioImport?.link == input)
            #expect(!model.canImportFiles)
            model.uiState.studioImport = nil
            #expect(model.canImportFiles)
        } else {
            #expect(model.uiState.studioImport == nil)
            #expect(model.uiState.userMessage?.title == "Import Failed")
        }
    }

    @Test("The picker and Finder open a single subtitle file in the editor without preparing media",
          arguments: ["SRT", "vtt"])
    @MainActor
    func subtitleRouting(_ fileExtension: String) async throws {
        let directory = try makeDirectory()
        let model = ContentViewModel(projectStore: .init(rootURL: directory))
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Interview.\(fileExtension)")
        let text = fileExtension == "SRT"
            ? "1\n00:00:01,250 --> 00:00:03,000\nInterview cue"
            : "WEBVTT\n\n00:01.250 --> 00:03.000\nInterview cue"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let ready = XCTestExpectation(description: "Subtitle editor opened")
        let observation = model.$uiState.first { $0.isTranscribingView }.sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        if fileExtension == "SRT" {
            model.importSelectedFiles([url])
        } else {
            model.handleDroppedFiles(providers: [fileProvider(url)])
        }
        let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        try #require(result == .completed)
        #expect(model.transcriptionState.confirmedSegments.first?.text == "Interview cue")
        #expect(model.transcriptionState.confirmedSegments.first?.start == 1.25)
        #expect(model.audioState.audioFileName == "Interview")
        #expect(model.audioState.importedAudioURL == nil)
        #expect(model.batchQueue.isEmpty)
    }

    @Test("Mixed selections, multiple subtitles and nonlocal files leave the active batch intact")
    @MainActor
    func rejectedImportSelection() throws {
        let directory = try makeDirectory()
        let model = ContentViewModel(projectStore: .init(rootURL: directory))
        defer { model.prepareForClose(); try? FileManager.default.removeItem(at: directory) }
        let movie = directory.appendingPathComponent("Interview.mp4")
        let srt = directory.appendingPathComponent("English.srt")
        let vtt = directory.appendingPathComponent("Korean.vtt")
        let remote = try #require(URL(string: "https://example.org/English.srt"))
        let networkFile = try #require(URL(string: "file://example.org/English.srt"))
        model.setBatchQueue([movie], needsSecurityScopedAccess: false)
        for urls in [[movie, srt], [vtt, movie], [srt, vtt], [remote], [networkFile]] {
            model.dismissUserMessage()
            model.importSelectedFiles(urls)
            #expect(model.uiState.userMessage?.title == "Import Failed")
            #expect(model.batchQueue.map(\.url) == [movie])
            #expect(model.currentBatchIndex == 0)
        }
    }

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
        let accessibleMovie = try #require(model.previewMovie)
        #expect(accessibleMovie.url == movie)
        let asset = accessibleMovie.movieAsset
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(!tracks.isEmpty)
        #expect(asset.referenceRestrictions == .forbidAll)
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
        #expect(model.previewMovie?.url.lastPathComponent == movie.lastPathComponent)
        #expect(model.audioState.waveformSamples.contains { $0 > 0 })
        #expect(model.audioState.totalDuration > 0)
        #expect(!model.hasUnsavedProjectChanges)
        model.resetState()
        #expect(!FileManager.default.fileExists(atPath: restored.path))
        #expect(FileManager.default.fileExists(atPath: movie.path))
        #expect(model.previewMovie == nil)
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
        #expect(model.previewMovie?.url == replacement)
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
        model.handleDroppedFiles(providers: [fileProvider(first), fileProvider(second)])
        let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        try #require(result == .completed)
        #expect(model.batchQueue.map(\.url) == [first, second])
        #expect(model.batchQueue.allSatisfy { $0.needsSecurityScopedAccess })
        #expect(model.audioState.sourceAudioURL == first)
        await model.loadBatchItem(at: 1, confirmingChanges: false)
        #expect(model.audioState.sourceAudioURL == second)
        #expect(model.currentBatchIndex == 1)
    }

    private func fileProvider(_ url: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
            done(url.dataRepresentation, nil)
            return nil
        }
        return provider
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
