import Foundation

enum DYAIAssistParse {
    enum Style: Equatable {
        case heading(Int)
        case bullet
        case numbered(String)
        case paragraph
    }

    struct Block: Equatable {
        let style: Style
        let text: String
    }

    private static let tag = #/<\/?([A-Za-z][A-Za-z0-9-]*)(?:\s+[^<>]*?)?\s*\/?>/#
    private static let partialTag = #/<\/?(?:[A-Za-z][A-Za-z0-9-]*(?:\s+[^<>]*)?)?$/#
    private static let heading = #/^(#{1,6})[ \t]+(.+)$/#
    private static let numbered = #/^(\d{1,9})[.)][ \t]+(.+)$/#
    private static let timestamp = try! NSRegularExpression(pattern: #"(?<![\p{Latin}\d:+])(?:[0-9]{1,3}:[0-5][0-9]:[0-5][0-9]|[0-9]{1,4}:[0-5][0-9])(?![\p{Latin}\d:]|\.\d)"#)
    private static let url = #/https?:\/\/[^\s<>]+/#

    static func blocks(_ markdown: String, streaming: Bool = false) -> [Block] {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let withoutPartial = streaming ? normalized.replacing(partialTag, with: "") : normalized
        let clean = withoutPartial.replacing(tag) { match in
            let name = match.1.lowercased()
            if name == "mark" { return "**" }
            if name == "br" { return "\n" }
            return ""
        }
        var blocks: [Block] = []
        var paragraph: [String] = []

        func append(_ style: Style, _ raw: String) {
            var text = raw
            if streaming {
                if text.hasSuffix("*"), !text.hasSuffix("**") { text.removeLast() }
                if text.components(separatedBy: "**").count.isMultiple(of: 2) {
                    if text.hasSuffix("**") { text.removeLast(2) }
                    else { text += "**" }
                }
            }
            if !text.isEmpty { blocks.append(Block(style: style, text: text)) }
        }

        func flushParagraph() {
            append(.paragraph, paragraph.joined(separator: " "))
            paragraph.removeAll()
        }

        for raw in clean.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flushParagraph()
            } else if let match = line.wholeMatch(of: heading) {
                flushParagraph()
                append(.heading(match.1.count), String(match.2))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                flushParagraph()
                append(.bullet, String(line.dropFirst(2)))
            } else if let match = line.wholeMatch(of: numbered) {
                flushParagraph()
                append(.numbered(String(match.1)), String(match.2))
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()
        return blocks
    }

    private static func timecodes(in text: String, duration: Double) -> [(Range<String.Index>, Double)] {
        guard duration.isFinite, duration > 0 else { return [] }
        let urls = text.matches(of: url).map(\.range)
        var previousTimecodeEnd: String.Index?
        return timestamp.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text),
                  !urls.contains(where: { $0.overlaps(range) }) else { return nil }
            if text[..<range.lowerBound].last == "-" {
                // A hyphen adjacent to this timecode is a range separator only after another timecode.
                guard let previousTimecodeEnd,
                      text[previousTimecodeEnd..<range.lowerBound].trimmingCharacters(in: .whitespaces) == "-"
                else { return nil }
            }
            previousTimecodeEnd = range.upperBound
            let parts = text[range].split(separator: ":").compactMap { Int(String($0)) }
            guard parts.count >= 2 else { return nil }
            let seconds = Double(parts.reduce(0) { $0 * 60 + $1 })
            return seconds <= duration ? (range, seconds) : nil
        }
    }

    /// Model-supplied links are rendered as text. Only timecodes detected in plain text get an action.
    static func linkTimecodes(in inline: AttributedString, duration: Double) -> AttributedString {
        var result = inline
        let text = String(inline.characters)
        let seekLinks = timecodes(in: text, duration: duration).compactMap { range, seconds
            -> (Range<AttributedString.Index>, URL)? in
            guard let start = AttributedString.Index(range.lowerBound, within: inline),
                  let end = AttributedString.Index(range.upperBound, within: inline),
                  !inline[start..<end].runs.contains(where: { $0.link != nil }),
                  let url = URL(string: "douduo-ai://seek/\(Int(seconds))") else { return nil }
            return (start..<end, url)
        }
        result.link = nil
        for (range, url) in seekLinks { result[range].link = url }
        return result
    }

    static func seekSeconds(for url: URL, duration: Double) -> Double? {
        guard url.scheme == "douduo-ai", url.host == "seek",
              let seconds = Int(url.path.dropFirst()),
              url.absoluteString == "douduo-ai://seek/\(seconds)",
              duration.isFinite, duration > 0, seconds >= 0, Double(seconds) <= duration else { return nil }
        return Double(seconds)
    }
}

/// The account can change without a WebKit navigation, and a reload can leave the account intact.
struct DYAIRequestIdentity: Equatable {
    let document: Int
    let account: Int
    let navigation: Int

    func accepts(_ current: Self, accountChanging: Bool) -> Bool {
        self == current && !accountChanging
    }
}
