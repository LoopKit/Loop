//
//  LoopControls.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI

private typealias P = LoopDesign.Palette

/// The full-width button that commits a screen.
///
/// Its colour says what the tap does: insulin's orange only when it gives insulin, carbs' green only when it saves
/// carbs, and the app's blue for anything else. Text on a fill is black, as on the Bolus and Add carbs screens.
struct LoopActionButtonStyle: ButtonStyle {
    enum Role {
        case insulin
        case carbs
        /// Saves or starts something that isn't insulin or carbs.
        case primary
        /// A second choice beside or under a primary button.
        case quiet
        /// Ends or deletes something.
        case destructive
    }

    var role: Role = .primary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(LoopDesign.Typeface.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? ink : P.inkMuted)
            .padding(.horizontal, LoopDesign.Space.s4)
            .padding(.vertical, LoopDesign.Space.s2)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(isEnabled ? fill : P.surfaceSunken, in: RoundedRectangle(cornerRadius: LoopDesign.Radius.button, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: LoopDesign.Radius.button, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }

    private var ink: Color {
        switch role {
        case .insulin, .carbs, .primary: return P.onFill
        case .quiet: return P.ink
        case .destructive: return P.statusCritical
        }
    }

    private var fill: Color {
        switch role {
        case .insulin: return P.insulin
        case .carbs: return P.carbs
        case .primary: return P.accent
        case .quiet: return P.surfaceSunken
        case .destructive: return P.statusCritical.opacity(0.16)
        }
    }
}

extension ButtonStyle where Self == LoopActionButtonStyle {
    static func loopAction(_ role: LoopActionButtonStyle.Role = .primary) -> LoopActionButtonStyle {
        LoopActionButtonStyle(role: role)
    }
}

/// The symbol at the start of a settings row. It is grey because colour in this interface always means a quantity
/// (glucose, insulin, carbs) or a state that needs attention, and a settings row is neither.
struct RowSymbol: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(P.ink)
            .frame(width: 30, height: 30)
            .background(P.surfaceSunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}
