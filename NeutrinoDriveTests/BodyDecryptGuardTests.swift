import XCTest

/// Every file body is decrypted through the shared reader, `DriveFileCrypto` (neutrino#318).
///
/// Drive iOS has its own secretstream code (`SecretStreamCrypto`), which reads **v0 only**: one
/// push of the whole file. Every client has written NEB1 since #318's round 2b, so a body decrypted
/// with it fails — which is how the Files app (`E2EEDownloader`) came to be unable to open any
/// newly uploaded file while every test passed. Round 1 had the same miss in five other clients.
///
/// So this reads the app's own sources and fails on any v0-only decrypt outside the places it is
/// meant to be:
/// - `SecretStreamCrypto.swift`, which defines it;
/// - `EncryptedMediaStream.swift`, whose random-access reader is the v0 half of streaming
///   playback (a chunked body plays progressively through the shared reader instead);
/// - `SearchSnapshotCrypto.swift`: the search-index snapshot is deliberately v0 on every client
///   (spec §9), and is not a file body.
///
/// A new caller that genuinely needs one belongs in that list with a reason, not around it.
final class BodyDecryptGuardTests: XCTestCase {

    /// The v0-only entry points, and the only files allowed to use each.
    private let rules: [(pattern: String, allowedIn: Set<String>)] = [
        ("SecretStreamCrypto.decrypt(", ["SecretStreamCrypto.swift"]),
        ("crypto_secretstream_xchacha20poly1305_init_pull", ["SecretStreamCrypto.swift"]),
        ("RandomAccessReader(", ["SecretStreamCrypto.swift", "EncryptedMediaStream.swift"]),
        (".initPull(", ["SearchSnapshotCrypto.swift"]),
    ]

    /// The app's and its extensions' source folders, found from this file's path.
    private var sourceRoots: [URL] {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return ["NeutrinoDrive", "NeutrinoDriveFileProvider", "NeutrinoDriveShare", "NeutrinoDrivePhotoUpload"]
            .map { repo.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func testNoFileBodyIsDecryptedOutsideTheSharedReader() throws {
        let roots = sourceRoots
        XCTAssertFalse(roots.isEmpty, "the app's sources are not where this test expects them")
        var scanned = 0
        var offences: [String] = []
        for root in roots {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                scanned += 1
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
                for (number, line) in lines.enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") { continue }
                    for rule in rules where code.contains(rule.pattern) && !rule.allowedIn.contains(file.lastPathComponent) {
                        offences.append("\(file.lastPathComponent):\(number + 1) uses \(rule.pattern)")
                    }
                }
            }
        }
        // A scan that found nothing proves nothing.
        XCTAssertGreaterThan(scanned, 50)
        XCTAssertEqual(offences, [], "Decrypt file bodies with DriveFileCrypto, which reads NEB1, Photos-chunked and v0.")
    }
}
