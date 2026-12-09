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
    let session = try await makeRuntime().create(Session.self, configuration: .init(environment: "production"))
    session.scope.defaults.set(3, forKey: "count")
    try Data([1]).write(to: session.scope.directory.appending(path: "note"))

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    let restored = try await relaunched.instance(Session.self, for: session.scope.id)

    #expect(relaunched.entries.map(\.id) == [session.scope.id])
    #expect(restored !== session)
    #expect(restored.scope.configuration == .init(environment: "production"))
    #expect(restored.scope.defaults.integer(forKey: "count") == 3)
    #expect(try Data(contentsOf: restored.scope.directory.appending(path: "note")) == Data([1]))
  }

  @Test
  func opensAContainerOnlyAsATypeWhoseConfigurationDecodes() async throws {
    let id = try await makeRuntime().create(Session.self, configuration: .init(environment: "production")).scope.id
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()

    await #expect(throws: DecodingError.self) {
      try await relaunched.instance(Guest.self, for: id)
    }
    #expect(try relaunched.entries[0].configuration(as: Session.Configuration.self).environment == "production")

    _ = try await relaunched.instance(Session.self, for: id)
    await #expect(throws: ContainerRuntimeError.self) {
      try await relaunched.instance(Other.self, for: id)
    }
  }

  @Test
  func anEntryStartsRunsAndShutsDown() async throws {
    let id = try await makeRuntime().create(Session.self, configuration: .init(environment: "production")).scope.id
    let runtime = makeRuntime()
    try await runtime.bootstrap()
    Session.reset()
    Session.holdsStart = true

    let entry = try #require(runtime.entry(for: id))
    #expect(isIdle(entry.phase))

    let build = Task {
      try await runtime.instance(Session.self, for: id)
    }
    while Session.pendingStart == nil {
      await Task.yield()
    }
    #expect(isStarting(entry.phase))
    #expect(Session.events == ["init", "start"])

    Session.pendingStart?.resume()
    let session = try await build.value
    #expect(entry.instance(as: Session.self) === session)
    #expect(session.scope.isActive)
    #expect(Session.events == ["init", "start"])

    try await runtime.retire(id)

    #expect(Session.events == ["init", "start", "shutdown"])
    #expect(isRetiring(entry.phase))
    #expect(!session.scope.isActive)
    #expect(runtime.entries.isEmpty)
  }

  @Test
  func containersKeepSeparateStorage() async throws {
    let runtime = makeRuntime()
    let first = try await runtime.create(Session.self, configuration: .init(environment: "production"))
    let second = try await runtime.create(Session.self, configuration: .init(environment: "production"))
    first.scope.defaults.set(1, forKey: "count")

    #expect(first.scope.directory != second.scope.directory)
    #expect(first.scope.resourceName != second.scope.resourceName)
    #expect(second.scope.defaults.object(forKey: "count") == nil)
    #expect(runtime.entries.map(\.id) == [first.scope.id, second.scope.id])
  }

  @Test
  func aFailedStartShutsDownAndDiscardsTheNewContainer() async throws {
    let runtime = makeRuntime()

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.create(Session.self, configuration: .init(environment: "production", failsToBuild: true))
    }

    #expect(Session.shutdowns == 1)
    let leftover = try #require(Session.lastResourceName)
    #expect(runtime.entries.isEmpty)
    #expect(try PersistentContainerStore(rootDirectory: root).list().isEmpty)
    #expect(UserDefaults(suiteName: leftover)?.object(forKey: "built") == nil)
  }

  @Test
  func bootstrapDiscardsAnUnfinishedCreation() async throws {
    let session = try await makeRuntime().create(Session.self, configuration: .init(environment: "production"))
    let container = session.scope.directory.deletingLastPathComponent()
    try Data().write(to: container.appending(path: "preparing"))

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()

    #expect(relaunched.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
  }

  @Test
  func retirementDrainsWorkBeforeErasingStorage() async throws {
    let runtime = makeRuntime()
    let session = try await runtime.create(Session.self, configuration: .init(environment: "production"))
    let scope = session.scope
    let directory = scope.directory
    scope.defaults.set(1, forKey: "count")
    let probe = WorkProbe()

    scope.task {
      try? await Task.sleep(for: .seconds(60))
      await probe.finish(directoryExisted: FileManager.default.fileExists(atPath: directory.path))
    }
    try await runtime.retire(scope.id)

    #expect(await probe.directoryExistedAtFinish == true)
    #expect(session.didShutdown)
    #expect(!scope.isActive)
    #expect(scope.ifActive { true } == nil)
    #expect(scope.task {} == nil)
    #expect(runtime.entries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(UserDefaults(suiteName: scope.resourceName)?.object(forKey: "count") == nil)
  }

  @Test
  func concurrentRequestsShareOneBuild() async throws {
    let id = try await makeRuntime().create(Session.self, configuration: .init(environment: "production")).scope.id
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    Session.reset()

    async let first = relaunched.instance(Session.self, for: id)
    async let second = relaunched.instance(Session.self, for: id)
    let instances = try await [first, second]

    #expect(Session.builds == 1)
    #expect(instances[0] === instances[1])
  }

  @Test
  func retiringDuringABuildTakesItOver() async throws {
    let id = try await makeRuntime().create(Session.self, configuration: .init(environment: "production")).scope.id
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    Session.reset()

    let build = Task {
      try await relaunched.instance(Session.self, for: id)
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
    let old = try await runtime.create(Session.self, configuration: .init(environment: "staging"))
    old.scope.defaults.set(1, forKey: "count")

    let replacement = try await runtime.replace(Session.self, for: old.scope.id)

    #expect(replacement.scope.id != old.scope.id)
    #expect(replacement.scope.configuration == .init(environment: "staging"))
    #expect(replacement.scope.defaults.object(forKey: "count") == nil)
    #expect(old.didShutdown)
    #expect(runtime.entries.map(\.id) == [replacement.scope.id])
  }

  @Test
  func retiringAContainerErasesItsChildren() async throws {
    let runtime = makeRuntime()
    let session = try await runtime.create(Session.self, configuration: .init(environment: "production"))
    let slots = session.scope.children("slots")
    let kept = try slots.create()
    let removed = try slots.create()
    kept.defaults.set(1, forKey: "token")
    removed.defaults.set(2, forKey: "token")

    try await slots.remove(removed.id)

    #expect(try slots.list() == [kept.id])
    #expect(UserDefaults(suiteName: removed.resourceName)?.object(forKey: "token") == nil)
    #expect(kept.defaults.integer(forKey: "token") == 1)

    try await runtime.retire(session.scope.id)

    #expect(UserDefaults(suiteName: kept.resourceName)?.object(forKey: "token") == nil)
  }

  @Test
  func aFailedErasureIsRetriedAtTheNextBootstrap() async throws {
    let resource = RecordingResource(failuresLeft: 1)
    let runtime = makeRuntime(resources: [resource])
    let session = try await runtime.create(Session.self, configuration: .init(environment: "production"))
    let container = session.scope.directory.deletingLastPathComponent()

    await #expect(throws: ContainerRuntimeError.self) {
      try await runtime.retire(session.scope.id)
    }
    #expect(runtime.entries.isEmpty)
    #expect(FileManager.default.fileExists(atPath: container.path))

    let report = try await makeRuntime(resources: [resource]).bootstrap()

    #expect(report.removalFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: container.path))
    #expect(resource.erased == [session.scope.resourceName, session.scope.resourceName])
  }

  @Test
  func bootstrapKeepsResourcesOfStoredContainers() async throws {
    let resource = RecordingResource(failuresLeft: 0)
    let session = try await makeRuntime(resources: [resource]).create(Session.self, configuration: .init(environment: "production"))

    try await makeRuntime(resources: [resource]).bootstrap()

    #expect(resource.orphanSweeps == [.init(prefix: namespace + "+", keeping: [session.scope.id])])
  }

  private func isIdle(_ phase: ContainerRuntime.Entry.Phase) -> Bool {
    if case .idle = phase {
      return true
    }
    return false
  }

  private func isStarting(_ phase: ContainerRuntime.Entry.Phase) -> Bool {
    if case .starting = phase {
      return true
    }
    return false
  }

  private func isRetiring(_ phase: ContainerRuntime.Entry.Phase) -> Bool {
    if case .retiring = phase {
      return true
    }
    return false
  }

  private func makeRuntime(resources: [any ContainerResource] = [UserDefaultsResource()]) -> ContainerRuntime {
    .init(store: .init(rootDirectory: root), namespace: namespace, resources: resources)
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

  let scope: ContainerScope<Configuration>
  var didShutdown = false

  init(scope: ContainerScope<Configuration>) throws {
    Self.builds += 1
    Self.events.append("init")
    Self.lastResourceName = scope.resourceName
    scope.defaults.set(true, forKey: "built")
    self.scope = scope
  }

  func start() async throws {
    Self.events.append("start")
    if Self.holdsStart {
      await withCheckedContinuation { continuation in
        Self.pendingStart = continuation
      }
    }
    await Task.yield()

    if scope.configuration.failsToBuild {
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

  let scope: ContainerScope<Configuration>

  init(scope: ContainerScope<Configuration>) throws {
    self.scope = scope
  }

}

/// Shares `Session`'s configuration, so only the running instance's type tells them apart.
@MainActor
private final class Other: ContainerInstance {

  init(scope: ContainerScope<Session.Configuration>) throws {
  }

}

private actor WorkProbe {

  private(set) var directoryExistedAtFinish: Bool?

  func finish(directoryExisted: Bool) {
    directoryExistedAtFinish = directoryExisted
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
