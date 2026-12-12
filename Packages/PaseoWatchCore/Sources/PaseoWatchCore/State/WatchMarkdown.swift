import Foundation

public enum WatchMarkdown {
    public enum Block: Equatable, Sendable {
        case paragraph(String)
        case heading(String, level: Int)
        case listItem(String, marker: String)
        case code(String)
    }

    public static func blocks(_ source: String) -> [Block] {
        var result: [Block] = []
        var paragraph: [String] = []
        var code: [String] = []
        var fenceSize = 0

        func flush() {
            if !paragraph.isEmpty {
                result.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph.removeAll()
            }
        }

        for raw in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let ticks = trimmed.prefix { $0 == "`" }.count
            if fenceSize > 0 {
                if ticks >= fenceSize, trimmed.dropFirst(ticks).isEmpty {
                    result.append(.code(code.joined(separator: "\n")))
                    code.removeAll()
                    fenceSize = 0
                } else {
                    code.append(line)
                }
                continue
            }
            if ticks >= 3, !trimmed.dropFirst(ticks).contains("`") {
                flush()
                fenceSize = ticks
            } else if trimmed.isEmpty {
                flush()
            } else if let separator = trimmed.firstIndex(of: " ") {
                let marker = trimmed[..<separator]
                let text = String(trimmed[trimmed.index(after: separator)...])
                if (1...6).contains(marker.count), marker.allSatisfy({ $0 == "#" }) {
                    flush()
                    result.append(.heading(text, level: marker.count))
                } else if ["-", "*", "+"].contains(marker) {
                    flush()
                    result.append(.listItem(text, marker: "•"))
                } else if marker.count > 1, marker.last == ".", marker.dropLast().allSatisfy(\.isNumber) {
                    flush()
                    result.append(.listItem(text, marker: String(marker)))
                } else {
                    paragraph.append(line)
                }
            } else {
                paragraph.append(line)
            }
        }
        if fenceSize > 0 { result.append(.code(code.joined(separator: "\n"))) }
        flush()
        return result
    }

    public static func inline(_ text: String) -> AttributedString? {
        try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    }
}
