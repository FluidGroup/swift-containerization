import ContainerRuntime
import Foundation
import Observation

enum DemoEnvironment: String, Codable, CaseIterable {
  case production
  case staging
}

/// One copy of the app's body. Everything it stores lives in its container,
/// so two sessions never see each other's data, even for the same account.
@MainActor
@Observable
final class Session: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: DemoEnvironment
  }

  enum Authentication {
    case signedOut
    case signingIn(account: String)
    case signedIn(account: String)
  }

  let scope: ContainerScope<Configuration>
  private(set) var authentication: Authentication
  private(set) var count: Int

  var memo: String {
    didSet {
      try? Data(memo.utf8).write(to: memoURL, options: .atomic)
    }
  }

  private var memoURL: URL {
    scope.directory.appending(path: "memo.txt")
  }

  init(scope: ContainerScope<Configuration>) async throws {
    self.scope = scope
    self.count = scope.defaults.integer(forKey: "count")
    self.memo = (try? String(contentsOf: scope.directory.appending(path: "memo.txt"), encoding: .utf8)) ?? ""

    if let account = scope.defaults.string(forKey: "account") {
      self.authentication = .signedIn(account: account)
    } else {
      self.authentication = .signedOut
    }
  }

  func increment() {
    count += 1
    scope.defaults.set(count, forKey: "count")
  }

  /// Simulates a slow sign-in. If the session retires first, the task is cancelled
  /// and its result is rejected.
  func signIn(as account: String) {
    guard case .signedOut = authentication else {
      return
    }
    authentication = .signingIn(account: account)

    scope.task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      await self?.finishSignIn(as: account)
    }
  }

  private func finishSignIn(as account: String) {
    scope.ifActive {
      guard case .signingIn(account) = authentication else {
        return
      }
      authentication = .signedIn(account: account)
      scope.defaults.set(account, forKey: "account")
    }
  }

}
