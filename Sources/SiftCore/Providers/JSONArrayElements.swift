import Foundation

/// The objects of a top-level JSON array, parsed one at a time. Parsing Homebrew's 19 MB cask
/// catalog whole builds about 60 MB of Foundation objects; one cask at a time needs a few
/// kilobytes beyond the input itself.
enum JSONArrayElements {
    /// Calls `body` with each object element of the array in `data`, in order. Elements that
    /// aren't objects are skipped. Throws when `data` isn't an array or an element doesn't parse.
    static func forEachObject(in data: Data, _ body: ([String: Any]) throws -> Void) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let base = raw.baseAddress, let first = bytes.firstIndex(where: { !isWhitespace($0) }), bytes[first] == UInt8(ascii: "[") else {
                throw MetadataHTTPError.invalidResponse
            }
            var depth = 0
            var inString = false
            var escaped = false
            var start = 0
            for index in first..<bytes.count {
                let byte = bytes[index]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    if depth == 1, byte == UInt8(ascii: "{") { start = index }
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    guard depth == 1, byte == UInt8(ascii: "}") else { continue }
                    // The element is read in place; only its own objects are allocated.
                    let element = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + start), count: index - start + 1, deallocator: .none)
                    try autoreleasepool {
                        guard let object = try JSONSerialization.jsonObject(with: element) as? [String: Any] else { return }
                        try body(object)
                    }
                default: break
                }
            }
            guard depth == 0, !inString else { throw MetadataHTTPError.invalidResponse }
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }
}
