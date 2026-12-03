# swift-containerization

Run several copies of an app's body side by side, each with its own configuration and storage, and end any of them cleanly. Logging out replaces the whole container, so the next login starts from nothing the previous one left behind.

- **Containerization**: one private directory per `ContainerID`, with removal marked durably and finished at launch.
- **ContainerRuntime**: builds an app-defined instance per container, shares it across scenes, owns its work, and erases its directory, preferences domain, and Keychain items on retirement.

## Usage

```swift
import ContainerRuntime

@MainActor
@Observable
final class Session: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: Environment
  }

  let scope: ContainerScope<Configuration>

  init(scope: ContainerScope<Configuration>) async throws {
    self.scope = scope
    // Build API clients and stores from scope.configuration, scope.directory, scope.defaults.
  }

  func signIn() {
    scope.task { [weak self] in
      let token = try? await api.signIn()
      await self?.scope.ifActive {
        // Commit only if the session is still alive.
      }
    }
  }

}

let runtime = ContainerRuntime<Session>(
  store: .init(rootDirectory: .applicationSupportDirectory.appending(path: "Sessions")),
  namespace: "com.example.app",
  resources: [UserDefaultsResource(), KeychainResource()]
)

try await runtime.bootstrap()                                 // at launch
let session = try await runtime.create(.init(environment: .production))
let same = try await runtime.instance(for: session.scope.id)  // from another scene
let next = try await runtime.replace(session.scope.id)        // logout
try await runtime.retire(next.scope.id)                       // remove for good
```

Nested lifetimes, such as a credential slot inside a session, use `scope.children("slots")`.

## Demo

`Development/` holds an iPhone and iPad app with several sessions, sign-in and logout, and one session per window.

```bash
cd Development && mise x -- tuist generate
```
