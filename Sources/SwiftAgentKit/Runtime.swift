import Foundation

/// Jitter strategy applied to exponential retry delays.
public enum RetryJitter: String, Sendable, Hashable, Codable {
    /// Use the computed delay without jitter.
    case none
    /// Multiply the computed delay by a uniform random value in `0...1`.
    case full
}

/// Retry policy for model transport and transient provider failures.
///
/// The default policy makes two additional attempts, which means up to three total model calls.
/// Application tool closures are never retried by the runner.
public struct RetryPolicy: Sendable, Hashable {
    /// Maximum number of additional attempts after the first attempt fails.
    public var maxRetries: Int
    /// Delay before the first retry, before jitter and capping.
    public var initialDelay: Duration
    /// Exponential multiplier applied per retry attempt.
    public var multiplier: Double
    /// Maximum delay between attempts, before deadline capping.
    public var maxDelay: Duration
    /// Jitter applied to computed exponential delays.
    public var jitter: RetryJitter

    /// Creates a retry policy.
    public init(
        maxRetries: Int,
        initialDelay: Duration = .milliseconds(500),
        multiplier: Double = 2,
        maxDelay: Duration = .seconds(30),
        jitter: RetryJitter = .full
    ) {
        self.maxRetries = maxRetries
        self.initialDelay = initialDelay
        self.multiplier = multiplier
        self.maxDelay = maxDelay
        self.jitter = jitter
    }

    /// A policy that never retries.
    public static let none = RetryPolicy(maxRetries: 0, initialDelay: .zero, maxDelay: .zero, jitter: .none)

    /// The default exponential retry policy: two additional attempts with jitter.
    ///
    /// - Parameters:
    ///   - maxRetries: Additional attempts after the initial failure. Defaults to two.
    ///   - initialDelay: Delay before the first retry. Defaults to 500 milliseconds.
    ///   - multiplier: Exponential multiplier per attempt. Defaults to two.
    ///   - maxDelay: Upper bound for computed delays. Defaults to 30 seconds.
    ///   - jitter: Jitter mode. Defaults to ``RetryJitter/full``.
    public static func exponential(
        maxRetries: Int = 2,
        initialDelay: Duration = .milliseconds(500),
        multiplier: Double = 2,
        maxDelay: Duration = .seconds(30),
        jitter: RetryJitter = .full
    ) -> RetryPolicy {
        RetryPolicy(
            maxRetries: maxRetries,
            initialDelay: initialDelay,
            multiplier: multiplier,
            maxDelay: maxDelay,
            jitter: jitter
        )
    }

    /// Computes the delay before a retry attempt.
    ///
    /// - Parameters:
    ///   - attempt: One-based retry number (1 for the first retry).
    ///   - retryAfter: Provider-supplied delay, which takes precedence over the exponential delay.
    ///   - random: Jitter sample in `0...1`; values outside the range are clamped.
    ///   - remaining: Remaining time before the monotonic run deadline; delays are capped to it.
    /// - Returns: A non-negative delay, capped by ``remaining`` when supplied.
    public func delay(
        forAttempt attempt: Int,
        retryAfter: Duration? = nil,
        random: Double = 1.0,
        remaining: Duration? = nil
    ) -> Duration {
        let base: Duration
        if let retryAfter {
            base = max(retryAfter, .zero)
        } else {
            let exponent = Double(max(attempt - 1, 0))
            let scaled = durationToSeconds(initialDelay) * pow(max(multiplier, 0), exponent)
            let cappedSeconds = min(scaled, durationToSeconds(maxDelay))
            let jitteredSeconds: Double
            switch jitter {
            case .none:
                jitteredSeconds = cappedSeconds
            case .full:
                jitteredSeconds = cappedSeconds * min(max(random, 0), 1)
            }
            base = secondsToDuration(max(jitteredSeconds, 0))
        }
        if let remaining {
            return min(base, max(remaining, .zero))
        }
        return base
    }

    func validate() throws {
        guard maxRetries >= 0 else {
            throw AIError(kind: .configuration, message: "RetryPolicy.maxRetries must not be negative.")
        }
        guard initialDelay >= .zero, maxDelay >= .zero else {
            throw AIError(kind: .configuration, message: "RetryPolicy delays must not be negative.")
        }
        guard initialDelay <= maxDelay else {
            throw AIError(kind: .configuration, message: "RetryPolicy.initialDelay must not exceed maxDelay.")
        }
        guard multiplier.isFinite, multiplier >= 1 else {
            throw AIError(kind: .configuration, message: "RetryPolicy.multiplier must be a finite number of at least 1.")
        }
    }
}

/// A monotonic time source and cooperative sleeper used for deadlines, backoff and idle timeouts.
public protocol RuntimeTimeSource: Sendable {
    /// The current monotonic time in nanoseconds. Values never decrease within one time source.
    func nowNanoseconds() -> UInt64
    /// Suspends for the requested duration, throwing ``CancellationError`` when cancelled.
    func sleep(for duration: Duration) async throws
}

/// The system monotonic clock backed by `ContinuousClock`.
public struct ContinuousTimeSource: RuntimeTimeSource, Sendable {
    private let clock: ContinuousClock
    private let origin: ContinuousClock.Instant

    /// Creates a time source whose zero point is the moment of initialization.
    public init() {
        let clock = ContinuousClock()
        self.clock = clock
        self.origin = clock.now
    }

    /// The elapsed monotonic time in nanoseconds since initialization.
    public func nowNanoseconds() -> UInt64 {
        durationToNanoseconds(origin.duration(to: clock.now))
    }

    /// Suspends using the cooperative task sleeper.
    public func sleep(for duration: Duration) async throws {
        guard duration > .zero else { return }
        try await Task.sleep(for: duration)
    }
}

/// Status categories carried by telemetry events. They are safe to log.
public enum TelemetryStatus: String, Sendable, Hashable, Codable {
    /// The operation completed successfully.
    case success
    /// The operation failed.
    case failure
    /// The operation was cancelled by the caller.
    case cancelled
    /// The operation exceeded a deadline.
    case timeout
    /// A retry is scheduled or the attempt was retried.
    case retry
}

/// A redacted telemetry event emitted by a run.
///
/// Events contain identifiers, timing, status categories and known usage only. They never
/// contain prompts, keys, messages, raw provider errors, tool arguments or tool results.
public struct TelemetryEvent: Sendable {
    /// Standard telemetry event names.
    public enum Name {
        /// A run started.
        public static let runStart = "run.start"
        /// A run finished, failed, timed out or was cancelled.
        public static let runFinish = "run.finish"
        /// A model step started.
        public static let stepStart = "step.start"
        /// A model step finished, including its usage and tool outcomes.
        public static let stepFinish = "step.finish"
        /// A model call attempt started.
        public static let attemptStart = "attempt.start"
        /// A model call attempt finished.
        public static let attemptFinish = "attempt.finish"
        /// A tool invocation started.
        public static let toolStart = "tool.start"
        /// A tool invocation finished with an accepted outcome.
        public static let toolFinish = "tool.finish"
    }

    /// Event name such as `run.start` or `tool.finish`.
    public let name: String
    /// Identifier shared by all events of one run.
    public let runID: UUID
    /// One-based model step number, when applicable.
    public let step: Int?
    /// One-based model call attempt number, when applicable.
    public let attempt: Int?
    /// Provider identifier, when known.
    public let providerID: String?
    /// Model identifier, when known.
    public let modelID: String?
    /// Tool-call identifier, when applicable.
    public let callID: String?
    /// Registered tool name, when applicable.
    public let toolName: String?
    /// Safe status category, when applicable.
    public let status: TelemetryStatus?
    /// Duration of the measured operation, when applicable.
    public let duration: Duration?
    /// Known token usage, when applicable.
    public let usage: TokenUsage?
    /// Finish reason for completed steps and runs, when applicable.
    public let finishReason: FinishReason?
    /// Stable error kind label (for example `transport`), never an error message.
    public let errorKind: String?
    /// Safe provider request identifier, when known.
    public let requestID: String?

    /// Creates a redacted telemetry event.
    public init(
        name: String,
        runID: UUID,
        step: Int? = nil,
        attempt: Int? = nil,
        providerID: String? = nil,
        modelID: String? = nil,
        callID: String? = nil,
        toolName: String? = nil,
        status: TelemetryStatus? = nil,
        duration: Duration? = nil,
        usage: TokenUsage? = nil,
        finishReason: FinishReason? = nil,
        errorKind: String? = nil,
        requestID: String? = nil
    ) {
        self.name = name
        self.runID = runID
        self.step = step
        self.attempt = attempt
        self.providerID = providerID
        self.modelID = modelID
        self.callID = callID
        self.toolName = toolName
        self.status = status
        self.duration = duration
        self.usage = usage
        self.finishReason = finishReason
        self.errorKind = errorKind
        self.requestID = requestID
    }
}

/// A synchronous, lightweight telemetry sink. Telemetry is off when no sink is configured.
public typealias TelemetrySink = @Sendable (TelemetryEvent) -> Void

/// A middleware hook that transforms requests or wraps one model invocation.
///
/// Transform middleware runs once per step before final validation. Wrapper middleware may
/// produce a synthetic response or call `next`, but `next` may be invoked at most once per
/// model invocation. Middleware must preserve the output intent and tool validation contracts.
public enum Middleware: Sendable {
    /// Transforms a model request value once per step before final validation.
    case transformRequest(@Sendable (ModelRequest) throws -> ModelRequest)
    /// Wraps one non-streamed model invocation. Calling `next` more than once throws.
    case wrapGenerate(@Sendable (ModelRequest, @Sendable (ModelRequest) async throws -> ModelStep) async throws -> ModelStep)
    /// Wraps one streamed model invocation. Calling `next` more than once returns a failing stream.
    case wrapStream(@Sendable (ModelRequest, @Sendable (ModelRequest) -> ModelStepStream) -> ModelStepStream)
}

/// Per-run retry, timeout, middleware, telemetry and clock configuration.
public struct AIRuntime: Sendable {
    /// Retry policy for transient model failures. Defaults to two additional attempts with jitter.
    public var retry: RetryPolicy
    /// Optional end-to-end deadline for the whole run, including backoff, transport and tools.
    ///
    /// Tool closures and provider transports must cooperate with Swift task cancellation for
    /// in-flight work to stop promptly; non-cooperative work cannot be forcibly killed.
    public var timeout: Duration?
    /// Optional idle timeout for streamed model byte streams. Not reset by SSE heartbeats alone.
    public var idleTimeout: Duration?
    /// Middleware applied around every model step.
    public var middleware: [Middleware]
    /// Optional redacted telemetry sink. Telemetry is off by default.
    ///
    /// Bridge the same events to os.Logger on Apple platforms, swift-log on servers or an
    /// application-owned OpenTelemetry tracer, for example:
    /// ```swift
    /// let runtime = AIRuntime(telemetry: { event in
    ///     logger.info("AI \(event.name, privacy: .public), run \(event.runID.uuidString, privacy: .private)")
    /// })
    /// ```
    public var telemetry: TelemetrySink?
    /// Monotonic time source used for deadlines and backoff.
    public var timeSource: any RuntimeTimeSource
    /// Source of uniform jitter samples in `0...1` for retry backoff.
    public var jitter: @Sendable () -> Double

    /// Creates a runtime configuration.
    public init(
        retry: RetryPolicy = .exponential(maxRetries: 2),
        timeout: Duration? = nil,
        idleTimeout: Duration? = nil,
        middleware: [Middleware] = [],
        telemetry: TelemetrySink? = nil,
        timeSource: any RuntimeTimeSource = ContinuousTimeSource(),
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.retry = retry
        self.timeout = timeout
        self.idleTimeout = idleTimeout
        self.middleware = middleware
        self.telemetry = telemetry
        self.timeSource = timeSource
        self.jitter = jitter
    }

    func validate() throws {
        try retry.validate()
        if let timeout {
            guard timeout > .zero else {
                throw AIError(kind: .configuration, message: "AIRuntime.timeout must be greater than zero.")
            }
        }
        if let idleTimeout {
            guard idleTimeout > .zero else {
                throw AIError(kind: .configuration, message: "AIRuntime.idleTimeout must be greater than zero.")
            }
        }
    }
}

func durationToNanoseconds(_ duration: Duration) -> UInt64 {
    let components = duration.components
    if components.seconds < 0 {
        return 0
    }
    let secondsPart = UInt64(components.seconds).multipliedReportingOverflow(by: 1_000_000_000)
    if secondsPart.overflow {
        return UInt64.max
    }
    let attoPart = components.attoseconds > 0 ? UInt64(components.attoseconds / 1_000_000_000) : 0
    let (total, overflow) = secondsPart.partialValue.addingReportingOverflow(attoPart)
    return overflow ? UInt64.max : total
}

func durationToSeconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

func secondsToDuration(_ seconds: Double) -> Duration {
    guard seconds.isFinite, seconds > 0 else { return .zero }
    let clamped = min(seconds, Double(Int64.max / 2))
    let wholeSeconds = floor(clamped)
    let fractional = clamped - wholeSeconds
    let attoseconds = Int64(fractional * 1e18)
    return Duration(secondsComponent: Int64(wholeSeconds), attosecondsComponent: attoseconds)
}

func nanosecondsToDuration(_ nanoseconds: UInt64) -> Duration {
    let clamped = min(nanoseconds, UInt64(Int64.max))
    return .nanoseconds(Int64(clamped))
}

/// Tracks the end-to-end deadline and the current phase of a run.
final class RunTimeoutController: @unchecked Sendable {
    private let lock = NSLock()
    private let timeSource: any RuntimeTimeSource
    private let deadlineNanoseconds: UInt64?
    private var phase: TimeoutPhase
    private var timedOutPhase: TimeoutPhase?

    init(timeout: Duration?, timeSource: any RuntimeTimeSource, initialPhase: TimeoutPhase) {
        self.timeSource = timeSource
        self.phase = initialPhase
        if let timeout {
            let start = timeSource.nowNanoseconds()
            let delta = durationToNanoseconds(timeout)
            let (deadline, overflow) = start.addingReportingOverflow(delta)
            self.deadlineNanoseconds = overflow ? UInt64.max : deadline
        } else {
            self.deadlineNanoseconds = nil
        }
    }

    func setPhase(_ newPhase: TimeoutPhase) {
        lock.lock()
        phase = newPhase
        lock.unlock()
    }

    var currentPhase: TimeoutPhase {
        lock.lock()
        defer { lock.unlock() }
        return phase
    }

    var timeoutError: AIError? {
        lock.lock()
        defer { lock.unlock() }
        guard let timedOutPhase else { return nil }
        return AIError(kind: .timeout(timedOutPhase), message: "The run exceeded its deadline during \(timedOutPhase.rawValue).")
    }

    func remaining() -> Duration? {
        guard let deadlineNanoseconds else { return nil }
        let now = timeSource.nowNanoseconds()
        guard now < deadlineNanoseconds else { return .zero }
        return nanosecondsToDuration(deadlineNanoseconds - now)
    }

    func markTimedOut() -> AIError {
        lock.lock()
        if timedOutPhase == nil {
            timedOutPhase = phase
        }
        let resolvedPhase = timedOutPhase ?? phase
        lock.unlock()
        return AIError(kind: .timeout(resolvedPhase), message: "The run exceeded its deadline during \(resolvedPhase.rawValue).")
    }

    func checkCancellation(phase newPhase: TimeoutPhase? = nil) throws {
        if let newPhase {
            setPhase(newPhase)
        }
        if let error = timeoutError {
            throw error
        }
        if let deadlineNanoseconds, timeSource.nowNanoseconds() >= deadlineNanoseconds {
            throw markTimedOut()
        }
        if Task.isCancelled {
            throw CancellationError()
        }
    }

    /// Maps an error produced by a cancelled cooperative operation to a timeout error when
    /// the deadline expired, otherwise preserves ``CancellationError``.
    func mapCancellationIfNeeded(_ error: any Error) -> any Error {
        if let timeoutError {
            return timeoutError
        }
        if error is CancellationError {
            if let deadlineNanoseconds, timeSource.nowNanoseconds() >= deadlineNanoseconds {
                return markTimedOut()
            }
            return CancellationError()
        }
        return error
    }

    /// Starts a timer that marks the timeout phase and runs `onTimeout` when the deadline expires.
    /// The caller must cancel the returned task when the operation finishes.
    func startTimer(onTimeout: @escaping @Sendable () -> Void) -> Task<Void, Never>? {
        guard let deadlineNanoseconds else { return nil }
        let source = timeSource
        return Task { [self] in
            let now = source.nowNanoseconds()
            let waitNanoseconds = deadlineNanoseconds > now ? deadlineNanoseconds - now : 0
            if waitNanoseconds > 0 {
                do {
                    try await source.sleep(for: nanosecondsToDuration(waitNanoseconds))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            _ = self.markTimedOut()
            onTimeout()
        }
    }
}