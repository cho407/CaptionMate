// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import Foundation

/// Retain original characters and token weights. Only the alignment tokenizer normalizes text.
struct NanoPiece {
    var text: String
    private var sum: Float
    private var count: Int
    var probability: Float { sum / Float(count) }

    init(text: String, probability: Float) {
        self.text = text
        sum = probability
        count = 1
    }

    private mutating func append(_ piece: Self) {
        text += piece.text
        sum += piece.sum
        count += piece.count
    }

    private var byte: UInt8? {
        guard text.utf8.count == 6, text.hasPrefix("<0x"), text.hasSuffix(">") else { return nil }
        return UInt8(text.dropFirst(3).dropLast(), radix: 16)
    }

    /// Resolve byte fallback before splitting: an out-of-vocabulary scalar can span four tokens.
    private static func decoded(_ tokens: [Self]) -> [Self] {
        var result: [Self] = []
        var bytes: [UInt8] = []
        var pending: Self?
        func flush(_ text: String) {
            guard var piece = pending else { return }
            piece.text = text
            result.append(piece)
            pending = nil
            bytes.removeAll(keepingCapacity: true)
        }
        for var token in tokens {
            if let byte = token.byte {
                bytes.append(byte)
                if pending == nil { pending = token } else { pending?.append(token) }
                if let text = String(bytes: bytes, encoding: .utf8) { flush(text) }
            } else {
                if !bytes.isEmpty { flush(String(decoding: bytes, as: UTF8.self)) }
                token.text = token.text.replacingOccurrences(of: "▁", with: " ", options: .literal)
                result.append(token)
            }
        }
        if !bytes.isEmpty { flush(String(decoding: bytes, as: UTF8.self)) }
        return result
    }

    static func words(_ tokens: [Self], language: String?) -> [Self] {
        let pieces = decoded(tokens)
        let tokenwise = language.map { $0 == "ja" || $0 == "zh" } ?? mostlyHanOrKana(pieces)
        var words: [Self] = []
        var whitespace = ""
        for var piece in pieces {
            if piece.text.allSatisfy(\.isWhitespace) {
                if !words.isEmpty { whitespace += piece.text }
                continue
            }
            if words.isEmpty {
                piece.text = String(piece.text.drop(while: \.isWhitespace))
            } else if !tokenwise, whitespace.isEmpty, piece.text.first?.isWhitespace == false {
                words[words.count - 1].append(piece)
                continue
            }
            if !whitespace.isEmpty {
                piece.text = whitespace + piece.text
                whitespace = ""
            }
            words.append(piece)
        }
        return words
    }

    private static func mostlyHanOrKana(_ pieces: [Self]) -> Bool {
        var letters = 0
        var cjk = 0
        for piece in pieces {
            for scalar in piece.text.unicodeScalars where CharacterSet.letters.contains(scalar) {
                letters += 1
                switch scalar.value {
                case 0x3040...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
                     0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x2A6DF, 0x2A700...0x2CEAF, 0x2F800...0x2FA1F:
                    cjk += 1
                default: break
                }
            }
        }
        return 2 * cjk > letters
    }
}

extension NanoCue {
    /// Times refer to lexical pieces. Punctuation without CTC labels stays attached to the text,
    /// not on an invented interval. Without a complete path, keep the window but no word timings.
    static func assemble(_ pieces: [NanoPiece], times: [NanoTiming], duration: Float, language: String) -> [Self] {
        guard !pieces.isEmpty else { return [] }
        if times.isEmpty {
            let text = pieces.map(\.text).joined()
            return [Self(start: 0, end: duration, text: text, words: [], language: language)]
        }
        var result: [Self] = []
        var words: [NanoWord] = []
        var text = ""
        for i in times.indices {
            let time = times[i]
            let first = i == 0 ? 0 : time.index
            let next = i + 1 < times.count ? times[i + 1].index : pieces.count
            var word = pieces[first].text
            for j in (first + 1)..<next { word += pieces[j].text }
            let start = Float(time.frames.lowerBound) / 100
            let end = min(duration, Float(time.frames.upperBound) / 100)
            words.append(NanoWord(start: start, end: end, text: word, probability: pieces[time.index].probability))
            text += word
            let last = word.last { !"」』）)】〉》”’\"".contains($0) && !$0.isWhitespace }
            if i == times.count - 1 || last.map({ "。！？!?؟.".contains($0) }) == true {
                result.append(Self(start: words[0].start, end: end, text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                                   words: words, language: language))
                words = []
                text = ""
            }
        }
        return result
    }
}
