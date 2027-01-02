//
//  MealPieces.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI
import UIKit

private typealias P = LoopDesign.Palette

// MARK: - Speeds

/// Loop's usual absorption times.
enum MealSpeed: CaseIterable {
    case fast, medium, slow

    /// The emoji FoodTypeRow uses for each default absorption time; the entry stores it as its food type.
    var emoji: String {
        switch self {
        case .fast: return "🍭"
        case .medium: return "🌮"
        case .slow: return "🍕"
        }
    }

    var title: String {
        switch self {
        case .fast: return NSLocalizedString("Fast", comment: "Carb entry absorption choice: food that absorbs quickly, such as sweets")
        case .medium: return NSLocalizedString("Medium", comment: "Carb entry absorption choice: a typical mixed meal")
        case .slow: return NSLocalizedString("Slow", comment: "Carb entry absorption choice: food that absorbs slowly, such as pizza")
        }
    }

    func absorptionTime(in times: DefaultAbsorptionTimes) -> TimeInterval {
        switch self {
        case .fast: return times.fast
        case .medium: return times.medium
        case .slow: return times.slow
        }
    }

    /// The speed whose usual time is nearest, for the emoji saved with any other time.
    static func nearest(to absorptionTime: TimeInterval, in times: DefaultAbsorptionTimes) -> MealSpeed {
        allCases.min { abs($0.absorptionTime(in: times) - absorptionTime) < abs($1.absorptionTime(in: times) - absorptionTime) } ?? .medium
    }

    /// Whether a food type only stands for a speed, rather than being one the person chose.
    static func isStandIn(_ food: String) -> Bool {
        food.isEmpty || allCases.contains { $0.emoji == food }
    }
}

// MARK: - Words

/// How a meal's times read on Add carbs.
enum MealWords {
    /// "30 minutes", "3 hours", "4.5 hours"
    static func duration(_ interval: TimeInterval) -> String {
        let minutes = (interval / 60).rounded()
        if minutes < 60 { return wide(Measurement(value: minutes, unit: UnitDuration.minutes)) }
        if minutes.truncatingRemainder(dividingBy: 30) == 0 { return wide(Measurement(value: minutes / 60, unit: UnitDuration.hours)) }
        return LoopFormat.duration(interval)
    }

    private static func wide(_ measurement: Measurement<UnitDuration>) -> String {
        measurement.formatted(.measurement(width: .wide, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1))))
    }

    /// "Now", "30 min ago", "1 hr ago"
    static func ago(_ minutes: Int) -> String {
        guard minutes > 0 else { return NSLocalizedString("Now", comment: "Carb entry time choice: eaten now") }
        let length = minutes < 60 ? Measurement(value: Double(minutes), unit: UnitDuration.minutes) : Measurement(value: Double(minutes) / 60, unit: UnitDuration.hours)
        return String(format: NSLocalizedString("%1$@ ago", comment: "Carb entry time choice: eaten this long before now. (1: duration, e.g. 15m or 1h)"),
                      length.formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1)))))
    }

    /// When the meal was eaten, as a word and the part that changes. `minutesAgo` is set when it was chosen that way, so it
    /// reads the way it was chosen.
    static func eaten(_ date: Date, minutesAgo: Int?, now: Date = Date(), calendar: Calendar = .current) -> (lead: String, value: String) {
        let eaten = NSLocalizedString("Eaten", comment: "Carb entry section title: when the food was eaten")
        if minutesAgo == 0 { return (eaten, NSLocalizedString("now", comment: "Chart x-axis label marking the current time")) }
        if let minutesAgo { return (eaten, ago(minutesAgo)) }
        let time = clock(date, calendar: calendar)
        if date > now { return (NSLocalizedString("Eating", comment: "On Add carbs, before the time of a meal that will be eaten later, as in: Eating at 19:30"), String(format: NSLocalizedString("at %1$@", comment: "On Add carbs, after Eaten or Eating (1: time)"), time)) }
        if !calendar.isDate(date, inSameDayAs: now) { return (eaten, String(format: NSLocalizedString("at %1$@ yesterday", comment: "On Add carbs, after Eaten: a meal eaten before midnight (1: time)"), time)) }
        return (eaten, String(format: NSLocalizedString("at %1$@", comment: "On Add carbs, after Eaten or Eating (1: time)"), time))
    }

    /// The time, with its time zone in the hour repeated when clocks go back, to say which one it is.
    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        let time = LoopFormat.time(date)
        guard [-1.0, 1].contains(where: { repeats(date, after: $0 * 3600, calendar: calendar) }), let zone = calendar.timeZone.abbreviation(for: date) else { return time }
        return "\(time) \(zone)"
    }

    static func isSameMinute(_ a: Date, _ b: Date) -> Bool {
        (a.timeIntervalSinceReferenceDate / 60).rounded(.down) == (b.timeIntervalSinceReferenceDate / 60).rounded(.down)
    }

    private static func repeats(_ date: Date, after interval: TimeInterval, calendar: Calendar) -> Bool {
        calendar.dateComponents([.hour, .minute], from: date) == calendar.dateComponents([.hour, .minute], from: date.addingTimeInterval(interval))
    }

    /// The moment a time of day stands for. The times on offer span less than a day, so each stands for one at most, except
    /// in the hour repeated when clocks go back: there it stays on the side of the change `current` is on, or is the later
    /// one. A time outside them goes to the nearer end.
    static func moment(at time: Date, within range: ClosedRange<Date>, keeping current: Date, calendar: Calendar = .current) -> Date {
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        func match(after date: Date, _ direction: Calendar.SearchDirection) -> Date? {
            calendar.nextDate(after: date, matching: parts, matchingPolicy: .nextTime, direction: direction)
        }
        // Searching backwards meets the later of two repeated times first.
        guard let last = match(after: range.upperBound.addingTimeInterval(1), .backward) else { return range.upperBound }
        if range.contains(last) {
            let first = last.addingTimeInterval(-3600), zone = calendar.timeZone
            let keepsFirst = repeats(last, after: -3600, calendar: calendar) && range.contains(first) && zone.secondsFromGMT(for: first) == zone.secondsFromGMT(for: current)
            return keepsFirst ? first : last
        }
        let next = match(after: range.upperBound, .forward) ?? .distantFuture
        return next.timeIntervalSince(range.upperBound) < range.lowerBound.timeIntervalSince(last) ? range.upperBound : range.lowerBound
    }
}

// MARK: - The amount

/// Grams as they're typed and read back, to one decimal place.
enum CarbAmountText {
    private static let formatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        formatter.usesGroupingSeparator = false
        return formatter
    }()

    static var separator: String { formatter.decimalSeparator ?? "." }

    static func text(for grams: Double?) -> String {
        grams.flatMap { $0 > 0 ? formatter.string(from: NSNumber(value: $0)) : nil } ?? ""
    }

    static func grams(in text: String) -> Double? {
        formatter.number(from: text)?.doubleValue
    }

    /// An amount from elsewhere as the field would hold it, or nil when it couldn't.
    static func entered(_ grams: Double) -> Double? {
        let tenths = (grams * 10).rounded()
        return tenths >= 1 && tenths < 10_000 ? tenths / 10 : nil
    }

    /// Whether the field takes this: up to three digits, then one decimal place.
    static func allows(_ text: String, separator: String = separator) -> Bool {
        let parts = text.components(separatedBy: separator)
        guard parts.count <= 2, parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return false }
        return parts[0].count <= 3 && (parts.count == 1 || parts[1].count <= 1)
    }

    /// The amount after a key, or nil when the key can't be taken. Digits after an amount that was filled in replace it. A
    /// hardware keyboard can send the other decimal mark, which counts as this one: dropped, 3.5 would become 35.
    static func typing(_ key: String, in range: NSRange, of current: NSString, wasFilledIn: Bool, separator: String = separator) -> String? {
        let key = key == "." || key == "," ? separator : key
        let text = wasFilledIn && !key.isEmpty ? key : current.replacingCharacters(in: range, with: key)
        return allows(text, separator: separator) ? text : nil
    }

    static func font(size: CGFloat) -> UIFont {
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .bold)
        return UIFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size)
    }
}

/// The amount on the iPhone's number pad. It is a UIKit field because the pad has to rise with the sheet, leave at once
/// when another control takes its place, and, as on a calculator, start afresh when digits follow an amount that was
/// filled in: 5 after a saved 35 is 5, not 355.
struct CarbAmountPadField: UIViewRepresentable {
    @Binding var grams: Double?
    @Binding var isFocused: Bool
    /// Changes whenever a saved food fills the amount in, even with the grams already there.
    let fills: Int
    let font: UIFont

    func makeUIView(context: Context) -> PadField {
        let field = PadField()
        context.coordinator.fills = fills
        field.keyboardType = .decimalPad
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged), for: .editingChanged)
        field.setContentHuggingPriority(.required, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.textColor = UIColor(P.carbsInk)
        field.tintColor = UIColor(P.carbs)
        field.accessibilityLabel = NSLocalizedString("Amount Consumed", comment: "Label for carb quantity entry row on carb entry screen")
        field.accessibilityIdentifier = "textField_CarbsAmount"
        field.text = CarbAmountText.text(for: grams)
        field.wasFilledIn = field.hasText
        field.wantsPad = isFocused
        return field
    }

    func updateUIView(_ field: PadField, context: Context) {
        context.coordinator.parent = self
        field.font = font
        field.attributedPlaceholder = NSAttributedString(string: "0", attributes: [.foregroundColor: UIColor(P.inkMuted).withAlphaComponent(isFocused ? 0 : 0.6), .font: font])
        // What's typed already shows its own amount ("3." is 3), so only a change from elsewhere rewrites it.
        if (CarbAmountText.grams(in: field.text ?? "") ?? 0) != (grams ?? 0) || context.coordinator.fills != fills {
            context.coordinator.fills = fills
            field.text = CarbAmountText.text(for: grams)
            field.wasFilledIn = field.hasText
            field.placeCaretAtEnd()
            field.invalidateIntrinsicContentSize()
        }
        field.wantsPad = isFocused
        if isFocused {
            if !field.isFirstResponder { field.takePad() }
        } else if field.isFirstResponder {
            DispatchQueue.main.async { field.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PadField, context: Context) -> CGSize? {
        let text = uiView.text ?? ""
        let shown = text.isEmpty ? (isFocused ? "" : "0") : text
        let size = (shown as NSString).size(withAttributes: [.font: font])
        // Room for the caret after the last digit.
        return CGSize(width: ceil(size.width) + 6, height: ceil(font.lineHeight))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Takes the pad as soon as it's in a window, so the pad rises with the sheet, and keeps asking for a moment while
    /// a presentation or a push is still settling.
    final class PadField: UITextField {
        var wantsPad = false
        /// The amount came from a saved food or a saved entry rather than being typed here.
        var wasFilledIn = false
        private var attempts = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if wantsPad { takePad() }
        }

        func takePad() {
            attempts = 0
            tryTakingPad()
        }

        private func tryTakingPad() {
            guard wantsPad, !isFirstResponder else { return }
            if window != nil && becomeFirstResponder() { return }
            attempts += 1
            guard attempts < 12 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tryTakingPad() }
        }

        /// As tall as the figures, not the whole line.
        override func caretRect(for position: UITextPosition) -> CGRect {
            let rect = super.caretRect(for: position)
            return rect.insetBy(dx: 0, dy: rect.height * 0.14)
        }

        func placeCaretAtEnd() {
            selectedTextRange = textRange(from: endOfDocument, to: endOfDocument)
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: CarbAmountPadField
        var fills = 0

        init(_ parent: CarbAmountPadField) { self.parent = parent }

        @objc func textChanged(_ field: PadField) {
            field.wasFilledIn = false
            parent.grams = CarbAmountText.grams(in: field.text ?? "")
        }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            guard let field = field as? PadField else { return false }
            let wasFilledIn = field.wasFilledIn
            let current = (field.text ?? "") as NSString
            guard let text = CarbAmountText.typing(string, in: range, of: current, wasFilledIn: wasFilledIn) else { return false }
            // Deletions and plain digits are the field's own to make, which keeps its caret where it was.
            if !wasFilledIn || string.isEmpty, text == current.replacingCharacters(in: range, with: string) { return true }
            field.text = text
            field.placeCaretAtEnd()
            textChanged(field)
            return false
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            if !parent.isFocused { parent.isFocused = true }
            DispatchQueue.main.async { (field as? PadField)?.placeCaretAtEnd() }
        }
    }
}

// MARK: - The pad's space

/// How far the keyboard reaches up into a screen, measured against the screen itself. SwiftUI stops making room for the
/// keyboard after a push and a pop in a sheet, which leaves the pad over whatever should sit on it.
struct KeyboardSpaceReader: UIViewRepresentable {
    struct Space: Equatable {
        var keyboard: CGFloat = 0
        /// The home indicator's share of the bottom of the screen.
        var inset: CGFloat = 0
    }

    let changed: (Space) -> Void

    func makeUIView(context: Context) -> Reader {
        let reader = Reader()
        reader.changed = changed
        return reader
    }

    func updateUIView(_ reader: Reader, context: Context) { reader.changed = changed }

    final class Reader: UIView {
        var changed: ((Space) -> Void)?
        /// The keyboard's frame on screen while it's up.
        private var keyboardFrame: CGRect?
        private var reported: Space?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func keyboardWillChange(_ note: Notification) {
            keyboardFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            report()
        }

        @objc private func keyboardWillHide(_ note: Notification) {
            keyboardFrame = nil
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        private func report() {
            guard let window else { return }
            var space = Space(keyboard: 0, inset: window.safeAreaInsets.bottom)
            if let keyboardFrame {
                let local = convert(keyboardFrame, from: window.screen.coordinateSpace)
                space.keyboard = max(0, bounds.maxY - local.minY).rounded()
            }
            guard space != reported else { return }
            reported = space
            DispatchQueue.main.async { [weak self] in self?.changed?(space) }
        }
    }
}
