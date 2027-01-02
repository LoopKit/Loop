//
//  CarbsLeftChart.swift
//  Loop
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopAlgorithm
import SwiftUI

private typealias P = LoopDesign.Palette

/// Loop's model of one meal, as the share of its carbs absorbed (PiecewiseLinearAbsorption in LoopAlgorithm). The rate
/// rises to its peak at 15% of the absorption time, holds until half way, then falls to nothing.
enum MealModel {
    /// The share absorbed once `t` of the absorption time has passed: the area under the rate so far, over all of it.
    static func absorbed(_ t: Double) -> Double {
        let t = min(max(t, 0), 1)
        let area: Double
        if t < 0.15 {
            area = t * t / 0.3
        } else if t < 0.5 {
            area = 0.075 + (t - 0.15)
        } else {
            area = 0.425 + ((t - 0.5) - (t * t - 0.25) / 2) / 0.5
        }
        return min(1, area / 0.675)
    }

    /// When half the carbs have been absorbed, as a share of the absorption time.
    static let half = 0.4125
}

/// Carbs on board from earlier meals, as Loop forecasts them.
struct CarbsTimeline: Equatable {
    private let values: [TimedValue]

    init(_ values: [TimedValue] = []) { self.values = values.sorted { $0.date < $1.date } }

    func grams(at date: Date) -> Double {
        guard let first = values.first, let last = values.last, date >= first.date, date <= last.date else { return 0 }
        var low = 0, high = values.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if values[middle].date <= date { low = middle } else { high = middle }
        }
        let a = values[low], b = values[high], span = b.date.timeIntervalSince(a.date)
        return span > 0 ? a.value + (b.value - a.value) * date.timeIntervalSince(a.date) / span : a.value
    }

    /// The most on board at any time between the two dates.
    func most(from start: Date, to end: Date) -> Double {
        max(grams(at: start), grams(at: end), values.lazy.filter { $0.date >= start && $0.date <= end }.map(\.value).max() ?? 0)
    }

    /// When less than half a gram is left.
    func gone(after date: Date) -> Date? {
        values.first { $0.date > date && $0.value < 0.5 }?.date
    }
}

/// A meal's carbs running down to nothing. The grams are the top of the scale, and the point where the curve lands is a
/// handle that sets how long they take. The space above the curve is the caller's, for the amount.
struct CarbsLeftChart: View {
    let grams: Double
    let absorptionTime: TimeInterval
    let eaten: Date
    let now: Date
    /// Drawn dashed beneath the meal.
    var earlier = CarbsTimeline()
    var range: ClosedRange<TimeInterval> = 30 * 60 ... 8 * 3600
    /// The room over the top of the scale.
    var header: CGFloat = 70
    var ground: Color = P.surface
    /// Nil for a chart that only shows a meal.
    var setLength: ((TimeInterval) -> Void)?
    var tapHandle: () -> Void = {}

    private struct Drag: Equatable {
        let from: TimeInterval
        /// The ruler holds still under the finger.
        var window: Double
    }

    @State private var drag: Drag?
    @State private var size: CGSize = .zero
    @State private var growing: Task<Void, Never>?
    @GestureState private var isTouching = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let step: TimeInterval = 30 * 60
    fileprivate static let left: CGFloat = 24
    fileprivate static let right: CGFloat = 26
    fileprivate static let footer: CGFloat = 38

    private var hours: Double { absorptionTime / 3600 }
    /// A link can bring any number. The page won't take more than Loop's limit, and the scale needn't go far past it.
    private var drawnGrams: Double { grams.isFinite ? min(max(grams, 0), 1000) : 0 }
    /// A minute either way is still now.
    private var hoursAgo: Double {
        let ago = now.timeIntervalSince(eaten)
        return abs(ago) < 60 ? 0 : ago / 3600
    }

    /// The hours across the ruler. It holds still up to five, and squeezes for more.
    private var window: Double { drag?.window ?? max(5, hours, (hoursAgo + 0.4) * 1.1) }
    private var pointsPerHour: CGFloat { max(1, size.width - Self.left - Self.right) / window }
    /// The ruler runs on past the window, to the edge.
    private var shownHours: Double { max(window, (size.width - Self.left) / pointsPerHour) }
    private var end: CGPoint { CGPoint(x: Self.left + hours * pointsPerHour, y: size.height - Self.footer) }

    /// Until there's an amount, earlier carbs keep to the lower half, clear of the shape to come.
    private var top: Double { max(drawnGrams, 10, earlier.most(from: eaten, to: eaten.addingTimeInterval(shownHours * 3600)) * (drawnGrams > 0 ? 1 : 2)) }

    private var drawing: CarbsLeftDrawing {
        CarbsLeftDrawing(grams: drawnGrams, top: top, hours: hours, hoursAgo: hoursAgo, window: window,
                         eaten: eaten, absorptionTime: absorptionTime, earlier: earlier, header: header, ground: ground, previous: drag.map { $0.from / 3600 },
                         isDragging: drag != nil, showsHandle: setLength != nil)
    }

    var body: some View {
        Group {
            if grams > 0 || reduceMotion || setLength == nil {
                drawing
            } else {
                // Until there's an amount, the shape to come drifts along its dots.
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    var drawing = drawing
                    let _ = drawing.drift = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.5) / 1.5
                    drawing
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: drag == nil ? 0.36 : 0.12), value: drawing.animatableKey)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
        .overlay { if setLength != nil { controls } }
        .coordinateSpace(.named("carbsLeft"))
        // Time runs left to right on every chart.
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(setLength == nil
                            ? NSLocalizedString("Carbs left", comment: "VoiceOver label of the chart of a meal's carbs running down to nothing")
                            : NSLocalizedString("How long it takes to absorb", comment: "Title of the panel on Add carbs that sets the absorption time"))
        .accessibilityValue(String(format: NSLocalizedString("%1$@, all gone by %2$@", comment: "VoiceOver value of the carb chart (1: how long the carbs take to absorb, e.g. 3 hours; 2: the time)"),
                                   MealWords.duration(absorptionTime), MealWords.clock(eaten.addingTimeInterval(absorptionTime))))
        .modifier(AdjustableLength(adjust: setLength == nil ? nil : { set(absorptionTime + ($0 ? Self.step : -Self.step)) }))
        .accessibilityIdentifier("chart_CarbsLeft")
        .onChange(of: isTouching) { _, touching in if !touching { endDrag() } }
        .onDisappear(perform: endDrag)
    }

    // MARK: Setting the length

    private func set(_ time: TimeInterval) {
        let snapped = (time / Self.step).rounded() * Self.step
        let time = min(max(snapped, range.lowerBound), range.upperBound)
        if time != absorptionTime { setLength?(time) }
    }

    private func length(at x: CGFloat) -> TimeInterval { (x - Self.left) / pointsPerHour * 3600 }

    private var controls: some View {
        ZStack {
            // The ruler: tap a time on it.
            Color.clear
                .contentShape(Rectangle())
                .frame(height: 44)
                .position(x: size.width / 2, y: size.height - Self.footer + 16)
                .onTapGesture(coordinateSpace: .named("carbsLeft")) { point in
                    if point.x > Self.left + 8 { set(length(at: point.x)) }
                }
            Color.clear
                .contentShape(Circle())
                .frame(width: 60, height: 60)
                .position(end)
                .onTapGesture(perform: tapHandle)
                .highPriorityGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("carbsLeft"))
                    .updating($isTouching) { _, touching, _ in touching = true }
                    .onChanged { move(to: $0.location.x) })
        }
    }

    private func move(to x: CGFloat) {
        if drag == nil { drag = Drag(from: absorptionTime, window: window) }
        guard x > size.width - Self.right + 5 else {
            growing?.cancel()
            growing = nil
            set(min(length(at: x), (drag?.window ?? window) * 3600))
            return
        }
        // Held at the edge, it keeps getting longer.
        if growing == nil { growing = Task { await grow() } }
    }

    @State private var heldLength: TimeInterval = 0

    private func grow() async {
        // In whole steps throughout, so what's set is what the ruler says.
        heldLength = min(max((max(absorptionTime, window * 3600) / Self.step).rounded() * Self.step, range.lowerBound), range.upperBound)
        drag?.window = max(drag?.window ?? 0, heldLength / 3600)
        set(heldLength)
        while !Task.isCancelled, heldLength < range.upperBound {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, drag != nil else { return }
            heldLength = min(heldLength + Self.step, range.upperBound)
            drag?.window = max(drag?.window ?? 0, heldLength / 3600)
            setLength?(heldLength)
        }
    }

    private func endDrag() {
        growing?.cancel()
        growing = nil
        drag = nil
    }
}

private struct AdjustableLength: ViewModifier {
    let adjust: ((_ longer: Bool) -> Void)?

    func body(content: Content) -> some View {
        if let adjust {
            content.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(true)
                case .decrement: adjust(false)
                @unknown default: break
                }
            }
        } else {
            content
        }
    }
}

// MARK: - The drawing

private struct CarbsLeftDrawing: View, Animatable {
    var grams: Double
    /// The top of the scale, in grams.
    var top: Double
    var hours: Double
    var hoursAgo: Double
    var window: Double

    let eaten: Date
    /// What's set. The words say this, even while the curve is still on its way there.
    let absorptionTime: TimeInterval
    let earlier: CarbsTimeline
    let header: CGFloat
    let ground: Color
    /// The length before this drag, in hours.
    let previous: Double?
    let isDragging: Bool
    let showsHandle: Bool
    var drift: Double = 0

    typealias Pair = AnimatablePair
    nonisolated var animatableData: Pair<Pair<Double, Double>, Pair<Double, Pair<Double, Double>>> {
        get { Pair(Pair(grams, top), Pair(hours, Pair(hoursAgo, window))) }
        set {
            grams = newValue.first.first
            top = newValue.first.second
            hours = newValue.second.first
            hoursAgo = newValue.second.second.first
            window = newValue.second.second.second
        }
    }

    var animatableKey: [Double] { [grams, top, hours, hoursAgo, window] }

    private static let line = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(P.carbs).resolvedColor(with: traits) : UIColor(red: 0.176, green: 0.56, blue: 0.055, alpha: 1)
    })

    var body: some View {
        Canvas { context, size in draw(in: &context, size: size) }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let x0 = CarbsLeftChart.left, y0 = header, base = size.height - CarbsLeftChart.footer
        let height = max(1, base - y0), line = Self.line
        let pointsPerHour = max(1, size.width - x0 - CarbsLeftChart.right) / max(window, 0.1)
        func x(_ hour: Double) -> CGFloat { x0 + hour * pointsPerHour }
        func y(_ grams: Double) -> CGFloat { base - grams / max(top, 0.1) * height }
        func share(_ hour: Double, of hours: Double) -> Double { 1 - MealModel.absorbed(hour / max(hours, 0.01)) }
        func earlierGrams(_ hour: Double) -> Double { earlier.grams(at: eaten.addingTimeInterval(hour * 3600)) }
        func curve(from a: Double, to b: Double, _ value: (Double) -> Double) -> Path {
            Path { path in
                let count = max(2, Int((CGFloat(b - a) * pointsPerHour / 1.5).rounded(.up)))
                for index in 0...count {
                    let hour = a + (b - a) * Double(index) / Double(count)
                    let point = CGPoint(x: x(hour), y: y(value(hour)))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
        }
        func closed(_ path: Path, from a: Double, to b: Double) -> Path {
            var path = path
            path.addLine(to: CGPoint(x: x(b), y: base))
            path.addLine(to: CGPoint(x: x(a), y: base))
            path.closeSubpath()
            return path
        }
        func rule(_ from: CGPoint, _ to: CGPoint) -> Path { Path { $0.move(to: from); $0.addLine(to: to) } }

        let hasAmount = grams > 0.05, end = x(hours), ago = max(0, hoursAgo)
        let dots = StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [0.1, 4])

        // The grid. The amount itself is the top of this scale.
        let step = Self.gridStep(top)
        let grid = Array(stride(from: step, through: top * 0.86, by: step))
        for value in grid {
            context.stroke(rule(CGPoint(x: 0, y: y(value)), CGPoint(x: size.width, y: y(value))), with: .color(P.ink.opacity(0.075)), lineWidth: 1)
        }

        // The meal, running down. What's already absorbed is paler.
        if hasAmount {
            let area = closed(curve(from: 0, to: hours) { grams * share($0, of: hours) }, from: 0, to: hours)
            context.fill(area, with: .linearGradient(Gradient(stops: [.init(color: P.carbs.opacity(0.44), location: 0), .init(color: P.carbs.opacity(0.13), location: 0.55), .init(color: P.carbs.opacity(0.015), location: 1)]),
                                                    startPoint: CGPoint(x: 0, y: y0), endPoint: CGPoint(x: 0, y: base)))
            if ago > 0 {
                var past = context
                past.clip(to: Path(CGRect(x: 0, y: 0, width: min(x(ago), end), height: base)))
                past.fill(area, with: .color(ground.opacity(0.55)))
            }
        }

        // Carbs already on board, from before.
        let widest = (size.width - x0) / pointsPerHour
        let onBoard = stride(from: 0, through: widest, by: 1 / 12).filter { earlierGrams($0) > 0.05 }
        if let first = onBoard.first, let last = onBoard.last {
            if last > first {
                let path = curve(from: first, to: last, earlierGrams)
                // The scale can still be growing to take it.
                var plot = context
                plot.clip(to: Path(CGRect(x: 0, y: y0 - 2, width: size.width, height: height + 3)))
                plot.fill(closed(path, from: first, to: last), with: .color(P.carbs.opacity(hasAmount ? 0.17 : 0.24)))
                plot.stroke(path, with: .color(line.opacity(hasAmount ? 0.8 : 1)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 3.2]))
            }
        }

        // The ruler counts from eating, in half hours.
        if isDragging { context.fill(Path(ellipseIn: CGRect(x: end - 26, y: base - 26, width: 52, height: 52)), with: .color(line.opacity(0.2))) }
        context.stroke(rule(CGPoint(x: 0, y: base), CGPoint(x: size.width, y: base)), with: .color(P.ink.opacity(0.28)), lineWidth: 1)
        for half in 0...Int(widest * 2) {
            let at = x(Double(half) / 2)
            context.stroke(rule(CGPoint(x: at, y: base), CGPoint(x: at, y: base + (half.isMultiple(of: 2) ? 6.5 : 3.5))), with: .color(P.ink.opacity(0.3)), lineWidth: 1)
        }
        var labels: [(x: CGFloat, text: String, strong: Bool)] = [(end, LoopFormat.duration(absorptionTime), true)]
        let nowLabel = NSLocalizedString("now", comment: "Chart x-axis label marking the current time")
        if ago > 0 { labels.append((x(ago), nowLabel, false)) }
        labels.append((x0, hoursAgo == 0 ? nowLabel : MealWords.clock(eaten), false))
        for hour in stride(from: 1, through: Int(widest), by: 1) { labels.append((x(Double(hour)), LoopFormat.duration(Double(hour) * 3600), false)) }
        var placed: [ClosedRange<CGFloat>] = []
        for label in labels {
            let text = context.resolve(Text(label.text).font(.caption2.weight(label.strong ? .bold : .medium).monospacedDigit()).foregroundStyle(label.strong ? P.ink : P.inkMuted))
            let width = text.measure(in: size).width
            let middle = min(max(label.x, width / 2 + 4), size.width - 10 - width / 2)
            let span = (middle - width / 2 - 9)...(middle + width / 2 + 9)
            if placed.contains(where: { $0.overlaps(span) }) { continue }
            placed.append((middle - width / 2)...(middle + width / 2))
            context.draw(text, at: CGPoint(x: middle, y: base + 24), anchor: .center)
        }

        // The start.
        let startTop = hasAmount ? y(grams) : y0
        context.stroke(rule(CGPoint(x: x0, y: startTop), CGPoint(x: x0, y: base)), with: .color(P.ink.opacity(hoursAgo == 0 ? 0.42 : 0.34)), style: hoursAgo == 0 ? dots : StrokeStyle(lineWidth: 1))

        // Where the curve was before this drag.
        if let previous, hasAmount {
            context.stroke(curve(from: 0, to: previous) { grams * share($0, of: previous) }, with: .color(line.opacity(0.7)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [1.5, 5]))
            let ring = Path(ellipseIn: CGRect(x: x(previous) - 4.5, y: base - 4.5, width: 9, height: 9))
            context.fill(ring, with: .color(ground))
            context.stroke(ring, with: .color(line.opacity(0.8)), lineWidth: 1.6)
        }

        // The curve.
        let pen = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
        if hasAmount {
            let left = { (hour: Double) in grams * share(hour, of: hours) }
            let split = min(ago, hours)
            if split > 0 { context.stroke(curve(from: 0, to: split, left), with: .color(line.opacity(0.42)), style: pen) }
            if split < hours {
                let path = curve(from: split, to: hours, left)
                context.drawLayer { glow in
                    glow.addFilter(.blur(radius: 5))
                    glow.stroke(path, with: .color(line.opacity(0.34)), style: pen)
                }
                context.stroke(path, with: .color(line), style: pen)
            }
        } else {
            context.stroke(curve(from: 0, to: hours) { top * share($0, of: hours) }, with: .color(P.ink.opacity(0.5)),
                           style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: [0.1, 7], dashPhase: -7.1 * drift))
        }

        // The finishing post: when it's all gone.
        let caption = hasAmount
            ? NSLocalizedString("All gone by", comment: "On the carb chart, over the time by which the whole meal will have been absorbed")
            : String(format: NSLocalizedString("%1$@, until", comment: "On the carb chart before an amount is typed, over the time absorption would end (1: how long it takes, e.g. 3 hours)"), MealWords.duration(absorptionTime))
        let small = context.resolve(Text(caption).font(.caption.weight(.medium)).foregroundStyle(P.inkMuted))
        let big = context.resolve(Text(MealWords.clock(eaten.addingTimeInterval(absorptionTime))).font(.system(.title2, design: .rounded).weight(.semibold).monospacedDigit()).foregroundStyle(P.ink))
        let smallSize = small.measure(in: size), bigSize = big.measure(in: size)
        let postWidth = max(smallSize.width, bigSize.width), postHeight = smallSize.height + bigSize.height - 2
        let onRight = end + 12 + postWidth <= size.width - 40
        let postX = onRight ? end + 12 : end - 12
        let postSpan = onRight ? postX...(postX + postWidth) : (postX - postWidth)...postX
        func curveTop(_ at: CGFloat) -> CGFloat {
            let hour = (at - x0) / pointsPerHour
            guard hour >= 0 else { return base }
            var result = y(earlierGrams(hour))
            if hour <= hours { result = min(result, y((hasAmount ? grams : top) * share(hour, of: hours))) }
            if let previous, hasAmount, hour <= previous { result = min(result, y(grams * share(hour, of: previous))) }
            return result
        }
        var clear = base
        for at in stride(from: postSpan.lowerBound - 10, through: postSpan.upperBound + 10, by: 3) where abs(at - end) >= 3 { clear = min(clear, curveTop(at)) }
        // Above the curve and the handle, but never up into the amount.
        let postBottom = max(min(base - 20, clear - 8), y0 + postHeight)
        let postTop = postBottom - postHeight
        context.stroke(rule(CGPoint(x: end, y: base - 13), CGPoint(x: end, y: isDragging ? y0 - 6 : postTop + 2)), with: .color(P.ink.opacity(0.34)), style: StrokeStyle(lineWidth: 1, dash: isDragging ? [2, 3] : []))

        // Grid labels, unless the post stands in front of them.
        if hasAmount {
            for value in grid {
                let text = context.resolve(Text(LoopFormat.enteredGrams(value)).font(.caption2.weight(.medium)).foregroundStyle(P.inkMuted.opacity(0.8)))
                let measured = text.measure(in: size)
                let box = CGRect(x: size.width - 20 - measured.width, y: y(value) - 3 - measured.height, width: measured.width, height: measured.height)
                let post = CGRect(x: postSpan.lowerBound, y: postTop, width: postWidth, height: base - postTop)
                if box.insetBy(dx: -8, dy: -2).intersects(post) || (end > box.minX - 8 && box.maxY > postTop) || curveTop(box.minX - 6) < box.maxY + 2 { continue }
                context.draw(text, in: box)
            }
        }
        context.draw(small, at: CGPoint(x: postX, y: postTop), anchor: onRight ? .topLeading : .topTrailing)
        context.draw(big, at: CGPoint(x: postX, y: postBottom), anchor: onRight ? .bottomLeading : .bottomTrailing)

        // One note on the slope: half gone or, for a meal already under way, what's left.
        if hasAmount {
            let underWay = ago * pointsPerHour >= 14
            if !underWay || ago < hours {
                let hour = underWay ? ago : MealModel.half * hours
                let left = grams * share(hour, of: hours)
                let point = CGPoint(x: x(hour), y: y(left))
                if underWay { context.stroke(rule(point, CGPoint(x: point.x, y: base)), with: .color(P.ink.opacity(0.42)), style: dots) }
                let value = underWay ? LoopFormat.grams(left) : MealWords.clock(eaten.addingTimeInterval(MealModel.half * absorptionTime))
                let words = underWay
                    ? String(format: NSLocalizedString("%1$@ expected left", comment: "On the carb chart of a meal already eaten: carbs that should still be unabsorbed by now (1: amount, e.g. 32 g)"), value)
                    : String(format: NSLocalizedString("Half gone by %1$@", comment: "On the carb chart: when half the meal will have been absorbed (1: time)"), value)
                var note = AttributedString(words)
                note.foregroundColor = P.inkMuted
                if let figure = note.range(of: value) {
                    note[figure].foregroundColor = P.ink
                    note[figure].font = .footnote.weight(.semibold).monospacedDigit()
                }
                let text = context.resolve(Text(note).font(.footnote.weight(.medium)))
                let measured = text.measure(in: size)
                var box = CGRect(x: point.x + 11, y: max(point.y - 7 - measured.height, y0 - 2), width: measured.width, height: measured.height)
                let post = CGRect(x: postSpan.lowerBound, y: postTop, width: postWidth, height: postHeight)
                if box.insetBy(dx: -8, dy: -4).intersects(post) { box.origin.y = postTop - 6 - measured.height }
                // With no room above the post, the post says enough.
                if box.minY >= y0 - 4, box.maxX <= size.width - 4 {
                    let spot = Path(ellipseIn: CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9))
                    context.fill(spot, with: .color(ground))
                    context.stroke(spot, with: .color(line), lineWidth: 2.2)
                    context.draw(text, in: box)
                }
            }
            let start = Path(ellipseIn: CGRect(x: x0 - 5, y: y(grams) - 5, width: 10, height: 10))
            context.fill(start, with: .color(line))
            context.stroke(start, with: .color(ground), lineWidth: 2.5)
        }

        // The handle.
        guard showsHandle else {
            let finish = Path(ellipseIn: CGRect(x: end - 4, y: base - 4, width: 8, height: 8))
            context.fill(finish, with: .color(line))
            return
        }
        let radius: CGFloat = isDragging ? 16 : 13.5
        var thumb = context
        thumb.addFilter(.shadow(color: .black.opacity(0.4), radius: 2.5, y: 1.5))
        thumb.fill(Path(ellipseIn: CGRect(x: end - radius, y: base - radius, width: radius * 2, height: radius * 2)), with: .color(.white))
        for offset in [-2.8, 2.8] {
            context.stroke(rule(CGPoint(x: end + offset, y: base - 4.5), CGPoint(x: end + offset, y: base + 4.5)), with: .color(Color(white: 0.56)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
    }

    /// The largest round step that leaves two lines under the amount.
    static func gridStep(_ top: Double) -> Double {
        [300, 250, 200, 150, 100, 75, 50, 40, 30, 25, 20, 15, 10, 5, 4, 3, 2, 1].first { (top * 0.86 / $0).rounded(.down) >= 2 } ?? 1
    }
}

/// The same slope in miniature, for lists: as tall as the food is large, and as long as it takes.
struct CarbsLeftCurve: Shape {
    /// Shares of the full height and width, from 0 to 1.
    let height: Double
    let length: Double

    func path(in rect: CGRect) -> Path {
        Path { path in
            for index in 0...24 {
                let t = Double(index) / 24
                let point = CGPoint(x: rect.minX + rect.width * length * t, y: rect.maxY - rect.height * height * (1 - MealModel.absorbed(t)))
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }

    /// Closed down to the base line, to fill.
    var area: some Shape { CarbsLeftArea(curve: self) }
}

private struct CarbsLeftArea: Shape {
    let curve: CarbsLeftCurve

    func path(in rect: CGRect) -> Path {
        var path = curve.path(in: rect)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
