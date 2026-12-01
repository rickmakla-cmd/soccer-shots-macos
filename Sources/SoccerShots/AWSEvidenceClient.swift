import Foundation

enum AWSInferenceError: LocalizedError {
    case requestFailed(status: Int, detail: String)

    var errorDescription: String? {
        switch self {
        case .requestFailed(let status, let detail):
            "AWS Qwen request failed (HTTP \(status)): \(detail)"
        }
    }
}

/// AWS-hosted Qwen scorer. It uses the existing OpenAI-compatible model API
/// through the app-owned SSM port-forward and the same rubric/rule engine as
/// the Linux and local scorers.
struct AWSEvidenceClient: Sendable {
    static let modelID = "qwen3.5-35b-a3b-video"
    static let endpoint = URL(string: "http://127.0.0.1:18080/v1/chat/completions")!
    private let preparer = ImagePreparer()

    struct Result: Sendable {
        let evidence: PhotoEvidence
        let pixelSharpness: Double?
        let duration: TimeInterval
    }

    func inspect(photoURL: URL, apiKey: String) async throws -> Result {
        let started = Date()
        let prepared = try await preparer.prepare(photoURL)
        let imageData = prepared.jpegData.base64EncodedString()
        let body: [String: Any] = [
            "model": Self.modelID,
            "temperature": 0,
            "reasoning_effort": "none",
            "max_tokens": 900,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": EvidencePrompt.text],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(imageData)"]]
                ]
            ]]
        ]
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let detail = String(data: data, encoding: .utf8).map { String($0.prefix(700)) } ?? ""
            throw AWSInferenceError.requestFailed(status: status, detail: detail)
        }
        let envelope = try JSONDecoder().decode(ChatCompletion.self, from: data)
        guard let content = envelope.choices.first?.message.content, !content.isEmpty else {
            throw SoccerShotsError.message("AWS Qwen returned an empty response.")
        }
        let evidence = try EvidenceParser().parse(content)
        let measuredSharpness = PixelSharpnessAnalyzer().score(
            prepared.cgImage,
            horizontalPosition: evidence.subjectHorizontalPosition
        )
        return Result(
            evidence: evidence,
            pixelSharpness: measuredSharpness,
            duration: Date().timeIntervalSince(started)
        )
    }

    private struct ChatCompletion: Decodable {
        let choices: [Choice]
        struct Choice: Decodable { let message: Message }
        struct Message: Decodable { let content: String }
    }
}
