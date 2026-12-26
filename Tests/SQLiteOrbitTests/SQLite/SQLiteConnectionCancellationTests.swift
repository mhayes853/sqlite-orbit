import Testing

@testable import SQLiteOrbit

@Suite
struct SQLiteConnectionCancellationTests {
  @Test
  func repeatedCancellationInterruptsAnAccessOnlyOnce() throws {
    let cancellation = SQLiteConnectionCancellation()
    let interrupts = TestCounter()
    let interrupt: @Sendable () -> Void = { interrupts.increment() }

    #expect(throws: CancellationError.self) {
      try cancellation.withInterruption(interrupt: interrupt) {
        cancellation.cancel()
        cancellation.cancel()
        #expect(interrupts.value == 1)
        throw SQLiteError(code: .interrupt)
      }
    }
    cancellation.cancel()
    #expect(interrupts.value == 1)
  }

  @Test
  func anInterruptionWithoutTokenCancellationPreservesItsSQLiteError() {
    let cancellation = SQLiteConnectionCancellation()
    let interruption = SQLiteError(code: .interrupt, message: "interrupted elsewhere")
    let interrupt: @Sendable () -> Void = {}

    #expect(throws: interruption) {
      try cancellation.withInterruption(interrupt: interrupt) {
        throw interruption
      }
    }
  }

  @Test(arguments: [false, true])
  func anAccessReleasesItsInterruptCaptureWhetherItReturnsOrThrows(_ shouldThrow: Bool) {
    let cancellation = SQLiteConnectionCancellation()
    let releases = TestCounter()

    do {
      let capture = InterruptCapture(releases: releases)
      try cancellation.withInterruption(interrupt: capture.interrupt) {
        if shouldThrow { throw TestError() }
      }
    } catch {
      #expect(shouldThrow)
      #expect(error as? TestError == TestError())
    }
    #expect(releases.value == 1)
    cancellation.cancel()
    #expect(releases.value == 1)
  }
}

private final class InterruptCapture: Sendable {
  let releases: TestCounter

  init(releases: TestCounter) {
    self.releases = releases
  }

  func interrupt() {}

  deinit {
    releases.increment()
  }
}
