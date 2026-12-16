import Foundation
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitAnthropic

enum Fixture {
    static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func string(_ name: String) throws -> String {
        String(decoding: try data(name), as: UTF8.self)
    }

    static func json(_ name: String) throws -> JSONValue {
        try JSONValue(parsing: try data(name))
    }
}

enum MockTransportError: Error {
    case unexpectedSend
    case unexpectedStream
}

final class MockTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedRequests: [HTTPRequest] = []
    private let sendHandler: @Sendable (HTTPRequest) async throws -> HTTPResponse
    private let streamHandler: @Sendable (HTTPRequest) async throws -> HTTPStreamResponse

    init(
        onSend: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse = { _ in throw MockTransportError.unexpectedSend },
        onStream: @escaping @Sendable (HTTPRequest) async throws -> HTTPStreamResponse = { _ in throw MockTransportError.unexpectedStream }
    ) {
        self.sendHandler = onSend
        self.streamHandler = onStream
    }

    static func send(_ response: HTTPResponse) -> MockTransport {
        MockTransport(onSend: { _ in response })
    }

    static func stream(_ response: HTTPStreamResponse) -> MockTransport {
        MockTransport(onStream: { _ in response })
    }

    static func sendFixture(
        _ name: String,
        statusCode: Int = 200,
        headers: HTTPHeaders = HTTPHeaders()
    ) throws -> MockTransport {
        MockTransport.send(
            HTTPResponse(
                statusCode: statusCode,
                headers: headers,
                body: try Fixture.data(name)
            )
        )
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        record(request)
        return try await sendHandler(request)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        record(request)
        return try await streamHandler(request)
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    func bodyJSON(at index: Int = 0) throws -> JSONValue {
        let recorded = requests
        guard recorded.indices.contains(index), let body = recorded[index].body else {
            throw MockTransportError.unexpectedSend
        }
        return try JSONValue(parsing: body)
    }

    private func record(_ request: HTTPRequest) {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
    }
}

func makeModel(
    transport: any HTTPTransport,
    apiKey: String = "test-key",
    modelID: String = "claude-sonnet-4-5",
    baseURL: URL = AnthropicProvider.defaultBaseURL,
    apiVersion: String = AnthropicProvider.defaultAPIVersion,
    maxOutputTokens: Int = AnthropicProvider.defaultMaxOutputTokens,
    strictTools: Bool = true,
    sseLimits: SSEParsingLimits = .default,
    streamLimits: StreamLimits = .default,
    capabilities: ModelCapabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true)
) -> AnthropicLanguageModel {
    AnthropicProvider(
        apiKey: apiKey,
        baseURL: baseURL,
        apiVersion: apiVersion,
        maxOutputTokens: maxOutputTokens,
        strictTools: strictTools,
        sseLimits: sseLimits,
        streamLimits: streamLimits,
        transport: transport
    ).model(modelID, capabilities: capabilities)
}

func makeStreamResponse(
    data: Data,
    statusCode: Int = 200,
    headers: HTTPHeaders = HTTPHeaders(),
    chunkSize: Int? = nil
) -> HTTPStreamResponse {
    let body = HTTPByteStream { continuation in
        if let chunkSize, chunkSize > 0 {
            var index = 0
            while index < data.count {
                let end = min(index + chunkSize, data.count)
                continuation.yield(data.subdata(in: index..<end))
                index = end
            }
        } else {
            continuation.yield(data)
        }
        continuation.finish()
    }
    return HTTPStreamResponse(statusCode: statusCode, headers: headers, body: body)
}

func makeStreamResponse(
    fixture name: String,
    statusCode: Int = 200,
    headers: HTTPHeaders = HTTPHeaders(),
    chunkSize: Int? = nil
) throws -> HTTPStreamResponse {
    makeStreamResponse(
        data: try Fixture.data(name),
        statusCode: statusCode,
        headers: headers,
        chunkSize: chunkSize
    )
}

func captureAIError<T>(_ operation: () async throws -> T) async -> AIError? {
    do {
        _ = try await operation()
        return nil
    } catch let error as AIError {
        return error
    } catch {
        return nil
    }
}

func collectEvents(_ stream: ModelStepStream) async throws -> [ModelStreamEvent] {
    var events: [ModelStreamEvent] = []
    for try await event in stream {
        events.append(event)
    }
    return events
}

func collectEventsAndError(_ stream: ModelStepStream) async -> (events: [ModelStreamEvent], error: AIError?) {
    var events: [ModelStreamEvent] = []
    do {
        for try await event in stream {
            events.append(event)
        }
        return (events, nil)
    } catch let error as AIError {
        return (events, error)
    } catch {
        return (events, nil)
    }
}
