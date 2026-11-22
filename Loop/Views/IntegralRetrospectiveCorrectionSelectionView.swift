//
//  IntegralRetrospectiveCorrectionSelectionView.swift
//  Loop
//
//  Created by Jonas Björkert on 2023-06-04.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//
import Foundation
import SwiftUI
import LoopAlgorithm
import LoopKit
import LoopKitUI

public struct IntegralRetrospectiveCorrectionSelectionView: View {
    @Binding var isIntegralRetrospectiveCorrectionEnabled: Bool
    
    public var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text(NSLocalizedString("Integral Retrospective Correction", comment: "Title for integral retrospective correction experiment description"))
                    .font(.headline)
                    .padding(.bottom, 20)

                Divider()

                Text(ExperimentOption.integralRetrospectiveCorrection.explanation)
                    .foregroundColor(.secondary)
                Divider()

                Toggle(NSLocalizedString("Enable Integral Retrospective Correction", comment: "Title for Integral Retrospective Correction toggle"), isOn: $isIntegralRetrospectiveCorrectionEnabled)
                    .padding(.top, 20)
            }
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
    
}

struct IntegralRetrospectiveCorrectionSelectionView_Previews: PreviewProvider {
    static var previews: some View {
        IntegralRetrospectiveCorrectionSelectionView(isIntegralRetrospectiveCorrectionEnabled: .constant(true))
    }
}
