# swift-containerization

Run several copies of an app's body side by side, each with its own configuration and storage. Logging out replaces the whole container, so the next login gets a fresh directory and UserDefaults suite.

`ContainerRuntime` builds an app-defined instance for each container and shares it across scenes. Use `containerContext.directory` for files and `containerContext.defaults` for settings. The suite name is `containerContext.resourceName`, formatted as `<namespace>+<container ID>`.

Retirement shuts the instance down and removes the entry once shutdown succeeds. At the next launch, `bootstrap()` clears the settings and removes the directory for each container marked for removal. Your app handles storage outside the directory and defaults suite, including Keychain items.

The runtime doesn't track the app's tasks. If async work must end before the container does, [keep the tasks and wait for them in `shutdown()`](#waiting-for-async-work-in-shutdown).

## Usage

```swift
import Containerization

/// The root of one session's context tree. Its initializer takes whatever the app needs.
@MainActor
@Observable
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {
    let environment: Environment
  }

  private let services: SessionServices

  init(services: SessionServices) {
    self.services = services
  }

  /// Runs before the session is shown. A failed start skips `shutdown()`.
  func start() async throws {
    try await services.restoreAccount()
  }

  func saveChanges() async throws {
    try await services.saveChanges()
  }

  /// Runs after retirement commits or if a new container could not be saved.
  func shutdown() async throws {
    try await services.eraseCredentialsIfPresent()
  }

}

/// Built from the container's context, so its storage ends with the container.
@MainActor
final class SessionServices {

  private let containerContext: ContainerContext<SessionUIContext.Configuration>

  init(containerContext: ContainerContext<SessionUIContext.Configuration>) {
    self.containerContext = containerContext
  }

  func storeProfile(_ profile: Profile) {
    containerContext.ifActive {
      // Store the profile only if the session is still alive.
    }
  }

}

let runtime = ContainerRuntime(
  rootDirectory: .applicationSupport("Sessions"),
  namespace: "com.example.app",
  beforeRemoving: { id, _ in
    try await credentials.eraseIfPresent(for: id)
  }
) { context in
  SessionUIContext(services: SessionServices(containerContext: context))
}

try await runtime.bootstrap()
let entry = try await runtime.create(.init(environment: .production))
let session = try await runtime.instance(for: entry.id)  // the shared instance, from any scene
try await session.saveChanges()                          // stop here if saving fails
let next = try await runtime.replace(entry.id)           // logout
try await runtime.retire(next.id)                        // remove for good
```

The trailing closure passed to `ContainerRuntime` builds every instance: for a new container, for one restored after a relaunch, and for a replacement. Capture what all containers share in it. `Entry.configuration` is readable before the instance is built. A stored container whose configuration no longer decodes stays on disk, and `bootstrap()` reports it as unreadable. A runtime holds one instance type; use another runtime, with its own namespace and directory, for another kind.

Use `context.origin` in the factory to decide when to initialize app-owned storage. A fresh container from `create` or `replace` has origin `.created`. Reopening a retained container after `bootstrap` gives `.restored`, including on a retry after a failed start. This lets the factory report missing data on restore instead of silently creating a new account.

## Waiting for async work in shutdown

The runtime awaits `shutdown()` before it removes the entry or, in `replace(_:)`, starts the successor. It doesn't know about tasks the app started. To end async work together with the container, keep its `Task`, then cancel it and wait for it in `shutdown()`.

```swift
@MainActor
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {}

  private let containerContext: ContainerContext<Configuration>
  private var refreshTask: Task<Void, any Error>?

  init(containerContext: ContainerContext<Configuration>) {
    self.containerContext = containerContext
  }

  func refresh() {
    guard containerContext.phase == .active, refreshTask == nil else { return }
    refreshTask = Task {
      defer { refreshTask = nil }
      try await fetchProfile()
    }
  }

  func shutdown() async throws {
    refreshTask?.cancel()
    _ = await refreshTask?.result
    // No refresh is running from here on. Erase credentials and other storage.
  }

}
```

- Check `phase` before starting work, so nothing new starts once retirement begins.
- Cancellation is cooperative. Waiting for the result is what guarantees that the work has ended.
- Use `containerContext.ifActive` where a late result would commit to shared state.
- A failed `start()` skips `shutdown()`. Cancel and await its tasks before throwing.

### Managing several tasks

With more than a few tasks, a library can keep them for you. [swift-task-board](https://github.com/VergeGroup/swift-task-board) groups work by key, controls overlapping submissions, and cancels and awaits everything at once. Add it to your app's dependencies. This package doesn't depend on it.

```swift
import TaskBoard

@MainActor
final class SessionUIContext: ContainerInstance {

  struct Configuration: Codable, Sendable, Equatable {}

  private let containerContext: ContainerContext<Configuration>
  private let tasks = TaskBoard()

  init(containerContext: ContainerContext<Configuration>) {
    self.containerContext = containerContext
  }

  func refresh() {
    guard containerContext.phase == .active else { return }
    tasks.task(key: "refresh", mode: .discardIfBusy) {
      try await fetchProfile()
    }
  }

  func shutdown() async throws {
    tasks.cancelAll()
    await tasks.waitForAll()
    // Erase credentials and other storage.
  }

}
```

## Persistent state

Each container has its own directory. Keep app files inside `context.directory` (`Data/`). The runtime owns the parent directory and commits changes to `container.json` with an atomic write.

| On disk | What happens at launch |
| --- | --- |
| A UUID directory containing only `Data/` | The runtime treats it as an unfinished creation and cleans it up once it can acquire exclusive access. |
| `container.json` with `state: "active"` | Restore the configuration and creation date. Build the instance on demand. |
| `container.json` with `state: "pendingRemoval"` | Run cleanup and delete storage without starting the instance. |

Creation writes `active` only after `start()` returns. If saving fails, the runtime calls `shutdown()` before throwing the save error. If shutdown also fails, the caller receives the shutdown error and the entry stays in `.shutdownFailed` for retry.

Keep `container.json` intact. Removing it from a normal container makes that container indistinguishable from an unfinished creation. A malformed record, an unknown state or an unreadable active configuration stays on disk and appears in `unreadable`.

## Sharing a root across processes

Runtimes with the same root, namespace and configuration format can open the same container concurrently. Each runtime holds a shared directory lock while starting and running its instance. Keep the runtime alive while using its instances. The app coordinates concurrent writes to its own files and settings.

Retirement and replacement require exclusive access. If another runtime is using the container, the call throws `ContainerRuntimeError.inUse(id)` before closing the context. Retry after the other runtime exits. A failed shutdown keeps exclusive access until retry succeeds or the runtime is released.

Bootstrap skips active creations and containers undergoing retirement or cleanup. Cleanup holds exclusive access through the app callback and file deletion. All processes sharing the root must participate in this locking protocol.

Call `try await runtime.refresh()` when presenting the container list. It discovers new containers, drops retired or deleted idle entries and keeps the same objects for retained entries. It never starts instances, deletes storage or invokes `beforeRemoving`. Inspect the returned report’s `unreadable` dictionary for individual failures. Only `bootstrap()` performs cleanup before reconciling the list.

## Retirement and retry

Finish any work that can veto logout, such as saving edits, before calling `retire(_:)` or `replace(_:)`. Call them from outside any task that `shutdown()` waits for. The runtime closes the context, then atomically changes the state to `pendingRemoval` in `container.json`. Only then does it call `shutdown()` on a running instance, which can [wait for the app’s async work](#waiting-for-async-work-in-shutdown).

Use `try await runtime.replace(id)` to keep the original configuration. Pass `try await runtime.replace(id, configuration: next)` when the successor needs different settings or a fresh application-defined identity. Both forms finish retirement first. If starting the successor fails, the original stays retired and the caller can retry creation with `create`.

Overlapping replacements of the same ID share one entry or error when the requested configurations compare equal. `replace(id)` requests the original configuration, even after the original entry disappears while the successor starts. A call requesting a different configuration throws `ContainerRuntime<SessionUIContext>.ReplacementConflict`.

After a successful replacement, a later call with the old ID throws `notFound`. Other IDs and direct calls to `create` proceed independently. Never await the same replacement from its own `shutdown()` or `start()`.

Cancelling the initiating caller follows the retirement rules below. Cancelling another caller leaves the shared operation running and that caller still receives its result.

| Outcome | `ContainerContext.phase` | What the app can do |
| --- | --- | --- |
| Cancelled before commit, or the metadata write failed | `.active` for a running instance | Continue using the same instance. |
| `shutdown()` threw, including `CancellationError` | `.shutdownFailed` | Retry `retire(_:)` or `replace(_:)`. Only `shutdown()` runs again on the same instance. |
| `shutdown()` returned successfully | `.closed` | The entry is gone. A successful `replace(_:)` returns a fresh entry. |

The context is `.closing` during each attempt. Concurrent calls to `retire(_:)` share one attempt. Cancelling the initiating task cancels that attempt, but once the write succeeds the container can never reopen.

After a shutdown failure, `entry.phase` is `.shutdownFailed(error)`. The runtime keeps the entry for retry, `entry.instance` is `nil`, and `instance(for:)` throws `ContainerRuntimeError.shutdownFailed`. `ifActive` returns `nil` without running its closure. The next launch skips restoration and cleans up the retired container without rebuilding the instance.

A failed `start()` closes its context without calling `shutdown()`. Cancel and await any tasks it started, and unwind other partial setup, before throwing. The runtime discards a new container. A restored entry stays available for another build with a fresh context.

## Cleaning up app-owned storage

Erase credentials in `shutdown()` and pass the same idempotent cleanup to the runtime initializer as `beforeRemoving`. This covers an interruption between committing retirement and shutdown. The closure receives the ID and its `resourceName` before the runtime clears the UserDefaults suite and deletes the directory. Apps with no external storage can omit the handler.

The app can own one runtime and await `bootstrap()` before presenting its content. In the demo, each window asks the same app context to bootstrap. Overlapping calls on that runtime share a single attempt and receive the same report or thrown error. A later call retries marked removals with the same handler and skips entries already loaded.

Cleanup runs in the initiating task and can respond to cancellation by throwing. Cancelling a waiting caller leaves it waiting for the same result. Avoid awaiting the runtime's own bootstrap from inside cleanup.

Use `runtime.resourceName(for: id)` to get the same key for an idle entry. The lookup only uses the runtime namespace and the ID, so it works even when the configuration cannot be read.

If the closure throws, the runtime keeps the container marked with its settings and files intact. The returned `BootstrapReport.removalFailures[id]` contains the error. Bootstrap continues processing other containers and skips restoration of the failed container.

Make cleanup safe to repeat. An unfinished creation may never have saved credentials, and a previous attempt may have erased them before file deletion failed. The closure receives the ID even when the configuration is unreadable. Containers used by this runtime wait for the next launch.

The runtime clears the keys and values with [`removePersistentDomain(forName:)`](https://developer.apple.com/documentation/foundation/userdefaults/removepersistentdomain%28forname%3A%29). The OS manages the [UserDefaults files](https://developer.apple.com/documentation/foundation/userdefaults) and may keep an empty preferences file.

During deletion, the runtime keeps the pending record until all other files are gone. If the app exits after deleting the record, `bootstrap()` removes the empty UUID directory on the next launch without repeating app cleanup.

## Upgrading from 0.5.0

Existing records without a `state` field are active. An empty legacy `preparing` or `.removal-marker` file takes precedence and schedules cleanup even if the record is unreadable. New writes use only `container.json`.

Upgrade all processes sharing a root together. Older versions ignore `state` and can reopen a container pending removal. Avoid downgrading while pending removals exist.

`ContainerContext.task(key:mode:_:)` is gone, along with the dependency on swift-concurrency-task-manager. Manage tasks in the app instead, as described in [Waiting for async work in shutdown](#waiting-for-async-work-in-shutdown).

- Cancel the work and wait for it in `shutdown()`. The runtime used to do this before committing retirement. `shutdown()` runs after the commit, so finish anything that can veto retirement before calling `retire(_:)` or `replace(_:)`.
- Do the same before throwing from `start()`, because a failed start skips `shutdown()`.
- Check `containerContext.phase == .active` before starting work. `task` used to return `nil` for an inactive context.
- Finish the app’s tasks before reopening or tearing down `TemporaryContainerStorage`. It no longer waits for them.
- If your app imports `ConcurrencyTaskManager` itself, add the package to its own dependencies.

## Upgrading from 0.2.0

Move the closure from `bootstrap(beforeRemoving:)` to the `beforeRemoving` argument of `ContainerRuntime.init` and call `bootstrap()`. The runtime retains the closure and supplies both the container ID and its resource name. Use the supplied name to avoid capturing the runtime. If cleanup only needs the ID, use `{ id, _ in … }`.

`ContainerInstance.Configuration` now requires `Equatable`. Add the conformance to existing configurations. Include every value that distinguishes two successors, especially account and storage identifiers. Callers that generate a fresh identity for each request will ask for different successors.

## Upgrading from 0.1.0

Existing nonthrowing `shutdown()` implementations still conform. Code that calls the protocol method directly now needs `try`. Move any saves that can abort retirement out of `shutdown()` and into the caller. Handle `.shutdownFailed` in exhaustive switches over `Entry.Phase`, `ContainerContext.Phase` and `ContainerRuntimeError`.

Remove the `keychainAccessGroup` argument and any reads of `BootstrapReport.orphanFailures`. The runtime no longer scans for orphaned preferences or accesses the Keychain. If you relied on automatic credential removal, handle it in your app, including credentials left by earlier versions.

## Temporary storage for tests and previews

`TemporaryContainerStorage` gives each test or preview its own temporary directory and preferences namespace. Keep the fixture alive across launches. Release the runtime before opening the next one or calling `tearDown()`. Both operations close the previous launch's contexts. Finish the app's own tasks first. Reopening keeps retained data and skips `shutdown()`, so the next runtime can simulate a relaunch.

```swift
@MainActor
@Test
func relaunch() async throws {
  let storage = try TemporaryContainerStorage()
  do {
    let id: ContainerID
    do {
      let first = try await storage.makeRuntime { TestSession(context: $0) }
      let entry = try await first.create(.init(environment: .staging))
      id = entry.id
      try #require(entry.instance).context.defaults.set(42, forKey: "count")
    }
    let second = try await storage.makeRuntime { TestSession(context: $0) }
    try await second.bootstrap()
    let restored = try await second.instance(for: id)
    #expect(restored.context.defaults.integer(forKey: "count") == 42)
  } catch {
    try await storage.tearDown()
    throw error
  }
  try await storage.tearDown()
}
```

Pass `beforeRemoving` to `storage.makeRuntime` to test cleanup on a simulated launch. The handler runs during `bootstrap()`. Teardown only removes the fixture's directory and the preferences suites used by its contexts.

For a preview, keep one fixture and runtime in the preview's state owner across view updates. When the preview ends, release the runtime and call `tearDown()`. A live runtime causes `makeRuntime` and `tearDown` to throw `.inUse`. Supply isolated credentials, networking and analytics through your factory.

## Demo

`Development/` holds an iPhone, iPad, and Mac app. Select a saved container in the sidebar or create one for an environment. The detail pane shows the selected session. On compact screens, use Back to return to the list. Each window has its own selection. Use a row’s context menu to end a container or open it in a new window on supported devices.

Use **Check In Now** to save a timestamp in the selected container’s SwiftData store. Switch containers to see their separate histories, or reopen a saved container to see its previous check-ins.

```bash
cd Development && mise x -- tuist generate
```
