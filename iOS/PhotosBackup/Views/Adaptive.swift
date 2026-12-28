import PhotosBackupCore
import SwiftUI

// Layouts that use a wide window (iPad) and leave a narrow one (iPhone, a
// split iPad window) as it is. The rule is AdaptiveLayout in the core.

/// Hands its content whether the width it was given takes two columns.
struct WidthReader<Content: View>: View {
    @ViewBuilder var content: (_ wide: Bool) -> Content
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var measured: Bool?

    var body: some View {
        // A container of its own: the modifier on `content` alone would be
        // applied to each view it returns.
        ZStack {
            // Both: a compact window stays a phone layout however wide it
            // measures (the foldable iPhone's inner display is 951 points on
            // its long side). The size class stands in until the first
            // measurement, so an iPad does not draw the phone layout first.
            content(sizeClass == .regular && (measured ?? true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self) { proxy in
            AdaptiveLayout.isWide(proxy.size.width)
        } action: { wide in
            measured = wide
        }
    }
}

/// Two columns of panels side by side when wide, else the same panels in one
/// column in the same order. AnyLayout keeps the panels' own state (an open
/// disclosure, a picker's selection) when the window is resized across.
struct Columns<Leading: View, Trailing: View>: View {
    let wide: Bool
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: Metrics.sectionSpacing))
            : AnyLayout(VStackLayout(spacing: Metrics.sectionSpacing))
        layout {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) { leading }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) { trailing }
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

/// A bar's words and buttons: stacked when narrow, the words beside the
/// buttons when wide, so the bar spans the window instead of a column in it.
struct BarLayout<Words: View, Buttons: View>: View {
    let wide: Bool
    var spacing: CGFloat = 8
    @ViewBuilder var words: Words
    @ViewBuilder var buttons: Buttons

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: spacing))
        layout {
            words.frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
            buttons.frame(maxWidth: wide ? 420 : .infinity)
        }
    }
}

extension View {
    /// A sheet with something to read or a web page to use takes a page of an
    /// iPad; the default there is a small card (three names of a list of 120
    /// showed, iPadOS 27). No effect in a narrow window.
    @ViewBuilder
    func pageSizedSheet() -> some View {
        if #available(iOS 18, *) {
            presentationSizing(.page)
        } else {
            self
        }
    }
}
