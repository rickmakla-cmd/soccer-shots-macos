import Foundation

enum EvidenceVisionProbe {
    private static let leftColors = ["magenta", "fuchsia", "purple", "pink"]
    private static let rightColors = ["yellow", "gold", "golden", "lemon"]

    static func passes(_ response: String) -> Bool {
        let normalized = response.lowercased()
        guard let left = firstRange(ofAny: leftColors, in: normalized),
              let right = firstRange(ofAny: rightColors, in: normalized) else { return false }

        if labeledSegment("left", in: normalized).map({ containsAny(leftColors, in: $0) }) == true,
           labeledSegment("right", in: normalized).map({ containsAny(rightColors, in: $0) }) == true {
            return true
        }

        // A normal left-to-right answer names the magenta/pink half before the yellow/gold half.
        return left.lowerBound < right.lowerBound
    }

    static func diagnostic(_ response: String) -> String {
        let compact = response
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return "(empty)" }
        return String(compact.prefix(180))
    }

    private static func firstRange(ofAny values: [String], in text: String) -> Range<String.Index>? {
        values.compactMap { text.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
    }

    private static func labeledSegment(_ label: String, in text: String) -> Substring? {
        guard let labelRange = text.range(of: label) else { return nil }
        let tail = text[labelRange.upperBound...].prefix(80)
        return tail.prefix { character in
            character != ";" && character != "," && character != "\n" && character != "."
        }
    }

    private static func containsAny(_ values: [String], in text: Substring) -> Bool {
        values.contains { text.contains($0) }
    }
}

enum FaceVisibility: String, Codable, CaseIterable, Sendable {
    case full, threeQuarter = "three_quarter", profile, obscured, back, absent
}

enum FaceSharpness: String, Codable, CaseIterable, Sendable {
    case sharp, usable, soft, blurred, indeterminate
}

enum SubjectScale: String, Codable, CaseIterable, Sendable {
    case close, medium, distant, tiny
}

enum SubjectOrientation: String, Codable, CaseIterable, Sendable {
    case towardCamera = "toward_camera"
    case sideOn = "side_on"
    case awayFromCamera = "away_from_camera"
    case indeterminate
}

enum SubjectHorizontalPosition: String, Codable, CaseIterable, Sendable {
    case left, center, right, indeterminate
}

enum ActionMoment: String, Codable, CaseIterable, Sendable {
    case peak, strong, ordinary, idle, unclear
}

enum ActionCue: String, Codable, CaseIterable, Sendable {
    case ballContact = "ball_contact"
    case airborneContest = "airborne_contest"
    case fullExtension = "full_extension"
    case saveAttempt = "save_attempt"
    case celebration
    case athleticMotion = "athletic_motion"
    case routineRunning = "routine_running"
    case positioning
    case staticPose = "static"
    case unclear
}

enum BallRelevance: String, Codable, CaseIterable, Sendable {
    case central, relevant, peripheral, absent
    case notApplicable = "not_applicable"
}

enum EvidenceLevel: String, Codable, CaseIterable, Sendable {
    case none, minor, moderate, severe
}

enum EmotionLevel: String, Codable, CaseIterable, Sendable {
    case strong, visible, neutral, unseen
}

enum ExposureQuality: String, Codable, CaseIterable, Sendable {
    case good, recoverable, poor, indeterminate
}

enum FramingQuality: String, Codable, CaseIterable, Sendable {
    case tight, balanced, loose, poor
}

enum SubjectIsolation: String, Codable, CaseIterable, Sendable {
    case strong, adequate, weak, absent
}

struct PhotoEvidence: Codable, Equatable, Sendable {
    let primarySubject: String
    let faceVisibility: FaceVisibility
    let faceSharpness: FaceSharpness
    let subjectSharpness: FaceSharpness?
    let subjectScale: SubjectScale
    let subjectOrientation: SubjectOrientation?
    var subjectHorizontalPosition: SubjectHorizontalPosition? = nil
    let actionMoment: ActionMoment
    let actionCue: ActionCue?
    let ballRelevance: BallRelevance
    let emotion: EmotionLevel
    let foregroundObstruction: EvidenceLevel
    let backgroundClutter: EvidenceLevel
    let emptySpace: EvidenceLevel?
    let framingQuality: FramingQuality?
    let subjectIsolation: SubjectIsolation?
    let exposureQuality: ExposureQuality
    let confidence: Double
    let observations: [String]
    var lightroomSuggestions: [String]? = nil
    var developSettings: DevelopSettings? = nil

    enum CodingKeys: String, CodingKey {
        case primarySubject = "primary_subject"
        case faceVisibility = "face_visibility"
        case faceSharpness = "face_sharpness"
        case subjectSharpness = "subject_sharpness"
        case subjectScale = "subject_scale"
        case subjectOrientation = "subject_orientation"
        case subjectHorizontalPosition = "subject_horizontal_position"
        case actionMoment = "action_moment"
        case actionCue = "action_cue"
        case ballRelevance = "ball_relevance"
        case emotion
        case foregroundObstruction = "foreground_obstruction"
        case backgroundClutter = "background_clutter"
        case emptySpace = "empty_space"
        case framingQuality = "framing_quality"
        case subjectIsolation = "subject_isolation"
        case exposureQuality = "exposure_quality"
        case confidence, observations
        case lightroomSuggestions = "lightroom_suggestions"
        case developSettings = "develop_settings"
    }
}

struct EvidenceBenchmarkResult: Codable, Equatable, Sendable {
    let modelID: String
    let scoredAt: Date
    let durationSeconds: Double
    let evidence: PhotoEvidence
    let score: PhotoScore
    var pixelSharpness: Double? = nil
}

enum EvidencePrompt {
    static let version = "evidence-v4"
    static let text = #"""
    Inspect this youth soccer photograph as evidence. Do not assign quality scores.
    The image is the complete frame. Judge framing, empty space, clutter, subject isolation, and the primary subject from that frame.

    Identify the primary photographic subject: the person who is largest, sharpest, or carrying the visual story.
    Report only what is visibly supported. Use "indeterminate", "unclear", or "unseen" when pixels are insufficient.

    Allowed values:
    face_visibility: full | three_quarter | profile | obscured | back | absent
      obscured = a face exists toward/side-on to camera but another object, player, hair, or cropping blocks it
      back = the subject is facing away and the back of the head/body is visible; do not call this obscured
      absent = no face is present in the frame
    face_sharpness: sharp | usable | soft | blurred | indeterminate
      judge only visible facial pixels; use indeterminate for back, absent, or genuinely blocked faces
    subject_sharpness: sharp | usable | soft | blurred | indeterminate
      judge the primary subject's body/kit edges, independently of whether a face is visible
    subject_scale: close | medium | distant | tiny
    subject_orientation: toward_camera | side_on | away_from_camera | indeterminate
    subject_horizontal_position: left | center | right | indeterminate
      report the horizontal location of the primary subject's torso in the complete frame
    action_moment: peak | strong | ordinary | idle | unclear
      peak = exact ball contact, full extension, airborne contest, full-stretch save, or unmistakable celebration
      strong = clearly athletic movement immediately around a decisive contest, but not the exact peak
      ordinary = routine running toward the ball, dribbling without a decisive contest, passing setup, or positioning
      idle = standing, walking, or post-play relaxation
    action_cue: ball_contact | airborne_contest | full_extension | save_attempt | celebration | athletic_motion | routine_running | positioning | static | unclear
    ball_relevance: central | relevant | peripheral | absent | not_applicable
    emotion: strong | visible | neutral | unseen
    foreground_obstruction: none | minor | moderate | severe
    background_clutter: none | minor | moderate | severe
    empty_space: none | minor | moderate | severe
    framing_quality: tight | balanced | loose | poor
      loose = meaningful action occupies too little of the complete frame or excessive empty field weakens it
      poor = the primary story is unclear, badly placed, or needs a major crop
    subject_isolation: strong | adequate | weak | absent
    exposure_quality: good | recoverable | poor | indeterminate
    Exposure is diagnostic only. It can guide Lightroom suggestions, but must not lower
    the composite or keeper decision because exposure and brightness are adjustable.
    Do not treat recoverable brightness, highlights, shadows, or white-balance issues as
    lost photographic quality. Record only whether visible detail is unrecoverably lost.
    confidence: number from 0.0 to 1.0

    Also recommend only the Lightroom Classic corrections visibly needed. Use 1-5 concise suggestions.
    The develop_settings object is written directly to an Adobe Camera Raw XMP sidecar. Omit controls that should stay at their defaults.
    Allowed develop_settings fields and automation-safe ranges:
    Exposure2012: string from "-0.25" to "+0.25"
    Highlights2012: integer -25 to 25
    Shadows2012: integer -20 to 20
    Whites2012, Blacks2012: integer -15 to 15
    Clarity2012, Vibrance: integer -10 to 10
    Saturation: integer -5 to 5
    LuminanceSmoothing, ColorNoiseReduction: integer 0 to 40
    WhiteBalance: "As Shot" only
    Judge every photo independently, and return empty suggestions/settings when no correction is visibly needed. Do not infer white balance from weather or label overcast daylight as Shade or Cloudy. Avoid combining positive Exposure, strongly lifted Shadows, and positive Blacks because it produces flat, washed-out images. Mention a crop only in suggestions because crop coordinates are not part of develop_settings.

    Return JSON only in this exact shape, using 1-3 short factual observations:
    {
      "primary_subject": "short visual description",
      "face_visibility": "allowed value",
      "face_sharpness": "allowed value",
      "subject_sharpness": "allowed value",
      "subject_scale": "allowed value",
      "subject_orientation": "allowed value",
      "subject_horizontal_position": "allowed value",
      "action_moment": "allowed value",
      "action_cue": "allowed value",
      "ball_relevance": "allowed value",
      "emotion": "allowed value",
      "foreground_obstruction": "allowed value",
      "background_clutter": "allowed value",
      "empty_space": "allowed value",
      "framing_quality": "allowed value",
      "subject_isolation": "allowed value",
      "exposure_quality": "allowed value",
      "confidence": 0.0,
      "observations": ["visible fact"],
      "lightroom_suggestions": ["Exposure: +0.35 — lift the subject slightly"],
      "develop_settings": {"Exposure2012": "+0.35"}
    }
    """#
}

struct EvidenceParser: Sendable {
    func parse(_ response: String) throws -> PhotoEvidence {
        guard let start = response.firstIndex(of: "{"), let end = response.lastIndex(of: "}"), start <= end,
              let data = String(response[start...end]).data(using: .utf8) else {
            throw SoccerShotsError.message("The evidence model did not return JSON.")
        }
        do {
            let decoded = try JSONSerialization.jsonObject(with: data)
            guard var object = decoded as? [String: Any] else {
                throw SoccerShotsError.message("The evidence model returned a JSON value instead of an evidence object.")
            }
            if let faceSharpness = object["face_sharpness"] as? String,
               faceSharpness == "absent" || faceSharpness == "obscured" {
                object["face_sharpness"] = "indeterminate"
            }
            // These fields describe the result but do not affect its numeric score.
            if object["primary_subject"] == nil { object["primary_subject"] = "" }
            if object["confidence"] == nil { object["confidence"] = 0.0 }
            if object["observations"] == nil { object["observations"] = [] }
            Self.normalizeDevelopSettings(in: &object)
            let normalized = try JSONSerialization.data(withJSONObject: object)
            var evidence = try JSONDecoder().decode(PhotoEvidence.self, from: normalized)
            let normalizedSettings = evidence.developSettings?.normalizedForLightroom()
            evidence.developSettings = normalizedSettings
            let originalSuggestions = evidence.lightroomSuggestions ?? []
            evidence.lightroomSuggestions = normalizedSettings?.alignedSuggestions(
                preserving: originalSuggestions
            ) ?? Array(originalSuggestions.filter {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("crop")
            }.prefix(5))
            return evidence
        } catch {
            throw SoccerShotsError.message("The evidence model returned invalid evidence: \(Self.decoderDetail(error))")
        }
    }

    private static func normalizeDevelopSettings(in object: inout [String: Any]) {
        guard let rawSettings = object["develop_settings"] as? [String: Any] else { return }
        let canonicalKeys = [
            "exposure2012": "Exposure2012",
            "highlights2012": "Highlights2012",
            "shadows2012": "Shadows2012",
            "whites2012": "Whites2012",
            "blacks2012": "Blacks2012",
            "clarity2012": "Clarity2012",
            "vibrance": "Vibrance",
            "saturation": "Saturation",
            "luminancesmoothing": "LuminanceSmoothing",
            "colornoisereduction": "ColorNoiseReduction",
            "whitebalance": "WhiteBalance"
        ]
        let integerKeys = Set([
            "Highlights2012", "Shadows2012", "Whites2012", "Blacks2012",
            "Clarity2012", "Vibrance", "Saturation", "LuminanceSmoothing",
            "ColorNoiseReduction"
        ])
        var settings: [String: Any] = [:]

        for (rawKey, value) in rawSettings {
            guard let key = canonicalKeys[rawKey.lowercased()] else { continue }
            if integerKeys.contains(key) {
                if let number = value as? NSNumber {
                    settings[key] = Int(number.doubleValue.rounded())
                } else if let string = value as? String,
                          let number = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    settings[key] = Int(number.rounded())
                }
            } else if key == "Exposure2012" {
                if let string = value as? String {
                    settings[key] = string
                } else if let number = value as? NSNumber {
                    settings[key] = number.stringValue
                }
            } else if key == "WhiteBalance", let string = value as? String {
                settings[key] = string
            }
        }
        object["develop_settings"] = settings
    }

    private static func decoderDetail(_ error: Error) -> String {
        switch error {
        case let DecodingError.keyNotFound(key, context):
            let path = (context.codingPath + [key]).map(\.stringValue).joined(separator: ".")
            return "missing required field '\(path)'"
        case let DecodingError.typeMismatch(_, context),
             let DecodingError.valueNotFound(_, context),
             let DecodingError.dataCorrupted(context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "field '\(path)': \(context.debugDescription)"
        default:
            return error.localizedDescription
        }
    }
}

struct EvidenceRuleEngine: Sendable {
    func score(_ evidence: PhotoEvidence, pixelSharpness: Double? = nil) -> PhotoScore {
        let effectiveFaceVisibility: FaceVisibility =
            evidence.subjectOrientation == .awayFromCamera ? .back : evidence.faceVisibility
        let subjectSharpness = evidence.subjectSharpness ?? evidence.faceSharpness
        // A language model and a pixel measurement fail differently. Use the
        // more conservative result so a sharp background player cannot erase
        // the model's warning that the actual subject is soft.
        var sharpness = min(pixelSharpness ?? 10, value(subjectSharpness))
        if evidence.subjectScale == .tiny { sharpness = min(sharpness, 4) }
        if evidence.subjectScale == .distant { sharpness = min(sharpness, 6) }

        let face = value(effectiveFaceVisibility)
        let action = evidence.actionCue.map { value($0) } ?? value(evidence.actionMoment)
        let ball: Double? = evidence.ballRelevance == .notApplicable ? nil : value(evidence.ballRelevance)
        let exposure = value(evidence.exposureQuality)

        var composition = 9.0
        composition -= scalePenalty(evidence.subjectScale)
        composition -= obstructionPenalty(evidence.foregroundObstruction)
        composition -= clutterPenalty(evidence.backgroundClutter)
        composition -= emptySpacePenalty(evidence.emptySpace)
        composition -= isolationPenalty(evidence.subjectIsolation)
        if evidence.foregroundObstruction == .severe { composition = min(composition, 3) }
        if evidence.framingQuality == .loose { composition = min(composition, 5) }
        if evidence.framingQuality == .poor { composition = min(composition, 3) }
        if evidence.subjectIsolation == .weak { composition = min(composition, 5) }
        if evidence.subjectIsolation == .absent { composition = min(composition, 3) }
        composition = max(0, composition)

        // Convergence describes the action/emotion peak. A hidden face is
        // already represented by faceEyes and must not reduce it a second time.
        let convergence = convergence(action: action, emotion: evidence.emotion)

        let faceCanBeJudged = [FaceVisibility.full, .threeQuarter, .profile].contains(effectiveFaceVisibility)
        let autoReject: Bool
        if let pixelSharpness {
            autoReject = pixelSharpness <= 2.5 && evidence.subjectScale != .tiny
        } else {
            autoReject = subjectSharpness == .blurred && evidence.subjectScale != .tiny
                && (evidence.subjectSharpness != nil || faceCanBeJudged)
        }
        var result = PhotoScore(
            autoReject: autoReject,
            sharpness: sharpness,
            faceEyes: face,
            peakAction: action,
            ballInFrame: ball,
            exposure: exposure,
            composition: composition,
            convergence: convergence,
            composite: 0,
            lightroomSuggestions: evidence.lightroomSuggestions ?? [],
            developSettings: evidence.developSettings ?? .init(),
            keepRecommendation: false,
            rejectReason: nil,
            jerseyNumber: nil,
            jerseyColor: nil,
            actionType: .unknown
        )
        result.recalculateComposite()
        result.keepRecommendation = !result.autoReject && result.composite >= ScoreThresholds.keeper
        if !result.keepRecommendation {
            result.rejectReason = evidence.observations.first ?? "Visible evidence did not meet the keeper threshold."
        }
        return result
    }

    private func value(_ value: FaceSharpness) -> Double {
        switch value { case .sharp: 9; case .usable: 7; case .soft: 5; case .blurred: 2; case .indeterminate: 4 }
    }
    private func value(_ value: FaceVisibility) -> Double {
        switch value { case .full: 9; case .threeQuarter: 8; case .profile: 6; case .obscured: 4; case .back: 2; case .absent: 0 }
    }
    private func value(_ value: ActionMoment) -> Double {
        switch value { case .peak: 9; case .strong: 7; case .ordinary: 5; case .idle: 2; case .unclear: 3 }
    }
    private func value(_ value: ActionCue) -> Double {
        switch value {
        case .ballContact, .airborneContest, .fullExtension, .saveAttempt, .celebration: 9
        case .athleticMotion: 7
        case .routineRunning, .positioning: 5
        case .staticPose: 2
        case .unclear: 3
        }
    }
    private func value(_ value: BallRelevance) -> Double {
        switch value { case .central: 9; case .relevant: 7; case .peripheral: 4; case .absent: 2; case .notApplicable: 0 }
    }
    private func value(_ value: ExposureQuality) -> Double {
        switch value { case .good: 9; case .recoverable: 7; case .poor: 3; case .indeterminate: 5 }
    }
    private func scalePenalty(_ value: SubjectScale) -> Double {
        switch value { case .close: 0; case .medium: 1; case .distant: 2; case .tiny: 4 }
    }
    private func obstructionPenalty(_ value: EvidenceLevel) -> Double {
        switch value { case .none: 0; case .minor: 1; case .moderate: 3; case .severe: 5 }
    }
    private func clutterPenalty(_ value: EvidenceLevel) -> Double {
        switch value { case .none: 0; case .minor: 1; case .moderate: 2; case .severe: 4 }
    }
    private func emptySpacePenalty(_ value: EvidenceLevel?) -> Double {
        switch value {
        case .some(.none), nil: 0
        case .some(.minor): 0.5
        case .some(.moderate): 2
        case .some(.severe): 4
        }
    }
    private func isolationPenalty(_ value: SubjectIsolation?) -> Double {
        switch value {
        case .some(.strong), nil: 0
        case .some(.adequate): 1
        case .some(.weak): 2
        case .some(.absent): 4
        }
    }
    private func convergence(action: Double, emotion: EmotionLevel) -> Double {
        if action >= 9 && emotion == .strong { return 10 }
        if action >= 9 || emotion == .strong { return 8 }
        if action >= 7 && emotion == .visible { return 7 }
        if action >= 7 || emotion == .visible { return 6 }
        if action >= 5 { return 4 }
        return 2
    }
}
