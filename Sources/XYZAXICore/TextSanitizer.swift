import Foundation

/// Sanitizes untrusted text fields (titles, shownotes, descriptions, comments,
/// transcript segments) so terminal escape sequences, control characters, and
/// embedded HTML/script markup are neutralized as plain data.
enum TextSanitizer {
    private static let csiPattern = "\u{1B}\\[[0-9;?]*[ -/]*[@-~]"
    private static let oscPattern = "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)"
    private static let escPairPattern = "\u{1B}[@-Z\\\\-_]"
    private static let scriptStylePattern = "<(script|style)\\b[^>]*>[\\s\\S]*?</\\1>"
    private static let anchorPattern = "<a\\b[^>]*href\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>([\\s\\S]*?)</a>"
    private static let blockBreakPattern = "(?i)</(?:p|div|h[1-6]|li|tr|blockquote)>|<br\\s*/?>"
    private static let listItemOpenPattern = "(?i)<li\\b[^>]*>"
    private static let htmlTagPattern = "</?[A-Za-z][A-Za-z0-9]*(?:\\s[^>]*)?/?>"
    private static let entityDetectionPattern = "&(?:amp|lt|gt|quot|apos|nbsp);|&#[0-9]{1,7};|&#[xX][0-9A-Fa-f]{1,6};"

    static func sanitizePlainText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: oscPattern, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: csiPattern, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: escPairPattern, with: "", options: .regularExpression)

        return String(
            text.unicodeScalars.filter { scalar in
                !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\t"
            }
        )
    }

    static func sanitizeHTMLText(_ raw: String) -> String {
        let preCleaned = sanitizePlainText(raw)
        let hasTag = preCleaned.range(of: htmlTagPattern, options: .regularExpression) != nil
        let hasEntity = preCleaned.range(of: entityDetectionPattern, options: .regularExpression) != nil
        guard hasTag || hasEntity else {
            return preCleaned
        }

        var text = preCleaned
        text = text.replacingOccurrences(
            of: scriptStylePattern,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        text = rewriteAnchors(in: text)
        text = text.replacingOccurrences(of: listItemOpenPattern, with: "- ", options: .regularExpression)
        text = text.replacingOccurrences(of: blockBreakPattern, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: htmlTagPattern, with: "", options: .regularExpression)
        text = decodeEntities(in: text)
        text = sanitizePlainText(text)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func rewriteAnchors(in input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: anchorPattern, options: [.caseInsensitive]) else {
            return input
        }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        var result = input
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3,
                  let fullRange = Range(match.range(at: 0), in: result),
                  let hrefRange = Range(match.range(at: 1), in: result),
                  let bodyRange = Range(match.range(at: 2), in: result) else {
                continue
            }
            let href = String(result[hrefRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawBody = String(result[bodyRange])
                .replacingOccurrences(of: htmlTagPattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerHref = href.lowercased()
            let replacement: String
            if lowerHref.hasPrefix("https://") || lowerHref.hasPrefix("http://") {
                if rawBody.isEmpty {
                    replacement = href
                } else if rawBody.contains(href) {
                    replacement = rawBody
                } else {
                    replacement = "\(rawBody) (\(href))"
                }
            } else {
                replacement = rawBody
            }
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }

    private static func decodeEntities(in input: String) -> String {
        var text = input
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")

        if let regex = try? NSRegularExpression(pattern: "&#([xX][0-9A-Fa-f]{1,6}|[0-9]{1,7});") {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2,
                      let fullRange = Range(match.range(at: 0), in: text),
                      let codeRange = Range(match.range(at: 1), in: text) else {
                    continue
                }
                let token = String(text[codeRange])
                let value: UInt32? = token.hasPrefix("x") || token.hasPrefix("X")
                    ? UInt32(token.dropFirst(), radix: 16)
                    : UInt32(token, radix: 10)
                if let value, let scalar = UnicodeScalar(value) {
                    text.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        // Decode &amp; last so double-encoded entities are not re-interpreted.
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        return text
    }
}
