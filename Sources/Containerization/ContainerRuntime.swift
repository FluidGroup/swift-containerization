import Foundation
import Observation

/// The app's object for one container: the dependencies built from its configuration and storage.
///
/// The runtime builds it for a new container, or again after a relaunch for a retained one.
/// One instance exists per container in the process, shared by every scene that shows it.
///
/// The runtime calls `start()` once. It may retry `shutdown()` if retirement fails.
@MainActor
public protocol ContainerInstance: AnyObject, Sendable {

  /// Equal configurations must be interchangeable for the same replacement request.
  /// Include any account or storage identity in the equality comparison.
  associatedtype Configuration: Codable & Sendable & Equatable

  /// Begins the instance's work, such as restoring a signed-in account. The instance becomes
  /// `running` only after it returns.
  ///
  /// On failure the runtime cancels and drains context tasks without calling `shutdown()`.
  /// Clean up any other partial setup before throwing. A new container is discarded.
  /// A restored one stays available for another build.
  func start() async throws

  /// Cleans up a started instance after its tasks finish and the runtime marks it for removal.
  /// Perform any saves that must be able to stop retirement before calling `retire` or `replace`.
  ///
  /// Throwing leaves the container unavailable. Retrying retirement calls this method again on
  /// the same instance, so cleanup must be safe to repeat. After a relaunch only the cleanup
  /// supplied to the runtime for bootstrap runs.
  func shutdown() async throws

}

extension ContainerInstance {

  public func start() async throws {
  }

  public func shutdown() async throws {
  }

}

public enum ContainerRuntimeError: Swift.Error {
  case inUse(ContainerID)
  case notFound(ContainerID)
  case retiring(ContainerID)
  case shutdownFailed(ContainerID)
}

/**
 Owns the containers of one app process: creating, restoring, sharing, and retiring them.

 A container is the unit that runs one copy of the app's body with its own configuration and
 storage, such as one login session. Several can run at once, for different environments, accounts,
 or scenes.

 The factory passed to the initializer builds every instance: for a new container, for one restored
 after a relaunch, and for a replacement. Capture what all containers share in it.

 ```swift
 let runtime = ContainerRuntime(
   rootDirectory: .applicationSupport("Sessions"),
   namespace: "com.example.app"
 ) { context in
   SessionUIContext(services: SessionServices(containerContext: context))
 }
 try await runtime.bootstrap()
 let entry = try await runtime.create(.init(environment: .production))
 // Logout: retire the whole container and start a fresh one with the same configuration.
 let next = try await runtime.replace(entry.id)
 ```
 */
@MainActor
@Observable
public final class ContainerRuntime<Instance: ContainerInstance> {

  public typealias Configuration = Instance.Configuration

  /// One retained container and the state of its instance.
  @MainActor
  @Observable
  public final class Entry: Identifiable {

    public enum Phase {
      case idle
      case starting
      case running(Instance)
      case failed(any Swift.Error)
      case retiring
      /// Retirement is committed. Retry with `retire` or `replace`.
      case shutdownFailed(any Swift.Error)
    }

    /// The container's identity, shared with its directory and its `ContainerContext`.
    public let id: ContainerID
    /// The configuration the container was created with. It is readable before the instance is built.
    public let configuration: Configuration
    /// When the container was created. `entries` is sorted by it.
    public let createdAt: Date
    /// Where the instance is in its life. Observe it to show a container's state.
    public fileprivate(set) var phase: Phase = .idle

    /// The context handed to the instance being built or running, kept so retirement can close and drain it.
    /// `nil` before the first build and after a failed one.
    @ObservationIgnored fileprivate var context: ContainerContext<Configuration>?
    /// The build or the retirement in flight, or `nil` when neither runs. Never both, because retirement takes over a build.
    @ObservationIgnored fileprivate var work: Work?
    /// Kept private after marking so only retirement can use the instance again.
    @ObservationIgnored fileprivate var pendingShutdown: Instance?

    fileprivate init(
      id: ContainerID,
      configuration: Configuration,
      createdAt: Date
    ) {
      self.id = id
      self.configuration = configuration
      self.createdAt = createdAt
    }

    /// The instance while it is running.
    public var instance: Instance? {
      guard case .running(let instance) = phase else {
        return nil
      }
      return instance
    }

  }

  /// What an entry is doing in the background.
  fileprivate enum Work {
    /// Concurrent `instance(for:)` calls await this one task instead of building twice.
    case starting(Task<Instance, any Swift.Error>)
    /// Concurrent `retire(_:)` calls join this task. It also keeps the entry alive until retirement finishes.
    case retiring(Task<Void, any Swift.Error>)
  }

  /// Per-container failures from a single cleanup and restoration attempt.
  public struct BootstrapReport: Sendable {
    /// Errors from app cleanup or storage removal. Failed removals stay marked for the next bootstrap.
    public let removalFailures: [ContainerID: any Swift.Error]
    /// Containers kept on disk whose configuration could not be read. They are not restored.
    public let unreadable: [ContainerID: any Swift.Error]
  }

  /// Per-container failures encountered while refreshing the list.
  public struct RefreshReport: Sendable {
    public let unreadable: [ContainerID: any Swift.Error]
  }

  private struct Metadata: Codable {
    /// When the container was created.
    let createdAt: Date
    /// The configuration the container was created with.
    let configuration: Configuration
  }

  /// Retained containers in creation order.
  public private(set) var entries: [Entry] = []

  /// The directories of the containers. The runtime creates, marks and removes containers through it.
  @ObservationIgnored private let store: PersistentContainerStore
  /// The app's cleanup for every bootstrap, including retries.
  @ObservationIgnored private let beforeRemoving: (@Sendable (ContainerID, String) async throws -> Void)?
  /// Non-nil while the initiating caller runs bootstrap, even when no other caller is waiting.
  @ObservationIgnored private var bootstrapWaiters: [CheckedContinuation<BootstrapReport, any Swift.Error>]?
  /// Keeps this runtime's preferences domains separate from those of other runtimes.
  @ObservationIgnored private let namespace: String
  /// Builds the instance of a container from its context. It runs once per build.
  @ObservationIgnored private let makeInstance: @MainActor (ContainerContext<Configuration>) throws -> Instance
  /// Containers this runtime has created or restored, including retired ones. Bootstrap never erases them,
  /// because the app may still hold objects that use their storage.
  @ObservationIgnored private var usedIDs: Set<ContainerID> = []
  /// The original entry disappears before its successor starts, so it cannot own the waiters.
  @ObservationIgnored private var replacements: [ContainerID: Replacement] = [:]

  /// Creates a runtime whose containers are built by `makeInstance`.
  ///
  /// To clean up app-owned storage on every launch, use
  /// `init(rootDirectory:namespace:beforeRemoving:makeInstance:)`.
  public convenience init(
    rootDirectory: ContainerRootDirectory,
    namespace: String,
    makeInstance: @escaping @MainActor (ContainerContext<Configuration>) throws -> Instance
  ) {
    self.init(rootDirectory: rootDirectory, namespace: namespace, beforeRemoving: nil, makeInstance: makeInstance)
  }

  /// Creates a runtime with a shared cleanup operation for `bootstrap()`.
  ///
  /// At the next launch after retirement, `bootstrap()` clears the container's UserDefaults
  /// suite and removes its directory after app cleanup succeeds.
  ///
  /// - `rootDirectory` holds one private directory per container. It is created when the first container is,
  ///   and runtimes sharing a root must use the same namespace.
  /// - `namespace` prefixes every resource name. It must not contain `+`.
  /// - `beforeRemoving` receives the ID and resource name, even when metadata is unreadable.
  ///   Make cleanup safe to repeat after partial deletion. Never await this runtime's bootstrap
  ///   from inside cleanup, since bootstrap is waiting for cleanup to return.
  /// - `makeInstance` builds the object graph, such as services and stores, without waiting.
  ///   Work that awaits belongs in `ContainerInstance.start()`.
  public init(
    rootDirectory: ContainerRootDirectory,
    namespace: String,
    beforeRemoving: (@Sendable (ContainerID, String) async throws -> Void)?,
    makeInstance: @escaping @MainActor (ContainerContext<Configuration>) throws -> Instance
  ) {
    precondition(!namespace.isEmpty && !namespace.contains("+"), "A namespace must be non-empty and must not contain '+'.")

    self.store = .init(rootDirectory: rootDirectory.url)
    self.beforeRemoving = beforeRemoving
    self.namespace = namespace
    self.makeInstance = makeInstance
  }

  public func entry(for id: ContainerID) -> Entry? {
    entries.first { $0.id == id }
  }

  /// Returns the preferences domain used by this runtime for the given ID.
  ///
  /// Use this for idle entries or during bootstrap cleanup. Computing the name
  /// neither starts an instance nor requires that the container still exists.
  public nonisolated func resourceName(for id: ContainerID) -> String {
    "\(namespace)+\(id.rawValue)"
  }

  /// Cleans up after earlier launches and loads the retained containers.
  ///
  /// Clears the defaults and directories of retired containers and unfinished creations.
  /// Containers used in this launch wait for the next one. Instances are built on demand.
  /// Concurrent calls on this runtime wait for one attempt and share its report or thrown error.
  /// A later call retries marked removals and reconciles the retained entries.
  ///
  /// Every attempt uses the initializer's `beforeRemoving` handler. If it throws, the
  /// container stays marked with its files and defaults intact. Bootstrap records the
  /// error in `BootstrapReport.removalFailures` and continues with the other IDs.
  ///
  /// Cleanup runs in the initiating task. If cleanup responds to cancellation by throwing,
  /// that ID appears in `removalFailures`. Cancelling another caller leaves it waiting for
  /// the shared result without cancelling cleanup.
  @discardableResult
  public func bootstrap() async throws -> BootstrapReport {
    if bootstrapWaiters != nil {
      return try await withCheckedThrowingContinuation { bootstrapWaiters?.append($0) }
    }

    bootstrapWaiters = []
    let result: Result<BootstrapReport, any Swift.Error>
    do {
      result = .success(try await loadEntries())
    } catch {
      result = .failure(error)
    }
    bootstrapWaiters?.forEach { $0.resume(with: result) }
    bootstrapWaiters = nil
    return try result.get()
  }

  @ObservationIgnored private var leases: [ContainerID: FileHandle] = [:]

  private func loadEntries() async throws -> BootstrapReport {
    for id in try store.list()
    where !usedIDs.contains(id) && FileManager.default.fileExists(atPath: preparingMarker(for: id).path) {
      do {
        let lease = try store.access(id, exclusive: true, current: nil)
        defer { try? lease.close() }
        if FileManager.default.fileExists(atPath: preparingMarker(for: id).path) {
          try store.markAsRemoval(id)
        }
      } catch ContainerRuntimeError.inUse, POSIXError.ENOENT,
        PersistentContainerStore.Error.markedAsRemoval, PersistentContainerStore.Error.notFound {
        continue
      }
    }

    let removalFailures = try await store.removeMarkedContainers(except: usedIDs) { [beforeRemoving] id in
      let name = self.resourceName(for: id)
      try await beforeRemoving?(id, name)
      UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }

    let report = reconcile(try store.list(), removeEmptyDirectories: true)
    return .init(removalFailures: removalFailures, unreadable: report.unreadable)
  }

  /// Reconciles entries with persistent storage without starting instances or running cleanup.
  /// Existing entries retain their identity. Containers in use by this runtime stay attached
  /// even during retirement or a failed shutdown. The list is a snapshot, not a reservation.
  @discardableResult
  public func refresh() async throws -> RefreshReport {
    reconcile(try store.list(), removeEmptyDirectories: false)
  }

  private func reconcile(_ ids: [ContainerID], removeEmptyDirectories: Bool) -> RefreshReport {
    let existing = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    var loaded = entries.filter { leases[$0.id] != nil }
    var unreadable: [ContainerID: any Swift.Error] = [:]

    for id in ids where leases[id] == nil {
      do {
        let lease = try store.access(id, exclusive: false, current: nil)
        defer { try? lease.close() }
        guard !FileManager.default.fileExists(atPath: preparingMarker(for: id).path) else { continue }
        if let entry = existing[id] {
          loaded.append(entry)
          continue
        }
        let data = try Data(contentsOf: metadataURL(for: id))
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        loaded.append(.init(id: id, configuration: metadata.configuration, createdAt: metadata.createdAt))
      } catch ContainerRuntimeError.inUse {
        // A peer may still abort retirement before writing its marker.
        if let entry = existing[id] { loaded.append(entry) }
      } catch POSIXError.ENOENT, PersistentContainerStore.Error.markedAsRemoval,
        PersistentContainerStore.Error.notFound {
        continue
      } catch {
        // Only bootstrap may reclaim empty directories left behind by a crash.
        if removeEmptyDirectories, (error as? CocoaError)?.code == .fileReadNoSuchFile,
          UUID(uuidString: id.rawValue)?.uuidString == id.rawValue,
          let lease = try? store.access(id, exclusive: true, current: nil),
          withExtendedLifetime(lease, { rmdir(containerDirectory(for: id).path) == 0 }) {
          continue
        }
        if let entry = existing[id] { loaded.append(entry) }
        unreadable[id] = error
      }
    }

    usedIDs.formUnion(loaded.map(\.id))
    loaded.sort { $0.createdAt < $1.createdAt }
    if !entries.elementsEqual(loaded, by: { $0 === $1 }) {
      entries = loaded
    }
    return .init(unreadable: unreadable)
  }

  /// Creates a container, builds its instance, and returns its running entry.
  /// If building fails, the container is marked for removal.
  public func create(_ configuration: Configuration) async throws -> Entry {
    try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
    let location = try store.coordinated {
      let location = try store.create()
      let lease = try store.acquire(location.id, exclusive: false, current: nil)
      try Data().write(to: preparingMarker(for: location.id))
      leases[location.id] = lease
      return location
    }
    usedIDs.insert(location.id)
    let createdAt = Date()

    do {
      try FileManager.default.createDirectory(
        at: dataDirectory(for: location.id),
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      try JSONEncoder()
        .encode(Metadata(createdAt: createdAt, configuration: configuration))
        .write(to: metadataURL(for: location.id), options: .atomic)
    } catch {
      try? store.markAsRemoval(location.id)
      leases[location.id] = nil
      throw error
    }

    let entry = Entry(id: location.id, configuration: configuration, createdAt: createdAt)
    entries.append(entry)

    _ = try await start(entry, origin: .created)
    return entry
  }

  /// Returns the container's instance, building it on first use. Concurrent callers share one build,
  /// and a failed build is retried by the next call. An instance whose shutdown failed
  /// stays unavailable and throws `ContainerRuntimeError.shutdownFailed`.
  public func instance(for id: ContainerID) async throws -> Instance {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }
    return try await start(entry, origin: .restored)
  }

  /**
   Ends a container for good. Its storage is erased by `bootstrap()` at the next launch.

   1. Closes admission, cancels context tasks, and waits for them to finish.
   2. Marks the container for removal. Until this succeeds, a failure reopens the context.
   3. Calls `shutdown()` on the running instance and removes the entry on success.

   If shutdown throws, the entry stays in `.shutdownFailed` and rejects work. Call this
   method again to retry shutdown on the same instance. The next launch skips restoration.

   Concurrent callers share one attempt. Cancelling the initiating task cancels that attempt.
   Once marked, cancellation cannot undo retirement.
   Call this from outside the context's own tasks, since it waits for those tasks to finish.
   Retiring an unknown container does nothing.
   */
  public func retire(_ id: ContainerID) async throws {
    guard let entry = entry(for: id) else {
      return
    }

    let build: Task<Instance, any Swift.Error>?
    switch entry.work {
    case .retiring(let task):
      return try await task.value
    case .starting(let task):
      build = task
    case nil:
      build = nil
    }

    try Task.checkCancellation()
    if entry.pendingShutdown == nil {
      leases[id] = try store.access(id, exclusive: true, current: leases[id])
    }
    let previous = entry.phase
    entry.phase = .retiring
    entry.context?.beginClosing()

    let task = Task {
      try await performRetirement(of: entry, previous: previous, build: build)
    }
    entry.work = .retiring(task)

    try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Another replacement of this container is starting a successor with a different configuration.
  public struct ReplacementConflict: Swift.Error {
    /// The ID of the original container.
    public let id: ContainerID
  }

  /// One attempt, from closing the original through starting its successor.
  @MainActor
  private final class Replacement {
    /// Resolves `replace(_:)` after the original entry has left the runtime.
    let originalConfiguration: Configuration
    /// The configuration shared by all callers joining this attempt.
    let configuration: Configuration
    var waiters: [CheckedContinuation<Entry, any Swift.Error>] = []

    init(originalConfiguration: Configuration, configuration: Configuration) {
      self.originalConfiguration = originalConfiguration
      self.configuration = configuration
    }
  }

  /// Retires the container and creates a fresh one with the same configuration, as for logout.
  ///
  /// Concurrent calls for the same ID and configuration share one successor or error through startup.
  /// Cancelling the initiating caller follows the cancellation rules of `retire(_:)`.
  /// Cancelling a waiter does not interrupt the attempt. It still receives the result.
  /// A failed retirement leaves the original entry in place and creates no replacement.
  /// Throws `ReplacementConflict` if a replacement using a different configuration is in progress.
  public func replace(_ id: ContainerID) async throws -> Entry {
    try await replace(id, newConfiguration: nil)
  }

  /// Retires the original container and creates a fresh one with the supplied configuration.
  ///
  /// Use this when a successor needs its own app-defined identity. If retirement fails,
  /// no successor is created. A failure during creation leaves the original retired.
  /// Joins an in-progress replacement of this ID if the requested configurations compare equal.
  /// Otherwise the later call throws `ReplacementConflict`.
  public func replace(_ id: ContainerID, configuration: Configuration) async throws -> Entry {
    try await replace(id, newConfiguration: configuration)
  }

  private func replace(_ id: ContainerID, newConfiguration: Configuration?) async throws -> Entry {
    if let pending = replacements[id] {
      let requested = newConfiguration ?? pending.originalConfiguration
      guard pending.configuration == requested else {
        throw ReplacementConflict(id: id)
      }
      return try await withCheckedThrowingContinuation { pending.waiters.append($0) }
    }
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }

    let pending = Replacement(
      originalConfiguration: entry.configuration,
      configuration: newConfiguration ?? entry.configuration
    )
    replacements[id] = pending
    let result: Result<Entry, any Swift.Error>
    do {
      try await retire(id)
      result = .success(try await create(pending.configuration))
    } catch {
      result = .failure(error)
    }
    replacements[id] = nil
    for waiter in pending.waiters {
      waiter.resume(with: result)
    }
    return try result.get()
  }

  private func start(_ entry: Entry, origin: ContainerContext<Configuration>.Origin) async throws -> Instance {
    switch entry.phase {
    case .running(let instance):
      return instance
    case .retiring:
      throw ContainerRuntimeError.retiring(entry.id)
    case .shutdownFailed:
      throw ContainerRuntimeError.shutdownFailed(entry.id)
    case .idle, .starting, .failed:
      break
    }

    let task: Task<Instance, any Swift.Error>
    if case .starting(let build) = entry.work {
      task = build
    } else {
      if origin == .restored {
        leases[entry.id] = try store.access(entry.id, exclusive: false, current: nil)
      }
      let context = ContainerContext(
        id: entry.id,
        origin: origin,
        configuration: entry.configuration,
        directory: dataDirectory(for: entry.id),
        resourceName: resourceName(for: entry.id)
      )
      entry.context = context
      entry.phase = .starting
      task = Task {
        do {
          let instance = try makeInstance(context)
          try await instance.start()

          if origin == .created {
            // Bootstrap discards directories with a preparing marker. Clear it here so
            // a cancelled retirement before marking leaves the new container restorable.
            try removePreparingMarker(for: entry.id)
          }
          return instance
        } catch {
          // The failed build owns cleanup. A retirement already in progress closed
          // admission, and a later one will wait for this build to finish.
          entry.context = nil
          if case .starting = entry.phase {
            context.beginClosing()
          }

          await context.waitForAll()
          context.finishClosing()

          if origin == .created {
            entries.removeAll { $0 === entry }
            try? store.markAsRemoval(entry.id)
          }
          throw error
        }
      }
      entry.work = .starting(task)
    }

    let instance: Instance
    do {
      instance = try await task.value
    } catch {
      if isCurrentBuild(task, of: entry) {
        entry.work = nil
        leases[entry.id] = nil
        entry.phase = .failed(error)
      }
      throw error
    }

    if isCurrentBuild(task, of: entry) {
      entry.work = nil
      entry.phase = .running(instance)
    }

    guard case .running = entry.phase else {
      throw ContainerRuntimeError.retiring(entry.id)
    }
    return instance
  }

  /// A build is current while retirement has not taken it over.
  private func isCurrentBuild(_ task: Task<Instance, any Swift.Error>, of entry: Entry) -> Bool {
    guard case .starting(let current) = entry.work else {
      return false
    }
    return current == task
  }

  private func performRetirement(
    of entry: Entry,
    previous: Entry.Phase,
    build: Task<Instance, any Swift.Error>?
  ) async throws {
    defer {
      entry.work = nil
    }

    if entry.pendingShutdown == nil {
      try await commitRetirement(of: entry, previous: previous, build: build)
    }

    if let instance = entry.pendingShutdown {
      do {
        try await instance.shutdown()
      } catch {
        entry.context?.failShutdown()
        entry.phase = .shutdownFailed(error)
        throw error
      }
      entry.pendingShutdown = nil
    }

    leases[entry.id] = nil
    entry.context?.finishClosing()
    entries.removeAll { $0 === entry }
  }

  /// Only this step can reopen the context. If retirement took over a build, restore
  /// its actual result so the entry never goes back to starting without a build.
  private func commitRetirement(
    of entry: Entry,
    previous: Entry.Phase,
    build: Task<Instance, any Swift.Error>?
  ) async throws {
    var resumePhase = previous
    if let build {
      switch await build.result {
      case .success(let instance):
        resumePhase = .running(instance)
      case .failure(let error):
        resumePhase = .failed(error)
      }
    }

    await entry.context?.waitForAll()

    do {
      try Task.checkCancellation()
      try store.markAsRemoval(entry.id)
    } catch {
      if case .running = resumePhase {
        leases[entry.id] = try store.coordinated {
          try store.acquire(entry.id, exclusive: false, current: leases[entry.id])
        }
      } else {
        leases[entry.id] = nil
      }
      entry.context?.cancelClosing()
      entry.phase = resumePhase
      throw error
    }

    if case .running(let instance) = resumePhase {
      entry.pendingShutdown = instance
    }
  }

  private func containerDirectory(for id: ContainerID) -> URL {
    store.containerDirectory(for: id)
  }

  private func dataDirectory(for id: ContainerID) -> URL {
    containerDirectory(for: id).appending(path: "Data", directoryHint: .isDirectory)
  }

  private func metadataURL(for id: ContainerID) -> URL {
    containerDirectory(for: id).appending(path: "container.json", directoryHint: .notDirectory)
  }

  /// Bootstrap discards unfinished creations. Never publish one with the marker still in place.
  func removePreparingMarker(
    for id: ContainerID,
    remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
  ) throws {
    let marker = preparingMarker(for: id)
    let maxAttempts = 3
    for attempt in 1...maxAttempts {
      do {
        try remove(marker)
        return
      } catch {
        // A missing parent directory can also produce a "no such file" error.
        if (error as? CocoaError)?.code == .fileNoSuchFile || (error as? POSIXError)?.code == .ENOENT {
          if FileManager.default.fileExists(atPath: metadataURL(for: id).path) {
            return
          }
        }
        if attempt == maxAttempts {
          let failure = error as NSError
          NSLog("Failed to remove preparing marker after %d attempts (%@ %ld)", maxAttempts, failure.domain, failure.code)
          throw error
        }
      }
    }
  }

  private func preparingMarker(for id: ContainerID) -> URL {
    containerDirectory(for: id).appending(path: "preparing", directoryHint: .notDirectory)
  }

}
