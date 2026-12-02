import Compression
import Darwin
import Foundation

/// Memory for response bodies, which run to megabytes, mapped directly from the system.
///
/// The allocator keeps a freed large block for reuse, and on recent macOS that block still counts
/// toward the process's memory; the next body is a different size and rarely reuses it, so every
/// download, decompression, and compression would raise the process's memory for good. Mapped
/// memory is returned the moment its `Data` is released, and only the pages written count, so
/// reserving a body's whole size limit up front costs nothing.
enum MappedData {
    /// Below this, a mapping's page granularity and system calls cost more than they save.
    static let threshold = 128 * 1024

    /// `capacity` bytes of zeroed, writable memory, or nil when the system has none to map.
    static func reserve(_ capacity: Int) -> UnsafeMutableRawPointer? {
        let pointer = mmap(nil, max(capacity, 1), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        return pointer == MAP_FAILED ? nil : pointer
    }

    static func release(_ pointer: UnsafeMutableRawPointer, capacity: Int) { munmap(pointer, max(capacity, 1)) }

    /// The first `count` bytes of a reservation, unmapped when the data is released.
    static func data(taking pointer: UnsafeMutableRawPointer, count: Int, capacity: Int) -> Data {
        Data(bytesNoCopy: pointer, count: count, deallocator: .custom { pointer, _ in release(pointer, capacity: capacity) })
    }

    /// A copy of `bytes`, mapped when it is large.
    static func copy(_ bytes: UnsafeRawBufferPointer) -> Data {
        guard bytes.count >= threshold, let base = bytes.baseAddress, let pointer = reserve(bytes.count) else { return Data(bytes) }
        pointer.copyMemory(from: base, byteCount: bytes.count)
        return data(taking: pointer, count: bytes.count, capacity: bytes.count)
    }

    /// `data` LZFSE-compressed, or nil when that wouldn't make it smaller.
    static func lzfseCompressed(_ data: Data) -> Data? {
        guard !data.isEmpty, let output = reserve(data.count) else { return nil }
        let scratchSize = compression_encode_scratch_buffer_size(COMPRESSION_LZFSE)
        guard let scratch = reserve(scratchSize) else { release(output, capacity: data.count); return nil }
        defer { release(scratch, capacity: scratchSize) }
        let count = data.withUnsafeBytes { source in
            source.bindMemory(to: UInt8.self).baseAddress.map {
                compression_encode_buffer(output.assumingMemoryBound(to: UInt8.self), data.count, $0, data.count, scratch, COMPRESSION_LZFSE)
            } ?? 0
        }
        // Zero means the result didn't fit: compressing wouldn't save anything.
        guard count > 0, count < data.count else { release(output, capacity: data.count); return nil }
        // The compressed copy is kept as long as the cache row is being written; a small one is
        // copied so the mapping of the whole input's size goes now.
        defer { release(output, capacity: data.count) }
        return copy(UnsafeRawBufferPointer(start: output, count: count))
    }

    /// LZFSE-compressed `data` expanded, or nil when it doesn't decode to at most `limit` bytes.
    static func lzfseDecompressed(_ data: Data, limit: Int) -> Data? {
        // One byte more than allowed tells a body that fills the limit from one cut short by it.
        let capacity = limit + 1
        guard !data.isEmpty, let output = reserve(capacity) else { return nil }
        let scratchSize = compression_decode_scratch_buffer_size(COMPRESSION_LZFSE)
        guard let scratch = reserve(scratchSize) else { release(output, capacity: capacity); return nil }
        defer { release(scratch, capacity: scratchSize) }
        let count = data.withUnsafeBytes { source in
            source.bindMemory(to: UInt8.self).baseAddress.map {
                compression_decode_buffer(output.assumingMemoryBound(to: UInt8.self), capacity, $0, data.count, scratch, COMPRESSION_LZFSE)
            } ?? 0
        }
        guard count > 0, count < capacity else { release(output, capacity: capacity); return nil }
        return self.data(taking: output, count: count, capacity: capacity)
    }
}
