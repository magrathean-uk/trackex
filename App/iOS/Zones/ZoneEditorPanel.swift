import MapKit
import SwiftUI
import TrackexCore
import TrackexUI

/// The panel under the zones map: purge result, the draft editor and the zone list.
extension ZoneEditorView {
    @ViewBuilder
    var panel: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            if let message = model.errorMessage {
                Text(message).font(TTType.bannerBody).foregroundStyle(Color.statusError)
            }
            if let offer = model.offer, offer.outcome != .offered {
                resultLine(offer)
            }
            if model.draft != nil {
                // Scrolls, so Save and Delete stay reachable at large text sizes.
                ScrollView {
                    editor.frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                list
            }
        }
        .padding(.horizontal, TTSpace.screenPadding)
        .padding(.top, TTSpace.m)
        .padding(.bottom, TTSpace.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.surfaceRaised)
        .overlay(alignment: .top) { Rectangle().fill(Color.hairline).frame(height: 0.5) }
    }

    private func resultLine(_ offer: PurgeOffer) -> some View {
        let colour: Color = switch offer.outcome {
        case .confirmed: .statusOK
        case .failed, .quarantined: .statusError
        default: .statusPending
        }
        return HStack(alignment: .top, spacing: 10) {
            Circle().fill(colour).frame(width: 8, height: 8).padding(.top, 6)
            Text(offer.summary).font(TTType.label).foregroundStyle(Color.textPrimary)
            Spacer()
            Button("Done") { model.declinePurge() }
                .font(TTType.bodyText)
                .ttMinimumTapTarget()
        }
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, 10)
        .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityIdentifier("zonePurgeResult")
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            TextField("Name", text: Binding(
                get: { model.draft?.name ?? "" },
                set: { model.draft?.name = $0 }
            ))
            .font(TTType.rowTitle)
            .padding(.horizontal, TTSpace.m)
            .frame(height: TTLayout.minimumTapTarget)
            .background(Color.surfaceControl, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            Text("Radius \(Int(model.draft?.circle.radiusMetres ?? 0)) m")
                .font(TTType.label)
                .foregroundStyle(Color.textPrimary)
            Slider(
                value: Binding(
                    get: { model.draft?.circle.radiusMetres ?? ZoneEditorModel.defaultRadiusMetres },
                    set: { model.setRadius($0) }
                ),
                in: ZoneEditorModel.radiusRange,
                step: 10
            )
            .tint(Color.trackexAccent)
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
            HStack {
                Button("Cancel", role: .cancel) { model.cancelDraft() }
                    .font(TTType.rowTitle)
                    .ttMinimumTapTarget()
                Spacer()
                if let id = model.draft?.id, let zone = model.zones.first(where: { $0.id == id }) {
                    Button("Delete", role: .destructive) { model.askDelete(zone) }
                        .font(TTType.rowTitle)
                        .foregroundStyle(Color.statusError)
                        .ttMinimumTapTarget()
                    Spacer()
                }
                Button("Save") { Task { await model.saveDraft() } }
                    .font(TTType.bodyEmphasized)
                    .foregroundStyle(Color.onFill)
                    .padding(.horizontal, TTSpace.xl)
                    .frame(minHeight: TTLayout.minimumTapTarget)
                    .background(Color.trackexAccent, in: Capsule())
                    .contentShape(Capsule())
                    .disabled(model.isSaving)
            }
        }
    }

    private var rangeUpperLabel: String {
        let upper = ZoneEditorModel.radiusRange.upperBound
        return upper >= 1000 ? "\(Int(upper / 1000)) km" : "\(Int(upper)) m"
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: TTSpace.s) {
            if model.zones.isEmpty {
                Text(canAddHere
                     ? "Tap Add zone here, or long press the map where the zone should be."
                     : "Move the map to the place first, then tap Add zone here, or long press the map.")
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
            } else {
                Text(model.zones.count == 1 ? "1 ZONE" : "\(model.zones.count) ZONES")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textSecondary)
                List {
                    ForEach(model.zones) { zone in
                        Button {
                            focus(zone)
                            model.beginEdit(zone)
                        } label: {
                            HStack(spacing: TTSpace.m) {
                                Circle()
                                    .strokeBorder(Color.trackexAccent, lineWidth: TTLayout.zoneStroke)
                                    .background(Circle().fill(Color.trackexAccent.opacity(TTOpacity.light)))
                                    .frame(width: 22, height: 22)
                                Text(zone.name).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                                Spacer()
                                Text("\(Int(zone.circle.radiusMetres)) m")
                                    .font(TTType.caption)
                                    .foregroundStyle(Color.textSecondary)
                                Image(systemName: "chevron.right")
                                    .font(TTType.statusSymbol)
                                    .foregroundStyle(Color.textTertiary)
                            }
                        }
                        .listRowBackground(Color.surfaceRaised)
                        .listRowSeparatorTint(Color.hairline)
                        .swipeActions {
                            Button("Delete", role: .destructive) { model.askDelete(zone) }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func focus(_ zone: Zone) {
        let centre = CLLocationCoordinate2D(latitude: zone.circle.centre.latitude, longitude: zone.circle.centre.longitude)
        withAnimation {
            position = .camera(MapCamera(centerCoordinate: centre, distance: max(zone.circle.radiusMetres * 6, 600)))
        }
    }
}
