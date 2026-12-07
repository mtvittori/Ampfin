// IPodLibraryCheck.swift
// Looks at what is on the iPod besides what this app put there: reads the tags of the user's own
// audio files in /Musica, matches them with the Jellyfin library, and works out the duplicates,
// what is still to be copied and which albums could be added. Everything heavy runs off the main
// actor; the tags of a file are read once (cache keyed by path, size and modification date).
// The same matching lets the sync skip songs the user already has (IPodWorker).

#if os(macOS)
import AVFoundation
import Foundation

// MARK: - Matching

/// What identifies a song: normalized title, performers and album, plus the length.
struct IPodSongSig: Sendable {
    /// As the tags (or the library) wrote them, for the lists.
    let title: String
    let artist: String
    let titleKey: String
    /// The first is the main performer; the others are the other credits of the same song.
    let artistKeys: [String]
    let albumKey: String?
    let duration: Double?

    /// `otherArtists`: more credits of the song (the album artist), matched like the main ones.
    init(title: String, artist: String?, otherArtists: [String] = [], album: String?, duration: Double?) {
        self.title = title
        self.artist = artist ?? ""
        titleKey = IPodMatch.titleKey(title)
        var keys = artist.map(IPodMatch.artistKeys) ?? []
        for key in otherArtists.flatMap(IPodMatch.artistKeys) where !keys.contains(key) { keys.append(key) }
        artistKeys = keys
        albumKey = album.flatMap(IPodMatch.albumKey)
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
}

enum IPodMatch {
    /// Two lengths this close are the same recording (VBR files report slightly different ones).
    static let durationTolerance = 3.0

    // Compiled once: compiling a regular expression per song is most of the cost on 20k songs.
    private static func regex(_ pattern: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }
    private static let brackets = regex(#"\[[^\]]*\]"#)
    private static let parenFeat = regex(#"\(\s*(?:feat|ft|featuring|with)\b[^)]*\)"#)
    private static let parenRemaster = regex(#"\([^)]*remaster[^)]*\)"#)
    private static let dashRemaster = regex(#"\s[-–—]\s+[^-–—]*remaster.*$"#)
    private static let plainFeat = regex(#"\s(?:feat\.?|ft\.?|featuring)\s.*$"#)
    private static let apostrophes: Set<Unicode.Scalar> = ["'", "\u{2019}", "\u{2018}", "\u{02BC}", "`"]
    private static let placeholderArtists: Set<String> = ["unknown", "unknown artist", "artista sconosciuto", "sconosciuto"]

    private static func strip(_ expression: NSRegularExpression, _ text: String) -> String {
        expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    /// Lowercase, no accents, punctuation as a single space ("AC/DC" and "AC_DC" agree).
    static func squash(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
        var result = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            if apostrophes.contains(scalar) { continue }
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSpace, !result.isEmpty { result.append(" ") }
                pendingSpace = false
                result.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return String(result)
    }

    /// Title without "(feat. …)", "[…]", "(… remaster …)", "- 2011 Remaster", " feat. …".
    static func titleKey(_ raw: String) -> String {
        var text = raw
        text = strip(brackets, text)
        text = strip(parenFeat, text)
        text = strip(parenRemaster, text)
        text = dashRemaster.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        text = plainFeat.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        let key = squash(text)
        // A title that was only brackets keeps its own words.
        return key.isEmpty ? squash(raw) : key
    }

    /// Album name for comparing: the same cleaning as a title.
    static func albumKey(_ raw: String) -> String? {
        let key = titleKey(raw)
        return key.isEmpty ? nil : key
    }

    /// Keys of the credits in a name, main performer first. The artist merge's key does the case,
    /// accents, trailing "(…)" and "Beatles, The"; its credit split finds "A feat. B", "A, B".
    static func artistKeys(_ raw: String) -> [String] {
        var keys: [String] = []
        func add(_ name: String) {
            var key = squash(ArtistMergeStore.key(name))
            if key.hasPrefix("the "), key.count > 4 { key = String(key.dropFirst(4)) }
            if !key.isEmpty, !placeholderArtists.contains(key), !keys.contains(key) { keys.append(key) }
        }
        // "Beatles, The" is one name, not two credits.
        let parts = raw.lowercased().hasSuffix(", the") ? [] : ArtistMergeStore.creditParts(raw) { _ in false }
        for part in parts.isEmpty ? [raw] : parts { add(part) }
        if !parts.isEmpty { add(raw) }
        return keys
    }

    /// Same title, a performer in common, a length within the tolerance when both are known.
    /// When both albums are known and differ, only the same length vouches for the match.
    static func matches(_ a: IPodSongSig, _ b: IPodSongSig) -> Bool {
        guard !a.titleKey.isEmpty, a.titleKey == b.titleKey else { return false }
        guard a.artistKeys.contains(where: { b.artistKeys.contains($0) }) else { return false }
        var sameLength = false
        if let x = a.duration, let y = b.duration {
            guard abs(x - y) <= durationTolerance else { return false }
            sameLength = true
        }
        if let x = a.albumKey, let y = b.albumKey, !(x.hasPrefix(y) || y.hasPrefix(x)) { return sameLength }
        return true
    }
}

extension IPodSongSig {
    /// A song the sync is about to copy.
    init(track: IPodTrack) {
        self.init(title: track.title, artist: track.artist, otherArtists: [track.albumArtist], album: track.album, duration: track.duration)
    }
}

/// A file of the user's in /Musica (one that is not in the manifest).
struct IPodUserFile: Sendable {
    /// From the volume root, like the manifest's paths.
    let path: String
    let size: Int64
    let sig: IPodSongSig
}

/// The user's files looked up by title, to ask "do I have this song already?".
struct IPodUserIndex: Sendable {
    let files: [IPodUserFile]
    private let byTitle: [String: [Int]]

    init(files: [IPodUserFile]) {
        self.files = files
        var index: [String: [Int]] = [:]
        for (position, file) in files.enumerated() { index[file.sig.titleKey, default: []].append(position) }
        byTitle = index
    }

    func match(_ sig: IPodSongSig) -> IPodUserFile? {
        byTitle[sig.titleKey]?.lazy.map { files[$0] }.first { IPodMatch.matches(sig, $0.sig) }
    }

    func matches(_ sig: IPodSongSig) -> [IPodUserFile] {
        (byTitle[sig.titleKey] ?? []).map { files[$0] }.filter { IPodMatch.matches(sig, $0.sig) }
    }
}

// MARK: - Reading the files

/// Tags in memory, so opening the page again doesn't read the iPod once more.
private final class IPodTagCache: @unchecked Sendable {
    static let shared = IPodTagCache()
    private let lock = NSLock()
    private var entries: [String: IPodSongSig] = [:]

    func get(_ key: String) -> IPodSongSig? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    func set(_ key: String, _ sig: IPodSongSig) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = sig
    }
}

enum IPodTagReader {
    static let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "ogg", "opus", "wav", "aiff", "aif"]

    /// Tags first; what they lack comes from the names: "/Musica/<Artist>/<Year - Album>/03 Title.ext",
    /// or "Artist - Title.ext" when the file name says so.
    static func signature(of url: URL, path: String) async -> IPodSongSig {
        var title: String?
        var artist: String?
        var album: String?
        var albumArtist: String?
        var duration: Double?

        let asset = AVURLAsset(url: url)
        if let items = try? await asset.load(.commonMetadata) {
            title = await string(items, .commonIdentifierTitle)
            artist = await string(items, .commonIdentifierArtist)
            album = await string(items, .commonIdentifierAlbumName)
        }
        // FLAC and Ogg keep their tags as Vorbis comments, which AVFoundation leaves out of the
        // common ones. Read the format's own items then.
        if title == nil || artist == nil {
            for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
                guard let items = try? await asset.loadMetadata(for: format) else { continue }
                for item in items {
                    guard let id = item.identifier?.rawValue.uppercased(), let value = await text(item) else { continue }
                    switch id {
                    case "VORB/TITLE", "ID3/TIT2": title = title ?? value
                    case "VORB/ARTIST", "ID3/TPE1": artist = artist ?? value
                    case "VORB/ALBUM", "ID3/TALB": album = album ?? value
                    case "VORB/ALBUMARTIST", "ID3/TPE2": albumArtist = albumArtist ?? value
                    default: break
                    }
                }
            }
        }
        if let time = try? await asset.load(.duration), time.isNumeric { duration = time.seconds }

        let names = fromPath(path)
        if title == nil {
            title = names.title
            if artist == nil { artist = names.artist }
        }
        if artist == nil { artist = names.folderArtist }
        if album == nil { album = names.album }
        return IPodSongSig(title: title ?? names.title, artist: artist, otherArtists: albumArtist.map { [$0] } ?? [],
                           album: album, duration: duration)
    }

    private static func text(_ item: AVMetadataItem) async -> String? {
        guard let value = try? await item.load(.stringValue) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func string(_ items: [AVMetadataItem], _ identifier: AVMetadataIdentifier) async -> String? {
        for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
            if let value = await text(item) { return value }
        }
        return nil
    }

    struct PathNames {
        var title: String
        /// From "Artist - Title" in the file name.
        var artist: String?
        var folderArtist: String?
        var album: String?
    }

    static func fromPath(_ path: String) -> PathNames {
        let parts = path.split(separator: "/").map(String.init)
        var stem = ((parts.last ?? "") as NSString).deletingPathExtension
        // "03 ", "02-03 ", "7. ", "01_" in front.
        stem = stem.replacingOccurrences(of: #"^\d{1,3}(?:[-.]\d{1,3})?[\s._-]+"#, with: "", options: .regularExpression)
        var names = PathNames(title: stem.isEmpty ? ((parts.last ?? "") as NSString).deletingPathExtension : stem)
        if let range = stem.range(of: " - "), range.lowerBound > stem.startIndex, range.upperBound < stem.endIndex {
            names.artist = String(stem[..<range.lowerBound])
            names.title = String(stem[range.upperBound...])
        }
        // Folders below /Musica: [.., artist, album, file] or [album-or-artist, file].
        let folders = Array(parts.dropFirst().dropLast())
        if let last = folders.last {
            let cleaned = last.replacingOccurrences(of: #"^\d{4}\s*-\s*"#, with: "", options: .regularExpression)
            if folders.count >= 2 {
                names.album = cleaned
                names.folderArtist = folders[folders.count - 2]
            } else {
                names.folderArtist = cleaned
            }
        }
        return names
    }

    /// Reads every file, six at a time. `progress` gets (done, total) now and then.
    static func read(_ files: [(path: String, url: URL, size: Int64, modified: Date)],
                     progress: @escaping @Sendable (Int, Int) -> Void) async -> [IPodUserFile] {
        let total = files.count
        var result: [IPodUserFile] = []
        result.reserveCapacity(total)
        var done = 0
        await withTaskGroup(of: IPodUserFile.self) { group in
            var next = files.makeIterator()
            func spawn() {
                guard let file = next.next() else { return }
                group.addTask {
                    let key = "\(file.path)|\(file.size)|\(file.modified.timeIntervalSince1970)"
                    if let cached = IPodTagCache.shared.get(key) {
                        return IPodUserFile(path: file.path, size: file.size, sig: cached)
                    }
                    let sig = await signature(of: file.url, path: file.path)
                    IPodTagCache.shared.set(key, sig)
                    return IPodUserFile(path: file.path, size: file.size, sig: sig)
                }
            }
            for _ in 0..<6 { spawn() }
            while let file = await group.next() {
                result.append(file)
                done += 1
                if done % 10 == 0 || done == total { progress(done, total) }
                spawn()
            }
        }
        return result
    }
}

/// What a walk over /Musica found.
struct IPodScan: Sendable {
    var manifest = IPodManifest()
    var userFiles: [IPodUserFile] = []
    /// Set when the iPod can't be read (nothing else in the scan is worth trusting then).
    var error: String?
}

enum IPodScanner {
    static func scan(root: URL, progress: @escaping @Sendable (Int, Int) -> Void) async -> IPodScan {
        var scan = IPodScan()
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default

        let manifestURL = root.appendingPathComponent(String(IPodPaths.manifestPath.dropFirst()))
        if fm.fileExists(atPath: manifestURL.path) {
            guard let data = try? Data(contentsOf: manifestURL), let parsed = try? JSONDecoder().decode(IPodManifest.self, from: data) else {
                scan.error = "Non riesco a leggere \(IPodPaths.manifestPath) sull'iPod."
                return scan
            }
            scan.manifest = parsed
        }
        // FAT32 ignores case.
        let ours = Set(scan.manifest.items.values.map { $0.path.lowercased() })

        let music = root.appendingPathComponent(String(IPodPaths.musicFolder.dropFirst()), isDirectory: true)
        guard fm.fileExists(atPath: music.path) else { return scan }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = fm.enumerator(at: music, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            scan.error = "Non riesco a leggere la cartella \(IPodPaths.musicFolder) sull'iPod."
            return scan
        }
        var found: [(path: String, url: URL, size: Int64, modified: Date)] = []
        for case let url as URL in walker {
            guard IPodTagReader.audioExtensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = IPodPaths.musicFolder + url.path.dropFirst(music.path.count)
            if ours.contains(path.lowercased()) { continue }
            found.append((path, url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast))
        }
        scan.userFiles = await IPodTagReader.read(found, progress: progress)
        return scan
    }
}

// MARK: - Report

struct IPodDuplicate: Sendable, Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let paths: [String]
    /// Size of the Ampfin copy when the duplicate is a user file plus an Ampfin one; nil for two user files.
    var ampfinSize: Int64? = nil
}

/// A selected song the user already has as a file of their own.
struct IPodOwnedSelected: Sendable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let path: String
}

struct IPodCopyGroup: Sendable, Identifiable {
    let id: String
    let album: String
    let artist: String
    let tracks: Int
    let bytes: Int64
}

struct IPodSuggestion: Sendable, Identifiable {
    var id: String { albumId }
    let albumId: String
    let album: String
    let artist: String
    let tracks: Int
    let bytes: Int64
    let detail: String
}

struct IPodLibraryReport: Sendable {
    var ampfinSongs = 0
    var ampfinBytes: Int64 = 0
    var userSongs = 0
    var userBytes: Int64 = 0
    var userInJellyfin = 0
    var duplicates: [IPodDuplicate] = []
    /// Duplicates "Sistema i doppioni" can fix: the Ampfin copy goes, the user's file stays.
    var healable: [IPodDuplicate] { duplicates.filter { $0.ampfinSize != nil } }
    /// Suggested albums left out because they are snoozed.
    var hiddenSuggestions = 0
    var ownedSelected: [IPodOwnedSelected] = []
    var toCopy: [IPodCopyGroup] = []
    var toCopyTracks = 0
    var toCopyBytes: Int64 = 0
    var sameArtist: [IPodSuggestion] = []
    var favorites: [IPodSuggestion] = []
    var mostPlayed: [IPodSuggestion] = []
}

/// What the analysis needs from the library, as plain values.
struct IPodLibraryInput: Sendable {
    let items: [AudioItem]
    let albums: [AlbumItem]
    let favoriteAlbumIds: Set<String>
    let selectedIds: Set<String>
    let format: IPodFormat
    let skipDuplicates: Bool
    /// Albums hidden from the suggestions for now.
    let snoozedAlbumIds: Set<String>
}

/// Signatures of the library songs, kept between runs: 20k of them are worth not building twice.
private final class IPodLibrarySigCache: @unchecked Sendable {
    static let shared = IPodLibrarySigCache()
    private let lock = NSLock()
    private var entries: [String: (name: String, sig: IPodSongSig)] = [:]

    func sig(for item: AudioItem) -> IPodSongSig {
        lock.lock()
        let cached = entries[item.Id]
        lock.unlock()
        if let cached, cached.name == item.Name { return cached.sig }
        let artist = item.Artists.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") } ?? item.mainArtistName
        let sig = IPodSongSig(title: item.Name, artist: artist, otherArtists: item.AlbumArtists?.map(\.Name) ?? [],
                              album: item.Album, duration: item.duration)
        lock.lock()
        entries[item.Id] = (item.Name, sig)
        lock.unlock()
        return sig
    }
}

enum IPodAnalysis {
    static let suggestionLimit = 8

    static func analyze(scan: IPodScan, input: IPodLibraryInput) -> IPodLibraryReport {
        var report = IPodLibraryReport()
        let items = input.items
        let sigs = items.map(IPodLibrarySigCache.shared.sig(for:))
        let manifest = scan.manifest.items
        let users = scan.userFiles

        report.ampfinSongs = manifest.count
        report.ampfinBytes = manifest.values.reduce(0) { $0 + $1.size }
        report.userSongs = users.count
        report.userBytes = users.reduce(0) { $0 + $1.size }

        // Library songs by title, to find what each user file stands for.
        var libraryByTitle: [String: [Int]] = [:]
        for (position, sig) in sigs.enumerated() { libraryByTitle[sig.titleKey, default: []].append(position) }
        var ownedBy: [Int: IPodUserFile] = [:]
        for file in users {
            var found = false
            for position in libraryByTitle[file.sig.titleKey] ?? [] where IPodMatch.matches(file.sig, sigs[position]) {
                found = true
                if ownedBy[position] == nil { ownedBy[position] = file }
            }
            if found { report.userInJellyfin += 1 }
        }

        // Duplicates. An Ampfin file and a user file of the same song…
        for (position, file) in ownedBy {
            guard let ours = manifest[items[position].Id] else { continue }
            report.duplicates.append(IPodDuplicate(title: items[position].Name, artist: sigs[position].artist, paths: [ours.path, file.path], ampfinSize: ours.size))
        }
        // …and two user files of the same song.
        var usersByTitle: [String: [IPodUserFile]] = [:]
        for file in users { usersByTitle[file.sig.titleKey, default: []].append(file) }
        for group in usersByTitle.values where group.count > 1 {
            var clusters: [[IPodUserFile]] = []
            for file in group {
                if let index = clusters.firstIndex(where: { IPodMatch.matches(file.sig, $0[0].sig) }) {
                    clusters[index].append(file)
                } else {
                    clusters.append([file])
                }
            }
            for cluster in clusters where cluster.count > 1 {
                report.duplicates.append(IPodDuplicate(title: cluster[0].sig.title, artist: cluster[0].sig.artist, paths: cluster.map(\.path).sorted()))
            }
        }
        report.duplicates.sort { ($0.artist.lowercased(), $0.title.lowercased()) < ($1.artist.lowercased(), $1.title.lowercased()) }

        // Selected songs: already there as the user's file, or still to copy.
        let albumsById = Dictionary(input.albums.map { ($0.Id, $0) }, uniquingKeysWith: { first, _ in first })
        var toCopy: [String: (album: String, artist: String, tracks: Int, bytes: Int64)] = [:]
        for (position, item) in items.enumerated() where input.selectedIds.contains(item.Id) && manifest[item.Id] == nil {
            if let file = ownedBy[position] {
                report.ownedSelected.append(IPodOwnedSelected(id: item.Id, title: item.Name, artist: sigs[position].artist, path: file.path))
                if input.skipDuplicates { continue }
            }
            let key = item.AlbumId ?? "none"
            let album = item.AlbumId.flatMap { albumsById[$0] }
            var entry = toCopy[key] ?? (album?.Name ?? item.Album ?? "Senza album",
                                        album?.AlbumArtist ?? item.mainArtistName ?? "", 0, 0)
            entry.tracks += 1
            entry.bytes += IPodSync.makeTrackLight(item).estimatedBytes(for: input.format)
            toCopy[key] = entry
        }
        report.ownedSelected.sort { ($0.artist.lowercased(), $0.title.lowercased()) < ($1.artist.lowercased(), $1.title.lowercased()) }
        report.toCopy = toCopy.map { IPodCopyGroup(id: $0.key, album: $0.value.album, artist: $0.value.artist, tracks: $0.value.tracks, bytes: $0.value.bytes) }
            .sorted { ($0.artist.lowercased(), $0.album.lowercased()) < ($1.artist.lowercased(), $1.album.lowercased()) }
        report.toCopyTracks = report.toCopy.reduce(0) { $0 + $1.tracks }
        report.toCopyBytes = report.toCopy.reduce(0) { $0 + $1.bytes }

        suggest(into: &report, items: items, sigs: sigs, albumsById: albumsById, ownedBy: ownedBy, scan: scan, input: input)
        return report
    }

    /// Albums that could go on the iPod: those of artists already there, the favorites, the most played.
    private static func suggest(into report: inout IPodLibraryReport, items: [AudioItem], sigs: [IPodSongSig],
                                albumsById: [String: AlbumItem], ownedBy: [Int: IPodUserFile],
                                scan: IPodScan, input: IPodLibraryInput) {
        var tracksOf: [String: [Int]] = [:]
        for (position, item) in items.enumerated() {
            if let albumId = item.AlbumId { tracksOf[albumId, default: []].append(position) }
        }
        func artistName(_ albumId: String) -> String {
            albumsById[albumId]?.AlbumArtist ?? tracksOf[albumId]?.first.flatMap { items[$0].mainArtistName } ?? ""
        }
        func artistKey(_ albumId: String) -> String { IPodMatch.artistKeys(artistName(albumId)).first ?? "" }

        // Songs of each artist already on the iPod: Ampfin's, the user's matched ones, the user's others.
        var onIPodArtists: [String: Int] = [:]
        var onIPodCount: [String: Int] = [:]
        var selectedCount: [String: Int] = [:]
        var plays: [String: Int] = [:]
        for (albumId, positions) in tracksOf {
            let key = artistKey(albumId)
            for position in positions {
                let id = items[position].Id
                if scan.manifest.items[id] != nil || ownedBy[position] != nil {
                    onIPodCount[albumId, default: 0] += 1
                    onIPodArtists[key, default: 0] += 1
                }
                if input.selectedIds.contains(id) { selectedCount[albumId, default: 0] += 1 }
                plays[albumId, default: 0] += items[position].UserData?.PlayCount ?? 0
            }
        }
        let libraryTitles = Set(sigs.map(\.titleKey))
        for file in scan.userFiles where !libraryTitles.contains(file.sig.titleKey) {
            if let key = file.sig.artistKeys.first { onIPodArtists[key, default: 0] += 1 }
        }

        // An album can be in more than one group; it is counted once.
        var hidden = Set<String>()
        func snoozed(_ albumId: String) -> Bool {
            let isSnoozed = input.snoozedAlbumIds.contains(albumId)
            if isSnoozed { hidden.insert(albumId) }
            return isSnoozed
        }
        func covered(_ albumId: String) -> Bool {
            let count = tracksOf[albumId]?.count ?? 0
            return count == 0 || (onIPodCount[albumId] ?? 0) * 2 > count || (selectedCount[albumId] ?? 0) * 2 > count
        }
        func suggestion(_ albumId: String, _ detail: String) -> IPodSuggestion? {
            guard let album = albumsById[albumId], let positions = tracksOf[albumId] else { return nil }
            return IPodSuggestion(
                albumId: albumId, album: album.Name, artist: artistName(albumId), tracks: positions.count,
                bytes: positions.reduce(0) { $0 + IPodSync.makeTrackLight(items[$1]).estimatedBytes(for: input.format) },
                detail: detail)
        }
        let compilations: Set<String> = ["various artists", "artisti vari", "va"]

        let sameArtist = tracksOf.keys
            .filter { albumsById[$0] != nil && !covered($0) && !compilations.contains(artistKey($0)) && onIPodArtists[artistKey($0)] != nil && !snoozed($0) }
            .sorted { (onIPodArtists[artistKey($0)] ?? 0, tracksOf[$0]?.count ?? 0) > (onIPodArtists[artistKey($1)] ?? 0, tracksOf[$1]?.count ?? 0) }
        report.sameArtist = sameArtist.prefix(suggestionLimit).compactMap {
            let have = onIPodArtists[artistKey($0)] ?? 0
            return suggestion($0, have == 1 ? "Hai già 1 brano di \(artistName($0))" : "Hai già \(have) brani di \(artistName($0))")
        }

        let favorites = input.favoriteAlbumIds.filter { albumsById[$0] != nil && !covered($0) && !snoozed($0) }
            .sorted { (plays[$0] ?? 0, $1) > (plays[$1] ?? 0, $0) }
        report.favorites = favorites.prefix(suggestionLimit).compactMap { suggestion($0, "Album preferito") }

        let played = tracksOf.keys.filter { albumsById[$0] != nil && (plays[$0] ?? 0) > 0 && !covered($0) && !snoozed($0) }
            .sorted { (plays[$0] ?? 0, $1) > (plays[$1] ?? 0, $0) }
        report.mostPlayed = played.prefix(suggestionLimit).compactMap {
            let count = plays[$0] ?? 0
            return suggestion($0, count == 1 ? "1 ascolto" : "\(count) ascolti")
        }
        report.hiddenSuggestions = hidden.count
    }
}

// MARK: - Store

@MainActor
final class IPodLibraryCheck: ObservableObject {
    static let shared = IPodLibraryCheck()
    static let skipDuplicatesKey = "ipodSkipDuplicates"

    /// "Salta i brani che hai già sull'iPod": on unless the user turned it off.
    static var skipDuplicates: Bool {
        UserDefaults.standard.object(forKey: skipDuplicatesKey) as? Bool ?? true
    }

    @Published private(set) var isScanning = false
    /// Files whose tags have been read, out of all of them; nil outside the reading.
    @Published private(set) var scanProgress: (done: Int, total: Int)?
    @Published private(set) var report: IPodLibraryReport?
    @Published private(set) var message: String?

    /// The last walk over the iPod, so a change in the selection only needs the analysis again.
    private var scan: IPodScan?
    private var generation = 0

    // Albums hidden from the suggestions ("Non ora"): album id → until when, in seconds since 1970.
    static let snoozeKey = "ipodSuggestionSnooze"
    static let snoozeDays = 30.0
    private var snoozes: [String: Double]

    private init() {
        snoozes = UserDefaults.standard.dictionary(forKey: Self.snoozeKey) as? [String: Double] ?? [:]
        pruneSnoozes()
    }

    private func pruneSnoozes() {
        let now = Date().timeIntervalSince1970
        let live = snoozes.filter { $0.value > now }
        if live.count != snoozes.count {
            snoozes = live
            UserDefaults.standard.set(snoozes, forKey: Self.snoozeKey)
        }
    }

    /// Hides the album from the suggestions for 30 days.
    func snooze(albumId: String, viewModel: JellyfinViewModel) {
        snoozes[albumId] = Date().addingTimeInterval(Self.snoozeDays * 86_400).timeIntervalSince1970
        UserDefaults.standard.set(snoozes, forKey: Self.snoozeKey)
        reanalyze(viewModel: viewModel)
    }

    func clearSnoozes(viewModel: JellyfinViewModel) {
        snoozes = [:]
        UserDefaults.standard.removeObject(forKey: Self.snoozeKey)
        reanalyze(viewModel: viewModel)
    }

    private func input(_ viewModel: JellyfinViewModel) -> IPodLibraryInput {
        pruneSnoozes()
        return IPodLibraryInput(
            items: viewModel.audioItems, albums: viewModel.albums, favoriteAlbumIds: viewModel.favoriteAlbumIds,
            selectedIds: IPodSync.shared.selectedIds, format: IPodFormat.current, skipDuplicates: Self.skipDuplicates,
            snoozedAlbumIds: Set(snoozes.keys))
    }

    /// Walks the iPod again (tags already read are not read twice) and builds the report.
    func run(viewModel: JellyfinViewModel) {
        guard !isScanning else { return }
        let volume = IPodVolume.shared
        volume.refresh()
        guard let root = volume.url, volume.isConnected else {
            report = nil
            scan = nil
            message = "Collega l'iPod per controllare la libreria."
            return
        }
        isScanning = true
        scanProgress = nil
        message = nil
        generation += 1
        let mine = generation
        Task {
            let result = await Self.walk(root: root)
            guard mine == generation else { return }
            scan = result
            scanProgress = nil
            if let error = result.error {
                report = nil
                message = error
                isScanning = false
                return
            }
            let input = input(viewModel)
            let built = await Task.detached(priority: .utility) { IPodAnalysis.analyze(scan: result, input: input) }.value
            guard mine == generation else { return }
            report = built
            isScanning = false
        }
    }

    /// The analysis again with the current selection and library, on the walk already done.
    func reanalyze(viewModel: JellyfinViewModel) {
        guard !isScanning, let scan, scan.error == nil else { return }
        generation += 1
        let mine = generation
        let input = input(viewModel)
        Task {
            let built = await Task.detached(priority: .utility) { IPodAnalysis.analyze(scan: scan, input: input) }.value
            guard mine == generation, !isScanning else { return }
            report = built
        }
    }

    /// The user's files for the sync to compare against; nil when the iPod can't be read.
    func userIndex(root: URL) async -> IPodUserIndex? {
        let result = await Self.walk(root: root)
        guard result.error == nil else { return nil }
        scan = result
        return IPodUserIndex(files: result.userFiles)
    }

    private static func walk(root: URL) async -> IPodScan {
        await Task.detached(priority: .utility) {
            await IPodScanner.scan(root: root) { done, total in
                DispatchQueue.main.async { MainActor.assumeIsolated { IPodLibraryCheck.shared.scanProgress = (done, total) } }
            }
        }.value
    }
}
#endif
