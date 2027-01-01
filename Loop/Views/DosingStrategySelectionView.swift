//
//  DosingStrategySelectionView.swift
//  Loop
//
//  Created by Pete Schwamb on 1/16/21.
//  Copyright © 2021 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopCore
import LoopKit
import LoopKitUI

public struct DosingStrategySelectionView: View {
    
    @Binding private var automaticDosingStrategy: AutomaticDosingStrategy
    
    @State private var internalDosingStrategy: AutomaticDosingStrategy
    
    public init(automaticDosingStrategy: Binding<AutomaticDosingStrategy>) {
        self._automaticDosingStrategy = automaticDosingStrategy
        self._internalDosingStrategy = State(initialValue: automaticDosingStrategy.wrappedValue)
    }
    
    public var body: some View {
        if LoopInterfacePreference.useRedesign {
            list
                .settingsPage()
                .navigationTitle(NSLocalizedString("Dosing Strategy", comment: "The title of the Dosing Strategy section in settings"))
        } else {
            list
        }
    }

    private var list: some View {
        List {
            Section {
                options
            }
            .buttonStyle(PlainButtonStyle()) // Disable row highlighting on selection
        }
        .insetGroupedListStyle()
    }

    private static let tempBasalWarning = NSLocalizedString("Temp Basal dosing is deprecated and may be removed in a future release. Automatic Bolus is recommended.", comment: "Deprecation warning for the temp basal only dosing strategy")

    public var options: some View {
        ForEach(AutomaticDosingStrategy.allCases, id: \.self) { strategy in
            VStack(alignment: .leading, spacing: 8) {
                CheckmarkListItem(
                    title: Text(strategy.title),
                    description: Text(strategy.informationalText).foregroundColor(inRedesign(LoopDesign.Palette.inkMuted, classic: nil)),
                    isSelected: Binding(
                        get: { self.automaticDosingStrategy == strategy },
                        set: { isSelected in
                            if isSelected {
                                self.automaticDosingStrategy = strategy
                                self.internalDosingStrategy = strategy // Hack to force update. :(
                            }
                        }
                    )
                )
                if strategy == .tempBasalOnly {
                    if LoopInterfacePreference.useRedesign {
                        SettingsNoteText(note: SettingsNote(text: Self.tempBasalWarning, severity: .warning))
                    } else {
                        Text(Self.tempBasalWarning)
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

extension AutomaticDosingStrategy {
    var informationalText: String {
        switch self {
        case .tempBasalOnly:
            return NSLocalizedString("Loop will set temporary basal rates to increase and decrease insulin delivery.", comment: "Description string for temp basal only dosing strategy")
        case .automaticBolus:
            return NSLocalizedString("Loop will automatically bolus when insulin needs are above scheduled basal, and will use temporary basal rates when needed to reduce insulin delivery below scheduled basal.", comment: "Description string for automatic bolus dosing strategy")
        }
    }

}

struct DosingStrategySelectionView_Previews: PreviewProvider {
    static var previews: some View {
        DosingStrategySelectionView(automaticDosingStrategy: .constant(.automaticBolus))
    }
}
