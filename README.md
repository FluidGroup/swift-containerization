# swift-containerization

Run several copies of an app's body side by side, each with its own configuration and storage, and end any of them cleanly. Logging out replaces the whole container, so the next login starts from nothing the previous one left behind.

The `Containerization` module has two layers:

- `PersistentContainerStore`: one private directory per `ContainerID`, with removal marked durably and finished at launch.
- `ContainerRuntime`: builds an app-defined instance per container, shares it across scenes, owns its work, and erases its directory, preferences domain, and Keychain items on retirement. Store Keychain items as generic passwords whose service is `scope.resourceName`.

## Usage

```swift
import Containerization

/// The root of one session's context tree. The container comes first; services are built from its scope.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: Environment
  }

  let scope: ContainerScope<Configuration>
  private let services: SessionServices

  init(scope: ContainerScope<Configuration>) throws {
    self.scope = scope
    self.services = SessionServices(directory: scope.directory, defaults: scope.defaults)
  }

  /// Runs before the session is shown. Throwing fails the start, and the runtime calls `shutdown()`.
  func start() async throws {
    try await services.restoreAccount()
  }

  func signIn() {
    scope.task { [weak self, services] in
      let account = try? await services.signIn()
      await self?.scope.ifActive {
        // Commit only if the session is still alive.
      }
    }
  }

}

let runtime = ContainerRuntime(
  store: .init(rootDirectory: .applicationSupportDirectory.appending(path: "Sessions")),
  namespace: "com.example.app"
)

try await runtime.bootstrap()  // at launch
let session = try await runtime.create(SessionUIContext.self, configuration: .init(environment: .production))
let same = try await runtime.instance(SessionUIContext.self, for: session.scope.id)  // from another scene
let next = try await runtime.replace(SessionUIContext.self, for: session.scope.id)   // logout
try await runtime.retire(next.scope.id)                                              // remove for good
```

The runtime is not generic: `create`, `instance` and `replace` take the instance type, and a container opens as that type when its stored configuration decodes as the type's `Configuration`. `Entry.configuration(as:)` reads the configuration before the instance is built. Keep one instance type per runtime; use another runtime, with its own namespace and directory, for another kind.

Nested lifetimes, such as a credential slot inside a session, use `scope.children("slots")`.

## Demo

`Development/` holds an iPhone, iPad, and Mac app. A window with nothing selected shows the container picker: open or end a saved container, or create one for an environment. The toolbar menu switches containers or returns to the picker, and each window can show a different container.

```bash
cd Development && mise x -- tuist generate
```
