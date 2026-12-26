@testable import Containerization
import Foundation
import Testing

@MainActor
@Suite(.serialized)
final class ContainerRuntimeTests {

  private let root: URL
  private let namespace: String

  init() {
    self.root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    self.namespace = "containerization-tests.\(UUID().uuidString)"
    Session.reset()
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  @Test
  func refreshReconcilesPeersWithoutCleanupOrStartingInstances() async throws {
    let peer = makeRuntime()
    let observer = makeRuntime { _, _ in Issue.record("Refresh ran cleanup") }
    try await observer.bootstrap()
    let first = try await peer.create(.init(environment: "production"))
    try await observer.refresh()
    let idle = try #require(observer.entry(for: first.id))
    let own = try await observer.create(.init(environment: "staging"))
    let last = try await peer.create(.init(environment: "production"))
    try await observer.refresh()
    #expect(observer.entries.map(\.id) == [first.id, own.id, last.id])
    #expect(observer.entry(for: first.id) === idle)
    #expect(observer.entry(for: own.id) === own)
    #expect(Session.builds == 3)

    try await peer.retire(first.id)
    let store = PersistentContainerStore(rootDirectory: root)
    try await observer.refresh()
    #expect(observer.entries.map(\.id) == [own.id, last.id])
    #expect(FileManager.default.fileExists(atPath: store.containerDirectory(for: first.id).path))
    try await peer.retire(last.id)
    try await makeRuntime().bootstrap()
    try await observer.bootstrap()
    #expect(observer.entries.map(\.id) == [own.id])
  }

  @Test
  func onlyTheLastUserCanRetire() async throws {
    let owner = makeRuntime()
    let id = try await owner.create(.init(environment: "production")).id
    let stale = makeRuntime()
    try await stale.bootstrap()

    do {
      let peer = makeRuntime()
      try await peer.bootstrap()
      _ = try await peer.instance(for: id)
      for runtime in [owner, peer, stale] {
        do {
          try await runtime.retire(id)
          Issue.record("Retirement succeeded while another runtime was using the container")
        } catch ContainerRuntimeError.inUse(let busy) {
          #expect(busy == id)
        }
      }
      #expect(Session.shutdowns == 0)
      #expect(try await peer.instance(for: id).context.phase == .active)
    }

    try await owner.retire(id)
    await #expect(throws: PersistentContainerStore.Error.markedAsRemoval(id)) {
      try await stale.instance(for: id)
    }
    #expect(Session.shutdowns == 1)
  }

  @Test
  func bootstrapSkipsLiveCreationAndShutdown() async throws {
    let runtime = makeRuntime()
    let peer = makeRuntime()
    Session.onStart = { session in
      try await peer.refresh()
      #expect(peer.entries.isEmpty)
      let report = try await peer.bootstrap()
      #expect(report.unreadable.isEmpty)
      #expect(peer.entries.isEmpty)
      #expect(FileManager.default.fileExists(atPath: session.context.directory.path))
    }
    let id = try await runtime.create(.init(environment: "production")).id
    try await peer.bootstrap()
    #expect(peer.entries.map(\.id) == [id])
    Session.onShutdown = { session in
      try await peer.refresh()
      #expect(peer.entries.isEmpty)
      let report = try await self.makeRuntime().bootstrap()
      #expect(report.removalFailures.isEmpty)
      #expect(FileManager.default.fileExists(atPath: session.context.directory.path))
    }
    try await runtime.retire(id)
    Session.onShutdown = nil
  }

  @Test
  func creationAndRetirementCommitOnlyInMetadata() async throws {
    let runtime = makeRuntime()
    let configuration = Session.Configuration(environment: "production")
    Session.onStart = { session in
      let directory = session.context.directory.deletingLastPathComponent()
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      #expect(names == ["Data"])
    }
    let entry = try await runtime.create(configuration)
    let directory = root.appending(path: entry.id.rawValue)
    let url = directory.appending(path: "container.json")
    func checkRecord(_ state: String) throws {
      #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["Data", "container.json"])
      let data = try Data(contentsOf: url)
      let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      #expect(json["state"] as? String == state)
      let metadata = try JSONDecoder().decode(ContainerMetadata<Session.Configuration>.self, from: data)
      #expect(metadata.configuration == configuration)
      #expect(metadata.createdAt == entry.createdAt)
    }

    try checkRecord("active")
    Session.onShutdown = { _ in try checkRecord("pendingRemoval") }
    try await runtime.retire(entry.id)
    try checkRecord("pendingRemoval")
  }

  @Test
  func restoresLegacyMetadataAndCommitsRetirementInTheNewFormat() async throws {
    let store = PersistentContainerStore(rootDirectory: root)
    let location = try store.create()
    try FileManager.default.createDirectory(at: store.dataDirectory(for: location.id), withIntermediateDirectories: false)
    let url = location.directory.appending(path: "container.json")
    let legacy = #"{"createdAt":123,"configuration":{"environment":"staging","failsToBuild":false}}"#
    try Data(legacy.utf8).write(to: url)

    let runtime = makeRuntime()
    try await runtime.bootstrap()
    let entry = try #require(runtime.entry(for: location.id))
    #expect(entry.configuration == .init(environment: "staging"))
    #expect(entry.createdAt == Date(timeIntervalSinceReferenceDate: 123))
    try await runtime.retire(location.id)
    let metadata = try JSONDecoder().decode(ContainerMetadata<Session.Configuration>.self, from: Data(contentsOf: url))
    #expect(metadata.state == .pendingRemoval)
    #expect(metadata.createdAt == entry.createdAt)
    #expect(metadata.configuration == entry.configuration)
    try await makeRuntime().bootstrap()
    #expect(!FileManager.default.fileExists(atPath: location.directory.path))
  }

  @Test(arguments: [
    "{",
    #"{"state":"future","createdAt":0,"configuration":{"environment":"staging","failsToBuild":false}}"#,
    #"{"state":null,"createdAt":0,"configuration":{"environment":"staging","failsToBuild":false}}"#,
  ])
  func unreadableMetadataDoesNotAuthorizeCleanup(json: String) async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    defer { session.context.defaults.removePersistentDomain(forName: session.context.resourceName) }
    let directory = session.context.directory.deletingLastPathComponent()
    let url = directory.appending(path: "container.json")
    let data = Data(json.utf8)
    try data.write(to: url)
    let runtime = makeRuntime { _, _ in Issue.record("Unreadable metadata triggered cleanup") }

    #expect(try await runtime.refresh().unreadable[session.context.id] is DecodingError)
    let report = try await runtime.bootstrap()
    #expect(report.unreadable[session.context.id] is DecodingError)
    #expect(report.removalFailures.isEmpty)
    #expect(runtime.entries.isEmpty)
    #expect(try Data(contentsOf: url) == data)
    #expect(session.context.defaults.bool(forKey: "built"))
  }

  @Test
  func restoresAContainerAfterRelaunch() async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    #expect(session.context.origin == .created)
    session.context.defaults.set(3, forKey: "count")
    try Data([1]).write(to: session.context.directory.appending(path: "note"))

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    let restored = try await relaunched.instance(for: session.context.id)

    #expect(relaunched.entries.map(\.id) == [session.context.id])
    #expect(restored !== session)
    #expect(restored.context.origin == .restored)
    #expect(restored.context.configuration == .init(environment: "production"))
    #expect(restored.context.defaults.integer(forKey: "count") == 3)
    #expect(try Data(contentsOf: restored.context.directory.appending(path: "note")) == Data([1]))
  }

  @Test
  func reportsAContainerWhoseConfigurationDoesNotDecode() async throws {
    let guests = ContainerRuntime<Guest>(rootDirectory: .init(url: root), namespace: namespace) { context in
      Guest(context: context)
    }
    let entry = try await guests.create(.init(nickname: "Taylor"))
    let guest = try #require(entry.instance)

    let runtime = makeRuntime()
    let report = try await runtime.bootstrap()

    #expect(runtime.entries.isEmpty)
    #expect(report.unreadable[guest.context.id] is DecodingError)
    #expect(FileManager.default.fileExists(atPath: guest.context.directory.path))
  }

  @Test
  func resourceNameIsAvailableBeforeStartupAndDuringCleanup() async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    let id = session.context.id
    let name = session.context.resourceName
    let runtime = makeRuntime()
    Session.reset()
    try await runtime.bootstrap()
    #expect(runtime.resourceName(for: id) == name)
    try await runtime.retire(id)

    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { removedID, resourceName in
      #expect(resourceName == name)
      await cleanup.record(removedID)
    }
    try await relaunched.bootstrap()
    #expect(await cleanup.ids == [id])
    #expect(Session.builds == 0)
  }

  @Test
  func concurrentBootstrapsShareOneCleanup() async throws {
    let runtime = makeRuntime()
    let id = try await runtime.create(.init(environment: "production")).id
    try await runtime.retire(id)

    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { id, _ in
      await cleanup.holdFirstRemoval(id)
    }
    let first = Task { try await relaunched.bootstrap() }
    await cleanup.waitForRemoval()

    let other = makeRuntime { id, _ in
      await cleanup.record(id)
    }
    let report = try await other.bootstrap()
    #expect(report.removalFailures.isEmpty)
    #expect(other.entries.isEmpty)
    #expect(await cleanup.ids == [id])

    // The main-actor task resumes cleanup after the second call joins this attempt.
    Task { await cleanup.resumeRemoval() }
    let joined = try await relaunched.bootstrap()
    #expect(joined.removalFailures.isEmpty)
    #expect(try await first.value.removalFailures.isEmpty)
    #expect(await cleanup.ids == [id])
  }

  @Test(arguments: [true, false])
  func concurrentBootstrapsShareCleanupAndRetryOnlyFailedRemovals(cancelInitiator: Bool) async throws {
    let runtime = makeRuntime()
    let kept = try await create(.init(environment: "staging"), in: runtime).context
    defer {
      kept.defaults.removePersistentDomain(forName: kept.resourceName)
    }
    let retired = try await create(.init(environment: "production"), in: runtime).context
    try await runtime.retire(retired.id)
    // Cleanup depends on the state, even if the configuration is no longer decodable.
    let metadata = retired.directory.deletingLastPathComponent().appending(path: "container.json")
    try Data(#"{"state":"pendingRemoval","configuration":42}"#.utf8).write(to: metadata)

    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { [name = retired.resourceName] id, resourceName in
      #expect(resourceName == name)
      await cleanup.holdFirstRemoval(id)
      try Task.checkCancellation()
    }

    let first = Task { try await relaunched.bootstrap() }
    await cleanup.waitForRemoval()
    let second = Task {
      // This task stays on the main actor until bootstrap suspends to wait for the first call.
      Task { await cleanup.resumeRemoval() }
      return try await relaunched.bootstrap()
    }
    (cancelInitiator ? first : second).cancel()

    let reports = try await [first.value, second.value]
    for report in reports {
      #expect(report.unreadable.isEmpty)
      if cancelInitiator {
        #expect(report.removalFailures[retired.id] is CancellationError)
      } else {
        #expect(report.removalFailures.isEmpty)
      }
    }
    #expect(await cleanup.ids == [retired.id])
    #expect(retired.defaults.bool(forKey: "built") == cancelInitiator)
    #expect(relaunched.entries.map(\.id) == [kept.id])

    let retry = try await relaunched.bootstrap()
    #expect(retry.removalFailures.isEmpty)
    #expect(await cleanup.ids == (cancelInitiator ? [retired.id, retired.id] : [retired.id]))
    #expect(retired.defaults.object(forKey: "built") == nil)
    #expect(relaunched.entries.map(\.id) == [kept.id])
  }

  @Test
  func aThrownBootstrapErrorReachesAllCallersAndAllowsAnotherAttempt() async throws {
    let runtime = makeRuntime()
    let id = try await runtime.create(.init(environment: "production")).id
    try await runtime.retire(id)
    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { id, _ in
      await cleanup.holdFirstRemoval(id)
    }
    let first = Task { try await relaunched.bootstrap() }
    await cleanup.waitForRemoval()

    do {
      // Make the final inventory read fail after the shared attempt has begun.
      try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
      defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
      }
      let second = Task {
        Task { await cleanup.resumeRemoval() }
        return try await relaunched.bootstrap()
      }
      let firstError = await #expect(throws: CocoaError.self) { try await first.value }
      let secondError = await #expect(throws: CocoaError.self) { try await second.value }
      #expect(firstError?.code == secondError?.code)
    }

    let retry = try await relaunched.bootstrap()
    #expect(retry.removalFailures.isEmpty)
    #expect(await cleanup.ids == [id, id])
  }

  @Test
  func aRestoredContainerKnowsItsConfigurationBeforeItStarts() async throws {
    let id = try await makeRuntime().create(.init(environment: "staging")).id
    let relaunched = makeRuntime()
    Session.reset()

    try await relaunched.bootstrap()

    #expect(relaunched.entry(for: id)?.configuration == .init(environment: "staging"))
    #expect(Session.builds == 0)
  }

  @Test
  func anEntryStartsRunsAndShutsDown() async throws {
    let id = try await makeRuntime().create(.init(environment: "production")).id
    let runtime = makeRuntime()
    try await runtime.bootstrap()
    Session.reset()
    Session.holdsStart = true

    let entry = try #require(runtime.entry(for: id))
    #expect(isIdle(entry.phase))

    let build = Task {
      try await runtime.instance(for: id)
    }
    while Session.pendingStart == nil {
      await Task.yield()
    }
    #expect(isStarting(entry.phase))
    #expect(Session.events == ["init", "start"])

    Session.pendingStart?.resume()
    let session = try await build.value
    #expect(entry.instance === session)
    #expect(session.context.phase == .active)
    #expect(Session.events == ["init", "start"])

    try await runtime.retire(id)

    #expect(Session.events == ["init", "start", "shutdown"])
    #expect(isRetiring(entry.phase))
    #expect(session.context.phase == .closed)
    #expect(runtime.entries.isEmpty)
  }

  @Test
  func containersKeepSeparateStorage() async throws {
    let runtime = makeRuntime()
    let first = try await create(.init(environment: "production"), in: runtime)
    let second = try await create(.init(environment: "production"), in: runtime)
    first.context.defaults.set(1, forKey: "count")

    #expect(first.context.directory != second.context.directory)
    #expect(first.context.resourceName != second.context.resourceName)
    #expect(second.context.defaults.object(forKey: "count") == nil)
    #expect(runtime.entries.map(\.id) == [first.context.id, second.context.id])
  }

  @Test(arguments: [false, true], [false, true])
  func failedCreationWriteShutsDownTheStartedInstance(failShutdown: Bool, retireDuringCleanup: Bool) async throws {
    let runtime = makeRuntime()
    var instance: Session?
    var retirement: Task<Void, any Error>?
    Session.onStart = { session in
      instance = session
      let directory = session.context.directory.deletingLastPathComponent()
      try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    }
    defer {
      if let directory = instance?.context.directory.deletingLastPathComponent() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
      }
    }
    Session.onShutdown = { session in
      #expect(session === instance)
      #expect(session.context.phase == .closing)
      if retireDuringCleanup {
        let id = session.context.id
        let entry = try #require(runtime.entry(for: id))
        retirement = Task { try await runtime.retire(id) }
        while !self.isRetiring(entry.phase) { await Task.yield() }
      }
      if failShutdown { throw Session.ShutdownFailure() }
    }

    await #expect {
      try await runtime.create(.init(environment: "production"))
    } throws: { error in
      failShutdown ? error is Session.ShutdownFailure : error is CocoaError
    }
    if let retirement {
      if failShutdown {
        await #expect(throws: Session.ShutdownFailure.self) { try await retirement.value }
      } else {
        try await retirement.value
      }
    }
    let context = try #require(instance?.context)
    let directory = context.directory.deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    #expect(Session.events == ["init", "start", "shutdown"])
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "container.json").path))

    if failShutdown {
      #expect(context.phase == .shutdownFailed)
      try await makeRuntime().bootstrap()
      #expect(FileManager.default.fileExists(atPath: context.directory.path))
      Session.onShutdown = nil
      try await runtime.retire(context.id)
      #expect(Session.shutdowns == 2)
    }
    #expect(context.phase == .closed)
    #expect(runtime.entries.isEmpty)
    try await makeRuntime().bootstrap()
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(context.defaults.object(forKey: "built") == nil)
  }

  @Test
  func aFailedCreationSkipsShutdownAndTheNextLaunchErasesTheContainer() async throws {
    let runtime = makeRuntime()

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.create(.init(environment: "production", failsToBuild: true))
    }

    #expect(Session.shutdowns == 0)
    let leftover = try #require(Session.lastResourceName)
    #expect(runtime.entries.isEmpty)
    #expect(try PersistentContainerStore(rootDirectory: root).list().isEmpty)

    try await makeRuntime().bootstrap()

    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    #expect(UserDefaults(suiteName: leftover)?.object(forKey: "built") == nil)
  }

  @Test
  func aFailedRestoreClosesItsContextWithoutRetiringTheAccount() async throws {
    let id = try await makeRuntime().create(.init(environment: "production")).id
    let runtime = makeRuntime()
    try await runtime.bootstrap()
    var failedContext: ContainerContext<Session.Configuration>?
    Session.onStart = { session in
      failedContext = session.context
      throw Session.BuildFailure()
    }

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.instance(for: id)
    }

    #expect(Session.shutdowns == 0)
    #expect(failedContext?.phase == .closed)
    #expect(try PersistentContainerStore(rootDirectory: root).list() == [id])

    Session.onStart = nil
    let retry = try await runtime.instance(for: id)
    #expect(retry.context !== failedContext)
    #expect(failedContext?.origin == .restored)
    #expect(retry.context.origin == .restored)
    #expect(retry.context.phase == .active)
  }

  @Test
  func retryingABuildNeverReactivatesTheFailedContext() async throws {
    let id = try await makeRuntime().create(.init(environment: "production")).id
    var failedContext: ContainerContext<Session.Configuration>?
    let runtime = ContainerRuntime<Session>(rootDirectory: .init(url: root), namespace: namespace) { context in
      if failedContext == nil {
        failedContext = context
        throw Session.BuildFailure()
      }
      return Session(context: context)
    }
    try await runtime.bootstrap()

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.instance(for: id)
    }

    let failed = try #require(failedContext)
    let retry = try await runtime.instance(for: id)
    #expect(retry.context.phase == .active)
    #expect(failed.phase == .closed)
    #expect(failed.ifActive { true } == nil)
  }

  @Test
  func bootstrapRetriesInterruptedCreationCleanupWithoutMetadata() async throws {
    let store = PersistentContainerStore(rootDirectory: root)
    let location = try store.create()
    let data = store.dataDirectory(for: location.id)
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false)
    try Data([1]).write(to: data.appending(path: "unfinished"))
    let cleanup = RemovalProbe()
    let runtime = makeRuntime { id, _ in
      await cleanup.record(id)
      if await cleanup.ids.count == 1 { throw CancellationError() }
    }

    #expect(try await runtime.refresh().unreadable.isEmpty)
    #expect(runtime.entries.isEmpty)
    #expect(await cleanup.ids.isEmpty)
    let first = try await runtime.bootstrap()
    #expect(first.removalFailures[location.id] is CancellationError)
    #expect(try FileManager.default.contentsOfDirectory(atPath: location.directory.path) == ["Data"])
    #expect(try await runtime.bootstrap().removalFailures.isEmpty)
    #expect(await cleanup.ids == [location.id, location.id])
    #expect(!FileManager.default.fileExists(atPath: location.directory.path))
  }

  @Test(arguments: ["preparing", ".removal-marker"], [false, true])
  func legacyMarkersTakePrecedenceOverMetadata(marker: String, metadataWritten: Bool) async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    let container = session.context.directory.deletingLastPathComponent()
    try Data().write(to: container.appending(path: marker))
    if !metadataWritten {
      try FileManager.default.removeItem(at: container.appending(path: "container.json"))
    }

    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { id, _ in
      await cleanup.record(id)
    }
    try await relaunched.refresh()
    #expect(relaunched.entries.isEmpty)
    #expect(await cleanup.ids.isEmpty)
    try await relaunched.bootstrap()

    #expect(await cleanup.ids == [session.context.id])
    #expect(relaunched.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
  }

  @Test
  func bootstrapRemovesAnEmptyDirectoryLeftAfterMetadataWasDeleted() async throws {
    let runtime = makeRuntime()
    let context = try await create(.init(environment: "production"), in: runtime).context
    let directory = context.directory.deletingLastPathComponent()
    try await runtime.retire(context.id)
    try await makeRuntime().bootstrap()

    // Reproduce an interruption between unlinking the metadata and removing its parent.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let relaunched = makeRuntime { _, _ in
      Issue.record("Cleanup already ran before the metadata disappeared.")
    }
    let refresh = try await relaunched.refresh()
    #expect(refresh.unreadable[context.id] != nil)
    #expect(FileManager.default.fileExists(atPath: directory.path))
    let report = try await relaunched.bootstrap()

    #expect(report.unreadable.isEmpty)
    #expect(report.removalFailures.isEmpty)
    #expect(relaunched.entries.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test
  func missingMetadataDoesNotAuthorizeDeletingUnmarkedData() async throws {
    let store = PersistentContainerStore(rootDirectory: root)
    let damaged = try store.create()
    let note = damaged.directory.appending(path: "note")
    try Data([7]).write(to: note)
    let other = try store.create(ContainerID("unrelated"))

    let runtime = makeRuntime { _, _ in
      Issue.record("Unmarked storage must not trigger external cleanup.")
    }
    let report = try await runtime.bootstrap()

    #expect(Set(report.unreadable.keys) == [damaged.id, other.id])
    #expect(try Data(contentsOf: note) == Data([7]))
    #expect(FileManager.default.fileExists(atPath: other.directory.path))
  }

  @Test
  func retirementClosesTheContextAndTheNextLaunchErasesStorage() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let context = session.context
    let container = context.directory.deletingLastPathComponent()
    context.defaults.set(1, forKey: "count")

    try await runtime.retire(context.id)

    #expect(session.didShutdown)
    #expect(context.phase == .closed)
    #expect(context.ifActive { true } == nil)
    #expect(runtime.entries.isEmpty)
    #expect(FileManager.default.fileExists(atPath: context.directory.path))
    #expect(context.defaults.integer(forKey: "count") == 1)

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()

    #expect(relaunched.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
    #expect(UserDefaults(suiteName: context.resourceName)?.object(forKey: "count") == nil)
  }

  @Test
  func failedShutdownKeepsTheInstanceOnlyForRetryingReplacement() async throws {
    let runtime = makeRuntime { _, _ in
      Issue.record("Pending shutdown must keep its storage until the next launch.")
    }
    let entry = try await runtime.create(.init(environment: "staging"))
    let original = try #require(entry.instance.map(ObjectIdentifier.init))
    let context = try #require(entry.instance?.context)
    context.defaults.set(7, forKey: "count")

    let store = PersistentContainerStore(rootDirectory: root)
    Session.onShutdown = { closing in
      #expect(try store.list().isEmpty)
      #expect(closing.context.phase == .closing)
      #expect(closing.context.ifActive { true } == nil)
      throw Session.ShutdownFailure()
    }

    await #expect(throws: Session.ShutdownFailure.self) {
      try await runtime.replace(context.id)
    }

    try await runtime.refresh()
    #expect(runtime.entry(for: context.id) === entry)
    guard case .shutdownFailed(let error) = entry.phase else {
      Issue.record("A failed shutdown must remain available for retry.")
      return
    }
    #expect(error is Session.ShutdownFailure)
    #expect(runtime.entries.map(\.id) == [context.id])
    #expect(entry.instance == nil)
    #expect(context.phase == .shutdownFailed)
    #expect(context.ifActive { true } == nil)
    await #expect {
      try await runtime.instance(for: context.id)
    } throws: { error in
      guard case ContainerRuntimeError.shutdownFailed(let id) = error else {
        return false
      }
      return id == context.id
    }
    #expect(Session.builds == 1)

    try await runtime.bootstrap()
    #expect(context.defaults.integer(forKey: "count") == 7)
    #expect(FileManager.default.fileExists(atPath: context.directory.path))

    Session.onShutdown = { closing in
      #expect(ObjectIdentifier(closing) == original)
      #expect(closing.context.phase == .closing)
    }
    let replacement = try await runtime.replace(context.id)
    #expect(replacement.id != context.id)
    #expect(runtime.entries.map(\.id) == [replacement.id])
    #expect(context.phase == .closed)
    #expect(Session.shutdowns == 2)
    #expect(Session.builds == 2)
  }

  @Test
  func aRelaunchCleansUpFailedShutdownWithoutRestoringTheInstance() async throws {
    let context: ContainerContext<Session.Configuration>
    do {
      let runtime = makeRuntime()
      context = try await create(.init(environment: "staging"), in: runtime).context
      Session.onShutdown = { _ in
        throw Session.ShutdownFailure()
      }

      for _ in 0..<2 {
        await #expect(throws: Session.ShutdownFailure.self) {
          try await runtime.retire(context.id)
        }
        #expect(context.phase == .shutdownFailed)
      }

      try await makeRuntime().bootstrap()
      #expect(FileManager.default.fileExists(atPath: context.directory.path))
    }

    let cleanup = RemovalProbe()
    let relaunched = makeRuntime { id, _ in
      await cleanup.record(id)
    }
    try await relaunched.bootstrap()

    #expect(await cleanup.ids == [context.id])
    #expect(relaunched.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: context.directory.path))
    #expect(context.defaults.object(forKey: "built") == nil)
    #expect(Session.builds == 1)
    #expect(Session.shutdowns == 2)
  }

  @Test(arguments: [true, false])
  func cancellationDuringSharedShutdownCannotReopenTheContainer(throwsOnCancel: Bool) async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let id = session.context.id
    var pending: CheckedContinuation<Void, Never>?
    Session.onShutdown = { _ in
      await withCheckedContinuation { pending = $0 }
      #expect(Task.isCancelled)
      if throwsOnCancel {
        try Task.checkCancellation()
      }
    }

    let first = Task {
      try await runtime.retire(id)
    }
    while pending == nil {
      await Task.yield()
    }

    // Resume on the main actor once this caller has joined the in-flight retirement.
    Task {
      first.cancel()
      pending?.resume()
    }
    if throwsOnCancel {
      await #expect(throws: CancellationError.self) {
        try await runtime.retire(id)
      }
      await #expect(throws: CancellationError.self) {
        try await first.value
      }
      #expect(Session.shutdowns == 1)
      #expect(session.context.phase == .shutdownFailed)
      #expect(runtime.entry(for: id)?.instance == nil)

      Session.onShutdown = nil
      try await runtime.retire(id)
      #expect(Session.shutdowns == 2)
    } else {
      try await runtime.retire(id)
      try await first.value
      #expect(Session.shutdowns == 1)
    }

    #expect(runtime.entries.isEmpty)
    #expect(session.context.phase == .closed)
    #expect(try PersistentContainerStore(rootDirectory: root).list().isEmpty)
  }

  @Test
  func failedRetirementWriteReopensTheSameContext() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let context = session.context
    let directory = context.directory.deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

    await #expect(throws: CocoaError.self) {
      try await runtime.retire(context.id)
    }

    #expect(Session.shutdowns == 0)
    let peer = makeRuntime()
    try await peer.bootstrap()
    #expect(peer.entry(for: context.id)?.configuration == context.configuration)
    #expect(context.phase == .active)
    #expect(runtime.entry(for: context.id)?.instance === session)
    #expect(context.ifActive { true } == true)

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    try await runtime.retire(context.id)
    #expect(runtime.entries.isEmpty)
    #expect(Session.shutdowns == 1)
  }

  @Test
  func bootstrapNeverErasesContainersUsedInTheSameLaunch() async throws {
    let restored = try await create(.init(environment: "production"), in: makeRuntime()).context
    let runtime = makeRuntime { _, _ in
      Issue.record("A container used by this runtime must wait for the next launch.")
    }
    let created = try await create(.init(environment: "production"), in: runtime).context
    try await runtime.retire(created.id)
    try await runtime.bootstrap()
    try await runtime.retire(restored.id)

    try await runtime.bootstrap()

    #expect(runtime.entries.isEmpty)
    for context in [created, restored] {
      #expect(context.defaults.bool(forKey: "built"))
      #expect(FileManager.default.fileExists(atPath: context.directory.path))
    }

    try await makeRuntime().bootstrap()

    for context in [created, restored] {
      #expect(context.defaults.object(forKey: "built") == nil)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test
  func concurrentRequestsShareOneBuild() async throws {
    let id = try await makeRuntime().create(.init(environment: "production")).id
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    Session.reset()

    async let first = relaunched.instance(for: id)
    async let second = relaunched.instance(for: id)
    let instances = try await [first, second]

    #expect(Session.builds == 1)
    #expect(instances[0] === instances[1])
  }

  @Test
  func retiringDuringABuildTakesItOver() async throws {
    let id = try await makeRuntime().create(.init(environment: "production")).id
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    Session.reset()

    let build = Task {
      try await relaunched.instance(for: id)
    }
    await Task.yield()
    try await relaunched.retire(id)

    await #expect(throws: ContainerRuntimeError.self) {
      try await build.value
    }
    #expect(Session.builds == 1)
    #expect(Session.shutdowns == 1)
    #expect(relaunched.entries.isEmpty)
  }

  @Test
  func failedStartAndRetirementCloseTheContextOnce() async throws {
    let runtime = makeRuntime()
    Session.holdsStart = true
    var failedContext: ContainerContext<Session.Configuration>?
    Session.onStart = { session in
      failedContext = session.context
    }

    let creation = Task {
      try await runtime.create(.init(environment: "production", failsToBuild: true))
    }
    while Session.pendingStart == nil {
      await Task.yield()
    }

    let entry = try #require(runtime.entries.first)
    let retirement = Task {
      try await runtime.retire(entry.id)
    }
    while !isRetiring(entry.phase) {
      await Task.yield()
    }
    Session.pendingStart?.resume()

    await #expect(throws: Session.BuildFailure.self) {
      try await creation.value
    }
    try await retirement.value
    #expect(Session.shutdowns == 0)
    #expect(failedContext?.phase == .closed)
    #expect(runtime.entries.isEmpty)
  }

  @Test
  func cancellationBeforeMarkingKeepsTheCompletedBuildRestorable() async throws {
    let runtime = makeRuntime()
    Session.holdsStart = true

    let creation = Task {
      try await runtime.create(.init(environment: "production"))
    }
    while Session.pendingStart == nil {
      await Task.yield()
    }
    let entry = try #require(runtime.entries.first)
    let retirement = Task {
      try await runtime.retire(entry.id)
    }
    while !isRetiring(entry.phase) {
      await Task.yield()
    }
    retirement.cancel()
    Session.pendingStart?.resume()

    await #expect(throws: CancellationError.self) {
      try await retirement.value
    }
    // The creator can resume either during retirement or after the context reopens.
    do {
      let created = try await creation.value
      #expect(created === entry)
    } catch ContainerRuntimeError.retiring(let id) {
      #expect(id == entry.id)
    }

    let session = try #require(entry.instance)
    #expect(try await runtime.instance(for: entry.id) === session)
    #expect(session.context.phase == .active)
    #expect(Session.builds == 1)
    #expect(Session.shutdowns == 0)
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.map(\.id) == [entry.id])
  }

  @Test
  func overlappingReplacementsShareOneSuccessor() async throws {
    let runtime = makeRuntime()
    let original = try await runtime.create(.init(environment: "production"))
    var shutdown: CheckedContinuation<Void, Never>?
    var startup: CheckedContinuation<Void, Never>?
    Session.onShutdown = { _ in
      await withCheckedContinuation { shutdown = $0 }
    }
    Session.onStart = { _ in
      Session.onStart = nil
      await withCheckedContinuation { startup = $0 }
    }

    let first = Task { try await runtime.replace(original.id) }
    while shutdown == nil {
      await Task.yield()
    }
    let duringShutdown = Task {
      // The main actor enters replace before shutdown can resume.
      shutdown?.resume()
      return try await runtime.replace(original.id)
    }
    while startup == nil {
      await Task.yield()
    }
    #expect(runtime.entry(for: original.id) == nil)
    duringShutdown.cancel()
    Task { startup?.resume() }
    let duringStartup = try await runtime.replace(original.id)

    #expect(try await first.value === duringStartup)
    #expect(try await duringShutdown.value === duringStartup)
    #expect(Session.shutdowns == 1)
    #expect(Session.builds == 2)
    #expect(runtime.entries.map(\.id) == [duringStartup.id])
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.map(\.id) == [duringStartup.id])

    await #expect {
      try await runtime.replace(original.id)
    } throws: { error in
      guard case ContainerRuntimeError.notFound(let id) = error else { return false }
      return id == original.id
    }
  }

  @Test(arguments: [true, false])
  func replacementFailureReachesEveryCaller(duringShutdown: Bool) async throws {
    let runtime = makeRuntime()
    let original = try await runtime.create(.init(environment: "production"))
    var pending: CheckedContinuation<Void, Never>?
    if duringShutdown {
      Session.onShutdown = { _ in
        await withCheckedContinuation { pending = $0 }
        throw Session.ShutdownFailure()
      }
    } else {
      Session.onStart = { _ in
        await withCheckedContinuation { pending = $0 }
        throw Session.BuildFailure()
      }
    }

    // The implicit request must resolve to the original value even after retirement.
    let first = Task { try await runtime.replace(original.id, configuration: original.configuration) }
    while pending == nil {
      await Task.yield()
    }
    Task { pending?.resume() }
    if duringShutdown {
      await #expect(throws: Session.ShutdownFailure.self) { try await runtime.replace(original.id) }
      await #expect(throws: Session.ShutdownFailure.self) { try await first.value }
      Session.onShutdown = nil
      let replacement = try await runtime.replace(original.id)
      #expect(runtime.entries.map(\.id) == [replacement.id])
    } else {
      await #expect(throws: Session.BuildFailure.self) { try await runtime.replace(original.id) }
      await #expect(throws: Session.BuildFailure.self) { try await first.value }
      #expect(runtime.entries.isEmpty)
      await #expect(throws: ContainerRuntimeError.self) { try await runtime.replace(original.id) }
    }
    #expect(Session.builds == 2)
  }

  @Test
  func cancellingTheFirstReplacementBeforeMarkingAllowsRetry() async throws {
    let runtime = makeRuntime()
    // A build in progress holds retirement before it marks the container.
    Session.holdsStart = true
    let creation = Task { try await runtime.create(.init(environment: "production")) }
    while Session.pendingStart == nil {
      await Task.yield()
    }
    let entry = try #require(runtime.entries.first)
    let id = entry.id
    let first = Task { try await runtime.replace(id) }
    while !isRetiring(entry.phase) {
      await Task.yield()
    }

    Task {
      first.cancel()
      Session.holdsStart = false
      Session.pendingStart?.resume()
    }
    await #expect(throws: CancellationError.self) { try await runtime.replace(id) }
    await #expect(throws: CancellationError.self) { try await first.value }
    _ = try? await creation.value
    let session = try #require(entry.instance)
    #expect(session.context.phase == .active)
    let replacement = try await runtime.replace(id)
    #expect(runtime.entries.map(\.id) == [replacement.id])
  }

  @Test(arguments: [true, false])
  func replacementsCompareConfigurationsDuringSuccessorStartup(explicitFirst: Bool) async throws {
    let runtime = makeRuntime()
    let original = try await runtime.create(.init(environment: "staging"))
    let other = try await runtime.create(original.configuration)
    let next = Session.Configuration(environment: "production")
    var startup: CheckedContinuation<Void, Never>?
    Session.onStart = { _ in
      Session.onStart = nil
      await withCheckedContinuation { startup = $0 }
    }
    let first = Task {
      if explicitFirst {
        return try await runtime.replace(original.id, configuration: next)
      }
      return try await runtime.replace(original.id)
    }
    while startup == nil {
      await Task.yield()
    }

    #expect(runtime.entry(for: original.id) == nil)
    let independent = try await runtime.replace(other.id)
    let created = try await runtime.create(next)
    let expected = explicitFirst ? next : original.configuration
    let conflicting = explicitFirst ? original.configuration : next
    await #expect {
      try await runtime.replace(original.id, configuration: conflicting)
    } throws: { error in
      (error as? ContainerRuntime<Session>.ReplacementConflict)?.id == original.id
    }
    if explicitFirst {
      await #expect(throws: ContainerRuntime<Session>.ReplacementConflict.self) {
        try await runtime.replace(original.id)
      }
    }
    Task { startup?.resume() }
    let replacement = try await runtime.replace(original.id, configuration: expected)
    #expect(try await first.value === replacement)
    #expect(replacement.configuration == expected)
    #expect(runtime.entries.map(\.id) == [replacement.id, independent.id, created.id])
  }

  @Test
  func replacementUsesTheSuppliedConfigurationAcrossLaunches() async throws {
    let runtime = makeRuntime()
    let old = try await create(.init(environment: "staging"), in: runtime)
    let next = Session.Configuration(environment: "production")
    let entry = try await runtime.replace(old.context.id, configuration: next)
    let replacement = try #require(entry.instance)
    #expect(old.didShutdown)
    #expect(entry.id != old.context.id)
    #expect(replacement.context.configuration == next)

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.map(\.id) == [entry.id])
    let restored = try await relaunched.instance(for: entry.id)
    #expect(restored.context.configuration == next)
  }

  @Test
  func replacingAnUnknownIDDoesNotCreateAContainer() async throws {
    let runtime = makeRuntime()
    let id = ContainerID(UUID())
    await #expect {
      try await runtime.replace(id, configuration: .init(environment: "production"))
    } throws: { error in
      guard case ContainerRuntimeError.notFound(let missing) = error else {
        return false
      }
      return missing == id
    }
    #expect(runtime.entries.isEmpty)
    #expect(Session.builds == 0)
  }

  @Test
  func failedSuccessorStartDoesNotRestoreTheRetiredContainer() async throws {
    let runtime = makeRuntime()
    let old = try await create(.init(environment: "staging"), in: runtime)
    let next = Session.Configuration(environment: "production", failsToBuild: true)

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.replace(old.context.id, configuration: next)
    }

    #expect(old.didShutdown)
    #expect(runtime.entries.isEmpty)
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.isEmpty)
  }

  @Test
  func replacementStartsAFreshContainerWithTheSameConfiguration() async throws {
    let runtime = makeRuntime()
    let old = try await create(.init(environment: "staging"), in: runtime)
    old.context.defaults.set(1, forKey: "count")

    let replacement = try #require(try await runtime.replace(old.context.id).instance)

    #expect(replacement.context.id != old.context.id)
    #expect(replacement.context.origin == .created)
    #expect(replacement.context.configuration == .init(environment: "staging"))
    #expect(replacement.context.defaults.object(forKey: "count") == nil)
    #expect(old.didShutdown)
    #expect(runtime.entries.map(\.id) == [replacement.context.id])
  }

  @Test(arguments: [true, false])
  func failedAppCleanupPreservesFilesAndDefaultsUntilRetry(afterRelaunch: Bool) async throws {
    struct CleanupFailure: Error {}

    let runtime = makeRuntime()
    let kept = try await create(.init(environment: "production"), in: runtime).context
    defer {
      kept.defaults.removePersistentDomain(forName: kept.resourceName)
    }
    let blocked = try await create(.init(environment: "production"), in: runtime).context
    let other = try await create(.init(environment: "production"), in: runtime).context
    let note = blocked.directory.appending(path: "note")
    try Data([1]).write(to: note)
    try await runtime.retire(blocked.id)
    try await runtime.retire(other.id)

    let cleanup = RemovalProbe()
    let beforeRemoving: @Sendable (ContainerID, String) async throws -> Void = { [blockedID = blocked.id] id, _ in
      let previous = await cleanup.ids
      await cleanup.record(id)
      if id == blockedID, !previous.contains(id) {
        throw CleanupFailure()
      }
    }
    let relaunched = makeRuntime(beforeRemoving: beforeRemoving)
    let report = try await relaunched.bootstrap()

    let attempts = await cleanup.ids
    #expect(attempts.count == 2)
    #expect(Set(attempts) == [blocked.id, other.id])
    #expect(report.removalFailures.count == 1)
    #expect(report.removalFailures[blocked.id] is CleanupFailure)
    #expect(relaunched.entries.map(\.id) == [kept.id])
    #expect(try Data(contentsOf: note) == Data([1]))
    #expect(blocked.defaults.bool(forKey: "built"))
    #expect(!FileManager.default.fileExists(atPath: other.directory.path))
    #expect(other.defaults.object(forKey: "built") == nil)

    let retry = afterRelaunch ? makeRuntime(beforeRemoving: beforeRemoving) : relaunched
    let retried = try await retry.bootstrap()

    #expect(await cleanup.ids == attempts + [blocked.id])
    #expect(retried.removalFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: blocked.directory.path))
    #expect(blocked.defaults.object(forKey: "built") == nil)
    #expect(kept.defaults.bool(forKey: "built"))
  }

  @Test
  func aFailedRemovalIsReportedAndRetriedAtTheNextLaunch() async throws {
    let runtime = makeRuntime()
    let context = try await create(.init(environment: "production"), in: runtime).context
    let directory = context.directory
    try Data([1]).write(to: directory.appending(path: "note"))
    try await runtime.retire(context.id)

    do {
      try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
      defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
      }

      let failed = try await makeRuntime().bootstrap()

      #expect(failed.removalFailures[context.id] != nil)
      let url = directory.deletingLastPathComponent().appending(path: "container.json")
      let metadata = try JSONDecoder().decode(ContainerMetadataHeader.self, from: Data(contentsOf: url))
      #expect(metadata.state == .pendingRemoval)
      #expect(context.defaults.object(forKey: "built") == nil)
      #expect(FileManager.default.fileExists(atPath: directory.path))
    }

    let retried = try await makeRuntime().bootstrap()

    #expect(retried.removalFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().path))
  }

  @Test
  func bootstrapClearsOnlyDefaultsOfMarkedContainers() async throws {
    let runtime = makeRuntime()
    let kept = try await create(.init(environment: "production"), in: runtime).context
    let retired = try await create(.init(environment: "production"), in: runtime).context
    let unrelatedName = "\(namespace)+\(UUID().uuidString)"
    let unrelated = try #require(UserDefaults(suiteName: unrelatedName))
    defer {
      unrelated.removePersistentDomain(forName: unrelatedName)
      kept.defaults.removePersistentDomain(forName: kept.resourceName)
    }
    unrelated.set(3, forKey: "count")
    kept.defaults.set(2, forKey: "count")
    retired.defaults.set(1, forKey: "count")
    try await runtime.retire(retired.id)

    try await makeRuntime().bootstrap()

    #expect(retired.defaults.object(forKey: "count") == nil)
    #expect(kept.defaults.integer(forKey: "count") == 2)
    #expect(unrelated.integer(forKey: "count") == 3)
  }

  private func isIdle(_ phase: ContainerRuntime<Session>.Entry.Phase) -> Bool {
    if case .idle = phase {
      return true
    }
    return false
  }

  private func isStarting(_ phase: ContainerRuntime<Session>.Entry.Phase) -> Bool {
    if case .starting = phase {
      return true
    }
    return false
  }

  private func isRetiring(_ phase: ContainerRuntime<Session>.Entry.Phase) -> Bool {
    if case .retiring = phase {
      return true
    }
    return false
  }

  private func create(_ configuration: Session.Configuration, in runtime: ContainerRuntime<Session>) async throws -> Session {
    let entry = try await runtime.create(configuration)
    return try #require(entry.instance)
  }

  private func makeRuntime() -> ContainerRuntime<Session> {
    makeRuntime(beforeRemoving: nil)
  }

  private func makeRuntime(
    beforeRemoving: (@Sendable (ContainerID, String) async throws -> Void)?
  ) -> ContainerRuntime<Session> {
    .init(rootDirectory: .init(url: root), namespace: namespace, beforeRemoving: beforeRemoving) { context in
      Session(context: context)
    }
  }

}

@MainActor
private final class Session: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {
    var environment: String
    var failsToBuild = false
  }

  struct BuildFailure: Error {}
  struct ShutdownFailure: Error {}

  static var onStart: (@MainActor (Session) async throws -> Void)?
  static var onShutdown: (@MainActor (Session) async throws -> Void)?

  static var builds = 0
  static var shutdowns = 0
  static var lastResourceName: String?
  /// The lifecycle calls in the order they happened.
  static var events: [String] = []
  /// When true, `start()` waits until a test resumes `pendingStart`.
  static var holdsStart = false
  /// The continuation of a `start()` held by `holdsStart`.
  static var pendingStart: CheckedContinuation<Void, Never>?

  let context: ContainerContext<Configuration>
  var didShutdown = false

  init(context: ContainerContext<Configuration>) {
    Self.builds += 1
    Self.events.append("init")
    Self.lastResourceName = context.resourceName
    context.defaults.set(true, forKey: "built")
    self.context = context
  }

  func start() async throws {
    Self.events.append("start")
    try await Self.onStart?(self)
    if Self.holdsStart {
      await withCheckedContinuation { continuation in
        Self.pendingStart = continuation
      }
    }
    await Task.yield()

    if context.configuration.failsToBuild {
      throw BuildFailure()
    }
  }

  static func reset() {
    builds = 0
    shutdowns = 0
    onStart = nil
    onShutdown = nil
    lastResourceName = nil
    events = []
    holdsStart = false
    pendingStart = nil
  }

  func shutdown() async throws {
    Self.events.append("shutdown")
    Self.shutdowns += 1
    try await Self.onShutdown?(self)
    didShutdown = true
  }

}

@MainActor
private final class Guest: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {
    var nickname: String
  }

  let context: ContainerContext<Configuration>

  init(context: ContainerContext<Configuration>) {
    self.context = context
  }

}

private actor RemovalProbe {

  private(set) var ids: [ContainerID] = []
  private var pending: CheckedContinuation<Void, Never>?

  func record(_ id: ContainerID) {
    ids.append(id)
  }

  func holdFirstRemoval(_ id: ContainerID) async {
    record(id)
    if ids.count == 1 {
      await withCheckedContinuation { pending = $0 }
    }
  }

  func waitForRemoval() async {
    while pending == nil {
      await Task.yield()
    }
  }

  func resumeRemoval() {
    pending?.resume()
    pending = nil
  }

}
