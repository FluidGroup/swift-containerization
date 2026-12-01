import Foundation

/// Names one container. The raw value is used verbatim as the container's directory name.
///
/// A valid ID is 1 to 255 ASCII letters, digits, `-`, `_`, or `.`, and does not start
/// with `.`. Two IDs that differ only in letter case are equal, because they name the
/// same directory on a case-insensitive volume.
public struct ContainerID: Hashable, Sendable, Codable, CustomStringConvertible {

  public enum ValidationError: Swift.Error, Equatable {
    case empty
    case tooLong
    case leadingDot
    case disallowedCharacter
  }

  public let rawValue: String

  public var description: String {
    rawValue
  }

  public init(_ rawValue: String) throws {
    let bytes = rawValue.utf8

    guard !bytes.isEmpty else {
      throw ValidationError.empty
    }
    guard bytes.count <= 255 else {
      throw ValidationError.tooLong
    }
    guard bytes.first != UInt8(ascii: ".") else {
      throw ValidationError.leadingDot
    }
    guard bytes.allSatisfy(Self.isAllowed) else {
      throw ValidationError.disallowedCharacter
    }

    self.rawValue = rawValue
  }

  public init(_ uuid: UUID) {
    self.rawValue = uuid.uuidString
  }

  public init(from decoder: any Decoder) throws {
    try self.init(decoder.singleValueContainer().decode(String.self))
  }

  /// Issues a new ID backed by a random UUID.
  public static func random() -> ContainerID {
    .init(UUID())
  }

  public static func == (lhs: ContainerID, rhs: ContainerID) -> Bool {
    lhs.rawValue.lowercased() == rhs.rawValue.lowercased()
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(rawValue.lowercased())
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  private static func isAllowed(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"),
      UInt8(ascii: "A")...UInt8(ascii: "Z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"),
      UInt8(ascii: "-"),
      UInt8(ascii: "_"),
      UInt8(ascii: "."):
      true
    default:
      false
    }
  }

}
