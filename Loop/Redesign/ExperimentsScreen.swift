//
//  ExperimentsScreen.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopAlgorithm
import LoopKit
import LoopKitUI

private typealias P = LoopDesign.Palette

/// Settings → Algorithm Experiments: the caution in full, then each experiment and whether it is on.
struct ExperimentsScreen: View {
    let automaticDosingStrategy: AutomaticDosingStrategy
    /// Counts returns to this list, so a switch thrown on an experiment's page shows here.
    @State private var visits = 0

    var body: some View {
        List {
            Section {
                SettingsCallout(severity: .warning, message: [
                    NSLocalizedString("Algorithm Experiments are optional modifications to the Loop Algorithm. These modifications are less tested than the standard Loop Algorithm, so please use carefully.", comment: "Algorithm Experiments description."),
                    NSLocalizedString("In future versions of Loop these experiments may change, end up as standard parts of the Loop Algorithm, or be removed from Loop entirely. Please follow along in the Loop Zulip chat to stay informed of possible changes to these features.", comment: "Algorithm Experiments description second paragraph."),
                ].joined(separator: "\n\n"))
            }
            Section {
                let _ = visits
                ForEach(ExperimentOption.allInListOrder, id: \.self) { option in
                    NavigationLink(destination: ExperimentPage(option: option, automaticDosingStrategy: automaticDosingStrategy)) {
                        SettingsRow(symbol: option.symbol, title: option.pageTitle, value: onOff(option.isOn(with: automaticDosingStrategy)))
                    }
                }
            } footer: {
                Text(NSLocalizedString("About 2 weeks with the same setup is a good amount of time to see a change in outcomes such as time in range and lows. Over just a few days, ordinary day-to-day variation can hide or exaggerate the effect.", comment: "Suggested length of time to try an algorithm experiment setup."))
            }
        }
        .insetGroupedListStyle()
        .settingsPage()
        .navigationTitle(NSLocalizedString("Algorithm Experiments", comment: "Navigation title for algorithms experiments screen"))
        .onAppear { visits += 1 }
    }
}

/// One experiment: what it does, what changes, and the switch after both.
private struct ExperimentPage: View {
    let option: ExperimentOption
    let automaticDosingStrategy: AutomaticDosingStrategy
    @AppStorage private var isOn: Bool

    init(option: ExperimentOption, automaticDosingStrategy: AutomaticDosingStrategy) {
        self.option = option
        self.automaticDosingStrategy = automaticDosingStrategy
        _isOn = AppStorage(wrappedValue: false, option.defaultsKey)
    }

    var body: some View {
        List {
            Section {
                ForEach(option.whatItDoes, id: \.self, content: paragraph)
            } header: {
                SectionHeader(label: NSLocalizedString("What it does", comment: "Header on an algorithm experiment's page over what the experiment is"))
            }
            Section {
                ForEach(option.whatChanges, id: \.self, content: paragraph)
            } header: {
                SectionHeader(label: NSLocalizedString("What changes", comment: "Header on an algorithm experiment's page over how dosing differs while it is on"))
            }
            Section {
                if option.isAvailable(with: automaticDosingStrategy) {
                    Toggle(option.switchTitle, isOn: $isOn)
                } else {
                    Text(NSLocalizedString("This option only applies when Loop's Dosing Strategy is set to Automatic Bolus.", comment: "String shown when glucose based partial application cannot be enabled because dosing strategy is not set to Automatic Bolus"))
                }
            }
        }
        .insetGroupedListStyle()
        .settingsPage()
        .navigationTitle(option.pageTitle)
    }

    /// A paragraph that opens with its own short label, such as "After a low:", has the label in bold.
    private func paragraph(_ text: String) -> some View {
        let parts = text.split(separator: ":", maxSplits: 1)
        let label = parts.count == 2 && parts[0].count <= 30 ? Text(parts[0] + ":").bold() + Text(parts[1]) : Text(text)
        return label
            .foregroundStyle(P.ink)
            .padding(.vertical, LoopDesign.Space.s1)
    }
}

extension ExperimentOption {
    static let allInListOrder: [ExperimentOption] = [.guardAndRunway, .slowRetrospectiveCorrection, .glucoseBasedApplicationFactor, .integralRetrospectiveCorrection]

    /// The name on the experiment's row and page. Guard + Runway shows its version, which its history entry leaves out.
    var pageTitle: String {
        self == .guardAndRunway
            ? NSLocalizedString("Guard + Runway v2", comment: "Title of guard and runway experiment, second version")
            : title
    }

    var switchTitle: String {
        switch self {
        case .guardAndRunway: return NSLocalizedString("Enable Guard + Runway v2", comment: "Title for Guard + Runway toggle, second version")
        case .slowRetrospectiveCorrection: return NSLocalizedString("Enable Slow Retrospective Correction", comment: "Title for Slow Retrospective Correction toggle")
        case .glucoseBasedApplicationFactor: return NSLocalizedString("Enable Glucose Based Partial Application", comment: "Title for Glucose Based Partial Application toggle")
        case .integralRetrospectiveCorrection: return NSLocalizedString("Enable Integral Retrospective Correction", comment: "Title for Integral Retrospective Correction toggle")
        }
    }

    var symbol: String {
        switch self {
        case .guardAndRunway: return "shield.lefthalf.filled"
        case .slowRetrospectiveCorrection: return "tortoise.fill"
        case .glucoseBasedApplicationFactor: return "percent"
        case .integralRetrospectiveCorrection: return "sum"
        }
    }

    /// Glucose Based Partial Application changes the size of automatic boluses, so without them it can't be used.
    func isAvailable(with strategy: AutomaticDosingStrategy) -> Bool {
        self != .glucoseBasedApplicationFactor || strategy == .automaticBolus
    }

    func isOn(with strategy: AutomaticDosingStrategy, defaults: UserDefaults = .standard) -> Bool {
        isAvailable(with: strategy) && defaults.bool(forKey: defaultsKey)
    }

    private var paragraphs: [String] { explanation.components(separatedBy: "\n\n") }

    /// Glucose Based Partial Application first says what Loop does without it.
    private var introduction: Int { self == .glucoseBasedApplicationFactor ? 2 : 1 }

    var whatItDoes: [String] { Array(paragraphs.prefix(introduction)) }
    var whatChanges: [String] { Array(paragraphs.dropFirst(introduction)) }
}
