import Foundation

/// Isolated files and preferences for a test or preview, reusable across simulated launches.
///
/// Keep the storage alive for the lifetime of the test or preview. Release its runtime before
/// reopening or tearing down. Supply test doubles for services that use other resources, such
/// as credentials, networking and analytics.
@MainActor
public final class TemporaryContainerStorage {

  /// An operation that cannot run in the fixture's current state.
  public enum Error: Swift.Error, Equatable {
    /// A runtime still owns the storage.
    case inUse
    /// Teardown has already removed this storage.
    case removed
  }

  private let root: ContainerRootDirectory
  private weak var runtime: AnyObject?
  private var domains: Set<String> = []
  private var closeContexts: (@MainActor () -> Void)?
  private var isRemoved = false

  /// Creates a private temporary directory and a matching unique namespace.
  public init() throws {
    let url = FileManager.default.temporaryDirectory.appending(
      path: "swift-containerization.\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    try FileManager.default.createDirectory(
      at: url,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
    root = .init(url: url)
  }

  /// Opens a new launch. Call `bootstrap()` on the returned runtime to restore retained entries.
  ///
  /// Reopening closes the previous launch's contexts. It preserves files and preferences
  /// without retiring containers or calling `shutdown()`. Finish the app's own tasks first.
  /// Supply `beforeRemoving` to exercise app cleanup during this runtime's bootstrap attempts.
  public func makeRuntime<Instance: ContainerInstance>(
    beforeRemoving: (@Sendable (ContainerID, String) async throws -> Void)? = nil,
    makeInstance: @escaping @MainActor (ContainerContext<Instance.Configuration>) throws -> Instance
  ) async throws -> ContainerRuntime<Instance> {
    try finishLaunch()

    var contexts: [ContainerContext<Instance.Configuration>] = []
    let runtime = ContainerRuntime<Instance>(
      rootDirectory: root,
      namespace: root.url.lastPathComponent,
      beforeRemoving: beforeRemoving
    ) { [self] context in
      // A throwing factory can already have written preferences.
      domains.insert(context.resourceName)
      // A long-lived preview only needs to keep contexts that are still open.
      contexts.removeAll { $0.phase == .closed }
      contexts.append(context)
      return try makeInstance(context)
    }
    self.runtime = runtime

    // Tasks can outlive the runtime. Closing lets them see that the launch has ended.
    closeContexts = {
      for context in contexts where context.phase != .closed {
        context.beginClosing()
        context.finishClosing()
      }
    }
    return runtime
  }

  /// Closes the last launch and removes only this fixture's files and preferences.
  ///
  /// Finish the app's own tasks first, so none of them writes after the files are gone.
  /// Repeated calls after successful teardown do nothing.
  public func tearDown() async throws {
    guard !isRemoved else { return }
    try finishLaunch()

    do {
      try FileManager.default.removeItem(at: root.url)
    } catch CocoaError.fileNoSuchFile {
      // The system may have purged the temporary directory.
    }
    for name in domains {
      UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }
    domains.removeAll()
    isRemoved = true
  }

  private func finishLaunch() throws {
    guard !isRemoved else { throw Error.removed }
    guard runtime == nil else { throw Error.inUse }

    closeContexts?()
    closeContexts = nil
  }

}
