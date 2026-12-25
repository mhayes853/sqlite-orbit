/// The observation a fetch property started when `load(_:)` gave it a new request, query, or
/// observation.
///
/// Unlike ``OrbitSubscription`` and ``OrbitRegionSubscription``, this is not an ownership token.
/// The property owns its observation, so discarding a load leaves it running for as long as the
/// property lives or until another load, assignment, or declaration replaces it. A load is a handle
/// onto that observation: ``waitUntilFinished()`` waits for it to end, and ``cancel()`` ends it
/// early. Copies share cancellation and completion.
///
/// Waiting ties the observation to the lifetime of the calling task, which is how a SwiftUI
/// `.task` gives a load the lifetime of a view:
///
/// ```swift
/// .task {
///   try? await $reminders.load(Reminder.where { !$0.isCompleted }).waitUntilFinished()
/// }
/// ```
public struct OrbitFetchLoad: Sendable {
  /// Finished by the property when this observation is cancelled, replaced, or fails, and when
  /// the property is released.
  let finished = OneShot<Void>()
  /// Detaches the property from this observation, if it is still the one the property is running.
  private let detach: @Sendable () -> Void

  init(detach: @escaping @Sendable () -> Void) {
    self.detach = detach
  }

  /// Waits until this observation is cancelled, replaced, or ends with an error.
  ///
  /// Explicit cancellation and replacement return normally. An observation error is thrown and
  /// remains available as the property's `loadError`. Copies and multiple callers wait for the
  /// same result, including callers that start waiting after the observation has finished.
  ///
  /// Cancelling a waiting task cancels this exact observation and throws `CancellationError` to
  /// that caller. A newer observation the property has started is left running. The property
  /// keeps its last observed value.
  public func waitUntilFinished() async throws {
    try await withTaskCancellationHandler {
      // Detaching finishes the observation, which is what wakes a cancelled waiter.
      do { try await finished.wait() } catch { if !Task.isCancelled { throw error } }
      try Task.checkCancellation()
    } onCancel: {
      detach()
    }
  }

  /// Stops the observation, leaving the property with the value it last observed.
  ///
  /// Cancelling again has no effect. If the property has since loaded or adopted another
  /// observation, that observation is left running. Waiting callers return normally.
  public func cancel() {
    detach()
  }
}
