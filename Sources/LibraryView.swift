import SwiftUI
import UniformTypeIdentifiers

enum LibraryRoute: Hashable {
    case folder(String)
    case detail(String)
    case list(String) // "continue", "recent", "favorites"
}

/// Root of the app: Home / Files / Search / Settings tabs (like Infuse).
struct LibraryView: View {
    @EnvironmentObject private var library: Library
    @StateObject private var updater = Updater()
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            HomeView(updater: updater)
                .tabItem { Label("Home", systemImage: "play.circle") }
                .tag(0)
            NavigationStack {
                FolderView(path: "")
                    .libraryDestinations()
            }
            .tabItem { Label("Files", systemImage: "folder.fill") }
            .tag(1)
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(2)
            SlovoTab()
                .tabItem { Label("Slovo", systemImage: "character.book.closed.fill") }
                .tag(SlovoHost.tab)
            SettingsView(updater: updater)
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .tint(.orange)
        .onReceive(SlovoHost.shared.$requestedTab.compactMap { $0 }) { requested in
            tab = requested
            SlovoHost.shared.requestedTab = nil
        }
        .fullScreenCover(item: $library.nowPlaying) { item in
            PlayerScreen(item: item, library: library)
        }
        .alert(item: Binding(get: { library.message.map(LibraryMessage.init) }, set: { _ in library.message = nil })) { msg in
            Alert(title: Text(msg.text))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            library.reload()
            updater.checkIfDue()
        }
        .onAppear { updater.checkIfDue() }
    }

    static let versionText: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let commit = info["FPCommit"] as? String ?? ""
        return "Fuad Player \(version) (build \(build)) · \(commit)"
    }()

    static var importTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .audiovisualContent, .mpeg4Movie, .quickTimeMovie, .avi]
        for ext in Library.videoExtensions.union(Library.subtitleExtensions) {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
    }
}

struct LibraryMessage: Identifiable {
    let text: String
    var id: String { text }
}

extension View {
    func libraryDestinations() -> some View {
        navigationDestination(for: LibraryRoute.self) { route in
            switch route {
            case let .folder(path): FolderView(path: path)
            case let .detail(id): VideoDetailView(itemID: id)
            case let .list(kind): CollectionListView(kind: kind)
            }
        }
    }
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject private var library: Library
    @ObservedObject var updater: Updater
    @State private var showImporter = false

    private var isUpdateAvailable: Bool {
        if case .available = updater.state { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if isUpdateAvailable {
                        UpdateBanner(updater: updater)
                            .padding()
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                            .padding(.horizontal)
                    }
                    if library.items.isEmpty {
                        EmptyLibraryView(showImporter: $showImporter).padding(.horizontal)
                    }
                    if let hero = library.continueWatching.first {
                        HeroCard(item: hero)
                            .padding(.horizontal)
                    }
                    shelf("Continue Watching", items: Array(library.continueWatching.dropFirst()), route: .list("continue"), wide: true)
                    favoritesRow
                    shelf("Favorites", items: library.favoriteItems, route: .list("favorites"), wide: false)
                    shelf("Recently Added", items: Array(library.recentlyAdded.prefix(20)), route: .list("recent"), wide: false)
                    foldersRow
                    Text(LibraryView.versionText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                }
                .padding(.top, 8)
            }
            .navigationTitle("Home")
            .refreshable { library.reload() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ImportMenu(showFileImporter: $showImporter)
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: LibraryView.importTypes, allowsMultipleSelection: true) { result in
                if case let .success(urls) = result { library.importFiles(urls) }
            }
            .libraryDestinations()
        }
    }

    @ViewBuilder
    private func shelf(_ title: String, items: [VideoItem], route: LibraryRoute, wide: Bool) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.title3.weight(.bold))
                    Spacer()
                    NavigationLink(value: route) { Text("See All").font(.subheadline.weight(.semibold)) }
                }
                .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            PosterCard(item: item, width: wide ? 240 : 170)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    @ViewBuilder
    private var favoritesRow: some View {
        if !library.items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    Button { library.playAll(in: "") } label: {
                        CategoryTile(title: "Play All", icon: "play.fill", colors: [.orange, .red])
                    }
                    Button { library.playAll(in: "", shuffled: true) } label: {
                        CategoryTile(title: "Shuffle", icon: "shuffle", colors: [.blue, .indigo])
                    }
                    NavigationLink(value: LibraryRoute.folder("")) {
                        CategoryTile(title: "All Files", icon: "folder.fill", colors: [.pink, .purple])
                    }
                    NavigationLink(value: LibraryRoute.list("recent")) {
                        CategoryTile(title: "Library", icon: "film.stack", colors: [.teal, .green])
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    @ViewBuilder
    private var foldersRow: some View {
        let folders = library.subfolders(of: "")
        if !folders.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Folders").font(.title3.weight(.bold)).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(folders, id: \.self) { name in
                            NavigationLink(value: LibraryRoute.folder(name)) {
                                FolderTile(path: name, width: 150)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}

private struct CategoryTile: View {
    let title: String
    let icon: String
    let colors: [Color]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.title2.weight(.semibold))
            Spacer(minLength: 0)
            Text(title).font(.subheadline.weight(.bold))
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: 120, height: 76, alignment: .leading)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Big "resume" card at the top of Home.
private struct HeroCard: View {
    let item: VideoItem
    @EnvironmentObject private var library: Library

    var body: some View {
        Button { library.play(item) } label: {
            ZStack(alignment: .bottomLeading) {
                ThumbnailView(item: item, cornerRadius: 18)
                LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.displayShort).font(.headline).lineLimit(2)
                        if let p = library.progress[item.id] {
                            Text("\((p.duration - p.position).clockText) left").font(.caption).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    Spacer()
                    Image(systemName: "play.circle.fill").font(.system(size: 44))
                }
                .foregroundStyle(.white)
                .padding(16)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { ItemMenu(item: item) }
    }
}

/// Thumbnail + title card used on shelves and in grids.
struct PosterCard: View {
    let item: VideoItem
    var width: CGFloat? = nil
    @EnvironmentObject private var library: Library
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        NavigationLink(value: LibraryRoute.detail(item.id)) {
            VStack(alignment: .leading, spacing: 5) {
                ThumbnailView(item: item)
                Text(settings.showFilenames ? item.url.lastPathComponent : item.displayShort)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .contextMenu { ItemMenu(item: item) }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let info = library.mediaInfo[item.id] {
            if info.duration > 0 { parts.append(info.duration.clockText) }
            if !info.resolutionLabel.isEmpty { parts.append(info.resolutionLabel) }
        }
        if let p = library.progress[item.id], p.position > 10, !p.isFinished {
            parts.append("\((p.duration - p.position).clockText) left")
        }
        if parts.isEmpty { parts = [item.ext, item.size.fileSizeText] }
        return parts.joined(separator: " · ")
    }
}

/// Long-press menu for a video (Infuse "…" menu).
struct ItemMenu: View {
    let item: VideoItem
    @EnvironmentObject private var library: Library

    var body: some View {
        Button { library.play(item) } label: {
            Label(library.progress[item.id].map { $0.position > 10 && !$0.isFinished } == true ? "Resume" : "Play", systemImage: "play.fill")
        }
        if library.progress[item.id] != nil {
            Button {
                library.resetProgress(for: item)
                library.play(item)
            } label: { Label("Play from Beginning", systemImage: "backward.end.fill") }
        }
        Button {
            if library.isWatched(item) { library.markUnwatched(item) } else { library.markWatched(item) }
        } label: {
            Label(library.isWatched(item) ? "Mark as Unwatched" : "Mark as Watched", systemImage: library.isWatched(item) ? "eye.slash" : "eye")
        }
        if library.progress[item.id].map({ !$0.isFinished }) == true {
            Button { library.resetProgress(for: item) } label: { Label("Remove from Watching", systemImage: "minus.circle") }
        }
        Button { library.toggleFavorite(item) } label: {
            Label(library.isFavorite(item) ? "Remove from Favorites" : "Add to Favorites", systemImage: library.isFavorite(item) ? "star.slash" : "star")
        }
        ShareLink(item: item.url) { Label("Share", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { library.delete(item) } label: { Label("Delete", systemImage: "trash") }
    }
}

struct EmptyLibraryView: View {
    @Binding var showImporter: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No videos yet").font(.title3.weight(.bold))
            Text("Tap **+** to import videos from Files or iCloud Drive.")
            Text("Or open the **Files** app → **On My iPhone** → **Fuad Player** and copy videos (MKV, MP4, …) and .srt subtitles into it. Folders are kept; subtitles with the same name as a video load automatically.")
            Button { showImporter = true } label: {
                Label("Import Videos", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 6)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - "See All" lists

struct CollectionListView: View {
    let kind: String
    @EnvironmentObject private var library: Library

    private var title: String {
        switch kind {
        case "continue": return "Continue Watching"
        case "favorites": return "Favorites"
        default: return "Recently Added"
        }
    }

    private var items: [VideoItem] {
        switch kind {
        case "continue": return library.continueWatching
        case "favorites": return library.favoriteItems
        default: return library.recentlyAdded
        }
    }

    var body: some View {
        ScrollView {
            VideoGrid(items: items)
                .padding()
        }
        .navigationTitle(title)
        .overlay {
            if items.isEmpty {
                Text("Nothing here yet").foregroundStyle(.secondary)
            }
        }
    }
}

struct VideoGrid: View {
    let items: [VideoItem]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14)], alignment: .leading, spacing: 18) {
            ForEach(items) { PosterCard(item: $0) }
        }
    }
}

// MARK: - Search

struct SearchView: View {
    @EnvironmentObject private var library: Library
    @State private var query = ""

    private var results: [VideoItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return library.items.filter { $0.relativePath.localizedCaseInsensitiveContains(q) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var folderResults: [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return Set(library.folders + library.items.map(\.folder)).filter { !$0.isEmpty && ($0 as NSString).lastPathComponent.localizedCaseInsensitiveContains(q) }.sorted()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !folderResults.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Folders").font(.headline)
                            ForEach(folderResults, id: \.self) { path in
                                NavigationLink(value: LibraryRoute.folder(path)) {
                                    Label(path, systemImage: "folder.fill").frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    if !results.isEmpty {
                        Text("Videos").font(.headline)
                        VideoGrid(items: results)
                    }
                }
                .padding()
            }
            .overlay {
                if query.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 40))
                        Text("Search your videos and folders")
                    }
                    .foregroundStyle(.secondary)
                } else if results.isEmpty, folderResults.isEmpty {
                    Text("No results for “\(query)”").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, shows, folders")
            .libraryDestinations()
        }
    }
}
