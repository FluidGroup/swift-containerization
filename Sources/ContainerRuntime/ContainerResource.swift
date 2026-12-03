import Containerization
import Foundation
import Security

/// Storage that a container owns outside its directory, such as a preferences domain or Keychain items.
///
/// Each container and child scope has a resource name, `<namespace>+<container ID>` or
/// `<namespace>+<container ID>+<group>+<child ID>`. A resource derives its storage from that
/// name and erases it when the runtime removes the owner. `+` never occurs in a `ContainerID`,
/// so a name always splits back into its parts.
public protocol ContainerResource: Sendable {

  /// Erases what this resource stored under `name`. Erasing absent data succeeds.
  func erase(name: String) throws

  /// Erases data under names that start with `prefix` and whose container ID is not in `keeping`.
  ///
  /// The runtime calls it at bootstrap, for data left behind when a directory disappeared
  /// without the runtime, for example Keychain items that survive reinstalling an iOS app.
  func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws

}

extension ContainerResource {

  public func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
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
public struct UserDefaultsResource: ContainerResource {

  public init() {
  }

  public func erase(name: String) throws {
    UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
  }

  /// Finds suites by their property list files in the app's preferences directory.
  public func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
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

/// Generic-password Keychain items whose service is the owner's resource name.
public struct KeychainResource: ContainerResource {

  public enum Error: Swift.Error, Equatable {
    case keychain(OSStatus)
  }

  private let accessGroup: String?

  public init(accessGroup: String? = nil) {
    self.accessGroup = accessGroup
  }

  public func erase(name: String) throws {
    var query = baseQuery()
    query[kSecAttrService as String] = name

    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Error.keychain(status)
    }
  }

  public func eraseOrphans(prefix: String, keeping: Set<ContainerID>) throws {
    var query = baseQuery()
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    query[kSecReturnAttributes as String] = true

    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status != errSecItemNotFound else {
      return
    }
    guard status == errSecSuccess else {
      throw Error.keychain(status)
    }

    let services = Set(
      (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrService as String] as? String }
    )
    for service in services {
      guard let id = containerID(inResourceName: service, prefix: prefix), !keeping.contains(id) else {
        continue
      }
      try erase(name: service)
    }
  }

  private func baseQuery() -> [String: Any] {
    var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
    if let accessGroup {
      query[kSecAttrAccessGroup as String] = accessGroup
    }
    return query
  }

}
