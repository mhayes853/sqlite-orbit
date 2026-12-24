/// A single waiter and a result that can arrive in either order. The first result wins.
/// The caller decides whether cancellation ends the wait or leaves a grant in effect.
final class OneShot<Value: Sendable>: Sendable {
  private enum State {
    case waiting(CheckedContinuation<Value, any Error>?)
    case finished(Result<Value, any Error>)
  }

  private let state = Lock(State.waiting(nil))

  var result: Result<Value, any Error>? {
    state.withLock { state in
      guard case .finished(let result) = state else { return nil }
      return result
    }
  }

  func wait() async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      let result = state.withLock { state -> Result<Value, any Error>? in
        if case .finished(let result) = state { return result }
        state = .waiting(continuation)
        return nil
      }
      if let result { continuation.resume(with: result) }
    }
  }

  func finish(_ result: Result<Value, any Error>) {
    let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
      guard case .waiting(let continuation) = state else { return nil }
      state = .finished(result)
      return continuation
    }
    continuation?.resume(with: result)
  }
}
