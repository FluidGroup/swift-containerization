import Foundation
import Observation

/// The app's object for one container: the dependencies built from its configuration and storage.
///
/// The runtime builds it for a new container, or again after a relaunch for a retained one.
/// One instance exists per container in the process, shared by every scene that shows it.
///
/// Its life has three steps, each called once: `init(scope:)`, `start()`, then `shutdown()`.
@MainActor
public protocol ContainerInstance: AnyObject, Sendable {

  associatedtype Configuration: Codable & Sendable

  /// Builds the object graph from the scope, such as services and stores. Keep it free of waiting;
  /// work that awaits belongs in `start()`.
  init(scope: ContainerScope<Configuration>) throws

  /// Begins the instance's work, such as restoring a signed-in account. The instance becomes
  /// `running` only after it returns.
  ///
  /// Throwing fails the start: the runtime calls `shutdown()`, then drains the scope. A new
  /// container is discarded; a restored one stays, and the next `instance(_:for:)` builds again.
  func start() async throws

  /// Saves and stops the app's own work before the runtime erases the container, or after `start()` failed.
  ///
  /// The scope already admits no new tasks; the runtime cancels and awaits its tasks afterwards.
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
  /// The container's instance is already running as another type.
  case instanceTypeMismatch(ContainerID)
  /// The container is retired and isolated, but its storage could not be erased yet.
  /// It stays marked, and the next `bootstrap()` retries it.
  case removalDeferred(ContainerID, any Swift.Error)
}

/**
 Owns the containers of one app process: creating, restoring, sharing, and retiring them.

 A container is the unit that runs one copy of the app's body with its own configuration and
 storage, such as one login session. Several can run at once, for different environments, accounts,
 or scenes. A container opens as any `ContainerInstance` type whose configuration decodes from the
 stored one; one runtime normally holds one type.

 ```swift
 let runtime = ContainerRuntime(
   store: .init(rootDirectory: .applicationSupportDirectory.appending(path: "Sessions")),
   namespace: "com.example.app"
 )
 try await runtime.bootstrap()
 let session = try await runtime.create(Session.self, configuration: .init(environment: .production))
 // Logout: retire the whole container and start a fresh one with the same configuration.
 let next = try await runtime.replace(Session.self, for: session.scope.id)
 ```
 */
@MainActor
@Observable
public final class ContainerRuntime {

  /// One retained container and the state of its instance.
  @MainActor
  @Observable
  public final class Entry: Identifiable {

    public enum Phase {
      case idle
      case starting
      case running(any ContainerInstance)
      case failed(any Swift.Error)
      case retiring
    }

    /// The container's identity, shared with its directory and its `ContainerScope`.
    public let id: ContainerID
    /// When the container was created. `entries` is sorted by it.
    public let createdAt: Date
    /// Where the instance is in its life. Observe it to show a container's state.
    public fileprivate(set) var phase: Phase = .idle

    /// The configuration as written in `container.json`. It stays encoded because the runtime
    /// learns the configuration's type only when someone asks for the instance or calls `configuration(as:)`.
    @ObservationIgnored fileprivate let encodedConfiguration: Data
    /// The scope handed to the instance being built or running, kept so retirement can close and drain it.
    /// `nil` before the first build and after a failed one.
    @ObservationIgnored fileprivate var scope: (any ContainerScopeLifecycle)?
    /// The build or the retirement in flight, or `nil` when neither runs. Never both, because retirement takes over a build.
    @ObservationIgnored fileprivate var work: Work?

    fileprivate init(
      id: ContainerID,
      encodedConfiguration: Data,
      createdAt: Date
    ) {
      self.id = id
      self.encodedConfiguration = encodedConfiguration
      self.createdAt = createdAt
    }

    /// The running instance, if it is of type `type`.
    public func instance<Instance: ContainerInstance>(as type: Instance.Type) -> Instance? {
      guard case .running(let instance) = phase else {
        return nil
      }
      return instance as? Instance
    }

    /// Decodes the stored configuration. It throws when the container was created with another configuration type.
    public func configuration<Configuration: Decodable>(as type: Configuration.Type) throws -> Configuration {
      try JSONDecoder().decode(Configuration.self, from: encodedConfiguration)
    }

  }

  /// What an entry is doing in the background.
  fileprivate enum Work {
    /// Concurrent `instance(_:for:)` calls await this one task instead of building twice.
    case starting(Task<any ContainerInstance, any Swift.Error>)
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
    /// The instance type the container was created for, as `String(reflecting:)` names it.
    /// The configuration, JSON-encoded by its own type.
    let configuration: Data
  }

  /// Retained containers in creation order.
  public private(set) var entries: [Entry] = []

  /// The directories of the containers. The runtime creates, marks and removes containers through it.
  @ObservationIgnored private let store: PersistentContainerStore
  /// The prefix of every resource name, so this runtime's preferences domains and Keychain items never collide with others.
  @ObservationIgnored private let namespace: String
  /// Storage outside the directories that retirement and bootstrap erase: preferences domains and Keychain items.
  /// Tests substitute a recording resource.
  @ObservationIgnored private let resources: [any ContainerResource]

  /// On retirement the runtime erases the container's directory, its preferences domain
  /// (`scope.defaults`), and its generic-password Keychain items, the ones whose service is
  /// `scope.resourceName`. At bootstrap it also erases such domains and items left without a container.
  ///
  /// - `namespace` prefixes every resource name. It must not contain `+`.
  /// - `keychainAccessGroup` limits Keychain erasure to one access group; `nil` uses the app's default.
  public convenience init(store: PersistentContainerStore, namespace: String, keychainAccessGroup: String? = nil) {
    self.init(
      store: store,
      namespace: namespace,
      resources: [UserDefaultsResource(), KeychainResource(accessGroup: keychainAccessGroup)]
    )
  }

  init(
    store: PersistentContainerStore,
    namespace: String,
    resources: [any ContainerResource]
  ) {
    precondition(!namespace.isEmpty && !namespace.contains("+"), "A namespace must be non-empty and must not contain '+'.")

    self.store = store
    self.namespace = namespace
    self.resources = resources
  }

  public func entry(for id: ContainerID) -> Entry? {
    entries.first { $0.id == id }
  }

  /// Recovers storage left by an earlier process and loads the retained containers. Call it once at launch.
  ///
  /// It discards containers whose creation never finished, erases retired ones and their
  /// resources, erases orphaned resources, and retries removal of retired child scopes.
  /// Instances are built later, on demand.
  @discardableResult
  public func bootstrap() async throws -> BootstrapReport {
    for id in try store.list() where FileManager.default.fileExists(atPath: preparingMarker(for: id).path) {
      try store.markAsRemoval(id)
    }

    var removalFailures = try await store.removeMarkedContainers(beforeRemoving: eraser())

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
        for children in childGroups(of: id) {
          for (childID, error) in try await children.removeMarkedChildren() {
            removalFailures[childID] = error
          }
        }
        let data = try Data(contentsOf: metadataURL(for: id))
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        loaded.append(
          .init(id: id, encodedConfiguration: metadata.configuration, createdAt: metadata.createdAt)
        )
      } catch {
        unreadable[id] = error
      }
    }

    let known = Set(entries.map(\.id))
    entries += loaded.filter { !known.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }

    return .init(removalFailures: removalFailures, unreadable: unreadable, orphanFailures: orphanFailures)
  }

  /// Creates a container and builds its instance. If building fails, the container is discarded.
  public func create<Instance: ContainerInstance>(
    _ type: Instance.Type,
    configuration: Instance.Configuration
  ) async throws -> Instance {
    let encodedConfiguration = try JSONEncoder().encode(configuration)
    let context = try store.create()
    let createdAt = Date()

    do {
      try FileManager.default.createDirectory(
        at: dataDirectory(for: context.id),
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      try Data().write(to: preparingMarker(for: context.id))
      try JSONEncoder()
        .encode(Metadata(createdAt: createdAt, configuration: encodedConfiguration))
        .write(to: metadataURL(for: context.id), options: .atomic)
    } catch {
      try? await discard(context.id)
      throw error
    }

    let entry = Entry(id: context.id, encodedConfiguration: encodedConfiguration, createdAt: createdAt)
    entries.append(entry)

    let instance: Instance
    do {
      instance = try await start(entry, as: type)
    } catch {
      entries.removeAll { $0 === entry }
      try? await discard(context.id)
      throw error
    }

    do {
      try FileManager.default.removeItem(at: preparingMarker(for: context.id))
    } catch {
      try? await retire(context.id)
      throw error
    }

    return instance
  }

  /// Returns the container's instance, building it on first use. Concurrent callers share one build,
  /// and a failed build is retried by the next call.
  public func instance<Instance: ContainerInstance>(
    _ type: Instance.Type,
    for id: ContainerID
  ) async throws -> Instance {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }
    return try await start(entry, as: type)
  }

  /**
   Ends a container for good and erases its storage.

   1. Marks it for removal, so it is never restored, even after a crash.
   2. Closes admission, calls `shutdown()`, then cancels and awaits the scope's tasks.
   3. Removes it from `entries`, erases its resources, and deletes its directory.

   Concurrent calls join one retirement. Retiring an unknown container does nothing.
   Throws `ContainerRuntimeError.removalDeferred` when only the last step failed.
   */
  public func retire(_ id: ContainerID) async throws {
    guard let entry = entry(for: id) else {
      return
    }

    let build: Task<any ContainerInstance, any Swift.Error>?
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
    let scope = entry.scope
    entry.phase = .retiring
    scope?.close()

    let task = Task {
      try await performRetirement(of: entry, previous: previous, build: build, scope: scope)
    }
    entry.work = .retiring(task)
    try await task.value
  }

  /// Retires the container and creates a fresh one with the same configuration, as for logout.
  ///
  /// The replacement starts only after the old container's work has drained. A deferred
  /// erasure of the old storage does not stop it.
  public func replace<Instance: ContainerInstance>(
    _ type: Instance.Type,
    for id: ContainerID
  ) async throws -> Instance {
    guard let entry = entry(for: id) else {
      throw ContainerRuntimeError.notFound(id)
    }
    let configuration = try entry.configuration(as: Instance.Configuration.self)

    do {
      try await retire(id)
    } catch ContainerRuntimeError.removalDeferred {
    }

    return try await create(type, configuration: configuration)
  }

  private func start<Instance: ContainerInstance>(_ entry: Entry, as type: Instance.Type) async throws -> Instance {
    switch entry.phase {
    case .running(let instance):
      return try cast(instance, of: entry, to: type)
    case .retiring:
      throw ContainerRuntimeError.retiring(entry.id)
    case .idle, .starting, .failed:
      break
    }

    let task: Task<any ContainerInstance, any Swift.Error>
    if case .starting(let build) = entry.work {
      task = build
    } else {
      let scope = ContainerScope(
        id: entry.id,
        configuration: try entry.configuration(as: Instance.Configuration.self),
        containerDirectory: containerDirectory(for: entry.id),
        resourceName: resourceName(for: entry.id),
        resources: resources
      )
      entry.scope = scope
      entry.phase = .starting
      task = Task {
        let instance = try Instance(scope: scope)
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

    let instance: any ContainerInstance
    do {
      instance = try await task.value
    } catch {
      if isCurrentBuild(task, of: entry) {
        entry.work = nil
        entry.phase = .failed(error)
        let scope = entry.scope
        entry.scope = nil
        scope?.close()
        await scope?.drain()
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
    return try cast(instance, of: entry, to: type)
  }

  private func cast<Instance: ContainerInstance>(
    _ instance: any ContainerInstance,
    of entry: Entry,
    to type: Instance.Type
  ) throws -> Instance {
    guard let instance = instance as? Instance else {
      throw ContainerRuntimeError.instanceTypeMismatch(entry.id)
    }
    return instance
  }

  /// A build is current while retirement has not taken it over.
  private func isCurrentBuild(_ task: Task<any ContainerInstance, any Swift.Error>, of entry: Entry) -> Bool {
    guard case .starting(let current) = entry.work else {
      return false
    }
    return current == task
  }

  /// Finishes a retirement that `retire(_:)` began: admission is closed and the phase is `retiring`.
  private func performRetirement(
    of entry: Entry,
    previous: Entry.Phase,
    build: Task<any ContainerInstance, any Swift.Error>?,
    scope: (any ContainerScopeLifecycle)?
  ) async throws {
    let instance: (any ContainerInstance)? =
      switch previous {
      case .running(let instance):
        instance
      case .starting:
        try? await build?.value
      case .idle, .failed, .retiring:
        nil
      }

    await instance?.shutdown()
    await scope?.drain()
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

  /// Erases the resources of a container and of every child scope in it.
  private func eraser() -> @Sendable (ContainerID) throws -> Void {
    { [store, namespace, resources] id in
      let container = store.containerDirectory(for: id)
      let children = container.appending(path: "Children", directoryHint: .isDirectory)
      let owner = "\(namespace)+\(id.rawValue)"

      for group in Self.validNames(in: children) {
        let groupDirectory = children.appending(path: group.rawValue, directoryHint: .isDirectory)
        for child in Self.validNames(in: groupDirectory) {
          for resource in resources {
            try resource.erase(name: "\(owner)+\(group)+\(child)")
          }
        }
      }

      for resource in resources {
        try resource.erase(name: owner)
      }
    }
  }

  private nonisolated static func validNames(in directory: URL) -> [ContainerID] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.compactMap { try? ContainerID($0) }
  }

  private func childGroups(of id: ContainerID) -> [ContainerChildren] {
    let children = containerDirectory(for: id).appending(path: "Children", directoryHint: .isDirectory)
    return Self.validNames(in: children).map { group in
      .init(
        store: .init(rootDirectory: ContainerScopeLayout.childrenRoot(in: containerDirectory(for: id), group: group)),
        resourcePrefix: "\(resourceName(for: id))+\(group)+",
        resources: resources
      )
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
