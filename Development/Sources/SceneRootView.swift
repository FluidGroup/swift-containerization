import Containerization
import SwiftUI

/// One window. Its selection is the window's own value, so each iPad window can show a different session.
struct SceneRootView: View {

  let appContext: AppUIContext
  @Binding var selectedID: String?

  @State private var isShowingSessions = false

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
          ProgressView()
        } else if let selectedEntry {
          SessionView(runtime: appContext.runtime, entry: selectedEntry, selectedID: $selectedID)
            .id(selectedEntry.id)
        } else {
          ContentUnavailableView {
            Label("No Session", systemImage: "square.dashed")
          } actions: {
            Button("Choose a Session") {
              isShowingSessions = true
            }
          }
        }
      }
      .toolbar {
        Button("Sessions", systemImage: "square.stack") {
          isShowingSessions = true
        }
      }
    }
    .sheet(isPresented: $isShowingSessions) {
      SessionListView(runtime: appContext.runtime, selectedID: $selectedID)
    }
    .task {
      await appContext.bootstrap()
      if selectedID == nil {
        selectedID = appContext.runtime.entries.first?.id.rawValue
      }
    }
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
        ProgressView()
      case .running(let instance):
        if let context = instance as? SessionUIContext {
          SessionDetailView(runtime: runtime, context: context, selectedID: $selectedID)
        }
      case .failed(let error):
        ContentUnavailableView("Failed to Start", systemImage: "exclamationmark.triangle", description: Text(String(describing: error)))
      case .retiring:
        ProgressView("Closing")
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

private struct SessionListView: View {

  let runtime: ContainerRuntime
  @Binding var selectedID: String?

  @Environment(\.dismiss) private var dismiss
  @Environment(\.openWindow) private var openWindow
  @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

  var body: some View {
    NavigationStack {
      List {
        Section("Retained") {
          ForEach(runtime.entries) { entry in
            Button {
              selectedID = entry.id.rawValue
              dismiss()
            } label: {
              SessionRow(entry: entry, isSelected: entry.id.rawValue == selectedID)
            }
            .swipeActions {
              Button("Retire", role: .destructive) {
                Task {
                  try? await runtime.retire(entry.id)
                }
              }
              if supportsMultipleWindows {
                Button("New Window") {
                  openWindow(value: entry.id.rawValue)
                }
              }
            }
          }
        }

        Section("New") {
          ForEach(DemoEnvironment.allCases, id: \.self) { environment in
            Button("Create \(environment.rawValue.capitalized) Session") {
              Task {
                let context = try await runtime.create(SessionUIContext.self, configuration: .init(environment: environment))
                selectedID = context.scope.id.rawValue
                dismiss()
              }
            }
          }
        }
      }
      .navigationTitle("Sessions")
      .toolbar {
        Button("Done") {
          dismiss()
        }
      }
    }
  }

}

private struct SessionRow: View {

  let entry: ContainerRuntime.Entry
  let isSelected: Bool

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
      if isSelected {
        Image(systemName: "checkmark")
      }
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
