import SwiftUI

/// Infuse "Files" tab: folders and videos with grid / list layout, sort, play all, shuffle.
struct FolderView: View {
    let path: String
    @EnvironmentObject private var library: Library
    @ObservedObject private var settings = AppSettings.shared
    @State private var showImporter = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var folderToDelete: String?
    @State private var itemToRename: VideoItem?
    @State private var renameText = ""

    private var title: String { path.isEmpty ? "Files" : (path as NSString).lastPathComponent }

    private var videos: [VideoItem] {
        let list = library.videos(in: path)
        switch library.sort {
        case .recent: return list.sorted { $0.modified > $1.modified }
        case .name: return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .size: return list.sorted { $0.size > $1.size }
        }
    }

    private var subfolders: [String] {
        library.subfolders(of: path).map { path.isEmpty ? $0 : path + "/" + $0 }
    }

    var body: some View {
        Group {
            if settings.gridLayout {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if !subfolders.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 14) {
                                ForEach(subfolders, id: \.self) { folder in
                                    NavigationLink(value: LibraryRoute.folder(folder)) { FolderTile(path: folder) }
                                        .buttonStyle(.plain)
                                        .contextMenu { folderMenu(folder) }
                                }
                            }
                        }
                        VideoGrid(items: videos)
                    }
                    .padding()
                }
            } else {
                List {
                    ForEach(subfolders, id: \.self) { folder in
                        NavigationLink(value: LibraryRoute.folder(folder)) {
                            FolderRow(path: folder)
                        }
                        .contextMenu { folderMenu(folder) }
                        .swipeActions {
                            Button(role: .destructive) { folderToDelete = folder } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                    ForEach(videos) { item in
                        NavigationLink(value: LibraryRoute.detail(item.id)) {
                            VideoRow(item: item)
                        }
                        .contextMenu { ItemMenu(item: item) }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { library.delete(item) } label: { Label("Delete", systemImage: "trash") }
                            Button {
                                renameText = item.title
                                itemToRename = item
                            } label: { Label("Rename", systemImage: "pencil") }
                            .tint(.blue)
                        }
                        .swipeActions(edge: .leading) {
                            Button {
                                if library.isWatched(item) { library.markUnwatched(item) } else { library.markWatched(item) }
                            } label: {
                                Label(library.isWatched(item) ? "Unwatched" : "Watched", systemImage: library.isWatched(item) ? "eye.slash" : "eye")
                            }
                            .tint(.orange)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .overlay {
            if videos.isEmpty, subfolders.isEmpty {
                if path.isEmpty, library.items.isEmpty {
                    EmptyLibraryView(showImporter: $showImporter).padding()
                } else {
                    Text("This folder is empty").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(title)
        .refreshable { library.reload() }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    settings.gridLayout.toggle()
                } label: {
                    Image(systemName: settings.gridLayout ? "list.bullet" : "square.grid.2x2")
                }
                Menu {
                    Button { library.playAll(in: path) } label: { Label("Play", systemImage: "play.fill") }
                    Button { library.playAll(in: path, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle") }
                    Divider()
                    Picker(selection: $library.sort) {
                        ForEach(LibrarySort.allCases) { Text($0.rawValue).tag($0) }
                    } label: {
                        Label("Sort By: \(library.sort.rawValue)", systemImage: "arrow.up.arrow.down")
                    }
                    .pickerStyle(.menu)
                    Divider()
                    Button { showImporter = true } label: { Label("Import Videos Here", systemImage: "square.and.arrow.down") }
                    Button {
                        newFolderName = ""
                        showNewFolder = true
                    } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    Button { library.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                } label: {
                    if library.isImporting { ProgressView() } else { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: LibraryView.importTypes, allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { library.importFiles(urls, into: path) }
        }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { library.createFolder(named: newFolderName, in: path) }
        }
        .alert("Rename", isPresented: Binding(get: { itemToRename != nil }, set: { if !$0 { itemToRename = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { itemToRename = nil }
            Button("Rename") {
                if let item = itemToRename { library.rename(item, to: renameText) }
                itemToRename = nil
            }
        }
        .confirmationDialog("Delete this folder and everything in it?", isPresented: Binding(get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } }), titleVisibility: .visible) {
            Button("Delete Folder", role: .destructive) {
                if let f = folderToDelete { library.deleteFolder(f) }
                folderToDelete = nil
            }
        } message: {
            Text(folderToDelete.map { ($0 as NSString).lastPathComponent } ?? "")
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: String) -> some View {
        Button { library.playAll(in: folder) } label: { Label("Play", systemImage: "play.fill") }
        Button { library.playAll(in: folder, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle") }
        Button(role: .destructive) { folderToDelete = folder } label: { Label("Delete", systemImage: "trash") }
    }
}

struct FolderTile: View {
    let path: String
    var width: CGFloat? = nil
    @EnvironmentObject private var library: Library

    var body: some View {
        let videos = library.videos(under: path)
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                if let first = videos.first(where: { ThumbnailCache.shared.image(for: $0) != nil }) ?? videos.first {
                    ThumbnailView(item: first, cornerRadius: 12)
                        .opacity(0.55)
                }
                Image(systemName: "folder.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                    .shadow(radius: 4)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            Text((path as NSString).lastPathComponent)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text("\(videos.count) video\(videos.count == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(width: width)
    }
}

struct FolderRow: View {
    let path: String
    @EnvironmentObject private var library: Library

    var body: some View {
        let videos = library.videos(under: path)
        let unwatched = videos.filter { !library.isWatched($0) }.count
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.title2)
                .foregroundStyle(.orange)
                .frame(width: 64, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text((path as NSString).lastPathComponent).font(.body.weight(.semibold))
                Text("\(videos.count) video\(videos.count == 1 ? "" : "s")" + (unwatched > 0 && unwatched < videos.count ? " · \(unwatched) unwatched" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct VideoRow: View {
    let item: VideoItem
    @EnvironmentObject private var library: Library
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        HStack(spacing: 12) {
            ThumbnailView(item: item, cornerRadius: 8)
                .frame(width: 112)
            VStack(alignment: .leading, spacing: 4) {
                Text(settings.showFilenames ? item.url.lastPathComponent : item.displayShort)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.ext)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                    if let info = library.mediaInfo[item.id] {
                        if !info.resolutionLabel.isEmpty { Text(info.resolutionLabel) }
                        if info.duration > 0 { Text(info.duration.clockText) }
                    }
                    Text(item.size.fileSizeText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let p = library.progress[item.id], p.position > 10, !p.isFinished {
                    Text("\((p.duration - p.position).clockText) left")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
