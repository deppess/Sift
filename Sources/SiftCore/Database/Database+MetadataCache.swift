import CSQLite
import Foundation

/// Cached HTTP metadata responses.
extension Database {
    /// With `includeBody` false the body is left unread (and nil): a caller that only needs to
    /// know whether its response is current needn't load a multi-megabyte catalog to find out.
    public func cachedMetadataResponse(url: String, resourceKind: String, includeBody: Bool = true) throws -> CachedMetadataResponse? {
        lock.lock()
        defer { lock.unlock() }
        var response: CachedMetadataResponse?
        try withStatement(
            "SELECT status_code, \(includeBody ? "body" : "NULL"), etag, last_modified, validated_at, final_url FROM metadata_http_cache WHERE request_url = ? AND resource_kind = ?;"
        ) {
            statement in
            try bind(statement, [.text(url), .text(resourceKind)])
            if try stepRow(statement) {
                let body: Data?
                if sqlite3_column_type(statement, 1) == SQLITE_NULL {
                    body = nil
                } else if let bytes = sqlite3_column_blob(statement, 1) {
                    body = MappedData.copy(UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 1))))
                } else {
                    body = Data()
                }
                response = CachedMetadataResponse(
                    statusCode: Int(sqlite3_column_int(statement, 0)), body: body, etag: optionalText(statement, column: 2),
                    lastModified: optionalText(statement, column: 3), validatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    finalURL: optionalText(statement, column: 5))
            }
        }
        return response
    }

    public func storeMetadataResponse(
        url: String, resourceKind: String, statusCode: Int, body: Data?, etag: String?, lastModified: String?, validatedAt: Date, finalURL: String? = nil
    )
        throws
    {
        lock.lock()
        defer { lock.unlock() }
        try run(
            "INSERT INTO metadata_http_cache (request_url, resource_kind, status_code, body, etag, last_modified, validated_at, final_url) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(request_url, resource_kind) DO UPDATE SET status_code = excluded.status_code, body = excluded.body, etag = excluded.etag, last_modified = excluded.last_modified, validated_at = excluded.validated_at, final_url = excluded.final_url;",
            bindings: [
                .text(url), .text(resourceKind), .int(Int32(statusCode)), .blob(body), .optionalText(etag), .optionalText(lastModified),
                .double(validatedAt.timeIntervalSince1970), .optionalText(finalURL)
            ])
    }

    /// Records a revalidation (HTTP 304) without writing the unchanged body back.
    func touchMetadataResponse(url: String, resourceKind: String, etag: String?, lastModified: String?, validatedAt: Date, finalURL: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        try run(
            "UPDATE metadata_http_cache SET etag = ?, last_modified = ?, validated_at = ?, final_url = ? WHERE request_url = ? AND resource_kind = ?;",
            bindings: [
                .optionalText(etag), .optionalText(lastModified), .double(validatedAt.timeIntervalSince1970), .optionalText(finalURL), .text(url),
                .text(resourceKind)
            ])
    }

    /// Drops GitHub API responses cached under any credential but `representation` ("anonymous"
    /// or "auth-<fingerprint>").
    func deleteGitHubResponses(except representation: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try run(
            "DELETE FROM metadata_http_cache WHERE resource_kind GLOB 'github-*-v3-*' AND resource_kind NOT GLOB ?;",
            bindings: [.text("github-*-v3-\(representation)*")])
    }

    func setting(_ key: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        var value: String?
        try withStatement("SELECT value FROM settings WHERE key = ?;") { statement in
            try bind(statement, [.text(key)])
            if try stepRow(statement) { value = optionalText(statement, column: 0) }
        }
        return value
    }

    func setSetting(_ key: String, value: String) throws {
        lock.lock(); defer { lock.unlock() }
        try run("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;", bindings: [.text(key), .text(value)])
    }
}
