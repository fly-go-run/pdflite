import Foundation
import Observation
import os.log

struct RecentFile: Identifiable, Codable, Hashable {
    let url: URL
    var lastOpenedAt: Date

    var id: String { url.standardizedFileURL.path }
    var displayName: String { RemoteDocumentLibrary.displayName(forFileName: url.lastPathComponent) }
    /// The bookshelf card's title: `displayName` without the arXiv id and file-name underscores.
    var shelfTitle: String { BookshelfTitle.clean(displayName) }

    init(url: URL, lastOpenedAt: Date = Date()) {
        self.url = url
        self.lastOpenedAt = lastOpenedAt
    }

    enum CodingKeys: String, CodingKey {
        case url
        case lastOpenedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(URL.self, forKey: .url)
        lastOpenedAt = try container.decodeIfPresent(Date.self, forKey: .lastOpenedAt) ?? .distantPast
    }
}

@MainActor
@Observable
final class RecentFilesService {
    static let shared = RecentFilesService()

    private let logger = Logger(subsystem: "com.pdflite.app", category: "RecentFiles")
    private let storageKey = "RecentFiles.v1"
    static let defaultMaxItems = 30
    private let maxItems: Int
    private let defaults: UserDefaults

    private(set) var recentFiles: [RecentFile] = []

    init(defaults: UserDefaults = .standard, maxItems: Int = RecentFilesService.defaultMaxItems) {
        self.defaults = defaults
        self.maxItems = max(1, maxItems)
        load()
    }

    func add(_ url: URL) {
        guard url.pathExtension.lowercased() == "pdf" else { return }
        let canonical = url.standardizedFileURL
        var updated = recentFiles.filter { $0.url.standardizedFileURL != canonical }
        updated.insert(RecentFile(url: canonical, lastOpenedAt: Date()), at: 0)
        if updated.count > maxItems {
            updated = Array(updated.prefix(maxItems))
        }
        recentFiles = updated
        save()
    }

    func remove(_ recent: RecentFile) {
        remove(url: recent.url)
    }

    func remove(url: URL) {
        let canonical = url.standardizedFileURL
        guard recentFiles.contains(where: { $0.url.standardizedFileURL == canonical }) else { return }
        recentFiles.removeAll { $0.url.standardizedFileURL == canonical }
        save()
    }

    func clear() {
        recentFiles = []
        defaults.removeObject(forKey: storageKey)
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey) else { return }
        do {
            let decoded = try JSONDecoder().decode([RecentFile].self, from: data)
            recentFiles = decoded.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        } catch {
            logger.error("Failed to decode recent files: \(error.localizedDescription)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(recentFiles)
            defaults.set(data, forKey: storageKey)
        } catch {
            logger.error("Failed to encode recent files: \(error.localizedDescription)")
        }
    }
}

/// Turns a stored file name into a readable shelf title. Downloads are saved as
/// "Title [2412.19437v2].pdf" and local files often as "Some_Paper_Name.pdf"; on a 130pt card
/// the id and the underscores take the room the title needs.
enum BookshelfTitle {
    static func clean(_ name: String) -> String {
        var title = name
        if let match = title.wholeMatch(
            of: #/(?<title>.*\S)\s*\[(?:arXiv[:\s]*)?\d{4}\.\d{4,5}(?:v\d+)?\]/#
        ) {
            title = String(match.output.title)
        }
        // Only a name with no spaces at all is a file-name style; leave "A_B and C" alone.
        if !title.contains(" "), title.contains("_") {
            title = title.split(separator: "_", omittingEmptySubsequences: true).joined(separator: " ")
        }
        return title
    }
}
