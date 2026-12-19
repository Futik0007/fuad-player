import SwiftUI

/// Infuse-style detail page: backdrop, Resume button, actions, episodes in the same folder, file info.
struct VideoDetailView: View {
    let itemID: String
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var showRename = false
    @State private var renameText = ""

    private var item: VideoItem? { library.items.first { $0.id == itemID } }

    var body: some View {
        if let item {
            content(item)
        } else {
            Text("This video is no longer in the library.")
                .foregroundStyle(.secondary)
        }
    }

    private func content(_ item: VideoItem) -> some View {
        let progress = library.progress[item.id]
        let resumable = progress.map { $0.position > 10 && !$0.isFinished } ?? false
        let info = library.mediaInfo[item.id]
        let siblings = library.videos(in: item.folder).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ZStack(alignment: .bottomLeading) {
                    ThumbnailView(item: item, cornerRadius: 0)
                        .overlay {
                            // Online backdrop (like Infuse) over the video frame once it has loaded.
                            if let url = item.metadata?.backdropURL ?? item.metadata?.stillURL {
                                AsyncImage(url: url) { phase in
                                    if let image = phase.image {
                                        image.resizable().scaledToFill().transition(.opacity)
                                    }
                                }
                                .clipped()
                            }
                        }
                        .clipped()
                    LinearGradient(colors: [.clear, Color(.systemBackground)], startPoint: .center, endPoint: .bottom)
                }

                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let logo = item.metadata?.logoURL {
                            // Title artwork like Infuse; the name stays readable until it loads.
                            AsyncImage(url: logo) { phase in
                                if let image = phase.image {
                                    image.resizable().scaledToFit().frame(maxWidth: 260, maxHeight: 90, alignment: .leading)
                                } else {
                                    Text(item.displayTitle).font(.title2.weight(.bold))
                                }
                            }
                            .accessibilityLabel(item.displayTitle)
                        } else {
                            Text(item.displayTitle).font(.title2.weight(.bold))
                        }
                        if let detail = item.displayDetail { Text(detail).font(.headline).foregroundStyle(.secondary) }
                        Text(metaLine(item, info: info))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if !item.folder.isEmpty {
                            NavigationLink(value: LibraryRoute.folder(item.folder)) {
                                Label(item.folder, systemImage: "folder").font(.subheadline)
                            }
                        }
                    }

                    Button { library.play(item) } label: {
                        HStack {
                            Image(systemName: "play.fill")
                            Text(resumable ? "Resume \(progress!.position.clockText)" : "Play")
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(alignment: .leading) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Color.white.opacity(0.9)
                                    if resumable, let p = progress {
                                        Color.white.frame(width: geo.size.width * p.fraction)
                                    }
                                }
                            }
                        }
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                    }

                    HStack(spacing: 12) {
                        actionButton(library.isWatched(item) ? "eye.slash" : "eye") {
                            if library.isWatched(item) { library.markUnwatched(item) } else { library.markWatched(item) }
                        }
                        if resumable {
                            actionButton("backward.end.fill") {
                                library.resetProgress(for: item)
                                library.play(item)
                            }
                        }
                        actionButton(library.isFavorite(item) ? "star.fill" : "star") { library.toggleFavorite(item) }
                        actionButton("pencil") {
                            renameText = item.title
                            showRename = true
                        }
                        ShareLink(item: item.url) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color(.secondarySystemBackground), in: Capsule())
                        }
                        actionButton("trash") { confirmDelete = true }
                    }
                    .foregroundStyle(.primary)

                    if let meta = item.metadata {
                        overviewSection(meta)
                    }
                }
                .padding(.horizontal)

                if siblings.count > 1 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(item.folder.isEmpty ? "More Videos" : (item.folder as NSString).lastPathComponent)
                            .font(.title3.weight(.bold))
                            .padding(.horizontal)
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(Array(siblings.enumerated()), id: \.element.id) { index, sibling in
                                        Button { library.play(sibling) } label: {
                                            VStack(alignment: .leading, spacing: 5) {
                                                ThumbnailView(item: sibling)
                                                    .overlay {
                                                        if let still = sibling.metadata?.stillURL {
                                                            AsyncImage(url: still) { phase in
                                                                if let image = phase.image { image.resizable().scaledToFill() }
                                                            }
                                                        }
                                                    }
                                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                            .stroke(sibling == item ? Color.orange : .clear, lineWidth: 2)
                                                    )
                                                Text("\(index + 1). \(sibling.episodeLine)")
                                                    .font(.caption.weight(.semibold))
                                                    .lineLimit(2)
                                            }
                                            .frame(width: 200)
                                        }
                                        .buttonStyle(.plain)
                                        .id(sibling.id)
                                        .contextMenu { ItemMenu(item: sibling) }
                                    }
                                }
                                .padding(.horizontal)
                            }
                            .onAppear { proxy.scrollTo(item.id, anchor: .center) }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Info").font(.title3.weight(.bold))
                    infoRow("File", item.url.lastPathComponent)
                    infoRow("Size", item.size.fileSizeText)
                    infoRow("Format", item.ext)
                    if let info {
                        if info.width > 0 { infoRow("Resolution", "\(info.width)×\(info.height)") }
                        if !info.video.isEmpty { infoRow("Video", info.video) }
                        if info.frameRate > 0 { infoRow("Frame rate", String(format: "%.3f fps", info.frameRate)) }
                        if !info.audio.isEmpty { infoRow("Audio", info.audio + (info.audioTracks > 1 ? " (+\(info.audioTracks - 1) more)" : "")) }
                        if info.subtitleTracks > 0 { infoRow("Embedded subtitles", "\(info.subtitleTracks)") }
                    } else {
                        Text("Codec details appear after the first playback.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    let subs = library.externalSubtitles(for: item)
                    if !subs.isEmpty {
                        infoRow("Subtitle files", subs.map(\.lastPathComponent).joined(separator: "\n"))
                    }
                    infoRow("Added", item.modified.formatted(date: .abbreviated, time: .shortened))
                }
                .padding(.horizontal)
                .padding(.bottom, 30)
            }
        }
        .ignoresSafeArea(edges: .top)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ItemMenu(item: item)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("Delete this video?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                library.delete(item)
                dismiss()
            }
        } message: { Text(item.title) }
        .alert("Rename", isPresented: $showRename) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                library.rename(item, to: renameText)
                dismiss()
            }
        }
    }

    /// Overview, genres, rating and air date from the online lookup (like Infuse's detail page).
    private func overviewSection(_ meta: MediaMetadata) -> some View {
        var facts: [String] = []
        if let age = meta.contentRating { facts.append(age) }
        if !meta.genres.isEmpty { facts.append(meta.genres.prefix(3).joined(separator: ", ")) }
        if let rating = meta.rating, rating > 0 {
            facts.append(meta.source == "TMDB" ? "TMDB \(Int((rating * 10).rounded()))%" : String(format: "★ %.1f", rating))
        }
        if let date = meta.airDate, !date.isEmpty { facts.append(date) }
        if let runtime = meta.runtime, runtime > 0 { facts.append("\(runtime) min") }
        return VStack(alignment: .leading, spacing: 8) {
            if let overview = meta.overview {
                Text(overview).font(.subheadline)
            }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
            }
            if let show = meta.showOverview, meta.episodeTitle != nil, show != meta.overview {
                DisclosureGroup("About \(meta.title)") {
                    Text(show).font(.subheadline).foregroundStyle(.secondary).padding(.top, 4)
                }
                .font(.subheadline.weight(.semibold))
            }
            if let cast = meta.cast, !cast.isEmpty {
                Text("Cast").font(.headline).padding(.top, 6)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(cast, id: \.self) { person in
                            VStack(spacing: 4) {
                                AsyncImage(url: person.photoURL) { phase in
                                    if let image = phase.image {
                                        image.resizable().scaledToFill()
                                    } else {
                                        Image(systemName: "person.fill").font(.title2).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 64, height: 64)
                                .background(Color(.secondarySystemBackground))
                                .clipShape(Circle())
                                Text(person.name).font(.caption.weight(.semibold)).lineLimit(2)
                                if let role = person.character {
                                    Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .multilineTextAlignment(.center)
                            .frame(width: 84)
                        }
                    }
                }
            }
            Text(meta.source == "TMDB"
                 ? "Information from TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB."
                 : "Information from \(meta.source)")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metaLine(_ item: VideoItem, info: MediaInfo?) -> String {
        var parts: [String] = []
        if let info {
            if info.duration > 0 { parts.append(Self.durationText(info.duration)) }
            if !info.resolutionLabel.isEmpty { parts.append(info.resolutionLabel) }
        }
        parts.append(item.ext)
        parts.append(item.size.fileSizeText)
        return parts.joined(separator: "  ·  ")
    }

    private static func durationText(_ seconds: Double) -> String {
        let m = Int(seconds / 60)
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
    }

    private func actionButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(Color(.secondarySystemBackground), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
            Text(value).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.footnote)
    }
}
