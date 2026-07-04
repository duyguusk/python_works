import CoreTransferable
import UniformTypeIdentifiers

/// Wraps a video picked via `PhotosPicker` so the received bytes are copied
/// into the app's own sandbox as a plain local file URL we can edit with
/// AVFoundation (the picker's in-memory representation isn't durable).
struct Movie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = URL.documentsDirectory.appending(path: "ImportedVideos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appending(path: "movie-\(UUID().uuidString).mov")
            if FileManager.default.fileExists(atPath: copy.path) {
                try FileManager.default.removeItem(at: copy)
            }
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
