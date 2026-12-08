import Foundation

/// Storage that a container owns outside its directory. The runtime uses it for preferences domains;
/// tests substitute a recording one.
///
/// Each container and child scope has a resource name, `<namespace>+<container ID>` or
/// `<namespace>+<container ID>+<group>+<child ID>`. A resource derives its storage from that
/// name and erases it when the runtime removes the owner. `+` never occurs in a `ContainerID`,
/// so a name always splits back into its parts.
protocol ContainerResource: Sendable {

  /// Erases what this resource stored under `name`. Erasing absent data succeeds.
  func erase(name: String) throws

  /// Erases data under names that start with `prefix` and whose container ID is not in `keeping`.
  ///
  /// The runtime calls it at bootstrap, for data left behind when a directory disappeared
  /// without the runtime.
  func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws

}

extension ContainerResource {

  func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
  }

}

/// The container ID that a resource name belongs to, or `nil` for a name outside `prefix`.
func containerID(inResourceName name: String, prefix: String) -> ContainerID? {
  guard name.hasPrefix(prefix) else {
    return nil
  }
  let rest = name.dropFirst(prefix.count)
  return try? ContainerID(String(rest.prefix { $0 != "+" }))
}

/// A `UserDefaults` suite named after the owner's resource name.
struct UserDefaultsResource: ContainerResource {

  func erase(name: String) throws {
    UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
  }

  /// Finds suites by their property list files in the app's preferences directory.
  func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
    let preferences = URL.libraryDirectory.appending(path: "Preferences", directoryHint: .isDirectory)

    let files: [String]
    do {
      files = try FileManager.default.contentsOfDirectory(atPath: preferences.path)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return
    }

    for file in files where file.hasSuffix(".plist") {
      let name = String(file.dropLast(".plist".count))
      guard let id = containerID(inResourceName: name, prefix: prefix), !keeping.contains(id) else {
        continue
      }
      try erase(name: name)
    }
  }

}
