// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import Foundation
import SpeakerKit

struct SpeakerDiarizationService: Sendable {
    let modelRootURL: URL

    static func download(to stagingDownloadBase: URL, progress: @escaping @Sendable (Progress) -> Void) async throws -> String {
        let config = PyannoteConfig(
            downloadBase: stagingDownloadBase.path,
            modelRepo: SpeakerDiarizationModelStore.repoName,
            download: true,
            useBackgroundDownloadSession: false,
            downloadRevision: SpeakerDiarizationModelStore.downloadRevision,
            load: false,
            verbose: false,
            concurrentSegmenterWorkers: 1,
            concurrentEmbedderWorkers: 1
        )
        let diarizer = SpeakerKitDiarizer.pyannote(config: config)
        return try await diarizer.loader.resolveModels(downloader: diarizer.downloader, progressCallback: progress)
    }

    static func analyzer(at root: URL) -> SpeakerAnalyzer {
        let service = Self(modelRootURL: root)
        return { samples, count, progress in
            try await service.diarize(audioSamples: samples, expectedSpeakerCount: count, progressHandler: progress)
        }
    }

    func diarize(
        audioSamples: [Float],
        expectedSpeakerCount: Int? = nil,
        progressHandler: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> [SpeakerTimelineSegment] {
        try Task.checkCancellation()
        let fileSnapshot = SpeakerDiarizationModelStore.fileSnapshot(for: modelRootURL)
        let report = SpeakerDiarizationModelStore.validationReport(for: modelRootURL)
        guard report.isValid else {
            throw SpeakerDiarizationServiceError.modelUnavailable(SpeakerDiarizationModelFailure(
                rootURL: modelRootURL,
                invalidRelativePaths: report.missingRelativePaths,
                fileSnapshot: fileSnapshot
            ))
        }

        let config = PyannoteConfig(
            modelRepo: SpeakerDiarizationModelStore.repoName,
            modelFolder: modelRootURL.path,
            download: false,
            load: false,
            verbose: false,
            // Carry overlapping analysis windows across chunk boundaries.
            fullRedundancy: true,
            concurrentSegmenterWorkers: 1,
            // Overlap the extra embedding work without parallel segmenter allocations.
            concurrentEmbedderWorkers: 2
        )

        var loadedSpeakerKit: SpeakerKit?
        do {
            let speakerKit = try await SpeakerKit(config)
            loadedSpeakerKit = speakerKit
            let result = try await speakerKit.diarize(
                audioArray: audioSamples,
                options: PyannoteDiarizationOptions(
                    numberOfSpeakers: expectedSpeakerCount,
                    // Keep simultaneous voices for attribution and mixed-speaker review.
                    useExclusiveReconciliation: false
                ),
                progressCallback: progressHandler
            )
            await speakerKit.unloadModels()
            loadedSpeakerKit = nil
            try Task.checkCancellation()
            return result.segments.compactMap { segment in
                guard let speakerID = segment.speaker.speakerId,
                      segment.endTime > segment.startTime else {
                    return nil
                }
                return SpeakerTimelineSegment(
                    speakerID: speakerID,
                    start: segment.startTime,
                    end: segment.endTime
                )
            }
        } catch {
            await loadedSpeakerKit?.unloadModels()
            throw Self.diagnosedError(error, modelRootURL: modelRootURL)
        }
    }

    static func diagnosedError(
        _ error: Error,
        modelRootURL: URL,
        expectedFileSHA256: [String: String] = SpeakerDiarizationModelStore.requiredFileSHA256
    ) -> Error {
        guard !(error is CancellationError), !Task.isCancelled else { return CancellationError() }
        if let failure = SpeakerDiarizationModelStore.integrityFailure(
            for: modelRootURL, expectedFileSHA256: expectedFileSHA256
        ) {
            return SpeakerDiarizationServiceError.modelUnavailable(failure)
        }
        return Task.isCancelled ? CancellationError() : error
    }
}
