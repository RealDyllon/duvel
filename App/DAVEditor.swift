import SwiftUI

struct DAVEditor: View {
    let server: DAVServer?
    let save: (DAVServer, String?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var root: String
    @State private var account: String
    @State private var password = ""
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        server: DAVServer?,
        save: @escaping (DAVServer, String?) async throws -> Void
    ) {
        self.server = server
        self.save = save
        _name = State(initialValue: server?.name ?? "")
        _root = State(initialValue: server?.root.absoluteString ?? "https://")
        _account = State(initialValue: server?.account ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(server == nil ? "Add WebDAV Server" : "Edit WebDAV Server")
                .font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name:")
                    TextField("Server name", text: $name)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Address:")
                    TextField("https://server.example/path/", text: $root)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Account:")
                    TextField("Account name", text: $account)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.username)
                }
                GridRow {
                    Text("Password:")
                    SecureField(passwordPlaceholder, text: $password)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                }
            }
            .labelsHidden()

            Text("HTTPS only. Credentials are stored securely and are never included in the server address.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(server == nil ? "Add" : "Save") { saveServer() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 390)
        .disabled(isSaving)
    }

    private var passwordPlaceholder: String {
        guard let server else { return "Password" }
        guard let editedURL = URL(string: root.trimmingCharacters(in: .whitespacesAndNewlines)),
              editedURL.scheme?.lowercased() == server.root.scheme?.lowercased(),
              editedURL.host?.lowercased() == server.root.host?.lowercased(),
              (editedURL.port ?? 443) == (server.root.port ?? 443),
              account.trimmingCharacters(in: .whitespacesAndNewlines) == server.account else {
            return "Leave blank only if this identity already has a saved credential"
        }
        return "Leave blank to keep current password"
    }

    private func saveServer() {
        isSaving = true
        errorMessage = nil
        Task {
            do {
                let updated = try editedServer()
                try await save(updated, password.isEmpty ? nil : password)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }

    private func editedServer() throws -> DAVServer {
        guard let url = URL(string: root.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw DAVError.invalidServer
        }
        return try DAVServer(
            id: server?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            root: url,
            account: account.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
