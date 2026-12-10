# swift-containerization

Run several copies of an app's body side by side, each with its own configuration and storage, and end any of them cleanly. Logging out replaces the whole container, so the next login starts from nothing the previous one left behind.

The `Containerization` module has two layers:

- `PersistentContainerStore`: one private directory per `ContainerID`, with removal marked durably and finished at launch.
- `ContainerRuntime`: builds an app-defined instance per container, shares it across scenes, owns its work, and erases its directory, preferences domain, and Keychain items on retirement. Store Keychain items as generic passwords whose service is `containerContext.resourceName`.

Work started with `containerContext.task` runs on [swift-concurrency-task-manager](https://github.com/VergeGroup/swift-concurrency-task-manager). Pass `key` and `mode` to control overlapping work, such as `task(key: "refresh", mode: .dropIfBusy)`. Retirement cancels all of it and waits for it to finish.

## Usage

```swift
import Containerization

/// The root of one session's context tree. The container comes first; services are built from its context.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: Environment
  }

  let containerContext: ContainerContext<Configuration>
  private let services: SessionServices

  init(containerContext: ContainerContext<Configuration>) {
    self.containerContext = containerContext
    self.services = SessionServices(directory: containerContext.directory, defaults: containerContext.defaults)
  }

  /// Runs before the session is shown. Throwing fails the start, and the runtime calls `shutdown()`.
  func start() async throws {
    try await services.restoreAccount()
  }

  func signIn() {
    containerContext.task { [weak self, services] in
      let account = try? await services.signIn()
      self?.containerContext.ifActive {
        // Commit only if the session is still alive.
      }
    }
  }

}

let runtime = ContainerRuntime(
  store: .init(rootDirectory: .applicationSupportDirectory.appending(path: "Sessions")),
  namespace: "com.example.app"
) { context in
  SessionUIContext(containerContext: context)
}

try await runtime.bootstrap()  // at launch
let session = try await runtime.create(.init(environment: .production))
let same = try await runtime.instance(for: session.containerContext.id)  // from another scene
let next = try await runtime.replace(session.containerContext.id)        // logout
try await runtime.retire(next.containerContext.id)                       // remove for good
```

The closure passed to `ContainerRuntime` builds every instance: for a new container, for one restored after a relaunch, and for a replacement. Capture what all containers share in it. `Entry.configuration` is readable before the instance is built. A stored container whose configuration no longer decodes stays on disk, and `bootstrap()` reports it as unreadable. A runtime holds one instance type; use another runtime, with its own namespace and directory, for another kind.

## Demo

`Development/` holds an iPhone, iPad, and Mac app. A window with nothing selected shows the container picker: open or end a saved container, or create one for an environment. The toolbar menu switches containers or returns to the picker, and each window can show a different container.

```bash
cd Development && mise x -- tuist generate
```
