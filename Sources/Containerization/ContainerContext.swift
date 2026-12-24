import Foundation
import Observation
import TaskBoard

/// What one container's instance runs on: its identity, configuration, storage, and work admission.
///
/// Each build gets its own context. Observe `phase` to distinguish a shutdown attempt
/// from a context that has permanently stopped accepting work.
@MainActor
@Observable
public final class ContainerContext<Configuration: Sendable> {

  /// Describes why the runtime is building this instance.
  public enum Origin: Equatable, Sendable {
    /// A new container, including the successor created by replacement.
    case created
    /// A retained container loaded by bootstrap, including retries after a failed start.
    case restored
  }

  public enum Phase: Equatable, Sendable {
    /// Accepts work, including during startup.
    case active
    /// Rejects new work while existing tasks drain and the instance shuts down.
    case closing
    /// Retirement is committed. Only shutdown can be retried.
    case shutdownFailed
    /// Permanently rejects work after retirement or a failed build.
    case closed
  }

  /// The container's identity.
  public let id: ContainerID
  /// Use this to distinguish first-time setup from reopening existing app-owned storage.
  public let origin: Origin
  /// The configuration the container was created with. It never changes; create a new container for another one.
  public let configuration: Configuration
  /// The app's files. The runtime creates it before building the instance and deletes it at the launch after retirement.
  public let directory: URL
  /// The name of the preferences domain, `<namespace>+<container ID>`. Use it to name other storage kept outside `directory`.
  public let resourceName: String
  /// The preferences domain named `resourceName`.
  public let defaults: UserDefaults

  public private(set) var phase: Phase = .active

  /// Runs the work admitted by `task(key:mode:_:)`. Retirement cancels and awaits all of it.
  /// It stays private because it would also accept work after the container closed.
  private let taskBoard = TaskBoard()

  init(
    id: ContainerID,
    origin: Origin,
    configuration: Configuration,
    directory: URL,
    resourceName: String
  ) {
    self.id = id
    self.origin = origin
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
  ///   - key: Groups related work. By default each call is independent.
  ///   - mode: How to handle work for this key. Defaults to replacing existing work with `.cancelExisting`.
  @discardableResult
  public func task<Return: Sendable>(
    key: String = UUID().uuidString,
    mode: TaskBoard.Mode = .cancelExisting,
    @_inheritActorContext _ operation: @Sendable @escaping @isolated(any) () async throws -> Return
  ) -> Task<Return, any Error>? {
    guard phase == .active else {
      return nil
    }
    return taskBoard.task(key: key, mode: mode, priority: .userInitiated, operation)
  }

  /// Runs `body` only while the container is active. Use it where a result commits to shared state.
  public func ifActive<Result>(_ body: () throws -> Result) rethrows -> Result? {
    guard phase == .active else {
      return nil
    }
    return try body()
  }

  func beginClosing() {
    switch phase {
    case .active:
      phase = .closing
      taskBoard.cancelAll()
    case .shutdownFailed:
      phase = .closing
    case .closing, .closed:
      assertionFailure("Closing requires an active context or a failed shutdown.")
    }
  }

  func cancelClosing() {
    assert(phase == .closing)

    phase = .active
  }

  func failShutdown() {
    assert(phase == .closing)

    phase = .shutdownFailed
  }

  func finishClosing() {
    assert(phase == .closing)

    phase = .closed
  }

  func waitForAll() async {
    await taskBoard.waitForAll()
  }

}
