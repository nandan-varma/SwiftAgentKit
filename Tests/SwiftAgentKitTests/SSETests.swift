import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("SSEParser")
struct SSEParserTests {
    @Test func parsesBasicFramesAndFields() {
        let text = "id: 42\nevent: message\ndata: hello\nretry: 1500\n\n"
        let events = try? SSEParser.parse(text)
        #expect(events == [SSEEvent(event: "message", data: "hello", id: "42", retry: 1500)])
    }

    @Test func parsesMultilineDataAndCommentsAndDefaults() throws {
        let text = ": heartbeat\ndata: line one\ndata: line two\n\n: another comment\ndata: no space\ndata:  two spaces\ndata:\n\n"
        var parser = SSEParser()
        let events = try parser.feed(Data(text.utf8))
        #expect(events.count == 2)
        #expect(events[0] == SSEEvent(data: "line one\nline two"))
        #expect(events[1] == SSEEvent(data: "no space\n two spaces\n"))
        #expect(!parser.hasPendingData)
    }

    @Test func handlesCRLFAndBareCRLineEndingsAcrossChunks() async throws {
        let payload = "data: one\r\n\r\ndata: two\r\rdata: three\n\n"
        let bytes = Array(payload.utf8)
        for split in [1, 2, 5, 11, bytes.count - 1] {
            var parser = SSEParser()
            var events = try parser.feed(Data(bytes[..<split]))
            events += try parser.feed(Data(bytes[split...]))
            #expect(events.map(\.data) == ["one", "two", "three"], "failed at split \(split)")
        }
        // Split between CR and LF.
        var parser = SSEParser()
        #expect(try parser.feed(Data("data: x\r".utf8)).isEmpty)
        let events = try parser.feed(Data("\n\r\n".utf8))
        #expect(events.map(\.data) == ["x"])
    }

    @Test func handlesUTF8SplitAcrossChunksAndBOM() throws {
        let payload = "\u{FEFF}data: café 😀\n\n"
        let bytes = Array(payload.utf8)
        var parser = SSEParser()
        var events: [SSEEvent] = []
        for byte in bytes {
            events += try parser.feed(Data([byte]))
        }
        #expect(events == [SSEEvent(data: "café 😀")])
    }

    @Test func rejectsInvalidUTF8AndOversizedFramesAndTracksPendingData() async throws {
        var invalidParser = SSEParser()
        let invalidBytes: [UInt8] = Array("data: ".utf8) + [0xFF, 0xFE, 0x0A]
        let invalid = await expectThrown { try invalidParser.feed(Data(invalidBytes)) }
        expectAIError(invalid, kind: .malformedProtocol)

        var sizeParser = SSEParser(limits: SSEParsingLimits(maxEventBytes: 8))
        let tooLongLine = await expectThrown { try sizeParser.feed(Data("data: 123456789\n".utf8)) }
        expectAIError(tooLongLine, kind: .streamCapacity)

        var eventParser = SSEParser(limits: SSEParsingLimits(maxEventBytes: 10))
        let tooBigEvent = await expectThrown { try eventParser.feed(Data("data: 123456\ndata: 789012\n\n".utf8)) }
        expectAIError(tooBigEvent, kind: .streamCapacity)

        var pendingParser = SSEParser()
        _ = try pendingParser.feed(Data("data: partial".utf8))
        #expect(pendingParser.hasPendingData)
        #expect(pendingParser.finish().isEmpty)
        #expect(!pendingParser.hasPendingData)
    }

    @Test func parsesProviderErrorEventsAndTerminalMarkers() throws {
        let text = "event: error\ndata: {\"type\":\"overloaded_error\",\"message\":\"try later\"}\n\ndata: [DONE]\n\n"
        let events = try SSEParser.parse(text)
        #expect(events.count == 2)
        #expect(events[0].event == "error")
        #expect(events[0].data == #"{"type":"overloaded_error","message":"try later"}"#)
        #expect(events[1].data == "[DONE]")
    }
}

final class ByteStreamControl: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init() {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
        self.stream = stream
        self.continuation = continuation
    }

    let stream: AsyncThrowingStream<Data, Error>

    func yield(_ string: String) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        _ = continuation.yield(Data(string.utf8))
    }

    func finish() {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation.finish()
    }
}

@Suite("SSE stream helper")
struct SSEStreamTests {
    @Test func parsesChunkedByteStreamAndRejectsIncompleteEOF() async throws {
        let control = ByteStreamControl()
        let events = HTTPByteStream(control.stream).sseEvents()
        let collector = Task {
            var received: [SSEEvent] = []
            for try await event in events {
                received.append(event)
            }
            return received
        }
        control.yield("data: {\"a\":")
        control.yield("1}\r\n\r")
        control.yield("\ndata: two\n\n")
        control.finish()
        let received = try await collector.value
        #expect(received.map(\.data) == [#"{"a":1}"#, "two"])

        let truncatedControl = ByteStreamControl()
        let truncatedEvents = HTTPByteStream(truncatedControl.stream).sseEvents()
        let truncatedCollector = Task {
            for try await _ in truncatedEvents {}
        }
        truncatedControl.yield("data: never ends")
        truncatedControl.finish()
        let error = await expectThrown { try await truncatedCollector.value }
        expectAIError(error, kind: .malformedProtocol)
    }

    @Test func idleTimeoutResetsOnEventsButNotOnHeartbeats() async throws {
        let clock = TestClock()
        let control = ByteStreamControl()
        let events = HTTPByteStream(control.stream).sseEvents(
            idleTimeout: .seconds(5),
            timeSource: clock
        )
        let firstDelivered = Signal()
        let collector = Task<([SSEEvent], (any Error)?), Never> {
            var received: [SSEEvent] = []
            do {
                for try await event in events {
                    received.append(event)
                    if received.count == 1 {
                        firstDelivered.trigger()
                    }
                }
                return (received, nil)
            } catch {
                return (received, error)
            }
        }
        control.yield("data: first\n\n")
        await firstDelivered.wait()
        // Heartbeats do not extend the idle deadline.
        control.yield(": heartbeat\n\n")
        control.yield(": heartbeat\n\n")
        await clock.waitForSleeper()
        clock.advance(by: .seconds(5))
        let (received, error) = await collector.value
        #expect(received.map(\.data) == ["first"])
        expectAIError(error, kind: .timeout(.stream))
    }

    @Test func idleTimeoutResetsAfterEachEvent() async throws {
        let clock = TestClock()
        let control = ByteStreamControl()
        let events = HTTPByteStream(control.stream).sseEvents(
            idleTimeout: .seconds(5),
            timeSource: clock
        )
        let firstDelivered = Signal()
        let secondDelivered = Signal()
        let collector = Task<([SSEEvent], (any Error)?), Never> {
            var received: [SSEEvent] = []
            do {
                for try await event in events {
                    received.append(event)
                    if received.count == 1 {
                        firstDelivered.trigger()
                    } else if received.count == 2 {
                        secondDelivered.trigger()
                    }
                }
                return (received, nil)
            } catch {
                return (received, error)
            }
        }
        control.yield("data: one\n\n")
        await firstDelivered.wait()
        await clock.waitForSleeper()
        clock.advance(by: .seconds(4))
        await clock.waitForSleeper()
        control.yield("data: two\n\n")
        await secondDelivered.wait()
        clock.advance(by: .seconds(4))
        await clock.waitForSleeper()
        control.yield(": heartbeat\n\n")
        clock.advance(by: .seconds(5))
        let (received, error) = await collector.value
        #expect(received.map(\.data) == ["one", "two"])
        expectAIError(error, kind: .timeout(.stream))
    }

    @Test func cancellationPropagatesToByteStream() async throws {
        let terminated = Signal()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.onTermination = { @Sendable reason in
            if case .cancelled = reason {
                terminated.trigger()
            }
        }
        let events = HTTPByteStream(stream).sseEvents(idleTimeout: .seconds(30))
        let collector = Task {
            for try await _ in events {}
        }
        continuation.yield(Data(": heartbeat\n\n".utf8))
        collector.cancel()
        _ = try await collector.value
        await terminated.wait()
    }

    @Test func collectEnforcesByteLimit() async throws {
        let control = ByteStreamControl()
        let stream = HTTPByteStream(control.stream)
        let collector = Task { try await stream.collect(maxBytes: 5) }
        control.yield("abc")
        control.yield("def")
        control.finish()
        let error = await expectThrown { try await collector.value }
        expectAIError(error, kind: .streamCapacity)
    }
}