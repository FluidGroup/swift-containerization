import Containerization
import Foundation
import Testing

struct ContainerIDTests {

  @Test(arguments: ["a", "session-1", "A_b.c", String(repeating: "a", count: 255)])
  func acceptsDirectorySafeNames(rawValue: String) throws {
    #expect(try ContainerID(rawValue).rawValue == rawValue)
  }

  @Test(arguments: [
    ("", ContainerID.ValidationError.empty),
    (String(repeating: "a", count: 256), .tooLong),
    (".", .leadingDot),
    ("..", .leadingDot),
    (".hidden", .leadingDot),
    ("a/b", .disallowedCharacter),
    ("a b", .disallowedCharacter),
    ("a\0b", .disallowedCharacter),
    ("é", .disallowedCharacter),
  ])
  func rejectsNamesThatCannotBeADirectoryName(rawValue: String, error: ContainerID.ValidationError) {
    #expect(throws: error) {
      try ContainerID(rawValue)
    }
  }

  @Test
  func aUUIDKeepsItsCanonicalString() throws {
    let uuid = UUID()

    #expect(ContainerID(uuid).rawValue == uuid.uuidString)
    #expect(try ContainerID(uuid.uuidString) == ContainerID(uuid))
    #expect(ContainerID.random() != ContainerID.random())
  }

  @Test
  func idsThatDifferOnlyInCaseAreEqual() throws {
    let lower = try ContainerID("session")
    let upper = try ContainerID("SESSION")

    #expect(lower == upper)
    #expect(Set([lower, upper]).count == 1)
    #expect(upper.rawValue == "SESSION")
  }

  @Test
  func codesAsABareString() throws {
    let uuid = UUID()
    let data = try JSONEncoder().encode([ContainerID(uuid)])

    #expect(String(decoding: data, as: UTF8.self) == "[\"\(uuid.uuidString)\"]")
    #expect(try JSONDecoder().decode([ContainerID].self, from: data) == [ContainerID(uuid)])
    #expect(try JSONDecoder().decode([ContainerID].self, from: JSONEncoder().encode([uuid])) == [ContainerID(uuid)])
    #expect(throws: ContainerID.ValidationError.leadingDot) {
      try JSONDecoder().decode([ContainerID].self, from: Data("[\"..\"]".utf8))
    }
  }

}
