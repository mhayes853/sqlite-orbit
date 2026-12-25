extension Array {
  /// Inserts `value` into this array, which `areInOrder` keeps sorted, dropping whichever element
  /// then sorts last if there are more than `capacity`. A value sorts after those it ties with.
  @inlinable
  internal mutating func insert(
    _ value: Element,
    keepingFirst capacity: Int,
    by areInOrder: (Element, Element) throws -> Bool
  ) rethrows {
    var start = 0
    var end = count
    while start < end {
      let middle = start + (end - start) / 2
      if try areInOrder(value, self[middle]) {
        end = middle
      } else {
        start = middle + 1
      }
    }
    guard start < capacity else { return }
    if count == capacity { removeLast() }
    insert(value, at: start)
  }
}
