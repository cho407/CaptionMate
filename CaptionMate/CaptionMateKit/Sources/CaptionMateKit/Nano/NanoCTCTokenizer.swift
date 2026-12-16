// Copyright 2026 Symphonics. Licensed under the Apache License, Version 2.0.
// Modified for CaptionMate: Copyright 2026 Harrison Cho. See CohereTranscribe/NOTICE.

import Foundation

/// The timestamp head has a different vocabulary and normalization pipeline from the text decoder.
struct NanoCTCTokenizer {
    private struct Model: Decodable {
        struct Normalizer: Decodable {
            struct Rule: Decodable {
                let type: String
                let pattern: [String: String]?
                let content: String?
                let prepend: String?
            }
            let normalizers: [Rule]
        }
        let vocab: [String?]
        let merges: [[String]]
        let normalizer: Normalizer
        let blankId: Int
    }

    private enum Step {
        case regex(NSRegularExpression, String)
        case literal(String, String)
        case strip
        case precompiled
        case prepend(String)
    }

    // Swift String keys would merge canonically equivalent but distinct model symbols.
    private typealias Symbol = [UInt8]
    private struct Pair: Hashable {
        let left: Symbol
        let right: Symbol
    }

    private let vocab: [Symbol: Int]
    private let ranks: [Pair: Int]
    private let steps: [Step]
    private let casefold: [Unicode.Scalar: String]
    private let exceptions: [Unicode.Scalar: String]
    private let byteIDs: [Int]

    init(_ assets: NanoAssets) throws {
        let model: Model = try assets.decode("assets/ctc_tokenizer.json")
        guard model.vocab.count == 14965, model.blankId == NanoAligner.blank, !model.merges.isEmpty else {
            throw NanoError.incompatible("CTC tokenizer")
        }
        var ids: [Symbol: Int] = [:]
        ids.reserveCapacity(model.vocab.count)
        for (id, token) in model.vocab.enumerated() {
            guard let token else { continue }
            let key = Array(token.utf8)
            if ids[key] == nil { ids[key] = id }
        }
        vocab = ids
        byteIDs = try (0...255).map { byte in
            let key = Array(String(format: "<0x%02X>", byte).utf8)
            guard let id = ids[key] else { throw NanoError.incompatible("CTC byte fallback") }
            return id
        }
        var pairs: [Pair: Int] = [:]
        pairs.reserveCapacity(model.merges.count)
        for (rank, pair) in model.merges.enumerated() {
            guard pair.count == 2 else { throw NanoError.incompatible("CTC merges") }
            let key = Pair(left: Array(pair[0].utf8), right: Array(pair[1].utf8))
            if pairs[key] == nil { pairs[key] = rank }
        }
        ranks = pairs
        steps = try model.normalizer.normalizers.map { rule in
            switch rule.type {
            case "Replace":
                if let pattern = rule.pattern?["Regex"], let value = rule.content {
                    return .regex(try NSRegularExpression(pattern: pattern), NSRegularExpression.escapedTemplate(for: value))
                }
                if let pattern = rule.pattern?["String"], let value = rule.content { return .literal(pattern, value) }
            case "Strip": return .strip
            case "Precompiled": return .precompiled
            case "Prepend": if let prefix = rule.prepend { return .prepend(prefix) }
            default: break
            }
            throw NanoError.incompatible("CTC normalizer")
        }
        casefold = try Self.scalarMap(assets.read("assets/casefold_table.json"))
        exceptions = try Self.scalarMap(assets.read("assets/ctc_normalizer_exceptions.json"), key: "after_nfkc_replace")
    }

    private static func scalarMap(_ data: Data, key: String? = nil) throws -> [Unicode.Scalar: String] {
        // Keep NSDictionary's exact keys (e.g. Latin K versus the Kelvin sign) until scalar conversion.
        let json = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        guard let entries = key.map({ json?[$0] as? NSDictionary }) ?? json else {
            throw NanoError.incompatible("CTC normalization table")
        }
        var table: [Unicode.Scalar: String] = [:]
        for (source, target) in entries {
            guard let text = source as? String, text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
                  let replacement = target as? String else { throw NanoError.incompatible("CTC normalization table") }
            table[scalar] = replacement
        }
        return table
    }

    private func normalized(_ input: String) -> String {
        func replace(_ text: String, using table: [Unicode.Scalar: String]) -> String {
            var result = String.UnicodeScalarView()
            for u in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
                if let value = table[u] { result.append(contentsOf: value.unicodeScalars) } else { result.append(u) }
            }
            return String(result)
        }
        var text = replace(input, using: casefold)
        for step in steps {
            switch step {
            case let .regex(regex, template):
                text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count),
                                                       withTemplate: template)
            case let .literal(pattern, value): text = text.replacingOccurrences(of: pattern, with: value, options: .literal)
            case .strip: text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .precompiled: text = replace(text, using: exceptions)
            case let .prepend(prefix): if !text.isEmpty { text = prefix + text }
            }
        }
        return text
    }

    func labels(for word: String) -> [Int] {
        var symbols = normalized(word).unicodeScalars.map { Array($0.utf8) }
        while symbols.count > 1 {
            var best = Int.max
            var index = 0
            for i in 0..<(symbols.count - 1) {
                let pair = Pair(left: symbols[i], right: symbols[i + 1])
                if let rank = ranks[pair], rank < best { best = rank; index = i }
            }
            guard best != Int.max else { break }
            symbols[index] += symbols[index + 1]
            symbols.remove(at: index + 1)
        }
        var labels: [Int] = []
        for symbol in symbols {
            if let id = vocab[symbol] {
                if id != NanoAligner.blank { labels.append(id) }
            } else {
                for byte in symbol { labels.append(byteIDs[Int(byte)]) }
            }
        }
        return labels
    }
}
