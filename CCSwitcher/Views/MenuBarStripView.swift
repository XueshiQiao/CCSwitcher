import SwiftUI

private struct StripWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The full content rendered inside the `NSStatusItem` button: the app icon
/// followed by every enabled module, laid out horizontally. Each module is a
/// two-line iStats-style cell. Hosted in an `NSHostingController` so it is free
/// of `MenuBarExtra`'s single-line / single-element label constraints.
///
/// The view reports its intrinsic width via `onWidth` so the controller can
/// keep `NSStatusItem.length` exactly matched — otherwise the status item
/// keeps a stale (too-narrow) width and clips the leading icon / trailing
/// module once real data widens the content.
struct MenuBarStripView: View {
    // Not @ObservedObject: in the NSStatusItem hosting context, ObservableObject
    // change delivery is unreliable (only @State / timer re-render the hosted
    // view). StatusItemController rebuilds this view on every change instead.
    let appState: AppState
    let config: MenuBarConfig
    /// Set by StatusItemController on every rebuild (state change or its
    /// once-a-minute timer). It is what makes the module views re-render:
    /// `appState` and `config` are unchanged references between rebuilds.
    let tick: Date
    let onWidth: (CGFloat) -> Void
    @AppStorage("showFullEmail") private var showFullEmail = false

    private var iconFilled: Bool { DoubleUsagePromo.isActive(at: tick) }

    var body: some View {
        HStack(spacing: 8) {
            if config.showsHeadIcon {
                Image(systemName: iconFilled ? "brain.head.profile.fill" : "brain.head.profile")
                    .font(.system(size: 14))
            }

            ForEach(config.modules) { module in
                MenuBarModuleView(
                    module: module,
                    appState: appState,
                    config: config,
                    showFullEmail: showFullEmail,
                    tick: tick
                )
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .fixedSize()
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: StripWidthKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(StripWidthKey.self) { width in
            if width > 0 { onWidth(width) }
        }
    }
}
