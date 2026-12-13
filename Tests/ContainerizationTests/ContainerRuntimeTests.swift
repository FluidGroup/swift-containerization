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
  func failedStartPreservesTheOriginalErrorWhenCleanupThrows() async throws {
    let runtime = makeRuntime()
    var failedContext: ContainerContext<Session.Configuration>?
    Session.onShutdown = { session in
      failedContext = session.context
      #expect(session.context.phase == .closing)
      throw Session.SaveFailure()
    }

    await #expect(throws: Session.BuildFailure.self) {
      try await runtime.create(.init(environment: "production", failsToBuild: true))
    }

    #expect(Session.shutdowns == 1)
    #expect(failedContext?.phase == .closed)
    #expect(runtime.entries.isEmpty)
    #expect(try PersistentContainerStore(rootDirectory: root).list().isEmpty)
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
    #expect(failed.task {} == nil)
    #expect(failed.ifActive { true } == nil)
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
    #expect(context.phase == .closed)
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
  func failedShutdownPreservesTheInstanceAndAllowsReplacementToRetry() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "staging"), in: runtime)
    let context = session.context
    let probe = WorkProbe()
    context.defaults.set(7, forKey: "count")
    context.task {
      await probe.start()
      try? await Task.sleep(for: .seconds(60))
      await probe.finish()
    }
    await probe.waitUntilStarted()
    Session.onShutdown = { closing in
      #expect(await probe.isFinished)
      #expect(closing.context.phase == .closing)
      #expect(closing.context.ifActive { true } == nil)
      #expect(closing.context.task {} == nil)
      throw Session.SaveFailure()
    }

    await #expect(throws: Session.SaveFailure.self) {
      try await runtime.replace(context.id)
    }

    #expect(runtime.entries.map(\.id) == [context.id])
    #expect(runtime.entry(for: context.id)?.instance === session)
    #expect(try await runtime.instance(for: context.id) === session)
    #expect(context.phase == .active)
    #expect(context.ifActive { true } == true)
    let work = try #require(context.task { 42 })
    #expect(try await work.value == 42)
    #expect(Session.builds == 1)

    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.map(\.id) == [context.id])
    #expect(context.defaults.integer(forKey: "count") == 7)
    #expect(FileManager.default.fileExists(atPath: context.directory.path))

    Session.onShutdown = nil
    let replacement = try await runtime.replace(context.id)
    #expect(replacement.id != context.id)
    #expect(runtime.entries.map(\.id) == [replacement.id])
    #expect(context.phase == .closed)
    #expect(Session.shutdowns == 2)
  }

  @Test
  func cancellingTheInitiatorAbortsTheSharedRetirement() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let id = session.context.id
    var pending: CheckedContinuation<Void, Never>?
    Session.onShutdown = { _ in
      await withCheckedContinuation { pending = $0 }
      #expect(Task.isCancelled)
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
    await #expect(throws: CancellationError.self) {
      try await runtime.retire(id)
    }
    await #expect(throws: CancellationError.self) {
      try await first.value
    }

    #expect(Session.shutdowns == 1)
    #expect(runtime.entry(for: id)?.instance === session)
    #expect(session.context.phase == .active)
    #expect(try PersistentContainerStore(rootDirectory: root).list() == [id])
  }

  @Test
  func failedMarkerWriteReopensTheSameContext() async throws {
    let runtime = makeRuntime()
    let session = try await create(.init(environment: "production"), in: runtime)
    let context = session.context
    let marker = context.directory.deletingLastPathComponent().appending(path: ".removal-marker")
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)

    await #expect(throws: CocoaError.self) {
      try await runtime.retire(context.id)
    }

    #expect(context.phase == .active)
    #expect(runtime.entry(for: context.id)?.instance === session)
    try FileManager.default.removeItem(at: marker)
    try await runtime.retire(context.id)
    #expect(runtime.entries.isEmpty)
    #expect(Session.shutdowns == 2)
  }

  @Test
  func bootstrapNeverErasesContainersUsedInTheSameLaunch() async throws {
    let restored = try await create(.init(environment: "production"), in: makeRuntime()).context
    let runtime = makeRuntime()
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
  func dropIfBusyKeepsTheFirstTaskForTheKey() async throws {
    let runtime = makeRuntime()
    let context = try await create(.init(environment: "production"), in: runtime).context

    // Both submissions happen before the main actor can run the first operation.
    let first = context.task(key: "refresh") { @MainActor in 1 }
    let duplicate = context.task(key: "refresh", mode: .dropIfBusy) {
      Issue.record("The duplicate refresh should never run.")
    }

    #expect(try await first?.value == 1)
    await #expect(throws: CancellationError.self) {
      try await duplicate?.value
    }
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

  @Test(arguments: [true, false])
  func failedStartAndRetirementCloseTheContextOnce(retireFirst: Bool) async throws {
    let runtime = makeRuntime()
    Session.holdsStart = retireFirst
    var pendingShutdown: CheckedContinuation<Void, Never>?
    var failedContext: ContainerContext<Session.Configuration>?
    Session.onShutdown = { session in
      failedContext = session.context
      #expect(session.context.phase == .closing)
      if !retireFirst {
        await withCheckedContinuation { pendingShutdown = $0 }
      }
    }

    let creation = Task {
      try await runtime.create(.init(environment: "production", failsToBuild: true))
    }
    while Session.pendingStart == nil && pendingShutdown == nil {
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
    pendingShutdown?.resume()

    await #expect(throws: Session.BuildFailure.self) {
      try await creation.value
    }
    try await retirement.value
    #expect(Session.shutdowns == 1)
    #expect(failedContext?.phase == .closed)
    #expect(runtime.entries.isEmpty)
  }

  @Test
  func failedRetirementDuringCreationKeepsTheCompletedBuildRestorable() async throws {
    let runtime = makeRuntime()
    Session.holdsStart = true
    var pending: CheckedContinuation<Void, Never>?
    Session.onShutdown = { _ in
      await withCheckedContinuation { pending = $0 }
      throw Session.SaveFailure()
    }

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
    Session.pendingStart?.resume()
    while pending == nil {
      await Task.yield()
    }

    await #expect(throws: ContainerRuntimeError.self) {
      try await creation.value
    }
    pending?.resume()
    await #expect(throws: Session.SaveFailure.self) {
      try await retirement.value
    }

    let session = try #require(entry.instance)
    #expect(try await runtime.instance(for: entry.id) === session)
    #expect(session.context.phase == .active)
    #expect(Session.builds == 1)
    let relaunched = makeRuntime()
    try await relaunched.bootstrap()
    #expect(relaunched.entries.map(\.id) == [entry.id])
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
    .init(rootDirectory: .init(url: root), namespace: namespace) { context in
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
  struct SaveFailure: Error {}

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
