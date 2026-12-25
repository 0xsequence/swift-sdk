@available(macOS 12.0, iOS 15.0, *)
extension Task where Success: Sendable, Failure == Never {
    /// The value, for one of several callers that share the task: cancelling the caller ends only
    /// its own wait, with `CancellationError`, and leaves the task running.
    var sharedValue: Success {
        get async throws {
            let (stream, continuation) = AsyncStream.makeStream(of: Success.self)
            Task<Void, Never> {
                continuation.yield(await value)
                continuation.finish()
            }
            for await value in stream {
                return value
            }
            throw _Concurrency.CancellationError()
        }
    }
}
