import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

/// The content-sized panel at the foot of the Zones map (`zones.panel`): the purge result, then the zone
/// list or, while a zone is open, the editor (`zones.editor`). The system material (`trackexFloatingSurface`),
/// a floating card at `MagraRadius.card`. The list shows up to `TrackexLayout.zonePeekRows` rows and scrolls in place beyond them; at the
/// accessibility sizes it shows every row that fits. The view caps the panel (`panelCap`), so the list and
/// the editor take what the heading leaves under the cap and scroll inside it.
extension ZoneEditorView {
    var panel: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            if model.draft != nil {
                // The result, the error and the editor scroll together, so a long name, the keyboard or a large
                // text size never pushes a message or Save and Cancel out of reach. The scroll view is the
                // editor UI tests swipe (`zones.editor`); its height follows the content up to the panel cap.
                let editorCap = max(
                    panelCap - MagraSpace.m - MagraSpace.s - MagraSpace.s, MagraLayout.minimumTapTarget)
                ScrollView { editorWithMessages }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                    .frame(height: min(max(editorContentHeight, MagraLayout.minimumTapTarget), editorCap))
                    .accessibilityIdentifier("zones.editor")
            } else {
                messages
                if ZoneRestore.backupUnreadable {
                    Text("Your zone backup is kept. Check that iCloud Keychain is syncing, then reopen Trackex.")
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("zones.backupUnreadable")
                }
                list
            }
        }
        .padding(.horizontal, MagraSpace.l)
        .padding(.top, MagraSpace.m)
        .padding(.bottom, MagraSpace.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        // The Zones map is always dark, so the panel floating on it is too.
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, MagraSpace.s)
        .padding(.bottom, MagraSpace.s)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("zones.panel")
    }

    /// The purge result and the error line (a failed save reports itself beside the buttons instead).
    @ViewBuilder private var messages: some View {
        if let offer = model.offer, offer.outcome != .offered {
            resultLine(offer)
        }
        if let message = model.errorMessage, model.saveStatus != .failed {
            Text(message)
                .font(MagraType.body)
                .foregroundStyle(MagraColor.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let notice = model.notice {
            Text(notice)
                .font(MagraType.label)
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("zones.notice")
        }
    }

    private var editorWithMessages: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            messages
            editor
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(editorContentHeight - height) > 0.5 { editorContentHeight = height }
        }
    }

    private func resultLine(_ offer: PurgeOffer) -> some View {
        let (symbol, colour): (String, Color) = switch offer.outcome {
        case .confirmed: ("checkmark.circle.fill", MagraColor.success)
        case .failed, .quarantined: ("exclamationmark.triangle.fill", MagraColor.danger)
        default: ("clock", MagraColor.warning)
        }
        return HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
            Image(systemName: symbol).foregroundStyle(colour).accessibilityHidden(true)
            Text(offer.summary)
                .font(MagraType.label)
                .foregroundStyle(MagraColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: MagraSpace.s)
            Button("Done") { model.dismissResult(offer) }
                .buttonStyle(.borderless)
                .controlSize(.large)
        }
        .accessibilityIdentifier("zonePurgeResult")
    }

    // MARK: Editor

    private var editor: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            TextField("Name", text: Binding(
                get: { model.draft?.name ?? "" },
                set: { model.setName($0) }
            ))
            .disabled(model.editsLocked)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("zones.name")
            radius
            actions
        }
        .padding(.bottom, MagraSpace.xs)
    }

    private var radius: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            LabeledContent("Radius") { Text(ZoneRadiusText.short(model.draft?.circle.radiusMetres ?? 0)).monospacedDigit() }
                .accessibilityHidden(true)  // the slider reads the radius
            // The system slider with its own end labels.
            Slider(
                value: Binding(
                    get: { model.draft?.circle.radiusMetres ?? ZoneEditorModel.defaultRadiusMetres },
                    set: { model.setRadius($0) }
                ),
                in: ZoneEditorModel.radiusRange,
                step: ZoneEditorModel.radiusStep
            ) {
                Text("Radius")
            } minimumValueLabel: {
                Text(ZoneRadiusText.short(ZoneEditorModel.radiusRange.lowerBound)).font(MagraType.caption)
            } maximumValueLabel: {
                Text(ZoneRadiusText.short(ZoneEditorModel.radiusRange.upperBound)).font(MagraType.caption)
            }
            .disabled(model.editsLocked)
            .accessibilityLabel("Radius")
            .accessibilityValue(ZoneRadiusText.spoken(model.draft?.circle.radiusMetres ?? 0))
            .accessibilityIdentifier("zoneRadiusSlider")
        }
    }

    private var existingZone: Zone? {
        guard let id = model.draft?.id else { return nil }
        return model.zones.first { $0.id == id }
    }

    /// Save progress or failure beside the buttons, then Cancel and Save with equal minimum targets (across where
    /// they fit, stacked in the same order where they do not); then, apart and in the danger tint, Delete Zone
    /// for a saved zone only (N4). While a write is in flight Cancel and Delete are off: neither could stop it.
    private var actions: some View {
        VStack(spacing: MagraSpace.l) {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                if let note = model.saveStatus.note(isNewZone: model.isNewDraft) {
                    HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
                        if model.isSaving { ProgressView() }
                        Text(note)
                            .font(MagraType.label)
                            .foregroundStyle(model.saveStatus == .failed ? MagraColor.danger : MagraColor.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("zones.saveStatus")
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MagraSpace.s) { actionButtons }
                    VStack(spacing: MagraSpace.s) { actionButtons }
                }
            }
            if let zone = existingZone {
                Button(role: .destructive) { model.askDelete(zone) } label: {
                    Label("Delete Zone", systemImage: "trash")
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .buttonSizing(.flexible)
                .disabled(model.editsLocked || !model.saveStatus.allowsDelete)
                .accessibilityIdentifier("zones.delete")
            }
        }
    }

    @ViewBuilder private var actionButtons: some View {
        Button("Cancel") { model.cancelDraft() }
            .buttonStyle(.glass)
            .controlSize(.large)
            .buttonSizing(.flexible)
            .disabled(!model.saveStatus.allowsCancel)
            .accessibilityIdentifier("zones.cancel")
        Button(model.saveStatus.saveTitle) { Task { await model.saveDraft() } }
        .trackexPrimaryAction()
        .disabled(!model.saveStatus.allowsSave)
        .accessibilityIdentifier("zones.save")
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Text(model.zones.isEmpty ? "No zones" : (model.zones.count == 1 ? "1 zone" : "\(model.zones.count) zones"))
                .font(MagraType.cardTitle)
                .foregroundStyle(model.zones.isEmpty ? MagraColor.text2 : MagraColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if !model.zones.isEmpty {
                List {
                    ForEach(model.zones) { zone in
                        row(zone)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if rowHeights[zone.id] != height { rowHeights[zone.id] = height }
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(MagraColor.hairline)
                            .listRowInsets(EdgeInsets())
                            .swipeActions {
                                Button("Delete", role: .destructive) { model.askDelete(zone) }
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, MagraLayout.minimumTapTarget)
                // At most the rows it wants and at least one row; within that, what the cap leaves.
                .frame(minHeight: min(rowsHeight, MagraLayout.minimumTapTarget), maxHeight: rowsHeight)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if listShownHeight != height { listShownHeight = height }
                }
                .scrollDisabled(listShownHeight + 0.5 >= measuredListHeight)
            }
        }
    }

    /// Every row as measured, before it is measured the 44 pt minimum.
    private var measuredListHeight: CGFloat {
        model.zones.map { rowHeights[$0.id] ?? MagraLayout.minimumTapTarget }.reduce(0, +)
    }

    /// The height the list asks for: its rows as measured, at most `TrackexLayout.zonePeekRows` of them, or at
    /// the accessibility sizes all of them; the panel cap may give it less.
    private var rowsHeight: CGFloat {
        let heights = model.zones.map { rowHeights[$0.id] ?? MagraLayout.minimumTapTarget }
        let rows = dynamicTypeSize.isAccessibilitySize ? heights : Array(heights.prefix(TrackexLayout.zonePeekRows))
        return rows.reduce(0, +)
    }

    private func row(_ zone: Zone) -> some View {
        Button {
            model.beginEdit(zone)
            centre(on: zone.circle.centre, metres: max(zone.circle.radiusMetres * 6, 600))
        } label: {
            LabeledContent(zone.name) {
                Text(ZoneRadiusText.short(zone.circle.radiusMetres)).monospacedDigit()
            }
            .foregroundStyle(MagraColor.text)
        }
        .accessibilityLabel("\(zone.name), \(ZoneRadiusText.spoken(zone.circle.radiusMetres))")
    }
}
