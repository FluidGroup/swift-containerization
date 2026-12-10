import Containerization
import Foundation
import Observation

enum DemoEnvironment: String, Codable, CaseIterable {
  case production
  case staging
}

/// The root of one session's context tree, and the instance the runtime builds per container.
///
/// The container comes first: its context provides the storage, and the services are built from it.
/// Two sessions never see each other's data, even for the same account.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: DemoEnvironment
  }

  enum Authentication {
    case signedOut
    case signingIn(account: String)
    case signedIn(account: String)
  }

  let containerContext: ContainerContext<Configuration>
  private let services: SessionServices

  private(set) var authentication: Authentication
  private(set) var count: Int

  var memo: String {
    didSet {
      services.saveMemo(memo)
    }
  }

  init(containerContext: ContainerContext<Configuration>) {
    let services = SessionServices(containerContext: containerContext)
    self.containerContext = containerContext
    self.services = services
    self.count = services.count
    self.memo = services.memo

    if let account = services.account {
      self.authentication = .signedIn(account: account)
    } else {
      self.authentication = .signedOut
    }
  }

  func increment() {
    count += 1
    services.count = count
  }

  /// If the session retires before sign-in finishes, the task is cancelled and its result is rejected.
  func signIn(as account: String) {
    guard case .signedOut = authentication else {
      return
    }
    authentication = .signingIn(account: account)

    containerContext.task { [weak self, services] in
      guard let account = try? await services.authenticate(as: account) else {
        return
      }
      await self?.finishSignIn(as: account)
    }
  }

  private func finishSignIn(as account: String) {
    containerContext.ifActive {
      guard case .signingIn(account) = authentication else {
        return
      }
      authentication = .signedIn(account: account)
      services.account = account
    }
  }

}

/// Stores and operations of one session, built from its container's context.
@MainActor
final class SessionServices {

  private let containerContext: ContainerContext<SessionUIContext.Configuration>

  init(containerContext: ContainerContext<SessionUIContext.Configuration>) {
    self.containerContext = containerContext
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

  /// Simulates a slow server call.
  func authenticate(as account: String) async throws -> String {
    try await Task.sleep(for: .seconds(2))
    return account
  }

  private var memoURL: URL {
    containerContext.directory.appending(path: "memo.txt")
  }

}
