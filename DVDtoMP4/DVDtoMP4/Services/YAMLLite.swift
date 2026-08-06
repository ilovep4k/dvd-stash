import Foundation

/// Just enough YAML to read a Stash scraper.
///
/// Not a general YAML parser and not trying to be — YAML's full spec is large
/// and most of it never appears in a scraper definition. Measured across the
/// 64 movie/group scrapers in stashapp/CommunityScrapers, what they actually
/// use is: block mappings, block sequences, plain and quoted scalars,
/// comments, and anchors/aliases (34 of the 64). Block scalars appear in 3 and
/// are handled; flow collections `{a: b}` appear in none but cost four lines.
///
/// Foundation ships no YAML parser and this project takes no third-party
/// packages, so the choice was this or a converter — and a converter means
/// people run Stash definitions through a translator and end up maintaining
/// copies that drift from upstream. A reader means the file works as-is.
enum YAMLLite {

    indirect enum Node {
        case scalar(String)
        case list([Node])
        case map([String: Node])

        var string: String? { if case .scalar(let s) = self { s } else { nil } }
        var list: [Node]? {
            switch self {
            case .list(let items): items
            case .scalar, .map: nil
            }
        }
        var map: [String: Node]? { if case .map(let m) = self { m } else { nil } }

        subscript(_ key: String) -> Node? { map?[key] }
        /// A field that may be written as one item or a list of them — Stash
        /// allows both for `url:` and for entry points.
        var asList: [Node] { list ?? [self] }
    }

    static func parse(_ text: String) -> Node? {
        var lines: [Line] = []
        var anchors: [String: Node] = [:]
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = stripComment(line)
            if trimmed.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if trimmed.trimmingCharacters(in: .whitespaces) == "---" { continue }
            lines.append(Line(indent: indent(of: trimmed),
                              text: trimmed.trimmingCharacters(in: .whitespaces)))
        }
        var index = 0
        return parseBlock(lines, &index, minIndent: 0, anchors: &anchors)
    }

    // MARK: - Internals

    private struct Line {
        let indent: Int
        let text: String
    }

    private static func indent(of line: String) -> Int {
        line.prefix { $0 == " " }.count
    }

    /// Strip a trailing `# comment`, but not a `#` inside quotes — XPath
    /// expressions carry `#` (`//a[contains(@href,"#top")]`) and cutting there
    /// would silently truncate a selector rather than fail.
    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        var out = ""
        var previous: Character = " "
        for character in line {
            if let q = quote {
                if character == q { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#", previous == " " || out.isEmpty {
                break
            }
            out.append(character)
            previous = character
        }
        return out
    }

    private static func parseBlock(_ lines: [Line], _ index: inout Int,
                                   minIndent: Int, anchors: inout [String: Node]) -> Node {
        guard index < lines.count else { return .map([:]) }
        if lines[index].text.hasPrefix("- ") || lines[index].text == "-" {
            return parseList(lines, &index, minIndent: lines[index].indent, anchors: &anchors)
        }
        return parseMap(lines, &index, minIndent: minIndent, anchors: &anchors)
    }

    private static func parseMap(_ lines: [Line], _ index: inout Int,
                                 minIndent: Int, anchors: inout [String: Node]) -> Node {
        var result: [String: Node] = [:]
        let level = lines[index].indent
        while index < lines.count {
            let line = lines[index]
            if line.indent < level { break }
            if line.indent > level { index += 1; continue }   // stray deeper line
            if line.text.hasPrefix("- ") { break }
            guard let colon = splitKey(line.text) else { index += 1; continue }
            var (key, rest) = colon
            index += 1

            // `key: &name value` records the node under that anchor.
            var anchor: String?
            if rest.hasPrefix("&") {
                let parts = rest.dropFirst().split(separator: " ", maxSplits: 1)
                anchor = parts.first.map(String.init)
                rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            }
            // `key: *name` reuses one.
            if rest.hasPrefix("*") {
                let name = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
                result[key] = anchors[name] ?? .scalar("")
                continue
            }
            if rest == "|" || rest == ">" || rest == "|-" || rest == ">-" {
                result[key] = .scalar(readBlockScalar(lines, &index, parentIndent: level,
                                                      folded: rest.hasPrefix(">")))
            } else if rest.isEmpty {
                // A block under this key is normally indented further — but a
                // SEQUENCE is allowed to sit at the key's own column, and that
                // is how postProcess is written throughout CommunityScrapers:
                //
                //   - replace:
                //     - regex: "^Runtime: "
                //
                // Requiring a deeper indent read `replace:` as an empty scalar
                // and dropped the regex without a word, which is the worst way
                // to fail: the scraper still loads and quietly does less.
                let next = index < lines.count ? lines[index] : nil
                let hasBlock = next.map {
                    $0.indent > level || ($0.indent == level && $0.text.hasPrefix("- "))
                } ?? false
                if hasBlock, let next {
                    result[key] = parseBlock(lines, &index, minIndent: next.indent,
                                             anchors: &anchors)
                } else {
                    result[key] = .scalar("")
                }
            } else {
                result[key] = flowOrScalar(rest)
            }
            if let anchor, let node = result[key] { anchors[anchor] = node }
        }
        return .map(result)
    }

    private static func parseList(_ lines: [Line], _ index: inout Int,
                                  minIndent: Int, anchors: inout [String: Node]) -> Node {
        var items: [Node] = []
        while index < lines.count {
            let line = lines[index]
            if line.indent < minIndent { break }
            if line.indent > minIndent { index += 1; continue }
            guard line.text.hasPrefix("- ") || line.text == "-" else { break }
            let inline = line.text == "-" ? "" : String(line.text.dropFirst(2))
            index += 1

            if inline.isEmpty {
                if index < lines.count, lines[index].indent > minIndent {
                    items.append(parseBlock(lines, &index, minIndent: lines[index].indent,
                                            anchors: &anchors))
                }
            } else if splitKey(inline) != nil {
                // "- key: value" starts a map whose first pair is on the dash
                // line; re-read it as a map at the dash's content column.
                var synthetic = [Line(indent: minIndent + 2, text: inline)]
                while index < lines.count, lines[index].indent > minIndent {
                    synthetic.append(lines[index]); index += 1
                }
                var inner = 0
                items.append(parseMap(synthetic, &inner, minIndent: minIndent + 2,
                                      anchors: &anchors))
            } else if inline.hasPrefix("*") {
                items.append(anchors[String(inline.dropFirst())] ?? .scalar(""))
            } else {
                items.append(flowOrScalar(inline))
            }
        }
        return .list(items)
    }

    /// `key: value`, honouring quotes so an XPath with a colon in it
    /// (`//a[@x="a:b"]`) isn't split in the middle.
    private static func splitKey(_ text: String) -> (String, String)? {
        var quote: Character?
        for (offset, character) in text.enumerated() {
            if let q = quote {
                if character == q { quote = nil }
                continue
            }
            if character == "\"" || character == "'" { quote = character; continue }
            if character == ":" {
                let after = text.index(text.startIndex, offsetBy: offset + 1)
                let isBoundary = after == text.endIndex || text[after] == " "
                guard isBoundary else { continue }
                let key = String(text.prefix(offset)).trimmingCharacters(in: .whitespaces)
                let rest = String(text[after...]).trimmingCharacters(in: .whitespaces)
                return (unquote(key), rest)
            }
        }
        return nil
    }

    private static func flowOrScalar(_ text: String) -> Node {
        if text.hasPrefix("["), text.hasSuffix("]") {
            let inner = text.dropFirst().dropLast()
            return .list(inner.split(separator: ",").map {
                .scalar(unquote($0.trimmingCharacters(in: .whitespaces)))
            })
        }
        return .scalar(unquote(text))
    }

    private static func unquote(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\""))
            || (s.hasPrefix("'") && s.hasSuffix("'")) {
            let quote = s.first!
            s = String(s.dropFirst().dropLast())
            if quote == "\"" {
                s = s.replacingOccurrences(of: "\\\"", with: "\"")
                     .replacingOccurrences(of: "\\\\", with: "\\")
            } else {
                s = s.replacingOccurrences(of: "''", with: "'")
            }
        }
        return s
    }

    private static func readBlockScalar(_ lines: [Line], _ index: inout Int,
                                        parentIndent: Int, folded: Bool) -> String {
        var parts: [String] = []
        while index < lines.count, lines[index].indent > parentIndent {
            parts.append(lines[index].text)
            index += 1
        }
        return parts.joined(separator: folded ? " " : "\n")
    }
}
