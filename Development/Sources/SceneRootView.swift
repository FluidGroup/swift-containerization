import Containerization
import SwiftData
import SwiftUI

/// One window. Its selection is the window's own value, so each iPad or Mac window can show a different container.
///
/// With nothing selected, the window shows the container picker. The toolbar menu switches containers
/// or returns to the picker.
struct SceneRootView: View {

  let appContext: AppUIContext
  @Binding var selectedID: String?

  private var selectedEntry: ContainerRuntime<SessionUIContext>.Entry? {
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

/// Switches the window to another container, ends the shown one, or returns to the picker.
private struct ContainersMenu: View {

  let runtime: ContainerRuntime<SessionUIContext>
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

  private func label(for entry: ContainerRuntime<SessionUIContext>.Entry) -> String {
    let environment = entry.configuration.environment.rawValue.capitalized
    return "\(environment) · \(entry.id.rawValue.prefix(8))"
  }

}

private struct SessionView: View {

  let runtime: ContainerRuntime<SessionUIContext>
  let entry: ContainerRuntime<SessionUIContext>.Entry
  @Binding var selectedID: String?

  var body: some View {
    Group {
      switch entry.phase {
      case .idle, .starting:
        StatusForm(title: "Starting", detail: nil, showsProgress: true)
      case .running(let context):
        SessionDetailView(runtime: runtime, entry: entry, context: context, selectedID: $selectedID)
          .modelContainer(context.modelContainer)
      case .failed(let error):
        StatusForm(title: "Failed to start", detail: String(describing: error), showsProgress: false)
      case .retiring:
        StatusForm(title: "Closing", detail: nil, showsProgress: true)
      }
    }
    .task {
      _ = try? await runtime.instance(for: entry.id)
    }
  }

}

private struct SessionDetailView: View {

  let runtime: ContainerRuntime<SessionUIContext>
  let entry: ContainerRuntime<SessionUIContext>.Entry
  @Bindable var context: SessionUIContext
  @Binding var selectedID: String?

  var body: some View {
    Form {
      Section("Container") {
        LabeledContent("Environment", value: entry.configuration.environment.rawValue)
        LabeledContent("ID", value: String(entry.id.rawValue.prefix(8)))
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

      CheckInsSection()
    }
    .formStyle(.grouped)
    .navigationTitle(entry.configuration.environment.rawValue.capitalized)
  }

  /// Logout ends the whole container and starts a fresh one in the same environment.
  private func logOut() {
    let id = entry.id
    Task {
      let replacement = try await runtime.replace(id)
      if selectedID == id.rawValue {
        selectedID = replacement.id.rawValue
      }
    }
  }

}

private struct CheckInsSection: View {

  @Environment(\.modelContext) private var modelContext
  @Query(sort: \SessionCheckIn.date, order: .reverse) private var checkIns: [SessionCheckIn]
  @State private var saveError: String?

  var body: some View {
    Section("Check-ins (SwiftData)") {
      Button("Check In Now") {
        modelContext.insert(SessionCheckIn(date: .now))
        do {
          try modelContext.save()
          saveError = nil
        } catch {
          modelContext.rollback()
          saveError = error.localizedDescription
        }
      }
      if let saveError {
        Text("Couldn’t save check-in: \(saveError)")
      }
      ForEach(checkIns) { checkIn in
        Text(checkIn.date.formatted(date: .abbreviated, time: .standard))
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
