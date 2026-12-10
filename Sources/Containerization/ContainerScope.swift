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

  /// Work admitted by `task(priority:operation:)` that has not finished. Retirement cancels and awaits all of it.
  /// Each task removes its own entry when it finishes.
  private var tasks: [UUID: Task<Void, Never>] = [:]

  init(
    id: ContainerID,
    configuration: Configuration,
    directory: URL,
    resourceName: String
  ) {
    self.id = id
    self.configuration = configuration
    self.directory = directory
    self.resourceName = resourceName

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
