import ContainerRuntime
import SwiftUI

/// One window. Its selection is the window's own value, so each iPad window can show a different session.
struct SceneRootView: View {

  let appContext: AppUIContext
  @Binding var selectedID: String?

  @State private var isShowingSessions = false

  private var selectedEntry: ContainerRuntime<Session>.Entry? {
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

  let runtime: ContainerRuntime<Session>
  let entry: ContainerRuntime<Session>.Entry
  @Binding var selectedID: String?

  var body: some View {
    Group {
      switch entry.phase {
      case .idle, .starting:
        ProgressView()
      case .running(let session):
        SessionDetailView(runtime: runtime, session: session, selectedID: $selectedID)
      case .failed(let error):
        ContentUnavailableView("Failed to Start", systemImage: "exclamationmark.triangle", description: Text(String(describing: error)))
      case .retiring:
        ProgressView("Closing")
      }
    }
    .task {
      _ = try? await runtime.instance(for: entry.id)
    }
  }

}

private struct SessionDetailView: View {

  let runtime: ContainerRuntime<Session>
  @Bindable var session: Session
  @Binding var selectedID: String?

  var body: some View {
    Form {
      Section("Container") {
        LabeledContent("Environment", value: session.scope.configuration.environment.rawValue)
        LabeledContent("ID", value: String(session.scope.id.rawValue.prefix(8)))
      }

      Section("Authentication") {
        switch session.authentication {
        case .signedOut:
          Button("Sign In as Taylor") {
            session.signIn(as: "Taylor")
          }
          Button("Sign In as Jordan") {
            session.signIn(as: "Jordan")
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
        LabeledContent("Count (UserDefaults)", value: "\(session.count)")
        Button("Increment") {
          session.increment()
        }
        TextField("Memo (file)", text: $session.memo, axis: .vertical)
      }
    }
    .navigationTitle(session.scope.configuration.environment.rawValue.capitalized)
  }

  /// Logout ends the whole container and starts a fresh one in the same environment.
  private func logOut() {
    let id = session.scope.id
    Task {
      let replacement = try await runtime.replace(id)
      if selectedID == id.rawValue {
        selectedID = replacement.scope.id.rawValue
      }
    }
  }

}

private struct SessionListView: View {

  let runtime: ContainerRuntime<Session>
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
                let session = try await runtime.create(.init(environment: environment))
                selectedID = session.scope.id.rawValue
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

  let entry: ContainerRuntime<Session>.Entry
  let isSelected: Bool

  var body: some View {
    HStack {
      VStack(alignment: .leading) {
        Text(entry.configuration.environment.rawValue.capitalized)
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

  private var status: String {
    switch entry.phase {
    case .idle:
      "Not started"
    case .starting:
      "Starting"
    case .running(let session):
      switch session.authentication {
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
