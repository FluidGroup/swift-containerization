import Foundation

/// Manages one persistent directory per container ID beneath an application-supplied root.
///
/// The store validates the entry at `<root>/<ID>`. The application owns the root itself.
struct PersistentContainerStore: Sendable {

  enum Error: Swift.Error, Equatable {
    case alreadyExists(ContainerID)
    case notFound(ContainerID)
    /// A file or symbolic link occupies the container's path.
    case notADirectory(ContainerID)
    case markedAsRemoval(ContainerID)
    case invalidMetadataFile(ContainerID)
  }

  private enum Entry {
    case missing
    case container
    case markedContainer(keepUntilLast: String)
    case unreadable(any Swift.Error)
    case foreign
  }

  private static let metadataName = "container.json"
  private static let legacyMarkers = [".removal-marker", "preparing"]

  /// The directory that holds one subdirectory per container, named by its ID.
  let rootDirectory: URL

  init(rootDirectory: URL) {
    self.rootDirectory = rootDirectory
  }

  /// Issues a new UUID-backed ID and creates its container.
  ///
  /// An ID whose path is already taken is discarded and another one is issued.
  func create() throws -> ContainerLocation {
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
  func create(_ id: ContainerID) throws -> ContainerLocation {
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
      case .container, .missing, .unreadable:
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
  func load(_ id: ContainerID) throws -> ContainerLocation {
    switch try entry(for: id) {
    case .container:
      return .init(id: id, directory: directory(for: id))
    case .unreadable(let error):
      throw error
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
  func prepare(_ id: ContainerID) throws -> ContainerLocation {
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
  func list() throws -> [ContainerID] {
    try candidateIDs().filter { id in
      switch try entry(for: id) {
      case .container, .unreadable:
        // Report individual metadata errors when opening the container.
        return true
      case .foreign, .missing, .markedContainer:
        return false
      }
    }
  }

  func metadataURL(for id: ContainerID) -> URL {
    directory(for: id).appending(path: Self.metadataName, directoryHint: .notDirectory)
  }

  func writeMetadata<Configuration>(_ metadata: ContainerMetadata<Configuration>, for id: ContainerID) throws {
    if metadata.state == .pendingRemoval {
      do {
        _ = try load(id)
      } catch Error.markedAsRemoval {
        return
      }
    }
    try JSONEncoder().encode(metadata).write(to: metadataURL(for: id), options: .atomic)
  }

  /// Deletes every container marked for removal. Call it at launch; it runs off the caller's actor.
  ///
  /// `beforeRemoving` runs before each deletion so the runtime can clear the container's
  /// preferences. If it throws, the container stays marked.
  ///
  /// Marked containers in `except` are left for a later call.
  ///
  /// Returns the containers that could not be inspected or deleted; the next call retries them.
  /// Throws when the root cannot be read, in which case nothing was deleted.
  @discardableResult
  func removeMarkedContainers(
    except keptIDs: Set<ContainerID> = [],
    beforeRemoving: @Sendable (ContainerID) async throws -> Void = { _ in }
  ) async throws -> [ContainerID: any Swift.Error] {
    var failures: [ContainerID: any Swift.Error] = [:]

    for id in try candidateIDs() where !keptIDs.contains(id) {
      do {
        guard case .markedContainer = try entry(for: id) else { continue }
        let lease = try coordinated { try acquire(id, exclusive: true, current: nil) }
        defer { try? lease.close() }
        guard case .markedContainer(let last) = try entry(for: id) else { continue }
        try await beforeRemoving(id)
        try deleteMarkedContainer(id, keeping: last)
      } catch ContainerRuntimeError.inUse, POSIXError.ENOENT {
        continue
      } catch {
        failures[id] = error
      }
    }

    return failures
  }

  /// Keep the evidence for retry until all other files are gone.
  private func deleteMarkedContainer(_ id: ContainerID, keeping last: String) throws {
    let directory = directory(for: id)

    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
    where name != last {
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

    guard let info = try attributes(of: directory) else { return .missing }
    guard info[.type] as? FileAttributeType == .typeDirectory else {
      return .foreign
    }

    // A previous version may have left valid metadata alongside either marker.
    for name in Self.legacyMarkers {
      if let attributes = try attributes(of: directory.appending(path: name)),
        attributes[.type] as? FileAttributeType == .typeRegular, attributes[.size] as? Int == 0 {
        return .markedContainer(keepUntilLast: name)
      }
    }

    do {
      let url = metadataURL(for: id)
      guard let metadata = try attributes(of: url) else {
        // Only a runtime-created layout identifies an unfinished creation.
        // Leave unrelated directories and unexpected data for inspection.
        if UUID(uuidString: id.rawValue)?.uuidString == id.rawValue,
          try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Data"],
          try attributes(of: dataDirectory(for: id))?[.type] as? FileAttributeType == .typeDirectory {
          return .markedContainer(keepUntilLast: "Data")
        }
        return .container
      }
      guard metadata[.type] as? FileAttributeType == .typeRegular else {
        throw Error.invalidMetadataFile(id)
      }
      let header = try JSONDecoder().decode(ContainerMetadataHeader.self, from: Data(contentsOf: url))
      if header.state == .pendingRemoval {
        return .markedContainer(keepUntilLast: Self.metadataName)
      }
      return .container
    } catch {
      return .unreadable(error)
    }
  }

  private func attributes(of url: URL) throws -> [FileAttributeKey: Any]? {
    do {
      return try FileManager.default.attributesOfItem(atPath: url.path)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  func dataDirectory(for id: ContainerID) -> URL {
    directory(for: id).appending(path: "Data", directoryHint: .isDirectory)
  }

  func containerDirectory(for id: ContainerID) -> URL {
    directory(for: id)
  }

  private func directory(for id: ContainerID) -> URL {
    rootDirectory.appending(path: id.rawValue, directoryHint: .isDirectory)
  }

}
