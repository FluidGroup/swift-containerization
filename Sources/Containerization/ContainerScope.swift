import Foundation

/// What the runtime hands to one container's instance: its identity, configuration, storage, and work admission.
///
/// The scope stays fixed for the container's whole life. Once the runtime starts retiring the
/// container, `isActive` turns false, `task(priority:operation:)` admits nothing, and
/// `ifActive(_:)` rejects late results.
@MainActor
public final class ContainerScope<Configuration: Sendable> {

  /// The container's identity.
  public let id: ContainerID
  /// The configuration the container was created with. It never changes; create a new container for another one.
  public let configuration: Configuration
  /// The app's files. The runtime creates it before building the instance and deletes it on retirement.
  public let directory: URL
  /// The name of the preferences domain, `<namespace>+<container ID>`. Use it to name other storage kept outside `directory`.
  public let resourceName: String
  /// The preferences domain named `resourceName`.
  public let defaults: UserDefaults

  public private(set) var isActive = true

  /// The container's directory itself, which holds `directory` (`Data`), child scopes (`Children`) and the runtime's files.
  private let containerDirectory: URL
  /// Passed on to child scopes, so removing a child erases its preferences domain and Keychain items too.
  private let resources: [any ContainerResource]
  /// Work admitted by `task(priority:operation:)` that has not finished. Retirement cancels and awaits all of it.
  /// Each task removes its own entry when it finishes.
  private var tasks: [UUID: Task<Void, Never>] = [:]

  init(
    id: ContainerID,
    configuration: Configuration,
    containerDirectory: URL,
    resourceName: String,
    resources: [any ContainerResource]
  ) {
    self.id = id
    self.configuration = configuration
    self.containerDirectory = containerDirectory
    self.directory = containerDirectory.appending(path: "Data", directoryHint: .isDirectory)
    self.resourceName = resourceName
    self.resources = resources

    guard let defaults = UserDefaults(suiteName: resourceName) else {
      preconditionFailure("A container must have a valid preferences domain.")
    }
    self.defaults = defaults
  }

  /// Starts work owned by this container. Retirement cancels it and waits for it to finish
  /// before deleting any storage.
  ///
  /// Returns `nil` without running `operation` once the container is retiring.
  @discardableResult
  public func task(
    priority: TaskPriority? = nil,
    operation: @escaping @Sendable () async -> Void
  ) -> Task<Void, Never>? {
    guard isActive else {
      return nil
    }

    let key = UUID()
    let task = Task(priority: priority) { [weak self] in
      await operation()
      self?.tasks[key] = nil
    }
    tasks[key] = task
    return task
  }

  /// Runs `body` only while the container is active. Use it where a result commits to shared state.
  public func ifActive<Result>(_ body: () throws -> Result) rethrows -> Result? {
    guard isActive else {
      return nil
    }
    return try body()
  }

  /// Nested scopes of one kind, such as a credential slot inside a session.
  ///
  /// `group` follows the rules of `ContainerID`.
  public func children(_ group: String) -> ContainerChildren {
    guard let validGroup = try? ContainerID(group) else {
      preconditionFailure("A child group name must be a valid container ID: \(group)")
    }
    return .init(
      store: .init(rootDirectory: ContainerScopeLayout.childrenRoot(in: containerDirectory, group: validGroup)),
      resourcePrefix: "\(resourceName)+\(validGroup)+",
      resources: resources
    )
  }

  func close() {
    isActive = false
  }

  func drain() async {
    let pending = Array(tasks.values)
    for task in pending {
      task.cancel()
    }
    for task in pending {
      await task.value
    }
  }

}

/// What the runtime needs from a scope without knowing its configuration type.
@MainActor
protocol ContainerScopeLifecycle: AnyObject {
  func close()
  func drain() async
}

extension ContainerScope: ContainerScopeLifecycle {}

enum ContainerScopeLayout {

  static func childrenRoot(in containerDirectory: URL, group: ContainerID) -> URL {
    containerDirectory
      .appending(path: "Children", directoryHint: .isDirectory)
      .appending(path: group.rawValue, directoryHint: .isDirectory)
  }

}

/// Creates, opens, and removes the child scopes of one group inside a container.
///
/// A child has its own directory and resource name. Removing the parent container removes all of its children.
public struct ContainerChildren: Sendable {

  public struct Child: Sendable {

    /// The child's identity within its group.
    public let id: ContainerID
    /// The child's private directory. Removing the child deletes it.
    public let directory: URL
    /// The name for the child's storage outside `directory`: `<namespace>+<container ID>+<group>+<child ID>`.
    public let resourceName: String

    /// The preferences domain named `resourceName`.
    public var defaults: UserDefaults {
      guard let defaults = UserDefaults(suiteName: resourceName) else {
        preconditionFailure("A child scope must have a valid preferences domain.")
      }
      return defaults
    }

  }

  /// The directories of this group's children, under `<container>/Children/<group>`.
  private let store: PersistentContainerStore
  /// `<namespace>+<container ID>+<group>+`. A child's resource name is this prefix plus its ID.
  private let resourcePrefix: String
  /// Storage outside the directories to erase when a child is removed.
  private let resources: [any ContainerResource]

  init(store: PersistentContainerStore, resourcePrefix: String, resources: [any ContainerResource]) {
    self.store = store
    self.resourcePrefix = resourcePrefix
    self.resources = resources
  }

  public func create() throws -> Child {
    child(for: try store.create())
  }

  public func load(_ id: ContainerID) throws -> Child {
    child(for: try store.load(id))
  }

  public func list() throws -> [ContainerID] {
    try store.list()
  }

  /// Marks the child, erases its resources, then deletes its directory. A failure leaves it marked,
  /// and the runtime retries it at the next bootstrap.
  public func remove(_ id: ContainerID) async throws {
    try store.markAsRemoval(id)
    try await removeMarked(id)
  }

  func removeMarkedChildren() async throws -> [ContainerID: any Swift.Error] {
    try await store.removeMarkedContainers(beforeRemoving: eraseResources)
  }

  private func removeMarked(_ id: ContainerID) async throws {
    try await store.removeMarkedContainer(id, beforeRemoving: eraseResources)
  }

  private var eraseResources: @Sendable (ContainerID) throws -> Void {
    { [resourcePrefix, resources] id in
      for resource in resources {
        try resource.erase(name: resourcePrefix + id.rawValue)
      }
    }
  }

  private func child(for context: ContainerContext) -> Child {
    .init(id: context.id, directory: context.directory, resourceName: resourcePrefix + context.id.rawValue)
  }

}
