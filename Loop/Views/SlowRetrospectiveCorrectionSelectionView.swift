//
//  SlowRetrospectiveCorrectionSelectionView.swift
//  Loop
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import SwiftUI
import LoopAlgorithm

public struct SlowRetrospectiveCorrectionSelectionView: View {
    @Binding var isSlowRetrospectiveCorrectionEnabled: Bool

    public var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text(NSLocalizedString("Slow Retrospective Correction", comment: "Title for slow retrospective correction experiment description"))
                    .font(.headline)
                    .padding(.bottom, 20)

                Divider()

                Text(ExperimentOption.slowRetrospectiveCorrection.explanation)
                    .foregroundColor(.secondary)
                Divider()

                Toggle(NSLocalizedString("Enable Slow Retrospective Correction", comment: "Title for Slow Retrospective Correction toggle"), isOn: $isSlowRetrospectiveCorrectionEnabled)
                    .padding(.top, 20)
            }
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SlowRetrospectiveCorrectionSelectionView_Previews: PreviewProvider {
    static var previews: some View {
        SlowRetrospectiveCorrectionSelectionView(isSlowRetrospectiveCorrectionEnabled: .constant(true))
    }
}
