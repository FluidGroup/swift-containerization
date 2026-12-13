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

  associatedtype Configuration: Codable & Sendable

  /// Begins the instance's work, such as restoring a signed-in account. The instance becomes
  /// `running` only after it returns.
  ///
  /// A failed start triggers best-effort shutdown. The caller receives the original start error.
  /// A new container is discarded. A restored one stays available for another build.
  func start() async throws

  /// Saves the instance's work after the runtime closes admission, cancels context tasks,
  /// and waits for them to finish. Throw to stop retirement, for example if saving fails.
  ///
  /// Keep the instance usable until retirement succeeds. Writing the removal marker can still
  /// fail after this method returns, and a retry calls this method again.
  func shutdown() async throws

}

extension ContainerInstance {

  public func start() async throws {
  }

  public func shutdown() async throws {
  }

}

public enum ContainerRuntimeError: Swift.Error {
  case notFound(ContainerID)
  case retiring(ContainerID)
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

  public struct BootstrapReport {
    /// Retired containers whose storage could not be erased; they stay marked for the next launch.
    public let removalFailures: [ContainerID: any Swift.Error]
    /// Containers kept on disk whose configuration could not be read. They are not restored.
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
  /// Keeps this runtime's preferences domains separate from those of other runtimes.
  @ObservationIgnored private let namespace: String
  /// Builds the instance of a container from its context. It runs once per build.
  @ObservationIgnored private let makeInstance: @MainActor (ContainerContext<Configuration>) throws -> Instance
  /// Containers this runtime has created or restored, including retired ones. Bootstrap never erases them,
  /// because the app may still hold objects that use their storage.
  @ObservationIgnored private var usedIDs: Set<ContainerID> = []

  /// Creates a runtime whose containers are built by `makeInstance`.
  ///
  /// At the next launch after retirement, `bootstrap()` clears the container's UserDefaults
  /// suite and removes its directory. The app manages any other storage it creates.
  ///
  /// - `rootDirectory` holds one private directory per container. It is created when the first container is,
  ///   and each runtime needs its own.
  /// - `namespace` prefixes every resource name. It must not contain `+`.
  /// - `makeInstance` builds the object graph, such as services and stores, without waiting.
  ///   Work that awaits belongs in `ContainerInstance.start()`.
  public init(
    rootDirectory: ContainerRootDirectory,
    namespace: String,
    makeInstance: @escaping @MainActor (ContainerContext<Configuration>) throws -> Instance
  ) {
    precondition(!namespace.isEmpty && !namespace.contains("+"), "A namespace must be non-empty and must not contain '+'.")

    self.store = .init(rootDirectory: rootDirectory.url)
    self.namespace = namespace
    self.makeInstance = makeInstance
  }

  public func entry(for id: ContainerID) -> Entry? {
    entries.first { $0.id == id }
  }

  /// Cleans up after earlier launches and loads the retained containers. Call it once at launch.
  ///
  /// Clears the defaults and directories of retired containers and unfinished creations.
  /// Containers used in this launch wait for the next one. Instances are built on demand.
  @discardableResult
  public func bootstrap() async throws -> BootstrapReport {
    for id in try store.list()
    where !usedIDs.contains(id) && FileManager.default.fileExists(atPath: preparingMarker(for: id).path) {
      try store.markAsRemoval(id)
    }

    let removalFailures = try await store.removeMarkedContainers(except: usedIDs) { id in
      let name = self.resourceName(for: id)
      UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }

    var unreadable: [ContainerID: any Swift.Error] = [:]
    var loaded: [Entry] = []
    for id in try store.list() where !usedIDs.contains(id) {
      do {
        let data = try Data(contentsOf: metadataURL(for: id))
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        loaded.append(
          .init(id: id, configuration: metadata.configuration, createdAt: metadata.createdAt)
        )
      } catch {
        unreadable[id] = error
      }
    }

    usedIDs.formUnion(loaded.map(\.id))
    entries += loaded.sorted { $0.createdAt < $1.createdAt }

    return .init(removalFailures: removalFailures, unreadable: unreadable)
  }

  /// Creates a container, builds its instance, and returns its running entry.
  /// If building fails, the container is marked for removal.
  public func create(_ configuration: Configuration) async throws -> Entry {
    let location = try store.create()
    usedIDs.insert(location.id)
    let createdAt = Date()

    do {
      try FileManager.default.createDirectory(
        at: dataDirectory(for: location.id),
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      try Data().write(to: preparingMarker(for: location.id))
      try JSONEncoder()
        .encode(Metadata(createdAt: createdAt, configuration: configuration))
        .write(to: metadataURL(for: location.id), options: .atomic)
    } catch {
      try? store.markAsRemoval(location.id)
      throw error
    }

    let entry = Entry(id: location.id, configuration: configuration, createdAt: createdAt)
    entries.append(entry)

    _ = try await start(entry, creating: true)
    return entry
  }

  /// Returns the container's instance, building it on first use. Concurrent callers share one build,
  /// and a failed build is retried by the next call.
  public func instance(for id: ContainerID) async throws -> Instance {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }
    return try await start(entry, creating: false)
  }

  /**
   Ends a container for good. Its storage is erased by `bootstrap()` at the next launch.

   1. Closes admission, cancels context tasks, and waits for them to finish.
   2. Calls `shutdown()` on the instance, if one is running.
   3. Marks the container for removal and removes it from `entries`.

   If shutdown or marking fails, the same running instance accepts work again. Concurrent
   callers share the result. Cancelling the initiating task cancels the shared attempt.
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

  /// Retires the container and creates a fresh one with the same configuration, as for logout.
  ///
  /// A failed retirement leaves the original entry in place and creates no replacement.
  public func replace(_ id: ContainerID) async throws -> Entry {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }

    try await retire(id)
    return try await create(entry.configuration)
  }

  private func start(_ entry: Entry, creating: Bool) async throws -> Instance {
    switch entry.phase {
    case .running(let instance):
      return instance
    case .retiring:
      throw ContainerRuntimeError.retiring(entry.id)
    case .idle, .starting, .failed:
      break
    }

    let task: Task<Instance, any Swift.Error>
    if case .starting(let build) = entry.work {
      task = build
    } else {
      let context = ContainerContext(
        id: entry.id,
        configuration: entry.configuration,
        directory: dataDirectory(for: entry.id),
        resourceName: resourceName(for: entry.id)
      )
      entry.context = context
      entry.phase = .starting
      task = Task {
        var instance: Instance?
        do {
          let built = try makeInstance(context)
          instance = built
          try await built.start()

          if creating {
            // Bootstrap discards directories with a preparing marker. Clear it here so
            // a concurrent retirement that fails leaves the new container restorable.
            try FileManager.default.removeItem(at: preparingMarker(for: entry.id))
          }
          return built
        } catch {
          // The failed build owns cleanup. A retirement already in progress closed
          // admission, and a later one will wait for this build to finish.
          entry.context = nil
          if case .starting = entry.phase {
            context.beginClosing()
          }

          await context.waitForAll()
          try? await instance?.shutdown()
          context.finishClosing()

          if creating {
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

  /// A build taken over by retirement finishes here. On failure, restore its actual result
  /// so the entry never goes back to `starting` without a build in flight.
  private func performRetirement(
    of entry: Entry,
    previous: Entry.Phase,
    build: Task<Instance, any Swift.Error>?
  ) async throws {
    defer {
      entry.work = nil
    }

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
      if case .running(let instance) = resumePhase {
        try await instance.shutdown()
        try Task.checkCancellation()
      }
      try store.markAsRemoval(entry.id)
    } catch {
      entry.context?.cancelClosing()
      entry.phase = resumePhase
      throw error
    }

    entry.context?.finishClosing()
    entries.removeAll { $0 === entry }
  }

  private nonisolated func resourceName(for id: ContainerID) -> String {
    "\(namespace)+\(id.rawValue)"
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

  private func preparingMarker(for id: ContainerID) -> URL {
    containerDirectory(for: id).appending(path: "preparing", directoryHint: .notDirectory)
  }

}
