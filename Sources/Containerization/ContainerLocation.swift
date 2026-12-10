import Foundation

/// Where one stored container lives: a directory the store has validated.
///
/// Only `PersistentContainerStore` creates a location, so holding one means the
/// directory existed and was not marked for removal when the store returned it.
public struct ContainerLocation: Hashable, Sendable {

  /// The container's identity, which is also the name of its directory.
  public let id: ContainerID
  /// The container's private directory. It exists while the container does.
  public let directory: URL

  init(id: ContainerID, directory: URL) {
    self.id = id
    self.directory = directory
  }

}
