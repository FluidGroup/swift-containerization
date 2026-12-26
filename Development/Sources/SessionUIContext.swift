import Containerization
import Foundation
import Observation
import SwiftData

@Model
final class SessionCheckIn {
  var date: Date

  init(date: Date) {
    self.date = date
  }
}

enum DemoEnvironment: String, Codable, CaseIterable {
  case production
  case staging
}

/// The root of one session's context tree, and the instance the runtime builds per container.
///
/// It knows only its services. The runtime's factory builds those from the container's context.
/// Two sessions never see each other's data, even for the same account.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {
    let environment: DemoEnvironment
  }

  enum Authentication {
    case signedOut
    case signingIn(account: String)
    case signedIn(account: String)
  }

  private let services: SessionServices

  var modelContainer: ModelContainer { services.modelContainer }

  private(set) var authentication: Authentication
  private(set) var count: Int

  var memo: String {
    didSet {
      services.saveMemo(memo)
    }
  }

  init(services: SessionServices) {
    self.services = services
    self.count = services.count
    self.memo = services.memo

    if let account = services.account {
      self.authentication = .signedIn(account: account)
    } else {
      self.authentication = .signedOut
    }
  }

  func saveChanges() throws {
    if modelContainer.mainContext.hasChanges {
      try modelContainer.mainContext.save()
    }
  }

  func shutdown() async throws {
    await services.cancelSignIn()
    services.account = nil
  }

  func increment() {
    count += 1
    services.count = count
  }

  func signIn(as account: String) {
    guard case .signedOut = authentication else {
      return
    }
    authentication = .signingIn(account: account)

    Task { [weak self, services] in
      do {
        try await services.signIn(as: account)
        self?.authentication = .signedIn(account: account)
      } catch {
        self?.authentication = .signedOut
      }
    }
  }

}

/// Stores and operations of one session, built from its container's context.
@MainActor
final class SessionServices {

  private let containerContext: ContainerContext<SessionUIContext.Configuration>

  let modelContainer: ModelContainer

  private var signInTask: Task<Void, any Error>?

  init(containerContext: ContainerContext<SessionUIContext.Configuration>) throws {
    self.containerContext = containerContext
    let store = ModelConfiguration(
      url: containerContext.directory.appending(path: "check-ins.store"),
      cloudKitDatabase: .none
    )
    self.modelContainer = try ModelContainer(for: SessionCheckIn.self, configurations: store)
  }

  var count: Int {
    get { containerContext.defaults.integer(forKey: "count") }
    set { containerContext.defaults.set(newValue, forKey: "count") }
  }

  var account: String? {
    get { containerContext.defaults.string(forKey: "account") }
    set { containerContext.defaults.set(newValue, forKey: "account") }
  }

  var memo: String {
    (try? String(contentsOf: memoURL, encoding: .utf8)) ?? ""
  }

  func saveMemo(_ memo: String) {
    try? Data(memo.utf8).write(to: memoURL, options: .atomic)
  }

  /// Signs in and stores the account.
  ///
  /// If the container retires first, nothing is stored and this throws `CancellationError`.
  func signIn(as account: String) async throws {
    guard containerContext.phase == .active else {
      throw CancellationError()
    }
    signInTask?.cancel()
    let task = Task {
      try await authenticate()
      guard containerContext.phase == .active else {
        throw CancellationError()
      }
      self.account = account
    }
    signInTask = task
    try await task.value
  }

  /// Retirement calls this before erasing the account, so a late sign-in cannot store it again.
  func cancelSignIn() async {
    signInTask?.cancel()
    _ = await signInTask?.result
    signInTask = nil
  }

  /// Simulates a slow server call.
  private func authenticate() async throws {
    try await Task.sleep(for: .seconds(2))
  }

  private var memoURL: URL {
    containerContext.directory.appending(path: "memo.txt")
  }

}
