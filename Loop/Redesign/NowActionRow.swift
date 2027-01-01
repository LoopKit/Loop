//
//  NowActionRow.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI

private typealias P = LoopDesign.Palette

/// The Now screen's three actions, set out like the camera's controls: Add carbs is the shutter, a green key seated in
/// a collar that it sinks into when pressed, with a smaller plain button either side.
///
/// Only the key is filled with colour. Bolus keeps insulin's orange to its symbol, so it doesn't look like the button
/// that delivers. The fills are opaque, not glass, so they look the same on a black page and a light one.
struct NowActionRow: View {
    let actions: NowActions
    let enabled: Bool

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: LoopDesign.Space.s2) {
                addCarbs
                bolus
                presets
            }
        } else {
            // Presets is on the left, where Add carbs used to be, so a tap from habit doesn't open Bolus instead.
            HStack(alignment: .top, spacing: LoopDesign.Space.s2) {
                presets
                addCarbs
                    .accessibilitySortPriority(2)
                bolus
                    .accessibilitySortPriority(1)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
        }
    }

    private var addCarbs: some View {
        button(.addCarbs) { actions.addCarbs() }
            .disabled(!enabled)
    }

    private var bolus: some View {
        button(.bolus) { actions.bolus() }
            .disabled(!enabled)
    }

    /// Never disabled: `enabled` is about dosing, and the Presets screen opens without it.
    private var presets: some View {
        button(.presets) { actions.presets() }
    }

    private func button(_ control: Control, action: @escaping () -> Void) -> some View {
        Button(control.title, action: action)
            .buttonStyle(ControlStyle(control: control, isRow: typeSize.isAccessibilitySize))
            .accessibilityLabel(control.title)
    }

    // MARK: Controls

    private enum Control {
        case addCarbs
        case bolus
        case presets

        var title: String {
            switch self {
            case .addCarbs: return NSLocalizedString("Add carbs", comment: "Button on the Now screen that opens carb entry")
            case .bolus: return NSLocalizedString("Bolus", comment: "Button on the Now screen that opens the bolus screen")
            case .presets: return NSLocalizedString("Presets", comment: "Button on the Now screen that opens override presets (and pre-meal); also its VoiceOver label and menu item")
            }
        }

        /// A line can't usefully hold less than a word, so a long single word shrinks rather than breaking.
        var wordCount: Int { max(1, title.split(separator: " ").count) }

        var symbol: String {
            switch self {
            case .addCarbs: return "fork.knife"
            case .bolus: return "syringe.fill"
            case .presets: return "slider.horizontal.3"
            }
        }

        var symbolSize: CGFloat { self == .addCarbs ? 32 : 26 }

        var symbolColor: Color {
            switch self {
            case .addCarbs: return P.onFill
            case .bolus: return P.insulinInk
            case .presets: return P.ink
            }
        }

        var diameter: CGFloat { self == .addCarbs ? 84 : 68 }
    }

    private struct ControlStyle: ButtonStyle {
        let control: Control
        let isRow: Bool

        func makeBody(configuration: Configuration) -> some View {
            ControlFace(control: control, label: configuration.label, isPressed: configuration.isPressed, isRow: isRow)
        }
    }

    // MARK: Drawing

    private struct ControlFace: View {
        let control: Control
        let label: ButtonStyleConfiguration.Label
        let isPressed: Bool
        let isRow: Bool

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var scheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private static let keyDiameter: CGFloat = 70
        private static let rowShape = RoundedRectangle(cornerRadius: 28, style: .continuous)

        var body: some View {
            Group {
                if isRow {
                    row
                } else {
                    column
                }
            }
            .animation(pressAnimation, value: isPressed)
            .sensoryFeedback(.impact(weight: .light), trigger: isPressed, condition: { _, pressed in pressed })
        }

        /// Down at once, back with a little spring.
        private var pressAnimation: Animation? {
            if reduceMotion { return nil }
            return isPressed ? Animation.easeOut(duration: 0.08) : Animation.spring(response: 0.32, dampingFraction: 0.55)
        }

        private func pressScale(_ scale: CGFloat) -> CGFloat {
            isPressed && !reduceMotion ? scale : 1
        }

        private var isKey: Bool { control == .addCarbs }

        // MARK: Round control with its word beneath

        private var column: some View {
            VStack(spacing: 6) {
                disc
                    .frame(height: Control.addCarbs.diameter, alignment: .bottom)
                title
                    .foregroundStyle(isEnabled ? P.ink : P.inkMuted)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // The whole column takes the tap, not only the circle.
            .contentShape(Rectangle())
        }

        private var disc: some View {
            ZStack {
                if !isEnabled {
                    off(Circle())
                } else {
                    raised(Circle())
                }
                ZStack {
                    if isEnabled && isKey {
                        key(Circle())
                            .frame(width: Self.keyDiameter, height: Self.keyDiameter)
                    }
                    Image(systemName: control.symbol)
                        .font(.system(size: control.symbolSize, weight: .semibold))
                        .foregroundStyle(isEnabled ? control.symbolColor : P.inkMuted)
                        .accessibilityHidden(true)
                }
                // The key sinks into its collar, which stays put.
                .scaleEffect(isKey ? pressScale(0.88) : 1)
            }
            .frame(width: control.diameter, height: control.diameter)
            .scaleEffect(isKey ? 1 : pressScale(0.92))
        }

        @ViewBuilder
        private var title: some View {
            if isKey {
                // "Agregar carbohidratos" takes two lines at the size of the other labels.
                ViewThatFits(in: .horizontal) {
                    label
                        .font(LoopDesign.Typeface.headline)
                        .lineLimit(1)
                    smallTitle(.semibold)
                }
            } else {
                smallTitle(.medium)
            }
        }

        private func smallTitle(_ weight: Font.Weight) -> some View {
            label
                .font(LoopDesign.Typeface.subhead.weight(weight))
                .lineLimit(min(2, control.wordCount))
                .minimumScaleFactor(0.7)
                .allowsTightening(true)
                // Sits on the same baseline as the larger Add carbs label.
                .padding(.top, 2)
        }

        // MARK: Full-width row for accessibility text sizes

        private var row: some View {
            HStack(spacing: LoopDesign.Space.s4) {
                Image(systemName: control.symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(isEnabled ? control.symbolColor : P.inkMuted)
                    .accessibilityHidden(true)
                label
                    .font(LoopDesign.Typeface.headline)
                    .foregroundStyle(isEnabled ? (isKey ? P.onFill : P.ink) : P.inkMuted)
                    .lineLimit(control.wordCount)
                    .minimumScaleFactor(0.5)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LoopDesign.Space.s6)
            .padding(.vertical, LoopDesign.Space.s4)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background {
                if !isEnabled {
                    off(Self.rowShape)
                } else if isKey {
                    key(Self.rowShape)
                } else {
                    raised(Self.rowShape)
                }
            }
            .contentShape(Self.rowShape)
            .scaleEffect(pressScale(0.97))
        }

        // MARK: Surfaces

        /// A plain button, or the collar round the key. It lifts off a light page with a shadow and off a black one
        /// with a lit top edge, where a shadow wouldn't show.
        private func raised<S: InsettableShape>(_ shape: S) -> some View {
            shape
                .fill(raisedFill)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [P.controlThumb, P.controlThumb.opacity(0)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1)
                }
                .shadow(color: P.onFill.opacity(scheme == .dark ? 0 : 0.14), radius: isPressed ? 2 : 6, y: isPressed ? 1 : 3)
        }

        private var raisedFill: Color {
            let pressed = isPressed && !isKey
            if scheme == .dark {
                return pressed ? P.controlThumb : P.surfaceSunken
            }
            return pressed ? P.surfaceSunken : P.surfaceRaised
        }

        /// The green key, flat like every other fill in the app, and darker while pressed.
        private func key<S: InsettableShape>(_ shape: S) -> some View {
            shape
                .fill(P.carbs)
                .overlay { shape.fill(P.onFill.opacity(isPressed ? 0.18 : 0)) }
        }

        /// Off: an empty outline, with nothing raised to press.
        private func off<S: InsettableShape>(_ shape: S) -> some View {
            shape.strokeBorder(P.inkMuted.opacity(0.45), lineWidth: 1.5)
        }
    }
}
