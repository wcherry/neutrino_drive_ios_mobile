import Foundation
import NeutrinoCrypto
import os.log

// MARK: - ProgressiveDecryptBuffer

/// Plays a chunked body — NEB1, or the legacy Photos-chunked shape — while it downloads
/// (neutrino#318).
///
/// A chunked body can't be read from the middle. Each chunk's secretstream state follows from the
/// one before it (spec §7), so the random-access trick `SecretStreamCrypto.RandomAccessReader`
/// plays on a v0 body does not apply. What it allows instead is **progressive** playback: download
/// the ciphertext front to back, decrypt it a chunk at a time with the shared
/// `DriveFileCrypto.ChunkedStreamDecryptor`, and write the plaintext to a temp file the player
/// reads from. A range the player asks for is answered as soon as the download has reached it.
///
/// What that means for the user:
/// - A video whose index is at the front (a "faststart" MP4, which is what most phones and
///   encoders write) starts playing after its first few chunks arrive.
/// - One whose index is at the end (`moov` last) can't start until the download gets there,
///   because the player asks for the end first. That is the trade agreed on #318, in place of a
///   seekable format (`alg 0x02`), which would be a wire-format change on every client.
/// - Seeking backwards is instant; seeking ahead of the download waits for it.
///
/// **Every byte served here is authenticated.** A chunk is checked before its plaintext reaches
/// the temp file, so — unlike v0 streaming, which hands out unverified bytes — a forged,
/// reordered or truncated body fails at the chunk that does not check out, with
/// ``MediaStreamError/integrityCheckFailed``, and nothing after it is served.
///
/// The temp file holds the decrypted video, as `DownloadService`'s does; it is deleted by
/// ``close()`` when playback ends, and in `deinit` if that never happens.
actor ProgressiveDecryptBuffer {

    /// Ciphertext fetched per ranged request. Four NEB1 chunks: few enough round trips to keep a
    /// fast connection busy, and small enough that the first frames are not held up behind a
    /// large request.
    static let fetchSize: Int64 = 4 << 20

    let plaintextLength: Int64
    let ciphertextLength: Int64

    /// Plaintext bytes decrypted and written so far, from offset 0.
    private(set) var available: Int64 = 0

    private let decryptor: DriveFileCrypto.ChunkedStreamDecryptor
    private let fetch: (Range<Int64>) async throws -> Data
    private let fileURL: URL
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var failure: Error?
    private var downloaded = false
    private var task: Task<Void, Never>?
    private var waiters: [(end: Int64, continuation: CheckedContinuation<Void, Error>)] = []

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoDrive",
                                category: "ProgressiveDecryptBuffer")

    /// - Parameters:
    ///   - decryptor: made from the body's first bytes; it is fed the body from byte 0.
    ///   - ciphertextLength: the whole body's size.
    ///   - fetch: one ranged request for the given ciphertext range.
    init(decryptor: DriveFileCrypto.ChunkedStreamDecryptor,
         ciphertextLength: Int64,
         fetch: @escaping (Range<Int64>) async throws -> Data) throws {
        self.decryptor = decryptor
        self.plaintextLength = Int64(decryptor.plaintextLength)
        self.ciphertextLength = ciphertextLength
        self.fetch = fetch
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("media-stream-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw MediaStreamError.networkError("Could not create a temporary file for playback.")
        }
        writer = try FileHandle(forWritingTo: fileURL)
        reader = try FileHandle(forReadingFrom: fileURL)
    }

    deinit {
        try? writer?.close()
        try? reader?.close()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Starts the download. Calling it again does nothing.
    func start() {
        guard task == nil, failure == nil else { return }
        task = Task { await self.run() }
    }

    private func run() async {
        var offset: Int64 = 0
        do {
            while offset < ciphertextLength {
                try Task.checkCancellation()
                let end = min(ciphertextLength, offset + Self.fetchSize)
                let data = try await fetch(offset..<end)
                guard failure == nil else { return }
                guard Int64(data.count) == end - offset else {
                    throw MediaStreamError.shortRead(expected: Int(end - offset), got: data.count)
                }
                // One chunk's worth at a time, so each chunk is written as soon as it is complete:
                // the player gets the first frames before the rest of the fetch is decrypted, and a
                // bad chunk stops playback there rather than taking the good ones before it with it.
                let sliceBytes = decryptor.chunkSize + DriveFileCrypto.chunkOverheadBytes
                var sliceStart = data.startIndex
                while sliceStart < data.endIndex {
                    let sliceEnd = min(data.endIndex, sliceStart + sliceBytes)
                    let plain: Data
                    do {
                        plain = try decryptor.append(data.subdata(in: sliceStart..<sliceEnd))
                    } catch {
                        throw MediaStreamError.integrityCheckFailed
                    }
                    if !plain.isEmpty {
                        try writer?.write(contentsOf: plain)
                        available += Int64(plain.count)
                        wake()
                    }
                    sliceStart = sliceEnd
                }
                offset = end
            }
            do {
                try decryptor.finish()
            } catch {
                throw MediaStreamError.integrityCheckFailed
            }
            downloaded = true
            wake()
        } catch {
            if failure == nil {
                logger.error("progressive download stopped at \(offset): \(error, privacy: .public)")
                fail(error is CancellationError ? MediaStreamError.cancelled : error)
            }
        }
    }

    // MARK: - Reading

    /// The plaintext `[offset, offset + length)`, clamped to the end of the file, once the
    /// download has reached the end of it.
    func read(offset: Int64, length: Int64) async throws -> Data {
        let end = min(plaintextLength, offset + max(0, length))
        guard offset >= 0, offset < end else { return Data() }
        try await waitUntil(end)
        return try readFile(offset: offset, count: end - offset)
    }

    /// Whatever plaintext from `offset` has been decrypted, up to `end` and at most `maxLength`
    /// bytes, waiting only until there is at least one byte to return. Empty at the end of the file.
    func readAvailable(from offset: Int64, upTo end: Int64, maxLength: Int64) async throws -> Data {
        let end = min(plaintextLength, end)
        guard offset >= 0, offset < end else { return Data() }
        try await waitUntil(offset + 1)
        let count = min(end, available, offset + maxLength) - offset
        return try readFile(offset: offset, count: count)
    }

    private func readFile(offset: Int64, count: Int64) throws -> Data {
        guard let reader else { throw failure ?? MediaStreamError.cancelled }
        try reader.seek(toOffset: UInt64(offset))
        let data = try reader.read(upToCount: Int(count)) ?? Data()
        guard data.count == Int(count) else {
            throw MediaStreamError.shortRead(expected: Int(count), got: data.count)
        }
        return data
    }

    /// Returns once the download has decrypted through `end`, or throws what stopped it.
    private func waitUntil(_ end: Int64) async throws {
        if available >= end { return }
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append((end, continuation))
        }
    }

    private func wake() {
        let ready = waiters.filter { $0.end <= available }
        waiters.removeAll { $0.end <= available }
        ready.forEach { $0.continuation.resume() }
        if downloaded {
            // Nothing more is coming: a wait past the end can never be met.
            let rest = waiters
            waiters.removeAll()
            rest.forEach { $0.continuation.resume(throwing: MediaStreamError.shortRead(expected: 0, got: 0)) }
        }
    }

    private func fail(_ error: Error) {
        failure = error
        let rest = waiters
        waiters.removeAll()
        rest.forEach { $0.continuation.resume(throwing: error) }
    }

    // MARK: - Ending

    /// Stops the download, fails anything still waiting, and deletes the decrypted file.
    func close() {
        task?.cancel()
        if failure == nil { fail(MediaStreamError.cancelled) }
        try? writer?.close()
        try? reader?.close()
        writer = nil
        reader = nil
        try? FileManager.default.removeItem(at: fileURL)
    }
}
