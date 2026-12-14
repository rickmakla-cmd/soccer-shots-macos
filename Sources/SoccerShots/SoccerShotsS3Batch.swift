import CryptoKit
import Foundation

struct SoccerShotsS3Configuration: Equatable, Sendable {
    static let bucketKey = "SoccerShots.s3Bucket"
    static let inputPrefixKey = "SoccerShots.s3InputPrefix"
    static let resultPrefixKey = "SoccerShots.s3ResultPrefix"

    let bucket: String
    let inputPrefix: String
    let resultPrefix: String

    init?(bucket: String, inputPrefix: String, resultPrefix: String) {
        let bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputPrefix = inputPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n"))
        let resultPrefix = resultPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n"))
        let bucketCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        let prefixCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-/")
        func validPrefix(_ prefix: String) -> Bool {
            !prefix.isEmpty && prefix.unicodeScalars.allSatisfy(prefixCharacters.contains) &&
                prefix.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != "." && $0 != ".." && !$0.isEmpty }
        }
        guard (3...63).contains(bucket.count),
              bucket.first?.isLetter == true || bucket.first?.isNumber == true,
              bucket.last?.isLetter == true || bucket.last?.isNumber == true,
              bucket.unicodeScalars.allSatisfy(bucketCharacters.contains),
              !bucket.contains(".."), validPrefix(inputPrefix), validPrefix(resultPrefix),
              inputPrefix != resultPrefix,
              !inputPrefix.hasPrefix(resultPrefix + "/"), !resultPrefix.hasPrefix(inputPrefix + "/") else { return nil }
        self.bucket = bucket
        self.inputPrefix = inputPrefix
        self.resultPrefix = resultPrefix
    }

    static func load(from defaults: UserDefaults = .standard) -> SoccerShotsS3Configuration? {
        guard let bucket = defaults.string(forKey: bucketKey), !bucket.isEmpty,
              let inputPrefix = defaults.string(forKey: inputPrefixKey), !inputPrefix.isEmpty,
              let resultPrefix = defaults.string(forKey: resultPrefixKey), !resultPrefix.isEmpty else { return nil }
        return SoccerShotsS3Configuration(bucket: bucket, inputPrefix: inputPrefix, resultPrefix: resultPrefix)
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(bucket, forKey: Self.bucketKey)
        defaults.set(inputPrefix, forKey: Self.inputPrefixKey)
        defaults.set(resultPrefix, forKey: Self.resultPrefixKey)
    }
}

struct SoccerShotsBatchManifest: Codable, Sendable {
    static let currentSchema = 1
    let schemaVersion: Int
    let application: String
    let jobID: String
    let createdAt: Date
    let promptVersion: String
    let prompt: String
    let modelID: String
    let settings: [String: String]
    let items: [Item]

    struct Item: Codable, Sendable {
        let itemID: String
        let filename: String
        let originalKey: String
        let originalBytes: Int64
        let originalContentType: String
        let originalSHA256: String
        let imageKey: String
        let imageBytes: Int64
        let imageContentType: String
        let imageSHA256: String
    }
}

struct SoccerShotsBatchStatus: Codable, Sendable {
    let schemaVersion: Int
    let application: String
    let jobID: String
    let state: String
    let completed: Int
    let total: Int
    let message: String?
}

struct SoccerShotsBatchResultManifest: Codable, Sendable {
    let schemaVersion: Int
    let application: String
    let jobID: String
    let state: String
    let items: [Item]
    let errors: [String]

    struct Item: Codable, Sendable {
        let itemID: String
        let filename: String
        let sourceSHA256: String
        let resultKey: String
        let resultSHA256: String
        let resultBytes: Int64
    }
}

struct SoccerShotsBatchItemResult: Codable, Sendable {
    let schemaVersion: Int
    let application: String
    let jobID: String
    let itemID: String
    let filename: String
    let sourceSHA256: String
    let rawCompletion: String
    let inferenceSeconds: Double
}

struct SoccerShotsBatchDiagnostic: Codable, Sendable {
    let schemaVersion: Int
    let application: String
    let jobID: String
    let timestamp: Date
    let severity: String
    let phase: String
    let retry: Int?
    let message: String
}

enum SoccerShotsBatchClientError: LocalizedError {
    case invalidJob
    case verification(String)
    case incomplete(String)
    case aws(String)

    var errorDescription: String? {
        switch self {
        case .invalidJob: "Invalid SoccerShots batch identifier."
        case .verification(let name): "S3 checksum verification failed for \(name)."
        case .incomplete(let detail): "The SoccerShots batch result is incomplete: \(detail)"
        case .aws(let detail): "AWS CLI failed: \(detail)"
        }
    }
}

/// S3 transport for the existing desktop CLI role. AWS secret keys are never
/// read by SoccerShots; AWS CLI v2 supplies short-lived profile credentials.
struct SoccerShotsS3BatchClient: Sendable {
    struct UploadProgress: Sendable {
        let finished: Int
        let total: Int
        let filename: String
    }

    let profile: String
    let region: String
    let storage: SoccerShotsS3Configuration
    let parallelUploads: Int

    init(profile: String, region: String, storage: SoccerShotsS3Configuration, parallelUploads: Int = 3) {
        self.profile = profile
        self.region = region
        self.storage = storage
        self.parallelUploads = min(max(parallelUploads, 1), 4)
    }

    func submit(
        jobID: String,
        photos: [DiscoveredPhoto],
        prepare: @escaping @Sendable (DiscoveredPhoto) async throws -> Data,
        progress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> SoccerShotsBatchManifest {
        try validate(jobID)
        guard !photos.isEmpty else { throw SoccerShotsBatchClientError.incomplete("no photos were selected") }

        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("SoccerShots-\(jobID)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let totalUploads = photos.count * 2
        let counter = BatchUploadCounter()
        let items = try await withThrowingTaskGroup(of: SoccerShotsBatchManifest.Item.self) { group in
            var next = 0
            while next < min(parallelUploads, photos.count) {
                let index = next
                let photo = photos[index]
                group.addTask {
                    try await uploadItem(
                        index: index, photo: photo, jobID: jobID, staging: staging,
                        totalUploads: totalUploads, counter: counter, prepare: prepare, progress: progress
                    )
                }
                next += 1
            }
            var completed: [SoccerShotsBatchManifest.Item] = []
            while let item = try await group.next() {
                completed.append(item)
                if next < photos.count {
                    let index = next
                    let photo = photos[index]
                    group.addTask {
                        try await uploadItem(
                            index: index, photo: photo, jobID: jobID, staging: staging,
                            totalUploads: totalUploads, counter: counter, prepare: prepare, progress: progress
                        )
                    }
                    next += 1
                }
            }
            return completed.sorted { $0.itemID < $1.itemID }
        }

        let manifest = SoccerShotsBatchManifest(
            schemaVersion: SoccerShotsBatchManifest.currentSchema,
            application: "soccershots",
            jobID: jobID,
            createdAt: Date(),
            promptVersion: EvidencePrompt.version,
            prompt: EvidencePrompt.text,
            modelID: AWSEvidenceClient.modelID,
            settings: ["temperature": "0", "reasoning_effort": "none", "max_tokens": "900"],
            items: items
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let manifestURL = staging.appendingPathComponent("manifest.json")
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
        // Manifest-last is the submission boundary: the worker ignores folders without it.
        _ = try await runAWS([
            "s3", "cp", manifestURL.path,
            "s3://\(storage.bucket)/\(storage.inputPrefix)/\(jobID)/manifest.json",
            "--profile", profile, "--region", region,
            "--content-type", "application/json", "--only-show-errors"
        ])
        return manifest
    }

    private func uploadItem(
        index: Int,
        photo: DiscoveredPhoto,
        jobID: String,
        staging: URL,
        totalUploads: Int,
        counter: BatchUploadCounter,
        prepare: @Sendable (DiscoveredPhoto) async throws -> Data,
        progress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> SoccerShotsBatchManifest.Item {
        try Task.checkCancellation()
        let originalHash = try Self.sha256(file: photo.url)
        let attributes = try FileManager.default.attributesOfItem(atPath: photo.url.path)
        let originalSize = (attributes[.size] as? NSNumber)?.int64Value ?? photo.fileSize
        let itemID = String(format: "%05d-%@", index + 1, String(originalHash.prefix(16)))
        let root = "\(storage.inputPrefix)/\(jobID)"
        let originalKey = "\(root)/originals/\(itemID)-\(Self.safeFilename(photo.url.lastPathComponent))"
        let imageKey = "\(root)/prepared/\(itemID).jpg"
        try await uploadVerified(
            photo.url, key: originalKey,
            contentType: contentType(for: photo.url), size: originalSize, hash: originalHash
        )
        let first = await counter.increment()
        progress(.init(finished: first, total: totalUploads, filename: photo.url.lastPathComponent))
        let jpegData = try await prepare(photo)
        let jpegURL = staging.appendingPathComponent("\(itemID).jpg")
        try jpegData.write(to: jpegURL, options: .atomic)
        let imageHash = Self.sha256(data: jpegData)
        try await uploadVerified(
            jpegURL, key: imageKey,
            contentType: "image/jpeg", size: Int64(jpegData.count), hash: imageHash
        )
        let second = await counter.increment()
        progress(.init(finished: second, total: totalUploads, filename: photo.url.lastPathComponent))
        return SoccerShotsBatchManifest.Item(
            itemID: itemID, filename: photo.url.lastPathComponent,
            originalKey: originalKey, originalBytes: originalSize,
            originalContentType: contentType(for: photo.url), originalSHA256: originalHash,
            imageKey: imageKey, imageBytes: Int64(jpegData.count),
            imageContentType: "image/jpeg", imageSHA256: imageHash
        )
    }

    func fetchStatus(jobID: String) async throws -> SoccerShotsBatchStatus? {
        try validate(jobID)
        guard let data = try await download(key: "\(storage.resultPrefix)/\(jobID)/status.json") else { return nil }
        let value = try JSONDecoder().decode(SoccerShotsBatchStatus.self, from: data)
        guard value.schemaVersion == SoccerShotsBatchManifest.currentSchema,
              value.application == "soccershots", value.jobID == jobID else {
            throw SoccerShotsBatchClientError.incomplete("status identity did not validate")
        }
        return value
    }

    func fetchResults(jobID: String) async throws -> (SoccerShotsBatchResultManifest, [String: SoccerShotsBatchItemResult])? {
        try validate(jobID)
        guard let manifestData = try await download(key: "\(storage.resultPrefix)/\(jobID)/manifest.json") else { return nil }
        let manifest = try JSONDecoder().decode(SoccerShotsBatchResultManifest.self, from: manifestData)
        guard manifest.schemaVersion == SoccerShotsBatchManifest.currentSchema,
              manifest.application == "soccershots", manifest.jobID == jobID,
              manifest.state == "result_ready" || manifest.state == "failed" else {
            throw SoccerShotsBatchClientError.incomplete("result manifest identity or state did not validate")
        }
        let ids = manifest.items.map(\.itemID)
        guard Set(ids).count == ids.count,
              ids.allSatisfy({ $0.range(of: "^[0-9]{5}-[0-9a-f]{16}$", options: .regularExpression) != nil }) else {
            throw SoccerShotsBatchClientError.incomplete("result manifest contains duplicate or invalid photo identifiers")
        }
        let itemDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoccerShots-results-\(jobID)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: itemDirectory) }
        let itemPrefix = "\(storage.resultPrefix)/\(jobID)/items/"
        if !manifest.items.isEmpty {
            _ = try await runAWS([
                "s3", "cp", "s3://\(storage.bucket)/\(itemPrefix)", itemDirectory.path,
                "--recursive", "--profile", profile, "--region", region, "--only-show-errors"
            ])
        }
        var results: [String: SoccerShotsBatchItemResult] = [:]
        for item in manifest.items {
            guard item.resultKey == "\(itemPrefix)\(item.itemID).json",
                  let data = try? Data(contentsOf: itemDirectory.appendingPathComponent("\(item.itemID).json")),
                  Int64(data.count) == item.resultBytes,
                  Self.sha256(data: data) == item.resultSHA256 else {
                throw SoccerShotsBatchClientError.incomplete("\(item.filename) missing or failed SHA-256 verification")
            }
            let result = try JSONDecoder().decode(SoccerShotsBatchItemResult.self, from: data)
            guard result.schemaVersion == manifest.schemaVersion,
                  result.application == "soccershots", result.jobID == jobID,
                  result.itemID == item.itemID, result.filename == item.filename,
                  result.sourceSHA256 == item.sourceSHA256 else {
                throw SoccerShotsBatchClientError.incomplete("\(item.filename) result identity did not validate")
            }
            results[result.itemID] = result
        }
        return (manifest, results)
    }

    func requestAcknowledgment(jobID: String) async throws {
        try validate(jobID)
        let resultURI = "s3://\(storage.bucket)/\(storage.resultPrefix)/\(jobID)/"
        let ack = FileManager.default.temporaryDirectory.appendingPathComponent("soccershots-ack-\(jobID).json")
        defer { try? FileManager.default.removeItem(at: ack) }
        try JSONSerialization.data(withJSONObject: ["application": "soccershots", "job_id": jobID, "state": "acknowledged"])
            .write(to: ack, options: .atomic)
        _ = try await runAWS(["s3", "cp", ack.path, resultURI + "acknowledged.json", "--profile", profile, "--region", region, "--content-type", "application/json", "--only-show-errors"])
        // Wait for the worker to remove the activity-ledger entry before deleting
        // the acknowledgement and results it needs to observe.
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            try Task.checkCancellation()
            if let status = try await fetchStatus(jobID: jobID), status.state == "acknowledged" { break }
            try await Task.sleep(for: .seconds(3))
        }
        guard let finalStatus = try await fetchStatus(jobID: jobID), finalStatus.state == "acknowledged" else {
            throw SoccerShotsBatchClientError.incomplete("server did not acknowledge the local save; results were retained in S3")
        }
    }

    func uploadDiagnostic(
        jobID: String,
        severity: String,
        phase: String,
        retry: Int? = nil,
        message: String
    ) async throws {
        try validate(jobID)
        let diagnostic = SoccerShotsBatchDiagnostic(
            schemaVersion: SoccerShotsBatchManifest.currentSchema,
            application: "soccershots",
            jobID: jobID,
            timestamp: Date(),
            severity: severity,
            phase: String(phase.prefix(80)),
            retry: retry,
            message: String(message.prefix(1_200))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(diagnostic)
        let localURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoccerShots-diagnostic-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: localURL) }
        try data.write(to: localURL, options: .atomic)
        let objectKey = "\(storage.resultPrefix)/\(jobID)/client-diagnostics/\(UUID().uuidString.lowercased()).json"
        _ = try await runAWS([
            "s3", "cp", localURL.path, "s3://\(storage.bucket)/\(objectKey)",
            "--profile", profile, "--region", region,
            "--content-type", "application/json", "--only-show-errors"
        ])
    }

    func deleteAcknowledgedJobObjects(jobID: String) async throws {
        try validate(jobID)
        let resultURI = "s3://\(storage.bucket)/\(storage.resultPrefix)/\(jobID)/"
        _ = try await runAWS(["s3", "rm", "s3://\(storage.bucket)/\(storage.inputPrefix)/\(jobID)/", "--recursive", "--profile", profile, "--region", region, "--only-show-errors"])
        _ = try await runAWS([
            "s3", "rm", resultURI, "--recursive", "--exclude", "client-diagnostics/*",
            "--profile", profile, "--region", region, "--only-show-errors"
        ])
    }

    private func uploadVerified(_ file: URL, key: String, contentType: String, size: Int64, hash: String) async throws {
        if let current = try? await objectMetadata(key: key), current.length == size, current.sha256 == hash { return }
        _ = try await runAWS([
            "s3", "cp", file.path, "s3://\(storage.bucket)/\(key)",
            "--profile", profile, "--region", region,
            "--content-type", contentType, "--metadata", "sha256=\(hash)",
            "--checksum-algorithm", "SHA256", "--only-show-errors"
        ])
        guard let verified = try? await objectMetadata(key: key), verified.length == size, verified.sha256 == hash else {
            throw SoccerShotsBatchClientError.verification(file.lastPathComponent)
        }
    }

    private struct S3Head: Decodable {
        let contentLength: Int64
        let metadata: [String: String]?
        enum CodingKeys: String, CodingKey { case contentLength = "ContentLength"; case metadata = "Metadata" }
    }

    private func objectMetadata(key: String) async throws -> (length: Int64, sha256: String?) {
        let json = try await runAWS([
            "s3api", "head-object", "--bucket", storage.bucket, "--key", key,
            "--profile", profile, "--region", region, "--output", "json"
        ])
        let value = try JSONDecoder().decode(S3Head.self, from: Data(json.utf8))
        return (value.contentLength, value.metadata?["sha256"])
    }

    private func download(key: String) async throws -> Data? {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("SoccerShots-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            _ = try await runAWS(["s3", "cp", "s3://\(storage.bucket)/\(key)", path.path, "--profile", profile, "--region", region, "--only-show-errors"])
            return try Data(contentsOf: path)
        } catch let error as SoccerShotsBatchClientError {
            if case .aws(let message) = error, message.localizedCaseInsensitiveContains("NoSuchKey") || message.contains("404") { return nil }
            throw error
        }
    }

    private func runAWS(_ arguments: [String]) async throws -> String {
        try await Task.detached(priority: .utility) {
            let candidates = ["/opt/homebrew/bin/aws", "/usr/local/bin/aws", "/usr/bin/aws"]
            guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw SoccerShotsBatchClientError.aws("AWS CLI v2 was not found.")
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["AWS_PAGER"] = ""
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = environment
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = errors.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else {
                let detail = String(data: stderr.isEmpty ? stdout : stderr, encoding: .utf8) ?? "unknown error"
                throw SoccerShotsBatchClientError.aws(String(detail.prefix(700)))
            }
            return String(data: stdout, encoding: .utf8) ?? ""
        }.value
    }

    private func validate(_ jobID: String) throws {
        guard UUID(uuidString: jobID) != nil else { throw SoccerShotsBatchClientError.invalidJob }
    }

    private func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "heic", "heif": "image/heic"
        case "tif", "tiff": "image/tiff"
        default: "application/octet-stream"
        }
    }

    private static func safeFilename(_ name: String) -> String {
        let valid = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return String(name.unicodeScalars.map { valid.contains($0) ? Character($0) : "_" }.prefix(180))
    }

    static func sha256(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { hasher.update(data: data) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private actor BatchUploadCounter {
    private var count = 0
    func increment() -> Int { count += 1; return count }
}

struct SoccerShotsBatchCheckpoint: Codable, Sendable {
    let jobID: String
    let photoPaths: [String]
    let folderPath: String
    let createdAt: Date
    var manifestData: Data?
    var isAcknowledgedByServer: Bool = false
}

struct SoccerShotsBatchCheckpointStore {
    private let url: URL
    init(directoryURL: URL? = nil) {
        let root = directoryURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SoccerShots", isDirectory: true)
        url = root.appendingPathComponent("s3-batch-checkpoint.json")
    }
    func load() -> SoccerShotsBatchCheckpoint? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SoccerShotsBatchCheckpoint.self, from: data)
    }
    func save(_ value: SoccerShotsBatchCheckpoint) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
    func clear() { try? FileManager.default.removeItem(at: url) }
}
