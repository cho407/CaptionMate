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

@testable import CaptionMate
import CaptionMateKit
import Foundation
import Testing

@MainActor
struct RecoveryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func project(id: String, text: String, version: Int = CaptionMateSidecar.currentVersion,
                         frameRate: Double = 24) -> CaptionMateProject {
        let sidecar = CaptionMateSidecar(
            version: version, audioFileName: "Interview", language: "en",
            segments: [.init(start: 0, end: 1, text: text, speakerID: 8, words: [
                CaptionWord(word: text, tokens: [11, 12], start: 0.2, end: 0.8, probability: 0.9),
            ])],
            speakerNames: ["8": "Guest"],
            exportSettings: .init(selectedExportPreset: "general", frameRate: frameRate,
                                  includeSpeakerLabelsInExport: false, speakerDiarizationSpeakerCount: 2),
            speakerAnalysis: .init(timeline: [.init(speakerID: 8, start: 0, end: 1)], requestedSpeakerCount: 2)
        )
        let date = Date(timeIntervalSinceReferenceDate: 123)
        return CaptionMateProject(
            id: id, displayName: "Session", createdAt: date, updatedAt: date,
            sourceAudioPath: root.appendingPathComponent("unmounted.mov").path,
            sourceAudioBookmarkData: Data([1, 2, 3]), lastExportedAt: nil, sidecar: sidecar
        )
    }

    private func recovery(
        report: @escaping (ProjectDraftRecovery.Failure) -> Void = { _ in Issue.record("Unexpected draft error") },
        capture: @escaping (String) -> CaptionMateProject?
    ) -> ProjectDraftRecovery {
        ProjectDraftRecovery(projectRoot: root, debounce: .zero, capture: capture, report: report)
    }

    @Test("Editing an existing project leaves the original intact and restores all timing and speaker metadata")
    func recoverAsCopy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = CaptionMateProjectStore(rootURL: root)
        let saved = project(id: UUID().uuidString, text: "Saved")
        try library.save(saved)
        let editor = recovery { project(id: $0, text: "Correction") }
        await editor.schedule().value
        let reopened = recovery { project(id: $0, text: "Another correction") }
        let candidate = await reopened.nextDraft(excluding: [])
        let draft = try #require(candidate)
        #expect(draft.id != saved.id)
        #expect(draft == project(id: draft.id, text: "Correction"))
        #expect(try library.listSummaries().map(\.id) == [saved.id])
        reopened.adopt(draft)
        #expect(!reopened.discard(draft))
        await reopened.schedule().value
        let afterInterruption = recovery { _ in nil }
        let latest = await afterInterruption.nextDraft(excluding: [])
        #expect(latest == project(id: draft.id, text: "Another correction"))
        #expect(reopened.clearCurrentDraft())
        let afterSave = await afterInterruption.nextDraft(excluding: [])
        #expect(afterSave == nil)
        #expect(try library.load(id: saved.id) == saved)
    }

    @Test("Superseded edits and a pending write cannot resurrect a discarded draft")
    func discardCancelsPendingSnapshot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var text = "First"
        var captures: [String] = []
        let editor = recovery { id in
            captures.append(text)
            return project(id: id, text: text)
        }
        let first = editor.schedule()
        text = "Final"
        let last = editor.schedule()
        await first.value
        await last.value
        #expect(captures == ["Final"])
        let pending = editor.schedule()
        #expect(editor.clearCurrentDraft())
        await pending.value
        let candidate = await editor.nextDraft(excluding: [])
        #expect(candidate == nil)
    }

    @Test("A pending reset preserves the previous transcript; postponing or discarding one cannot lose another")
    func isolatedDocuments() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var text = "First"
        let editor = recovery { project(id: $0, text: text) }
        let pending = editor.schedule()
        editor.finishDocument()
        text = "Second"
        await editor.schedule().value
        await pending.value
        let reopened = recovery { _ in nil }
        let firstCandidate = await reopened.nextDraft(excluding: [])
        let first = try #require(firstCandidate)
        let secondCandidate = await reopened.nextDraft(excluding: [first.id])
        let second = try #require(secondCandidate)
        #expect(Set([first.sidecar.segments[0].text, second.sidecar.segments[0].text]) == ["First", "Second"])
        #expect(reopened.discard(first))
        let remaining = await reopened.nextDraft(excluding: [])
        #expect(remaining == second)
    }

    @Test("Failed encoding keeps the last readable draft, then undo to the saved state removes it")
    func failedUpdateAndUndo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var rate: Double? = 24
        var failures: [ProjectDraftRecovery.Failure] = []
        let editor = recovery(report: { failures.append($0) }) { id in
            rate.map { project(id: id, text: "Keep", frameRate: $0) }
        }
        await editor.schedule().value
        rate = .nan
        await editor.schedule().value
        let reopened = recovery { _ in nil }
        let protected = await reopened.nextDraft(excluding: [])
        #expect(protected?.sidecar.exportSettings.frameRate == 24)
        #expect(failures == [.save])
        rate = nil
        await editor.schedule().value
        let clean = await reopened.nextDraft(excluding: [])
        #expect(clean == nil)
    }

    @Test("A draft with a future sidecar is never opened, discarded or replaced by a new document")
    func unsupportedDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptionMateProjectStore(rootURL: root.appendingPathComponent("Recovery", isDirectory: true))
        let previous = recovery { project(id: $0, text: "Original") }
        await previous.schedule().value
        let savedID = try #require(store.listSummaries().first?.id)
        let future = project(id: savedID, text: "Future", version: CaptionMateSidecar.currentVersion + 1)
        try store.save(future)
        var failures: [ProjectDraftRecovery.Failure] = []
        let editor = recovery(report: { failures.append($0) }) { project(id: $0, text: "New") }
        let unreadable = await editor.nextDraft(excluding: [])
        #expect(unreadable == nil)
        #expect(failures == [.read])
        await editor.schedule().value
        #expect(editor.clearCurrentDraft())
        #expect(try store.load(id: future.id) == future)
    }

    @Test("A symlink cannot redirect draft storage into the project library")
    func redirectedDirectory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = CaptionMateProjectStore(rootURL: root)
        let saved = project(id: UUID().uuidString, text: "Saved")
        try library.save(saved)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Recovery"), withDestinationURL: root)
        var failures: [ProjectDraftRecovery.Failure] = []
        let editor = recovery(report: { failures.append($0) }) { project(id: $0, text: "New") }
        let candidate = await editor.nextDraft(excluding: [])
        #expect(candidate == nil)
        await editor.schedule().value
        #expect(failures == [.read, .save])
        #expect(try library.listSummaries().map(\.id) == [saved.id])
        #expect(try library.load(id: saved.id) == saved)
    }
}
