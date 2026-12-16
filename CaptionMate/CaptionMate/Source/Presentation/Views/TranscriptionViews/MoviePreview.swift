// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

import AVFoundation
import Combine
import SwiftUI

/// The extracted audio is the only transport. The muted picture follows seeks, pauses,
/// looping and rate changes; continuous playback must not issue a seek on every tick.
@MainActor
final class MoviePreviewPlayback: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var unavailable = false
    private var status: AnyCancellable?
    private var time: TimeInterval = 0
    private var rate: Float = 0
    private var seeking = false

    init() {
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
    }

    func attach(_ source: MediaImportService.Source) async {
        let asset = source.movieAsset
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard !Task.isCancelled else { return }
            guard !tracks.isEmpty else { unavailable = true; return }
        } catch {
            if !Task.isCancelled { unavailable = true }
            return
        }
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        status = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] state in
            guard let self else { return }
            if state == .failed { self.unavailable = true }
            if state == .readyToPlay { self.synchronize() }
        }
    }

    func detach() {
        status = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        seeking = false
    }

    func follow(time: TimeInterval, rate: Float) {
        self.time = time
        self.rate = rate
        synchronize()
    }

    private func synchronize() {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        if rate == 0, player.rate != 0 { player.pause() }
        guard !seeking else { return }
        let drift = abs(player.currentTime().seconds - time)
        if drift > (rate == 0 ? 0.001 : 0.10) {
            seeking = true
            let target = time
            let stamp = CMTime(seconds: target, preferredTimescale: 60_000)
            player.seek(to: stamp, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
                Task { @MainActor in
                    guard let self, let item, self.player.currentItem === item else { return }
                    self.seeking = false
                    // Dragging may have moved the playhead during the seek. Coalesce to the newest target.
                    if self.time != target { self.synchronize() }
                    else { self.updateRate() }
                }
            }
        } else {
            updateRate()
        }
    }

    private func updateRate() {
        if rate > 0, player.rate != rate { player.playImmediately(atRate: rate) }
    }
}

private struct MovieSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let surface = NSView()
        let picture = AVPlayerLayer(player: player)
        picture.videoGravity = .resizeAspect
        surface.layer = picture
        surface.wantsLayer = true
        return surface
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let layer = view.layer as? AVPlayerLayer, layer.player !== player { layer.player = player }
    }
}

struct MoviePreview: View {
    let source: MediaImportService.Source
    let clock: AudioPlaybackState
    let rate: Float
    let caption: String?
    @StateObject private var video = MoviePreviewPlayback()

    var body: some View {
        ZStack {
            Color.black
            if video.unavailable {
                Label("Video preview unavailable", systemImage: "video.slash")
                    .font(.callout)
            } else {
                MovieSurface(player: video.player)
                    .accessibilityHidden(true)
                if let caption, !caption.isEmpty {
                    VStack {
                        Spacer(minLength: 0)
                        Text(verbatim: caption)
                            .font(.system(size: 16, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                            .accessibilityIdentifier("transcription.videoCaption")
                    }
                    .padding(12)
                }
            }
        }
        .foregroundStyle(.white)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(8)
        .task { await video.attach(source) }
        .onChange(of: rate, initial: true) { _, value in
            video.follow(time: clock.currentPlayerTime, rate: value)
        }
        .onReceive(clock.$currentPlayerTime) { time in video.follow(time: time, rate: rate) }
        .onDisappear { video.detach() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video Preview")
        .accessibilityIdentifier("transcription.videoPreview")
    }
}
