import Observation

// The `Observations` sequence needs macOS 26 and iOS 26. This function uses
// the sequence where the system has it, and before macOS 26 it re-arms
// `withObservationTracking` after each change to produce the same stream.

/// This function returns a stream of `value`, starting with the current value and
/// yielding again each time an observed property read by `value` changes.
@MainActor
func compatObservations<T: Sendable>(
    _ value: @escaping @MainActor @Sendable () -> T
) -> AsyncStream<T> {
    if #available(macOS 26.0, iOS 26.0, macCatalyst 26.0, *) {
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                for await element in Observations(value) {
                    continuation.yield(element)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    let (stream, continuation) = AsyncStream.makeStream(
        of: T.self, bufferingPolicy: .bufferingNewest(1))
    let loop = ObservationLoop(value: value, continuation: continuation)
    continuation.onTermination = { _ in
        Task { @MainActor in loop.stop() }
    }
    loop.track()
    return stream
}

/// This class re-arms observation tracking after each change until the stream ends.
@MainActor
private final class ObservationLoop<T: Sendable> {
    private let value: @MainActor @Sendable () -> T
    private let continuation: AsyncStream<T>.Continuation
    private var isStopped = false

    init(value: @escaping @MainActor @Sendable () -> T, continuation: AsyncStream<T>.Continuation) {
        self.value = value
        self.continuation = continuation
    }

    func track() {
        guard !isStopped else { return }
        let current = withObservationTracking {
            value()
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        continuation.yield(current)
    }

    func stop() {
        isStopped = true
    }
}
