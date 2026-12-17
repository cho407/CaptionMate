// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.

@testable import CaptionMate
import AVFoundation
import Foundation
import XCTest

final class CancellableAudioWorkTests: XCTestCase {
    func testReturnsSuccessfulValue() async throws {
        let value = try await CancellableAudioWork.run { 42 }

        XCTAssertEqual(value, 42)
    }

    func testPreservesOperationError() async {
        do {
            let _: Int = try await CancellableAudioWork.run {
                throw AudioWorkTestError.decodeFailed
            }
            XCTFail("The decoder error must reach the caller.")
        } catch {
            XCTAssertEqual(error as? AudioWorkTestError, .decodeFailed)
        }
    }

    func testAlreadyCancelledCallerDoesNotStartOperation() async {
        let gate = AudioWorkTestGate()
        gate.resume()
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CancellableAudioWork.run {
                try gate.perform(cooperatesWithCancellation: false)
            }
        }

        await assertCancelled(caller)
        XCTAssertFalse(gate.snapshot.didStart)
    }

    func testCancellationReachesActualWorker() async {
        let gate = AudioWorkTestGate()
        let caller = Task {
            try await CancellableAudioWork.run {
                try gate.perform(cooperatesWithCancellation: true)
            }
        }
        defer {
            caller.cancel()
            gate.resume()
        }

        await fulfillment(of: [gate.started], timeout: 5)
        caller.cancel()
        gate.resume()

        await assertCancelled(caller)
        let snapshot = gate.snapshot
        XCTAssertEqual(snapshot.observedCancellation, true)
        XCTAssertTrue(snapshot.didFinish, "The worker must finish before its caller returns.")
    }

    func testDiscardsLateNoncooperativeResultAfterWorkerFinishes() async {
        let gate = AudioWorkTestGate()
        let caller = Task {
            try await CancellableAudioWork.run {
                try gate.perform(cooperatesWithCancellation: false)
            }
        }
        defer {
            caller.cancel()
            gate.resume()
        }

        await fulfillment(of: [gate.started], timeout: 5)
        caller.cancel()
        gate.resume()

        await assertCancelled(caller)
        XCTAssertTrue(gate.snapshot.didFinish, "Cancellation must not abandon the synchronous worker.")
    }

    func testFullAndClippedAudioKeepTheLastShortPCMRead() async throws {
        // A Float32 PCM read can end on an aligned frame even before EOF.
        var source = [Float](repeating: 0, count: 550_123)
        source.replaceSubrange(550_000..., with: repeatElement(0.5, count: 123))
        let path = try recording([source], rate: 8_000)

        let whole = try AudioWindowReader.samples(at: path)
        XCTAssertEqual(whole.count, 2 * source.count)
        XCTAssertGreaterThan(try XCTUnwrap(whole.last), 0.25)
        let tail = try await AudioWindowReader.samples(at: path, start: 68.75, end: 70)
        XCTAssertEqual(tail.count, 246)
        XCTAssertTrue(tail.elementsEqual(whole.suffix(246)))
        let beyond = try await AudioWindowReader.samples(at: path, start: 70, end: 71)
        XCTAssertTrue(beyond.isEmpty)
    }

    func testMonoMixUsesEveryChannelAndRestoresTheLoudestPeak() throws {
        let path = try recording([
            [0.75, 0.5, 0.25, 1], [0.5, -0.5, -0.25, -1],
            [0.25, 0.25, 0.5, 0], [0.5, -0.125, -0.5, 0]
        ], rate: 16_000)
        XCTAssertEqual(try AudioWindowReader.samples(at: path), [1, 0.0625, 0, 0])
    }

    func testClipCrossingAResamplingBoundaryKeepsBothBlockGains() async throws {
        let boundary = 1_323_000
        let first = [Float](repeating: 0.5, count: boundary + 6_000)
        var second = [Float](repeating: 0.25, count: first.count)
        second[0] = 1
        second.replaceSubrange(boundary..., with: repeatElement(-0.75, count: 6_000))
        let path = try recording([first, second], rate: 48_000)

        let whole = try AudioWindowReader.samples(at: path)
        let clip = try await AudioWindowReader.samples(at: path, start: 27.5, end: 27.625)
        XCTAssertTrue(clip.elementsEqual(whole.dropFirst(440_000).prefix(2_000)))
        XCTAssertEqual(clip.count, 2_000)
    }

    func testAdjacentClipsFitTheDecoderAndIncludeTheSingleRemainingSample() async throws {
        var source = [Float](repeating: 0.25, count: 480_001)
        source[480_000] = -0.5
        let path = try recording([source], rate: 16_000)
        // Multiplying these Float endpoints by 16,000 before rounding adds a frame.
        let start: Float = 0.0000312
        let split = start + 30
        let first = try await AudioWindowReader.samples(at: path, start: start, end: split)
        let last = try await AudioWindowReader.samples(at: path, start: split, end: split + 1)
        XCTAssertEqual(first.count, 480_000)
        XCTAssertEqual(first.last, 0.25)
        XCTAssertEqual(last, [-0.5])
    }

    func testWindowSplitUsesTheFirstOfEqualSilences() async throws {
        var source = [Float](repeating: 0.25, count: 480_001)
        for start in [240_000, 400_000] {
            source.replaceSubrange(start..<(start + 3_200), with: repeatElement(0, count: 3_200))
        }
        let path = try recording([source], rate: 16_000)
        var offsets: [Int] = []
        _ = try await AudioWindowReader.forEach(path: path, start: 0) { _, offset in offsets.append(offset) }
        XCTAssertEqual(offsets, [0, 241_600])
    }

    func testCancelledIntervalDoesNotOpenTheFile() async {
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioWindowReader.samples(at: "", start: 0, end: 1).count
        }
        await assertCancelled(caller)
    }

    private func recording(_ channels: [[Float]], rate: Double) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels.count)
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        let capacity = AVAudioFrameCount(channels[0].count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
        let data = try XCTUnwrap(buffer.floatChannelData)
        for (index, channel) in channels.enumerated() {
            data[index].update(from: channel, count: channel.count)
        }
        buffer.frameLength = buffer.frameCapacity
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        try file.write(from: buffer)
        return url.path
    }

    private func assertCancelled(
        _ caller: Task<Int, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await caller.value
            XCTFail("A cancelled result must not reach inference.", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)", file: file, line: line)
        }
    }
}

private enum AudioWorkTestError: Error, Equatable {
    case decodeFailed
    case gateTimedOut
}

// Only the detached worker blocks. The async test waits for an explicit start signal.
private final class AudioWorkTestGate: @unchecked Sendable {
    struct Snapshot {
        var didStart = false
        var observedCancellation: Bool?
        var didFinish = false
    }

    let started = XCTestExpectation(description: "Synchronous audio worker started")
    private let resumeSignal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var state = Snapshot()

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func resume() {
        resumeSignal.signal()
    }

    func perform(cooperatesWithCancellation: Bool) throws -> Int {
        lock.lock()
        state.didStart = true
        lock.unlock()
        started.fulfill()
        defer {
            lock.lock()
            state.didFinish = true
            lock.unlock()
        }

        guard resumeSignal.wait(timeout: .now() + 10) == .success else {
            throw AudioWorkTestError.gateTimedOut
        }
        lock.lock()
        state.observedCancellation = Task.isCancelled
        lock.unlock()
        if cooperatesWithCancellation {
            try Task.checkCancellation()
        }
        return 42
    }
}
