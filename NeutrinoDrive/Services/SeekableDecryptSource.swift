import Foundation
import NeutrinoCrypto

// MARK: - SeekableDecryptSource

/// Plays a seekable NEB1 body (`alg 0x02`, neutrino#352) by random access: each read becomes the
/// chunks under it, fetched with one HTTP Range request and decrypted alone.
///
/// An `alg 0x02` chunk is an independent AEAD message — its nonce carries its index and its
/// additional data carries the header and whether it is the last chunk (spec §3.7) — so chunk `k`
/// decrypts from the 44-byte header and its own bytes. That is what `ProgressiveDecryptBuffer`
/// could not offer for a sequential body:
/// - A video whose index is at the end (`moov` last) starts at once: the player's read of the end
///   costs the last chunk, not the whole download.
/// - Scrubbing anywhere costs the chunk under the playhead.
///
/// **Every byte served is authenticated**, as with progressive playback: a chunk that does not
/// verify at its position throws ``MediaStreamError/integrityCheckFailed`` and nothing of it is
/// returned. The header was checked against the body's total size when the decryptor was made, so
/// which chunk is the final one is the server's claim about this very blob.
///
/// Nothing is written to disk. The last few decrypted chunks are kept in memory, because the player
/// reads in pieces much smaller than a chunk and would otherwise fetch each chunk many times.
actor SeekableDecryptSource {

    /// Decrypted chunks kept: a read across a chunk boundary, plus a little look-behind.
    static let cachedChunks = 6
    /// Chunks fetched in one request at most: a 1 MiB-chunk body moves 4 MiB per round trip, the
    /// same as progressive playback's `fetchSize`.
    static let maxChunksPerFetch = 4

    nonisolated let plaintextLength: Int64
    nonisolated let ciphertextLength: Int64

    private let decryptor: DriveFileCrypto.SeekableChunkDecryptor
    private let fetch: (Range<Int64>) async throws -> Data
    private var cache: [Int: Data] = [:]
    private var recency: [Int] = []

    /// - Parameters:
    ///   - decryptor: made from the body's header and its total size.
    ///   - ciphertextLength: the whole body's size.
    ///   - fetch: one ranged request for a ciphertext byte range, returning exactly those bytes.
    init(decryptor: DriveFileCrypto.SeekableChunkDecryptor, ciphertextLength: Int64,
         fetch: @escaping (Range<Int64>) async throws -> Data) {
        self.decryptor = decryptor
        self.plaintextLength = Int64(decryptor.plaintextLength)
        self.ciphertextLength = ciphertextLength
        self.fetch = fetch
    }

    /// Plaintext for `length` bytes from `offset`, clamped to the end of the file.
    func read(offset: Int64, length: Int64) async throws -> Data {
        guard offset >= 0, offset < plaintextLength, length > 0 else { return Data() }
        let end = min(plaintextLength, offset + length)
        let chunkSize = Int64(decryptor.chunkSize)
        let first = decryptor.chunkIndex(containing: Int(offset))
        let last = decryptor.chunkIndex(containing: Int(end - 1))
        let chunks = try await load(first...last)

        var out = Data()
        out.reserveCapacity(Int(end - offset))
        for index in first...last {
            guard let chunk = chunks[index] else { throw MediaStreamError.integrityCheckFailed }
            let chunkStart = Int64(index) * chunkSize
            let from = Int(max(offset, chunkStart) - chunkStart)
            let to = Int(min(end, chunkStart + Int64(chunk.count)) - chunkStart)
            out.append(chunk[chunk.startIndex + from..<chunk.startIndex + to])
        }
        return out
    }

    /// Every chunk in `indices`, decrypted: from the cache, or fetched in runs of consecutive
    /// missing chunks — one request per run, at most ``maxChunksPerFetch`` chunks each. Returned
    /// rather than read back from the cache, which a long read could outgrow.
    private func load(_ indices: ClosedRange<Int>) async throws -> [Int: Data] {
        var found: [Int: Data] = [:]
        var index = indices.lowerBound
        while index <= indices.upperBound {
            if let cached = cache[index] { touch(index); found[index] = cached; index += 1; continue }
            var runEnd = index
            while runEnd < indices.upperBound, runEnd - index + 1 < Self.maxChunksPerFetch,
                  cache[runEnd + 1] == nil {
                runEnd += 1
            }
            let start = decryptor.byteRange(ofChunk: index).lowerBound
            let stop = decryptor.byteRange(ofChunk: runEnd).upperBound
            let ciphertext = try await fetch(Int64(start)..<Int64(stop))
            guard ciphertext.count == stop - start else {
                throw MediaStreamError.shortRead(expected: stop - start, got: ciphertext.count)
            }
            for chunkIndex in index...runEnd {
                let range = decryptor.byteRange(ofChunk: chunkIndex)
                let from = ciphertext.startIndex + (range.lowerBound - start)
                let bytes = [UInt8](ciphertext[from..<from + range.count])
                let plain: [UInt8]
                do {
                    plain = try decryptor.decrypt(chunk: bytes, index: chunkIndex)
                } catch {
                    throw MediaStreamError.integrityCheckFailed
                }
                found[chunkIndex] = Data(plain)
                store(Data(plain), at: chunkIndex)
            }
            index = runEnd + 1
        }
        return found
    }

    private func store(_ chunk: Data, at index: Int) {
        cache[index] = chunk
        touch(index)
        while recency.count > Self.cachedChunks {
            cache[recency.removeFirst()] = nil
        }
    }

    private func touch(_ index: Int) {
        recency.removeAll { $0 == index }
        recency.append(index)
    }

    /// Chunks currently held, for tests.
    var cachedIndices: Set<Int> { Set(cache.keys) }
}
