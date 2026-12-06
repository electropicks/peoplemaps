import SwiftUI
import PeoplemapsCore

/// The portrait sheet: a system sheet over the map with a stop per screen, the system's background interaction and drag indicator.
/// Its own view, so home's measured height redraws the sheet and not the map.
struct PortraitSheet<Content: View>: View {
    let model: ExploreModel
    let homeHeight: HomeHeight
    let cover: SheetCover
    let screenHeight: CGFloat
    let safeBottom: CGFloat
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Height of home's content as last laid out; zero before the first layout.
    @State private var homeBlock: CGFloat = 0
    /// The stop the sheet last came to rest at. It stays among the detents until the sheet has settled at the next one, so the
    /// system glides between the two: a set that drops the stop the sheet is at makes it jump there in one frame.
    @State private var resting: Rest?
    private struct Rest: Equatable { let detent: PresentationDetent; let height: CGFloat }

    private var screen: Screen { model.screen }
    private var stop: Stop { model.stop }

    var body: some View {
        content
            .background { SheetGlass(detents: detents, screen: "\(screen)") }
            .presentationBackground { SheetBackdrop(large: stop == .large) }
            .presentationCornerRadius(Layout.sheetRadius)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if stop == .large {
                    AttributionLinks().frame(maxWidth: .infinity).padding(.vertical, 6).transition(.opacity)
                }
            }
            // At the partial stops the system floats the sheet clear of the home indicator, so its safe area would only be a gap.
            .ignoresSafeArea(.container, edges: stop == .large ? [] : .bottom)
            .animation(Motion.content(reduceMotion), value: stop == .large)
            .presentationDetents(detents, selection: stopBinding)
            .presentationBackgroundInteraction(.enabled(upThrough: tallestOverMap))
            .task(id: selected) {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { resting = Rest(detent: selected, height: height(stop)) }
            }
            .presentationDragIndicator(.visible)
            // No screen's sheet is dismissed by a pull: home's only moves between its two stops, the others stay until closed.
            .interactiveDismissDisabled()
            // At its lower stops the system shrinks the sheet and floats it above the screen's edge, so its own height says nothing
            // about where its top is. The global frame includes that.
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() } action: { top in
                cover.update(height: screenHeight - top, restsShortOfLarge: stop != .large && screen != .search)
            }
            .onChange(of: homeHeight.block, initial: true) { measuredHome(homeHeight.block) }
            #if DEBUG
            .onGeometryChange(for: String.self) { "\(Int($0.frame(in: .global).minY)) \(Int($0.frame(in: .global).maxY)) \(Int($0.safeAreaInsets.bottom))" } action: { MapDebug.shared.sheet = $0 }
            #endif
    }

    // MARK: Stops

    private let raisedDetent = PresentationDetent.fraction(0.72)
    /// The least the fit stop asks for: below this the system shrinks the sheet further (Docs/DESIGN.md 4.1), and the floating
    /// capsule with it. The room left over is empty glass-free space above the controls.
    private let leastFit: CGFloat = 100
    /// The fit stop holds its content plus the padding `SheetScroll` puts around it, designed per screen (`SheetHeights`) so the
    /// detent stays the same while the content lays out. Never so tall that the map disappears; past that it scrolls.
    private var fitHeight: CGFloat {
        let content: CGFloat = switch screen {
        case let .place(place): SheetHeights.place(typeSize, fromLine: model.estimateRequest(for: place).map { !$0.origin.isCurrentLocation } ?? false)
        // Home's lowest stop holds the search field, with favourites over it and the first-launch caption under it when they show.
        case .home: homeHeight.controls > 0 ? homeHeight.controls : 44 + (model.saved.favourites.isEmpty ? 0 : 60) + (model.saved.favourites.isEmpty && model.saved.recents.isEmpty ? 26 : 0)
        default: SheetHeights.preview(typeSize)
        }
        return sheetHeight(content)
    }
    /// The system adds the bottom safe area to a height detent, and the panel lays out over it.
    private func sheetHeight(_ content: CGFloat) -> CGFloat {
        min(max(content + Layout.sheetTop + Layout.sheetBottom - safeBottom, leastFit), screenHeight * 0.7)
    }
    /// Home's raised sheet is as tall as what it holds: the field, favourites, Recents and its rows, which change as places are used.
    /// At the system's medium it was half a screen of panel under a field and one row. Before the first layout it is sized from what
    /// the rows will take.
    private func homeStopHeight(_ block: CGFloat) -> CGFloat {
        let saved = model.saved
        let rows = CGFloat(min(saved.recents.count, 5) + (saved.favourites.isEmpty ? 1 : 2)) * 52 + (saved.recents.isEmpty ? 0 : 54)
        return sheetHeight(block > 0 ? block : 68 + (saved.favourites.isEmpty ? 0 : 52) + 20 + rows)
    }
    /// A new measure of home is a new stop; the sheet glides to it from the old one (`resting`).
    private func measuredHome(_ block: CGFloat) {
        guard homeStopHeight(homeBlock) != homeStopHeight(block) else { homeBlock = block; return }
        withAnimation(Motion.panel(reduceMotion)) { homeBlock = block }
    }
    private func detent(_ stop: Stop) -> PresentationDetent {
        switch stop {
        case .fit: .height(fitHeight)
        case .medium: screen == .home ? .height(homeStopHeight(homeBlock)) : .medium
        case .raised: raisedDetent
        case .large: .large
        }
    }
    private var selected: PresentationDetent { detent(stop) }
    /// The screen's own stops, and the one the sheet is leaving while it glides.
    private var detents: Set<PresentationDetent> { screenDetents.union(resting.map { [$0.detent] } ?? []) }
    /// The tallest stop short of large, which leaves the map in use. It has to be one the sheet has: named after a stop the
    /// screen lacks, the system dimmed the map under the place card. The stop being left counts while it is there, or the map
    /// would dim for the length of the glide down from a taller screen.
    private var tallestOverMap: PresentationDetent {
        let own: Stop = switch screen {
        case .home, .search: .medium
        case .place: .fit
        case .preview, .navigating: .raised
        }
        if let resting, resting.detent != .large, resting.height > height(own) { return resting.detent }
        return detent(own)
    }
    /// How tall a stop of this screen is, to tell which of two is the taller.
    private func height(_ stop: Stop) -> CGFloat {
        switch stop {
        case .fit: fitHeight
        case .medium: screen == .home ? homeStopHeight(homeBlock) : screenHeight * 0.5
        case .raised: screenHeight * 0.72
        case .large: screenHeight
        }
    }
    private var screenDetents: Set<PresentationDetent> {
        switch screen {
        // Home has two stops: the search field, and everything, sized to its content. At large it was a flat opaque page holding a
        // search field and one row. Search is the screen that goes large.
        case .home: [detent(.fit), detent(.medium)]
        case .search: [.medium, .large]
        // The place card is all there is to show, so it rests at its own height: raised, it was the card over a blank panel.
        // At accessibility sizes the card can outgrow the fit stop, so large stays.
        case .place: typeSize.isAccessibilitySize ? [detent(.fit), .large] : [detent(.fit)]
        case .preview, .navigating: [detent(.fit), raisedDetent, .large]
        }
    }
    private var stopBinding: Binding<PresentationDetent> {
        Binding(get: { selected }, set: { new in
            // Only a stop of this screen: the one being left is still there to drag to for a moment.
            guard screenDetents.contains(new) else { return }
            if screen == .home { if new == detent(.fit) { model.lowerHome() } else { model.raiseHome() } }
            else { model.stop = new == .large ? .large : new == .medium ? .medium : new == raisedDetent ? .raised : .fit }
        })
    }
}

/// What the sheet shows over its glass (`SheetGlass`): a frosted veil that keeps the map's labels from printing across the rows,
/// or a solid panel when raised to read or when asked for. The system's glass alone doesn't blur what is behind it here.
private struct SheetBackdrop: View {
    let large: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        if reduceTransparency || GlassFlags.reduceTransparency || large { Color.panel }
        else if contrast == .increased { Color(uiColor: .glassVeilDense) }
        else { Rectangle().fill(.regularMaterial).overlay(Color(uiColor: .glassVeil)) }
    }
}

/// The map's credits: OpenStreetMap for the streets, Overture for the places.
struct AttributionLinks: View {
    var body: some View {
        HStack(spacing: 4) {
            Link("© OpenStreetMap", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                .accessibilityLabel("Map data © OpenStreetMap contributors")
            Text("·")
            Link("Overture Maps Foundation", destination: URL(string: "https://docs.overturemaps.org/attribution/")!)
                .accessibilityLabel("Places from Overture Maps Foundation")
        }
        .font(.caption2).foregroundStyle(GuidanceOverlay.onGlass).lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.large)
    }
}
