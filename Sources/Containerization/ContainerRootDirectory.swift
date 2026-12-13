import Foundation

/// The directory under which a `ContainerRuntime` keeps its containers, one subdirectory each.
///
/// ```swift
/// ContainerRuntime(rootDirectory: .applicationSupport("Sessions"), namespace: "com.example.app") { context in
///   SessionUIContext(containerContext: context)
/// }
/// ```
public struct ContainerRootDirectory: Hashable, Sendable {

  /// The directory itself. It need not exist; the first container creates it.
  public let url: URL

  /// Uses any directory, such as one in an app group container.
  public init(url: URL) {
    self.url = url
  }

  /// A directory inside the app's Application Support directory.
  ///
  /// A Mac app without a sandbox shares Application Support with every other app, so start `path`
  /// with the bundle identifier there, such as `"com.example.app/Sessions"`.
  public static func applicationSupport(_ path: String) -> Self {
    precondition(!path.isEmpty, "Containers need a directory of their own inside Application Support.")
    return .init(
      url: .applicationSupportDirectory.appending(
        path: path,
        directoryHint: .isDirectory
      )
    )
  }

}
