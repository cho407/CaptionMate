//
//  Copyright 2026 Harrison Cho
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
import WhisperKit

struct BatchTranscriptionProgress {
    let firstIndex: Int
    let total: Int
    var saved = 0
    var isCancelled = false

    var isComplete: Bool { saved == total }
    var currentIndex: Int { firstIndex + min(saved, total - 1) }
}

extension ContentViewModel {
    /// Automatic runs never prompt to discard a document, including a restored sidecar.
    func preparedBatchAudio(at index: Int) -> URL? {
        guard batchQueue.indices.contains(index), currentBatchIndex == index,
              audioState.sourceAudioURL == batchQueue[index].url,
              !canSaveCurrentProject, !projectLibraryState.isSaving, !isExporting,
              !uiState.isTranscribingView, !uiState.isFilePickerPresented,
              !isTranscriptionBusy, !isSpeakerDiarizationBusy,
              modelManagementState.modelState == .loaded,
              !enableSpeakerDiarization || isSpeakerDiarizationAvailable else { return nil }
        return audioState.importedAudioURL
    }

    func processBatchItem(
        _ item: BatchImportItem, at index: Int, needsImport: Bool, analyzeSpeakers: Bool
    ) async -> Bool {
        guard batchQueue.indices.contains(index), batchQueue[index].id == item.id else { return false }
        if needsImport {
            guard !hasUnsavedProjectChanges,
                  await processSelectedFile(
                      item.url, needsSecurityScopedAccess: item.needsSecurityScopedAccess,
                      batchIndex: index
                  ) else { return false }
        }

        guard !Task.isCancelled, let audio = preparedBatchAudio(at: index),
              enableSpeakerDiarization == analyzeSpeakers,
              await transcribeBatchFile(path: audio.path), !Task.isCancelled,
              currentBatchIndex == index, audioState.importedAudioURL == audio,
              audioState.sourceAudioURL == item.url,
              !transcriptionState.confirmedSegments.isEmpty else { return false }

        // A cancelled, skipped or failed speaker pass leaves the transcript available for review.
        guard !analyzeSpeakers || transcriptionState.speakerAnalysis != nil else { return false }

        // A manual save or a newly opened project must never be the target of an automatic write.
        guard !projectLibraryState.hasActiveProject, !projectLibraryState.isSaving else { return false }
        guard saveCurrentProject(showMessage: false) != nil else {
            showUserMessage(.error, title: "Project Save Failed", detail: projectLibraryState.errorMessage,
                            autoDismissAfter: nil)
            return false
        }
        return true
    }
}
