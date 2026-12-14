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

struct YouTubeStudioImportView: View {
    let chooseFile: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var link: String
    @State private var openFailed = false

    init(link: String, chooseFile: @escaping () -> Void) {
        _link = State(initialValue: link)
        self.chooseFile = chooseFile
    }

    var body: some View {
        let destination = YouTubeStudioLink.subtitlesURL(for: link)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("studio.import.title")
                    .font(.title3.weight(.semibold))
                Text("A link only opens Studio in your browser. CaptionMate doesn’t download videos.")
                    .foregroundStyle(.secondary)
                TextField("YouTube video or Shorts link (optional)", text: $link)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("studio.videoLink")
                    .onChange(of: link) { openFailed = false }
                if !link.isEmpty && destination == nil {
                    Text("Paste a video link from youtube.com or youtu.be.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if openFailed {
                    Text("Couldn’t open YouTube Studio. Open it in your browser instead.")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                Button {
                    guard let destination else { return }
                    openURL(destination) { accepted in openFailed = !accepted }
                } label: {
                    Label("Open Subtitles in YouTube Studio", systemImage: "arrow.up.right.square")
                }
                .disabled(destination == nil)
                .accessibilityIdentifier("studio.openSubtitles")
            }
            Divider()
            Text("In YouTube Studio, download your video from Content or an SRT or VTT file from Subtitles. Choose the video to transcribe it or the subtitles to edit them.")
                .font(.callout)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Choose Local File…", action: chooseFile)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("studio.chooseFile")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 420, alignment: .leading)
        .padding(20)
    }
}
