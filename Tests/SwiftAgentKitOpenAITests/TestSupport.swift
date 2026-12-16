import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

enum FixtureLoader {
    static var directory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)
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

func chunked(_ data: Data, chunkSize: Int) -> [Data] {
    guard chunkSize > 0, !data.isEmpty else { return [data] }
    var chunks: [Data] = []
    var offset = data.startIndex
    while offset < data.endIndex {
        let end = min(offset + chunkSize, data.endIndex)
        chunks.append(Data(data[offset..<end]))
        offset = end
    }
    return chunks
}

final class RecordingTransport: HTTPTransport, @unchecked Sendable {
    struct Stub: @unchecked Sendable {
        var statusCode: Int = 200
        var headers: HTTPHeaders = HTTPHeaders()
        var body: Data = Data()
        var chunks: [Data]?
        var error: (any Error)?

        static func ok(_ data: Data, headers: HTTPHeaders = HTTPHeaders()) -> Stub {
            Stub(statusCode: 200, headers: headers, body: data)
        }

        static func okFile(_ name: String, headers: HTTPHeaders = HTTPHeaders(["Content-Type": "application/json"])) throws -> Stub {
            Stub(statusCode: 200, headers: headers, body: try FixtureLoader.data(name))
        }

        static func sse(_ text: String, chunks: [String]? = nil) -> Stub {
            let data = Data(text.utf8)
            let chunkData = chunks?.map { Data($0.utf8) }
            return Stub(
                statusCode: 200,
                headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
                body: data,
                chunks: chunkData
            )
        }

        static func sseFile(_ name: String, chunkSize: Int? = nil) throws -> Stub {
            let data = try FixtureLoader.data(name)
            return Stub(
                statusCode: 200,
                headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
                body: data,
                chunks: chunkSize.map { chunked(data, chunkSize: $0) } ?? [data]
            )
        }

        static func status(
            _ statusCode: Int,
            body: String = "",
            headers: HTTPHeaders = HTTPHeaders(["Content-Type": "application/json"])
        ) -> Stub {
            Stub(statusCode: statusCode, headers: headers, body: Data(body.utf8))
        }

        static func failure(_ error: any Error) -> Stub {
            Stub(error: error)
        }
    }

    private let lock = NSLock()
    private var stubs: [Stub]
    private var recorded: [HTTPRequest] = []

    init(stubs: [Stub]) {
        self.stubs = stubs
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var requestCount: Int {
        requests.count
    }

    private func take(_ request: HTTPRequest) throws -> Stub {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
        guard !stubs.isEmpty else {
            throw AIError(kind: .configuration, message: "RecordingTransport has no queued stub for the request.")
        }
        return stubs.removeFirst()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let stub = try take(request)
        if let error = stub.error {
            throw error
        }
        return HTTPResponse(statusCode: stub.statusCode, headers: stub.headers, body: stub.body)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        let stub = try take(request)
        if let error = stub.error {
            throw error
        }
        let chunks = stub.chunks ?? [stub.body]
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
        for chunk in chunks {
            continuation.yield(chunk)
        }
        continuation.finish()
        return HTTPStreamResponse(statusCode: stub.statusCode, headers: stub.headers, body: HTTPByteStream(stream))
    }
}

final class HangingStreamTransport: HTTPTransport, @unchecked Sendable {
    let started: AsyncStream<Void>
    let terminated: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation
    private let terminatedContinuation: AsyncStream<Void>.Continuation

    init() {
        let startedPair = AsyncStream<Void>.makeStream()
        let terminatedPair = AsyncStream<Void>.makeStream()
        self.started = startedPair.stream
        self.startedContinuation = startedPair.continuation
        self.terminated = terminatedPair.stream
        self.terminatedContinuation = terminatedPair.continuation
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw AIError(kind: .configuration, message: "HangingStreamTransport only supports streaming.")
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        startedContinuation.yield(())
        let (bytes, byteContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let terminatedContinuation = self.terminatedContinuation
        byteContinuation.onTermination = { @Sendable _ in
            terminatedContinuation.yield(())
            terminatedContinuation.finish()
        }
        return HTTPStreamResponse(
            statusCode: 200,
            headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
            body: HTTPByteStream(bytes)
        )
    }
}

func captureError(_ operation: () async throws -> Void) async -> (any Error)? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

@discardableResult
func expectAIError(_ error: (any Error)?, kind: AIError.Kind, messageContains: String? = nil) -> AIError? {
    guard let error else {
        Issue.record("Expected an error, but the operation succeeded.")
        return nil
    }
    guard let aiError = error as? AIError else {
        Issue.record("Expected AIError, got \(type(of: error)): \(error)")
        return nil
    }
    #expect(aiError.kind == kind, "Expected kind \(kind), got \(aiError.kind): \(aiError)")
    if let messageContains {
        #expect(aiError.message.contains(messageContains), "Expected message to contain '\(messageContains)', got: \(aiError.message)")
    }
    return aiError
}

func expectCancellation(_ error: (any Error)?) {
    guard let error else {
        Issue.record("Expected CancellationError, but the operation succeeded.")
        return
    }
    #expect(error is CancellationError, "Expected CancellationError, got \(type(of: error)): \(error)")
}

func collectModelEvents(_ stream: ModelStepStream) async throws -> [ModelStreamEvent] {
    var events: [ModelStreamEvent] = []
    for try await event in stream {
        events.append(event)
    }
    return events
}

func collectRunEvents<Value: Sendable>(_ stream: SwiftAgentKit.OutputStream<Value>) async throws -> [StreamEvent<Value>] {
    var events: [StreamEvent<Value>] = []
    for try await event in stream {
        events.append(event)
    }
    return events
}

func requestAsJSON(_ request: HTTPRequest) throws -> JSONValue {
    var headers: [String: JSONValue] = [:]
    for (name, value) in request.headers.dictionary {
        headers[name] = .string(value)
    }
    let body = try JSONValue(parsing: request.body ?? Data())
    return .object([
        "method": .string(request.method),
        "url": .string(request.url.absoluteString),
        "headers": .object(headers),
        "body": body,
    ])
}

func expectRequestMatchesGolden(_ request: HTTPRequest, _ goldenName: String) throws {
    let goldenValue = try FixtureLoader.json("golden/\(goldenName)")
    guard let golden = goldenValue.objectValue else {
        Issue.record("Golden \(goldenName) is not a JSON object.")
        return
    }
    #expect(request.method == golden["method"]?.stringValue, "method mismatch for \(goldenName)")
    #expect(request.url.absoluteString == golden["url"]?.stringValue, "url mismatch for \(goldenName)")
    guard let expectedHeadersValue = golden["headers"]?.objectValue else {
        Issue.record("Golden \(goldenName) has no headers object.")
        return
    }
    var expectedHeaders: [String: String] = [:]
    for (key, value) in expectedHeadersValue {
        expectedHeaders[key] = value.stringValue ?? ""
    }
    #expect(request.headers.dictionary == expectedHeaders, "headers mismatch for \(goldenName): \(request.headers.dictionary)")
    guard let expectedBody = golden["body"] else {
        Issue.record("Golden \(goldenName) has no body.")
        return
    }
    let bodyData = request.body ?? Data()
    let bodyValue = try JSONValue(parsing: bodyData)
    #expect(bodyValue == expectedBody, "body mismatch for \(goldenName): \(String(decoding: bodyData, as: UTF8.self))")
    let expectedString = try expectedBody.encodedString(sortedKeys: true)
    let actualString = String(decoding: bodyData, as: UTF8.self)
    #expect(actualString == expectedString, "body encoding mismatch for \(goldenName)")
}

func makeProvider(
    transport: any HTTPTransport,
    apiKey: String = "test-key",
    organization: String? = nil,
    project: String? = nil,
    baseURL: URL? = nil
) -> OpenAIProvider {
    OpenAIProvider(
        apiKey: apiKey,
        organization: organization,
        project: project,
        baseURL: baseURL ?? OpenAIProvider.defaultBaseURL,
        transport: transport
    )
}

struct FixtureRecordedRequest: @unchecked Sendable {
    let url: URL?
    let headers: [String: String]
    let httpBody: Data?

    func value(forHTTPHeaderField name: String) -> String? {
        let lowered = name.lowercased()
        for (key, value) in headers where key.lowercased() == lowered {
            return value
        }
        return nil
    }
}

final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    struct Configuration: @unchecked Sendable {
        var statusCode: Int
        var headers: [String: String]
        var chunks: [Data]
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var configuration: Configuration?
        private var recorded: [FixtureRecordedRequest] = []

        func install(_ configuration: Configuration) {
            lock.lock()
            self.configuration = configuration
            recorded = []
            lock.unlock()
        }

        func record(_ request: FixtureRecordedRequest) -> Configuration? {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            return configuration
        }

        var requests: [FixtureRecordedRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    private static let state = State()

    static func install(statusCode: Int, headers: [String: String], body: Data, chunkSize: Int = 96) {
        state.install(Configuration(statusCode: statusCode, headers: headers, chunks: chunked(body, chunkSize: chunkSize)))
    }

    static var requests: [FixtureRecordedRequest] {
        state.requests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private static func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override func startLoading() {
        let recordedRequest = FixtureRecordedRequest(
            url: request.url,
            headers: request.allHTTPHeaderFields ?? [:],
            httpBody: Self.readBody(request)
        )
        let configuration = Self.state.record(recordedRequest)
        guard let configuration, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: configuration.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: configuration.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in configuration.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

func stubURLSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureURLProtocol.self]
    return URLSession(configuration: configuration)
}

struct Recipe: Codable, Equatable, Sendable {
    let title: String
    let ingredients: [String]
}

struct AirportInput: Codable, Equatable, Sendable {
    let code: String
}

struct Airport: Codable, Equatable, Sendable {
    let city: String
}

enum TestTools {
    static func airportSchema() -> Schema {
        .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
    }

    static func lookupAirport(
        calls: @escaping @Sendable (AirportInput) -> Void = { _ in }
    ) -> Tool {
        tool(
            "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            input: AirportInput.self,
            schema: airportSchema()
        ) { input, _ in
            calls(input)
            return Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
        }
    }

    static func weatherSchema() -> Schema {
        .object([
            "city": .required(.string(minLength: 1, maxLength: 40)),
            "units": .optional(.string(allowed: ["celsius", "fahrenheit"])),
            "days": .optional(.integer(minimum: 1, maximum: 7)),
            "includeHourly": .optional(.boolean),
            "threshold": .optional(.number(minimum: -10, maximum: 10)),
            "tags": .optional(.array(of: .string(allowed: ["a", "b"]), minItems: 0, maxItems: 3)),
            "note": .optional(.nullable(.string())),
        ])
    }
}

func toolQuerySchema() -> Schema {
    .object([
        "query": .required(.string(minLength: 1)),
        "limit": .optional(.integer(minimum: 1, maximum: 10)),
        "tags": .optional(.array(of: .string())),
    ])
}