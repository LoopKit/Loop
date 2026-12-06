import SwiftUI
import LoopCore

struct CarbsSettingsView: View {
    @State private var limits = UserDefaults.standard.carbEntryLimits
    @State private var showingLimitsEditor = false
    @State private var missedMealsEnabled = UserDefaults.standard.missedMealNotificationsEnabled

    var body: some View {
        List {
            Section {
                Button {
                    showingLimitsEditor = true
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Carb Entry Limits")
                                .font(.body)
                                .foregroundStyle(.primary)
                            LabeledContent("Large Meal Warning") {
                                Text("\(limits.warningGrams, format: .number.precision(.fractionLength(0...1))) g")
                            }
                            .foregroundStyle(.secondary)
                            LabeledContent("Maximum Carb Entry") {
                                Text("\(limits.maximumGrams, format: .number.precision(.fractionLength(0...1))) g")
                            }
                            .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)

                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("carbSettingsEntryLimits")
            }

            if FeatureFlags.missedMealNotifications {
                Section {
                    Toggle("Missed Meal Notifications", isOn: $missedMealsEnabled)
                        .accessibilityIdentifier("carbSettingsMissedMealNotifications")
                } footer: {
                    Text("When enabled, Loop can notify you when it detects a meal that wasn't logged.")
                }
            }
        }
        .insetGroupedListStyle()
        .navigationTitle("Carbs")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingLimitsEditor) {
            NavigationStack {
                CarbEntryLimitsEditor(limits: limits)
            }
        }
        .onAppear {
            limits = UserDefaults.standard.carbEntryLimits
            missedMealsEnabled = UserDefaults.standard.missedMealNotificationsEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: .carbSettingsDidChange)) { _ in
            limits = UserDefaults.standard.carbEntryLimits
        }
        .onChange(of: missedMealsEnabled) { _, enabled in
            UserDefaults.standard.missedMealNotificationsEnabled = enabled
        }
    }
}
