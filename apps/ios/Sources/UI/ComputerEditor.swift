import SwiftUI
import UniformTypeIdentifiers

struct ComputerEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State var profile: ComputerProfile
  let store: ProfileStore
  let onSave: (ComputerProfile) -> Void
  @State private var password = ""
  @State private var port = ""
  @State private var saving = false
  @State private var credentialsLoaded = false
  @State private var error: String?
  @State private var importingCertificate = false

  init(
    profile: ComputerProfile, store: ProfileStore,
    onSave: @escaping (ComputerProfile) -> Void
  ) {
    _profile = State(initialValue: profile)
    _port = State(initialValue: String(profile.port))
    self.store = store
    self.onSave = onSave
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Name", text: $profile.name).textContentType(.nickname)
          TextField("Computer address", text: $profile.host)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
        }
        Section("Sign in") {
          TextField("Username", text: $profile.username)
            .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
          SecureField("Password", text: $password).textContentType(.password)
        }
        DisclosureGroup("Advanced") {
          TextField("Port", text: $port).keyboardType(.numberPad)
          if profile.security == .apple {
            Toggle(
              "High Performance audio and video",
              isOn: Binding(
                get: { profile.usesMacMedia }, set: { profile.highPerformance = $0 }))
          }
          if !profile.usesMacMedia {
            Toggle(
              "Use fewer colors",
              isOn: Binding(
                get: { profile.reducedColor == true }, set: { profile.reducedColor = $0 }))
          }
          Picker("Connection", selection: $profile.security) {
            ForEach(SavedSecurity.allCases, id: \.self) { security in
              Text(security.label).tag(security)
            }
          }
          if profile.security != .apple {
            Button(
              profile.caPEM.isEmpty ? "Import trusted certificate" : "Replace trusted certificate"
            ) { importingCertificate = true }
            if !profile.caPEM.isEmpty {
              Button("Remove imported certificate", role: .destructive) { profile.caPEM = Data() }
            }
          }
        }
        if let error { Section { Text(error).foregroundStyle(.red) } }
      }
      .navigationTitle("Computer")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button {
            save()
          } label: {
            if saving { ProgressView() } else { Text("Connect") }
          }.disabled(
            profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving
              || !credentialsLoaded)
        }
      }
      .task {
        do {
          password = try await store.password(for: profile)
          credentialsLoaded = true
        } catch {
          self.error = error.localizedDescription
        }
      }
      .fileImporter(isPresented: $importingCertificate, allowedContentTypes: [.data]) { result in
        Task {
          do {
            let url = try result.get()
            profile.caPEM = try await Task.detached {
              let access = url.startAccessingSecurityScopedResource()
              defer { if access { url.stopAccessingSecurityScopedResource() } }
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
              guard size > 0, size <= 1_048_576 else { throw StoreError.invalidData }
              let data = try Data(contentsOf: url, options: .mappedIfSafe)
              try validateTrustedCertificate(pem: data)
              return data
            }.value
          } catch {
            self.error = "The certificate could not be imported. Choose a PEM certificate file."
          }
        }
      }
    }
  }

  private func save() {
    guard let port = UInt16(port), port > 0 else {
      error = "Enter a port from 1 to 65535."
      return
    }
    profile.port = port
    profile.host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      try validateCredentials(
        security: profile.security.connectionSecurity, username: profile.username,
        password: password)
    } catch {
      self.error =
        profile.security == .tls
        ? "Use a VNC password of up to eight ASCII characters."
        : "Check the username and password for this connection."
      return
    }
    if profile.name.isEmpty { profile.name = profile.host }
    saving = true
    Task {
      defer { saving = false }
      do {
        try await store.save(profile, password: password)
        onSave(profile)
        password = ""
        dismiss()
      } catch { self.error = error.localizedDescription }
    }
  }
}
