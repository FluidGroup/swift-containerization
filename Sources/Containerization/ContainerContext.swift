import Foundation

/// A container whose directory the store has validated.
///
/// Only `PersistentContainerStore` creates a context, so holding one means the
/// directory existed and was not marked for removal when the store returned it.
public struct ContainerContext: Hashable, Sendable {

  /// The container's identity, which is also the name of its directory.
  public let id: ContainerID
  /// The container's private directory. It exists while the container does.
  public let directory: URL

  init(id: ContainerID, directory: URL) {
    self.id = id
    self.directory = directory
  }

}
