import XCTest
import Sodium
import NeutrinoCore
import NeutrinoAuth
import NeutrinoCrypto
@testable import NeutrinoDrive

// MARK: - Helpers

/// Stores a syntactically-valid (32-byte) X25519-shaped public key plus placeholder
/// private-key/version/access-token entries, so `SharedStorage.hasStoredKeys()` and the
/// `crypto_box_seal` step succeed. `crypto_box_seal` only requires the recipient key to be 32
/// raw bytes — it does not verify the key belongs to a real pair — so this exercises the full
/// encryption pipeline without a real device key.
private func seedKeysAndToken() {
    let pubKeyBytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    let pubKeyB64URL = pubKeyBytes.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    KeychainService.save(pubKeyB64URL, forKey: SharedStorage.Keys.publicKey)
    KeychainService.save("unused-private-key", forKey: SharedStorage.Keys.privateKey)
    KeychainService.save("1", forKey: SharedStorage.Keys.keyVersion)
    KeychainService.save(TestJWT.make(), forKey: SharedStorage.Keys.accessToken)
}

private func clearKeysAndToken() {
    KeychainService.delete(forKey: SharedStorage.Keys.publicKey)
    KeychainService.delete(forKey: SharedStorage.Keys.privateKey)
    KeychainService.delete(forKey: SharedStorage.Keys.keyVersion)
    KeychainService.delete(forKey: SharedStorage.Keys.accessToken)
}

private func uploadResponseJSON(id: String = "server-id", name: String = "f.txt",
                                importSource: String? = nil, folderID: String? = nil) -> Data {
    var json: [String: Any] = [
        "id": id,
        "name": name,
        "size_bytes": 123,
        "mime_type": "text/plain",
        "updated_at": "2024-01-01T00:00:00",
    ]
    if let importSource { json["importSource"] = importSource }
    if let folderID { json["folder_id"] = folderID }
    return try! JSONSerialization.data(withJSONObject: json)
}

private func okResponse(_ request: URLRequest, status: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
}

// MARK: - E2EEUploaderTests

/// Covers the E2EE pipeline after it was lifted out of `UploadService` so the share extension
/// could compile the same source file. `UploadServiceTests` remains the regression net for the
/// wrapper's published UI state; this file covers the protocol itself.
final class E2EEUploaderTests: XCTestCase {

    override func tearDown() {
        MockURLProtocol.reset()
        DeviceKeyCheck.forget()
        clearKeysAndToken()
        super.tearDown()
    }

    private func makeSUT(pendingKeys: PendingUploadKeyStore? = nil) -> E2EEUploader {
        E2EEUploader(transferService: BackgroundTransferService(session: MockURLProtocol.makeSession()),
                     pendingKeys: pendingKeys ?? makePendingKeyStore())
    }

    /// A scratch store per test — the shared one lives in the App Group container and would
    /// leak records between tests and, worse, into the simulator's real app state.
    private func makePendingKeyStore() -> PendingUploadKeyStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return PendingUploadKeyStore(fileURL: url)
    }

    // MARK: - Photos that are uploaded already (neutrino_photos_ios_mobile#36)

    func test_aPhotoSyncedByNeutrinoPhotosIsFoundBeforeItIsSent() async throws {
        seedKeysAndToken()
        let sut = makeSUT()
        var answer = (200, #"{"files":[{"importSource":"photo-sync:a","fileId":"f1","trashed":true}]}"#)
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/drive/imported-files/find")
            return (okResponse(request, status: answer.0), Data(answer.1.utf8))
        }

        let found = try await sut.uploadedElsewhere(uploadID: "photo-sync:a")
        XCTAssertEqual(found?.id, "f1")
        XCTAssertEqual(found?.isTrashed, true)
        XCTAssertEqual(found?.importSource, "photo-sync:a")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(MockURLProtocol.lastRequestBody)) as? [String: [String]]
        XCTAssertEqual(body, ["importSources": ["photo-sync:a"]])

        // Not there, or a server too old to be asked: it is uploaded.
        for (status, json) in [(200, #"{"files":[]}"#), (404, "")] {
            answer = (status, json)
            let submission = await PhotoSyncRules.submission { try await sut.uploadedElsewhere(uploadID: "photo-sync:a") }
            XCTAssertNil(submission)
        }
        // No answer: tried again later, rather than sent and perhaps doubled.
        answer = (500, "")
        let submission = await PhotoSyncRules.submission { try await sut.uploadedElsewhere(uploadID: "photo-sync:a") }
        do {
            _ = try await XCTUnwrap(submission)()
            XCTFail("expected a failure")
        } catch UploadError.serverError(statusCode: 500) {}
    }

    // MARK: - Multipart body shape
    //
    // The server contract is positional and stringly-typed, so these assertions are the only
    // thing standing between a refactor and a silently malformed upload.

    private func decodedBody(encryptedData: Data = Data("cipher".utf8),
                             fileName: String = "note.txt",
                             mimeType: String = "text/plain",
                             parentFolderID: String? = nil,
                             encryptedMetadata: String = "meta",
                             thumbnailBase64: String? = nil) -> String {
        let body = E2EEUploader.buildMultipartBody(
            encryptedData: encryptedData, fileName: fileName, mimeType: mimeType,
            parentFolderID: parentFolderID, encryptedMetadata: encryptedMetadata,
            thumbnailBase64: thumbnailBase64, boundary: "BOUNDARY"
        )
        return String(decoding: body, as: UTF8.self)
    }

    func test_multipartBody_includesEncryptedMetadataPart() {
        XCTAssertTrue(decodedBody().contains(#"name="encrypted_metadata""#))
    }

    func test_multipartBody_carriesTheEncryptedMetadataValue() {
        XCTAssertTrue(decodedBody(encryptedMetadata: "SEALED-META").contains("SEALED-META"))
    }

    func test_multipartBody_omitsFolderIdPart_whenUploadingToRoot() {
        XCTAssertFalse(decodedBody(parentFolderID: nil).contains(#"name="folder_id""#))
    }

    func test_multipartBody_includesFolderIdPart_whenUploadingToAFolder() {
        let body = decodedBody(parentFolderID: "folder-123")
        XCTAssertTrue(body.contains(#"name="folder_id""#))
        XCTAssertTrue(body.contains("folder-123"))
    }

    func test_multipartBody_setsPlaintextMimeTypeOnTheFilePart() {
        // The server stores this value directly; the same MIME type is also inside the
        // encrypted metadata for E2EE clients.
        XCTAssertTrue(decodedBody(mimeType: "image/heic").contains("Content-Type: image/heic"))
    }

    func test_multipartBody_setsTheFilenameOnTheFilePart() {
        XCTAssertTrue(decodedBody(fileName: "holiday.jpg").contains(#"filename="holiday.jpg""#))
    }

    func test_multipartBody_carriesTheCiphertextVerbatim() {
        let ciphertext = Data([0x00, 0xFF, 0x10, 0x42])
        let body = E2EEUploader.buildMultipartBody(
            encryptedData: ciphertext, fileName: "a", mimeType: "application/octet-stream",
            parentFolderID: nil, encryptedMetadata: "m", thumbnailBase64: nil, boundary: "B"
        )
        XCTAssertTrue(body.range(of: ciphertext) != nil)
    }

    func test_multipartBody_isTerminatedWithTheClosingBoundary() {
        XCTAssertTrue(decodedBody().hasSuffix("--BOUNDARY--\r\n"))
    }

    // MARK: - Cover thumbnail part

    func test_multipartBody_omitsThumbnailPart_whenThereIsNoThumbnail() {
        XCTAssertFalse(decodedBody(thumbnailBase64: nil).contains(#"name="thumbnail_b64""#))
    }

    func test_multipartBody_carriesTheThumbnailValue() {
        let body = decodedBody(thumbnailBase64: "QkFTRTY0LUpQRUc=")
        XCTAssertTrue(body.contains(#"name="thumbnail_b64""#))
        XCTAssertTrue(body.contains("QkFTRTY0LUpQRUc="))
    }

    func test_multipartBody_sendsTheThumbnailBeforeTheFilePart() throws {
        // Not a style preference. The server returns the moment it has consumed the file part,
        // so a thumbnail sent after the blob is silently never read and the file gets no cover.
        let body = decodedBody(thumbnailBase64: "THUMB")
        let thumbnailAt = try XCTUnwrap(body.range(of: #"name="thumbnail_b64""#))
        let fileAt = try XCTUnwrap(body.range(of: #"name="file""#))
        XCTAssertTrue(thumbnailAt.lowerBound < fileAt.lowerBound)
    }

    func test_upload_sendsACoverThumbnail_forAnImageUpload() async throws {
        seedKeysAndToken()
        var uploadBody: Data?
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: makeTestPNG(width: 900, height: 600),
                                       fileName: "holiday.png", mimeType: "image/png",
                                       parentFolderID: nil)

        let body = String(decoding: try XCTUnwrap(uploadBody), as: UTF8.self)
        XCTAssertTrue(body.contains(#"name="thumbnail_b64""#),
                      "An image upload with no thumbnail leaves the file with a blank tile")
    }

    func test_upload_sendsNoThumbnail_forANonImageUpload() async throws {
        seedKeysAndToken()
        var uploadBody: Data?
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: Data("plain text".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        let body = String(decoding: try XCTUnwrap(uploadBody), as: UTF8.self)
        XCTAssertFalse(body.contains(#"name="thumbnail_b64""#))
    }

    func test_upload_prefersACoverTheCallerSupplied_overDerivingOne() async throws {
        // Photo sync supplies one for videos because it already holds the clip on disk. A derived
        // cover winning here would make that saving pointless and re-spill the whole file.
        seedKeysAndToken()
        var uploadBody: Data?
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: makeTestPNG(width: 900, height: 600),
                                       fileName: "holiday.png", mimeType: "image/png",
                                       parentFolderID: nil,
                                       thumbnailBase64: Data("caller's cover".utf8).base64EncodedString())

        let body = String(decoding: try XCTUnwrap(uploadBody), as: UTF8.self)
        let field = try XCTUnwrap(body.components(separatedBy: "name=\"thumbnail_b64\"\r\n\r\n").last?
            .components(separatedBy: "\r\n").first)
        let sent = try XCTUnwrap(Data(base64Encoded: field))
        // Sealed with the file's key (neutrino#383), which adds the same number of bytes to any cover.
        XCTAssertTrue(SealedThumbnail.isSealed(sent))
        let overhead = try SealedThumbnail.seal(Data(), dek: DriveFileCrypto.newDEK()).count
        XCTAssertEqual(sent.count - overhead, "caller's cover".utf8.count)
    }

    func test_upload_sendsACoverThumbnail_forAVideoUpload() async throws {
        seedKeysAndToken()
        let videoURL = try await makeTestVideo(frames: 30)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        var uploadBody: Data?
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: try Data(contentsOf: videoURL), fileName: "clip.mov",
                                       mimeType: "video/quicktime", parentFolderID: nil)

        let body = String(decoding: try XCTUnwrap(uploadBody), as: UTF8.self)
        XCTAssertTrue(body.contains(#"name="thumbnail_b64""#),
                      "A video upload with no poster frame leaves the clip with a blank tile")
    }

    func test_upload_stillSucceeds_whenTheImageCannotBeDecoded() async throws {
        // A thumbnail is a nicety; nothing about failing to make one may cost the user the
        // upload itself.
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                return (okResponse(request), uploadResponseJSON(id: "still-uploaded"))
            }
            return (okResponse(request), Data())
        }

        let result = try await makeSUT().upload(data: Data("not really a jpeg".utf8),
                                                fileName: "broken.jpg", mimeType: "image/jpeg",
                                                parentFolderID: nil)

        XCTAssertEqual(result.id, "still-uploaded")
    }

    // MARK: - Preconditions

    func test_upload_throwsNoEncryptionKey_whenKeysAbsent() async {
        clearKeysAndToken()
        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.noEncryptionKey")
        } catch let error as UploadError {
            guard case .noEncryptionKey = error else {
                return XCTFail("Unexpected UploadError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func test_upload_throwsNotAuthenticated_whenTokenAbsentButKeysPresent() async {
        seedKeysAndToken()
        KeychainService.delete(forKey: SharedStorage.Keys.accessToken)

        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.notAuthenticated")
        } catch let error as UploadError {
            guard case .notAuthenticated = error else {
                return XCTFail("Unexpected UploadError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - Device key check

    private func publishedKeyJSON(_ publicKey: String, version: Int) -> Data {
        try! JSONSerialization.data(withJSONObject: ["userId": "test-user",
                                                     "publicKey": publicKey,
                                                     "version": version])
    }

    func test_upload_refusesToSeal_whenTheDeviceKeyIsNotTheAccountsKey() async {
        seedKeysAndToken()
        MockURLProtocol.answersPublishedKeyWithStoredKey = false
        var posted = false
        let otherKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/public-key") == true {
                return (okResponse(request), self.publishedKeyJSON(otherKey, version: 1))
            }
            posted = true
            return (okResponse(request), uploadResponseJSON())
        }

        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.staleEncryptionKey")
        } catch let error as UploadError {
            guard case .staleEncryptionKey = error else {
                return XCTFail("Unexpected UploadError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertFalse(posted, "A file sealed to a key the account does not publish opens on this device only")
    }

    func test_upload_refusesToSeal_whenTheAccountPublishesNoKey() async {
        seedKeysAndToken()
        MockURLProtocol.answersPublishedKeyWithStoredKey = false
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/public-key") == true {
                return (okResponse(request, status: 404), Data())
            }
            return (okResponse(request), uploadResponseJSON())
        }

        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.staleEncryptionKey")
        } catch UploadError.staleEncryptionKey {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test_upload_filesTheKeyUnderThePublishedVersion_notTheKeychainsNumber() async throws {
        seedKeysAndToken()
        // The Keychain says v1 — the number the vault-unlock bug used to store — and the account
        // calls the same key v3. The ref must say 3.
        let stored = try XCTUnwrap(KeychainService.load(forKey: SharedStorage.Keys.publicKey))
        MockURLProtocol.answersPublishedKeyWithStoredKey = false
        var keyBody: Data?
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/public-key") {
                return (okResponse(request), self.publishedKeyJSON(stored, version: 3))
            }
            if path.hasSuffix("/upload") {
                return (okResponse(request), uploadResponseJSON(id: "file-3"))
            }
            if path.hasSuffix("/file-3/key") { keyBody = request.httpBody ?? MockURLProtocol.lastRequestBody }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(keyBody)) as? [String: Any])
        XCTAssertEqual(json["keyVersion"] as? Int, 3)
    }

    /// After an upload into a folder, the DEK goes to everyone the folder's `key-recipients`
    /// names — here a personal access token's agent (wcherry/neutrino#361) — sealed so they open
    /// exactly the key the owner's copy holds.
    func test_upload_sealsTheKeyToTheFoldersRecipients() async throws {
        let sodium = Sodium()
        let me = try XCTUnwrap(sodium.box.keyPair())
        let agent = try XCTUnwrap(sodium.box.keyPair())
        let b64 = { (b: Bytes) in sodium.utils.bin2base64(b, variant: .URLSAFE_NO_PADDING)! }
        KeychainService.save(b64(me.publicKey), forKey: SharedStorage.Keys.publicKey)
        KeychainService.save(b64(me.secretKey), forKey: SharedStorage.Keys.privateKey)
        KeychainService.save("1", forKey: SharedStorage.Keys.keyVersion)
        KeychainService.save(TestJWT.make(), forKey: SharedStorage.Keys.accessToken)
        await FolderKeyRecipients.clearCache()

        var ownerBody: Data?
        var agentBody: Data?
        let recipients = #"{"recipients":[{"recipientId":"pat:t1","kind":"agent","publicKey":"\#(b64(agent.publicKey))","keyVersion":1}]}"#
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/upload") {
                return (okResponse(request), uploadResponseJSON(id: "file-9", folderID: "reports"))
            }
            if path.hasSuffix("/folders/reports/key-recipients") {
                return (okResponse(request), Data(recipients.utf8))
            }
            if path.hasSuffix("/file-9/key") { ownerBody = request.httpBody ?? MockURLProtocol.lastRequestBody }
            if path.hasSuffix("/file-9/key/share") { agentBody = request.httpBody ?? MockURLProtocol.lastRequestBody }
            return (okResponse(request), Data("{}".utf8))
        }

        _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: "reports")

        let share = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(agentBody)) as? [String: Any])
        XCTAssertEqual(share["recipientId"] as? String, "pat:t1")
        let owner = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(ownerBody)) as? [String: Any])
        let ownerDEK = try DriveFileCrypto.openDEK(try XCTUnwrap(owner["encryptedFileKey"] as? String),
                                                   publicKey: me.publicKey, secretKey: me.secretKey)
        let agentDEK = try DriveFileCrypto.openDEK(try XCTUnwrap(share["encryptedFileKey"] as? String),
                                                   publicKey: agent.publicKey, secretKey: agent.secretKey)
        XCTAssertEqual(agentDEK, ownerDEK)
    }

    func test_userID_isReadFromTheTokensSubClaim() {
        XCTAssertEqual(E2EEUploader.userID(fromAccessToken: TestJWT.make(sub: "u-42")), "u-42")
        XCTAssertNil(E2EEUploader.userID(fromAccessToken: "not-a-jwt"))
    }

    // MARK: - Round trip

    func test_upload_postsCiphertext_neverThePlaintext() async throws {
        seedKeysAndToken()
        let plaintext = Data("SECRET-SENTINEL-VALUE".utf8)
        var uploadBody: Data?

        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: plaintext, fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        let body = try XCTUnwrap(uploadBody)
        XCTAssertNil(body.range(of: plaintext),
                     "The plaintext must never appear in the request body — that is the entire E2EE guarantee")
    }

    func test_upload_storesTheSealedKeyWithAPutToTheKeyEndpoint() async throws {
        seedKeysAndToken()
        var keyRequestMethods: [String: String] = [:]

        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            keyRequestMethods[path] = request.httpMethod
            if path.hasSuffix("/upload") {
                return (okResponse(request), uploadResponseJSON(id: "file-77"))
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        XCTAssertEqual(keyRequestMethods["/api/v1/drive/files/file-77/key"], "PUT")
    }

    // MARK: - Self-contained uploads (issue #38)
    //
    // The sealed key and the file's dates ride in the upload body, so a transfer that finishes
    // while the app is suspended leaves a whole file with nothing left to send.

    func test_multipartBody_carriesTheSealedKeyAndItsVersion_beforeTheFilePart() throws {
        let body = String(decoding: E2EEUploader.buildMultipartBody(
            encryptedData: Data("c".utf8), fileName: "a", mimeType: "image/heic",
            parentFolderID: nil, encryptedMetadata: "m", thumbnailBase64: nil,
            sealedFileKey: ("SEALED-DEK", 3), boundary: "B"
        ), as: UTF8.self)

        XCTAssertTrue(body.contains("name=\"encrypted_file_key\"\r\n\r\nSEALED-DEK\r\n"))
        XCTAssertTrue(body.contains("name=\"key_version\"\r\n\r\n3\r\n"))
        let keyAt = try XCTUnwrap(body.range(of: #"name="encrypted_file_key""#))
        let fileAt = try XCTUnwrap(body.range(of: #"name="file""#))
        XCTAssertTrue(keyAt.lowerBound < fileAt.lowerBound,
                      "The server stops reading at the file part; anything after it is lost")
    }

    func test_multipartBody_carriesTheDatesAsUTCAndTheProvenance() {
        let metadata = DriveImportMetadata(
            createdAt: Date(timeIntervalSince1970: 1_562_198_400),   // 2019-07-04T00:00:00Z
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),   // 2023-11-14T22:13:20Z
            importSource: "photo-sync:ABC"
        )
        let body = String(decoding: E2EEUploader.buildMultipartBody(
            encryptedData: Data("c".utf8), fileName: "a", mimeType: "image/heic",
            parentFolderID: nil, encryptedMetadata: "m", thumbnailBase64: nil,
            importMetadata: metadata, boundary: "B"
        ), as: UTF8.self)

        XCTAssertTrue(body.contains("name=\"created_at\"\r\n\r\n2019-07-04T00:00:00Z\r\n"))
        XCTAssertTrue(body.contains("name=\"updated_at\"\r\n\r\n2023-11-14T22:13:20Z\r\n"))
        XCTAssertTrue(body.contains("name=\"import_source\"\r\n\r\nphoto-sync:ABC\r\n"))
    }

    func test_multipartBody_omitsTheDates_whenThereAreNone() {
        XCTAssertFalse(decodedBody().contains(#"name="created_at""#))
        XCTAssertFalse(decodedBody().contains(#"name="import_source""#))
    }

    func test_upload_sendsTheSealedKeyInTheBody_underThePublishedVersion() async throws {
        seedKeysAndToken()
        var uploadBody: Data?
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                uploadBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        let body = String(decoding: try XCTUnwrap(uploadBody), as: UTF8.self)
        XCTAssertTrue(body.contains(#"name="encrypted_file_key""#))
        XCTAssertTrue(body.contains("name=\"key_version\"\r\n\r\n1\r\n"))
    }

    /// A server that echoes the provenance read the extra fields and committed the key with the
    /// file. A `PUT` after that is a request the app would have to stay awake for, for nothing.
    func test_submit_sendsNoKeyPut_whenTheServerStoredTheKeyWithTheUpload() async throws {
        seedKeysAndToken()
        var paths: [String] = []
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            paths.append(path)
            if path.hasSuffix("/upload") {
                return (okResponse(request), uploadResponseJSON(id: "file-9", importSource: "photo-sync:A"))
            }
            return (okResponse(request), Data())
        }
        let pendingKeys = makePendingKeyStore()
        let sut = makeSUT(pendingKeys: pendingKeys)

        let prepared = try await sut.prepare(
            data: Data("x".utf8), fileName: "a.jpg", mimeType: "image/jpeg", parentFolderID: nil,
            uploadID: "photo-sync:A",
            importMetadata: DriveImportMetadata(createdAt: Date(), updatedAt: Date(),
                                                importSource: "photo-sync:A")
        )
        let result = try await sut.submit(prepared)

        XCTAssertEqual(result.importSource, "photo-sync:A")
        XCTAssertFalse(paths.contains("/api/v1/drive/files/file-9/key"))
        XCTAssertNil(pendingKeys.key(forUploadID: "photo-sync:A"),
                     "The key is on the server; the local copy has nothing left to protect")
    }

    /// An older server ignores fields it does not know, the key among them. Without the `PUT`
    /// the file would exist with nothing that can open it.
    func test_submit_stillPutsTheKey_whenTheServerDidNotEchoTheProvenance() async throws {
        seedKeysAndToken()
        var keyPut = false
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/upload") { return (okResponse(request), uploadResponseJSON(id: "file-9")) }
            if path == "/api/v1/drive/files/file-9/key", request.httpMethod == "PUT" { keyPut = true }
            return (okResponse(request), Data())
        }
        let sut = makeSUT()

        let prepared = try await sut.prepare(
            data: Data("x".utf8), fileName: "a.jpg", mimeType: "image/jpeg", parentFolderID: nil,
            uploadID: "photo-sync:A",
            importMetadata: DriveImportMetadata(createdAt: Date(), updatedAt: Date(),
                                                importSource: "photo-sync:A")
        )
        _ = try await sut.submit(prepared)

        XCTAssertTrue(keyPut)
    }

    func test_prepare_keepsAWiFiOnlyRequestOffExpensiveNetworks() async throws {
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in (okResponse(request), Data()) }

        let prepared = try await makeSUT().prepare(
            data: Data("x".utf8), fileName: "a.jpg", mimeType: "image/jpeg", parentFolderID: nil,
            allowsExpensiveNetworkAccess: false
        )
        defer { try? FileManager.default.removeItem(at: prepared.bodyFileURL) }

        XCTAssertFalse(prepared.request.allowsExpensiveNetworkAccess)
        XCTAssertFalse(prepared.request.allowsConstrainedNetworkAccess)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.bodyFileURL.path),
                      "Preparing writes the body; only submitting sends it")
    }

    func test_upload_returnsTheServersMetadata() async throws {
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                return (okResponse(request), uploadResponseJSON(id: "abc", name: "renamed.txt"))
            }
            return (okResponse(request), Data())
        }

        let result = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                                mimeType: "text/plain", parentFolderID: nil)

        XCTAssertEqual(result.id, "abc")
        XCTAssertEqual(result.name, "renamed.txt")
        XCTAssertEqual(result.sizeBytes, 123)
    }

    func test_upload_throwsServerError_withTheStatusCode() async {
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in (okResponse(request, status: 507), Data()) }

        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.serverError")
        } catch let error as UploadError {
            guard case .serverError(let code) = error else {
                return XCTFail("Unexpected UploadError: \(error)")
            }
            // PhotoSyncService distinguishes permanent from retryable failures by this code.
            XCTAssertEqual(code, 507)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func test_upload_throwsNetworkError_whenTheTransferFails() async {
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }

        do {
            _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                           mimeType: "text/plain", parentFolderID: nil)
            XCTFail("Expected UploadError.networkError")
        } catch let error as UploadError {
            guard case .networkError = error else {
                return XCTFail("Unexpected UploadError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func test_upload_doesNotLeaveTheMultipartBodyFileOnDisk() async throws {
        // The body file holds ciphertext of user data; leaking one per upload into tmp would be
        // both a disk leak and an unnecessary artefact to leave lying around.
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                return (okResponse(request), uploadResponseJSON())
            }
            return (okResponse(request), Data())
        }

        let tmp = FileManager.default.temporaryDirectory
        let before = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path))?
            .filter { $0.hasPrefix("nd-upload-") }.count ?? 0

        _ = try await makeSUT().upload(data: Data("x".utf8), fileName: "a.txt",
                                       mimeType: "text/plain", parentFolderID: nil)

        let after = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path))?
            .filter { $0.hasPrefix("nd-upload-") }.count ?? 0
        XCTAssertEqual(after, before)
    }

    // MARK: - The sealed key outliving the process (issue #33)
    //
    // An upload commits in two steps on two sessions: the blob on the *background* session,
    // which survives suspension by design, and the sealed DEK on the *foreground* one, which
    // does not. Suspended between them the blob commits, the row declares itself encrypted,
    // and the DEK — held only in memory until now — goes away with the process. The file is
    // then undecryptable by every client, forever, with no error shown at the time.

    func test_upload_recordsTheSealedKeyBeforeThePlaintextIsEverPosted() async throws {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        var recordAtPostTime: PendingUploadKey?

        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("/upload") == true {
                // Read the store from inside the request, which is the only moment that
                // proves the record predates the bytes rather than following them.
                recordAtPostTime = store.key(forUploadID: "upload-A")
                return (okResponse(request), uploadResponseJSON(id: "file-77"))
            }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        XCTAssertNotNil(recordAtPostTime,
                        "Nothing persists the DEK if the record is written after the blob")
        XCTAssertFalse(recordAtPostTime?.sealedFileKey.isEmpty ?? true)
        XCTAssertNil(recordAtPostTime?.fileID, "The blob has not been acknowledged yet")
    }

    func test_upload_clearsTheRecord_onceTheKeyIsStored() async throws {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        MockURLProtocol.requestHandler = { request in
            request.url?.path.hasSuffix("/upload") == true
                ? (okResponse(request), uploadResponseJSON(id: "file-77"))
                : (okResponse(request), Data())
        }

        _ = try await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        XCTAssertTrue(store.all().isEmpty, "Both halves are on the server; nothing left to protect")
    }

    /// The failure the issue is actually about. The `PUT` is the half that cannot survive
    /// suspension, so this is the state a killed process leaves behind.
    func test_upload_keepsTheRecordWithTheFileID_whenTheKeyPutFails() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/upload") { return (okResponse(request), uploadResponseJSON(id: "file-77")) }
            if path.hasSuffix("/key")    { return (okResponse(request, status: 503), Data()) }
            return (okResponse(request), Data())
        }

        _ = try? await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        let record = store.key(forUploadID: "upload-A")
        XCTAssertEqual(record?.fileID, "file-77",
                       "Without the file id there is nothing to attach the recovered key to")
        XCTAssertFalse(record?.sealedFileKey.isEmpty ?? true)
    }

    // MARK: - Resuming

    /// A retry of an upload whose blob already committed must not post the bytes again: that
    /// leaves the first file unreadable *and* creates a duplicate.
    func test_upload_withACommittedRecord_postsNoBlobAndStoresTheStoredKey() async throws {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "EARLIER-SEALED-KEY",
                                      keyVersion: 4, fileName: "a.txt", fileID: "file-77",
                                      createdAt: Date()))

        var paths: [String] = []
        var keyBody: Data?
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            paths.append(path)
            if path.hasSuffix("/key") {
                keyBody = MockURLProtocol.lastRequestBody
                return (okResponse(request), Data())
            }
            return (okResponse(request), uploadResponseJSON(id: "file-77", name: "a.txt"))
        }

        let result = try await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        XCTAssertFalse(paths.contains { $0.hasSuffix("/upload") },
                       "Re-posting a committed blob duplicates the file")
        XCTAssertTrue(paths.contains("/api/v1/drive/files/file-77/key"))
        let sent = String(decoding: try XCTUnwrap(keyBody), as: UTF8.self)
        XCTAssertTrue(sent.contains("EARLIER-SEALED-KEY"),
                      "The stored key is the only one that opens the ciphertext already on the server")
        XCTAssertTrue(sent.contains("\"keyVersion\":4"),
                      "A resumed upload files its key under the version it was sealed to, not today's")
        XCTAssertEqual(result.id, "file-77")
    }

    func test_upload_clearsTheRecord_afterResumingSuccessfully() async throws {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "EARLIER",
                                      keyVersion: 1, fileName: "a.txt", fileID: "file-77",
                                      createdAt: Date()))
        MockURLProtocol.requestHandler = { request in (okResponse(request), uploadResponseJSON(id: "file-77")) }

        _ = try await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        XCTAssertTrue(store.all().isEmpty)
    }

    /// The test fixture stores a public key with no matching private key, so a stored sealed
    /// DEK cannot be opened — which is also what a real rotation that retired the key version
    /// looks like. The upload has to re-key rather than reuse something it cannot read.
    func test_upload_withAnUnopenableRecordAndNoCommittedBlob_reKeysAndReposts() async throws {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "UNOPENABLE",
                                      keyVersion: 1, fileName: "a.txt", fileID: nil,
                                      createdAt: Date()))
        var keyBody: Data?
        var postedBlob = false
        MockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/upload") {
                postedBlob = true
                return (okResponse(request), uploadResponseJSON(id: "file-77"))
            }
            if path.hasSuffix("/key") { keyBody = MockURLProtocol.lastRequestBody }
            return (okResponse(request), Data())
        }

        _ = try await makeSUT(pendingKeys: store).upload(
            data: Data("x".utf8), fileName: "a.txt", mimeType: "text/plain",
            parentFolderID: nil, uploadID: "upload-A"
        )

        XCTAssertTrue(postedBlob, "Nothing had committed, so the ciphertext still has to go")
        let sent = String(decoding: try XCTUnwrap(keyBody), as: UTF8.self)
        XCTAssertFalse(sent.contains("UNOPENABLE"),
                       "Storing a key that cannot open the ciphertext just sent is the bug, not the fix")
    }

    // MARK: - Reconciliation

    func test_reconcilePendingKeys_storesTheKeyForACommittedBlob_andClearsTheRecord() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "SEALED",
                                      keyVersion: 2, fileName: "a.txt", fileID: "file-77",
                                      createdAt: Date()))
        var paths: [String] = []
        MockURLProtocol.requestHandler = { request in
            paths.append(request.url?.path ?? "")
            return (okResponse(request), Data())
        }

        await makeSUT(pendingKeys: store).reconcilePendingKeys()

        XCTAssertEqual(paths, ["/api/v1/drive/files/file-77/key"])
        XCTAssertTrue(store.all().isEmpty)
    }

    func test_reconcilePendingKeys_keepsTheRecord_whenTheServerIsStillUnreachable() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "SEALED",
                                      keyVersion: 1, fileName: "a.txt", fileID: "file-77",
                                      createdAt: Date()))
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }

        await makeSUT(pendingKeys: store).reconcilePendingKeys()

        XCTAssertEqual(store.all().count, 1, "The next launch has to be able to try again")
    }

    /// A file that has been trashed and emptied cannot be given a key, and retrying forever
    /// would mean the record never goes away.
    func test_reconcilePendingKeys_dropsTheRecord_whenTheFileIsGone() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "SEALED",
                                      keyVersion: 1, fileName: "a.txt", fileID: "file-77",
                                      createdAt: Date()))
        MockURLProtocol.requestHandler = { request in (okResponse(request, status: 404), Data()) }

        await makeSUT(pendingKeys: store).reconcilePendingKeys()

        XCTAssertTrue(store.all().isEmpty)
    }

    func test_reconcilePendingKeys_ignoresARecordWhoseBlobNeverCommitted() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "SEALED",
                                      keyVersion: 1, fileName: "a.txt", fileID: nil,
                                      createdAt: Date()))
        MockURLProtocol.requestHandler = { request in
            XCTFail("There is no file to attach a key to")
            return (okResponse(request), Data())
        }

        await makeSUT(pendingKeys: store).reconcilePendingKeys()

        XCTAssertEqual(store.all().count, 1, "Kept until the TTL, in case the blob did commit")
    }

    func test_reconcilePendingKeys_prunesAnAbandonedRecord() async {
        seedKeysAndToken()
        let store = makePendingKeyStore()
        store.record(PendingUploadKey(uploadID: "upload-A", sealedFileKey: "SEALED",
                                      keyVersion: 1, fileName: "a.txt", fileID: nil,
                                      createdAt: Date(timeIntervalSince1970: 0)))
        MockURLProtocol.requestHandler = { request in (okResponse(request), Data()) }

        await makeSUT(pendingKeys: store).reconcilePendingKeys(
            now: Date(timeIntervalSince1970: PendingUploadKeyStore.abandonedRecordTTL + 1)
        )

        XCTAssertTrue(store.all().isEmpty)
    }

    func test_reconcilePendingKeys_doesNothing_whenThereIsNothingPending() async {
        seedKeysAndToken()
        MockURLProtocol.requestHandler = { request in
            XCTFail("No pending keys means no requests")
            return (okResponse(request), Data())
        }

        await makeSUT().reconcilePendingKeys()
    }

    // MARK: - Shared storage aliases
    //
    // The extraction moved these constants out of AuthService/KeyImportService. If an alias
    // ever drifts, every stored credential silently becomes unreadable.

    func test_authServiceKeys_stillResolveToTheSharedStorageValues() {
        XCTAssertEqual(AuthService.accessTokenKey, SharedStorage.Keys.accessToken)
        XCTAssertEqual(AuthService.refreshTokenKey, SharedStorage.Keys.refreshToken)
        XCTAssertEqual(AuthService.serverHostKey, SharedStorage.Keys.serverHost)
        XCTAssertEqual(AuthService.defaultHost, SharedStorage.defaultHost)
    }

    func test_keyImportServiceKeys_stillResolveToTheSharedStorageValues() {
        XCTAssertEqual(KeyImportService.publicKeyKeychainKey, SharedStorage.Keys.publicKey)
        XCTAssertEqual(KeyImportService.privateKeyKeychainKey, SharedStorage.Keys.privateKey)
        XCTAssertEqual(KeyImportService.keyVersionKeychainKey, SharedStorage.Keys.keyVersion)
    }

    func test_sharedStorageKeys_matchTheOriginalStringLiterals() {
        // The literals users' existing Keychain items are already filed under. Changing any of
        // these is a silent data-loss migration.
        XCTAssertEqual(SharedStorage.Keys.accessToken, "nd.access_token")
        XCTAssertEqual(SharedStorage.Keys.refreshToken, "nd.refresh_token")
        XCTAssertEqual(SharedStorage.Keys.serverHost, "nd.server_host")
        XCTAssertEqual(SharedStorage.Keys.publicKey, "nd.encryption.public_key")
        XCTAssertEqual(SharedStorage.Keys.privateKey, "nd.encryption.private_key")
        XCTAssertEqual(SharedStorage.Keys.keyVersion, "nd.encryption.key_version")
    }

    func test_serverHost_fallsBackToTheDefaultWhenUnset() {
        UserDefaults.standard.removeObject(forKey: SharedStorage.Keys.serverHost)
        SharedStorage.defaults.removeObject(forKey: SharedStorage.Keys.serverHost)
        XCTAssertEqual(SharedStorage.serverHost, SharedStorage.defaultHost)
    }

    func test_setServerHost_isVisibleToBothSuites() {
        SharedStorage.setServerHost("https://example.test")
        defer {
            UserDefaults.standard.removeObject(forKey: SharedStorage.Keys.serverHost)
            SharedStorage.defaults.removeObject(forKey: SharedStorage.Keys.serverHost)
        }
        XCTAssertEqual(SharedStorage.serverHost, "https://example.test")
        XCTAssertEqual(UserDefaults.standard.string(forKey: SharedStorage.Keys.serverHost), "https://example.test")
    }
}
