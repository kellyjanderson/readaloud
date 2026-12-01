// Offline feasibility probe for Apple Natural Language. No reader or model setup.
import CryptoKit
import Foundation
import NaturalLanguage

struct Span: Hashable, Decodable {
    let startUtf16: Int
    let endUtf16: Int

    init(_ range: NSRange) {
        startUtf16 = range.location
        endUtf16 = NSMaxRange(range)
    }
}

struct SavedRecord: Decodable {
    struct Output: Decodable {
        struct Mention: Decodable {
            let startUtf16: Int
            let endUtf16: Int
            let proper: Bool
        }
        struct Entity: Decodable { let mentions: [Mention] }
        struct Artifacts: Decodable { let files: [String: String] }

        let tokenCount: Int
        let entities: [Entity]
        let quotes: [Span]
        let linguisticArtifacts: Artifacts
    }

    let text: String
    let textSha256: String
    let output: Output
}

func measure(_ text: String) -> (Set<Span>, Set<Span>, Set<Span>) {
    let tagger = NLTagger(tagSchemes: [.lexicalClass, .nameType])
    tagger.string = text
    let sourceRange = text.startIndex..<text.endIndex
    tagger.setLanguage(.english, range: sourceRange)
    var tokens = Set<Span>()
    var quoteMarks = Set<Span>()
    var personalNames = Set<Span>()
    tagger.enumerateTags(in: sourceRange, unit: .word, scheme: .lexicalClass,
                         options: [.omitWhitespace]) { tag, range in
        let span = Span(NSRange(range, in: text))
        tokens.insert(span)
        if tag == .openQuote || tag == .closeQuote { quoteMarks.insert(span) }
        return true
    }
    tagger.enumerateTags(in: sourceRange, unit: .word, scheme: .nameType,
                         options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
        if tag == .personalName { personalNames.insert(Span(NSRange(range, in: text))) }
        return true
    }
    return (tokens, quoteMarks, personalNames)
}

func compare(_ record: SavedRecord, name: String) -> [String: Any] {
    let text = record.text
    let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    precondition(hash == record.textSha256, "Source hash mismatch")
    let start = ProcessInfo.processInfo.systemUptime
    let (nativeTokens, quoteMarks, nativeNames) = measure(text)
    let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000

    let codepointStarts = text.unicodeScalars.indices.map { $0.utf16Offset(in: text) }
        + [text.utf16.count]
    let rows = record.output.linguisticArtifacts.files["tokens"]!.split(separator: "\n")
    precondition(rows.count - 1 == record.output.tokenCount, "Token row count mismatch")
    let source = text as NSString
    var savedTokens = Set<Span>()
    for row in rows.dropFirst() {
        let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
        let start = codepointStarts[Int(fields[6])!]
        let end = codepointStarts[Int(fields[7])!]
        let range = NSRange(location: start, length: end - start)
        let token = source.substring(with: range)
        precondition(token.utf16.elementsEqual(fields[4].utf16), "Token source slice mismatch")
        if !token.allSatisfy(\.isWhitespace) { savedTokens.insert(Span(range)) }
    }
    precondition(nativeTokens.allSatisfy {
        $0.startUtf16 >= 0 && $0.endUtf16 > $0.startUtf16 && $0.endUtf16 <= source.length
    }, "Invalid native token range")
    let savedNames = Set(record.output.entities.flatMap(\.mentions).filter(\.proper).map {
        Span(NSRange(location: $0.startUtf16, length: $0.endUtf16 - $0.startUtf16))
    })
    let quoteEdgesTagged = record.output.quotes.filter { quote in
        quoteMarks.contains(Span(NSRange(location: quote.startUtf16, length: 1)))
            && quoteMarks.contains(Span(NSRange(location: quote.endUtf16 - 1, length: 1)))
    }.count
    return [
        "fixture": name, "sourceSha256": hash, "utf16Length": source.length,
        "candidateAnalysisMs": elapsedMs,
        "savedNonWhitespaceTokens": savedTokens.count, "nativeTokens": nativeTokens.count,
        "exactTokenSpans": savedTokens.intersection(nativeTokens).count,
        "savedQuoteSpans": record.output.quotes.count, "nativeQuoteMarks": quoteMarks.count,
        "savedQuotesWithBothEdgesTagged": quoteEdgesTagged,
        "savedProperMentionSpans": savedNames.count, "nativePersonalNameSpans": nativeNames.count,
        "exactNameSpans": savedNames.intersection(nativeNames).count,
        "nativeQuoteSpanOutput": NSNull(), "nativeSpeakerOutput": NSNull(),
    ]
}

let arguments = CommandLine.arguments.dropFirst()
guard !arguments.isEmpty else {
    FileHandle.standardError.write(Data("Usage: \(CommandLine.arguments[0]) RECORD.json [...]\n".utf8))
    exit(64)
}
let reports = try arguments.map { path in
    let url = URL(fileURLWithPath: path)
    let data = try Data(contentsOf: url)
    return compare(try JSONDecoder().decode(SavedRecord.self, from: data), name: url.lastPathComponent)
}
let data = try JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys])
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data([0x0A]))
