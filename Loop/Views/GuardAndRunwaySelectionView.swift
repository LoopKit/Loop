//
//  GuardAndRunwaySelectionView.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopAlgorithm

public struct GuardAndRunwaySelectionView: View {
    @Binding var isGuardAndRunwayEnabled: Bool

    public var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text(NSLocalizedString("Guard + Runway v2", comment: "Title for guard and runway experiment description, second version"))
                    .font(.headline)
                    .padding(.bottom, 20)

                Divider()

                Text(ExperimentOption.guardAndRunway.explanation)
                    .foregroundColor(.secondary)
                Divider()

                Toggle(NSLocalizedString("Enable Guard + Runway v2", comment: "Title for Guard + Runway toggle, second version"), isOn: $isGuardAndRunwayEnabled)
                    .padding(.top, 20)
            }
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct GuardAndRunwaySelectionView_Previews: PreviewProvider {
    static var previews: some View {
        GuardAndRunwaySelectionView(isGuardAndRunwayEnabled: .constant(true))
    }
}
