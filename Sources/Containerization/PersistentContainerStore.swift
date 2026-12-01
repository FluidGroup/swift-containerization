import Foundation

/// Prepares one persistent directory per container ID beneath an application-supplied root.
public struct PersistentContainerStore: Sendable {

  private let rootDirectory: URL

  public init(rootDirectory: URL) {
    self.rootDirectory = rootDirectory
  }

  /// Creates the directory for a container ID or reuses its existing directory and contents.
  ///
  /// New directories are created with POSIX permissions `0700`. A file or symbolic
  /// link at the container's path causes preparation to fail.
  public func prepareDirectory(for id: UUID) throws -> URL {
    let directory = rootDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )

    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink == false else {
      throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: directory])
    }

    return directory
  }

}
