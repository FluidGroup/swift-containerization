import Foundation

/// A container whose directory the store has validated.
///
/// Only `PersistentContainerStore` creates a context, so holding one means the
/// directory existed and was not marked for removal when the store returned it.
public struct ContainerContext: Hashable, Sendable {

  public let id: ContainerID
  public let directory: URL

  init(id: ContainerID, directory: URL) {
    self.id = id
    self.directory = directory
  }

}
