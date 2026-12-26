@testable import Containerization
import Foundation
import Testing

struct PersistentContainerStoreTests {

  private let root: URL
  private let store: PersistentContainerStore

  init() {
    self.root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    self.store = PersistentContainerStore(rootDirectory: root)
  }

  @Test
  func reopensStoredDataAndSeparatesContainerIDs() throws {
    defer { removeRoot() }
    let id = ContainerID(UUID())
    let contents = Data([1, 2, 3])

    let created = try store.create(id)
    try contents.write(to: created.directory.appending(path: "state"))

    let reopened = try PersistentContainerStore(rootDirectory: root).load(id)
    let other = try store.create()

    #expect(created.directory == root.appending(path: id.rawValue, directoryHint: .isDirectory))
    #expect(reopened == created)
    #expect(try Data(contentsOf: reopened.directory.appending(path: "state")) == contents)
    #expect(other.directory != created.directory)
    #expect(try FileManager.default.contentsOfDirectory(atPath: other.directory.path).isEmpty)
  }

  @Test
  func createWithoutAnIDIssuesADistinctContainerEachTime() throws {
    defer { removeRoot() }

    let first = try store.create()
    let second = try store.create()

    #expect(first.id != second.id)
    #expect(UUID(uuidString: first.id.rawValue) != nil)
    #expect(try Set(store.list()) == [first.id, second.id])
  }

  @Test
  func createWithoutAnIDSkipsIssuedIDsThatAreAlreadyTaken() throws {
    defer { removeRoot() }

    let existing = try store.create()
    let marked = try store.create()
    try store.markAsRemoval(marked.id)
    let free = ContainerID(UUID())
    var issued = [existing.id, marked.id, free]

    let location = try store.create(issuingID: { issued.removeFirst() })

    #expect(location.id == free)
    #expect(issued.isEmpty)
    #expect(try store.load(existing.id) == existing)
  }

  @Test
  func createsDirectoriesOnlyTheOwnerCanAccess() throws {
    defer { removeRoot() }

    let location = try store.create()
    let permissions = try FileManager.default.attributesOfItem(atPath: location.directory.path)[.posixPermissions]

    #expect(permissions as? Int == 0o700)
  }

  @Test
  func createRejectsAnExistingContainerAndKeepsItsData() throws {
    defer { removeRoot() }
    let id = ContainerID(UUID())
    let state = try store.create(id).directory.appending(path: "state")
    try Data([1]).write(to: state)

    #expect(throws: PersistentContainerStore.Error.alreadyExists(id)) {
      try store.create(id)
    }
    #expect(try Data(contentsOf: state) == Data([1]))
  }

  @Test
  func loadCreatesNothingForAMissingContainer() throws {
    let id = ContainerID(UUID())

    #expect(throws: PersistentContainerStore.Error.notFound(id)) {
      try store.load(id)
    }
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }

  @Test
  func prepareCreatesThenReusesTheContainer() throws {
    defer { removeRoot() }
    let id = ContainerID(UUID())

    let first = try store.prepare(id)
    try Data([1]).write(to: first.directory.appending(path: "state"))
    let second = try store.prepare(id)

    #expect(second == first)
    #expect(try Data(contentsOf: second.directory.appending(path: "state")) == Data([1]))
  }

  @Test
  func concurrentCallsPrepareTheSameContainer() async throws {
    defer { removeRoot() }
    let store = store
    let id = ContainerID(UUID())

    let locations = try await withThrowingTaskGroup(of: ContainerLocation.self) { group in
      for _ in 0..<16 {
        group.addTask {
          try store.prepare(id)
        }
      }
      return try await group.reduce(into: Set<ContainerLocation>()) { $0.insert($1) }
    }

    #expect(locations.count == 1)
    #expect(try store.list() == [id])
  }

  @Test
  func preservesAnExistingFileAtTheContainerPath() throws {
    defer { removeRoot() }
    let id = ContainerID(UUID())
    let file = root.appending(path: id.rawValue, directoryHint: .notDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    try Data([1, 2, 3]).write(to: file)

    let notADirectory = PersistentContainerStore.Error.notADirectory(id)
    #expect(throws: notADirectory) { try store.create(id) }
    #expect(throws: notADirectory) { try store.load(id) }
    #expect(throws: notADirectory) { try store.prepare(id) }
    #expect(throws: notADirectory) { try store.markAsRemoval(id) }
    #expect(try store.list().isEmpty)
    #expect(try Data(contentsOf: file) == Data([1, 2, 3]))
  }

  @Test
  func aSymbolicLinkCannotAliasAnotherContainer() async throws {
    defer { removeRoot() }
    let target = try store.create()
    let id = ContainerID(UUID())
    let link = root.appending(path: id.rawValue, directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target.directory)

    #expect(throws: PersistentContainerStore.Error.notADirectory(id)) {
      try store.prepare(id)
    }
    #expect(try store.list() == [target.id])
  }

  @Test
  func listReturnsOnlyValidUnmarkedContainers() throws {
    #expect(try store.list().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.path))

    defer { removeRoot() }
    let kept = try ContainerID("a-kept")
    let marked = try ContainerID("b-marked")
    _ = try store.create(kept)
    _ = try store.create(marked)
    try store.markAsRemoval(marked)
    try FileManager.default.createDirectory(at: root.appending(path: ".hidden"), withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: root.appending(path: "not valid"), withIntermediateDirectories: false)
    try Data().write(to: root.appending(path: "file"))

    #expect(try store.list() == [kept])
  }

  @Test
  func aMarkedContainerCannotBeOpenedAndKeepsItsDataUntilRemoval() throws {
    defer { removeRoot() }
    let id = ContainerID(UUID())
    let state = try store.create(id).directory.appending(path: "state")
    try Data([1]).write(to: state)

    try store.markAsRemoval(id)
    try store.markAsRemoval(id)

    let marked = PersistentContainerStore.Error.markedAsRemoval(id)
    #expect(throws: marked) { try store.create(id) }
    #expect(throws: marked) { try store.load(id) }
    #expect(throws: marked) { try store.prepare(id) }
    #expect(try Data(contentsOf: state) == Data([1]))
  }

  @Test(arguments: ["preparing", ".removal-marker"])
  func applicationDataAtTheMarkerNameDoesNotAuthorizeRemoval(marker: String) async throws {
    defer { removeRoot() }
    let file = try store.create()
    let directory = try store.create()
    try Data([1]).write(to: file.directory.appending(path: marker))
    try FileManager.default.createDirectory(
      at: directory.directory.appending(path: marker),
      withIntermediateDirectories: false
    )

    let failures = try await store.removeMarkedContainers()

    #expect(failures.isEmpty)
    #expect(try Set(store.list()) == [file.id, directory.id])
    #expect(try store.load(file.id) == file)
  }

  @Test
  func linkedMetadataCannotAuthorizeRemoval() async throws {
    defer { removeRoot() }
    let location = try store.create()
    let target = root.appending(path: "target")
    try Data(#"{"state":"pendingRemoval"}"#.utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: store.metadataURL(for: location.id), withDestinationURL: target)

    try await store.removeMarkedContainers { _ in Issue.record("Followed a metadata symlink") }
    #expect(throws: PersistentContainerStore.Error.invalidMetadataFile(location.id)) {
      try store.load(location.id)
    }
    #expect(FileManager.default.fileExists(atPath: location.directory.path))
  }

  @Test
  func markingAMissingContainerFails() {
    let id = ContainerID(UUID())

    #expect(throws: PersistentContainerStore.Error.notFound(id)) {
      try store.markAsRemoval(id)
    }
  }

  @Test
  func removesOnlyMarkedContainers() async throws {
    defer { removeRoot() }
    let kept = try store.create()
    let removed = try store.create()
    try Data([1]).write(to: kept.directory.appending(path: "state"))
    try FileManager.default.createDirectory(
      at: removed.directory.appending(path: "nested/deeper"),
      withIntermediateDirectories: true
    )
    try Data([2]).write(to: removed.directory.appending(path: "nested/deeper/state"))
    let foreign = root.appending(path: "not valid", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
    try Data().write(to: foreign.appending(path: ".removal-marker"))

    try store.markAsRemoval(removed.id)
    let failures = try await store.removeMarkedContainers()

    #expect(failures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: removed.directory.path))
    #expect(try Data(contentsOf: kept.directory.appending(path: "state")) == Data([1]))
    #expect(FileManager.default.fileExists(atPath: foreign.path))
    #expect(try store.list() == [kept.id])
    #expect(try store.create(removed.id).id == removed.id)
  }

  @Test
  func aFailedRemovalStaysMarkedAndIsRetried() async throws {
    defer { removeRoot() }
    let location = try store.create()
    let locked = location.directory.appending(path: "locked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
    try Data([1]).write(to: locked.appending(path: "state"))
    try store.markAsRemoval(location.id)

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
    let failures = try await store.removeMarkedContainers()

    #expect(Array(failures.keys) == [location.id])
    #expect(throws: PersistentContainerStore.Error.markedAsRemoval(location.id)) {
      try store.load(location.id)
    }

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
    let retryFailures = try await store.removeMarkedContainers()

    #expect(retryFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: location.directory.path))
  }

  @Test
  func anUnreadableContainerDoesNotBlockOtherRemovals() async throws {
    defer { removeRoot() }
    let unreadable = try store.create(ContainerID("a-unreadable"))
    let marked = try store.create(ContainerID("b-marked"))
    try store.markAsRemoval(marked.id)

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.directory.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadable.directory.path)
    }
    let failures = try await store.removeMarkedContainers()

    #expect(Array(failures.keys) == [unreadable.id])
    #expect(!FileManager.default.fileExists(atPath: marked.directory.path))
    #expect(FileManager.default.fileExists(atPath: unreadable.directory.path))
  }

  @Test
  func removalWithoutARootDoesNothing() async throws {
    let failures = try await store.removeMarkedContainers()

    #expect(failures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }

  @Test
  func removalReportsARootItCannotInspect() async throws {
    defer { removeRoot() }
    try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: root)

    await #expect(throws: CocoaError.self) {
      try await store.removeMarkedContainers()
    }
  }

  @Test
  func aFailingHookKeepsTheContainerMarked() async throws {
    defer { removeRoot() }
    let location = try store.create()
    try store.markAsRemoval(location.id)
    struct HookFailure: Swift.Error {}

    let failures = try await store.removeMarkedContainers(beforeRemoving: { _ in throw HookFailure() })

    #expect(failures[location.id] is HookFailure)
    #expect(FileManager.default.fileExists(atPath: location.directory.path))

    let retryFailures = try await store.removeMarkedContainers()

    #expect(retryFailures.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: location.directory.path))
  }

  @Test
  func removalLeavesExceptedContainersMarked() async throws {
    defer { removeRoot() }
    let target = try store.create()
    let other = try store.create()
    try store.markAsRemoval(target.id)
    try store.markAsRemoval(other.id)
    let hooked = HookRecorder()

    try await store.removeMarkedContainers(except: [other.id], beforeRemoving: { id in hooked.append(id) })

    #expect(hooked.ids == [target.id])
    #expect(!FileManager.default.fileExists(atPath: target.directory.path))
    #expect(FileManager.default.fileExists(atPath: other.directory.path))
    #expect(try store.list().isEmpty)
  }

  private func removeRoot() {
    try? FileManager.default.removeItem(at: root)
  }

}

private final class HookRecorder: @unchecked Sendable {

  private let lock = NSLock()
  private var recorded: [ContainerID] = []

  var ids: [ContainerID] {
    lock.withLock { recorded }
  }

  func append(_ id: ContainerID) {
    lock.withLock { recorded.append(id) }
  }

}

private extension PersistentContainerStore {
  func markAsRemoval(_ id: ContainerID) throws {
    try writeMetadata(.init(createdAt: Date(), configuration: "test", state: .pendingRemoval), for: id)
  }
}
