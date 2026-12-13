import Foundation

/// Where one stored container lives: a directory the store has validated.
///
/// Only `PersistentContainerStore` creates a location, so holding one means the
/// directory existed and was not marked for removal when the store returned it.
struct ContainerLocation: Hashable, Sendable {

  /// The container's identity, which is also the name of its directory.
  let id: ContainerID
  /// The container's private directory. It exists while the container does.
  let directory: URL

}
