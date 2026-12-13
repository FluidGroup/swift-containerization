# swift-containerization

Run several copies of an app's body side by side, each with its own configuration and storage, and end any of them cleanly. Logging out replaces the whole container, so the next login starts from nothing the previous one left behind.

`ContainerRuntime` gives each container a private directory, builds an app-defined instance for it, shares that instance across scenes, and owns its work. Retirement stops the work and hides the container; `bootstrap()` at the next launch erases its directory, preferences domain, and Keychain items. Erase in `shutdown()` whatever must not stay on the device until then. Store Keychain items as generic passwords whose service is `containerContext.resourceName`.

Work started with `containerContext.task` runs on [swift-concurrency-task-manager](https://github.com/VergeGroup/swift-concurrency-task-manager). Pass `key` and `mode` to control overlapping work, such as `task(key: "refresh", mode: .dropIfBusy)`. Retirement cancels all of it and waits for it to finish.

## Usage

```swift
import Containerization

/// The root of one session's context tree. Its initializer takes whatever the app needs.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable {
    let environment: Environment
  }

  private let services: SessionServices

  init(services: SessionServices) {
    self.services = services
  }

  /// Runs before the session is shown. Throwing fails the start, and the runtime calls `shutdown()`.
  func start() async throws {
    try await services.restoreAccount()
  }

}

/// Built from the container's context, so its storage and work end with the container.
@MainActor
final class SessionServices {

  private let containerContext: ContainerContext<SessionUIContext.Configuration>

  init(containerContext: ContainerContext<SessionUIContext.Configuration>) {
    self.containerContext = containerContext
  }

  func refresh() {
    containerContext.task(key: "refresh", mode: .dropIfBusy) { [self] in
      let profile = try await fetchProfile()
      containerContext.ifActive {
        // Store the profile only if the session is still alive.
      }
    }
  }

}

let runtime = ContainerRuntime(
  rootDirectory: .applicationSupport("Sessions"),
  namespace: "com.example.app"
) { context in
  SessionUIContext(services: SessionServices(containerContext: context))
}

try await runtime.bootstrap()  // at launch
let entry = try await runtime.create(.init(environment: .production))
let session = try await runtime.instance(for: entry.id)  // the shared instance, from any scene
let next = try await runtime.replace(entry.id)           // logout
try await runtime.retire(next.id)                        // remove for good
```

The closure passed to `ContainerRuntime` builds every instance: for a new container, for one restored after a relaunch, and for a replacement. Capture what all containers share in it. `Entry.configuration` is readable before the instance is built. A stored container whose configuration no longer decodes stays on disk, and `bootstrap()` reports it as unreadable. A runtime holds one instance type; use another runtime, with its own namespace and directory, for another kind.

## Demo

`Development/` holds an iPhone, iPad, and Mac app. Select a saved container in the sidebar or create one for an environment. The detail pane shows the selected session. On compact screens, use Back to return to the list. Each window has its own selection. Use a row’s context menu to end a container or open it in a new window on supported devices.

Use **Check In Now** to save a timestamp in the selected container’s SwiftData store. Switch containers to see their separate histories, or reopen a saved container to see its previous check-ins.

```bash
cd Development && mise x -- tuist generate
```
