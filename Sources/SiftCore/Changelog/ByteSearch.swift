import Darwin

extension StringProtocol {
    /// Whether `needle` occurs in this text, as `contains(_:)` answers for the plain lowercase
    /// words Sift looks for, but by scanning bytes (memmem): the generic search compares
    /// character by character, which dominated checking the tens of thousands of pages a sitemap
    /// lists.
    func containsBytes(_ needle: String) -> Bool {
        let found = utf8.withContiguousStorageIfAvailable { haystack in
            needle.utf8.withContiguousStorageIfAvailable { needle in
                // As `contains(_:)`, an empty needle isn't found.
                !needle.isEmpty && memmem(haystack.baseAddress, haystack.count, needle.baseAddress, needle.count) != nil
            }
        }
        return (found ?? nil) ?? contains(needle)
    }
}
