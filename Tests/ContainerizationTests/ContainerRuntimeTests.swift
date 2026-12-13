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
  func restoresAContainerAfterRelaunch() async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    session.context.defaults.set(3, forKey: "count")
    try Data([1]).write(to: session.context.directory.appending(path: "note"))

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    let restored = try await relaunched.instance(for: session.context.id)

    #expect(relaunched.entries.map(\.id) == [session.context.id])
    #expect(restored !== session)
    #expect(restored.context.configuration == .init(environment: "production"))
    #expect(restored.context.defaults.integer(forKey: "count") == 3)
    #expect(try Data(contentsOf: restored.context.directory.appending(path: "note")) == Data([1]))
  }

  @Test
  func reportsAContainerWhoseConfigurationDoesNotDecode() async throws {
    let guests = ContainerRuntime<Guest>(rootDirectory: .init(url: root), namespace: namespace, resources: []) { context in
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
    #expect(session.context.isActive)
    #expect(Session.events == ["init", "start"])

    try await runtime.retire(id)

    #expect(Session.events == ["init", "start", "shutdown"])
    #expect(isRetiring(entry.phase))
    #expect(!session.context.isActive)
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

  @Test
  func aFailedStartShutsDownAndTheNextLaunchErasesTheContainer() async throws {
    let runtime = makeRuntime()

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.create(.init(environment: "production", failsToBuild: true))
    }

    #expect(Session.shutdowns == 1)
    let leftover = try #require(Session.lastResourceName)
    #expect(runtime.entries.isEmpty)
    #expect(try PersistentContainerStore(rootDirectory: root).list().isEmpty)

    try await makeRuntime().bootstrap()

    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    #expect(UserDefaults(suiteName: leftover)?.object(forKey: "built") == nil)
  }

  @Test
  func bootstrapDiscardsAnUnfinishedCreation() async throws {
    let session = try await create(.init(environment: "production"), in: makeRuntime())
    let container = session.context.directory.deletingLastPathComponent()
    try Data().write(to: container.appending(path: "preparing"))

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()

    #expect(relaunched.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
  }

  @Test
  func retirementDrainsWorkAndTheNextLaunchErasesStorage() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let context = session.context
    let container = context.directory.deletingLastPathComponent()
    context.defaults.set(1, forKey: "count")
    let probe = WorkProbe()

    context.task {
      await probe.start()
      try? await Task.sleep(for: .seconds(60))
      await probe.finish()
    }
    await probe.waitUntilStarted()
    try await runtime.retire(context.id)

    #expect(await probe.isFinished)
    #expect(session.didShutdown)
    #expect(!context.isActive)
    #expect(context.ifActive { true } == nil)
    #expect(context.task {} == nil)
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
  func bootstrapNeverErasesContainersUsedInTheSameLaunch() async throws {
    let restoredID = try await makeRuntime().create(.init(environment: "production")).id
    let resource = RecordingResource(failuresLeft: 0)
    let runtime = makeRuntime(resources: [resource])
    let created = try await create(.init(environment: "production"), in: runtime)
    try await runtime.retire(created.context.id)
    try await runtime.bootstrap()
    try await runtime.retire(restoredID)

    try await runtime.bootstrap()

    #expect(runtime.entries.isEmpty)
    #expect(resource.erased.isEmpty)
    #expect(resource.orphanSweeps.last?.keeping == [created.context.id, restoredID])
    #expect(FileManager.default.fileExists(atPath: created.context.directory.path))

    try await makeRuntime(resources: [resource]).bootstrap()

    #expect(resource.erased.count == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test
  func retirementAwaitsWorkThatNewerWorkReplaced() async throws {
    let runtime = makeRuntime()
    let context = try await create(.init(environment: "production"), in: runtime).context
    let probe = WorkProbe()

    context.task(key: "load", mode: .dropCurrent) {
      await probe.start()
      // Ignores cancellation, as a call into an SDK might.
      await Task.detached {
        try? await Task.sleep(for: .milliseconds(200))
      }.value
      await probe.finish()
    }
    await probe.waitUntilStarted()
    context.task(key: "load", mode: .dropCurrent) {
    }
    try await runtime.retire(context.id)

    #expect(await probe.isFinished)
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
  func replacementStartsAFreshContainerWithTheSameConfiguration() async throws {
    let runtime = makeRuntime()
    let old = try await create(.init(environment: "staging"), in: runtime)
    old.context.defaults.set(1, forKey: "count")

    let replacement = try #require(try await runtime.replace(old.context.id).instance)

    #expect(replacement.context.id != old.context.id)
    #expect(replacement.context.configuration == .init(environment: "staging"))
    #expect(replacement.context.defaults.object(forKey: "count") == nil)
    #expect(old.didShutdown)
    #expect(runtime.entries.map(\.id) == [replacement.context.id])
  }

  @Test
  func aFailedErasureIsRetriedAtTheNextLaunch() async throws {
    let resource = RecordingResource(failuresLeft: 1)
    let runtime = makeRuntime(resources: [resource])
    let session = try await create(.init(environment: "production"), in: runtime)
    let container = session.context.directory.deletingLastPathComponent()
    try await runtime.retire(session.context.id)
    #expect(resource.erased.isEmpty)

    let failed = try await makeRuntime(resources: [resource]).bootstrap()

    #expect(failed.removalFailures[session.context.id] is RecordingResource.Failure)
    #expect(FileManager.default.fileExists(atPath: container.path))

    let retried = try await makeRuntime(resources: [resource]).bootstrap()

    #expect(retried.removalFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
    #expect(resource.erased == [session.context.resourceName, session.context.resourceName])
  }

  @Test
  func bootstrapKeepsResourcesOfStoredContainers() async throws {
    let resource = RecordingResource(failuresLeft: 0)
    let session = try await create(.init(environment: "production"), in: makeRuntime(resources: [resource]))

    try await makeRuntime(resources: [resource]).bootstrap()

    #expect(resource.orphanSweeps == [.init(prefix: namespace + "+", keeping: [session.context.id])])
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

  private func makeRuntime(resources: [any ContainerResource] = [UserDefaultsResource()]) -> ContainerRuntime<Session> {
    .init(rootDirectory: .init(url: root), namespace: namespace, resources: resources) { context in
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
    lastResourceName = nil
    events = []
    holdsStart = false
    pendingStart = nil
  }

  func shutdown() async {
    Self.events.append("shutdown")
    Self.shutdowns += 1
    didShutdown = true
  }

}

@MainActor
private final class Guest: ContainerInstance {

  struct Configuration: Codable, Sendable {
    var nickname: String
  }

  let context: ContainerContext<Configuration>

  init(context: ContainerContext<Configuration>) {
    self.context = context
  }

}

private actor WorkProbe {

  private(set) var isFinished = false
  private var hasStarted = false

  func start() {
    hasStarted = true
  }

  func waitUntilStarted() async {
    while !hasStarted {
      await Task.yield()
    }
  }

  func finish() {
    isFinished = true
  }

}

private final class RecordingResource: ContainerResource, @unchecked Sendable {

  struct Sweep: Equatable {
    let prefix: String
    let keeping: Set<ContainerID>
  }

  struct Failure: Error {}

  private let lock = NSLock()
  private var failuresLeft: Int
  private var erasedNames: [String] = []
  private var sweeps: [Sweep] = []

  init(failuresLeft: Int) {
    self.failuresLeft = failuresLeft
  }

  var erased: [String] {
    lock.withLock { erasedNames }
  }

  var orphanSweeps: [Sweep] {
    lock.withLock { sweeps }
  }

  func erase(name: String) throws {
    try lock.withLock {
      erasedNames.append(name)
      if failuresLeft > 0 {
        failuresLeft -= 1
        throw Failure()
      }
    }
  }

  func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
    lock.withLock {
      sweeps.append(.init(prefix: prefix, keeping: keeping))
    }
  }

}
