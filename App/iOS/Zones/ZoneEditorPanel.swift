import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

/// The content-sized panel at the foot of the Zones map (`zones.panel`): the purge result, then the zone
/// list or, while a zone is open, the editor (`zones.editor`). Opaque `surfaceRaised` with 16 pt top
/// corners. The list shows up to `TTLayout.zonePeekRows` rows and scrolls in place beyond them; at the
/// accessibility sizes it shows every row that fits. The view caps the panel (`panelCap`), so the list and
/// the editor take what the heading leaves under the cap and scroll inside it.
extension ZoneEditorView {
    var panel: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            if let offer = model.offer, offer.outcome != .offered {
                resultLine(offer)
            }
            if let message = model.errorMessage {
                Text(message)
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.draft != nil {
                ViewThatFits(in: .vertical) {
                    editor
                    ScrollView { editor }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollDismissesKeyboard(.interactively)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("zones.editor")
            } else {
                if ZoneRestore.backupUnreadable { ZoneBackupReplaceNotice() }
                list
            }
        }
        .padding(.horizontal, TTSpace.l)
        .padding(.top, TTSpace.m)
        .padding(.bottom, TTSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: TTRadius.floating, topTrailingRadius: TTRadius.floating, style: .continuous)
                .fill(Color.surfaceRaised)
                .overlay {
                    UnevenRoundedRectangle(topLeadingRadius: TTRadius.floating, topTrailingRadius: TTRadius.floating, style: .continuous)
                        .stroke(Color.hairline, lineWidth: 0.5)
                }
                .ignoresSafeArea(edges: .bottom)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("zones.panel")
    }

    private func resultLine(_ offer: PurgeOffer) -> some View {
        let (symbol, colour): (String, Color) = switch offer.outcome {
        case .confirmed: ("checkmark.circle.fill", .statusOK)
        case .failed, .quarantined: ("exclamationmark.triangle.fill", .statusError)
        default: ("clock", .statusPending)
        }
        return HStack(alignment: .firstTextBaseline, spacing: TTSpace.s) {
            Image(systemName: symbol).foregroundStyle(colour).accessibilityHidden(true)
            Text(offer.summary)
                .font(TTType.label)
                .foregroundStyle(Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: TTSpace.s)
            Button("Done") { model.declinePurge() }
                .font(TTType.bodyText)
                .ttMinimumTapTarget()
        }
        .padding(.horizontal, TTSpace.m)
        .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityIdentifier("zonePurgeResult")
    }

    // MARK: Editor

    private var editor: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            TextField("Name", text: Binding(
                get: { model.draft?.name ?? "" },
                set: { model.setName($0) }
            ))
            .disabled(model.editsLocked)
            .font(TTType.rowTitle)
            .padding(.horizontal, TTSpace.m)
            .frame(minHeight: TTLayout.minimumTapTarget)
            .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            .accessibilityIdentifier("zones.name")
            radius
            actions
        }
        .padding(.bottom, TTSpace.xs)
    }

    private var radiusValue: String {
        let metres = model.draft?.circle.radiusMetres ?? 0
        return metres >= 1000 ? "\((metres / 1000).formatted(.number.precision(.fractionLength(2)))) km" : "\(Int(metres)) m"
    }

    private var radius: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Radius").font(TTType.label).foregroundStyle(Color.textPrimary)
                    Spacer()
                    Text(radiusValue).font(TTType.label.monospacedDigit()).foregroundStyle(Color.textPrimary)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("Radius").font(TTType.label).foregroundStyle(Color.textPrimary)
                    Text(radiusValue).font(TTType.label.monospacedDigit()).foregroundStyle(Color.textPrimary)
                }
            }
            .accessibilityHidden(true)  // the slider reads the radius
            Slider(
                value: Binding(
                    get: { model.draft?.circle.radiusMetres ?? ZoneEditorModel.defaultRadiusMetres },
                    set: { model.setRadius($0) }
                ),
                in: ZoneEditorModel.radiusRange,
                step: 10
            )
            .tint(Color.trackexAccent)
            .disabled(model.editsLocked)
            .frame(minHeight: TTLayout.minimumTapTarget)
            .accessibilityLabel("Radius")
            .accessibilityValue("\(Int(model.draft?.circle.radiusMetres ?? 0)) metres")
            .accessibilityIdentifier("zoneRadiusSlider")
            HStack {
                Text("\(Int(ZoneEditorModel.radiusRange.lowerBound)) m")
                Spacer()
                Text(rangeUpperLabel)
            }
            .font(TTType.caption)
            .foregroundStyle(Color.textTertiary)
            .accessibilityHidden(true)
        }
    }

    private var existingZone: Zone? {
        guard let id = model.draft?.id else { return nil }
        return model.zones.first { $0.id == id }
    }

    /// Cancel, Delete (an existing zone only) and Save with equal minimum targets, across where they fit,
    /// stacked in the same order where they do not.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: TTSpace.s) { actionButtons }
            VStack(spacing: TTSpace.s) { actionButtons }
        }
    }

    @ViewBuilder private var actionButtons: some View {
        Button { model.cancelDraft() } label: {
            Text("Cancel").actionLabel()
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.textPrimary)
        .background(Color.surfaceControl, in: Capsule())
        .accessibilityIdentifier("zones.cancel")
        if let zone = existingZone {
            Button { model.askDelete(zone) } label: {
                Label("Delete", systemImage: "trash").actionLabel()
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.textPrimary)
            .background(Color.surfaceControl, in: Capsule())
            .accessibilityIdentifier("zones.delete")
        }
        Button { Task { await model.saveDraft() } } label: {
            Text("Save").actionLabel()
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.onFill)
        .background(Color.trackexAccent, in: Capsule())
        .disabled(model.isSaving)
        .accessibilityIdentifier("zones.save")
    }

    private var rangeUpperLabel: String {
        let upper = ZoneEditorModel.radiusRange.upperBound
        return upper >= 1000 ? "\(Int(upper / 1000)) km" : "\(Int(upper)) m"
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(model.zones.isEmpty ? "No zones" : (model.zones.count == 1 ? "1 zone" : "\(model.zones.count) zones"))
                .font(TTType.cardTitle)
                .foregroundStyle(model.zones.isEmpty ? Color.textSecondary : Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if !model.zones.isEmpty {
                List {
                    ForEach(model.zones) { zone in
                        row(zone)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if rowHeights[zone.id] != height { rowHeights[zone.id] = height }
                            }
                            .listRowBackground(Color.surfaceRaised)
                            .listRowSeparatorTint(Color.hairline)
                            .listRowInsets(EdgeInsets())
                            .swipeActions {
                                Button("Delete", role: .destructive) { model.askDelete(zone) }
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, TTLayout.minimumTapTarget)
                // At most the rows it wants and at least one row; within that, what the cap leaves.
                .frame(minHeight: min(rowsHeight, TTLayout.minimumTapTarget), maxHeight: rowsHeight)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if listShownHeight != height { listShownHeight = height }
                }
                .scrollDisabled(listShownHeight + 0.5 >= measuredListHeight)
            }
        }
    }

    /// Every row as measured, before it is measured the 44 pt minimum.
    private var measuredListHeight: CGFloat {
        model.zones.map { rowHeights[$0.id] ?? TTLayout.minimumTapTarget }.reduce(0, +)
    }

    /// The height the list asks for: its rows as measured, at most `TTLayout.zonePeekRows` of them, or at
    /// the accessibility sizes all of them; the panel cap may give it less.
    private var rowsHeight: CGFloat {
        let heights = model.zones.map { rowHeights[$0.id] ?? TTLayout.minimumTapTarget }
        let rows = dynamicTypeSize.isAccessibilitySize ? heights : Array(heights.prefix(TTLayout.zonePeekRows))
        return rows.reduce(0, +)
    }

    private func row(_ zone: Zone) -> some View {
        Button {
            model.beginEdit(zone)
            centre(on: zone.circle.centre, metres: max(zone.circle.radiusMetres * 6, 600))
        } label: {
            HStack(spacing: TTSpace.m) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(zone.name).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                        Spacer(minLength: TTSpace.s)
                        Text("\(Int(zone.circle.radiusMetres)) m").font(TTType.caption).foregroundStyle(Color.textSecondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(zone.name).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(Int(zone.circle.radiusMetres)) m").font(TTType.caption).foregroundStyle(Color.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, TTSpace.xs)
            .frame(minHeight: TTLayout.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(zone.name), \(Int(zone.circle.radiusMetres)) metres")
    }
}

private extension View {
    /// An editor action's label: at least 44 pt tall and as wide as its neighbours.
    func actionLabel() -> some View {
        font(TTType.bodyEmphasized)
            .padding(.horizontal, TTSpace.l)
            .frame(maxWidth: .infinity, minHeight: TTLayout.minimumTapTarget)
            .contentShape(Capsule())
    }
}

/// Shown above the zone list only while the iCloud Keychain zone backup cannot be read (`zones.backupUnreadable`).
/// The backup is never overwritten on its own; "Replace zone backup" asks once more, then writes this iPhone's
/// zones over it. Moved here from Diagnostics, which an App Store install does not offer (item 6).
private struct ZoneBackupReplaceNotice: View {
    @State private var confirming = false
    @State private var replaced = false

    var body: some View {
        if !replaced {
            VStack(alignment: .leading, spacing: TTSpace.xs) {
                Text("Your zone backup in iCloud Keychain cannot be read. It is kept until you replace it.")
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if confirming {
                    Button("Replace with this iPhone's zones", role: .destructive) {
                        ZoneRestore.backup?.replaceBackup()
                        confirming = false
                        replaced = !ZoneRestore.backupUnreadable
                    }
                    .font(TTType.bodyText)
                    .ttMinimumTapTarget()
                    .accessibilityIdentifier("zones.replaceBackupConfirm")
                    Button("Cancel") { confirming = false }
                        .font(TTType.bodyText)
                        .ttMinimumTapTarget()
                } else {
                    Button("Replace zone backup") { confirming = true }
                        .font(TTType.bodyText)
                        .foregroundStyle(Color.trackexAccent)
                        .ttMinimumTapTarget()
                        .accessibilityIdentifier("zones.replaceBackup")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("zones.backupUnreadable")
        }
    }
}
