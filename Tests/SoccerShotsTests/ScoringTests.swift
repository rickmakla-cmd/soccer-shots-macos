import Foundation
import CoreImage
import Testing
@testable import SoccerShots

@Suite("Validated SoccerShots rules")
struct ScoringTests {
    @Test func s3BatchManifestAndCheckpointPreserveStableJobIdentity() throws {
        let jobID = UUID().uuidString.lowercased()
        let checkpoint = SoccerShotsBatchCheckpoint(
            jobID: jobID,
            photoPaths: ["/photos/one.CR3", "/photos/two.CR3"],
            folderPath: "/photos",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            manifestData: Data("manifest".utf8)
        )
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SoccerShotsBatchCheckpointStore(directoryURL: folder)
        try store.save(checkpoint)
        #expect(store.load()?.jobID == jobID)
        #expect(store.load()?.photoPaths == checkpoint.photoPaths)
        #expect(store.load()?.manifestData == checkpoint.manifestData)
        store.clear()
        #expect(store.load() == nil)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func s3BatchHashesAreStableAndUseSHA256() {
        #expect(SoccerShotsS3BatchClient.sha256(data: Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SoccerShotsS3Configuration(bucket: "private-bucket", inputPrefix: "../other", resultPrefix: "results") == nil)
        #expect(SoccerShotsS3Configuration(bucket: "private-bucket", inputPrefix: "same", resultPrefix: "same") == nil)
    }

    @Test func awsConnectionSettingsAreLoadedFromLocalPreferences() throws {
        let suiteName = "SoccerShotsTests.aws-config.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(AWSServerConfiguration.load(from: defaults) == nil)
        let configuration = AWSServerConfiguration(
            instanceID: "i-test-instance",
            region: "us-test-1",
            profile: "test-profile"
        )
        configuration.save(to: defaults)
        #expect(AWSServerConfiguration.load(from: defaults) == configuration)

        let storage = try #require(SoccerShotsS3Configuration(
            bucket: "private-bucket",
            inputPrefix: "input-prefix",
            resultPrefix: "result-prefix"
        ))
        storage.save(to: defaults)
        #expect(SoccerShotsS3Configuration.load(from: defaults) == storage)
    }

    @Test func qwen9IsThePrimaryDefaultAndOnlyTheLegacyDefaultMigrates() {
        #expect(LocalEvidenceService.resolvedPrimaryModelID(savedModelID: nil) == LocalEvidenceService.defaultPrimaryModelID)
        #expect(LocalEvidenceService.resolvedPrimaryModelID(savedModelID: "") == LocalEvidenceService.defaultPrimaryModelID)
        #expect(LocalEvidenceService.resolvedPrimaryModelID(savedModelID: LocalEvidenceService.legacyPrimaryModelID) == LocalEvidenceService.defaultPrimaryModelID)
        #expect(LocalEvidenceService.resolvedPrimaryModelID(savedModelID: "custom/model") == "custom/model")
    }

    @Test func preparedImageDetectsBlankFrames() throws {
        func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(
                data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            return try #require(context.makeImage())
        }
        let blackCG = try solidImage(red: 0, green: 0, blue: 0)
        let visibleCG = try solidImage(red: 0.1, green: 0.5, blue: 0.2)

        #expect(ImagePreparer.isEffectivelyBlack(blackCG))
        #expect(!ImagePreparer.isEffectivelyBlack(visibleCG))
    }

    @Test func compositeExcludesNullableBallScore() throws {
        let json = """
        {"auto_reject":false,"sharpness_score":8,"face_eyes_score":8,"peak_action_score":9,"ball_in_frame_score":null,"exposure_score":7,"composition_score":6,"convergence_score":8,"lightroom_suggestions":[],"develop_settings":{},"keep_recommendation":true,"reject_reason":null,"jersey_number":"7","jersey_color":"blue","action_type":"celebration"}
        """
        let score = try ScoringParser().parse(json)
        #expect(score.composite == 8.0)
        #expect(score.ballInFrame == nil)
        #expect(score.keepRecommendation)
    }

    @Test func sharpnessAtTwoAlwaysAutoRejects() throws {
        let score = try ScoringParser().parse("""
        {"auto_reject":false,"sharpness_score":2,"keep_recommendation":true,"action_type":"shot"}
        """)
        #expect(score.autoReject)
        #expect(score.composite == 0)
        #expect(!score.keepRecommendation)
        #expect(score.actionType == .unknown)
    }

    @Test func advisoryScoringDoesNotTurnModelSharpnessIntoHardReject() throws {
        let score = try ScoringParser().parse("""
        {"auto_reject":true,"sharpness_score":2,"face_eyes_score":5,"peak_action_score":7,"ball_in_frame_score":7,"exposure_score":7,"composition_score":6,"convergence_score":6,"keep_recommendation":false,"action_type":"shot"}
        """, enforceAutoReject: false)

        #expect(!score.autoReject)
        #expect(score.composite > 0)
        #expect(!score.keepRecommendation)
    }

    @Test func parserExtractsFencedJSONAndRepairsTrailingComma() throws {
        let score = try ScoringParser().parse("""
        Here is the result:
        ```json
        {"auto_reject":true,"sharpness_score":1,"reject_reason":"Blurred face",}
        ```
        """)
        #expect(score.autoReject)
        #expect(score.rejectReason == "Blurred face")
    }

    @Test func parserAcceptsResolveSuggestionsAndLegacyCachedSuggestions() throws {
        let current = try ScoringParser().parse("""
        {"sharpness_score":8,"face_eyes_score":8,"peak_action_score":9,"ball_in_frame_score":7,"exposure_score":7,"composition_score":8,"convergence_score":9,"resolve_suggestions":["Raise exposure slightly"]}
        """)
        let legacy = try ScoringParser().parse("""
        {"sharpness_score":8,"face_eyes_score":8,"peak_action_score":9,"ball_in_frame_score":7,"exposure_score":7,"composition_score":8,"convergence_score":9,"lightroom_suggestions":["Legacy cached guidance"]}
        """)

        #expect(current.lightroomSuggestions == ["Raise exposure slightly"])
        #expect(legacy.lightroomSuggestions == ["Legacy cached guidance"])
    }

    @Test func rawJPEGPairPrefersRAW() {
        let date = Date()
        let raw = DiscoveredPhoto(id: URL(fileURLWithPath: "/game/IMG_1.CR3"), url: URL(fileURLWithPath: "/game/IMG_1.CR3"), fileSize: 10, modificationDate: date, captureDate: nil)
        let jpeg = DiscoveredPhoto(id: URL(fileURLWithPath: "/game/IMG_1.jpg"), url: URL(fileURLWithPath: "/game/IMG_1.jpg"), fileSize: 5, modificationDate: date, captureDate: nil)
        let result = PhotoDiscovery.preferRAW([jpeg, raw])
        #expect(result.count == 1)
        #expect(result[0].url.pathExtension.lowercased() == "cr3")
    }

    @Test func resolveTransferUsesScoreBandsAndPreservesStarMapping() {
        #expect(ResolveStudioService.category(for: samplePhoto(composite: 8.0)) == "Keepers")
        #expect(ResolveStudioService.category(for: samplePhoto(composite: 7.0)) == "Near Miss")
        #expect(ResolveStudioService.category(for: samplePhoto(composite: 6.0)) == "Review")
        #expect(ResolveStudioService.category(for: samplePhoto(composite: 5.9)) == "Rejects")
        #expect(ResolveStudioService.rating(for: 9.0) == 5)
        #expect(ResolveStudioService.rating(for: 7.5) == 4)
        #expect(ResolveStudioService.rating(for: 6.0) == 3)
    }

    @Test func galleryFiltersRespectModelRecommendationAndManualReject() {
        let keeper = samplePhoto(composite: 8.0)
        let nearMiss = samplePhoto(composite: 7.0)
        let review = samplePhoto(composite: 6.0)
        let reject = samplePhoto(composite: 5.9)

        #expect(GalleryFilter.keepers.includes(keeper))
        #expect(GalleryFilter.nearMiss.includes(nearMiss))
        #expect(GalleryFilter.review.includes(review))
        #expect(GalleryFilter.rejects.includes(reject))

        var rejected = keeper
        rejected.isManuallyRejected = true
        #expect(GalleryFilter.manuallyRejected.includes(rejected))
        #expect(!GalleryFilter.keepers.includes(rejected))
    }

    @Test func burstGroupingMapsOnlyScoredNeighboringFrames() {
        let start = Date(timeIntervalSince1970: 1_000)
        let discovered = [
            discoveredPhoto("IMG_1.jpg", captureDate: start),
            discoveredPhoto("IMG_2.jpg", captureDate: start.addingTimeInterval(0.8)),
            discoveredPhoto("IMG_3.jpg", captureDate: start.addingTimeInterval(5))
        ]
        let scored = [
            samplePhoto(composite: 7.2, filename: "IMG_1.jpg"),
            samplePhoto(composite: 8.4, filename: "IMG_2.jpg"),
            samplePhoto(composite: 9.1, filename: "IMG_3.jpg")
        ]

        let bursts = BurstGrouping.make(discovered: discovered, scored: scored)
        #expect(bursts.count == 1)
        #expect(bursts[0].photos.count == 2)
        #expect(bursts[0].bestScore == 8.4)
    }

    @Test func sessionStoreRoundTripsReviewPosition() throws {
        let suite = "SoccerShotsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(defaults: defaults, key: "session")
        let snapshot = SessionSnapshot(
            folderPath: "/game", folderBookmark: Data([1, 2, 3]),
            selectedPhotoPath: "/game/IMG_2.jpg", galleryFilter: .nearMiss,
            gallerySort: .filename, updatedAt: Date(timeIntervalSince1970: 500)
        )

        try store.save(snapshot)
        #expect(store.load() == snapshot)
        store.clear()
        #expect(store.load() == nil)
    }

    @Test func geminiBatchStoreRoundTripsDurableJobs() throws {
        let suite = "SoccerShotsBatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = GeminiBatchStore(defaults: defaults, key: "jobs")
        let job = GeminiBatchJob(
            name: "batches/123", modelID: "gemini-2.5-pro",
            photoPaths: ["/game/IMG_1.CR3", "/game/IMG_2.CR3"],
            submittedAt: Date(timeIntervalSince1970: 100)
        )

        try store.save([job])
        #expect(store.load() == [job])
    }

    @Test func geminiBatchJobRestoresJobsSavedBeforeFileInputs() throws {
        let data = Data(#"[{"name":"batches/old","modelID":"gemini-3.1-pro-preview","photoPaths":["/game/IMG.CR3"],"submittedAt":100}]"#.utf8)
        let jobs = try JSONDecoder().decode([GeminiBatchJob].self, from: data)

        #expect(jobs.count == 1)
        #expect(jobs[0].name == "batches/old")
        #expect(jobs[0].requestKeys == nil)
    }

    @Test func geminiBatchRequestOmitsLocalFilesystemDetails() throws {
        let request = try GeminiBatchClient.requestObject(jpegData: Data([0x01, 0x02]))
        let encoded = try JSONSerialization.data(withJSONObject: request)
        let text = try #require(String(data: encoded, encoding: .utf8))

        #expect(!text.contains("photoPath"))
        #expect(!text.contains("/Users/"))
        #expect(!text.contains("/Volumes/"))
    }

    @Test func geminiBatchBuildsOneKeyedJSONLInputFile() throws {
        let requests = [
            try GeminiBatchClient.requestObject(jpegData: Data([0x01]), key: "photo-0"),
            try GeminiBatchClient.requestObject(jpegData: Data([0x02]), key: "photo-1")
        ]

        let data = try GeminiBatchClient.jsonLinesData(requests: requests)
        let lines = data.split(separator: 0x0A)
        #expect(lines.count == 2)
        let first = try #require(JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        let second = try #require(JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
        #expect(first["key"] as? String == "photo-0")
        #expect(second["key"] as? String == "photo-1")
        #expect(first["request"] != nil)
        #expect(first["metadata"] == nil)
    }

    @Test func geminiFileBatchSubmissionReferencesUploadedFile() throws {
        let data = try GeminiBatchClient.fileBatchBodyData(fileName: "files/soccer-input")
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let batch = try #require(object["batch"] as? [String: Any])
        let input = try #require(batch["input_config"] as? [String: Any])
        #expect(input["file_name"] as? String == "files/soccer-input")
        #expect(input["requests"] == nil)
    }

    @Test func geminiFileBatchMapsOutOfOrderResultsByKey() throws {
        let job = GeminiBatchJob(
            name: "batches/file", modelID: "gemini-3.1-pro-preview",
            photoPaths: ["/game/FAILED.CR3", "/game/SCORED.CR3"], submittedAt: .now,
            requestKeys: ["photo-0", "photo-1"]
        )
        let scoreJSON = #"{"auto_reject":false,"sharpness_score":8,"face_eyes_score":8,"peak_action_score":9,"ball_in_frame_score":7,"exposure_score":7,"composition_score":8,"convergence_score":9,"lightroom_suggestions":[],"develop_settings":{},"keep_recommendation":true}"#
        let encodedScore = try #require(String(data: JSONEncoder().encode(scoreJSON), encoding: .utf8))
        let response = Data("""
        {"key":"photo-1","response":{"candidates":[{"content":{"parts":[{"text":\(encodedScore)}]}}]}}
        {"key":"photo-0","error":{"message":"image rejected"}}
        """.utf8)

        let result = try GeminiBatchClient.parseFileResults(response, job: job)
        #expect(result.state == .succeeded)
        #expect(result.scoresByPath["/game/SCORED.CR3"]?.composite == 8.3)
        #expect(result.scoresByPath["/game/FAILED.CR3"] == nil)
        #expect(result.failedPaths == ["/game/FAILED.CR3"])
    }

    @Test func geminiFileBatchFindsResultFileAcrossDocumentedStatusShapes() throws {
        let resource = Data(#"{"state":"JOB_STATE_SUCCEEDED","dest":{"fileName":"files/resource-output"}}"#.utf8)
        let operation = Data(#"{"metadata":{"state":"JOB_STATE_SUCCEEDED"},"response":{"responsesFile":"files/operation-output"}}"#.utf8)

        #expect(try GeminiBatchClient.outputFileName(in: resource) == "files/resource-output")
        #expect(try GeminiBatchClient.outputFileName(in: operation) == "files/operation-output")
    }

    @Test func geminiBatchReadsLongRunningOperationStatus() throws {
        let job = GeminiBatchJob(
            name: "batches/123", modelID: "gemini-3.7-flash",
            photoPaths: ["/game/IMG_1.CR3"], submittedAt: .now
        )
        let scoreJSON = #"{"auto_reject":false,"sharpness_score":8,"face_eyes_score":8,"peak_action_score":9,"ball_in_frame_score":7,"exposure_score":7,"composition_score":8,"convergence_score":9,"lightroom_suggestions":[],"develop_settings":{},"keep_recommendation":true}"#
        let encodedScore = try #require(String(data: JSONEncoder().encode(scoreJSON), encoding: .utf8))
        let response = Data("""
        {
          "name": "batches/123",
          "done": true,
          "metadata": {"state": "JOB_STATE_SUCCEEDED"},
          "response": {"inlinedResponses": {"inlinedResponses": [
            {"response": {"candidates": [{"content": {"parts": [{"text": \(encodedScore)}]}}]}}
          ]}}
        }
        """.utf8)

        let result = try GeminiBatchClient.parseStatus(response, job: job)
        #expect(result.state == .succeeded)
        #expect(result.scoresByPath["/game/IMG_1.CR3"]?.composite == 8.3)
        #expect(result.failedPaths.isEmpty)
    }

    @Test func geminiBatchImportsAbbreviatedAutoRejectResponse() throws {
        let job = GeminiBatchJob(
            name: "batches/auto-reject", modelID: "gemini-3.1-pro-preview",
            photoPaths: ["/game/BLUR.CR3"], submittedAt: .now
        )
        let scoreJSON = #"{"auto_reject":true,"sharpness_score":1,"reject_reason":"Focus miss"}"#
        let encodedScore = try #require(String(data: JSONEncoder().encode(scoreJSON), encoding: .utf8))
        let response = Data("""
        {
          "name": "batches/auto-reject",
          "done": true,
          "metadata": {"state": "BATCH_STATE_SUCCEEDED"},
          "response": {"inlinedResponses": {"inlinedResponses": [
            {"response": {"candidates": [{"content": {"parts": [{"text": \(encodedScore)}]}}]}}
          ]}}
        }
        """.utf8)

        let result = try GeminiBatchClient.parseStatus(response, job: job)
        #expect(result.state == .succeeded)
        #expect(result.scoresByPath["/game/BLUR.CR3"]?.autoReject == true)
        #expect(result.scoresByPath["/game/BLUR.CR3"]?.composite == 0)
        #expect(result.failedPaths.isEmpty)
    }

    @Test func geminiBatchReadsResourceStatus() throws {
        let job = GeminiBatchJob(
            name: "batches/456", modelID: "gemini-3.7-flash",
            photoPaths: ["/game/IMG_2.CR3"], submittedAt: .now
        )
        let response = Data(#"{"name":"batches/456","state":"BATCH_STATE_RUNNING"}"#.utf8)

        let result = try GeminiBatchClient.parseStatus(response, job: job)
        #expect(result.state == .running)
    }

    @Test func evidenceRulesCapBackFacingSubjectAndSevereObstruction() {
        let evidence = PhotoEvidence(
            primarySubject: "foreground player facing away",
            faceVisibility: .obscured, faceSharpness: .indeterminate,
            subjectSharpness: .sharp, subjectScale: .medium, subjectOrientation: .awayFromCamera,
            actionMoment: .strong, actionCue: .routineRunning,
            ballRelevance: .relevant, emotion: .unseen,
            foregroundObstruction: .severe, backgroundClutter: .moderate,
            emptySpace: nil, framingQuality: nil, subjectIsolation: nil,
            exposureQuality: .good, confidence: 0.9,
            observations: ["Fence crosses the player."]
        )

        let score = EvidenceRuleEngine().score(evidence)
        #expect(score.faceEyes == 2)
        #expect(score.composition == 1)
        #expect(score.peakAction == 5)
        #expect(score.convergence == 4)
        #expect(!score.keepRecommendation)
    }

    @Test func adjustableExposureDoesNotChangeCompositeOrKeeperDecision() {
        func evidence(exposure: ExposureQuality) -> PhotoEvidence {
            PhotoEvidence(
                primarySubject: "player carrying the ball",
                faceVisibility: .profile, faceSharpness: .usable,
                subjectSharpness: .sharp, subjectScale: .medium, subjectOrientation: .sideOn,
                actionMoment: .strong, actionCue: .athleticMotion,
                ballRelevance: .relevant, emotion: .visible,
                foregroundObstruction: .none, backgroundClutter: .minor,
                emptySpace: .minor, framingQuality: .balanced, subjectIsolation: .adequate,
                exposureQuality: exposure, confidence: 0.9, observations: []
            )
        }

        let rules = EvidenceRuleEngine()
        let correctlyExposed = rules.score(evidence(exposure: .good), pixelSharpness: 8)
        let recoverablyUnderexposed = rules.score(evidence(exposure: .recoverable), pixelSharpness: 8)

        #expect(correctlyExposed.exposure == 9)
        #expect(recoverablyUnderexposed.exposure == 7)
        #expect(correctlyExposed.composite == recoverablyUnderexposed.composite)
        #expect(correctlyExposed.keepRecommendation == recoverablyUnderexposed.keepRecommendation)
    }

    @Test func evidenceRulesUseSubjectSharpnessAndLooseFraming() throws {
        let evidence = PhotoEvidence(
            primarySubject: "back-facing player running toward the ball",
            faceVisibility: .obscured, faceSharpness: .blurred,
            subjectSharpness: .usable, subjectScale: .medium, subjectOrientation: .awayFromCamera,
            actionMoment: .strong, actionCue: .routineRunning,
            ballRelevance: .relevant, emotion: .unseen,
            foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: .severe, framingQuality: .loose, subjectIsolation: .weak,
            exposureQuality: .good, confidence: 0.9,
            observations: ["The player is approaching the ball."]
        )

        let score = EvidenceRuleEngine().score(evidence)
        #expect(score.faceEyes == 2)
        #expect(score.sharpness == 7)
        #expect(score.peakAction == 5)
        let composition = try #require(score.composition)
        #expect(composition <= 3)
        #expect(!score.autoReject)
        #expect(!score.keepRecommendation)
    }

    @Test func decisiveActionDoesNotLoseConvergenceBecauseFaceIsHidden() {
        let evidence = PhotoEvidence(
            primarySubject: "goalkeeper at full extension",
            faceVisibility: .absent, faceSharpness: .indeterminate,
            subjectSharpness: .sharp, subjectScale: .medium, subjectOrientation: .awayFromCamera,
            actionMoment: .peak, actionCue: .saveAttempt,
            ballRelevance: .central, emotion: .unseen,
            foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: .moderate, framingQuality: .balanced, subjectIsolation: .adequate,
            exposureQuality: .good, confidence: 0.9, observations: []
        )

        let score = EvidenceRuleEngine().score(evidence, pixelSharpness: 8)
        #expect(score.faceEyes == 2)
        #expect(score.sharpness == 8)
        #expect(score.convergence == 8)
        #expect(score.composite >= 6.5)
        #expect(score.keepRecommendation == (score.composite >= ScoreThresholds.keeper))
    }

    @Test func measuredPixelSharpnessOverridesModelSharpnessClaim() {
        let evidence = PhotoEvidence(
            primarySubject: "player", faceVisibility: .profile, faceSharpness: .sharp,
            subjectSharpness: .sharp, subjectScale: .medium, subjectOrientation: .sideOn,
            actionMoment: .strong, actionCue: .athleticMotion,
            ballRelevance: .relevant, emotion: .neutral,
            foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: .minor, framingQuality: .balanced, subjectIsolation: .adequate,
            exposureQuality: .good, confidence: 0.9, observations: []
        )

        let score = EvidenceRuleEngine().score(evidence, pixelSharpness: 4.5)
        #expect(score.sharpness == 4.5)
    }

    @Test func pixelSharpnessCannotEraseSofterSubjectEvidence() {
        let evidence = PhotoEvidence(
            primarySubject: "foreground player", faceVisibility: .profile, faceSharpness: .usable,
            subjectSharpness: .usable, subjectScale: .medium, subjectOrientation: .sideOn,
            actionMoment: .strong, actionCue: .athleticMotion,
            ballRelevance: .relevant, emotion: .neutral,
            foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: .minor, framingQuality: .balanced, subjectIsolation: .adequate,
            exposureQuality: .good, confidence: 0.9, observations: []
        )

        let score = EvidenceRuleEngine().score(evidence, pixelSharpness: 9)
        #expect(score.sharpness == 7)
    }

    @Test func burstRankingParserRequiresACompleteUniqueRanking() throws {
        let valid = try BurstRankingParser().parse(
            #"{"winner_index":2,"ranking":[2,1,3],"reason":"frame 2 shows contact","observations":["ball on foot"]}"#,
            frameCount: 3
        )
        #expect(valid.winnerIndex == 2)
        #expect(valid.ranking == [2, 1, 3])

        #expect(throws: SoccerShotsError.self) {
            try BurstRankingParser().parse(
                #"{"winner_index":2,"ranking":[2,2,3],"reason":"duplicate","observations":[]}"#,
                frameCount: 3
            )
        }
    }

    @Test func burstCandidateSelectionIsDeterministicAndKeepsEndpoints() {
        let selected = BurstRankingCandidates.select(Array(0..<20))
        #expect(selected.count == 12)
        #expect(selected.first == 0)
        #expect(selected.last == 19)
        #expect(selected == BurstRankingCandidates.select(Array(0..<20)))
    }

    @Test func measuredPixelsControlBlurRejectionWhenAvailable() {
        let evidence = PhotoEvidence(
            primarySubject: "player", faceVisibility: .profile, faceSharpness: .blurred,
            subjectSharpness: .blurred, subjectScale: .medium, subjectOrientation: .sideOn,
            actionMoment: .strong, actionCue: .athleticMotion,
            ballRelevance: .relevant, emotion: .neutral,
            foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: .minor, framingQuality: .balanced, subjectIsolation: .adequate,
            exposureQuality: .good, confidence: 0.9, observations: []
        )

        #expect(!EvidenceRuleEngine().score(evidence, pixelSharpness: 8).autoReject)
        #expect(EvidenceRuleEngine().score(evidence, pixelSharpness: 2).autoReject)
    }

    @Test func pixelSharpnessMappingIsBoundedAndMonotonic() {
        #expect(PixelSharpnessAnalyzer.score(edgeStrength: 0) == 2)
        #expect(PixelSharpnessAnalyzer.score(edgeStrength: 18) == 2)
        #expect(PixelSharpnessAnalyzer.score(edgeStrength: 49) == 5.5)
        #expect(PixelSharpnessAnalyzer.score(edgeStrength: 80) == 9)
        #expect(PixelSharpnessAnalyzer.score(edgeStrength: 500) == 9)
    }

    @Test func evidenceParserReadsCategoricalJSON() throws {
        let json = #"{"primary_subject":"goalkeeper","face_visibility":"profile","face_sharpness":"usable","subject_scale":"medium","action_moment":"peak","ball_relevance":"central","emotion":"visible","foreground_obstruction":"none","background_clutter":"minor","exposure_quality":"good","confidence":0.85,"observations":["Keeper is fully extended."]}"#
        let evidence = try EvidenceParser().parse("result:\n\(json)")

        #expect(evidence.faceVisibility == .profile)
        #expect(evidence.actionMoment == .peak)
        #expect(evidence.ballRelevance == .central)
        #expect(evidence.confidence == 0.85)
    }

    @Test func evidenceParserToleratesDescriptiveOmissionsAndNormalizesFaceSharpness() throws {
        let json = #"{"face_visibility":"absent","face_sharpness":"absent","subject_sharpness":"soft","subject_scale":"medium","subject_orientation":"away_from_camera","subject_horizontal_position":"right","action_moment":"ordinary","action_cue":"positioning","ball_relevance":"absent","emotion":"unseen","foreground_obstruction":"none","background_clutter":"moderate","empty_space":"moderate","framing_quality":"balanced","subject_isolation":"weak","exposure_quality":"good"}"#
        let evidence = try EvidenceParser().parse(json)

        #expect(evidence.faceSharpness == .indeterminate)
        #expect(evidence.primarySubject.isEmpty)
        #expect(evidence.confidence == 0)
        #expect(evidence.observations.isEmpty)
        #expect(evidence.ballRelevance == .absent)
        #expect(evidence.exposureQuality == .good)
    }

    @Test func evidenceCorrectionsFlowIntoRuleBasedScoreWithoutChangingCompositeInputs() throws {
        let json = #"{"primary_subject":"player","face_visibility":"profile","face_sharpness":"usable","subject_scale":"medium","action_moment":"strong","ball_relevance":"relevant","emotion":"visible","foreground_obstruction":"none","background_clutter":"minor","exposure_quality":"recoverable","confidence":0.9,"observations":[],"lightroom_suggestions":["Lift the subject"],"develop_settings":{"Exposure2012":0.40,"Highlights2012":"-20","Shadows2012":"30.0"}}"#
        let evidence = try EvidenceParser().parse(json)
        let score = EvidenceRuleEngine().score(evidence)

        #expect(score.lightroomSuggestions == ["Exposure: +0.25", "Highlights: -20", "Shadows: 15"])
        #expect(score.developSettings.exposure2012 == "+0.25")
        #expect(score.developSettings.highlights2012 == -20)
        #expect(score.developSettings.shadows2012 == 15)
        #expect(score.composite > 0)
    }

    @Test func evidenceVisionProbeAcceptsNaturalColorNamesAndFormatting() {
        #expect(EvidenceVisionProbe.passes("LEFT=pink; RIGHT=bright yellow"))
        #expect(EvidenceVisionProbe.passes(#"{"left":"purple","right":"gold"}"#))
        #expect(EvidenceVisionProbe.passes("The right side is golden; the left side is fuchsia."))
        #expect(!EvidenceVisionProbe.passes("LEFT=yellow; RIGHT=magenta"))
        #expect(!EvidenceVisionProbe.passes("I cannot see an image."))
    }

    @Test func geminiSelectorReplacesRetiredPreferredModelFromLiveCatalog() {
        let models = [
            remoteModel("gemini-3.1-pro-preview", methods: ["generateContent"]),
            remoteModel("gemini-3.6-flash", methods: ["generateContent", "batchGenerateContent"])
        ]

        #expect(
            GeminiModelSelector.interactiveCandidates(
                preferred: "gemini-2.5-pro", catalog: models
            ).first == "gemini-3.1-pro-preview"
        )
        #expect(
            GeminiModelSelector.batchCandidates(
                preferred: "gemini-2.5-pro", catalog: models
            ) == ["gemini-3.6-flash"]
        )
    }

    @Test func geminiBatchSelectorPrefersExplicitBatchCapability() {
        let models = [
            remoteModel("gemini-3.7-flash", methods: ["generateContent"]),
            remoteModel("gemini-3.6-flash", methods: ["generateContent", "batchGenerateContent"]),
            remoteModel("text-embedding-999", methods: ["generateContent", "batchGenerateContent"])
        ]

        #expect(
            GeminiModelSelector.batchCandidates(
                preferred: "gemini-3.7-flash", catalog: models
            ) == ["gemini-3.6-flash"]
        )
    }

    @Test func geminiFallbackOnlyRetriesDefiniteModelRejection() {
        #expect(GeminiHTTPError(
            statusCode: 404,
            serverMessage: "This model is no longer available to new users."
        ).definitelyRejectsModel)
        #expect(!GeminiHTTPError(
            statusCode: 429,
            serverMessage: "Model quota exceeded."
        ).definitelyRejectsModel)
        #expect(!GeminiHTTPError(
            statusCode: 403,
            serverMessage: "Billing is not enabled."
        ).definitelyRejectsModel)
    }

    @Test func discoveryChecksCancellationBeforeTouchingFolder() {
        struct Stop: Error {}
        #expect(throws: Stop.self) {
            try PhotoDiscovery().discover(
                in: URL(fileURLWithPath: "/folder-that-should-not-be-read"),
                cancellationCheck: { throw Stop() }
            )
        }
    }

    private func remoteModel(_ id: String, methods: [String]) -> GeminiRemoteModel {
        GeminiRemoteModel(name: "models/\(id)", displayName: id, supportedGenerationMethods: methods)
    }

    @Test func benchmarkSamplingSpansTheWholeSortedRange() {
        let values = Array(0..<10)
        #expect(BenchmarkAnalysis.evenlySpaced(values, count: 4) == [0, 3, 6, 9])
        #expect(BenchmarkAnalysis.evenlySpaced(values, count: 1) == [5])
        #expect(BenchmarkAnalysis.evenlySpaced(values, count: 20) == values)
        #expect(BenchmarkAnalysis.evenlySpaced(values, count: 0).isEmpty)
    }

    @Test func benchmarkSummaryKeepsPrimaryAndCandidateSeparate() throws {
        var first = samplePhoto(composite: 7.0, filename: "IMG_1.jpg")
        var second = samplePhoto(composite: 8.0, filename: "IMG_2.jpg")
        var candidateOne = first.score
        candidateOne.composite = 8.0
        candidateOne.keepRecommendation = true
        var candidateTwo = second.score
        candidateTwo.composite = 7.0
        candidateTwo.keepRecommendation = false
        first.benchmarkResult = ModelBenchmarkResult(
            modelID: "gemma-4", scoredAt: .distantPast, durationSeconds: 12, score: candidateOne
        )
        second.benchmarkResult = ModelBenchmarkResult(
            modelID: "gemma-4", scoredAt: .distantPast, durationSeconds: 18, score: candidateTwo
        )

        let summary = try #require(BenchmarkAnalysis.summary(for: [first, second]))
        #expect(summary.completed == 2)
        #expect(summary.averageBaseline == 7.5)
        #expect(summary.averageCandidate == 7.5)
        #expect(summary.averageDelta == 0)
        #expect(summary.keeperAgreementRate == 0)
        #expect(summary.averageDurationSeconds == 15)
        #expect(first.score.composite == 7.0)
        #expect(second.score.composite == 8.0)
    }

    @Test func evidenceSummaryKeepsSeparateResultsForEachCandidateModel() throws {
        var photo = samplePhoto(composite: 8.0)
        var qwen4Score = photo.score
        qwen4Score.composite = 6.0
        var qwen9Score = photo.score
        qwen9Score.composite = 5.0
        let evidence = PhotoEvidence(
            primarySubject: "player", faceVisibility: .profile, faceSharpness: .usable,
            subjectSharpness: nil, subjectScale: .medium, subjectOrientation: nil,
            actionMoment: .strong, actionCue: nil, ballRelevance: .relevant,
            emotion: .visible, foregroundObstruction: .none, backgroundClutter: .minor,
            emptySpace: nil, framingQuality: nil, subjectIsolation: nil,
            exposureQuality: .good, confidence: 0.8, observations: []
        )
        photo.evidenceBenchmarkResults = [
            .init(modelID: "qwen-4b", scoredAt: .distantPast, durationSeconds: 10, evidence: evidence, score: qwen4Score),
            .init(modelID: "qwen-9b", scoredAt: .now, durationSeconds: 20, evidence: evidence, score: qwen9Score)
        ]

        let summary = try #require(EvidenceBenchmarkAnalysis.summary(for: [photo], modelID: "qwen-9b"))
        #expect(summary.completed == 1)
        #expect(summary.averageCandidate == 5.0)
        #expect(summary.averageDelta == -3.0)
        #expect(photo.evidenceBenchmarkResults.count == 2)
    }

    @Test func evidenceBenchmarkUsesOnlySelectedPhotosFromTheVisibleFilter() {
        var first = samplePhoto(composite: 8.0, filename: "IMG_1.jpg")
        let second = samplePhoto(composite: 7.0, filename: "IMG_2.jpg")
        var third = samplePhoto(composite: 6.0, filename: "IMG_3.jpg")
        first.isSelectedForExport = true
        third.isSelectedForExport = true

        let visiblePhotos = [first, second]
        let selected = EvidenceBenchmarkAnalysis.selectedCandidates(from: visiblePhotos)
        #expect(selected.map(\.filename) == ["IMG_1.jpg"])
    }

    @Test func consensusReportsVotesWithoutAveragingModelScores() throws {
        var photo = samplePhoto(composite: 8.1)
        var keepScore = photo.score
        keepScore.composite = 8.8
        keepScore.keepRecommendation = true
        var reviewScore = photo.score
        reviewScore.composite = 4.1
        reviewScore.keepRecommendation = false
        let evidence = try EvidenceParser().parse(#"{"primary_subject":"player","face_visibility":"back","face_sharpness":"indeterminate","subject_scale":"medium","action_moment":"ordinary","ball_relevance":"relevant","emotion":"unseen","foreground_obstruction":"none","background_clutter":"minor","exposure_quality":"good","confidence":0.9,"observations":[]}"#)

        photo.benchmarkResult = .init(
            modelID: "gemma-4", scoredAt: .distantPast, durationSeconds: 1, score: keepScore
        )
        photo.geminiBatchResult = .init(
            modelID: "gemini", scoredAt: .distantPast, durationSeconds: 1, score: reviewScore
        )
        photo.evidenceBenchmarkResults = [
            .init(modelID: "qwen", scoredAt: .distantPast, durationSeconds: 1, evidence: evidence, score: reviewScore),
            .init(modelID: "qwen", scoredAt: .now, durationSeconds: 1, evidence: evidence, score: reviewScore)
        ]

        let consensus = try #require(photo.consensusAssessment)
        #expect(consensus.decision == .review)
        #expect(consensus.keepVotes == 0)
        #expect(consensus.totalVotes == 2)
        #expect(consensus.summary == "Review · 0/2 keep")
    }

    @Test func manualReviewLabelIsPersistedWithScoreRecord() throws {
        var photo = samplePhoto(composite: 7.0)
        photo.manualReviewLabel = .reject
        let record = try ScoreRecord(photo: photo)
        #expect(record.manualReviewLabelRaw == ManualReviewLabel.reject.rawValue)
    }

    @Test func lightroomRecommendationParserNormalizesSupportedSettings() throws {
        let recommendation = try LightroomRecommendationParser().parse(#"""
        ```json
        {
          "lightroom_suggestions": ["Lift the subject", "Recover jersey highlights"],
          "develop_settings": {
            "Exposure2012": "6.2",
            "Highlights2012": -140,
            "Shadows2012": 35,
            "LuminanceSmoothing": -5,
            "WhiteBalance": "cloudy"
          }
        }
        ```
        """#)

        #expect(recommendation.suggestions == [
            "Exposure: +0.25", "Highlights: -25", "Shadows: 15",
            "Luminance noise reduction: 0", "White balance: As Shot"
        ])
        #expect(recommendation.developSettings.exposure2012 == "+0.25")
        #expect(recommendation.developSettings.highlights2012 == -25)
        #expect(recommendation.developSettings.shadows2012 == 15)
        #expect(recommendation.developSettings.luminanceSmoothing == 0)
        #expect(recommendation.developSettings.whiteBalance == "As Shot")
    }

    @Test func lightroomRecommendationParserToleratesOmittedOptionalSections() throws {
        let recommendation = try LightroomRecommendationParser().parse("{}")

        #expect(recommendation.suggestions.isEmpty)
        #expect(recommendation.developSettings.isEmpty)
    }

    @Test func lightroomRecommendationParserCoercesModelNumericFormats() throws {
        let recommendation = try LightroomRecommendationParser().parse(#"""
        {
          "lightroom_suggestions": "Lift the subject",
          "develop_settings": {
            "Exposure2012": 0.35,
            "Highlights2012": "-24",
            "Shadows2012": 30.4,
            "WhiteBalance": "daylight"
          }
        }
        """#)

        #expect(recommendation.suggestions == [
            "Exposure: +0.25", "Highlights: -24", "Shadows: 15", "White balance: As Shot"
        ])
        #expect(recommendation.developSettings.exposure2012 == "+0.25")
        #expect(recommendation.developSettings.highlights2012 == -24)
        #expect(recommendation.developSettings.shadows2012 == 15)
        #expect(recommendation.developSettings.whiteBalance == "As Shot")
    }

    @Test func xmpSidecarContainsRatingAndDevelopCorrections() {
        var photo = samplePhoto(composite: 8.2, filename: "IMG_1.CR3")
        photo.score.lightroomSuggestions = ["Lift shadows on the face"]
        photo.score.developSettings.exposure2012 = "+0.35"
        photo.score.developSettings.highlights2012 = -25
        photo.score.developSettings.whiteBalance = "Cloudy"

        let xmp = XMPBuilder().sidecar(for: photo)
        #expect(xmp.contains("xmp:Rating=\"4\""))
        #expect(xmp.contains("crs:HasSettings=\"True\""))
        #expect(xmp.contains("crs:Exposure2012=\"+0.25\""))
        #expect(xmp.contains("crs:Highlights2012=\"-25\""))
        #expect(xmp.contains("crs:WhiteBalance=\"As Shot\""))
        #expect(xmp.contains("Lightroom: Exposure: +0.25 · Highlights: -25 · White balance: As Shot"))
        #expect(!xmp.contains("Lift shadows on the face"))
    }

    @Test func xmpSidecarSanitizesPreviouslyStoredAggressiveCorrections() {
        var photo = samplePhoto(composite: 8.2, filename: "IMG_1.CR3")
        photo.score.developSettings = DevelopSettings(
            exposure2012: "+1.20", highlights2012: -80, shadows2012: 65,
            whites2012: 40, blacks2012: 40, clarity2012: 30, vibrance: 35,
            saturation: 25, luminanceSmoothing: 80, colorNoiseReduction: 90,
            whiteBalance: "Shade"
        )

        let xmp = XMPBuilder().sidecar(for: photo)
        #expect(xmp.contains("crs:Exposure2012=\"+0.25\""))
        #expect(xmp.contains("crs:Highlights2012=\"-25\""))
        #expect(xmp.contains("crs:Shadows2012=\"15\""))
        #expect(xmp.contains("crs:Vibrance=\"10\""))
        #expect(!xmp.contains("crs:Blacks2012"))
        #expect(xmp.contains("crs:WhiteBalance=\"As Shot\""))
        #expect(!xmp.contains("Shade"))
    }

    @Test func scoreRecordPersistsGeneratedLightroomSettings() throws {
        var photo = samplePhoto(composite: 8.0)
        let record = try ScoreRecord(photo: photo)
        photo.score.developSettings.exposure2012 = "+0.25"
        photo.score.lightroomSuggestions = ["Lift exposure slightly"]

        try record.setScore(photo.score)

        #expect(record.score?.developSettings.exposure2012 == "+0.25")
        #expect(record.score?.lightroomSuggestions == ["Lift exposure slightly"])
    }

    private func discoveredPhoto(_ filename: String, captureDate: Date) -> DiscoveredPhoto {
        let url = URL(fileURLWithPath: "/game/\(filename)")
        return DiscoveredPhoto(
            id: url, url: url, fileSize: 100, modificationDate: .distantPast,
            captureDate: captureDate
        )
    }

    private func samplePhoto(composite: Double, filename: String = "IMG_1.jpg") -> ScoredPhoto {
        let url = URL(fileURLWithPath: "/game/\(filename)")
        let score = PhotoScore(
            autoReject: false, sharpness: 8, faceEyes: 7, peakAction: 7,
            ballInFrame: 7, exposure: 7, composition: 7, convergence: 7,
            composite: composite, lightroomSuggestions: [], developSettings: .init(),
            keepRecommendation: composite >= ScoreThresholds.keeper, rejectReason: nil, jerseyNumber: nil,
            jerseyColor: nil, actionType: .sprint
        )
        return ScoredPhoto(
            id: UUID(), fileURL: url, filename: filename,
            fileSize: 100, modificationDate: .distantPast,
            sessionFolder: URL(fileURLWithPath: "/game"), scoredAt: .distantPast,
            scoringVersion: "v2", scoringEngine: "gemma-local", score: score,
            deepReview: nil, isPostProcessed: false, isManuallyRejected: false,
            isSelectedForExport: false
        )
    }
}
