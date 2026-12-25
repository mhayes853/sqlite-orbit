typealias SQLiteScalarFunctionBody =
  @Sendable (borrowing SQLiteFunctionArguments) throws -> OrbitDatabaseValue

typealias SQLiteAggregateAccumulatorFactory = @Sendable () -> any SQLiteAggregateAccumulator

func orbitReportingErrors(
  to context: OpaquePointer?,
  using result: SQLiteLibrary.FunctionCallbacks.Result,
  _ body: (SQLiteLibrary.FunctionCallbacks.Result) throws -> Void
) {
  do { try body(result) } catch { "\(error)".withCString { result.error(context, $0, -1) } }
}

extension OrbitDatabaseValue {
  // The table's result entry points copy what they are handed, so nothing here has to outlive the
  // call the way `SQLITE_TRANSIENT` would otherwise demand.
  func result(_ context: OpaquePointer?, using result: SQLiteLibrary.FunctionCallbacks.Result) {
    switch self {
    case .blob(let bytes):
      withSQLiteBlobPointer(bytes) { result.blob(context, $0, $1) }
    case .real(let double):
      result.double(context, double)
    case .integer(let integer):
      result.int64(context, integer)
    case .null:
      result.null(context)
    case .text(let text):
      text.withCString { result.text(context, $0, Int32(text.utf8.count)) }
    }
  }
}

final class Box<Value> {
  let value: Value

  private init(_ value: Value) {
    self.value = value
  }

  static func retain(_ value: Value) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(Box(value)).toOpaque()
  }

  static func value(in pointer: UnsafeMutableRawPointer?) -> Value {
    Unmanaged<Box>.fromOpaque(pointer!).takeUnretainedValue().value
  }

  static func release(_ pointer: UnsafeMutableRawPointer?) {
    guard let pointer else { return }
    Unmanaged<Box>.fromOpaque(pointer).release()
  }
}

final class AggregateFunctionInvocation {
  // SQLite's callbacks are not generic, so the accumulator's type is erased.
  var accumulator: any SQLiteAggregateAccumulator

  init(_ accumulator: any SQLiteAggregateAccumulator) {
    self.accumulator = accumulator
  }

  static func current(
    in context: OpaquePointer?,
    library: UnsafePointer<SQLiteLibrary>
  ) -> AggregateFunctionInvocation {
    let functions = library.pointee.aggregateFunctions!
    let slot = functions.context(
      context,
      Int32(MemoryLayout<Unmanaged<AggregateFunctionInvocation>>.size)
    )!
    .assumingMemoryBound(to: Unmanaged<AggregateFunctionInvocation>?.self)
    if let invocation = slot.pointee {
      return invocation.takeUnretainedValue()
    }
    let userData = functions.callbacks.context.userData(context)
    let makeAccumulator = Box<SQLiteAggregateAccumulatorFactory>.value(in: userData)
    let invocation = Unmanaged.passRetained(AggregateFunctionInvocation(makeAccumulator()))
    slot.pointee = invocation
    return invocation.takeUnretainedValue()
  }
}
