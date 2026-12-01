import Containerization
import Foundation
import Testing

struct PersistentContainerStoreTests {

  @Test
  func reopensStoredDataAndSeparatesContainerIDs() throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersistentContainerStore(rootDirectory: root)
    let id = UUID()
    let contents = Data([1, 2, 3])

    let directory = try store.prepareDirectory(for: id)
    try contents.write(to: directory.appending(path: "state", directoryHint: .notDirectory))

    let reopened = try PersistentContainerStore(rootDirectory: root).prepareDirectory(for: id)
    let otherDirectory = try store.prepareDirectory(for: UUID())
    let otherContents = try FileManager.default.contentsOfDirectory(
      at: otherDirectory,
      includingPropertiesForKeys: nil
    )

    #expect(directory == root.appending(path: id.uuidString, directoryHint: .isDirectory))
    #expect(reopened == directory)
    #expect(try Data(contentsOf: reopened.appending(path: "state", directoryHint: .notDirectory)) == contents)
    #expect(otherDirectory != directory)
    #expect(otherContents.isEmpty)
  }

  @Test
  func preservesAnExistingFileAtTheDirectoryPath() throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersistentContainerStore(rootDirectory: root)
    let id = UUID()
    let file = root.appending(path: id.uuidString, directoryHint: .notDirectory)
    let contents = Data([1, 2, 3])
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    try contents.write(to: file)

    #expect(throws: CocoaError.self) {
      try store.prepareDirectory(for: id)
    }
    #expect(try Data(contentsOf: file) == contents)
  }

  @Test
  func aSymbolicLinkCannotAliasAnotherContainerDirectory() throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersistentContainerStore(rootDirectory: root)
    let directory = try store.prepareDirectory(for: UUID())
    let id = UUID()
    let link = root.appending(path: id.uuidString, directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)

    #expect(throws: CocoaError.self) {
      try store.prepareDirectory(for: id)
    }
  }

  @Test
  func concurrentCallsPrepareTheSameDirectory() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PersistentContainerStore(rootDirectory: root)
    let id = UUID()
    let expected = root.appending(path: id.uuidString, directoryHint: .isDirectory)

    async let first = store.prepareDirectory(for: id)
    async let second = store.prepareDirectory(for: id)

    let directories = try await [first, second]
    #expect(directories == [expected, expected])
  }

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  }

}
