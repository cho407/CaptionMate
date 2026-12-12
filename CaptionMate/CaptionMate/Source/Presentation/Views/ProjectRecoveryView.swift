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

import SwiftUI

extension View {
    func projectRecovery(viewModel: ContentViewModel) -> some View {
        modifier(ProjectRecoveryModifier(viewModel: viewModel))
    }
}

private struct ProjectRecoveryModifier: ViewModifier {
    @ObservedObject var viewModel: ContentViewModel
    @State private var postponed = Set<String>()

    func body(content: Content) -> some View {
        content
            .onAppear { viewModel.enableProjectRecovery() }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let recovery = viewModel.projectRecovery, viewModel.canRestoreProjectDraft {
                    ProjectRecoveryPrompt(recovery: recovery, postponed: $postponed) { draft in
                        viewModel.restoreProjectDraft(draft, from: recovery)
                    }
                }
            }
    }
}

private struct ProjectRecoveryPrompt: View {
    let recovery: ProjectDraftRecovery
    @Binding var postponed: Set<String>
    let restore: (CaptionMateProject) -> Void
    @State private var draft: CaptionMateProject?
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            if let draft {
                HStack(spacing: 16) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Unsaved transcript").font(.headline)
                            Text(verbatim: draft.displayName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Text(verbatim: draft.displayName))
                        }
                        HStack(spacing: 8) {
                            Text(draft.updatedAt, format: .dateTime.year().month().day().hour().minute())
                            Label {
                                HStack(spacing: 4) {
                                    Text(draft.sidecar.segments.count, format: .number)
                                    Text("Segments")
                                }
                            } icon: {
                                Image(systemName: "text.alignleft")
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 8) {
                        Button("Later") { dismiss(draft) }
                            .accessibilityIdentifier("projectRecovery.later")
                        Button("Discard Draft", role: .destructive) { confirmingDiscard = true }
                            .accessibilityIdentifier("projectRecovery.discard")
                        Button("Restore a Copy") { restore(draft) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("projectRecovery.restore")
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
                .accessibilityIdentifier("projectRecovery.prompt")
                .alert("Discard This Draft?", isPresented: $confirmingDiscard) {
                    Button("Cancel", role: .cancel) {}
                    Button("Discard Draft", role: .destructive) {
                        if recovery.discard(draft) { dismiss(draft) }
                    }
                } message: {
                    Text(verbatim: draft.displayName)
                }
                Divider()
            }
        }
        .task(id: postponed) {
            let candidate = await recovery.nextDraft(excluding: postponed)
            guard !Task.isCancelled else { return }
            draft = candidate
        }
    }

    private func dismiss(_ draft: CaptionMateProject) {
        self.draft = nil
        postponed.insert(draft.id)
    }
}
