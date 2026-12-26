import Testing

@testable import SQLiteOrbit

@Test
func inMemoryTransportBroadcastsToEverySubscriptionOfEveryPeerButTheSender() async throws {
  let network = InMemoryIPCTransport.Network()
  let sender = InMemoryIPCTransport(network: network)
  let receivers = (0..<8).map { _ in InMemoryIPCTransport(network: network) }
  let senderRecorder = IPCMessageRecorder()
  let recorders = receivers.map { _ in IPCMessageRecorder() }
  let secondRecorder = IPCMessageRecorder()
  let database = OrbitDatabaseIdentifier(rawValue: "broadcast")
  let subscriptions =
    try [
      sender.subscribe(to: database, onMessage: senderRecorder.append),
      // A second subscription of one peer, which hears the message once too.
      receivers[0].subscribe(to: database, onMessage: secondRecorder.append)
    ]
    + zip(receivers, recorders)
    .map {
      try $0.subscribe(to: database, onMessage: $1.append)
    }
  let message = commit(database)

  try await sender.send(message)

  for recorder in recorders + [secondRecorder] {
    #expect(recorder.values == [message])
  }
  #expect(senderRecorder.values.isEmpty)
  _ = subscriptions
}

@Test
func inMemoryTransportIsolatesDatabasesAndNetworksAndCancelsSynchronously() async throws {
  let network = InMemoryIPCTransport.Network()
  let sender = InMemoryIPCTransport(network: network)
  let receiver = InMemoryIPCTransport(network: network)
  let recorder = IPCMessageRecorder()
  let observed = OrbitDatabaseIdentifier(rawValue: "observed")
  let subscription = try receiver.subscribe(to: observed, onMessage: recorder.append)

  try await sender.send(commit(.init(rawValue: "other")))
  // A transport on a network of its own reaches nobody on this one.
  try await InMemoryIPCTransport().send(commit(observed))
  subscription.cancel()
  try await sender.send(commit(observed))

  #expect(recorder.values.isEmpty)
}

@Test
func inMemoryTransportStopsDeliveringAfterDeinit() async throws {
  let network = InMemoryIPCTransport.Network()
  let sender = InMemoryIPCTransport(network: network)
  let recorder = IPCMessageRecorder()
  let database = OrbitDatabaseIdentifier(rawValue: "released")

  var receiver: InMemoryIPCTransport? = InMemoryIPCTransport(network: network)
  let subscription = try receiver?.subscribe(to: database, onMessage: recorder.append)
  receiver = nil
  _ = subscription

  try await sender.send(commit(database))

  #expect(recorder.values.isEmpty)
}

@Suite
struct InMemoryIPCTransportRegionTests {
  private let database = OrbitDatabaseIdentifier(rawValue: "regions")
  private let items = OrbitDatabaseRegion(table: "items")
  private let lists = OrbitDatabaseRegion(table: "lists")
  private let network = InMemoryIPCTransport.Network()

  @Test
  func updatedRegionTakesEffectForTheNextSend() async throws {
    let sender = InMemoryIPCTransport(network: network)
    let receiver = InMemoryIPCTransport(network: network)
    let recorder = IPCMessageRecorder()
    let subscription = try receiver.subscribe(
      to: database,
      region: items,
      onMessage: recorder.append
    )

    try await sender.send(commit(database, region: lists))
    try subscription.updateRegion(items.union(lists))
    let widened = receiver.advertisedRegion(for: database)
    try await sender.send(commit(database, region: lists))
    try subscription.updateRegion(items)
    try await sender.send(commit(database, region: lists))

    #expect(recorder.values == [commit(database, region: lists)])
    #expect(widened == items.union(lists))
    #expect(receiver.advertisedRegion(for: database) == items)
  }

  @Test
  func peerAdvertisesTheUnionOfItsHandlersAndEachHandlerHearsOnlyItsOwn() async throws {
    let sender = InMemoryIPCTransport(network: network)
    let receiver = InMemoryIPCTransport(network: network)
    let itemsRecorder = IPCMessageRecorder()
    let listsRecorder = IPCMessageRecorder()
    let itemsSubscription = try receiver.subscribe(
      to: database,
      region: items,
      onMessage: itemsRecorder.append
    )
    let listsSubscription = try receiver.subscribe(
      to: database,
      region: lists,
      onMessage: listsRecorder.append
    )

    #expect(receiver.advertisedRegion(for: database) == items.union(lists))
    try await sender.send(commit(database, region: items))
    try await sender.send(commit(database, region: lists))

    #expect(itemsRecorder.values == [commit(database, region: items)])
    #expect(listsRecorder.values == [commit(database, region: lists)])
    listsSubscription.cancel()
    try listsSubscription.updateRegion(.fullDatabase)
    #expect(receiver.advertisedRegion(for: database) == items)
    itemsSubscription.cancel()
    #expect(receiver.advertisedRegion(for: database) == nil)
  }
}
