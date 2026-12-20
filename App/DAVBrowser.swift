import SwiftUI
import UniformTypeIdentifiers

struct DAVBrowser: View {
    @ObservedObject var model: DAVBrowserModel
    let close: () -> Void

    @State private var selection: URL?
    @State private var editingServer: DAVServer?
    @State private var addingServer = false
    @State private var removingServer: DAVServer?
    @State private var actionError: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let currentServer = model.currentServer {
                navigation(server: currentServer)
                TextField("Search This Folder", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                Divider()
                content
            } else {
                noServer
            }
            if let message = actionError ?? model.errorMessage {
                Divider()
                errorView(message)
            }
        }
        .frame(minWidth: 330, idealWidth: 360, maxWidth: 400, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $addingServer) {
            DAVEditor(server: nil, save: saveServer)
        }
        .sheet(item: $editingServer) { server in
            DAVEditor(server: server, save: saveServer)
        }
        .alert("Remove Server?", isPresented: removeBinding, presenting: removingServer) { server in
            Button("Remove", role: .destructive) { remove(server) }
            Button("Cancel", role: .cancel) {}
        } message: { server in
            Text("Remove “\(server.name)” and its saved credential for account “\(server.account)”? This does not delete anything on the server.")
        }
        .onChange(of: model.currentServer?.id) { _, _ in selection = nil }
        .onChange(of: model.currentDirectory) { _, _ in selection = nil }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Label("WebDAV", systemImage: "network")
                    .font(.headline)
                Spacer()
                Button {
                    model.cancel()
                    close()
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(.borderless)
                .help("Close WebDAV Browser")
                .accessibilityLabel("Close WebDAV Browser")
            }

            HStack(spacing: 6) {
                Picker("Server", selection: serverBinding) {
                    Text("No Server").tag(DAVServer?.none)
                    ForEach(model.servers) { server in
                        Text(server.name).tag(DAVServer?.some(server))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("WebDAV Server")

                Button { addingServer = true } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Add Server")
                .accessibilityLabel("Add Server")

                Menu {
                    if let server = model.currentServer {
                        Button("Edit Server…") { editingServer = server }
                        Divider()
                        Button("Remove Server…", role: .destructive) { removingServer = server }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.currentServer == nil)
                .help("Server Actions")
                .accessibilityLabel("Server Actions")
            }
        }
        .padding(10)
    }

    private func navigation(server: DAVServer) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: 4) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoBack)
                .help("Back")
                .accessibilityLabel("Back")

                Button(action: model.goForward) {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoForward)
                .help("Forward")
                .accessibilityLabel("Forward")

                Button(action: model.goUp) {
                    Image(systemName: "arrow.turn.left.up")
                }
                .disabled(!model.canGoUp)
                .help("Enclosing Folder")
                .accessibilityLabel("Enclosing Folder")

                Spacer()

                if model.isLoading {
                    Button(action: model.cancel) {
                        Image(systemName: "xmark.circle")
                    }
                    .help("Stop Loading")
                    .accessibilityLabel("Stop Loading")
                } else {
                    Button(action: model.refresh) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Reload")
                    .accessibilityLabel("Reload")
                }
            }
            .buttonStyle(.borderless)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(breadcrumbs(server: server), id: \.url) { crumb in
                        if crumb.url != breadcrumbs(server: server).last?.url {
                            Button(crumb.name) { model.navigate(to: crumb.url) }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        } else {
                            Text(crumb.name)
                                .fontWeight(.medium)
                                .lineLimit(1)
                        }
                    }
                }
                .font(.callout)
            }
            .accessibilityLabel("Folder Path")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private var content: some View {
        if model.filteredEntries.isEmpty {
            if model.isLoading {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    Text("Loading Folder…")
                        .foregroundStyle(.secondary)
                    Button("Cancel", action: model.cancel)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(model.search.isEmpty ? "Empty Folder" : "No Results", systemImage: model.search.isEmpty ? "folder" : "magnifyingglass")
                } description: {
                    Text(model.search.isEmpty ? "There are no items in this folder." : "No items match “\(model.search)”.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            List(selection: $selection) {
                ForEach(model.filteredEntries) { entry in
                    row(entry)
                        .tag(entry.url)
                }
            }
            .listStyle(.inset)
            .onKeyPress(.return) {
                openSelection()
                return selection == nil ? .ignored : .handled
            }
        }
    }

    private func row(_ entry: DAVEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(for: entry))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let size = entry.size, !entry.isDirectory {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.open(entry) }
        .contextMenu {
            if entry.isDirectory {
                Button("Open", action: { model.open(entry) })
            } else if entry.playable {
                Button("Play", action: { model.open(entry) })
            }
        }
        .accessibilityHint(entry.isDirectory ? "Double-click to open folder" : entry.playable ? "Double-click to play" : "File")
    }

    private var noServer: some View {
        ContentUnavailableView {
            Label("Browse WebDAV", systemImage: "network")
        } description: {
            Text("Add a secure WebDAV server to browse and play media.")
        } actions: {
            Button("Add Server") { addingServer = true }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if model.needsAccountRepair, model.currentServer != nil {
                Button("Repair Account…") { editingServer = model.currentServer }
                    .controlSize(.small)
            }
        }
        .padding(10)
    }

    private var serverBinding: Binding<DAVServer?> {
        Binding(
            get: { model.currentServer },
            set: { server in
                if let server { model.selectServer(server) }
            }
        )
    }

    private var removeBinding: Binding<Bool> {
        Binding(
            get: { removingServer != nil },
            set: { if !$0 { removingServer = nil } }
        )
    }

    private func openSelection() {
        guard let selection, let entry = model.filteredEntries.first(where: { $0.url == selection }) else { return }
        model.open(entry)
    }

    private func saveServer(_ server: DAVServer, password: String?) async throws {
        try await model.saveServer(server, password: password)
    }

    private func remove(_ server: DAVServer) {
        Task {
            do {
                try await model.removeServer(server)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func breadcrumbs(server: DAVServer) -> [(name: String, url: URL)] {
        let rootPath = server.root.standardizedFileURL.path
        let currentPath = (model.currentDirectory ?? server.root).standardizedFileURL.path
        guard currentPath.hasPrefix(rootPath) else {
            return [(server.name, server.root)]
        }
        var result = [(server.name, server.root)]
        let relative = String(currentPath.dropFirst(rootPath.count))
        var url = server.root
        for component in relative.split(separator: "/") {
            url.appendPathComponent(String(component), isDirectory: true)
            result.append((String(component), url))
        }
        return result
    }

    private func icon(for entry: DAVEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        let ext = entry.url.pathExtension.lowercased()
        if ["mp4", "mov", "mkv", "m4v", "avi", "webm"].contains(ext) { return "film" }
        if ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"].contains(ext) { return "waveform" }
        return "doc"
    }
}
