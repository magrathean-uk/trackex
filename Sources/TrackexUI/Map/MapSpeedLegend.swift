import Foundation
import SwiftUI
import TrackexCore

/// The on-map route speed key (docs/design/DESIGN.md, "On-map speed key", `map.speedLegend`): a compact
/// floating button with "Route speed", the system speed unit and the five-band strip with its edge speeds,
/// which expands in place on tap to the full key: "Typical speeds", one glyph, word and range row per band,
/// the amber "No speed recorded" line and "Brighter routes have more visits." At accessibility sizes it
/// widens to the space it is given and its body scrolls within it.
public struct MapSpeedLegend: View {
    public init() {}

    /// The system locale: miles and mph where the region uses them (`DayFormat.usesMiles`).
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    /// The collapsed and expanded widths at Large, growing with the text size.
    static let collapsedWidthAtLarge: CGFloat = 174
    static let expandedWidthAtLarge: CGFloat = 292
    @ScaledMetric(relativeTo: .caption) private var collapsedWidth: CGFloat = MapSpeedLegend.collapsedWidthAtLarge
    @ScaledMetric(relativeTo: .caption) private var expandedWidth: CGFloat = MapSpeedLegend.expandedWidthAtLarge

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(TrackexMotion.animation(TrackexMotion.swapCurve, reduceMotion: reduceMotion)) { expanded.toggle() }
            } label: {
                header
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.spokenTitle(locale: locale))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed. " + Self.spokenScale(locale: locale))
            .accessibilityHint(expanded ? "Collapses the speed key" : "Expands the speed key")
            .accessibilityIdentifier("map.speedLegend.toggle")
            if expanded {
                ViewThatFits(in: .vertical) {
                    keyBody
                    ScrollView { keyBody }.scrollBounceBehavior(.basedOnSize)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, MagraSpace.m)
        .padding(.top, MagraSpace.s)
        .padding(.bottom, expanded ? MagraSpace.m : MagraSpace.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: maximumWidth, alignment: .leading)
        // One control on the map: its glass answers the touch that expands or collapses it.
        .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous), interactive: true)
        // B7: the key follows Dynamic Type up to `typeSizeCap`; past it a key covering the map helps nobody, and the
        // expanded body scrolls within the space it is given rather than clip.
        .dynamicTypeSize(...Self.typeSizeCap)
        // The band colours are drawn for the always-dark map, so the key stays dark in light appearance too.
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.speedLegend")
    }

    /// The largest text size the key grows to (B7).
    public static let typeSizeCap = DynamicTypeSize.accessibility3

    /// The key's width: fixed at standard sizes (less where the screen is narrower), all of it at AX sizes.
    private var maximumWidth: CGFloat {
        if typeSize.isAccessibilitySize { return .infinity }
        return expanded ? expandedWidth : collapsedWidth
    }

    /// The always-visible part, the whole of it one 44 pt button.
    private var header: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: MagraSpace.xs) {
                        headerTitle.fixedSize()
                        headerUnit.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: MagraSpace.xs) {
                        headerTitle.fixedSize(horizontal: false, vertical: true)
                        headerUnit.fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: MagraSpace.xs)
                Image(systemName: "chevron.up")
                    .font(TrackexType.stripLabel)
                    .foregroundStyle(TrackexInk.text2)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .accessibilityHidden(true)
            }
            SpeedBandScale()
        }
        .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var headerTitle: some View {
        Text("Route speed").font(TrackexType.mapPill).foregroundStyle(TrackexInk.text)
    }

    private var headerUnit: some View {
        Text(verbatim: DayFormat.speedUnit(locale: locale)).font(TrackexType.caption).foregroundStyle(TrackexInk.text2)
    }

    private var keyBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(TrackexInk.hairline).frame(height: 1).padding(.top, MagraSpace.xs)
            SpeedBandRows()
            SpeedKeyNotes()
            Text("Brighter routes have more visits.")
                .font(TrackexType.footnote)
                .foregroundStyle(TrackexInk.text2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, MagraSpace.s)
        }
    }

    /// The button's spoken name: "Route speed, kilometres per hour" or "Route speed, miles per hour".
    nonisolated static func spokenTitle(locale: Locale) -> String {
        "Route speed, " + DayFormat.speedUnitSpoken(locale: locale)
    }

    /// The collapsed key in words: every mode and its range, then the unknown-speed colour.
    nonisolated static func spokenScale(locale: Locale) -> String {
        let edges = SpeedBandScale.preciseEdgeLabels(locale: locale)
        let bands = SpeedBand.allCases.map { "\($0.name) \(SpeedBandRows.rangeSpoken($0, edges: edges))" }
        return "Typical speeds: " + bands.joined(separator: ", ") + ". Amber: no speed recorded."
    }
}

/// The strip, always, and the band rows and notes on demand, in the dark appearance, for a dark map-coloured list
/// row outside the map (Day details): the band colours only read against the dark cartography they label, whatever
/// the system appearance.
public struct SpeedBandKeyWell: View {
    public init() {}

    @State private var showKey = false

    public var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            SpeedBandScale()
            #if os(watchOS)
            // watchOS has no DisclosureGroup; the package builds for the Watch but only the phone shows this key.
            VStack(alignment: .leading, spacing: 0) {
                SpeedBandRows()
                SpeedKeyNotes()
            }
            .accessibilityIdentifier("day.speedKey")
            #else
            DisclosureGroup("Speed key", isExpanded: $showKey) {
                VStack(alignment: .leading, spacing: 0) {
                    SpeedBandRows()
                    SpeedKeyNotes()
                }
            }
            .font(TrackexType.stripLabel)
            .foregroundStyle(TrackexInk.text2)
            .accessibilityIdentifier("day.speedKey")
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.colorScheme, .dark)
    }
}

/// What the key's colours do and do not say (#306), in plain words, under the band rows.
public enum SpeedKeyText {
    public static let stretchColour = "A route's colour is the average speed over each stretch."
    public static let chartReading = "The chart plots each recorded speed, so a peak can be faster than its stretch."
    public static let unknownSpeed = "Amber means no speed was recorded. It is not the same as a speed of zero."

    /// Bands are set in km/h; a miles locale shows rounded figures and says so. Nil where the bands are exact.
    public static func approximation(locale: Locale) -> String? {
        DayFormat.usesMiles(locale) ? "Bands are set in km/h, so mph figures are rounded." : nil
    }
}

/// The notes under the band rows: the three readings of colour, and the rounding of converted edges.
struct SpeedKeyNotes: View {
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Text(SpeedKeyText.stretchColour)
            Text(SpeedKeyText.chartReading)
            Text(SpeedKeyText.unknownSpeed)
            if let note = SpeedKeyText.approximation(locale: locale) { Text(note) }
        }
        .font(TrackexType.footnote)
        .foregroundStyle(TrackexInk.text2)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, MagraSpace.s)
    }
}

/// The five equal band swatches with the edge speeds at their joins (7, 15, 35, 90 km/h, or about 4, 9, 22,
/// 56 mph): the same strip on the map key and in Day details. Decorative; `SpeedBandRows` and the map key's
/// button speak the scale.
public struct SpeedBandScale: View {
    public init() {}

    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .caption) private var tickRowHeight: CGFloat = 16

    public var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 0) {
                ForEach(SpeedBand.allCases, id: \.self) { band in
                    Rectangle().fill(Color.speedBandColours[band.rawValue])
                }
            }
            .frame(height: 7)
            .clipShape(Capsule())
            // B7: the row is as tall as one label at the current text size (a hidden sample sets it), so the
            // labels grow with Dynamic Type and are never cut by a fixed height.
            Text(verbatim: "90")
                .hidden()
                .frame(maxWidth: .infinity, minHeight: tickRowHeight)
                .overlay {
                    GeometryReader { proxy in
                        let labels = Self.edgeLabels(locale: locale)
                        ForEach(labels.indices, id: \.self) { index in
                            Text(verbatim: labels[index])
                                .fixedSize()
                                .position(x: proxy.size.width * Self.edgeLocation(index), y: proxy.size.height / 2)
                        }
                    }
                }
            .font(TrackexType.stripLabel)
            .foregroundStyle(TrackexInk.text2)
        }
        .accessibilityHidden(true)
    }

    /// Where edge `index` sits along the strip: the join after band `index`, equal-width bands.
    nonisolated static func edgeLocation(_ index: Int) -> CGFloat {
        CGFloat(index + 1) / CGFloat(SpeedBand.allCases.count)
    }

    /// The four band edges in the locale's road unit, whole numbers without the unit: 7, 15, 35, 90 km/h,
    /// or 4, 9, 22, 56 mph. Conversion and rounding are for display only; bands classify in m/s.
    nonisolated static func edgeLabels(locale: Locale) -> [String] {
        TrackexRoute.bandEdges.map { edgeText($0, locale: locale) }
    }

    nonisolated static func edgeText(_ metresPerSecond: Double, locale: Locale) -> String {
        Int(DayFormat.speedValue(metresPerSecond, locale: locale).rounded()).formatted(.number.locale(locale))
    }

    /// The edges with the precision their conversion needs, for the band rows (#306): 7, 15, 35, 90 km/h exactly, but
    /// 4.3, 9.3, 21.7, 55.9 mph, so a row never says "Under 4 mph" of a speed that is still walk at 4.2.
    nonisolated static func preciseEdgeLabels(locale: Locale) -> [String] {
        TrackexRoute.bandEdges.map {
            DayFormat.speedValue($0, locale: locale).formatted(.number.precision(.fractionLength(0...1)).locale(locale))
        }
    }
}

/// "Typical speeds", then each band's glyph in its colour, its word and its range, and the amber line for
/// "No speed recorded". At accessibility sizes the range goes below the word.
public struct SpeedBandRows: View {
    public init() {}

    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var glyphWidth: CGFloat = 18

    public var body: some View {
        let edges = SpeedBandScale.preciseEdgeLabels(locale: locale)
        VStack(alignment: .leading, spacing: 0) {
            Text("Typical speeds")
                .font(TrackexType.footnote)
                .foregroundStyle(TrackexInk.text2)
                .padding(.vertical, MagraSpace.s)
            ForEach(SpeedBand.allCases, id: \.self) { band in
                row(
                    glyph: Image(systemName: band.symbol).foregroundStyle(Color.speedBandColours[band.rawValue]),
                    name: band.name, range: Self.range(band, edges: edges, locale: locale))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.rowSpoken(band, edges: edges, locale: locale))
            }
            row(glyph: Capsule().fill(Color.routeGlow).frame(height: 4), name: "No speed recorded", range: nil)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Amber line, no speed recorded")
        }
        .font(MagraType.label)
    }

    @ViewBuilder
    private func row(glyph: some View, name: String, range: String?) -> some View {
        let lead = HStack(spacing: 10) {
            glyph.frame(width: glyphWidth)
            Text(name).foregroundStyle(TrackexInk.text)
        }
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: MagraSpace.xs) {
                    lead
                    if let range {
                        Text(verbatim: range).foregroundStyle(TrackexInk.text2).padding(.leading, glyphWidth + 10)
                    }
                }
                .padding(.vertical, MagraSpace.s)
            } else {
                HStack(spacing: MagraSpace.s) {
                    lead
                    Spacer(minLength: MagraSpace.s)
                    if let range { Text(verbatim: range).foregroundStyle(TrackexInk.text2).monospacedDigit() }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 36, alignment: .leading)
    }

    /// A band's range as shown: "Under 7 km/h", "7 to <15 km/h" and so on, "90+ km/h". `edges` are the locale's
    /// `SpeedBandScale.preciseEdgeLabels`, here and below: made once for all the bands.
    nonisolated static func range(_ band: SpeedBand, edges: [String], locale: Locale) -> String {
        let unit = DayFormat.speedUnit(locale: locale)
        switch band {
        case .walk: return "Under \(edges[0]) \(unit)"
        case .fast: return "\(edges[3])+ \(unit)"
        default: return "\(edges[band.rawValue - 1]) to <\(edges[band.rawValue]) \(unit)"
        }
    }

    /// A band row in words: "Walk, under 7 kilometres per hour", "Fast, 90 kilometres per hour and over".
    nonisolated static func rowSpoken(_ band: SpeedBand, edges: [String], locale: Locale) -> String {
        let unit = DayFormat.speedUnitSpoken(locale: locale)
        guard band == .fast else { return "\(band.name), \(rangeSpoken(band, edges: edges)) \(unit)" }
        return "\(band.name), \(edges[3]) \(unit) and over"
    }

    /// A band's range in words, without the unit: "under 7", "7 to under 15", "90 and over".
    nonisolated static func rangeSpoken(_ band: SpeedBand, edges: [String]) -> String {
        switch band {
        case .walk: return "under \(edges[0])"
        case .fast: return "\(edges[3]) and over"
        default: return "\(edges[band.rawValue - 1]) to under \(edges[band.rawValue])"
        }
    }
}
