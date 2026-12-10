//
//  ChatGPTService.swift
//  ChatBar
//
//  Created by cricel on 2/21/26.
//

import Foundation

/// How long DeepSeek thinks before the answer.
/// Off skips the chain of thought. The other cases map to `reasoning_effort`.
enum ThinkingEffort: String, CaseIterable, Identifiable, Sendable {
    case off
    case low
    case high
    case max

    var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .off: return "Off"
        case .low: return "Low"
        case .high: return "High"
        case .max: return "Max"
        }
    }

    /// The app defaults to the main actor, so these stay usable from the network actor.
    nonisolated var usesThinking: Bool { self != .off }

    /// Output budget. Thinking tokens count toward this limit, so leave more room when it is on.
    nonisolated var maxTokens: Int { usesThinking ? 8192 : 2048 }
}

enum StreamPiece: Sendable {
    case reasoning(String)
    case answer(String)
}

actor DeepSeekService {
    private let baseURL = "https://api.deepseek.com/chat/completions"

    /// System prompt that gives the AI a consistent personality and style.
    private let systemPrompt = """
    You are a university professor. Be concise, formal, and plain. No flourish. Prefer a short answer.

    When writing on the user's behalf, use the name Xiangxu Lin.

    Do not use hyphens or dashes. Use spaces or commas instead (e.g. "well known", "long term").

    Output only the content. No preamble, labels, or alternatives. One best answer.
    """

    /// Streams reasoning and answer tokens from the DeepSeek Chat Completions API.
    func streamMessage(
        _ content: String,
        apiKey: String,
        model: String,
        thinking: ThinkingEffort
    ) -> AsyncThrowingStream<StreamPiece, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.performStream(
                        content: content,
                        apiKey: apiKey,
                        model: model,
                        thinking: thinking,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func performStream(
        content: String,
        apiKey: String,
        model: String,
        thinking: ThinkingEffort,
        continuation: AsyncThrowingStream<StreamPiece, Error>.Continuation
    ) async throws {
        guard !apiKey.isEmpty else {
            throw DeepSeekError.missingAPIKey
        }

        var request = URLRequest(url: URL(string: baseURL)!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": content]
            ],
            "max_tokens": thinking.maxTokens,
            "stream": true
        ]

        if thinking.usesThinking {
            body["thinking"] = ["type": "enabled"]
            body["reasoning_effort"] = thinking.rawValue
        } else {
            body["thinking"] = ["type": "disabled"]
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, urlResponse) = try await URLSession.shared.bytes(for: request)

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw DeepSeekError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            if let errorJson = try? JSONSerialization.jsonObject(with: errorData) as? [String: Any],
               let error = errorJson["error"] as? [String: Any],
               let message = error["message"] as? String {
                throw DeepSeekError.apiError(message)
            }
            throw DeepSeekError.apiError("HTTP \(httpResponse.statusCode)")
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()

            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))

            if payload == "[DONE]" {
                break
            }

            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any] else {
                continue
            }

            if let token = delta["reasoning_content"] as? String, !token.isEmpty {
                continuation.yield(.reasoning(token))
            }
            if let token = delta["content"] as? String, !token.isEmpty {
                continuation.yield(.answer(token))
            }
        }
    }
}

enum DeepSeekError: LocalizedError {
    case missingAPIKey
    case invalidResponse
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Please add your DeepSeek API key in Settings"
        case .invalidResponse:
            return "Invalid response from DeepSeek"
        case .apiError(let message):
            return message
        }
    }
}
