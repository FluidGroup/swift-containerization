import Foundation

/// Manages one persistent directory per container ID beneath an application-supplied root.
///
/// The store validates the entry at `<root>/<ID>`. The application owns the root itself.
public struct PersistentContainerStore: Sendable {

  public enum Error: Swift.Error, Equatable {
    case alreadyExists(ContainerID)
    case notFound(ContainerID)
    /// A file or symbolic link occupies the container's path.
    case notADirectory(ContainerID)
    case markedAsRemoval(ContainerID)
    case notMarkedAsRemoval(ContainerID)
  }

  private enum Entry {
    case missing
    case container
    case markedContainer
    case foreign
  }

  /// Reserved name of the empty file that marks a container for removal.
  private static let removalMarkerName = ".removal-marker"

  /// The directory that holds one subdirectory per container, named by its ID.
  private let rootDirectory: URL

  public init(rootDirectory: URL) {
    self.rootDirectory = rootDirectory
  }

  /// Issues a new UUID-backed ID and creates its container.
  ///
  /// An ID whose path is already taken is discarded and another one is issued.
  public func create() throws -> ContainerLocation {
    try create(issuingID: { .init(UUID()) })
  }

  func create(issuingID: () -> ContainerID) throws -> ContainerLocation {
    while true {
      do {
        return try create(issuingID())
      } catch is Error {
        continue
      }
    }
  }

  /// Creates the directory for a new container with POSIX permissions `0700`.
  ///
  /// Fails with `Error.alreadyExists` when the container exists, leaving it untouched.
  public func create(_ id: ContainerID) throws -> ContainerLocation {
    let directory = directory(for: id)

    try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

    do {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
    } catch let error as CocoaError where error.code == .fileWriteFileExists {
      switch try entry(for: id) {
      case .container, .missing:
        throw Error.alreadyExists(id)
      case .markedContainer:
        throw Error.markedAsRemoval(id)
      case .foreign:
        throw Error.notADirectory(id)
      }
    }

    return .init(id: id, directory: directory)
  }

  /// Opens an existing container without creating or changing anything.
  public func load(_ id: ContainerID) throws -> ContainerLocation {
    switch try entry(for: id) {
    case .container:
      return .init(id: id, directory: directory(for: id))
    case .missing:
      throw Error.notFound(id)
    case .markedContainer:
      throw Error.markedAsRemoval(id)
    case .foreign:
      throw Error.notADirectory(id)
    }
  }

  /// Loads the container, or creates it when it does not exist yet.
  ///
  /// Concurrent calls for one ID converge on the same container.
  public func prepare(_ id: ContainerID) throws -> ContainerLocation {
    do {
      return try load(id)
    } catch Error.notFound {
      do {
        return try create(id)
      } catch Error.alreadyExists {
        return try load(id)
      }
    }
  }

  /// Lists the containers under the root, excluding those marked for removal.
  ///
  /// A missing root is an empty inventory. An unreadable root throws.
  public func list() throws -> [ContainerID] {
    try candidateIDs().filter { try entry(for: $0) == .container }
  }

  /// Marks a container for removal. Its data stays in place until `removeMarkedContainers()` runs.
  ///
  /// The mark cannot be withdrawn. Marking an already marked container does nothing.
  public func markAsRemoval(_ id: ContainerID) throws {
    switch try entry(for: id) {
    case .container:
      try Data().write(to: removalMarker(for: id))
    case .markedContainer:
      break
    case .missing:
      throw Error.notFound(id)
    case .foreign:
      throw Error.notADirectory(id)
    }
  }

  /// Deletes every container marked for removal. Call it at launch; it runs off the caller's actor.
  ///
  /// `beforeRemoving` runs first for each container, so data kept outside its directory
  /// (preferences, Keychain items) can be erased. When it throws, the container stays marked.
  ///
  /// Returns the containers that could not be inspected or deleted; the next call retries them.
  /// Throws when the root cannot be read, in which case nothing was deleted.
  @discardableResult
  public func removeMarkedContainers(
    beforeRemoving: @Sendable (ContainerID) async throws -> Void = { _ in }
  ) async throws -> [ContainerID: any Swift.Error] {
    var failures: [ContainerID: any Swift.Error] = [:]

    for id in try candidateIDs() {
      do {
        guard try entry(for: id) == .markedContainer else {
          continue
        }
        try await beforeRemoving(id)
        try deleteMarkedContainer(id)
      } catch {
        failures[id] = error
      }
    }

    return failures
  }

  /// Deletes one container that was marked for removal. A container that is already gone counts as removed.
  ///
  /// Fails with `Error.notMarkedAsRemoval` for a container that is still in use.
  public func removeMarkedContainer(
    _ id: ContainerID,
    beforeRemoving: @Sendable (ContainerID) async throws -> Void = { _ in }
  ) async throws {
    switch try entry(for: id) {
    case .markedContainer:
      try await beforeRemoving(id)
      try deleteMarkedContainer(id)
    case .missing:
      break
    case .container:
      throw Error.notMarkedAsRemoval(id)
    case .foreign:
      throw Error.notADirectory(id)
    }
  }

  /// Deletes the marker last, so an interrupted removal stays marked and resumes on the next call.
  private func deleteMarkedContainer(_ id: ContainerID) throws {
    let directory = directory(for: id)

    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
    where name != Self.removalMarkerName {
      try FileManager.default.removeItem(at: directory.appending(path: name))
    }

    try FileManager.default.removeItem(at: directory)
  }

  /// The valid ID names directly under the root. A missing root is an empty inventory.
  private func candidateIDs() throws -> [ContainerID] {
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return []
    }

    return names.sorted().compactMap { try? ContainerID($0) }
  }

  private func entry(for id: ContainerID) throws -> Entry {
    let directory = directory(for: id)

    let type: FileAttributeType?
    do {
      type = try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .missing
    }

    guard type == .typeDirectory else {
      return .foreign
    }

    if try isRemovalMarkerPresent(for: id) {
      return .markedContainer
    } else {
      return .container
    }
  }

  /// Only an empty regular file counts, so application data that happens to use the reserved name authorizes nothing.
  private func isRemovalMarkerPresent(for id: ContainerID) throws -> Bool {
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: removalMarker(for: id).path)
      return attributes[.type] as? FileAttributeType == .typeRegular && attributes[.size] as? Int == 0
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return false
    }
  }

  func containerDirectory(for id: ContainerID) -> URL {
    directory(for: id)
  }

  private func directory(for id: ContainerID) -> URL {
    rootDirectory.appending(path: id.rawValue, directoryHint: .isDirectory)
  }

  private func removalMarker(for id: ContainerID) -> URL {
    directory(for: id).appending(path: Self.removalMarkerName, directoryHint: .notDirectory)
  }

}
