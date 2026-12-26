import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The root gate serializes directory publication and flock conversions only.
/// Never suspend or call application code while holding it.
extension PersistentContainerStore {
  func coordinated<T>(_ body: () throws -> T) throws -> T {
    let gate = try openDirectory(rootDirectory)
    defer { try? gate.close() }
    while flock(gate.fileDescriptor, LOCK_EX) != 0 {
      if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
    return try body()
  }

  private func openDirectory(_ url: URL) throws -> FileHandle {
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  /// Called inside coordinated. Recheck the path after acquiring the lock:
  /// cleanup may already have unlinked the directory.
  func acquire(_ id: ContainerID, exclusive: Bool, current: FileHandle?) throws -> FileHandle {
    let file = try current ?? openDirectory(containerDirectory(for: id))
    let fd = file.fileDescriptor
    guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
      let failure = errno
      // A failed conversion can drop the shared lock. The gate excludes
      // competing upgrades until we have restored it.
      if current != nil {
        while flock(fd, LOCK_SH) != 0 {
          if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
      }
      if failure == EWOULDBLOCK { throw ContainerRuntimeError.inUse(id) }
      throw POSIXError(.init(rawValue: failure) ?? .EIO)
    }
    return file
  }

  func access(_ id: ContainerID, exclusive: Bool, current: FileHandle?) throws -> FileHandle {
    let lease = try coordinated { try acquire(id, exclusive: exclusive, current: current) }
    // Only a new opener needs to check publication. The creator may be upgrading
    // its own lease while start() is still running, before container.json exists.
    if current == nil { _ = try load(id) }
    return lease
  }
}
