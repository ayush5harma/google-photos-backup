import PhotosBackupCore
import SwiftUI

/// Albums: what is backed up, chosen album by album. The selection is the
/// shared one in accounts.json (selectedAlbumIDs), as on the Mac.
struct AlbumsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        content
            .navigationTitle("Albums")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await model.reloadAlbums() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                        .disabled(!model.canReadPhotos)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if !model.canReadPhotos {
            ContentUnavailableView {
                Label("Photos access is needed", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text(model.photosStatus == .notDetermined
                     ? "Photos Backup reads the albums you choose and uploads copies. It never changes your library."
                     : "Turn on Photos for Photos Backup in Settings.")
            } actions: {
                if model.photosStatus == .notDetermined {
                    Button("Allow Access") { Task { await model.requestPhotosAccess() } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Open Settings") { model.perform(.openAppSettings) }
                }
            }
        } else if !model.albumsLoaded {
            ProgressView("Reading your library…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.albums.isEmpty {
            ContentUnavailableView("No albums", systemImage: "rectangle.stack",
                                   description: Text("Your Photos library is empty."))
        } else {
            WidthReader { wide in
                Group {
                    if wide { grid } else { list }
                }
                .searchable(text: $query, prompt: "Search albums")
                .overlay {
                    if filtered.isEmpty { ContentUnavailableView.search(text: query) }
                }
            }
        }
    }

    /// The list's sections as panels, with as many albums to a row as fit.
    private var grid: some View {
        let library = filtered.filter { $0.snapshot.kind != .user }
        let mine = filtered.filter { $0.snapshot.kind == .user }
        return ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                if query.isEmpty {
                    HeldAlbumBanners()
                    Card {
                        AutomaticLine()
                    }
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 2)
                    if model.photosStatus == .limited { limitedBanner }
                }
                if !library.isEmpty { albumGrid("Library", library) }
                if !mine.isEmpty {
                    albumGrid("My Albums", mine)
                    if model.settings.mirrorAlbums {
                        Text(Self.mirrorNote).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 2)
                    }
                }
            }
            .pageLayout(wide: true)
        }
        .background(Color.pageBackground)
    }

    private func albumGrid(_ title: String, _ albums: [LibraryAlbum]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: title)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12, alignment: .top)], spacing: 12) {
                ForEach(albums) { album in
                    AlbumToggleRow(album: album, titleLines: 2)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 2)
                        // One height along a row, whether or not a card has a bar.
                        .frame(maxHeight: .infinity)
                        .panelBackground()
                }
            }
        }
    }

    private var limitedBanner: some View {
        Banner(symbol: "photo.badge.exclamationmark",
               text: "Photos Backup sees only the photos you shared with it, so each album lists those alone.",
               color: .accentColor, title: "Limited access",
               action: ("Choose", { PhotoLibrary.presentLimitedPicker() }))
    }

    private static let mirrorNote = "Your own albums are recreated in Google Photos under the same name. Smart albums and All Photos back up their items only."

    private var list: some View {
        let library = filtered.filter { $0.snapshot.kind != .user }
        let mine = filtered.filter { $0.snapshot.kind == .user }
        return List {
            if query.isEmpty {
                if !model.heldAlbumAdds.isEmpty {
                    Section {
                        HeldAlbumBanners()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                Section {
                    AutomaticLine()
                } footer: {
                    Text(subtitle)
                }
                if model.photosStatus == .limited {
                    Section {
                        limitedBanner
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
            }
            if !library.isEmpty {
                Section("Library") {
                    ForEach(library) { AlbumToggleRow(album: $0) }
                }
            }
            if !mine.isEmpty {
                Section {
                    ForEach(mine) { AlbumToggleRow(album: $0) }
                } header: {
                    Text("My Albums")
                } footer: {
                    if model.settings.mirrorAlbums {
                        Text(Self.mirrorNote)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var filtered: [LibraryAlbum] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return model.albums }
        return model.albums.filter { $0.title.localizedStandardContains(trimmed) }
    }

    private var subtitle: String {
        let selected = model.state.selectedAlbumIDs.intersection(model.albums.map(\.id)).count
        return selected == 0 ? "No albums selected." : "\(selected.formatted()) album\(selected == 1 ? "" : "s") selected."
    }
}

/// Whether selected albums back up by themselves, with the switch.
private struct AutomaticLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Toggle(isOn: $model.settings.automatic) {
            HStack(spacing: 12) {
                Image(systemName: model.settings.automatic ? "arrow.triangle.2.circlepath" : "pause.circle")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(model.settings.automatic ? .green : .orange)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Back up automatically")
                    Text(model.settings.automatic ? "Selected albums back up when Photos changes and when iOS gives the app time."
                                                  : "Selected albums back up when you choose Back Up Now.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AlbumToggleRow: View {
    @Environment(AppModel.self) private var model
    let album: LibraryAlbum
    var titleLines = 1

    var body: some View {
        let selected = model.state.selectedAlbumIDs.contains(album.id)
        let progress = model.progress(of: album)
        AlbumRow(album: album, progress: progress, selected: selected, showsBar: true, titleLines: titleLines) {
            HStack(spacing: 12) {
                if selected { AlbumStatusMark(backedUp: progress.backedUp, total: progress.total) }
                Toggle("Back up \(album.title)", isOn: Binding(get: { selected }, set: { _ in model.toggle(album) }))
                    .labelsHidden()
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
