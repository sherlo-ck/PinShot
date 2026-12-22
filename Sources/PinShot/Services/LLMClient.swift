import AppKit
import Foundation

enum LLMError: LocalizedError {
    case missingAPIKey
    case missingModel
    case invalidURL(String)
    case imageEncodingFailed
    case httpError(statusCode: Int, message: String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置大模型 API Key。请点击右上角「设置」或菜单栏「偏好设置」填入 API Key（本地 Ollama 可随便填一个占位字符，如 ollama）。"
        case .missingModel:
            return "尚未配置模型名称。请在「偏好设置」中填写或从下拉列表选择有效模型。"
        case .invalidURL(let raw):
            return "无效的 API 地址（仅支持 http:// 或 https://）：\(raw)"
        case .imageEncodingFailed:
            return "图片编码失败，无法发送给视觉模型。"
        case .httpError(let statusCode, let message):
            return "API 请求失败 (HTTP \(statusCode))：\(message)"
        case .emptyResponse:
            return "模型返回了空内容，请检查模型名称是否正确。"
        }
    }
}

struct LLMRequestConfig {
    let baseURL: String
    let apiKey: String
    let model: String
}

final class LLMClient {
    static let shared = LLMClient()
    private init() {}

    static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    static func isLocalHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    static func isLocalBaseURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return isLocalHost(url)
    }

    static func isDashScopeHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "dashscope.aliyuncs.com"
            || host.hasSuffix(".dashscope.aliyuncs.com")
            || host == "dashscope-intl.aliyuncs.com"
            || host.hasSuffix(".dashscope-intl.aliyuncs.com")
    }

    static func isDashScopeBaseURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return isDashScopeHost(url)
    }

    static func isDeepSeekBaseURL(_ raw: String) -> Bool {
        guard let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "api.deepseek.com" || host.hasSuffix(".deepseek.com")
    }

    static func isGeminiBaseURL(_ raw: String) -> Bool {
        guard let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "generativelanguage.googleapis.com"
    }

    /// Picks a usable chat/translation text model, avoiding OCR-only models such as `qwen3.5-ocr`.
    static func effectiveTextModel(textModel: String, visionModel: String) -> String {
        let rawText = textModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVision = visionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawText.isEmpty && !rawText.lowercased().contains("ocr") {
            return rawText
        }
        return rawVision.isEmpty ? rawText : rawVision
    }

    private func validatedHTTPURL(from raw: String) throws -> URL {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host, !host.isEmpty else {
            throw LLMError.invalidURL(raw)
        }
        return url
    }

    func chatEndpointURL(from baseURL: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMError.invalidURL(baseURL)
        }
        let cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        let finalString: String
        if cleaned.hasSuffix("/chat/completions") {
            finalString = cleaned
        } else {
            finalString = cleaned + "/chat/completions"
        }
        return try validatedHTTPURL(from: finalString)
    }

    func modelsEndpointURL(from baseURL: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMError.invalidURL(baseURL)
        }
        var cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if cleaned.hasSuffix("/chat/completions") {
            cleaned = String(cleaned.dropLast("/chat/completions".count))
        }
        let finalString = cleaned.hasSuffix("/models") ? cleaned : cleaned + "/models"
        return try validatedHTTPURL(from: finalString)
    }

    func fetchModels(baseURL: String, apiKey: String) async throws -> [String] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try modelsEndpointURL(from: baseURL)
        if key.isEmpty && !Self.isLocalHost(url) {
            throw LLMError.missingAPIKey
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.emptyResponse
        }
        if !(200...299).contains(http.statusCode) {
            let message = extractErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw LLMError.httpError(statusCode: http.statusCode, message: message)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.emptyResponse
        }

        var ids: [String] = []
        if let list = obj["data"] as? [[String: Any]] {
            ids = list.compactMap { $0["id"] as? String }
        } else if let list = obj["models"] as? [[String: Any]] {
            ids = list.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
        }

        let normalized = ids
            .map { id -> String in
                if id.hasPrefix("models/") {
                    return String(id.dropFirst("models/".count))
                }
                return id
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let uniqueSorted = Array(Set(normalized)).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        if uniqueSorted.isEmpty {
            throw LLMError.emptyResponse
        }
        return uniqueSorted
    }

    func streamVisionChat(
        config: LLMRequestConfig,
        image: NSImage,
        prompt: String,
        maxDimension: CGFloat = 2048,
        disableThinking: Bool = false,
        maxTokens: Int? = nil,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard let dataURL = ImageExportHelper.jpegBase64ForLLM(from: image, maxDimension: maxDimension, quality: maxDimension <= 1024 ? 0.78 : 0.88) else {
            throw LLMError.imageEncodingFailed
        }

        let messages: [[String: Any]] = [
            [
                "role": "user",
                "content": [
                    [
                        "type": "text",
                        "text": prompt
                    ],
                    [
                        "type": "image_url",
                        "image_url": [
                            "url": dataURL
                        ]
                    ]
                ]
            ]
        ]

        return try await streamCompletion(
            config: config,
            messages: messages,
            disableThinking: disableThinking,
            maxTokens: maxTokens,
            onChunk: onChunk
        )
    }

    func streamMultiImageVisionChat(
        config: LLMRequestConfig,
        images: [NSImage],
        prompt: String,
        maxDimension: CGFloat = 1024,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        var contentItems: [[String: Any]] = [
            ["type": "text", "text": prompt]
        ]
        for image in images {
            if let dataURL = ImageExportHelper.jpegBase64ForLLM(from: image, maxDimension: maxDimension, quality: 0.78) {
                contentItems.append([
                    "type": "image_url",
                    "image_url": ["url": dataURL]
                ])
            }
        }
        guard contentItems.count > 1 else {
            throw LLMError.imageEncodingFailed
        }
        let messages: [[String: Any]] = [
            [
                "role": "user",
                "content": contentItems
            ]
        ]
        return try await streamCompletion(config: config, messages: messages, onChunk: onChunk)
    }

    func streamTextChat(
        config: LLMRequestConfig,
        systemPrompt: String? = nil,
        userText: String,
        disableThinking: Bool = false,
        maxTokens: Int? = nil,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        var messages: [[String: Any]] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            messages.append(["role": "system", "content": systemPrompt])
        }
        messages.append(["role": "user", "content": userText])
        return try await streamCompletion(
            config: config,
            messages: messages,
            disableThinking: disableThinking,
            maxTokens: maxTokens,
            onChunk: onChunk
        )
    }

    func streamAudioChat(
        config: LLMRequestConfig,
        wavData: Data,
        prompt: String,
        disableThinking: Bool = true,
        maxTokens: Int? = 160,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let base64Audio = wavData.base64EncodedString()
        // DashScope compatible-mode requires data URI prefix for input_audio.data; OpenAI/Gemini take raw base64
        let audioPayload = Self.isDashScopeBaseURL(config.baseURL)
            ? "data:audio/wav;base64,\(base64Audio)"
            : base64Audio

        let messages: [[String: Any]] = [
            [
                "role": "user",
                "content": [
                    [
                        "type": "text",
                        "text": prompt
                    ],
                    [
                        "type": "input_audio",
                        "input_audio": [
                            "data": audioPayload,
                            "format": "wav"
                        ]
                    ]
                ]
            ]
        ]
        return try await streamCompletion(
            config: config,
            messages: messages,
            disableThinking: disableThinking,
            maxTokens: maxTokens,
            onChunk: onChunk
        )
    }

    func testConnection(config: LLMRequestConfig) async throws -> String {
        var full = ""
        full = try await streamTextChat(
            config: config,
            userText: "Reply with just: OK",
            onChunk: { _ in }
        )
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func streamCompletion(
        config: LLMRequestConfig,
        messages: [[String: Any]],
        disableThinking: Bool = false,
        maxTokens: Int? = nil,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelName = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else {
            throw LLMError.missingModel
        }

        let url = try chatEndpointURL(from: config.baseURL)
        if key.isEmpty && !Self.isLocalHost(url) {
            throw LLMError.missingAPIKey
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        var body: [String: Any] = [
            "model": modelName,
            "messages": messages,
            "stream": true,
            "temperature": 0.15
        ]
        if let maxTokens {
            body["max_tokens"] = maxTokens
        }
        if disableThinking && Self.isDashScopeHost(url) {
            body["enable_thinking"] = false
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.emptyResponse
        }

        if !(200...299).contains(http.statusCode) {
            var errorBody = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                errorBody.append(byte)
                if errorBody.count > 16384 { break }
            }
            let message = extractErrorMessage(from: errorBody) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw LLMError.httpError(statusCode: http.statusCode, message: message)
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("application/json") && !contentType.contains("text/event-stream") {
            var jsonData = Data()
            let maxJSONBytes = 16 * 1024 * 1024
            for try await byte in bytes {
                try Task.checkCancellation()
                jsonData.append(byte)
                if jsonData.count >= maxJSONBytes { break }
            }
            if let text = extractNonStreamContent(from: jsonData), !text.isEmpty {
                await onChunk(text)
                return text
            }
            throw LLMError.emptyResponse
        }

        var accumulated = ""
        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            // Handle SSE data lines
            if line.hasPrefix("data:") {
                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                if let delta = extractDeltaContent(from: payload), !delta.isEmpty {
                    accumulated += delta
                    await onChunk(delta)
                }
            } else if line.hasPrefix("{") {
                // Fallback if a proxy returns single JSON line despite stream=true
                if let data = line.data(using: .utf8),
                   let full = extractNonStreamContent(from: data), !full.isEmpty {
                    accumulated += full
                    await onChunk(full)
                }
            }
        }

        if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LLMError.emptyResponse
        }
        return accumulated
    }

    private func extractContentValue(_ raw: Any?) -> String? {
        if let content = raw as? String {
            return content
        }
        if let parts = raw as? [[String: Any]] {
            let texts = parts.compactMap { part -> String? in
                if let text = part["text"] as? String { return text }
                return nil
            }
            let joined = texts.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private func extractDeltaContent(from jsonString: String) -> String? {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else {
            return nil
        }

        if let delta = first["delta"] as? [String: Any],
           let content = extractContentValue(delta["content"]) {
            return content
        }
        if let message = first["message"] as? [String: Any],
           let content = extractContentValue(message["content"]) {
            return content
        }
        return nil
    }

    private func extractNonStreamContent(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            return nil
        }
        return extractContentValue(message["content"])
    }

    private func extractErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let obj = json as? [String: Any] {
                if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
                    return msg
                }
                if let msg = obj["message"] as? String {
                    return msg
                }
            } else if let arr = json as? [[String: Any]], let first = arr.first {
                if let err = first["error"] as? [String: Any], let msg = err["message"] as? String {
                    return msg
                }
                if let msg = first["message"] as? String {
                    return msg
                }
            }
        }
        guard let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw.count > 500 ? String(raw.prefix(500)) + "…" : raw
    }
}
