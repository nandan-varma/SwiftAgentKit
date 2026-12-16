import Foundation

/// Bounds applied while parsing a Server-Sent Events stream.
public struct SSEParsingLimits: Sendable, Hashable, Codable {
    /// Maximum UTF-8 byte size of one event's payload or one line in the stream.
    public var maxEventBytes: Int

    /// Creates SSE parsing limits. Defaults accept events up to 1 MiB.
    public init(maxEventBytes: Int = 1_048_576) {
        self.maxEventBytes = maxEventBytes
    }

    /// Default limits: 1 MiB per event or line.
    public static let `default` = SSEParsingLimits()
}

/// One dispatched Server-Sent Event frame.
public struct SSEEvent: Sendable, Hashable, Codable {
    /// The `event` field, or `nil` when the frame uses the default message event.
    public let event: String?
    /// The joined `data` field lines.
    public let data: String
    /// The last seen `id` field, when present.
    public let id: String?
    /// The last seen `retry` field in milliseconds, when present.
    public let retry: Int?

    /// Creates an SSE event.
    public init(event: String? = nil, data: String, id: String? = nil, retry: Int? = nil) {
        self.event = event
        self.data = data
        self.id = id
        self.retry = retry
    }
}

/// An incremental Server-Sent Events parser operating on raw bytes.
///
/// The parser handles CRLF, LF and CR line endings across chunk boundaries, UTF-8 sequences
/// split across network packets, multiline `data` fields, comments (including heartbeats),
/// `event`/`id`/`retry` fields and bounded frame sizes. A frame is dispatched only on an
/// empty line.
public struct SSEParser: Sendable {
    private let limits: SSEParsingLimits
    private var lineBuffer: [UInt8] = []
    private var pendingCarriageReturn = false
    private var eventType: String?
    private var dataLines: [String] = []
    private var lastEventID: String?
    private var retry: Int?
    private var eventByteCount = 0
    private var firstLine = true

    /// Creates an incremental SSE parser.
    public init(limits: SSEParsingLimits = .default) {
        self.limits = limits
    }

    /// Whether the parser holds an unterminated line or an undispatched event.
    ///
    /// After end of stream, a non-empty value indicates the stream ended mid-frame.
    public var hasPendingData: Bool {
        !lineBuffer.isEmpty || !dataLines.isEmpty || eventType != nil
    }

    /// Feeds one byte chunk and returns every event completed by it.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/streamCapacity`` when a line or event
    ///   exceeds limits, or ``AIError/Kind/malformedProtocol`` for invalid UTF-8.
    public mutating func feed(_ bytes: Data) throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        for byte in bytes {
            if pendingCarriageReturn {
                pendingCarriageReturn = false
                if byte == 0x0A {
                    continue
                }
            }
            if byte == 0x0D {
                if let event = try processLine() {
                    events.append(event)
                }
                pendingCarriageReturn = true
            } else if byte == 0x0A {
                if let event = try processLine() {
                    events.append(event)
                }
            } else {
                lineBuffer.append(byte)
                guard lineBuffer.count <= limits.maxEventBytes else {
                    throw AIError(kind: .streamCapacity, message: "SSE line exceeded the maximum size of \(limits.maxEventBytes) bytes.")
                }
            }
        }
        return events
    }

    /// Discards any pending incomplete frame at end of stream, as required by the SSE format.
    @discardableResult
    public mutating func finish() -> [SSEEvent] {
        lineBuffer.removeAll()
        eventType = nil
        dataLines.removeAll()
        retry = nil
        eventByteCount = 0
        pendingCarriageReturn = false
        firstLine = false
        return []
    }

    /// Parses a complete SSE payload in one call.
    public static func parse(_ text: String, limits: SSEParsingLimits = .default) throws -> [SSEEvent] {
        var parser = SSEParser(limits: limits)
        var events = try parser.feed(Data(text.utf8))
        events.append(contentsOf: parser.finish())
        return events
    }

    private mutating func processLine() throws -> SSEEvent? {
        defer { lineBuffer.removeAll(keepingCapacity: true) }
        var line = lineBuffer
        if firstLine {
            firstLine = false
            if line.count >= 3, line[0] == 0xEF, line[1] == 0xBB, line[2] == 0xBF {
                line.removeFirst(3)
            }
        }
        guard !line.isEmpty else {
            return try dispatchEvent()
        }
        guard line[0] != 0x3A else {
            return nil
        }
        guard let text = String(bytes: line, encoding: .utf8) else {
            throw AIError(kind: .malformedProtocol, message: "SSE stream contained invalid UTF-8.")
        }
        let field: String
        var value: String
        if let colonIndex = text.firstIndex(of: ":") {
            field = String(text[..<colonIndex])
            value = String(text[text.index(after: colonIndex)...])
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
        } else {
            field = text
            value = ""
        }
        switch field {
        case "event":
            eventType = value.isEmpty ? nil : value
        case "data":
            dataLines.append(value)
            eventByteCount += value.utf8.count + 1
            guard eventByteCount <= limits.maxEventBytes else {
                throw AIError(kind: .streamCapacity, message: "SSE event exceeded the maximum size of \(limits.maxEventBytes) bytes.")
            }
        case "id":
            if !value.contains("\0") {
                lastEventID = value
            }
        case "retry":
            if !value.isEmpty, value.allSatisfy({ $0 >= "0" && $0 <= "9" }), let milliseconds = Int(value) {
                retry = milliseconds
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatchEvent() throws -> SSEEvent? {
        let type = eventType
        let data = dataLines
        eventType = nil
        dataLines.removeAll(keepingCapacity: true)
        eventByteCount = 0
        guard !data.isEmpty else {
            retry = nil
            return nil
        }
        return SSEEvent(event: type, data: data.joined(separator: "\n"), id: lastEventID, retry: retry)
    }
}

extension HTTPByteStream {
    /// Parses this byte stream as Server-Sent Events with bounded buffering and optional idle timeout.
    ///
    /// The idle timeout resets only when a complete SSE event is parsed, so comment heartbeats
    /// do not extend it. A stream that ends with an unterminated event throws
    /// ``AIError/Kind/malformedProtocol``.
    ///
    /// - Parameters:
    ///   - idleTimeout: Optional maximum time between dispatched SSE events.
    ///   - limits: SSE parser bounds.
    ///   - timeSource: Monotonic time source used for the idle timeout.
    /// - Returns: A stream of parsed SSE events. Cancelling the consumer cancels the underlying byte stream.
    public func sseEvents(
        idleTimeout: Duration? = nil,
        limits: SSEParsingLimits = .default,
        timeSource: any RuntimeTimeSource = ContinuousTimeSource()
    ) -> AsyncThrowingStream<SSEEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SSEEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let state = SSEStreamState(timeSource: timeSource)
        let box = SSETaskBox()
        let mainTask = Task {
            let watchdog: Task<Void, Never>?
            if let idleTimeout, idleTimeout > .zero {
                let idleNanoseconds = durationToNanoseconds(idleTimeout)
                watchdog = Task {
                    while !Task.isCancelled {
                        let last = state.lastEventNanoseconds
                        let now = timeSource.nowNanoseconds()
                        let elapsed = now >= last ? now - last : 0
                        if elapsed >= idleNanoseconds {
                            state.markTimedOut()
                            box.cancelMain()
                            return
                        }
                        do {
                            try await timeSource.sleep(for: nanosecondsToDuration(idleNanoseconds - elapsed))
                        } catch {
                            return
                        }
                    }
                }
            } else {
                watchdog = nil
            }
            box.setWatchdog(watchdog)
            let parser = SSEStreamParserBox(parser: SSEParser(limits: limits))
            do {
                for try await chunk in self {
                    if let timeout = state.timeoutError {
                        throw timeout
                    }
                    let events = try parser.feed(chunk)
                    for event in events {
                        state.markEvent()
                        if case .dropped = continuation.yield(event) {
                            throw AIError(kind: .streamCapacity, message: "The SSE event buffer overflowed because the consumer was too slow.")
                        }
                    }
                }
                if let timeout = state.timeoutError {
                    throw timeout
                }
                if Task.isCancelled {
                    throw CancellationError()
                }
                if parser.hasPendingData {
                    throw AIError(kind: .malformedProtocol, message: "SSE stream ended with an incomplete event.")
                }
                continuation.finish()
            } catch {
                if let timeout = state.timeoutError {
                    continuation.finish(throwing: timeout)
                } else if Task.isCancelled || error is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } else {
                    continuation.finish(throwing: error)
                }
            }
            watchdog?.cancel()
            box.clear()
        }
        box.setMain(mainTask)
        continuation.onTermination = { _ in
            box.cancelAll()
        }
        return stream
    }
}

private final class SSEStreamParserBox: @unchecked Sendable {
    private var parser: SSEParser
    private let lock = NSLock()

    init(parser: SSEParser) {
        self.parser = parser
    }

    func feed(_ data: Data) throws -> [SSEEvent] {
        lock.lock()
        defer { lock.unlock() }
        return try parser.feed(data)
    }

    var hasPendingData: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parser.hasPendingData
    }
}

private final class SSEStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private let timeSource: any RuntimeTimeSource
    private var lastEvent: UInt64
    private var timedOut = false

    init(timeSource: any RuntimeTimeSource) {
        self.timeSource = timeSource
        self.lastEvent = timeSource.nowNanoseconds()
    }

    var lastEventNanoseconds: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return lastEvent
    }

    var timeoutError: AIError? {
        lock.lock()
        defer { lock.unlock() }
        guard timedOut else { return nil }
        return AIError(kind: .timeout(.stream), message: "The SSE stream exceeded its idle timeout.")
    }

    func markEvent() {
        lock.lock()
        lastEvent = timeSource.nowNanoseconds()
        lock.unlock()
    }

    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }
}

private final class SSETaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var mainTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var cancelled = false

    func setMain(_ task: Task<Void, Never>) {
        lock.lock()
        mainTask = task
        if cancelled {
            task.cancel()
        }
        lock.unlock()
    }

    func setWatchdog(_ task: Task<Void, Never>?) {
        lock.lock()
        watchdogTask = task
        if cancelled {
            task?.cancel()
        }
        lock.unlock()
    }

    func cancelMain() {
        lock.lock()
        mainTask?.cancel()
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        mainTask?.cancel()
        watchdogTask?.cancel()
        lock.unlock()
    }

    func clear() {
        lock.lock()
        watchdogTask = nil
        lock.unlock()
    }
}