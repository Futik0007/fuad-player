import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A video picked from the photo library, copied into the app's Documents folder.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let name = received.file.lastPathComponent
            var target = documents.appendingPathComponent(name)
            let base = target.deletingPathExtension().lastPathComponent
            let ext = target.pathExtension
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                target = documents.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
                n += 1
            }
            try FileManager.default.copyItem(at: received.file, to: target)
            return PickedMovie(url: target)
        }
    }
}

/// "+" menu: import from Files or from Photos.
struct ImportMenu: View {
    @EnvironmentObject private var library: Library
    @Binding var showFileImporter: Bool
    @State private var picked: [PhotosPickerItem] = []
    @State private var showPhotos = false

    var body: some View {
        Menu {
            Button { showFileImporter = true } label: { Label("From Files", systemImage: "folder") }
            Button { showPhotos = true } label: { Label("From Photos", systemImage: "photo.on.rectangle") }
        } label: {
            if library.isImporting { ProgressView() } else { Image(systemName: "plus.circle.fill").font(.title3) }
        }
        .disabled(library.isImporting)
        .photosPicker(isPresented: $showPhotos, selection: $picked, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: picked) { items in
            guard !items.isEmpty else { return }
            library.isImporting = true
            Task {
                var count = 0
                for item in items {
                    if (try? await item.loadTransferable(type: PickedMovie.self)) != nil { count += 1 }
                }
                await MainActor.run {
                    picked = []
                    library.isImporting = false
                    library.reload()
                    if count == 0 { library.message = "Couldn't import the selected videos." }
                }
            }
        }
    }
}
