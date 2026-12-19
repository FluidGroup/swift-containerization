import Containerization
import Foundation
import Testing

@MainActor
struct TemporaryContainerStorageTests {

  @Test
  func reopeningPreservesFilesAndPreferences() async throws {
    let storage = try TemporaryContainerStorage()
    let first: ContainerContext<String>
    do {
      let runtime = try await storage.makeRuntime(makeInstance: Session.init)
      let entry = try await runtime.create("first")
      first = try #require(entry.instance).context
      first.defaults.set(42, forKey: "count")
      try Data([1]).write(to: first.directory.appending(path: "file"))
    }

    do {
      let runtime = try await storage.makeRuntime(makeInstance: Session.init)
      try await runtime.bootstrap()
      let restored = try await runtime.instance(for: first.id).context
      #expect(first.phase == .closed)
      #expect(restored.origin == .restored)
      #expect(restored.directory == first.directory)
      #expect(restored.defaults.integer(forKey: "count") == 42)
      #expect(try Data(contentsOf: restored.directory.appending(path: "file")) == Data([1]))
    }

    try await storage.tearDown()
    try await storage.tearDown()
    #expect(!FileManager.default.fileExists(atPath: first.directory.path))
    #expect(first.defaults.object(forKey: "count") == nil)
    await #expect(throws: TemporaryContainerStorage.Error.removed) {
      try await storage.makeRuntime(makeInstance: Session.init)
    }
  }

  @Test
  func reopenedRuntimeUsesItsConfiguredCleanupBeforeRemovingStorage() async throws {
    let storage = try TemporaryContainerStorage()
    let retired: ContainerContext<String>
    do {
      let runtime = try await storage.makeRuntime(makeInstance: Session.init)
      let entry = try await runtime.create("first")
      retired = try #require(entry.instance).context
      retired.defaults.set(42, forKey: "count")
      try await runtime.retire(entry.id)
    }

    do {
      let runtime = try await storage.makeRuntime(
        beforeRemoving: { [expectedID = retired.id, expectedName = retired.resourceName] id, resourceName in
          #expect(id == expectedID)
          #expect(resourceName == expectedName)
          throw Session.Failure()
        },
        makeInstance: Session.init
      )
      let report = try await runtime.bootstrap()
      #expect(report.removalFailures[retired.id] is Session.Failure)
      #expect(retired.defaults.integer(forKey: "count") == 42)
      #expect(FileManager.default.fileExists(atPath: retired.directory.path))
    }
    try await storage.tearDown()
    #expect(retired.defaults.object(forKey: "count") == nil)
  }

  @Test
  func aLiveRuntimeExcludesOtherOwnersAndTeardown() async throws {
    let storage = try TemporaryContainerStorage()
    do {
      let runtime = try await storage.makeRuntime(makeInstance: Session.init)
      await #expect(throws: TemporaryContainerStorage.Error.inUse) {
        try await storage.makeRuntime(makeInstance: Session.init)
      }
      await #expect(throws: TemporaryContainerStorage.Error.inUse) {
        try await storage.tearDown()
      }
      _ = try await runtime.create("still available")
    }
    try await storage.tearDown()
  }

  @Test
  func teardownWaitsForWorkAndPreventsReentry() async throws {
    let storage = try TemporaryContainerStorage()
    let context: ContainerContext<String>
    var resume: CheckedContinuation<Void, Never>?
    do {
      let runtime = try await storage.makeRuntime(makeInstance: Session.init)
      let entry = try await runtime.create("first")
      context = try #require(entry.instance).context
      context.task {
        await withCheckedContinuation { resume = $0 }
        #expect(Task.isCancelled)
      }
      while resume == nil {
        await Task.yield()
      }
    }

    let teardown = Task { try await storage.tearDown() }
    while context.phase == .active {
      await Task.yield()
    }
    #expect(context.phase == .closing)
    #expect(FileManager.default.fileExists(atPath: context.directory.path))
    await #expect(throws: TemporaryContainerStorage.Error.inUse) {
      try await storage.makeRuntime(makeInstance: Session.init)
    }
    await #expect(throws: TemporaryContainerStorage.Error.inUse) {
      try await storage.tearDown()
    }
    resume?.resume()
    try await teardown.value
    #expect(context.phase == .closed)
    #expect(!FileManager.default.fileExists(atPath: context.directory.path))
  }

  @Test(arguments: [true, false])
  func teardownCleansUpFailedBuilds(failInFactory: Bool) async throws {
    let storage = try TemporaryContainerStorage()
    var failed: ContainerContext<String>?
    do {
      let runtime: ContainerRuntime<Session> = try await storage.makeRuntime { context in
        failed = context
        context.defaults.set(42, forKey: "count")
        if failInFactory { throw Session.Failure() }
        return Session(context: context)
      }
      await #expect(throws: Session.Failure.self) {
        try await runtime.create("fail")
      }
    }
    let context = try #require(failed)
    #expect(context.defaults.integer(forKey: "count") == 42)
    try await storage.tearDown()
    #expect(context.defaults.object(forKey: "count") == nil)
    #expect(!FileManager.default.fileExists(atPath: context.directory.path))
  }

  @Test
  func teardownLeavesOtherFixturesAndApplicationStorageUntouched() async throws {
    let applicationRoot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: applicationRoot) }
    let application = ContainerRuntime(
      rootDirectory: .init(url: applicationRoot),
      namespace: "application.\(UUID().uuidString)",
      makeInstance: Session.init
    )
    let entry = try await application.create("persistent")
    let persistent = try #require(entry.instance).context
    defer { persistent.defaults.removePersistentDomain(forName: persistent.resourceName) }
    persistent.defaults.set(1, forKey: "count")

    let first = try TemporaryContainerStorage()
    let second = try TemporaryContainerStorage()
    do {
      let runtime = try await second.makeRuntime(makeInstance: Session.init)
      let entry = try await runtime.create("second")
      let other = try #require(entry.instance).context
      other.defaults.set(2, forKey: "count")
      do {
        let owner = try await first.makeRuntime(makeInstance: Session.init)
        #expect(owner.resourceName(for: other.id) != other.resourceName)
        let entry = try await owner.create("first")
        try #require(entry.instance).context.defaults.set(3, forKey: "count")
      }
      try await first.tearDown()
      #expect(other.defaults.integer(forKey: "count") == 2)
      #expect(FileManager.default.fileExists(atPath: other.directory.path))
      #expect(persistent.defaults.integer(forKey: "count") == 1)
      #expect(FileManager.default.fileExists(atPath: persistent.directory.path))
    }
    try await second.tearDown()
  }

  @MainActor
  private final class Session: ContainerInstance {
    typealias Configuration = String
    struct Failure: Error {}
    let context: ContainerContext<String>

    init(context: ContainerContext<String>) {
      self.context = context
    }

    func start() async throws {
      if context.configuration == "fail" {
        throw Failure()
      }
    }
  }

}
