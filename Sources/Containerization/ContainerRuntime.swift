import Foundation
import Observation

/// The app's object for one container: the dependencies built from its configuration and storage.
///
/// The runtime builds it for a new container, or again after a relaunch for a retained one.
/// One instance exists per container in the process, shared by every scene that shows it.
///
/// Its life has three steps, each once: the runtime's factory builds it, then `start()` and `shutdown()` are called.
@MainActor
public protocol ContainerInstance: AnyObject, Sendable {

  associatedtype Configuration: Codable & Sendable

  /// Begins the instance's work, such as restoring a signed-in account. The instance becomes
  /// `running` only after it returns.
  ///
  /// Throwing fails the start: the runtime calls `shutdown()`, then drains the context. A new
  /// container is discarded; a restored one stays, and the next `instance(for:)` builds again.
  func start() async throws

  /// Saves and stops the app's own work before the runtime erases the container, or after `start()` failed.
  ///
  /// The context already admits no new tasks; the runtime cancels and awaits its tasks afterwards.
  func shutdown() async

}

extension ContainerInstance {

  public func start() async throws {
  }

  public func shutdown() async {
  }

}

public enum ContainerRuntimeError: Swift.Error {
  case notFound(ContainerID)
  case retiring(ContainerID)
  /// The container is retired and isolated, but its storage could not be erased yet.
  /// It stays marked, and the next `bootstrap()` retries it.
  case removalDeferred(ContainerID, any Swift.Error)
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
    /// Retired containers whose storage could not be erased; they stay marked for the next bootstrap.
    public let removalFailures: [ContainerID: any Swift.Error]
    /// Containers kept on disk whose configuration could not be read. They are not restored.
    public let unreadable: [ContainerID: any Swift.Error]
    /// Errors from erasing preferences domains and Keychain items left without a container.
    public let orphanFailures: [any Swift.Error]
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
  /// The prefix of every resource name, so this runtime's preferences domains and Keychain items never collide with others.
  @ObservationIgnored private let namespace: String
  /// Builds the instance of a container from its context. It runs once per build.
  @ObservationIgnored private let makeInstance: @MainActor (ContainerContext<Configuration>) throws -> Instance
  /// Storage outside the directories that retirement and bootstrap erase: preferences domains and Keychain items.
  /// Tests substitute a recording resource.
  @ObservationIgnored private let resources: [any ContainerResource]

  /// Creates a runtime whose containers are built by `makeInstance`.
  ///
  /// On retirement the runtime erases the container's directory, its preferences domain
  /// (`ContainerContext.defaults`), and its generic-password Keychain items, the ones whose service is
  /// `ContainerContext.resourceName`. At bootstrap it also erases such domains and items left without a container.
  ///
  /// - `rootDirectory` holds one private directory per container. It is created when the first container is,
  ///   and each runtime needs its own.
  /// - `namespace` prefixes every resource name. It must not contain `+`.
  /// - `keychainAccessGroup` limits Keychain erasure to one access group; `nil` uses the app's default.
  /// - `makeInstance` builds the object graph, such as services and stores, without waiting.
  ///   Work that awaits belongs in `ContainerInstance.start()`.
  public convenience init(
    rootDirectory: ContainerRootDirectory,
    namespace: String,
    keychainAccessGroup: String? = nil,
    makeInstance: @escaping @MainActor (ContainerContext<Configuration>) throws -> Instance
  ) {
    self.init(
      rootDirectory: rootDirectory,
      namespace: namespace,
      resources: [UserDefaultsResource(), KeychainResource(accessGroup: keychainAccessGroup)],
      makeInstance: makeInstance
    )
  }

  init(
    rootDirectory: ContainerRootDirectory,
    namespace: String,
    resources: [any ContainerResource],
    makeInstance: @escaping @MainActor (ContainerContext<Configuration>) throws -> Instance
  ) {
    precondition(!namespace.isEmpty && !namespace.contains("+"), "A namespace must be non-empty and must not contain '+'.")

    self.store = .init(rootDirectory: rootDirectory.url)
    self.namespace = namespace
    self.resources = resources
    self.makeInstance = makeInstance
  }

  public func entry(for id: ContainerID) -> Entry? {
    entries.first { $0.id == id }
  }

  /// Recovers storage left by an earlier process and loads the retained containers. Call it once at launch.
  ///
  /// It discards containers whose creation never finished, erases retired ones and their
  /// resources, and erases orphaned resources. Instances are built later, on demand.
  @discardableResult
  public func bootstrap() async throws -> BootstrapReport {
    for id in try store.list() where FileManager.default.fileExists(atPath: preparingMarker(for: id).path) {
      try store.markAsRemoval(id)
    }

    let removalFailures = try await store.removeMarkedContainers(beforeRemoving: eraser())

    let live = try store.list()
    let keeping = Set(live).union(removalFailures.keys)
    var orphanFailures: [any Swift.Error] = []
    for resource in resources {
      do {
        try resource.eraseOrphans(prefix: namespace + "+", keeping: keeping)
      } catch {
        orphanFailures.append(error)
      }
    }

    var unreadable: [ContainerID: any Swift.Error] = [:]
    var loaded: [Entry] = []
    for id in live {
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

    let known = Set(entries.map(\.id))
    entries += loaded.filter { !known.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }

    return .init(removalFailures: removalFailures, unreadable: unreadable, orphanFailures: orphanFailures)
  }

  /// Creates a container, builds its instance, and returns its running entry.
  /// If building fails, the container is discarded.
  public func create(_ configuration: Configuration) async throws -> Entry {
    let location = try store.create()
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
      try? await discard(location.id)
      throw error
    }

    let entry = Entry(id: location.id, configuration: configuration, createdAt: createdAt)
    entries.append(entry)

    do {
      _ = try await start(entry)
    } catch {
      entries.removeAll { $0 === entry }
      try? await discard(location.id)
      throw error
    }

    do {
      try FileManager.default.removeItem(at: preparingMarker(for: location.id))
    } catch {
      try? await retire(location.id)
      throw error
    }

    return entry
  }

  /// Returns the container's instance, building it on first use. Concurrent callers share one build,
  /// and a failed build is retried by the next call.
  public func instance(for id: ContainerID) async throws -> Instance {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }
    return try await start(entry)
  }

  /**
   Ends a container for good and erases its storage.

   1. Marks it for removal, so it is never restored, even after a crash.
   2. Closes admission, calls `shutdown()`, then cancels and awaits the context's tasks.
   3. Removes it from `entries`, erases its resources, and deletes its directory.

   Concurrent calls join one retirement. Retiring an unknown container does nothing.
   Throws `ContainerRuntimeError.removalDeferred` when only the last step failed.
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

    try store.markAsRemoval(entry.id)

    let previous = entry.phase
    let context = entry.context
    entry.phase = .retiring
    context?.close()

    let task = Task {
      try await performRetirement(of: entry, previous: previous, build: build, context: context)
    }
    entry.work = .retiring(task)
    try await task.value
  }

  /// Retires the container and creates a fresh one with the same configuration, as for logout.
  ///
  /// The replacement starts only after the old container's work has drained. A deferred
  /// erasure of the old storage does not stop it.
  public func replace(_ id: ContainerID) async throws -> Entry {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }

    do {
      try await retire(id)
    } catch ContainerRuntimeError.removalDeferred {
    }

    return try await create(entry.configuration)
  }

  private func start(_ entry: Entry) async throws -> Instance {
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
        let instance = try makeInstance(context)
        do {
          try await instance.start()
        } catch {
          await instance.shutdown()
          throw error
        }
        return instance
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
        let context = entry.context
        entry.context = nil
        context?.close()
        await context?.drain()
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

  /// Finishes a retirement that `retire(_:)` began: admission is closed and the phase is `retiring`.
  private func performRetirement(
    of entry: Entry,
    previous: Entry.Phase,
    build: Task<Instance, any Swift.Error>?,
    context: ContainerContext<Configuration>?
  ) async throws {
    let instance: Instance? =
      switch previous {
      case .running(let instance):
        instance
      case .starting:
        try? await build?.value
      case .idle, .failed, .retiring:
        nil
      }

    await instance?.shutdown()
    await context?.drain()
    entries.removeAll { $0 === entry }

    do {
      try await store.removeMarkedContainer(entry.id, beforeRemoving: eraser())
    } catch {
      throw ContainerRuntimeError.removalDeferred(entry.id, error)
    }
  }

  private func discard(_ id: ContainerID) async throws {
    try store.markAsRemoval(id)
    try await store.removeMarkedContainer(id, beforeRemoving: eraser())
  }

  /// Erases what a container stored outside its directory.
  private func eraser() -> @Sendable (ContainerID) throws -> Void {
    { [namespace, resources] id in
      for resource in resources {
        try resource.erase(name: "\(namespace)+\(id.rawValue)")
      }
    }
  }

  private func resourceName(for id: ContainerID) -> String {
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
