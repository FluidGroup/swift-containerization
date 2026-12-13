import ConcurrencyTaskManager
import Foundation

/// What one container's instance runs on: its identity, configuration, storage, and work admission.
///
/// While the runtime tries to retire a container, `isActive` is false, `task(key:mode:_:)`
/// admits nothing, and `ifActive(_:)` rejects late results. If retirement fails, the same
/// context accepts work again. Cancelled tasks are not restarted.
@MainActor
public final class ContainerContext<Configuration: Sendable> {

  /// The container's identity.
  public let id: ContainerID
  /// The configuration the container was created with. It never changes; create a new container for another one.
  public let configuration: Configuration
  /// The app's files. The runtime creates it before building the instance and deletes it at the launch after retirement.
  public let directory: URL
  /// The name of the preferences domain, `<namespace>+<container ID>`. Use it to name other storage kept outside `directory`.
  public let resourceName: String
  /// The preferences domain named `resourceName`.
  public let defaults: UserDefaults

  public private(set) var isActive = true

  /// Runs the work admitted by `task(key:mode:_:)`. Retirement cancels and awaits all of it.
  /// It stays private because it would also accept work after the container closed.
  private let taskManager = TaskManager()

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
  /// before retirement finishes. Work cancelled before it started never runs.
  ///
  /// Returns `nil` without running `operation` while the context is inactive.
  ///
  /// - Parameters:
  ///   - key: Work with the same key runs one at a time. By default each call is independent.
  ///   - mode: What to do when the key already has work: replace it, wait for it, or drop the new one.
  @discardableResult
  public func task<Return>(
    key: TaskKey = .distinct(),
    mode: TaskManager.Mode = .dropCurrent,
    @_inheritActorContext _ operation: @Sendable @escaping @isolated(any) () async throws -> Return
  ) -> Task<Return, any Error>? {
    guard isActive else {
      return nil
    }
    return taskManager.task(key: key, mode: mode, operation)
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
    taskManager.cancelAll()
  }

  func reopen() {
    isActive = true
  }

  func waitForAll() async {
    await taskManager.waitForAll()
  }

}
