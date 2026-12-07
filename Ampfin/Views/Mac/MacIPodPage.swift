// MacIPodPage.swift
// The "iPod" section: which volume is the iPod, what to put on it, in which format, and the
// Sincronizza button. Artists, albums and playlists are added from their context menus
// (IPodMenuItems).

#if os(macOS)
import SwiftUI

/// "Aggiungi all'iPod" / "Togli dall'iPod", for the context menu of an artist, album or playlist.
struct IPodMenuItems: View {
    @ObservedObject private var selection = IPodSelection.shared
    let kind: IPodSelectionEntry.Kind
    let id: String
    let name: String

    var body: some View {
        let selected = selection.contains(kind, id: id)
        Button {
            selection.toggle(kind, id: id, name: name)
        } label: {
            Label(selected ? "Togli dall'iPod" : "Aggiungi all'iPod", systemImage: selected ? "minus.circle" : "ipod")
        }
    }
}

struct MacIPodPage: View {
    @EnvironmentObject var viewModel: JellyfinViewModel
    @ObservedObject private var volume = IPodVolume.shared
    @ObservedObject private var selection = IPodSelection.shared
    @ObservedObject private var sync = IPodSync.shared
    @ObservedObject private var check = IPodLibraryCheck.shared
    @AppStorage(IPodFormat.storageKey) private var formatRaw = IPodFormat.aac256.rawValue
    @AppStorage(IPodLibraryCheck.skipDuplicatesKey) private var skipDuplicates = true
    @State private var confirmHeal = false

    private var format: IPodFormat { IPodFormat(rawValue: formatRaw) ?? .aac256 }

    /// Changes whenever the numbers in the list have to be worked out again.
    private var statsKey: String {
        selection.entries.map(\.id).joined(separator: ",") + "|\(formatRaw)|\(viewModel.audioItems.count)|\(selection.dynamicKey)"
            + "|\(viewModel.favoriteTrackIds.count)|\(viewModel.favoriteAlbumIds.count)|\(viewModel.albums.count)"
            + "|\(viewModel.recentlyPlayedTracks.first?.Id ?? "")"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                MacPageHeader(title: "iPod", subtitle: "Copia sull'iPod con Rockbox la musica che scegli")
                volumeSection
                librarySection
                automaticSection
                selectionSection
                formatSection
                syncSection
            }
            .padding(28)
        }
        .macScrollTracking()
        .navigationTitle("iPod")
        .onAppear { volume.refresh() }
        .task(id: statsKey) { await sync.refreshStats(viewModel: viewModel) }
        .task { await viewModel.fetchRecentlyPlayedTracksIfNeeded() }
        // The check runs when the page opens with the iPod there, and when it gets plugged in.
        .task(id: volume.isConnected) {
            if volume.isConnected, !sync.isRunning { check.run(viewModel: viewModel) }
        }
        // The selection and the library change often: only the analysis is redone, not the walk.
        .onChange(of: sync.selectedIds) { check.reanalyze(viewModel: viewModel) }
        .onChange(of: viewModel.audioItems.count) { check.reanalyze(viewModel: viewModel) }
        .onChange(of: skipDuplicates) { check.reanalyze(viewModel: viewModel) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { refreshButton }
            ToolbarItem(placement: .primaryAction) { toolbarSync }
        }
    }

    /// Looks at the volume and the files on it again.
    private func refreshAll() {
        volume.refresh()
        check.run(viewModel: viewModel)
    }

    private var refreshButton: some View {
        Button {
            refreshAll()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .help("Aggiorna")
        .disabled(sync.isRunning || check.isScanning)
    }

    // MARK: - Toolbar

    @ViewBuilder
    private var toolbarSync: some View {
        if sync.isRunning {
            let progress = sync.progress ?? IPodProgress()
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if progress.phase == .copying || progress.phase == .removing {
                    Text("\(min(progress.done, progress.total))/\(progress.total)")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                Button("Annulla") { sync.cancel() }
            }
        } else {
            Button {
                sync.start(viewModel: viewModel)
            } label: {
                Label("Sincronizza", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!volume.isConnected)
            .help(volume.isConnected ? "Sincronizza l'iPod" : "Collega l'iPod per sincronizzare")
        }
    }

    // MARK: - Volume

    private var volumeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MacSectionTitle(title: "Volume")
            HStack(spacing: 14) {
                Image(systemName: "ipod")
                    .font(.system(size: 34))
                    .foregroundStyle(volume.isConnected ? Color.accentColor : Color.secondary)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 3) {
                    if let name = volume.name {
                        Text(name).font(.headline)
                        HStack(spacing: 6) {
                            Circle().fill(volume.isConnected ? Color.green : Color.red).frame(width: 8, height: 8)
                            Text(volume.isConnected ? "Collegato" : "Non collegato")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        if let free = volume.freeBytes, let total = volume.totalBytes {
                            Text("\(Self.size(Int64(free))) liberi su \(Self.size(Int64(total)))")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Nessun iPod scelto").font(.headline)
                        Text("Collega l'iPod e scegli il suo volume (quello con la cartella .rockbox).")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 12)
                if volume.hasVolume {
                    Button {
                        refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Aggiorna")
                    .disabled(sync.isRunning || check.isScanning)
                }
                Button(volume.hasVolume ? "Cambia iPod…" : "Scegli iPod…") { volume.choose() }
                if volume.hasVolume {
                    Button("Dimentica", role: .destructive) { volume.forget() }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if let message = volume.message {
                Text(message).font(.callout).foregroundStyle(.red)
            }
        }
    }

    // MARK: - Library check

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                MacSectionTitle(title: "Libreria")
                if check.isScanning {
                    ProgressView().controlSize(.small)
                    if let progress = check.scanProgress, progress.total > 0 {
                        Text("Leggo i tag: \(progress.done) di \(progress.total)")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Controlla") { check.run(viewModel: viewModel) }
                    .disabled(!volume.isConnected || check.isScanning || sync.isRunning)
            }
            Toggle("Salta i brani che hai già sull'iPod", isOn: $skipDuplicates)
            Text("Confronta i tuoi file in /Musica con la libreria (titolo, artista, album, durata) e non copia i brani che ci sono già.")
                .font(.callout).foregroundStyle(.secondary)
            if let message = check.message, !check.isScanning {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            if let report = check.report {
                libraryReport(report)
            }
        }
    }

    private func libraryReport(_ report: IPodLibraryReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                infoRow("Sull'iPod", "\(Self.songs(report.ampfinSongs + report.userSongs)) · \(Self.size(report.ampfinBytes + report.userBytes))", striped: true)
                infoRow("Da Ampfin", "\(Self.songs(report.ampfinSongs)) · \(Self.size(report.ampfinBytes))", striped: false)
                infoRow("Tuoi", "\(Self.songs(report.userSongs)) · \(Self.size(report.userBytes))", striped: true)
                infoRow("Dei tuoi, in Jellyfin", "\(report.userInJellyfin) su \(report.userSongs)", striped: false)
                infoRow("Dei tuoi, non in Jellyfin", "\(report.userSongs - report.userInJellyfin)", striped: true)
            }

            disclosure("Doppioni: \(report.duplicates.count)", empty: report.duplicates.isEmpty,
                       emptyText: "Nessun brano è due volte sull'iPod.") {
                ForEach(report.duplicates.prefix(Self.listLimit)) { duplicate in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(duplicate.artist.isEmpty ? "Artista sconosciuto" : duplicate.artist) – \(duplicate.title)").lineLimit(1)
                        ForEach(duplicate.paths, id: \.self) { path in
                            Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }
                moreLine(report.duplicates.count)
            }
            healSection(report)

            if !report.ownedSelected.isEmpty {
                disclosure("Selezionati che hai già come file tuoi: \(report.ownedSelected.count)", empty: false, emptyText: "") {
                    Text(skipDuplicates ? "Non verranno copiati." : "Con l'interruttore spento verranno copiati lo stesso.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(report.ownedSelected.prefix(Self.listLimit)) { song in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(song.artist.isEmpty ? "Artista sconosciuto" : song.artist) – \(song.title)").lineLimit(1)
                            Text(song.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    moreLine(report.ownedSelected.count)
                }
            }

            disclosure("Da copiare: \(Self.songs(report.toCopyTracks)) · \(Self.size(report.toCopyBytes))", empty: report.toCopy.isEmpty,
                       emptyText: "Tutto quello che hai selezionato è già sull'iPod.") {
                ForEach(report.toCopy.prefix(Self.listLimit)) { group in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(group.album).lineLimit(1)
                            if !group.artist.isEmpty { Text(group.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Spacer(minLength: 12)
                        Text("\(Self.songs(group.tracks)) · \(Self.size(group.bytes))")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                moreLine(report.toCopy.count)
            }

            let groups = [("Altri album degli artisti che hai già", report.sameArtist),
                          ("Album preferiti che mancano", report.favorites),
                          ("Gli album che ascolti di più", report.mostPlayed)]
            if groups.contains(where: { !$0.1.isEmpty }) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Potresti aggiungere").font(.headline)
                    ForEach(groups, id: \.0) { title, suggestions in
                        if !suggestions.isEmpty {
                            Text(title).font(.callout).foregroundStyle(.secondary).padding(.top, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                                    suggestionRow(suggestion, striped: index.isMultiple(of: 2))
                                }
                            }
                        }
                    }
                }
            }
            if report.hiddenSuggestions > 0 {
                HStack(spacing: 6) {
                    Text(report.hiddenSuggestions == 1 ? "1 album nascosto" : "\(report.hiddenSuggestions) album nascosti")
                    Text("·")
                    Button("Mostra di nuovo") { check.clearSnoozes(viewModel: viewModel) }
                        .buttonStyle(.link)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
            }
        }
    }

    /// "Sistema i doppioni": the Ampfin copy of a song the user has as a file goes, in a sync.
    @ViewBuilder
    private func healSection(_ report: IPodLibraryReport) -> some View {
        let healable = report.healable
        let bytes = healable.reduce(Int64(0)) { $0 + ($1.ampfinSize ?? 0) }
        VStack(alignment: .leading, spacing: 6) {
            if !healable.isEmpty {
                Button {
                    confirmHeal = true
                } label: {
                    Label("Sistema i doppioni (\(healable.count) · liberi \(Self.size(bytes)))", systemImage: "wand.and.stars")
                }
                .disabled(!volume.isConnected || sync.isRunning || check.isScanning)
                .confirmationDialog("Sistema i doppioni", isPresented: $confirmHeal) {
                    Button(healable.count == 1 ? "Togli 1 copia Ampfin" : "Togli \(healable.count) copie Ampfin", role: .destructive) {
                        sync.start(viewModel: viewModel, healDuplicates: true)
                    }
                    Button("Annulla", role: .cancel) {}
                } message: {
                    Text("Sull'iPod verranno tolte \(healable.count) copie scritte da Ampfin (circa \(Self.size(bytes))). I tuoi file restano dove sono e le playlist useranno quelli. Poi parte una sincronizzazione.")
                }
            }
            if report.duplicates.count > healable.count {
                Text("I doppioni fatti da due tuoi file sono solo elencati: Ampfin non cancella i tuoi file.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
    }

    private func infoRow(_ title: String, _ value: String, striped: Bool) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(striped ? AnyShapeStyle(.primary.opacity(0.035)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func suggestionRow(_ suggestion: IPodSuggestion, striped: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "square.stack")
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(suggestion.album).lineLimit(1)
                Text([suggestion.artist, suggestion.detail].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            Text("\(Self.songs(suggestion.tracks)) · \(Self.size(suggestion.bytes))")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            Button("Non ora") {
                check.snooze(albumId: suggestion.albumId, viewModel: viewModel)
            }
            .help("Nascondi questo album per 30 giorni")
            Button("Aggiungi all'iPod") {
                selection.toggle(.album, id: suggestion.albumId, name: suggestion.album)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(striped ? AnyShapeStyle(.primary.opacity(0.035)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    /// An expandable list; without anything to show it is a plain line.
    @ViewBuilder
    private func disclosure<Content: View>(_ title: String, empty: Bool, emptyText: String,
                                           @ViewBuilder content: @escaping () -> Content) -> some View {
        if empty {
            HStack(spacing: 8) {
                Text(title).fontWeight(.semibold)
                Text(emptyText).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 12)
        } else {
            DisclosureGroup {
                LazyVStack(alignment: .leading, spacing: 8) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            } label: {
                Text(title).fontWeight(.semibold)
            }
            .padding(.horizontal, 12)
        }
    }

    @ViewBuilder
    private func moreLine(_ count: Int) -> some View {
        if count > Self.listLimit {
            Text("…e altri \(count - Self.listLimit)").font(.callout).foregroundStyle(.secondary)
        }
    }

    /// A list of thousands of rows would make the page heavy to open.
    private static let listLimit = 200

    private static func songs(_ count: Int) -> String {
        count == 1 ? "1 brano" : "\(count) brani"
    }

    // MARK: - Automatic sources

    private var automaticSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MacSectionTitle(title: "Automatici")
            Text("Si aggiornano da soli a ogni sincronizzazione: quello che esce dall'elenco viene tolto dall'iPod, se nessun'altra voce lo vuole.")
                .font(.callout).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(IPodDynamicSource.allCases.enumerated()), id: \.element.id) { index, source in
                    automaticRow(source, striped: index.isMultiple(of: 2))
                }
            }
        }
    }

    private func automaticRow(_ source: IPodDynamicSource, striped: Bool) -> some View {
        let on = Binding(get: { selection.isOn(source) }, set: { selection.setOn(source, $0) })
        return HStack(spacing: 12) {
            Image(systemName: source.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(source.title).lineLimit(1)
                Text(source.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let choices = source.countChoices {
                Picker("Quanti", selection: Binding(get: { selection.count(source) }, set: { selection.setCount(source, $0) })) {
                    ForEach(choices, id: \.self) { Text("\($0)").tag($0) }
                }
                .labelsHidden()
                .frame(width: 70)
                .disabled(!on.wrappedValue)
            }
            if let stats = sync.stats[source.statsKey] {
                Text("\(stats.tracks == 1 ? "1 brano" : "\(stats.tracks) brani") · \(Self.size(stats.bytes))")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .frame(minWidth: 130, alignment: .trailing)
            } else {
                ProgressView().controlSize(.small)
            }
            Toggle(source.title, isOn: on).labelsHidden().toggleStyle(.switch)
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(striped ? AnyShapeStyle(.primary.opacity(0.035)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: - Selection

    private var selectionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MacSectionTitle(title: "Selezione")
            if selection.entries.isEmpty {
                Text("Niente ancora: tasto destro su un artista, un album o una playlist e scegli “Aggiungi all'iPod”.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(selection.entries.enumerated()), id: \.element.id) { index, entry in
                        row(entry, striped: index.isMultiple(of: 2))
                    }
                }
            }
            if !selection.entries.isEmpty || !selection.enabledSources.isEmpty { totalLine }
        }
    }

    private func row(_ entry: IPodSelectionEntry, striped: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).lineLimit(1)
                Text(entry.kind.label).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let stats = sync.stats[entry.id] {
                Text("\(stats.tracks == 1 ? "1 brano" : "\(stats.tracks) brani") · \(Self.size(stats.bytes))")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Button {
                selection.remove(entry)
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Togli dall'iPod")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(striped ? AnyShapeStyle(.primary.opacity(0.035)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var totalLine: some View {
        let total = sync.total.bytes
        let free = volume.freeBytes
        let tooBig = free.map { total > $0 } ?? false
        return HStack {
            Text("Totale stimato: \(sync.total.tracks) brani · \(Self.size(total))")
            if let free { Text("· liberi sull'iPod: \(Self.size(free))") }
            if tooBig { Text("Non ci sta").foregroundStyle(.red).fontWeight(.semibold) }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
    }

    // MARK: - Format

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            MacSectionTitle(title: "Formato")
            Picker("Formato dei file lossless", selection: $formatRaw) {
                ForEach(IPodFormat.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .frame(maxWidth: 420)
            Text("I file lossy (mp3, m4a, aac, ogg, opus) vengono sempre copiati così come sono. L'AAC consuma un po' più batteria dell'MP3 su questo iPod.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Sync

    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacSectionTitle(title: "Sincronizzazione")
            if sync.isRunning {
                runningView
            } else {
                Button {
                    sync.start(viewModel: viewModel)
                } label: {
                    Label("Sincronizza", systemImage: "arrow.triangle.2.circlepath").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!volume.isConnected)
                if !volume.isConnected {
                    Text("Collega l'iPod per sincronizzare.").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let summary = sync.summary { summaryView(summary) }
        }
    }

    private var runningView: some View {
        let progress = sync.progress ?? IPodProgress()
        return VStack(alignment: .leading, spacing: 8) {
            switch progress.phase {
            case .preparing:
                ProgressView().controlSize(.small)
                Text("Preparo l'elenco dei brani…")
            case .removing:
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                Text("Tolgo i brani non più selezionati: \(progress.done) di \(progress.total)")
            case .copying:
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                Text("Brano \(min(progress.done + 1, progress.total)) di \(progress.total) · \(Self.size(progress.bytes)) scritti")
                if let title = progress.currentTitle {
                    Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            case .playlists:
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                Text("Scrivo le playlist…")
            }
            Button("Annulla", role: .cancel) { sync.cancel() }
        }
        .frame(maxWidth: 520, alignment: .leading)
    }

    private func summaryView(_ summary: IPodSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reason = summary.stopReason {
                Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            HStack(spacing: 18) {
                Text("Aggiunti: \(summary.added)")
                Text("Rimossi: \(summary.removed)")
                Text("Saltati: \(summary.skipped)")
                Text("Doppioni saltati: \(summary.duplicates)")
                if summary.healed > 0 { Text("Doppioni sistemati: \(summary.healed)") }
                Text("Errori: \(summary.errors.count)")
            }
            .monospacedDigit()
            if !summary.errors.isEmpty {
                DisclosureGroup("Dettagli") {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(summary.errors.prefix(200).enumerated()), id: \.offset) { _, error in
                            Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .frame(maxWidth: 620)
            }
            Text("Sull'iPod: Impostazioni › Impostazioni generali › Database › Inizializza ora (o attiva Aggiornamento automatico).")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }
}
#endif
