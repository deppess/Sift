import Foundation

public struct TerminalStyle: Sendable {
    public let enabled: Bool

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    /// A small list mark echoes the orange card on Sift's dark-blue app icon.
    public func brand(_ value: String) -> String {
        guard enabled else { return value }
        return "\(accent("▤")) \(title(value))"
    }

    public func title(_ value: String) -> String { apply(value, code: "1;38;5;75") }
    public func heading(_ value: String) -> String { apply(value, code: "1;38;5;75") }
    public func accent(_ value: String) -> String { apply(value, code: "38;5;209") }
    public func label(_ value: String) -> String { apply(value, code: "2") }
    public func success(_ value: String) -> String { apply(value, code: "32") }
    public func warning(_ value: String) -> String { accent(value) }

    /// `text` (the address itself by default) as a link the terminal opens when clicked (OSC 8);
    /// a terminal without them shows the text alone. Addresses come from feeds and pages, so only
    /// a plain http(s) URL becomes a link: printable ASCII, nothing that could end the sequence
    /// early or start another.
    public func link(_ url: String, text: String? = nil) -> String {
        let shown = text ?? url.terminalInline
        guard enabled, url.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }),
            let scheme = URL(string: url)?.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return shown }
        return "\u{1B}]8;;\(url)\u{1B}\\\(shown)\u{1B}]8;;\u{1B}\\"
    }

    private func apply(_ value: String, code: String) -> String {
        guard enabled, !value.isEmpty else { return value }
        return "\u{1B}[\(code)m\(value)\u{1B}[0m"
    }
}
