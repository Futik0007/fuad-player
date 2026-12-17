import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var library: Library
    @State private var showImporter = false
    @State private var search = ""
    @State private var toDelete: VideoItem?
    @StateObject private var updater = Updater()
    @State private var showUpdateStatus = false

    private var importTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .audiovisualContent, .mpeg4Movie, .quickTimeMovie, .avi]
        for ext in Library.videoExtensions.union(Library.subtitleExtensions) {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
    }

    static let versionText: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let commit = info["FPCommit"] as? String ?? ""
        return "Fuad Player \(version) (build \(build)) · \(commit)"
    }()

    private var isUpdateAvailable: Bool {
        if case .available = updater.state { return true }
        return false
    }

    private var filtered: [VideoItem] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return library.items }
        return library.items.filter { $0.relativePath.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if showUpdateStatus || isUpdateAvailable {
                    Section {
                        UpdateBanner(updater: updater)
                    }
                }
                if search.isEmpty, !library.continueWatching.isEmpty {
                    Section("Continue watching") {
                        ForEach(library.continueWatching.prefix(5)) { item in
                            row(item)
                        }
                    }
                }
                Section {
                    if library.items.isEmpty {
                        emptyState
                    }
                    ForEach(filtered) { item in
                        row(item)
                    }
                } header: {
                    Text(library.items.isEmpty ? "" : "All videos (\(library.items.count))")
                } footer: {
                    Text(Self.versionText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 24)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Fuad Player")
            .searchable(text: $search, prompt: "Search videos")
            .refreshable { library.reload() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Sort", selection: $library.sort) {
                            ForEach(LibrarySort.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Divider()
                        Button {
                            showUpdateStatus = true
                            Task { await updater.check() }
                        } label: {
                            Label("Check for Updates", systemImage: "arrow.down.circle")
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        if library.isImporting {
                            ProgressView()
                        } else {
                            Image(systemName: "plus")
                        }
                    }
                    .disabled(library.isImporting)
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: importTypes, allowsMultipleSelection: true) { result in
                if case let .success(urls) = result {
                    library.importFiles(urls)
                }
            }
            .alert(item: Binding(get: { library.message.map(Message.init) }, set: { _ in library.message = nil })) { msg in
                Alert(title: Text(msg.text))
            }
            .confirmationDialog("Delete this video?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let item = toDelete { library.delete(item) }
                    toDelete = nil
                }
            } message: {
                Text(toDelete?.title ?? "")
            }
        }
        .fullScreenCover(item: $library.nowPlaying) { item in
            PlayerScreen(item: item, startTime: library.startTime(for: item), subtitleURLs: library.externalSubtitles(for: item))
                .environmentObject(library)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            library.reload()
            updater.checkIfDue()
        }
        .onAppear { updater.checkIfDue() }
    }

    private func row(_ item: VideoItem) -> some View {
        Button {
            library.nowPlaying = item
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.22, blue: 0.34), Color(red: 0.10, green: 0.12, blue: 0.18)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: library.progress[item.id]?.isFinished == true ? "checkmark" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .frame(width: 64, height: 44)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Text(item.ext)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                        Text(item.size.fileSizeText)
                        if let p = library.progress[item.id], p.position > 10, !p.isFinished {
                            Text("· \((p.duration - p.position).clockText) left")
                        }
                        if !item.folder.isEmpty {
                            Text("· \(item.folder)").lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let p = library.progress[item.id], p.position > 10, !p.isFinished {
                        ProgressView(value: p.fraction)
                            .tint(.orange)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                toDelete = item
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                library.nowPlaying = item
            } label: { Label("Play", systemImage: "play") }
            if library.progress[item.id] != nil {
                Button {
                    library.resetProgress(for: item)
                } label: { Label("Play from start next time", systemImage: "backward.end") }
            }
            Button {
                library.markWatched(item)
            } label: { Label("Mark as watched", systemImage: "checkmark.circle") }
            Button(role: .destructive) {
                toDelete = item
            } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No videos yet").font(.headline)
            Text("Tap **+** to import videos from Files or iCloud Drive.")
            Text("Or open the **Files** app → **On My iPhone** → **Fuad Player**, and copy videos (MKV, MP4, …) and .srt subtitles into it. Subtitles with the same name as a video are loaded automatically.")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.vertical, 8)
    }
}

private struct Message: Identifiable {
    let text: String
    var id: String { text }
}
