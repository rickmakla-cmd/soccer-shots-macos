import AppKit
import Foundation
import SwiftData

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var selectedFolder: URL?
    @Published private(set) var discoveredPhotos: [DiscoveredPhoto] = []
    @Published private(set) var completedScores: [ScoredPhoto] = []
    @Published private(set) var progress: ScoringProgress = .idle
    @Published private(set) var isScoring = false
    @Published private(set) var scoringProcessedCount = 0
    @Published private(set) var scoringTotalCount = 0
    @Published private(set) var isBenchmarking = false
    @Published private(set) var isDeepReviewing = false
    @Published private(set) var isGeminiBatchRunning = false
    @Published private(set) var isExporting = false
    @Published private(set) var isRankingBurst = false
    @Published private(set) var isRestoringSession = false
    @Published private(set) var isLoadingFolder = false
    @Published private(set) var isS3BatchRunning = false
    @Published private(set) var batchSelectedPhotoPaths: Set<String> = []
    @Published private(set) var s3BatchMessage = "Ready"
    @Published private(set) var s3BatchCheckpoint: SoccerShotsBatchCheckpoint?
    @Published private(set) var awsServerState: AWSServerState = .unknown
    @Published private(set) var awsConfiguration: AWSServerConfiguration? = AWSServerConfiguration.load()
    @Published private(set) var s3BatchConfiguration: SoccerShotsS3Configuration? = SoccerShotsS3Configuration.load()
    @Published var selectedPhotoID: UUID?
    @Published var galleryFilter: GalleryFilter = .all { didSet { persistSession() } }
    @Published var gallerySort: GallerySort = .scoreDescending { didSet { persistSession() } }
    @Published var isShowingSettings = false
    @Published private(set) var isGeminiConfigured = false
    @Published private(set) var modelDiskUsageBytes: Int64 = 0
    @Published private(set) var localModelID: String
    @Published private(set) var benchmarkModelID: String
    @Published private(set) var geminiModelID: String
    @Published private(set) var availableGeminiModels: [GeminiRemoteModel] = []
    @Published private(set) var isRefreshingGeminiModels = false
    @Published private(set) var geminiModelStatus: String?
    @Published private(set) var benchmarkProgress: BenchmarkProgress = .idle
    @Published private(set) var geminiBatchProgress: GeminiBatchProgress = .idle
    @Published private(set) var activeGeminiBatchJobs: [GeminiBatchJob] = []
    @Published private(set) var exportProgress: ExportProgress = .idle
    @Published private(set) var lastExportFolder: URL?
    @Published private(set) var burstRankingMessage = "AI burst ranking ready"
    @Published private(set) var burstRecommendation: BurstRecommendation?
    @Published var presentedError: String?
    @Published var presentedNotice: String?
    @Published var isShowingStaleScoreWarning = false

    private var scorer: LocalEvidenceService
    private let keychain = KeychainStore()
    let awsServer = AWSServerController()
    private let sessionStore = SessionStore()
    private let geminiBatchStore = GeminiBatchStore()
    private let geminiCatalog = GeminiModelCatalogClient()
    private let scoreBackupStore = ScoreBackupStore()
    private let s3BatchCheckpointStore = SoccerShotsBatchCheckpointStore()
    private var scoringTask: Task<Void, Never>?
    private var benchmarkTask: Task<Void, Never>?
    private var folderLoadingTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var geminiBatchTask: Task<Void, Never>?
    private var burstRankingTask: Task<Void, Never>?
    private var s3BatchTask: Task<Void, Never>?
    private var burstRankingService: LocalEvidenceService?
    private var burstRankingServiceModelID: String?
    private var folderLoadID: UUID?
    private var activeFolderBookmark: Data?
    private var securityScopedFolderURL: URL?
    private var hasAttemptedSessionRestore = false
    private var staleCachedScoreCount = 0

    private var currentScoringEngine: String { "aws-evidence:\(AWSEvidenceClient.modelID)" }

    var staleScoreWarningMessage: String {
        "\(staleCachedScoreCount) cached score\(staleCachedScoreCount == 1 ? " was" : "s were") created by a different scoring engine or scoring version. SoccerShots will not reuse \(staleCachedScoreCount == 1 ? "it" : "them"). Rescore now to replace the stale results with AWS Qwen using \(EvidencePrompt.version)."
    }

    init() {
        let defaults = UserDefaults.standard
        let savedLocalID = defaults.string(forKey: "SoccerShots.localModelID")
        let localID = LocalEvidenceService.resolvedPrimaryModelID(savedModelID: savedLocalID)
        if localID != savedLocalID {
            defaults.set(localID, forKey: "SoccerShots.localModelID")
        }
        localModelID = localID
        let savedBenchmark = defaults.string(forKey: "SoccerShots.benchmarkModelID")
        benchmarkModelID = savedBenchmark == nil || savedBenchmark == "mlx-community/gemma-4-e4b-it-8bit"
            ? LocalGemmaService.defaultBenchmarkModelID
            : savedBenchmark!
        let savedGemini = defaults.string(forKey: "SoccerShots.geminiModelID")
        geminiModelID = savedGemini == nil || savedGemini == "gemini-2.5-pro"
            ? "gemini-3.1-pro-preview"
            : savedGemini!
        scorer = LocalEvidenceService(modelID: localID)
        awsServer.onStateChange = { [weak self] state in self?.awsServerState = state }
        isGeminiConfigured = keychain.geminiAPIKey()?.isEmpty == false
        activeGeminiBatchJobs = geminiBatchStore.load()
        s3BatchCheckpoint = s3BatchCheckpointStore.load()
        refreshModelDiskUsage()
        presentedNotice = defaults.string(forKey: ScoreBackupStore.startupNoticeKey)
        presentedError = defaults.string(forKey: ScoreBackupStore.startupErrorKey)
        defaults.removeObject(forKey: ScoreBackupStore.startupNoticeKey)
        defaults.removeObject(forKey: ScoreBackupStore.startupErrorKey)
    }

    var visiblePhotos: [ScoredPhoto] {
        let galleryPhotos: [ScoredPhoto]
        if showBestBurstFramesOnly {
            let bursts = photoBursts
            let burstIDs = Set(bursts.flatMap { $0.photos.map(\.id) })
            let bestIDs = Set(bursts.compactMap { burst in
                burst.photos.max { $0.score.composite < $1.score.composite }?.id
            })
            galleryPhotos = completedScores.filter { !burstIDs.contains($0.id) || bestIDs.contains($0.id) }
        } else {
            galleryPhotos = completedScores
        }
        let filtered = galleryPhotos.filter(galleryFilter.includes)
        switch gallerySort {
        case .scoreDescending:
            return filtered.sorted { $0.score.composite > $1.score.composite }
        case .scoreAscending:
            return filtered.sorted { $0.score.composite < $1.score.composite }
        case .filename:
            return filtered.sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
        }
    }

    @Published var showBestBurstFramesOnly = false

    var selectedPhoto: ScoredPhoto? {
        guard let selectedPhotoID else { return nil }
        return completedScores.first { $0.id == selectedPhotoID }
    }

    var localModelDisplayName: String {
        if localModelID.localizedCaseInsensitiveContains("qwen3.5-9b") { return "Qwen 3.5 9B local" }
        return localModelID
    }

    var photoBursts: [PhotoBurst] {
        BurstGrouping.make(discovered: discoveredPhotos, scored: completedScores)
    }

    var benchmarkedPhotos: [ScoredPhoto] {
        completedScores.filter { $0.benchmarkResult?.modelID == benchmarkModelID }
    }

    var benchmarkSummary: BenchmarkSummary? {
        BenchmarkAnalysis.summary(for: benchmarkedPhotos)
    }

    var evidenceBenchmarkedPhotos: [ScoredPhoto] {
        selectedForBenchmark.filter { photo in
            photo.evidenceBenchmarkResults.contains { $0.modelID == benchmarkModelID }
        }
    }

    var evidenceBenchmarkSummary: BenchmarkSummary? {
        EvidenceBenchmarkAnalysis.summary(for: evidenceBenchmarkedPhotos, modelID: benchmarkModelID)
    }

    var selectedForExport: [ScoredPhoto] {
        completedScores.filter(\.isSelectedForExport)
    }

    var selectedForS3Batch: [DiscoveredPhoto] {
        guard !batchSelectedPhotoPaths.isEmpty else { return discoveredPhotos }
        return discoveredPhotos.filter { batchSelectedPhotoPaths.contains($0.url.path) }
    }

    func choosePhotosForS3Batch() {
        guard let selectedFolder, !isS3BatchRunning else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose SoccerShots photos for AWS batch scoring"
        panel.message = "Select multiple photos from the open folder. The current folder is the default selection."
        panel.prompt = "Use Selected Photos"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = selectedFolder
        guard panel.runModal() == .OK else { return }
        let available = Set(discoveredPhotos.map { $0.url.path })
        let paths = Set(panel.urls.map(\.path).filter { available.contains($0) })
        guard !paths.isEmpty else {
            presentedError = "Choose at least one supported photo from the currently open folder."
            return
        }
        batchSelectedPhotoPaths = paths
    }

    func clearS3BatchPhotoSelection() { batchSelectedPhotoPaths = [] }

    func startS3BatchScoring(modelContext: ModelContext) {
        guard !isS3BatchRunning, !isScoring, !isBenchmarking, !isLoadingFolder,
              !isExporting, !isRankingBurst, let folder = selectedFolder else { return }
        guard let configuration = awsConfiguration, let storage = s3BatchConfiguration else {
            presentedError = "Configure the AWS connection and private S3 batch storage in Settings first."
            return
        }
        let photos = selectedForS3Batch
        guard !photos.isEmpty else { presentedError = "Choose at least one photo to score."; return }

        let paths = photos.map { $0.url.path }
        let checkpoint: SoccerShotsBatchCheckpoint
        if let saved = s3BatchCheckpoint {
            guard saved.folderPath == folder.path, saved.photoPaths == paths else {
                presentedError = "A different AWS batch is still saved. Reopen its folder and resume it before starting another batch; its remote results are being retained."
                return
            }
            checkpoint = saved
        } else {
            checkpoint = SoccerShotsBatchCheckpoint(
                jobID: UUID().uuidString.lowercased(), photoPaths: paths,
                folderPath: folder.path, createdAt: Date(), manifestData: nil
            )
        }
        do { try s3BatchCheckpointStore.save(checkpoint) }
        catch { presentedError = "Could not save the resumable batch checkpoint: \(error.localizedDescription)"; return }
        s3BatchCheckpoint = checkpoint
        runS3Batch(checkpoint, configuration: configuration, storage: storage, modelContext: modelContext)
    }

    func resumeS3Batch(modelContext: ModelContext) {
        guard let checkpoint = s3BatchCheckpoint,
              let folder = selectedFolder, folder.path == checkpoint.folderPath,
              let configuration = awsConfiguration, let storage = s3BatchConfiguration else {
            presentedError = "Reopen the original photo folder and configure AWS and private S3 storage before resuming this batch."
            return
        }
        let byPath = Dictionary(uniqueKeysWithValues: discoveredPhotos.map { ($0.url.path, $0) })
        let photos = checkpoint.photoPaths.compactMap { byPath[$0] }
        guard photos.count == checkpoint.photoPaths.count else {
            presentedError = "Some photos from this saved batch are no longer available in the open folder."
            return
        }
        runS3Batch(checkpoint, configuration: configuration, storage: storage, modelContext: modelContext)
    }

    func pauseS3BatchMonitoring() {
        s3BatchTask?.cancel()
        s3BatchTask = nil
        isS3BatchRunning = false
        awsServer.cancelBatchStart()
        s3BatchMessage = "Paused · batch checkpoint saved"
    }

    private func runS3Batch(
        _ initialCheckpoint: SoccerShotsBatchCheckpoint,
        configuration: AWSServerConfiguration,
        storage: SoccerShotsS3Configuration,
        modelContext: ModelContext
    ) {
        guard !isS3BatchRunning else { return }
        isS3BatchRunning = true
        s3BatchTask = Task { [weak self] in
            guard let self else { return }
            defer { isS3BatchRunning = false; s3BatchTask = nil }
            let client = SoccerShotsS3BatchClient(profile: configuration.profile, region: configuration.region, storage: storage)
            var checkpoint = initialCheckpoint
            var batchPhase = "resume_check"
            do {
                let remoteStatus = try await client.fetchStatus(jobID: checkpoint.jobID)
                if checkpoint.isAcknowledgedByServer || remoteStatus?.state == "acknowledged" {
                    try await client.deleteAcknowledgedJobObjects(jobID: checkpoint.jobID)
                    s3BatchCheckpointStore.clear()
                    s3BatchCheckpoint = nil
                    s3BatchMessage = "Finished · local scores were already saved; temporary S3 data cleaned up"
                    return
                }
                let photoMap = Dictionary(uniqueKeysWithValues: discoveredPhotos.map { ($0.url.path, $0) })
                let photos = checkpoint.photoPaths.compactMap { photoMap[$0] }
                guard photos.count == checkpoint.photoPaths.count else {
                    throw SoccerShotsBatchClientError.incomplete("some selected photos are no longer available")
                }
                if checkpoint.manifestData == nil {
                    batchPhase = "uploading_inputs"
                    let preparer = ImagePreparer()
                    let manifest = try await client.submit(
                        jobID: checkpoint.jobID,
                        photos: photos,
                        prepare: { photo in try await preparer.prepare(photo.url).jpegData },
                        progress: { update in
                            Task { @MainActor in
                                self.s3BatchMessage = "Uploading \(update.finished) of \(update.total) objects · \(update.filename)"
                            }
                        }
                    )
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    checkpoint = SoccerShotsBatchCheckpoint(
                        jobID: checkpoint.jobID, photoPaths: checkpoint.photoPaths,
                        folderPath: checkpoint.folderPath, createdAt: checkpoint.createdAt,
                        manifestData: try encoder.encode(manifest)
                    )
                    try s3BatchCheckpointStore.save(checkpoint)
                    s3BatchCheckpoint = checkpoint
                }
                try Task.checkCancellation()
                s3BatchMessage = "Full batch uploaded · starting AWS processing host…"
                batchPhase = "starting_instance"
                awsServer.startForBatch { retry, message in
                    self.s3BatchMessage = "AWS capacity unavailable · retry \(retry)/5 in 10 minutes"
                    Task {
                        try? await client.uploadDiagnostic(
                            jobID: checkpoint.jobID,
                            severity: "warning",
                            phase: "starting_instance",
                            retry: retry,
                            message: message
                        )
                    }
                }
                let startDeadline = Date().addingTimeInterval(75 * 60)
                while Date() < startDeadline {
                    try Task.checkCancellation()
                    if case .running = awsServerState { break }
                    if case .failed(let reason) = awsServerState { throw SoccerShotsError.message(reason) }
                    try await Task.sleep(for: .seconds(2))
                }
                if case .running = awsServerState {} else {
                    throw SoccerShotsError.message("AWS host did not reach Running state.")
                }

                batchPhase = "waiting_for_worker"
                let deadline = Date().addingTimeInterval(24 * 60 * 60)
                let workerDeadline = Date().addingTimeInterval(30 * 60)
                var latestStatus: SoccerShotsBatchStatus?
                while Date() < deadline {
                    try Task.checkCancellation()
                    latestStatus = try await client.fetchStatus(jobID: checkpoint.jobID)
                    if let status = latestStatus {
                        s3BatchMessage = "\(status.state) · \(status.completed) of \(status.total) · \(status.message ?? "")"
                        if status.state == "failed" {
                            try? await client.uploadDiagnostic(
                                jobID: checkpoint.jobID,
                                severity: "error",
                                phase: "worker",
                                message: status.message ?? "Worker reported a failed batch."
                            )
                            break
                        }
                        if status.state == "result_ready" { break }
                    } else if Date() >= workerDeadline {
                        throw SoccerShotsError.message("The AWS host is running, but the SoccerShots worker has not reported this job in 30 minutes. The batch checkpoint is saved; verify the worker service and resume after it is healthy.")
                    }
                    try await Task.sleep(for: .seconds(12))
                }
                try Task.checkCancellation()
                guard let (resultManifest, itemResults) = try await client.fetchResults(jobID: checkpoint.jobID) else {
                    throw SoccerShotsError.message(latestStatus?.message ?? "AWS worker has not published results yet. Your batch is saved; use Resume AWS Batch to continue.")
                }
                if resultManifest.state == "failed" || !resultManifest.errors.isEmpty {
                    try? await client.uploadDiagnostic(
                        jobID: checkpoint.jobID,
                        severity: "error",
                        phase: "result_manifest",
                        message: resultManifest.errors.joined(separator: "\n").isEmpty
                            ? "Worker returned a failed result manifest."
                            : resultManifest.errors.joined(separator: "\n")
                    )
                }
                batchPhase = "saving_local_results"
                let localResultErrors = try await applyS3BatchResults(
                    resultManifest, itemResults: itemResults, checkpoint: checkpoint,
                    photos: photos, modelContext: modelContext
                )
                // Only acknowledge/clean up after SwiftData save and its safety backup succeed.
                batchPhase = "acknowledging_results"
                try await client.requestAcknowledgment(jobID: checkpoint.jobID)
                checkpoint = SoccerShotsBatchCheckpoint(
                    jobID: checkpoint.jobID, photoPaths: checkpoint.photoPaths,
                    folderPath: checkpoint.folderPath, createdAt: checkpoint.createdAt,
                    manifestData: checkpoint.manifestData, isAcknowledgedByServer: true
                )
                try s3BatchCheckpointStore.save(checkpoint)
                s3BatchCheckpoint = checkpoint
                batchPhase = "cleaning_s3_job"
                try await client.deleteAcknowledgedJobObjects(jobID: checkpoint.jobID)
                s3BatchCheckpointStore.clear()
                s3BatchCheckpoint = nil
                s3BatchMessage = "Finished · \(itemResults.count) results saved locally"
                let allResultErrors = resultManifest.errors + localResultErrors
                presentedNotice = allResultErrors.isEmpty
                    ? "AWS batch scoring finished. \(itemResults.count) photos were scored and saved locally."
                    : "AWS batch scoring saved \(itemResults.count - localResultErrors.count) photos. \(allResultErrors.count) item(s) failed:\n\n\(allResultErrors.prefix(4).joined(separator: "\n"))"
            } catch is CancellationError {
                s3BatchMessage = "Paused · batch checkpoint saved"
            } catch {
                s3BatchMessage = "Needs attention · batch checkpoint saved"
                let logMessage: String
                do {
                    try await client.uploadDiagnostic(
                        jobID: checkpoint.jobID,
                        severity: "error",
                        phase: batchPhase,
                        message: error.localizedDescription
                    )
                    logMessage = "A diagnostic was uploaded to this job's private S3 results prefix and will be retained by the bucket lifecycle policy."
                } catch {
                    logMessage = "The diagnostic could not be uploaded to S3: \(error.localizedDescription)"
                }
                presentedError = "The AWS batch did not finish. The job \(checkpoint.jobID) is saved and can be resumed.\n\n\(error.localizedDescription)\n\n\(logMessage)"
            }
        }
    }


    private func applyS3BatchResults(
        _ manifest: SoccerShotsBatchResultManifest,
        itemResults: [String: SoccerShotsBatchItemResult],
        checkpoint: SoccerShotsBatchCheckpoint,
        photos: [DiscoveredPhoto],
        modelContext: ModelContext
    ) async throws -> [String] {
        guard let manifestData = checkpoint.manifestData else {
            throw SoccerShotsBatchClientError.incomplete("the saved submission manifest is missing")
        }
        let manifestDecoder = JSONDecoder()
        manifestDecoder.dateDecodingStrategy = .iso8601
        let uploadManifest = try manifestDecoder.decode(SoccerShotsBatchManifest.self, from: manifestData)
        guard uploadManifest.jobID == checkpoint.jobID,
              uploadManifest.application == "soccershots",
              uploadManifest.schemaVersion == SoccerShotsBatchManifest.currentSchema else {
            throw SoccerShotsBatchClientError.incomplete("saved upload manifest identity did not validate")
        }
        let submittedItems = Dictionary(uniqueKeysWithValues: uploadManifest.items.map { ($0.itemID, $0) })
        let returnedIDs = manifest.items.map(\.itemID)
        guard Set(returnedIDs).count == returnedIDs.count,
              returnedIDs.allSatisfy({ submittedItems[$0] != nil }),
              manifest.state != "result_ready" || Set(returnedIDs) == Set(submittedItems.keys) else {
            throw SoccerShotsBatchClientError.incomplete("result manifest did not contain the complete, unique submitted photo set")
        }
        var mapping: [String: DiscoveredPhoto] = [:]
        for item in manifest.items {
            guard let index = Int(item.itemID.prefix(5)), index > 0, index <= photos.count,
                  photos[index - 1].url.lastPathComponent == item.filename,
                  let submitted = submittedItems[item.itemID],
                  submitted.filename == item.filename,
                  submitted.imageSHA256 == item.sourceSHA256 else {
                throw SoccerShotsBatchClientError.incomplete("local photo mapping failed for \(item.filename)")
            }
            mapping[item.itemID] = photos[index - 1]
        }
        let existing = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
        let cachedByPath = Dictionary(uniqueKeysWithValues: existing.map { ($0.filepath, $0) })
        var savedCount = 0
        let preparer = ImagePreparer()
        var itemErrors: [String] = []
        for item in manifest.items {
            guard let result = itemResults[item.itemID], let photo = mapping[item.itemID] else { continue }
            if let cached = cachedByPath[photo.url.path],
               cached.cacheMatches(photo, scoringVersion: EvidencePrompt.version, scoringEngine: currentScoringEngine),
               cached.score != nil {
                savedCount += 1
                continue
            }
            let evidence: PhotoEvidence
            do {
                evidence = try EvidenceParser().parse(result.rawCompletion)
            } catch {
                itemErrors.append("\(item.filename): \(error.localizedDescription)")
                continue
            }
            // Mirror the single-image path: pixel sharpness is measured locally
            // from the same prepared frame, after the model identifies subject position.
            let prepared = try await preparer.prepare(photo.url)
            guard SoccerShotsS3BatchClient.sha256(data: prepared.jpegData) == submittedItems[item.itemID]?.imageSHA256,
                  try SoccerShotsS3BatchClient.sha256(file: photo.url) == submittedItems[item.itemID]?.originalSHA256 else {
                throw SoccerShotsBatchClientError.incomplete("local source changed after upload: \(photo.url.lastPathComponent)")
            }
            let sharpness = PixelSharpnessAnalyzer().score(
                prepared.cgImage, horizontalPosition: evidence.subjectHorizontalPosition
            )
            let score = EvidenceRuleEngine().score(evidence, pixelSharpness: sharpness)
            let benchmark = EvidenceBenchmarkResult(
                modelID: AWSEvidenceClient.modelID, scoredAt: Date(),
                durationSeconds: result.inferenceSeconds, evidence: evidence,
                score: score, pixelSharpness: sharpness
            )
            let scored = ScoredPhoto(
                id: UUID(), fileURL: photo.url, filename: photo.url.lastPathComponent,
                fileSize: photo.fileSize, modificationDate: photo.modificationDate,
                sessionFolder: URL(fileURLWithPath: checkpoint.folderPath), scoredAt: Date(),
                scoringVersion: EvidencePrompt.version, scoringEngine: currentScoringEngine,
                score: score, primaryEvidence: evidence, deepReview: nil,
                evidenceBenchmarkResults: [benchmark], isPostProcessed: false,
                isManuallyRejected: false, isSelectedForExport: false
            )
            if let stale = cachedByPath[photo.url.path] { modelContext.delete(stale) }
            modelContext.insert(try ScoreRecord(photo: scored))
            completedScores.removeAll { $0.fileURL.path == photo.url.path }
            completedScores.append(scored)
            if selectedPhotoID == nil { selectedPhotoID = scored.id }
            try modelContext.save()
            savedCount += 1
            scoringProcessedCount = savedCount
            scoringTotalCount = manifest.items.count
            s3BatchMessage = "Saving local results · \(savedCount) of \(manifest.items.count)"
        }
        try saveScoreChanges(in: modelContext)
        persistSession()
        return itemErrors
    }

    var selectedForBenchmark: [ScoredPhoto] {
        visiblePhotos.filter(\.isSelectedForExport)
    }

    func chooseFolder(modelContext: ModelContext) {
        guard !isLoadingFolder, !isBenchmarking, !isExporting else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a soccer photo folder"
        panel.prompt = "Choose Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        inspectFolder(url, modelContext: modelContext)
    }

    func inspectFolder(_ url: URL, modelContext: ModelContext) {
        beginFolderLoad(url, restoring: nil, modelContext: modelContext)
    }

    func restoreSessionIfAvailable(modelContext: ModelContext) {
        guard !hasAttemptedSessionRestore else { return }
        hasAttemptedSessionRestore = true
        guard let snapshot = sessionStore.load() else { return }

        do {
            let folder = try restoredFolder(from: snapshot)
            beginFolderLoad(folder, restoring: snapshot, modelContext: modelContext)
        } catch {
            sessionStore.clear()
            presentedError = "The previous session could not be restored. Choose the photo folder again.\n\n\(error.localizedDescription)"
        }
    }

    func cancelFolderLoading() {
        folderLoadingTask?.cancel()
        folderLoadingTask = nil
        folderLoadID = nil
        isLoadingFolder = false
        isRestoringSession = false
        progress = .idle
    }

    func closeSession() {
        scoringTask?.cancel()
        s3BatchTask?.cancel()
        benchmarkTask?.cancel()
        exportTask?.cancel()
        geminiBatchTask?.cancel()
        burstRankingTask?.cancel()
        cancelFolderLoading()
        securityScopedFolderURL?.stopAccessingSecurityScopedResource()
        securityScopedFolderURL = nil
        activeFolderBookmark = nil
        selectedFolder = nil
        discoveredPhotos = []
        completedScores = []
        selectedPhotoID = nil
        staleCachedScoreCount = 0
        isShowingStaleScoreWarning = false
        progress = .idle
        benchmarkProgress = .idle
        isBenchmarking = false
        isExporting = false
        isGeminiBatchRunning = false
        isS3BatchRunning = false
        exportProgress = .idle
        burstRecommendation = nil
        isRankingBurst = false
        if let burstRankingService { Task { await burstRankingService.unload() } }
        burstRankingService = nil
        burstRankingServiceModelID = nil
        sessionStore.clear()
    }

    func resetCurrentFolderScores(modelContext: ModelContext) {
        guard let selectedFolder,
              !isScoring, !isBenchmarking, !isDeepReviewing, !isGeminiBatchRunning,
              !isLoadingFolder, !isExporting, !isRankingBurst else { return }
        do {
            let records = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
            for record in records where record.sessionFolder == selectedFolder.path {
                modelContext.delete(record)
            }
            let folderPrefix = selectedFolder.path.hasSuffix("/") ? selectedFolder.path : selectedFolder.path + "/"
            activeGeminiBatchJobs.removeAll { job in
                job.photoPaths.contains { $0.hasPrefix(folderPrefix) }
            }
            try geminiBatchStore.save(activeGeminiBatchJobs)
            try saveScoreChanges(in: modelContext)
            let remainingRecords = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
            try scoreBackupStore.replaceWithCurrentState(records: remainingRecords)
            completedScores = []
            selectedPhotoID = nil
            galleryFilter = .all
            gallerySort = .scoreDescending
            progress = .idle
            benchmarkProgress = .idle
            geminiBatchProgress = .idle
            burstRecommendation = nil
            persistSession()
            presentedNotice = "All cached scores and review results for \(selectedFolder.lastPathComponent) were cleared. Original photos and downloaded models were not changed."
        } catch {
            presentedError = "The scoring results could not be reset.\n\n\(error.localizedDescription)"
        }
    }

    func exportSelectedPhotos(modelContext: ModelContext) {
        guard !isScoring, !isBenchmarking, !isDeepReviewing, !isLoadingFolder, !isExporting, !isRankingBurst else { return }
        let photos = selectedForExport
        guard !photos.isEmpty else {
            presentedError = "Select at least one photo before exporting."
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Export selected originals and Lightroom XMP sidecars"
        panel.message = "SoccerShots will copy each selected original and place a matching .xmp sidecar beside it. Existing files are never overwritten."
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let hasNonSidecarFormat = photos.contains {
            !PhotoDiscovery.proprietaryRawExtensions.contains($0.fileURL.pathExtension.lowercased())
        }
        let isAccessing = destination.startAccessingSecurityScopedResource()
        isExporting = true
        exportProgress = .preparingCorrections(index: 0, total: photos.count, filename: "Preparing export…")

        exportTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if isAccessing { destination.stopAccessingSecurityScopedResource() }
            }
            do {
                for (offset, photo) in photos.enumerated()
                where photo.score.developSettings.isEmpty && photo.score.lightroomSuggestions.isEmpty {
                    try Task.checkCancellation()
                    exportProgress = .preparingCorrections(
                        index: offset + 1, total: photos.count, filename: photo.filename
                    )
                    let recommendation = try await scorer.recommendLightroomEdits(photoURL: photo.fileURL) { [weak self] update in
                        Task { @MainActor in
                            self?.exportProgress = .preparingCorrections(
                                index: offset + 1, total: photos.count, filename: "\(photo.filename) — \(update)"
                            )
                        }
                    }
                    guard let index = completedScores.firstIndex(where: { $0.id == photo.id }) else { continue }
                    completedScores[index].score.lightroomSuggestions = recommendation.suggestions
                    completedScores[index].score.developSettings = recommendation.developSettings
                    if let record = try record(for: photo.fileURL.path, modelContext: modelContext) {
                        try record.setScore(completedScores[index].score)
                    }
                }

                for photo in photos {
                    guard let index = completedScores.firstIndex(where: { $0.id == photo.id }) else { continue }
                    let settings = completedScores[index].score.developSettings.normalizedForLightroom()
                    completedScores[index].score.developSettings = settings
                    completedScores[index].score.lightroomSuggestions = settings.alignedSuggestions(
                        preserving: completedScores[index].score.lightroomSuggestions
                    )
                    if let record = try record(for: photo.fileURL.path, modelContext: modelContext) {
                        try record.setScore(completedScores[index].score)
                    }
                }

                try saveScoreChanges(in: modelContext)
                persistSession()
                let selectedIDs = Set(photos.map(\.id))
                let preparedPhotos = completedScores.filter { selectedIDs.contains($0.id) }
                let worker = Task.detached(priority: .userInitiated) { [weak self] in
                    try ExportService().export(photos: preparedPhotos, to: destination) { update in
                        Task { @MainActor in self?.exportProgress = update }
                    }
                }
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                lastExportFolder = destination
                let formatNote = hasNonSidecarFormat
                    ? "\n\nAdobe automatically reads sidecar develop settings for camera RAW files. Raster files were copied with an XMP record, but Lightroom may require metadata to be embedded in those files."
                    : ""
                let failureNote = result.failures.isEmpty
                    ? ""
                    : "\n\n\(result.failures.prefix(3).joined(separator: "\n"))"
                presentedNotice = "Exported \(result.exported) photo\(result.exported == 1 ? "" : "s") with Lightroom XMP to:\n\(destination.path)\n\nImport the originals from this folder into Lightroom Classic; the matching sidecars contain ratings and develop settings.\(formatNote)\(failureNote)"
            } catch is CancellationError {
                exportProgress = .idle
            } catch {
                presentedError = "The Lightroom export could not be completed.\n\n\(error.localizedDescription)"
                exportProgress = .idle
            }
            isExporting = false
            exportTask = nil
        }
    }

    func cancelExport() {
        exportTask?.cancel()
    }

    func revealLastExport() {
        guard let lastExportFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastExportFolder])
    }

    func startScoring(modelContext: ModelContext, isPostProcessed: Bool = false) {
        guard !isScoring, !isBenchmarking, !isLoadingFolder, !isExporting, !isRankingBurst,
              let folder = selectedFolder, !discoveredPhotos.isEmpty else { return }
        guard awsServerState == .ready else {
            presentedError = "Start the AWS Qwen server from the sidebar and wait until it shows Ready before scoring."
            return
        }
        guard let serverKey = keychain.llmAPIKey(), !serverKey.isEmpty else {
            presentedError = "AWS Qwen API token is missing from Keychain. Store it under com.rickmakla.SoccerShots.llm-api-key, then try again."
            return
        }
        isScoring = true
        completedScores = []
        selectedPhotoID = nil
        let photos = discoveredPhotos
        scoringProcessedCount = 0
        scoringTotalCount = photos.count
        scoringTask = Task { [weak self] in
            guard let self else { return }
            var completed = 0
            var failed = 0
            let existing = (try? modelContext.fetch(FetchDescriptor<ScoreRecord>())) ?? []
            let cachedByPath = Dictionary(uniqueKeysWithValues: existing.map { ($0.filepath, $0) })
            for (offset, photo) in photos.enumerated() {
                guard !Task.isCancelled else { break }
                let index = offset + 1
                if let cached = cachedByPath[photo.url.path],
                   cached.cacheMatches(
                    photo,
                    scoringVersion: EvidencePrompt.version,
                    scoringEngine: currentScoringEngine
                   ),
                   let score = cached.score {
                    completedScores.append(Self.photo(from: cached, score: score))
                    if selectedPhotoID == nil { selectedPhotoID = completedScores.last?.id }
                    completed += 1
                    scoringProcessedCount = completed + failed
                    persistSession()
                    continue
                }
                progress = .preparing(index: index, total: photos.count, filename: photo.url.lastPathComponent)
                do {
                    progress = .model("Sending image securely to AWS Qwen…")
                    let inspection = try await AWSEvidenceClient().inspect(photoURL: photo.url, apiKey: serverKey)
                    let score = EvidenceRuleEngine().score(
                        inspection.evidence, pixelSharpness: inspection.pixelSharpness
                    )
                    let primaryEvidence = EvidenceBenchmarkResult(
                        modelID: AWSEvidenceClient.modelID,
                        scoredAt: Date(),
                        durationSeconds: inspection.duration,
                        evidence: inspection.evidence,
                        score: score,
                        pixelSharpness: inspection.pixelSharpness
                    )
                    guard !Task.isCancelled else { break }
                    let scored = ScoredPhoto(
                        id: UUID(), fileURL: photo.url, filename: photo.url.lastPathComponent,
                        fileSize: photo.fileSize, modificationDate: photo.modificationDate,
                        sessionFolder: folder, scoredAt: Date(), scoringVersion: EvidencePrompt.version,
                        scoringEngine: currentScoringEngine, score: score,
                        primaryEvidence: inspection.evidence, deepReview: nil,
                        evidenceBenchmarkResults: [primaryEvidence],
                        isPostProcessed: isPostProcessed, isManuallyRejected: false,
                        isSelectedForExport: false
                    )
                    if let stale = cachedByPath[photo.url.path] { modelContext.delete(stale) }
                    modelContext.insert(try ScoreRecord(photo: scored))
                    try saveScoreChanges(in: modelContext)
                    completedScores.append(scored)
                    if selectedPhotoID == nil { selectedPhotoID = scored.id }
                    completed += 1
                    persistSession()
                } catch is CancellationError {
                    break
                } catch {
                    failed += 1
                    presentedError = "\(photo.url.lastPathComponent): \(error.localizedDescription)"
                    if error is URLError || error is AWSInferenceError {
                        awsServer.refreshStatus()
                        break
                    }
                }
                scoringProcessedCount = completed + failed
                progress = .scoring(index: index, total: photos.count, filename: photo.url.lastPathComponent)
            }
            progress = .finished(completed: completed, failed: failed)
            isScoring = false
            scoringTask = nil
            refreshModelDiskUsage()
            persistSession()
        }
    }

    func refreshAWSServerStatus() { awsServer.refreshStatus() }
    func startAWSServer() { awsServer.start() }
    func stopAWSServer() { awsServer.stop() }
    func saveAWSServerConfiguration(instanceID: String, region: String, profile: String) {
        let configuration = AWSServerConfiguration(
            instanceID: instanceID.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines),
            profile: profile.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        configuration.save()
        awsConfiguration = AWSServerConfiguration.load()
        awsServerState = .unknown
        if awsConfiguration != nil { awsServer.refreshStatus() }
    }

    func saveS3BatchConfiguration(bucket: String, inputPrefix: String, resultPrefix: String) {
        guard let configuration = SoccerShotsS3Configuration(
            bucket: bucket, inputPrefix: inputPrefix, resultPrefix: resultPrefix
        ) else {
            presentedError = "Enter a valid S3 bucket name and distinct, relative input and result prefixes."
            return
        }
        configuration.save()
        s3BatchConfiguration = SoccerShotsS3Configuration.load()
    }

    func cancelScoring() { scoringTask?.cancel() }

    func startBenchmark(sampleCount: Int, modelContext: ModelContext) {
        guard !isScoring, !isBenchmarking, !isDeepReviewing, !isLoadingFolder, !isExporting, !isRankingBurst else { return }
        let candidates = BenchmarkAnalysis.evenlySpaced(visiblePhotos, count: sampleCount)
        guard !candidates.isEmpty else { return }
        let candidateModelID = benchmarkModelID
        isBenchmarking = true
        benchmarkProgress = .unloadingPrimary

        benchmarkTask = Task { [weak self] in
            guard let self else { return }
            await scorer.unload()
            guard !Task.isCancelled else {
                isBenchmarking = false
                benchmarkProgress = .idle
                benchmarkTask = nil
                return
            }

            let candidateScorer = LocalGemmaService(modelID: candidateModelID)
            var completed = 0
            var failed = 0
            var lastFailure: String?

            do {
                try await candidateScorer.verifyVision { [weak self] message in
                    Task { @MainActor in self?.benchmarkProgress = .model("Gemma 4: \(message)") }
                }
            } catch is CancellationError {
                await candidateScorer.unload()
                isBenchmarking = false
                benchmarkProgress = .idle
                benchmarkTask = nil
                return
            } catch {
                await candidateScorer.unload()
                isBenchmarking = false
                benchmarkProgress = .finished(completed: 0, failed: candidates.count)
                benchmarkTask = nil
                refreshModelDiskUsage()
                presentedError = error.localizedDescription
                return
            }

            for (offset, candidate) in candidates.enumerated() {
                guard !Task.isCancelled else { break }
                let index = offset + 1
                benchmarkProgress = .preparing(
                    index: index,
                    total: candidates.count,
                    filename: candidate.filename
                )
                let startedAt = Date()
                do {
                    let score = try await candidateScorer.score(photoURL: candidate.fileURL) { [weak self] message in
                        Task { @MainActor in self?.benchmarkProgress = .model("Gemma 4: \(message)") }
                    }
                    try Task.checkCancellation()
                    let result = ModelBenchmarkResult(
                        modelID: candidateModelID,
                        scoredAt: Date(),
                        durationSeconds: Date().timeIntervalSince(startedAt),
                        score: score
                    )
                    guard let current = completedScores.firstIndex(where: { $0.fileURL.path == candidate.fileURL.path }) else {
                        continue
                    }
                    completedScores[current].benchmarkResult = result
                    if let record = try? record(for: candidate.fileURL.path, modelContext: modelContext) {
                        try record.setBenchmarkResult(result)
                        try saveScoreChanges(in: modelContext)
                    }
                    completed += 1
                } catch is CancellationError {
                    break
                } catch {
                    failed += 1
                    lastFailure = "\(candidate.filename): \(error.localizedDescription)"
                }
            }

            await candidateScorer.unload()
            benchmarkProgress = .finished(completed: completed, failed: failed)
            isBenchmarking = false
            benchmarkTask = nil
            refreshModelDiskUsage()
            if completed == 0, let lastFailure {
                presentedError = "Gemma 4 could not complete the benchmark.\n\n\(lastFailure)"
            }
        }
    }

    func cancelBenchmark() { benchmarkTask?.cancel() }

    func startEvidenceBenchmark(modelContext: ModelContext) {
        guard !isScoring, !isBenchmarking, !isDeepReviewing, !isLoadingFolder, !isExporting, !isRankingBurst else { return }
        // Snapshot only the user's explicit gallery selection. The benchmark must
        // never substitute an automatic or evenly-spaced sample for these photos.
        let candidates = EvidenceBenchmarkAnalysis.selectedCandidates(from: selectedForBenchmark)
        guard !candidates.isEmpty else { return }
        let candidateModelID = benchmarkModelID
        isBenchmarking = true
        benchmarkProgress = .unloadingPrimary

        benchmarkTask = Task { [weak self] in
            guard let self else { return }
            await scorer.unload()
            let evidenceService = LocalEvidenceService(modelID: candidateModelID)
            var completed = 0
            var failed = 0
            var lastFailure: String?

            do {
                try await evidenceService.verifyVision { [weak self] message in
                    Task { @MainActor in self?.benchmarkProgress = .model(message) }
                }
            } catch is CancellationError {
                await evidenceService.unload()
                isBenchmarking = false
                benchmarkProgress = .idle
                benchmarkTask = nil
                return
            } catch {
                await evidenceService.unload()
                isBenchmarking = false
                benchmarkProgress = .finished(completed: 0, failed: candidates.count)
                benchmarkTask = nil
                presentedError = error.localizedDescription
                return
            }

            for (offset, candidate) in candidates.enumerated() {
                guard !Task.isCancelled else { break }
                benchmarkProgress = .preparing(
                    index: offset + 1, total: candidates.count, filename: candidate.filename
                )
                let startedAt = Date()
                do {
                    let inspection = try await evidenceService.inspect(photoURL: candidate.fileURL) { [weak self] message in
                        Task { @MainActor in self?.benchmarkProgress = .model(message) }
                    }
                    try Task.checkCancellation()
                    let result = EvidenceBenchmarkResult(
                        modelID: candidateModelID,
                        scoredAt: Date(),
                        durationSeconds: Date().timeIntervalSince(startedAt),
                        evidence: inspection.evidence,
                        score: EvidenceRuleEngine().score(
                            inspection.evidence,
                            pixelSharpness: inspection.pixelSharpness
                        ),
                        pixelSharpness: inspection.pixelSharpness
                    )
                    guard let current = completedScores.firstIndex(where: { $0.fileURL.path == candidate.fileURL.path }) else {
                        continue
                    }
                    completedScores[current].evidenceBenchmarkResults.removeAll { $0.modelID == candidateModelID }
                    completedScores[current].evidenceBenchmarkResults.append(result)
                    if let record = try? record(for: candidate.fileURL.path, modelContext: modelContext) {
                        try record.setEvidenceBenchmarkResults(completedScores[current].evidenceBenchmarkResults)
                        try saveScoreChanges(in: modelContext)
                    }
                    completed += 1
                } catch is CancellationError {
                    break
                } catch {
                    failed += 1
                    lastFailure = "\(candidate.filename): \(error.localizedDescription)"
                }
            }

            await evidenceService.unload()
            benchmarkProgress = .finished(completed: completed, failed: failed)
            isBenchmarking = false
            benchmarkTask = nil
            refreshModelDiskUsage()
            if completed == 0, let lastFailure {
                presentedError = "The evidence benchmark could not complete.\n\n\(lastFailure)"
            }
        }
    }

    func selectPhoto(_ id: UUID?) {
        selectedPhotoID = id
        persistSession()
    }

    func moveSelection(by offset: Int) {
        let photos = visiblePhotos
        guard !photos.isEmpty else { selectedPhotoID = nil; return }
        guard let selectedPhotoID, let index = photos.firstIndex(where: { $0.id == selectedPhotoID }) else {
            self.selectedPhotoID = photos[0].id
            return
        }
        self.selectedPhotoID = photos[min(photos.count - 1, max(0, index + offset))].id
        persistSession()
    }

    func markBurstWinner(_ winnerID: UUID, in burst: PhotoBurst, modelContext: ModelContext) {
        let burstIDs = Set(burst.photos.map(\.id))
        for index in completedScores.indices where burstIDs.contains(completedScores[index].id) {
            let isWinner = completedScores[index].id == winnerID
            let record = try? record(for: completedScores[index].fileURL.path, modelContext: modelContext)
            completedScores[index].isSelectedForExport = isWinner
            completedScores[index].isManuallyRejected = !isWinner
            record?.isSelectedForExport = isWinner
            record?.isManuallyRejected = !isWinner
        }
        selectedPhotoID = winnerID
        do { try saveScoreChanges(in: modelContext) }
        catch { presentedError = error.localizedDescription }
        persistSession()
    }

    func rankBurst(_ burst: PhotoBurst) {
        guard !isScoring, !isBenchmarking, !isDeepReviewing, !isGeminiBatchRunning,
              !isLoadingFolder, !isExporting, !isRankingBurst else { return }
        let candidates = BurstRankingCandidates.select(burst.photos)
        guard candidates.count >= 2 else { return }
        let modelID = benchmarkModelID
        isRankingBurst = true
        burstRecommendation = nil
        burstRankingMessage = "Preparing \(candidates.count) burst frames…"

        burstRankingTask = Task { [weak self] in
            guard let self else { return }
            await scorer.unload()
            if burstRankingServiceModelID != modelID {
                if let previous = burstRankingService { await previous.unload() }
                burstRankingService = LocalEvidenceService(modelID: modelID)
                burstRankingServiceModelID = modelID
            }
            guard let service = burstRankingService else { return }
            do {
                let response = try await service.rankBurst(
                    photoURLs: candidates.map(\.fileURL),
                    filenames: candidates.map(\.filename)
                ) { [weak self] message in
                    Task { @MainActor in self?.burstRankingMessage = message }
                }
                try Task.checkCancellation()
                let ranking = response.ranking.compactMap { index in
                    candidates.indices.contains(index - 1) ? candidates[index - 1].id : nil
                }
                guard let winnerID = ranking.first else {
                    throw SoccerShotsError.message("The burst model did not choose a valid winner.")
                }
                burstRecommendation = .init(
                    burstID: burst.id,
                    modelID: modelID,
                    winnerID: winnerID,
                    rankedPhotoIDs: ranking,
                    reason: response.reason,
                    observations: response.observations,
                    candidateCount: candidates.count,
                    totalFrameCount: burst.photos.count
                )
                burstRankingMessage = "AI recommendation ready"
            } catch is CancellationError {
                burstRankingMessage = "AI burst ranking cancelled"
            } catch {
                presentedError = "The burst could not be ranked.\n\n\(error.localizedDescription)"
                burstRankingMessage = "AI burst ranking failed"
            }
            isRankingBurst = false
            burstRankingTask = nil
        }
    }

    func stopBurstRanking(unloadModel: Bool = false) {
        burstRankingTask?.cancel()
        burstRankingTask = nil
        isRankingBurst = false
        if unloadModel, let service = burstRankingService {
            Task { await service.unload() }
            burstRankingService = nil
            burstRankingServiceModelID = nil
        }
    }

    func toggleExportSelection(for id: UUID, modelContext: ModelContext) {
        guard let photo = completedScores.first(where: { $0.id == id }) else { return }
        setExportSelection(!photo.isSelectedForExport, for: [id])
        commitExportSelections(for: [id], modelContext: modelContext)
    }

    func setVisibleExportSelection(_ selected: Bool, modelContext: ModelContext) {
        let ids = Set(visiblePhotos.map(\.id))
        guard !ids.isEmpty else { return }
        setExportSelection(selected, for: ids)
        commitExportSelections(for: ids, modelContext: modelContext)
    }

    /// Updates the gallery immediately while a pointer drag is in progress.
    /// SwiftData is committed once at the end of the drag to avoid a disk write
    /// for every card the pointer crosses.
    func setExportSelection(_ selected: Bool, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for index in completedScores.indices where ids.contains(completedScores[index].id) {
            completedScores[index].isSelectedForExport = selected
        }
    }

    func commitExportSelections(for ids: Set<UUID>, modelContext: ModelContext) {
        guard !ids.isEmpty else { return }
        let photos = completedScores.filter { ids.contains($0.id) }
        let selectedByPath = Dictionary(uniqueKeysWithValues: photos.map {
            ($0.fileURL.path, $0.isSelectedForExport)
        })
        do {
            let records = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
            for record in records {
                if let selected = selectedByPath[record.filepath] {
                    record.isSelectedForExport = selected
                }
            }
            try saveScoreChanges(in: modelContext)
        } catch {
            presentedError = error.localizedDescription
        }
        persistSession()
    }

    func toggleManualReject(for id: UUID, modelContext: ModelContext) {
        updatePhoto(id: id, modelContext: modelContext) { photo, record in
            photo.isManuallyRejected.toggle()
            record?.isManuallyRejected = photo.isManuallyRejected
        }
    }

    func setManualReviewLabel(_ label: ManualReviewLabel?, for id: UUID, modelContext: ModelContext) {
        updatePhoto(id: id, modelContext: modelContext) { photo, record in
            photo.manualReviewLabel = label
            record?.manualReviewLabelRaw = label?.rawValue
        }
    }

    func saveGeminiSettings(apiKey: String, geminiModelID: String) {
        do {
            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty { try keychain.saveGeminiAPIKey(trimmedKey) }
            let trimmedModel = geminiModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            self.geminiModelID = trimmedModel.isEmpty ? "gemini-3.1-pro-preview" : trimmedModel
            persistGeminiModel(self.geminiModelID)
            isGeminiConfigured = keychain.geminiAPIKey()?.isEmpty == false
            if isGeminiConfigured { refreshGeminiModels() }
        } catch { presentedError = error.localizedDescription }
    }

    func refreshGeminiModels() {
        guard !isRefreshingGeminiModels,
              let apiKey = keychain.geminiAPIKey(), !apiKey.isEmpty else {
            geminiModelStatus = "Save the Gemini API key before refreshing models."
            return
        }
        isRefreshingGeminiModels = true
        geminiModelStatus = "Querying models available to this API key…"
        Task { [weak self] in
            guard let self else { return }
            do {
                let models = try await geminiCatalog.list(apiKey: apiKey)
                availableGeminiModels = models
                if !models.contains(where: { $0.id == geminiModelID }), let recommended = models.first {
                    geminiModelID = recommended.id
                    persistGeminiModel(recommended.id)
                    geminiModelStatus = "The retired saved model was replaced with \(recommended.displayName ?? recommended.id)."
                } else {
                    geminiModelStatus = "Found \(models.count) compatible photo-review model\(models.count == 1 ? "" : "s")."
                }
            } catch {
                geminiModelStatus = error.localizedDescription
            }
            isRefreshingGeminiModels = false
        }
    }

    func selectGeminiModel(_ modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        geminiModelID = trimmed
        persistGeminiModel(trimmed)
    }

    func removeGeminiAPIKey() {
        do {
            try keychain.saveGeminiAPIKey("")
            isGeminiConfigured = false
        } catch { presentedError = error.localizedDescription }
    }

    func updateLocalModelID(_ modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != localModelID else { return }
        localModelID = trimmed
        UserDefaults.standard.set(trimmed, forKey: "SoccerShots.localModelID")
        scorer = LocalEvidenceService(modelID: trimmed)
        staleCachedScoreCount = completedScores.filter {
            $0.scoringVersion != EvidencePrompt.version || $0.scoringEngine != currentScoringEngine
        }.count
        isShowingStaleScoreWarning = staleCachedScoreCount > 0
    }

    func updateBenchmarkModelID(_ modelID: String) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != benchmarkModelID else { return }
        benchmarkModelID = trimmed
        UserDefaults.standard.set(trimmed, forKey: "SoccerShots.benchmarkModelID")
    }

    func refreshModelDiskUsage() {
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if let enumerator = FileManager.default.enumerator(
            at: ModelStorage.defaultDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                if let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
        }
        modelDiskUsageBytes = total
    }

    func runDeepReview(for id: UUID, modelContext: ModelContext) {
        guard !isDeepReviewing, !isGeminiBatchRunning, !isBenchmarking, !isExporting, !isRankingBurst,
              let index = completedScores.firstIndex(where: { $0.id == id }),
              let apiKey = keychain.geminiAPIKey(), !apiKey.isEmpty else {
            isShowingSettings = true
            return
        }
        let photo = completedScores[index]
        isDeepReviewing = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let catalog = try await geminiCatalog.list(apiKey: apiKey)
                let candidates = GeminiModelSelector.interactiveCandidates(preferred: geminiModelID, catalog: catalog)
                guard !candidates.isEmpty else {
                    throw SoccerShotsError.message("Gemini returned no current photo-review models for this API key.")
                }
                var review: DeepReview?
                var usedModel: String?
                var lastModelError: Error?
                for candidate in candidates {
                    do {
                        review = try await GeminiDeepReviewClient(modelID: candidate).review(
                            photoURL: photo.fileURL, localScore: photo.score, apiKey: apiKey
                        )
                        usedModel = candidate
                        break
                    } catch let error as GeminiHTTPError where error.definitelyRejectsModel {
                        lastModelError = error
                    }
                }
                guard let review, let usedModel else {
                    throw lastModelError ?? SoccerShotsError.message("No available Gemini model completed Deep Review.")
                }
                if usedModel != geminiModelID {
                    geminiModelID = usedModel
                    persistGeminiModel(usedModel)
                    geminiModelStatus = "Automatically switched to \(usedModel)."
                }
                guard let current = completedScores.firstIndex(where: { $0.id == id }) else { return }
                completedScores[current].deepReview = review
                if let record = try? record(for: photo.fileURL.path, modelContext: modelContext) {
                    try record.setDeepReview(review)
                    try saveScoreChanges(in: modelContext)
                }
            } catch { presentedError = error.localizedDescription }
            isDeepReviewing = false
        }
    }

    func startGeminiBatch(modelContext: ModelContext) {
        guard !isGeminiBatchRunning, !isBenchmarking, !isExporting, !isScoring, !isRankingBurst else { return }
        let photos = selectedForExport
        guard !photos.isEmpty else {
            presentedError = "Select at least one photo for Gemini Batch Review."
            return
        }
        guard let apiKey = keychain.geminiAPIKey(), !apiKey.isEmpty else {
            isShowingSettings = true
            return
        }

        isGeminiBatchRunning = true
        geminiBatchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let preparation = Task.detached(priority: .userInitiated) {
                    try await GeminiBatchClient().prepare(photos: photos) { index, total, filename in
                        Task { @MainActor [weak self] in
                            self?.geminiBatchProgress = .preparing(index: index, total: total, filename: filename)
                        }
                    }
                }
                let preparedBatch = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: {
                    preparation.cancel()
                }

                let catalog = try await geminiCatalog.list(apiKey: apiKey)
                let initialCandidates = GeminiModelSelector.batchCandidates(preferred: geminiModelID, catalog: catalog)
                guard !initialCandidates.isEmpty else {
                    throw SoccerShotsError.message("Gemini returned no current model suitable for discounted Batch scoring.")
                }
                try Task.checkCancellation()
                geminiBatchProgress = .submitting(index: 1, total: 1)
                let candidates = GeminiModelSelector.batchCandidates(preferred: geminiModelID, catalog: catalog)
                var submittedJob: GeminiBatchJob?
                var lastModelError: Error?
                for candidate in candidates {
                    do {
                        submittedJob = try await GeminiBatchClient().submit(
                            preparedBatch, modelID: candidate, apiKey: apiKey
                        )
                        break
                    } catch let error as GeminiHTTPError where error.definitelyRejectsModel {
                        lastModelError = error
                    }
                }
                guard let job = submittedJob else {
                    throw lastModelError ?? SoccerShotsError.message("No available Gemini model accepted the Batch request.")
                }
                if job.modelID != geminiModelID {
                    geminiModelID = job.modelID
                    persistGeminiModel(job.modelID)
                    geminiModelStatus = "Batch automatically selected \(job.modelID)."
                }
                activeGeminiBatchJobs.append(job)
                try geminiBatchStore.save(activeGeminiBatchJobs)
                try await pollGeminiBatches(apiKey: apiKey, modelContext: modelContext)
            } catch is CancellationError {
                geminiBatchProgress = activeGeminiBatchJobs.isEmpty
                    ? .idle
                    : .waiting(jobs: activeGeminiBatchJobs.count, photos: activeGeminiBatchJobs.reduce(0) { $0 + $1.photoPaths.count })
            } catch {
                presentedError = error.localizedDescription
            }
            isGeminiBatchRunning = false
            geminiBatchTask = nil
        }
    }

    func resumeGeminiBatches(modelContext: ModelContext) {
        guard !isGeminiBatchRunning, !isRankingBurst, !activeGeminiBatchJobs.isEmpty else { return }
        guard let apiKey = keychain.geminiAPIKey(), !apiKey.isEmpty else {
            isShowingSettings = true
            return
        }
        isGeminiBatchRunning = true
        geminiBatchTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await pollGeminiBatches(apiKey: apiKey, modelContext: modelContext)
            } catch is CancellationError {
                geminiBatchProgress = .waiting(
                    jobs: activeGeminiBatchJobs.count,
                    photos: activeGeminiBatchJobs.reduce(0) { $0 + $1.photoPaths.count }
                )
            } catch {
                presentedError = error.localizedDescription
            }
            isGeminiBatchRunning = false
            geminiBatchTask = nil
        }
    }

    func pauseGeminiBatchMonitoring() {
        geminiBatchTask?.cancel()
    }

    private func pollGeminiBatches(apiKey: String, modelContext: ModelContext) async throws {
        var completed = 0
        var failed = 0
        while !activeGeminiBatchJobs.isEmpty {
            try Task.checkCancellation()
            geminiBatchProgress = .waiting(
                jobs: activeGeminiBatchJobs.count,
                photos: activeGeminiBatchJobs.reduce(0) { $0 + $1.photoPaths.count }
            )
            var finishedNames: Set<String> = []

            for job in activeGeminiBatchJobs {
                try Task.checkCancellation()
                let result = try await GeminiBatchClient().status(of: job, apiKey: apiKey)
                switch result.state {
                case .pending, .running:
                    continue
                case .succeeded:
                    var refreshedScores = completedScores
                    for (path, score) in result.scoresByPath {
                        let scoredResult = ModelBenchmarkResult(
                            modelID: job.modelID,
                            scoredAt: Date(),
                            durationSeconds: 0,
                            score: score
                        )
                        if let index = refreshedScores.firstIndex(where: { $0.fileURL.path == path }) {
                            refreshedScores[index].geminiBatchResult = scoredResult
                        }
                        if let record = try record(for: path, modelContext: modelContext) {
                            try record.setGeminiBatchResult(scoredResult)
                        }
                        completed += 1
                        geminiBatchProgress = .importing(completed: completed, total: job.photoPaths.count)
                    }
                    failed += result.failedPaths.count
                    try saveScoreChanges(in: modelContext)
                    // Publish one complete snapshot so every visible card refreshes
                    // as soon as imported Gemini results have been persisted.
                    completedScores = refreshedScores
                    finishedNames.insert(job.name)
                case let .failed(message):
                    failed += job.photoPaths.count
                    presentedError = message
                    finishedNames.insert(job.name)
                }
            }

            if !finishedNames.isEmpty {
                activeGeminiBatchJobs.removeAll { finishedNames.contains($0.name) }
                try geminiBatchStore.save(activeGeminiBatchJobs)
            }
            if !activeGeminiBatchJobs.isEmpty {
                try await Task.sleep(for: .seconds(30))
            }
        }
        geminiBatchProgress = .finished(completed: completed, failed: failed)
        presentedNotice = "Gemini Batch Scoring finished: \(completed) photo\(completed == 1 ? "" : "s") scored, \(failed) failed. Gemma primary scores were not changed."
    }

    private func updatePhoto(
        id: UUID,
        modelContext: ModelContext,
        mutation: (inout ScoredPhoto, ScoreRecord?) -> Void
    ) {
        guard let index = completedScores.firstIndex(where: { $0.id == id }) else { return }
        let record = try? record(for: completedScores[index].fileURL.path, modelContext: modelContext)
        mutation(&completedScores[index], record)
        do { try saveScoreChanges(in: modelContext) }
        catch { presentedError = error.localizedDescription }
        persistSession()
    }

    private func persistGeminiModel(_ modelID: String) {
        UserDefaults.standard.set(modelID, forKey: "SoccerShots.geminiModelID")
    }

    private func saveScoreChanges(in modelContext: ModelContext) throws {
        try modelContext.save()
        do {
            let records = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
            // An empty database is never allowed to overwrite the last good backup.
            try scoreBackupStore.save(records: records)
        } catch {
            presentedError = "Scores were saved, but their safety backup could not be updated.\n\n\(error.localizedDescription)"
        }
    }

    private func beginFolderLoad(
        _ url: URL,
        restoring snapshot: SessionSnapshot?,
        modelContext: ModelContext
    ) {
        folderLoadingTask?.cancel()
        let loadID = UUID()
        folderLoadID = loadID
        isLoadingFolder = true
        isRestoringSession = snapshot != nil
        progress = .discovering
        activateFolderAccess(url)
        activeFolderBookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        folderLoadingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let discoveryTask = Task.detached(priority: .userInitiated) {
                    try PhotoDiscovery().discover(in: url)
                }
                let photos = try await withTaskCancellationHandler {
                    try await discoveryTask.value
                } onCancel: {
                    discoveryTask.cancel()
                }
                try Task.checkCancellation()
                guard folderLoadID == loadID else { return }
                try applyFolder(url, photos: photos, modelContext: modelContext)
                if let snapshot {
                    galleryFilter = snapshot.galleryFilter
                    gallerySort = snapshot.gallerySort
                    selectedPhotoID = snapshot.selectedPhotoPath.flatMap { path in
                        completedScores.first { $0.fileURL.path == path }?.id
                    } ?? visiblePhotos.first?.id
                }
                progress = .idle
                persistSession()
            } catch is CancellationError {
                guard folderLoadID == loadID else { return }
                progress = .idle
            } catch {
                guard folderLoadID == loadID else { return }
                if snapshot != nil { sessionStore.clear() }
                progress = .idle
                presentedError = snapshot == nil
                    ? error.localizedDescription
                    : "The previous session could not be restored. Choose the photo folder again.\n\n\(error.localizedDescription)"
            }
            guard folderLoadID == loadID else { return }
            folderLoadingTask = nil
            folderLoadID = nil
            isLoadingFolder = false
            isRestoringSession = false
        }
    }

    private func applyFolder(_ url: URL, photos: [DiscoveredPhoto], modelContext: ModelContext) throws {
        let records = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
        let cachedByPath = Dictionary(uniqueKeysWithValues: records.map { ($0.filepath, $0) })
        selectedFolder = url
        discoveredPhotos = photos
        if let checkpoint = s3BatchCheckpoint, checkpoint.folderPath == url.path,
           checkpoint.photoPaths.allSatisfy({ path in photos.contains(where: { $0.url.path == path }) }) {
            batchSelectedPhotoPaths = Set(checkpoint.photoPaths)
        } else {
            batchSelectedPhotoPaths = []
        }
        var staleCount = 0
        completedScores = photos.compactMap { photo in
            guard let record = cachedByPath[photo.url.path] else {
                return nil
            }
            let fileMatches = record.fileSize == photo.fileSize
                && abs(record.modificationDate.timeIntervalSince(photo.modificationDate)) < 0.001
            guard fileMatches else { return nil }
            guard record.cacheMatches(
                photo,
                scoringVersion: EvidencePrompt.version,
                scoringEngine: currentScoringEngine
            ) else {
                staleCount += 1
                return nil
            }
            guard let score = record.score else { return nil }
            return Self.photo(from: record, score: score)
        }
        staleCachedScoreCount = staleCount
        isShowingStaleScoreWarning = staleCount > 0
        selectedPhotoID = completedScores.first?.id
    }

    private func restoredFolder(from snapshot: SessionSnapshot) throws -> URL {
        if let bookmark = snapshot.folderBookmark {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), !isStale, FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        let fallback = URL(fileURLWithPath: snapshot.folderPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: fallback.path) else {
            throw SoccerShotsError.message("The folder no longer exists at \(snapshot.folderPath).")
        }
        return fallback
    }

    private func activateFolderAccess(_ url: URL) {
        securityScopedFolderURL?.stopAccessingSecurityScopedResource()
        securityScopedFolderURL = url.startAccessingSecurityScopedResource() ? url : nil
    }

    private func persistSession() {
        guard let folder = selectedFolder else { return }
        let selectedPath = completedScores.first { $0.id == selectedPhotoID }?.fileURL.path
        let snapshot = SessionSnapshot(
            folderPath: folder.path,
            folderBookmark: activeFolderBookmark,
            selectedPhotoPath: selectedPath,
            galleryFilter: galleryFilter,
            gallerySort: gallerySort,
            updatedAt: Date()
        )
        do { try sessionStore.save(snapshot) }
        catch { presentedError = error.localizedDescription }
    }

    private func record(for filepath: String, modelContext: ModelContext) throws -> ScoreRecord? {
        let records = try modelContext.fetch(FetchDescriptor<ScoreRecord>())
        return records.first { $0.filepath == filepath }
    }

    private static func photo(from record: ScoreRecord, score: PhotoScore) -> ScoredPhoto {
        .init(
            id: UUID(), fileURL: URL(fileURLWithPath: record.filepath), filename: record.filename,
            fileSize: record.fileSize, modificationDate: record.modificationDate,
            sessionFolder: URL(fileURLWithPath: record.sessionFolder), scoredAt: record.scoredAt,
            scoringVersion: record.scoringVersion, scoringEngine: record.scoringEngine,
            score: score, primaryEvidence: record.primaryEvidence,
            deepReview: record.deepReview, benchmarkResult: record.benchmarkResult,
            geminiBatchResult: record.geminiBatchResult,
            evidenceBenchmarkResults: record.evidenceBenchmarkResults,
            isPostProcessed: record.isPostProcessed,
            isManuallyRejected: record.isManuallyRejected,
            isSelectedForExport: record.isSelectedForExport,
            manualReviewLabel: record.manualReviewLabelRaw.flatMap { ManualReviewLabel(rawValue: $0) }
        )
    }
}
