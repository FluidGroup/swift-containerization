import Containerization
import SwiftUI

/// One window. Its selection is the window's own value, so each iPad or Mac window can show a different container.
///
/// With nothing selected, the window shows the container picker. The toolbar menu switches containers
/// or returns to the picker.
struct SceneRootView: View {

  let appContext: AppUIContext
  @Binding var selectedID: String?

  private var selectedEntry: ContainerRuntime.Entry? {
    guard let selectedID, let id = try? ContainerID(selectedID) else {
      return nil
    }
    return appContext.runtime.entry(for: id)
  }

  var body: some View {
    NavigationStack {
      Group {
        if !appContext.isReady {
          StatusForm(title: "Loading containers", detail: nil, showsProgress: true)
        } else if let selectedEntry {
          SessionView(runtime: appContext.runtime, entry: selectedEntry, selectedID: $selectedID)
            .id(selectedEntry.id)
            .toolbar {
              ContainersMenu(runtime: appContext.runtime, selectedID: $selectedID)
            }
        } else {
          ContainerSelectionView(runtime: appContext.runtime, selectedID: $selectedID)
        }
      }
    }
    .task {
      await appContext.bootstrap()
    }
  }

}

/// Lists retained containers to open or end, and creates a new one for a chosen environment.
private struct ContainerSelectionView: View {

  let runtime: ContainerRuntime
  @Binding var selectedID: String?

  @State private var environment: DemoEnvironment = .production
  @State private var isCreating = false
  @Environment(\.openWindow) private var openWindow
  @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

  var body: some View {
    Form {
      Section {
        if runtime.entries.isEmpty {
          Text("No containers yet. Create one below.")
            .foregroundStyle(.secondary)
        } else {
          ForEach(runtime.entries) { entry in
            HStack {
              SessionRow(entry: entry)
              Button("Open") {
                selectedID = entry.id.rawValue
              }
              .buttonStyle(.borderedProminent)
              Menu {
                if supportsMultipleWindows {
                  Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                    openWindow(value: entry.id.rawValue)
                  }
                }
                Button("End", systemImage: "trash", role: .destructive) {
                  Task {
                    try? await runtime.retire(entry.id)
                  }
                }
              } label: {
                Image(systemName: "ellipsis.circle")
              }
              .menuStyle(.button)
              .buttonStyle(.borderless)
              .fixedSize()
            }
          }
        }
      } header: {
        Text("Saved Containers")
      }

      Section {
        Picker("Environment", selection: $environment) {
          ForEach(DemoEnvironment.allCases, id: \.self) { environment in
            Text(environment.rawValue.capitalized).tag(environment)
          }
        }
        Button("Create Container") {
          create()
        }
        .disabled(isCreating)
      } header: {
        Text("New Container")
      } footer: {
        Text("Each container has its own directory, UserDefaults, and Keychain items. Sign in after opening it.")
      }
    }
    .formStyle(.grouped)
    .navigationTitle("Containers")
  }

  private func create() {
    isCreating = true
    Task {
      defer {
        isCreating = false
      }
      let context = try await runtime.create(SessionUIContext.self, configuration: .init(environment: environment))
      selectedID = context.scope.id.rawValue
    }
  }

}

/// Switches the window to another container, ends the shown one, or returns to the picker.
private struct ContainersMenu: View {

  let runtime: ContainerRuntime
  @Binding var selectedID: String?

  var body: some View {
    Menu("Containers", systemImage: "square.stack") {
      Button("Choose or Create Container…") {
        selectedID = nil
      }
      Divider()
      ForEach(runtime.entries) { entry in
        Button {
          selectedID = entry.id.rawValue
        } label: {
          Text(label(for: entry))
          if entry.id.rawValue == selectedID {
            Image(systemName: "checkmark")
          }
        }
        .disabled(entry.id.rawValue == selectedID)
      }
      if let selectedID, let id = try? ContainerID(selectedID) {
        Divider()
        Button("End This Container", role: .destructive) {
          self.selectedID = nil
          Task {
            try? await runtime.retire(id)
          }
        }
      }
    }
  }

  private func label(for entry: ContainerRuntime.Entry) -> String {
    let configuration = try? entry.configuration(as: SessionUIContext.Configuration.self)
    let environment = configuration?.environment.rawValue.capitalized ?? "Unknown"
    return "\(environment) · \(entry.id.rawValue.prefix(8))"
  }

}

private struct SessionView: View {

  let runtime: ContainerRuntime
  let entry: ContainerRuntime.Entry
  @Binding var selectedID: String?

  var body: some View {
    Group {
      switch entry.phase {
      case .idle, .starting:
        StatusForm(title: "Starting", detail: nil, showsProgress: true)
      case .running(let instance):
        if let context = instance as? SessionUIContext {
          SessionDetailView(runtime: runtime, context: context, selectedID: $selectedID)
        }
      case .failed(let error):
        StatusForm(title: "Failed to start", detail: String(describing: error), showsProgress: false)
      case .retiring:
        StatusForm(title: "Closing", detail: nil, showsProgress: true)
      }
    }
    .task {
      _ = try? await runtime.instance(SessionUIContext.self, for: entry.id)
    }
  }

}

private struct SessionDetailView: View {

  let runtime: ContainerRuntime
  @Bindable var context: SessionUIContext
  @Binding var selectedID: String?

  var body: some View {
    Form {
      Section("Container") {
        LabeledContent("Environment", value: context.scope.configuration.environment.rawValue)
        LabeledContent("ID", value: String(context.scope.id.rawValue.prefix(8)))
      }

      Section("Authentication") {
        switch context.authentication {
        case .signedOut:
          Button("Sign In as Taylor") {
            context.signIn(as: "Taylor")
          }
          Button("Sign In as Jordan") {
            context.signIn(as: "Jordan")
          }
        case .signingIn(let account):
          LabeledContent("Signing in as \(account)") {
            ProgressView()
          }
        case .signedIn(let account):
          LabeledContent("Signed in as", value: account)
        }
        Button("Log Out", role: .destructive) {
          logOut()
        }
      }

      Section("Stored in this container") {
        LabeledContent("Count (UserDefaults)", value: "\(context.count)")
        Button("Increment") {
          context.increment()
        }
        TextField("Memo (file)", text: $context.memo, axis: .vertical)
      }
    }
    .formStyle(.grouped)
    .navigationTitle(context.scope.configuration.environment.rawValue.capitalized)
  }

  /// Logout ends the whole container and starts a fresh one in the same environment.
  private func logOut() {
    let id = context.scope.id
    Task {
      let replacement = try await runtime.replace(SessionUIContext.self, for: id)
      if selectedID == id.rawValue {
        selectedID = replacement.scope.id.rawValue
      }
    }
  }

}

/// A one-row form for a state with nothing to edit, such as loading or a failed start.
private struct StatusForm: View {

  let title: String
  let detail: String?
  let showsProgress: Bool

  var body: some View {
    Form {
      Section {
        LabeledContent(title) {
          if showsProgress {
            ProgressView()
          }
        }
        if let detail {
          Text(detail)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
  }

}

private struct SessionRow: View {

  let entry: ContainerRuntime.Entry

  var body: some View {
    HStack {
      VStack(alignment: .leading) {
        Text(environment)
        Text(String(entry.id.rawValue.prefix(8)))
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
      }
      Spacer()
      Text(status)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private var environment: String {
    let configuration = try? entry.configuration(as: SessionUIContext.Configuration.self)
    return configuration?.environment.rawValue.capitalized ?? "Unknown"
  }

  private var status: String {
    switch entry.phase {
    case .idle:
      "Not started"
    case .starting:
      "Starting"
    case .running:
      switch entry.instance(as: SessionUIContext.self)?.authentication ?? .signedOut {
      case .signedOut:
        "Signed out"
      case .signingIn:
        "Signing in"
      case .signedIn(let account):
        account
      }
    case .failed:
      "Failed"
    case .retiring:
      "Closing"
    }
  }

}
