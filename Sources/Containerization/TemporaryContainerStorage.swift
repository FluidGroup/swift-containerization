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
    /// A runtime still owns the storage or the previous launch is draining work.
    case inUse
    /// Teardown has already removed this storage.
    case removed
  }

  private let root: ContainerRootDirectory
  private weak var runtime: AnyObject?
  private var domains: Set<String> = []
  private var closeContexts: (@MainActor () async -> Void)?
  private var isClosing = false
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
  /// Reopening cancels and drains the previous launch's context tasks. It preserves files
  /// and preferences without retiring containers or calling `shutdown()`.
  /// Supply `beforeRemoving` to exercise app cleanup during this runtime's bootstrap attempts.
  public func makeRuntime<Instance: ContainerInstance>(
    beforeRemoving: (@Sendable (ContainerID, String) async throws -> Void)? = nil,
    makeInstance: @escaping @MainActor (ContainerContext<Instance.Configuration>) throws -> Instance
  ) async throws -> ContainerRuntime<Instance> {
    try await finishLaunch()

    var contexts: [ContainerContext<Instance.Configuration>] = []
    let runtime = ContainerRuntime<Instance>(
      rootDirectory: root,
      namespace: root.url.lastPathComponent,
      beforeRemoving: beforeRemoving
    ) { [self] context in
      // A throwing factory can already have written preferences.
      domains.insert(context.resourceName)
      // A long-lived preview only needs to drain contexts that can still own work.
      contexts.removeAll { $0.phase == .closed }
      contexts.append(context)
      return try makeInstance(context)
    }
    self.runtime = runtime

    // Tasks can outlive the runtime even if they only captured a URL. Close admission
    // everywhere before waiting for any individual task to finish.
    closeContexts = {
      let open = contexts.filter { $0.phase != .closed }
      for context in open {
        context.beginClosing()
      }
      for context in open {
        await context.waitForAll()
        context.finishClosing()
      }
    }
    return runtime
  }

  /// Drains the last launch and removes only this fixture's files and preferences.
  ///
  /// Call this from outside the contexts' tasks, including after a failed start.
  /// Repeated calls after successful teardown do nothing.
  public func tearDown() async throws {
    guard !isRemoved else { return }
    try await finishLaunch()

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

  private func finishLaunch() async throws {
    guard !isRemoved else { throw Error.removed }
    guard runtime == nil, !isClosing else { throw Error.inUse }

    isClosing = true
    await closeContexts?()
    closeContexts = nil
    isClosing = false
  }

}
