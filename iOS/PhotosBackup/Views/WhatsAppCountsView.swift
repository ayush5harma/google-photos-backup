import PhotosBackupCore
import SwiftUI

/// WhatsApp as a source on Overview and Activity: counts only, no chat.
struct WhatsAppCountsView: View {
    let counts: WhatsAppCounts

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("WhatsApp", systemImage: "bubble.left.and.bubble.right")
            Text("\(counts.uploaded.formatted()) uploaded · \(counts.waiting.formatted()) waiting · \(counts.failed.formatted()) failed")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("whatsapp.counts")
    }
}
