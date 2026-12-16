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

//
//  AdditionalResultWriter.swift
//  CaptionMate
//
//  Created by 조형구 on 4/1/25.
//

import CaptionMateKit
import Foundation

public protocol ResultWriting {
    var outputDir: String { get }
    func write(result: Transcript, to file: String, options: [String: Any]?) -> Result<String, Error>
}

enum SubtitleClock {
    static func milliseconds(_ seconds: Float) -> Int {
        Int((Double(seconds) * 1000).rounded())
    }
}

public extension ResultWriting {
    func formatTime(seconds: Float, alwaysIncludeHours: Bool, decimalMarker: String) -> String {
        let clock = SubtitleClock.milliseconds(seconds)
        let hours = clock / 3_600_000
        let minutes = clock / 60_000 % 60
        let wholeSeconds = clock / 1000 % 60
        let milliseconds = clock % 1000
        if alwaysIncludeHours || hours > 0 {
            return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, wholeSeconds, decimalMarker, milliseconds)
        }
        return String(format: "%02d:%02d%@%03d", minutes, wholeSeconds, decimalMarker, milliseconds)
    }
}

enum AdditionalResultWriterError: LocalizedError, Equatable {
    case unsafeOutputFileName(String)
    case invalidFrameRate(Double)

    var errorDescription: String? {
        switch self {
        case let .unsafeOutputFileName(fileName):
            return "Unsafe output file name: \(fileName)"
        case let .invalidFrameRate(frameRate):
            return "Invalid FCPXML frame rate: \(frameRate)"
        }
    }
}

// MARK: - Helper Functions

private func validatedExportOutputURL(
    outputDir: String,
    file: String,
    fileExtension: String
) throws -> URL {
    let trimmedFileName = file.trimmingCharacters(in: .whitespacesAndNewlines)
    let disallowedCharacters = CharacterSet(charactersIn: "/\\:")
        .union(.controlCharacters)
    guard !trimmedFileName.isEmpty,
          trimmedFileName == file,
          trimmedFileName != ".",
          trimmedFileName != "..",
          fileExtension.rangeOfCharacter(from: disallowedCharacters) == nil,
          trimmedFileName.rangeOfCharacter(from: disallowedCharacters) == nil else {
        throw AdditionalResultWriterError.unsafeOutputFileName(file)
    }

    let outputDirectoryURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        .standardizedFileURL
    let reportURL = outputDirectoryURL
        .appendingPathComponent(trimmedFileName, isDirectory: false)
        .appendingPathExtension(fileExtension)
        .standardizedFileURL
    guard reportURL.deletingLastPathComponent().standardizedFileURL == outputDirectoryURL else {
        throw AdditionalResultWriterError.unsafeOutputFileName(file)
    }
    return reportURL
}

private extension ResultWriting {
    func writeOutput(
        to file: String, fileExtension: String, _ write: (URL) throws -> Void
    ) -> Result<String, Error> {
        Result {
            try Task.checkCancellation()
            let url = try validatedExportOutputURL(outputDir: outputDir, file: file, fileExtension: fileExtension)
            try write(url)
            return url.absoluteString
        }
    }

    func writeSubtitles(_ result: Transcript, to file: String, webVTT: Bool) -> Result<String, Error> {
        writeOutput(to: file, fileExtension: webVTT ? "vtt" : "srt") { url in
            let marker = webVTT ? "." : ","
            var content = webVTT ? "WEBVTT\n\n" : ""
            var index = 1

            func appendCue(start: Float, end: Float, text: String) throws {
                try Task.checkCancellation()
                if !webVTT {
                    content += "\(index)\n"
                    index += 1
                }
                let from = formatTime(seconds: start, alwaysIncludeHours: !webVTT, decimalMarker: marker)
                let to = formatTime(seconds: end, alwaysIncludeHours: !webVTT, decimalMarker: marker)
                content += "\(from) --> \(to)\n\(text)\n\n"
            }

            // The export plan has already applied layout, labels and word fallback. Preserve its order and text.
            for segment in result.segments {
                if let words = segment.words, !words.isEmpty {
                    for word in words {
                        try appendCue(start: word.start, end: word.end, text: word.word)
                    }
                } else {
                    try appendCue(start: segment.start, end: segment.end, text: segment.text)
                }
            }
            try Task.checkCancellation()
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Subtitle and JSON writers

public struct WriteSRT: ResultWriting {
    public let outputDir: String

    public init(outputDir: String) {
        self.outputDir = outputDir
    }

    public func write(result: Transcript, to file: String, options: [String: Any]? = nil) -> Result<String, Error> {
        writeSubtitles(result, to: file, webVTT: false)
    }
}

public struct WriteVTT: ResultWriting {
    public let outputDir: String

    public init(outputDir: String) {
        self.outputDir = outputDir
    }

    public func write(result: Transcript, to file: String, options: [String: Any]? = nil) -> Result<String, Error> {
        writeSubtitles(result, to: file, webVTT: true)
    }
}

public struct WriteJSON: ResultWriting {
    public let outputDir: String

    public init(outputDir: String) {
        self.outputDir = outputDir
    }

    public func write(result: Transcript, to file: String, options: [String: Any]? = nil) -> Result<String, Error> {
        writeOutput(to: file, fileExtension: "json") { url in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(result)
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
        }
    }
}

private func readableTranscriptLines(for result: Transcript) -> [String] {
    var lines = ["CaptionMate Transcript", ""]
    let segments = result.segments
        .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        .sorted { $0.start < $1.start }

    if segments.isEmpty {
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            lines.append(text)
        }
        return lines
    }

    for segment in segments {
        lines.append(transcriptTimeRange(start: segment.start, end: segment.end))
        lines.append(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
        lines.append("")
    }

    return lines
}

func transcriptTimeRange(start: Float, end: Float) -> String {
    "[\(TimeInterval(start).toHMSFormat()) - \(TimeInterval(end).toHMSFormat())]"
}

private func escapedHTML(_ text: String) -> String {
    text
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
}

// MARK: - WritePlainText

open class WritePlainText: ResultWriting {
    public let outputDir: String

    public init(outputDir: String) {
        self.outputDir = outputDir
    }

    public func write(result: Transcript, to file: String,
                      options: [String: Any]? = nil) -> Result<String, Error> {
        let textContent = readableTranscriptLines(for: result).joined(separator: "\n")

        return writeOutput(to: file, fileExtension: "txt") { url in
            try textContent.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - WriteDOC

open class WriteDOC: ResultWriting {
    public let outputDir: String

    public init(outputDir: String) {
        self.outputDir = outputDir
    }

    public func write(result: Transcript, to file: String,
                      options: [String: Any]? = nil) -> Result<String, Error> {
        let body = readableTranscriptLines(for: result)
            .map { escapedHTML($0).replacingOccurrences(of: "\n", with: "<br/>") }
            .map { line -> String in
                if line.hasPrefix("[") && line.hasSuffix("]") {
                    return "<p><strong>\(line)</strong></p>"
                }
                if line.isEmpty {
                    return "<p></p>"
                }
                return "<p>\(line)</p>"
            }
            .joined(separator: "\n")

        let document = """
        <html>
        <head>
        <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
        <title>CaptionMate Transcript</title>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """

        return writeOutput(to: file, fileExtension: "doc") { url in
            try document.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - WriteFCPXML

open class WriteFCPXML: ResultWriting {
    public let outputDir: String
    public let frameRate: Double

    public init(outputDir: String, frameRate: Double) {
        self.outputDir = outputDir
        self.frameRate = frameRate
    }

    static func accepts(frameRate: Double) -> Bool {
        frameRate.isFinite && (1 ... 240).contains(frameRate)
    }

    private var frameDuration: (numerator: Int, denominator: Int) {
        if abs(frameRate - 29.97) < 0.01 { return (1001, 30000) }
        if abs(frameRate - 23.976) < 0.01 { return (1001, 24000) }
        if abs(frameRate - 59.94) < 0.01 { return (1001, 60000) }
        return (1000, Int((frameRate * 1000).rounded()))
    }

    private func frameNumber(_ seconds: Float) -> Int {
        let frame = frameDuration
        return Int((Double(seconds) * Double(frame.denominator) / Double(frame.numerator)).rounded())
    }

    private func time(frames: Int) -> String {
        reducedSecondsString(numerator: frames * frameDuration.numerator, denominator: frameDuration.denominator)
    }

    // Snap absolute endpoints, not a separately rounded duration. At NTSC rates even whole
    // seconds are off-grid. Preserve a positive sub-frame word for at least one frame.
    private func frameRange(start: Float, end: Float) -> Range<Int> {
        let first = frameNumber(start)
        return first ..< max(first + 1, frameNumber(end))
    }

    func titleTiming(start: Float, end: Float) -> (offset: String, duration: String) {
        let frames = frameRange(start: start, end: end)
        return (time(frames: frames.lowerBound), time(frames: frames.count))
    }

    private func reducedSecondsString(numerator: Int, denominator: Int) -> String {
        guard numerator > 0, denominator > 0 else { return "0s" }
        let divisor = greatestCommonDivisor(numerator, denominator)
        let reducedNumerator = numerator / divisor
        let reducedDenominator = denominator / divisor

        if reducedDenominator == 1 {
            return "\(reducedNumerator)s"
        }
        return "\(reducedNumerator)/\(reducedDenominator)s"
    }

    private func greatestCommonDivisor(_ lhs: Int, _ rhs: Int) -> Int {
        var a = abs(lhs)
        var b = abs(rhs)
        while b != 0 {
            let remainder = a % b
            a = b
            b = remainder
        }
        return max(a, 1)
    }

    private func escapedXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func validatedFrameRate() throws {
        guard Self.accepts(frameRate: frameRate) else {
            throw AdditionalResultWriterError.invalidFrameRate(frameRate)
        }
    }

    public func write(result: Transcript, to file: String,
                      options: [String: Any]? = nil) -> Result<String, Error> {
        do {
            try validatedFrameRate()
        } catch {
            return .failure(error)
        }

        // 프레임 레이트에 따른 frameDuration 계산
        let frameDurationString = reducedSecondsString(
            numerator: frameDuration.numerator, denominator: frameDuration.denominator
        )

        // 비디오 포맷 이름 결정
        let formatName: String
        if abs(frameRate - 29.97) < 0.01 {
            formatName = "FFVideoFormat1080p2997"
        } else if abs(frameRate - 23.976) < 0.01 {
            formatName = "FFVideoFormat1080p2398"
        } else if abs(frameRate - 59.94) < 0.01 {
            formatName = "FFVideoFormat1080p5994"
        } else if abs(frameRate - 24) < 0.01 {
            formatName = "FFVideoFormat1080p24"
        } else if abs(frameRate - 25) < 0.01 {
            formatName = "FFVideoFormat1080p25"
        } else if abs(frameRate - 30) < 0.01 {
            formatName = "FFVideoFormat1080p30"
        } else if abs(frameRate - 60) < 0.01 {
            formatName = "FFVideoFormat1080p60"
        } else {
            formatName = "FFVideoFormat1080p\(Int(frameRate))"
        }

        // 유효한 세그먼트만 필터링 (앞뒤 공백 제거) 및 시작 시간 기준으로 정렬
        let validSegments = result.segments.filter {
            $0.start >= 0 && $0.end > $0.start && $0.end <= Float(Int32.max) &&
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let sortedSegments = validSegments.sorted { $0.start < $1.start }

        // Include the furthest retained end, not just the last start-sorted cue.
        let latestSegmentEnd: Float = sortedSegments.lazy.map { segment in
            let wordEnd = segment.words?.lazy.map(\.end).filter { $0 <= Float(Int32.max) }.max()
            return max(segment.end, wordEnd ?? segment.end)
        }.max() ?? 60.0
        let timelineDuration = time(frames: frameNumber(latestSegmentEnd) + frameNumber(5))

        // 프로젝트 시작 시간은 0초로 고정
        let tcStartString = "0s"
        let projectName = escapedXML(file)

        // FCPXML 템플릿 구성 시작
        var xmlContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.9">
            <resources>
                <format id="r1" name="\(formatName)" frameDuration="\(
                    frameDurationString
                )" width="1920" height="1080"/>
                <effect id="r2" name="Custom" uid=".../Titles.localized/Build In:Out.localized/Custom.localized/Custom.moti"/>
            </resources>
            <library>
                <event name="CaptionMate">
                    <project name="\(projectName)">
                        <sequence format="r1" duration="\(timelineDuration)" tcStart="\(
                            tcStartString
                        )" tcFormat="NDF">
                            <spine>
                        <gap name="CaptionMate" offset="0s" start="0s" duration="\(timelineDuration)">
        """

        var counter = 1
        // A spine is magnetic: adjacent primary titles would close intentional silences.
        // Anchor to one continuous gap and reuse an available connected lane.
        var laneEnds: [Int] = []
        func appendTitle(start: Float, end: Float, text: String) {
            let frames = frameRange(start: start, end: end)
            let lane = laneEnds.firstIndex { $0 <= frames.lowerBound } ?? laneEnds.endIndex
            if lane == laneEnds.endIndex { laneEnds.append(frames.upperBound) }
            else { laneEnds[lane] = frames.upperBound }
            let startOffset = time(frames: frames.lowerBound)
            let duration = time(frames: frames.count)
            let textStyleId = "ts\(counter)"
            let segmentText = escapedXML(text)
            xmlContent += """

                                <title name="Title\(counter)" lane="\(lane + 1)" offset="\(
                                    startOffset
                                )" ref="r2" duration="\(duration)" start="0s">
                                    <param name="Position" key="9999/10199/10201/1/100/101" value="0 \(-418.279 + Double(lane) * 90)"/>
                                    <param name="Alignment" key="9999/10199/10201/2/354/1002961760/401" value="1 (Center)"/>
                                    <param name="Alignment" key="9999/10199/10201/2/373" value="0 (Left) 2 (Bottom)"/>
                                    <param name="Out Sequencing" key="9999/10199/10201/4/10233/201/202" value="0 (To)"/>
                                    <param name="Wrap Mode" key="9999/10199/10201/5/10203/21/25/5" value="1 (Repeat)"/>
                                    <param name="Color" key="9999/10199/10201/5/10203/30/32" value="0 0 0"/>
                                    <param name="Wrap Mode" key="9999/10199/10201/5/10203/30/34/5" value="1 (Repeat)"/>
                                    <param name="Width" key="9999/10199/10201/5/10203/30/36" value="3"/>
                                    <text>
                                        <text-style ref="\(textStyleId)">\(segmentText)</text-style>
                                    </text>
                                    <text-style-def id="\(textStyleId)">
                                        <text-style font="Arial" fontSize="50" fontFace="Regular" fontColor="0.999996 1 1 1" shadowColor="0 0 0 0.75" shadowOffset="5 315" alignment="center"/>
                                    </text-style-def>
                                </title>
                """
            counter += 1
        }

        for segment in sortedSegments {
            if let words = segment.words, !words.isEmpty {
                for word in words.sorted(by: { $0.start < $1.start })
                    where word.start >= 0 && word.end > word.start && word.end <= Float(Int32.max) &&
                    !word.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendTitle(start: word.start, end: word.end, text: word.word)
                }
            } else {
                appendTitle(start: segment.start, end: segment.end, text: segment.text)
            }
        }

        xmlContent += """
                                </gap>
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>
        """

        return writeOutput(to: file, fileExtension: "fcpxml") { url in
            try xmlContent.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
