//
//  Color.swift
//  LoopUI
//
//  Created by Nathaniel Hamming on 2020-07-28.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import SwiftUI

// MARK: - Color palette for common elements
extension Color {
    public static let carbs = Color("carbs")
    
    public static let fresh = Color("fresh")

    public static let glucose = Color("glucose")

    public static let insulin = Color("insulin")

    public static let presets = Color("presets")

    // The loopAccent color is intended to be use as the app accent color.
    public static let loopAccent = Color("accent")
    
    public static let warning = Color("warning")
    
    // Same as the Statistics time-in-range bar; Loop has no glucose-band colorsets.
    public static let glucoseVeryHigh = Color(red: 0.85, green: 0.55, blue: 0.24)

    public static let glucoseHigh = Color(red: 0.91, green: 0.77, blue: 0.26)

    public static let glucoseNormal = Color(red: 0.36, green: 0.65, blue: 0.37)

    public static let glucoseLow = Color(red: 0.85, green: 0.26, blue: 0.24)

    public static let glucoseVeryLow = Color(red: 0.60, green: 0.13, blue: 0.15)
}


// Color version of the UIColor context colors
extension Color {
    public static let agingColor = warning
    
    public static let axisLabelColor = secondary
    
    public static let axisLineColor = clear
    
    public static let cellBackgroundColor = Color(UIColor.cellBackgroundColor)
    
    public static let carbTintColor = carbs
    
    public static let critical = red
    
    public static let destructive = critical
    
    public static let glucoseTintColor = glucose
    
    public static let gridColor = Color(UIColor.gridColor)

    public static let invalid = critical

    public static let insulinTintColor = insulin
    
    public static let pumpStatusNormal = insulin
    
    public static let staleColor = critical
    
    public static let unknownColor = Color(UIColor.unknownColor)
}
