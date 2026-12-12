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

/// A draft has its own identity, even when the editor opened a saved project.
/// Only take a full transcript snapshot after the user pauses editing.
@MainActor
final class ProjectDraftRecovery {
    enum Failure { case read, save, discard }

    private let files: ProjectDraftFiles
    private let debounce: Duration
    private let capture: (String) -> CaptionMateProject?
    private let report: (Failure) -> Void
    private var pending: Task<Void, Never>?
    private var activeID: String?
    private(set) var restoredName: String?
    var hasActiveDraft: Bool { activeID != nil }

    init(
        projectRoot: URL,
        debounce: Duration = .milliseconds(750),
        capture: @escaping (String) -> CaptionMateProject?,
        report: @escaping (Failure) -> Void
    ) {
        files = ProjectDraftFiles(projectRoot: projectRoot)
        self.debounce = debounce
        self.capture = capture
        self.report = report
    }

    deinit { pending?.cancel() }

    @discardableResult
    func schedule() -> Task<Void, Never> {
        pending?.cancel()
        let task = Task { [weak self, debounce] in
            do { try await Task.sleep(for: debounce) } catch { return }
            guard !Task.isCancelled, let self else { return }
            guard let draft = self.snapshot() else {
                self.clearCurrentDraft()
                return
            }
            do {
                try await self.files.write(draft)
            } catch {
                if !Task.isCancelled { self.report(.save) }
            }
            if !Task.isCancelled { self.pending = nil }
        }
        pending = task
        return task
    }

    private func snapshot() -> CaptionMateProject? {
        let id = activeID ?? ProjectDraftFiles.idPrefix + UUID().uuidString
        guard let draft = capture(id) else { return nil }
        activeID = id
        return draft
    }

    /// A successful save, explicit discard or undo to the saved state retires only this draft.
    @discardableResult
    func clearCurrentDraft() -> Bool {
        pending?.cancel()
        pending = nil
        if let activeID, !remove(id: activeID) { return false }
        activeID = nil
        restoredName = nil
        return true
    }

    /// A reset without a save/discard decision must not lose or reuse the previous draft.
    func finishDocument() {
        if let pending {
            pending.cancel()
            self.pending = nil
            if let draft = snapshot() {
                do { try files.writeNow(draft) } catch { report(.save) }
            } else {
                clearCurrentDraft()
            }
        }
        activeID = nil
        restoredName = nil
    }

    func nextDraft(excluding postponed: Set<String>) async -> CaptionMateProject? {
        do {
            let draft = try await files.latest(excluding: postponed)
            return !Task.isCancelled && activeID == nil ? draft : nil
        } catch {
            if !Task.isCancelled { report(.read) }
            return nil
        }
    }

    func adopt(_ draft: CaptionMateProject) {
        // Loading the sidecar publishes several changes. The on-disk copy already covers them.
        pending?.cancel()
        pending = nil
        activeID = draft.id
        restoredName = draft.displayName
    }

    func discard(_ draft: CaptionMateProject) -> Bool {
        guard draft.id != activeID else { return false }
        return remove(id: draft.id)
    }

    private func remove(id: String) -> Bool {
        do {
            try files.remove(id: id)
            return true
        } catch {
            report(.discard)
            return false
        }
    }
}

/// Reuse the project's bounded, atomic JSON format, but never the library's directory or IDs.
private struct ProjectDraftFiles: Sendable {
    static let idPrefix = "draft-"
    private let store: CaptionMateProjectStore
    private let writeLock = NSLock()

    init(projectRoot: URL) {
        store = CaptionMateProjectStore(rootURL: projectRoot.appendingPathComponent("Recovery", isDirectory: true))
    }

    func write(_ draft: CaptionMateProject) async throws {
        try writeNow(draft, cancellable: true)
    }

    // Cancellation is checked *under* the same lock used for removal: an old writer either
    // finishes before the save/discard barrier or never gets to create the file.
    func writeNow(_ draft: CaptionMateProject, cancellable: Bool = false) throws {
        try writeLock.withLock {
            if cancellable { try Task.checkCancellation() }
            if try !directoryExists() {
                try FileManager.default.createDirectory(
                    at: store.rootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
            }
            try store.save(draft)
        }
    }

    func remove(id: String) throws {
        try writeLock.withLock {
            guard try directoryExists() else { return }
            let url = store.rootURL.appendingPathComponent(id).appendingPathExtension(CaptionMateProjectStore.pathExtension)
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try store.delete(id: id)
        }
    }

    private func directoryExists() throws -> Bool {
        guard FileManager.default.fileExists(atPath: store.rootURL.path) else { return false }
        let attributes = try FileManager.default.attributesOfItem(atPath: store.rootURL.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileReadNoPermission)
        }
        return true
    }

    /// Only decode the newest usable draft. Keep unreadable or newer-format files untouched.
    func latest(excluding postponed: Set<String>) async throws -> CaptionMateProject? {
        guard try directoryExists() else { return nil }
        let suffix = "." + CaptionMateProjectStore.pathExtension
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: store.rootURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )
        let candidates = urls.compactMap { url -> (id: String, date: Date)? in
            guard url.lastPathComponent.hasSuffix(suffix) else { return nil }
            let id = String(url.lastPathComponent.dropLast(suffix.count))
            guard id.hasPrefix(Self.idPrefix), !postponed.contains(id),
                  UUID(uuidString: String(id.dropFirst(Self.idPrefix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return (id, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }
        for candidate in candidates {
            try Task.checkCancellation()
            guard let draft = try? store.load(id: candidate.id), draft.id == candidate.id,
                  (1 ... CaptionMateSidecar.currentVersion).contains(draft.sidecar.version) else { continue }
            return draft
        }
        if !candidates.isEmpty { throw CocoaError(.fileReadCorruptFile) }
        return nil
    }
}
