import PhotosBackupCore
import SwiftUI

// 2026-12-27: a newer release is offered at the top of the main window, with
// its notes a click away. Nothing here blocks the window, and nothing is
// downloaded before "Update" is clicked.

extension AppModel {
    /// Update and Relaunch, from the banner or from Settings.
    func updateAndRelaunch() {
        Task {
            guard await updates.install(busy: { self.hasRunningWork }) else { return }
            AppRelauncher.relaunch { message in
                self.updates.report(failure: message)
            }
        }
    }
}

/// The offer, or the progress of the update it started. Empty when there is
/// nothing to offer.
struct UpdateBanner: View {
    let updates: AppUpdateModel
    let update: () -> Void
    /// The offer as it was when its notes were opened.
    @State private var reading: AppUpdateOffer?

    var body: some View {
        if let offer = updates.banner {
            VStack(spacing: 0) {
                // One row where it fits; the buttons go under the words where not.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        message(offer)
                        Spacer(minLength: 8)
                        actions(offer)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        message(offer)
                        actions(offer)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.09))
                Divider()
            }
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("update.banner")
            .sheet(item: $reading) { WhatsNewSheet(offer: $0, skip: updates.skip) }
            // An update can be started from Settings while these notes are
            // open; a sheet left up can also make AppKit refuse the relaunch.
            .onChange(of: updates.isWorking) { _, working in
                if working { reading = nil }
            }
            .onDisappear { reading = nil }
        }
    }

    private func message(_ offer: AppUpdateOffer) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 18))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if case .relaunchFailed(let guidance) = updates.phase {
                    Text(guidance).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Photos Backup \(offer.version) is available").font(.headline)
                    if let failure = updates.installFailure {
                        Text(failure).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ offer: AppUpdateOffer) -> some View {
        switch updates.phase {
        case .checking, .downloading, .verifying, .installing, .installed:
            UpdateProgress(phase: updates.phase)
        case .relaunchFailed:
            EmptyView()
        case .idle, .upToDate, .available, .failed:
            HStack(spacing: 8) {
                Button("What's New") { reading = offer }
                if offer.canInstall {
                    Button("Update", action: update)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("update.banner.install")
                } else {
                    Link("Open the Release", destination: offer.page)
                }
                Button("Later") { updates.later() }
            }
            .fixedSize()
        }
    }
}

/// Where an update or a check has got to. Empty when neither is under way.
struct UpdateProgress: View {
    let phase: AppUpdateModel.Phase

    var body: some View {
        switch phase {
        case .checking:
            working("Checking for updates...")
        case .downloading(let fraction):
            if let fraction {
                ProgressView(value: fraction) { Text("Downloading...") }.frame(width: 220)
            } else {
                working("Downloading...")
            }
        case .verifying:
            working("Checking the download...")
        case .installing:
            working("Installing...")
        case .installed(let version):
            working("Opening Photos Backup \(version)...")
        case .idle, .upToDate, .available, .relaunchFailed, .failed:
            EmptyView()
        }
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

/// The notes of every release since this one, newest first.
struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let offer: AppUpdateOffer
    let skip: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("What's New")
                .font(.title2.weight(.semibold))
                .padding(16)
            Divider()
            ScrollView {
                ReleaseNotesList(notes: offer.notes)
                    .padding(16)
            }
            Divider()
            HStack {
                Button("Skip This Version") {
                    dismiss()
                    skip(offer.version)
                }
                Spacer()
                Link("Open the Release", destination: offer.notesPage)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 480)
    }
}

/// Release notes are remote text: they are drawn as text, with bold and code
/// and nothing that can be clicked or loaded (ReleaseMarkdown).
struct ReleaseNotesList: View {
    let notes: AppReleaseNotes

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(notes.releases) { release in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Photos Backup \(release.version)").font(.title3.weight(.semibold))
                        if let date = release.date {
                            Text(date.formatted(date: .long, time: .omitted)).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityAddTraits(.isHeader)
                    if release.blocks.isEmpty {
                        Text("This release has no notes.").foregroundStyle(.secondary)
                    }
                    ForEach(Array(release.blocks.enumerated()), id: \.offset) { _, block in
                        row(block)
                    }
                }
            }
            if notes.wasCut {
                Text("The notes are cut here. The releases page has the rest.")
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func row(_ block: ReleaseMarkdown.Block) -> some View {
        switch block {
        case .heading(_, let spans):
            text(spans).font(.headline).padding(.top, 4)
        case .item(let marker, let depth, let spans):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: marker).foregroundStyle(.secondary)
                text(spans)
            }
            .padding(.leading, CGFloat(depth) * 16)
        case .paragraph(let spans):
            text(spans)
        case .code(let code):
            Text(verbatim: code).font(.system(.callout, design: .monospaced))
        }
    }

    private func text(_ spans: [ReleaseMarkdown.Span]) -> some View {
        var all = AttributedString()
        for span in spans {
            var piece = AttributedString(span.text)
            var intent: InlinePresentationIntent = []
            if span.bold { intent.insert(.stronglyEmphasized) }
            if span.code { intent.insert(.code) }
            piece.inlinePresentationIntent = intent
            all += piece
        }
        return Text(all).fixedSize(horizontal: false, vertical: true)
    }
}
