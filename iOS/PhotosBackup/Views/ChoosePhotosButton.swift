import PhotosBackupCore
import PhotosUI
import SwiftUI

/// Opens the system photo picker and backs up what is chosen, once. The
/// picker is its own process and needs no access of the app's, so with
/// Photos limited to chosen photos it still offers the whole library.
struct ChoosePhotosButton: View {
    @Environment(AppModel.self) private var model
    @State private var selection: [PhotosPickerItem] = []
    /// Copying out what the library will not hand over (a large video takes
    /// a while).
    @State private var preparing = false

    var body: some View {
        // itemIdentifier is the PHAsset local identifier because the picker
        // is given the shared library; .current keeps a file's own format.
        PhotosPicker(selection: $selection, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current,
                     photoLibrary: .shared()) {
            Label(preparing ? "Preparing\u{2026}" : "Choose Photos", systemImage: "photo.badge.plus")
        }
        .buttonStyle(TintedButtonStyle(color: .accentColor))
        .disabled(!model.canReadPhotos || preparing || model.isReplicating)
        .accessibilityHint("Backs up the photos and videos you pick, once")
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            backUp(items)
        }
    }

    private func backUp(_ items: [PhotosPickerItem]) {
        let picks = Dictionary(items.compactMap { item in item.itemIdentifier.map { ($0, item) } },
                               uniquingKeysWith: { first, _ in first })
        if picks.count < items.count {
            model.log(.photos, "Photos did not say which items some picks are, so they were not uploaded.", problem: true)
        }
        let assetIDs = items.compactMap(\.itemIdentifier)
        guard !assetIDs.isEmpty else { return }
        preparing = true
        Task {
            await model.backUpChosen(assetIDs) { id in
                try await picks[id]?.loadTransferable(type: PickedFile.self)?.url
            }
            preparing = false
        }
    }
}
