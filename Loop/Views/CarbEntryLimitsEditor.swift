import SwiftUI
import LoopCore
import LoopKit
import LoopKitUI

struct CarbEntryLimitsEditor: View {
    private enum Limit {
        case warning
        case maximum
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.authenticate) private var authenticate
    @State private var warningGrams: Double?
    @State private var maximumGrams: Double?
    @FocusState private var editingLimit: Limit?
    @ScaledMetric(relativeTo: .body) private var amountWidth = 62.0
    @State private var isAuthenticating = false
    private let savedLimits: CarbEntryLimits

    init(limits: CarbEntryLimits) {
        savedLimits = limits
        _warningGrams = State(initialValue: limits.warningGrams)
        _maximumGrams = State(initialValue: limits.maximumGrams)
    }

    private var limits: CarbEntryLimits? {
        guard let warningGrams, let maximumGrams else { return nil }
        return CarbEntryLimits(warningGrams: warningGrams, maximumGrams: maximumGrams)
    }

    private var hasChanges: Bool {
        warningGrams != savedLimits.warningGrams || maximumGrams != savedLimits.maximumGrams
    }

    var body: some View {
        List {
            Section {
                limitRow(
                    .warning,
                    title: "Large Meal Warning",
                    description: "Ask for confirmation above this amount.",
                    grams: $warningGrams,
                    identifier: "carbSettingsWarningGrams"
                )
                limitRow(
                    .maximum,
                    title: "Maximum Carb Entry",
                    description: "Block entries above this amount.",
                    grams: $maximumGrams,
                    identifier: "carbSettingsMaximumGrams"
                )
            } footer: {
                if let warningGrams, let maximumGrams, warningGrams >= maximumGrams {
                    Text("The large meal warning must be below the maximum carb entry.")
                }
            }
        }
        .insetGroupedListStyle()
        .navigationTitle("Carb Entry Limits")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(isAuthenticating)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save)
                    .disabled(!hasChanges || limits == nil || isAuthenticating)
            }
        }
        .interactiveDismissDisabled(hasChanges || isAuthenticating)
    }

    private func limitRow(
        _ limit: Limit,
        title: LocalizedStringKey,
        description: LocalizedStringKey,
        grams: Binding<Double?>,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                HStack(spacing: 4) {
                    TextField(title, value: grams, format: .number.grouping(.never), prompt: Text("0"))
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: amountWidth)
                        .focused($editingLimit, equals: limit)
                        .accessibilityLabel(Text(title))
                        .accessibilityIdentifier(identifier)
                    Text(QuantityFormatter(for: .gram).localizedUnitStringWithPlurality())
                        .foregroundStyle(.secondary)
                }
            } label: {
                Text(title)
                    .accessibilityHidden(true)
            }
            .disabled(isAuthenticating)
            Text(description)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        guard let limits, !isAuthenticating else { return }
        editingLimit = nil
        isAuthenticating = true
        authenticate(NSLocalizedString("Authenticate to save carb entry limits", comment: "Authentication prompt when saving carb entry limits")) { result in
            isAuthenticating = false
            if case .success = result {
                UserDefaults.standard.carbEntryLimits = limits
                dismiss()
            }
        }
    }
}
