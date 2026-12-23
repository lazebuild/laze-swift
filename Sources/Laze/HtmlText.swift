/// What stands for a URL that has another scheme (laze `spec/template.md` Escapers).
private let invalidURL = "about:invalid#laze"

extension Html.Html {
    /// Allocates `text` in `arena` as HTML that shows it: `&`, `<`, `>`, `"` and `'` as character references,
    /// and NUL and ESC as U+FFFD. The result is safe for any text.
    public init(escaping text: String, in arena: Arena) throws(TooLargeError) {
        var escaped = ""
        for c in text.unicodeScalars {
            switch c {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&#34;"
            case "'": escaped += "&#39;"
            case "\0", "\u{1b}": escaped += "\u{fffd}"
            default: escaped.unicodeScalars.append(c)
            }
        }
        self.init(trusting: try ArenaString(escaped, in: arena))
    }
}

extension Html.Url {
    /// Allocates `text` in `arena` if it has no scheme, or the scheme `http`, `https`, `mailto` or `tel` in any
    /// case, and `about:invalid#laze` if not. The result is safe for any text.
    ///
    /// A template in HTML mode applies the same check to a string at the start of a URL attribute.
    public init(sanitizing text: String, in arena: Arena) throws(TooLargeError) {
        let end = text.utf8.firstIndex { ":/?#".utf8.contains($0) }
        let hasScheme = end.map { text.utf8[$0] == UInt8(ascii: ":") } ?? false
        let isSafe = !hasScheme || ["http", "https", "mailto", "tel"].contains(text[..<end!].lowercased())
        self.init(trusting: try ArenaString(isSafe ? text : invalidURL, in: arena))
    }
}

extension Html.Report: CustomStringConvertible {
    /// The report as `label:line:col: message`.
    public var description: String {
        let message =
            switch filter {
            case .url: "a URL with a scheme other than http, https, mailto or tel, written as \(invalidURL)"
            case .resourceComponent:
                "a resource URL component other than [A-Za-z0-9._~-]* without a leading dot, written as laze-invalid"
            }
        return "\(label):\(line):\(col): \(message)"
    }
}
