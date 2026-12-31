import SwiftUI
import AppKit
import ServiceManagement
import Observation

/// Use this instead of `@State`: the macOS 27 SDK makes `@State` a macro whose plugin only comes with
/// Xcode, so a Mac with just the Command Line Tools could not build the app.
typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Design tokens

extension Color {
    init(hex: String) {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        var rgb: UInt64 = 0
        Scanner(string: s).scanHexInt64(&rgb)
        self.init(
            red: Double((rgb & 0xFF0000) >> 16) / 255,
            green: Double((rgb & 0x00FF00) >> 8) / 255,
            blue: Double(rgb & 0x0000FF) / 255
        )
    }

    static let statusGreen = Color(hex: "4FD97F")
    static let statusAmber = Color(hex: "F5B942")
    static let statusRed = Color(hex: "F07167")

    // Scheme-aware neutrals — dark keeps the original whites, light flips to black at spec'd
    // (or, where unspecified, equivalent) opacities. Accent hues (statusGreen/Amber/Red, hue(for:))
    // stay constant across schemes on purpose.
    static func textPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.92) : .black.opacity(0.85)
    }
    // Bumped 0.55->0.70 dark / 0.50->0.62 light — too weak against the glass (GPT-5.5 review).
    static func textMuted(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.70) : .black.opacity(0.62)
    }
    // Shared neutral for bar tracks, divider hairlines, and badge-pill fills.
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.08) : .black.opacity(0.08)
    }
    // Inset-well fill (mini-cards) — kept faint so it reads as a tonal layer on glass, not an
    // opaque card.
    static func well(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.03) : .black.opacity(0.03)
    }
    // Segmented-control fill (tabs, range pills) — stronger than `well` so the selected segment
    // actually reads as selected rather than a barely-there tint.
    static func segmentFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.12) : .black.opacity(0.10)
    }
    // Badge-chip fill (plan/status metadata pills) — reads as a chip, not disabled UI, paired
    // with a `hairline` stroke.
    static func badgeFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.04) : .black.opacity(0.04)
    }
}

private struct HSBComponents { let h: Double; let s: Double; let b: Double }

private func hsbComponents(of color: Color) -> HSBComponents {
    let ns = NSColor(color).usingColorSpace(.deviceRGB) ?? NSColor(color)
    var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
    ns.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
    return HSBComponents(h: Double(h), s: Double(s), b: Double(br))
}

private let mintHSB = hsbComponents(of: Color(hex: "4FD97F"))
private let amberHSB = hsbComponents(of: Color(hex: "F5B942"))
private let coralHSB = hsbComponents(of: Color(hex: "F07167"))

/// Continuous severity color — smooth HSB interpolation mint->amber across 0-85%, amber->coral
/// across 85-100%. Replaces the old 3-step colorFor(_:) everywhere (bars, % labels, gauge arc).
func hue(for pct: Int) -> Color {
    let clamped = Double(min(max(pct, 0), 100))
    let a: HSBComponents, b: HSBComponents, t: Double
    if clamped <= 85 {
        a = mintHSB; b = amberHSB; t = clamped / 85
    } else {
        a = amberHSB; b = coralHSB; t = (clamped - 85) / 15
    }
    return Color(
        hue: a.h + (b.h - a.h) * t,
        saturation: a.s + (b.s - a.s) * t,
        brightness: a.b + (b.b - a.b) * t
    )
}

/// Bouncy fill-in used by every animated bar/ring (bars, hero ring) — shared so they stay in sync.
let fillSpring = Animation.spring(duration: 0.35, bounce: 0.35)

/// Dark liquid glass tint over the NSVisualEffectView (macOS <26 vibrancy path) — tune here if
/// the panel reads too milky (raise) or too opaque (lower). Kept in the 0.20-0.30 "smoked glass,
/// not frosted" range.
let glassTint: Double = 0.25
/// Tint for real Liquid Glass on macOS 26+ (applied via Glass.tint(_:)) — lighter than the
/// vibrancy tint above since the glass material itself already dims what's behind it.
let glassTintOS26: Double = 0.15

private let hhmmFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()
private let dayHHmmFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "EEE HH:mm"
    return f
}()

/// <24h away → "resets HH:mm · in Xh" (ceil hours, or "in Xm" under 1h); else "resets EEE HH:mm · in Xd".
func resetLine(for date: Date?) -> String {
    guard let date else { return "" }
    let remaining = date.timeIntervalSinceNow
    guard remaining > 0 else { return "resets \(hhmmFormatter.string(from: date))" }
    if remaining < 24 * 3600 {
        if remaining < 3600 {
            let m = max(1, Int((remaining / 60).rounded(.up)))
            return "resets \(hhmmFormatter.string(from: date)) · in \(m)m"
        }
        let h = Int((remaining / 3600).rounded(.up))
        return "resets \(hhmmFormatter.string(from: date)) · in \(h)h"
    }
    let d = Int((remaining / 86400).rounded(.up))
    return "resets \(dayHHmmFormatter.string(from: date)) · in \(d)d"
}

/// "resets HH:mm · in Xh Ym" — exact hours+minutes (no ceiling), no "% left" prefix.
func preciseResetLine(_ resetsAt: Date?) -> String {
    guard let resetsAt else { return "" }
    let remaining = resetsAt.timeIntervalSinceNow
    guard remaining > 0 else { return "resets \(hhmmFormatter.string(from: resetsAt))" }
    if remaining >= 24 * 3600 { return resetLine(for: resetsAt) }   // a weekly hero needs the day
    let h = Int(remaining / 3600)
    let m = Int(remaining.truncatingRemainder(dividingBy: 3600) / 60)
    return "resets \(hhmmFormatter.string(from: resetsAt)) · in \(h)h \(m)m"
}

/// Session-row-specific reset line: "NN% left · resets HH:mm · in Xh Ym".
func sessionResetLine(pct: Int, resetsAt: Date?) -> String {
    let left = max(0, 100 - pct)
    guard resetsAt != nil else { return "\(left)% left" }
    return "\(left)% left · \(preciseResetLine(resetsAt))"
}

/// Short window name — drops the "Claude · " prefix and "· all models" tail that used to collide
/// with hero text; also used for mini-card labels to keep those cards compact.
func shortWindowName(_ w: UsageWindow) -> String {
    if w.id == "session" || w.id == "five_hour" { return "session" }
    if w.label.hasPrefix("Weekly · ") {
        let rest = w.label.replacingOccurrences(of: "Weekly · ", with: "").lowercased()
        return rest == "all models" ? "weekly" : rest
    }
    return w.label.lowercased()
}

/// Theoretical even-burn position within a `windowDays`-day window ending at resetsAt, 0-100,
/// clamped. elapsed = window - (resetsAt - now); exactly mid-window -> 50. nil if resetsAt is nil.
func expectedPct(resetsAt: Date?, windowDays: Double = 7, now: Date = Date()) -> Double? {
    guard let resetsAt else { return nil }
    let totalWindow = windowDays * 86400
    let remaining = resetsAt.timeIntervalSince(now)
    let elapsed = totalWindow - remaining
    return min(max(elapsed / totalWindow * 100, 0), 100)
}

// ponytail: only two window lengths exist anywhere in this app (5h session, 7d weekly) — a
// >=1-day heuristic is exact for both without needing to thread windowDays through every caller.
func paceTooltip(windowDays: Double = 7) -> String {
    let label = windowDays < 1 ? "5-hour" : "7-day"
    return "Grey line = theoretical even pace: where usage would sit if spent uniformly over the \(label) window. Under pace = burning slower than even; ahead = faster."
}

/// Only show the pace-cap projection when it lands before the window's own reset — a projected
/// cap AFTER the reset is impossible (the window resets first).
func shouldShowETA(_ eta: Date?, resetsAt: Date?) -> Bool {
    guard let eta, let resetsAt else { return false }
    return eta < resetsAt
}

/// Whole dollars for a tool's rows that add up to its shown figure (largest remainder).
func roundedShares(_ values: [Double], total: Double) -> [Double] {
    var shares = values.map { $0.rounded(.down) }
    let spare = Int(total.rounded() - shares.reduce(0, +))
    let byRemainder = values.indices.sorted { values[$0] - shares[$0] > values[$1] - shares[$1] }
    for i in byRemainder.prefix(max(0, spare)) { shares[i] += 1 }
    return shares
}

/// Spend chart bar width and gap: `count` bars never exceed `width`, however long the history.
func barLayout(width: CGFloat, count: Int) -> (bar: CGFloat, gap: CGFloat) {
    let slot = width / CGFloat(max(count, 1))
    let gap = min(3, slot / 4)
    return (min(22, slot - gap), gap)
}

let etaTooltip = "Projected time your session limit reaches 100% at the current burn rate (based on the last 45 minutes). Shown only when that would happen before the session resets."



// MARK: - Components

private struct ResetLabel: View {
    let date: Date?
    var size: CGFloat = 12
    var lineLimit: Int = 1
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if date != nil {
            HStack(spacing: 4) {
                Image(systemName: "clock")
                Text(resetLine(for: date))
                    .monospacedDigit()
                    .lineLimit(lineLimit)
            }
            .font(.system(size: size))
            .foregroundStyle(Color.textMuted(colorScheme))
        }
    }
}

/// 45° diagonal hatching, ~1pt lines 3.5pt apart — draws over whatever frame it's given. Static
/// (no animation), so it respects reduced-motion trivially by construction.
private struct HatchOverlay: View {
    let colorScheme: ColorScheme

    var body: some View {
        Canvas { context, size in
            let lineColor = colorScheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.25)
            var x = -size.height
            while x < size.width {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(path, with: .color(lineColor), lineWidth: 1)
                x += 3.5
            }
        }
    }
}

/// False while the panel is hidden: a repeating animation would keep drawing it all day.
private struct PanelOpenKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var panelOpen: Bool {
        get { self[PanelOpenKey.self] }
        set { self[PanelOpenKey.self] = newValue }
    }
}

/// Slow specular sweep, masked to the fill by BarView's frame + clipShape.
private struct Sweep: View {
    let fillWidth: CGFloat
    @ViewState private var on = false

    var body: some View {
        LinearGradient(
            colors: [.clear, .white.opacity(0.12), .clear],
            startPoint: .leading, endPoint: .trailing
        )
        .frame(width: max(fillWidth * 0.5, 6))
        .offset(x: on ? fillWidth : -fillWidth * 0.5)
        .animation(.linear(duration: 2.5).repeatForever(autoreverses: false), value: on)
        .onAppear { on = true }
    }
}

private struct BarView: View {
    let pct: Int
    let color: Color
    var height: CGFloat = 10
    var paceMarkerPct: Double?   // weekly tiles only — theoretical even-burn position, 0-100
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelOpen) private var panelOpen
    @ViewState private var animatedPct: Int = 0

    var body: some View {
        GeometryReader { geo in
            let fillWidth = geo.size.width * CGFloat(min(max(animatedPct, 0), 100)) / 100
            ZStack(alignment: .leading) {
                Capsule().fill(Color.hairline(colorScheme))
                Capsule()
                    .fill(color)
                    .overlay(alignment: .leading) {
                        if panelOpen && !reduceMotion { Sweep(fillWidth: fillWidth) }
                    }
                    .frame(width: fillWidth)
                    .clipShape(Capsule())
                if let paceMarkerPct {
                    // Hatch spans the GAP between the actual fill and the pace line — the unused
                    // pace allowance — only when under pace (pace > actual). The filled portion
                    // itself stays solid hue with no hatching; ahead of pace, no hatching at all.
                    // Static (final pct, not animatedPct) — no motion to respect.
                    if paceMarkerPct > Double(pct) {
                        let startFraction = CGFloat(pct) / 100
                        let endFraction = CGFloat(min(paceMarkerPct, 100)) / 100
                        HatchOverlay(colorScheme: colorScheme)
                            .frame(width: geo.size.width, height: height)
                            .mask(alignment: .leading) {
                                Rectangle()
                                    .frame(width: geo.size.width * (endFraction - startFraction), height: height)
                                    .offset(x: geo.size.width * startFraction)
                            }
                            .clipShape(Capsule())
                    }
                    // Static even-burn reference line — not tied to the fill's own animation.
                    Rectangle()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.35) : Color.black.opacity(0.30))
                        .frame(width: 1.5, height: height + 2)
                        .offset(x: geo.size.width * CGFloat(min(max(paceMarkerPct, 0), 100)) / 100 - 0.75)
                }
            }
        }
        .frame(height: height)
        .onAppear {
            withAnimation(fillSpring) { animatedPct = pct }
        }
        .onChange(of: pct) { _, newValue in
            withAnimation(fillSpring) { animatedPct = newValue }
        }
    }
}

/// Borderless "inset well" mini-card — the ONE tile style for both Claude weekly windows and
/// Codex windows (2-col grid; a lone window naturally occupies one half-width cell). Same pace
/// marker/hatch/label treatment either way, since both route through this one component now.
private struct MiniCard: View {
    let label: String
    let pct: Int?                  // nil = the window has reset and no new figure has arrived
    let resetsAt: Date?
    var expected: Double?          // nil disables the pace marker/label entirely
    var paceWindowDays: Double = 7 // for the tooltip's wording only
    @Environment(\.colorScheme) private var colorScheme
    private var color: Color { pct.map { hue(for: $0) } ?? Color.textMuted(colorScheme) }

    // ahead = amber, under = muted green (still burning, just slower than even), on-pace = plain
    // muted. Same semantics for Claude and Codex since there's only one paceLabel now.
    private var paceLabel: (text: String, color: Color)? {
        guard let expected, let pct else { return nil }
        let diff = Double(pct) - expected
        if diff > 3 { return ("\(Int(diff.rounded()))% ahead of pace", .statusAmber) }
        if diff < -3 { return ("\(Int(abs(diff).rounded()))% under pace", Color.statusGreen.opacity(0.7)) }
        return ("on pace", Color.textMuted(colorScheme))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.textPrimary(colorScheme))
                Spacer()
                Text(pct.map { "\($0)%" } ?? "—")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .contentTransition(.numericText(value: Double(pct ?? 0)))
                    .animation(.default, value: pct)
            }
            BarView(pct: pct ?? 0, color: color, height: 6, paceMarkerPct: pct == nil ? nil : expected)
            // lineLimit 2 — verified real-data worst case ("resets Wed 23:59 · in 7d") overflows a
            // single line at this card's width by ~6pt but wraps cleanly into 2 with margin to
            // spare, so this fixes the actual truncation risk without needing minimumScaleFactor.
            if pct == nil {
                Text("reset, waiting for update")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.textMuted(colorScheme))
            } else {
                ResetLabel(date: resetsAt, size: 11, lineLimit: 2)
            }
            if let paceLabel {
                HStack(spacing: 3) {
                    Text(paceLabel.text)
                        .font(.system(size: 10))
                        .foregroundStyle(paceLabel.color)
                    Image(systemName: "info.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.textMuted(colorScheme))
                        .help(paceTooltip(windowDays: paceWindowDays))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(10)
        // Fixed height (not content-driven) so two cards with differently-long labels/reset text
        // in the same grid row still render the same size — width already matches via the grid's
        // equal-flexible columns. 80->96 fit the pace label line; 96->106 (real font-metrics
        // check: row+bar+2-line-reset+pace = 98pt) covers the reset label's new 2-line wrap.
        .frame(height: 106, alignment: .top)
        .background(Color.well(colorScheme))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Shared "Claude"/"Codex" section header: bold title, optional plan badge, refresh, live/stale note.
private struct SectionHeader: View {
    let title: String
    let badge: String?
    let statusText: String
    let statusColor: Color
    let isFetching: Bool
    let onRefresh: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Color.textPrimary(colorScheme))
            if let badge {
                Text(badge)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.textMuted(colorScheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.badgeFill(colorScheme))
                            .overlay(Capsule().stroke(Color.hairline(colorScheme), lineWidth: 1))
                    )
            }
            Spacer()
            // Refresh + status merged into one tappable element — a spinner replaces the bullet
            // while fetching, the live/stale/retrying text stays either way. Verified real-data
            // width (worst case "retrying (as of HH:mm)") fits the header row with margin.
            Button(action: onRefresh) {
                HStack(spacing: 4) {
                    if isFetching {
                        Image(systemName: "arrow.clockwise")
                            .rotationEffect(.degrees(isFetching ? 360 : 0))
                            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: isFetching)
                    } else {
                        Text("•")
                    }
                    Text(statusText)
                        .lineLimit(1)
                }
                .font(.system(size: 12))
                .foregroundStyle(statusColor)
            }
            .buttonStyle(.plain)
        }
    }
}

private struct TabPill: View {
    let title: String
    let isActive: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? Color.textPrimary(colorScheme) : Color.textMuted(colorScheme))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(isActive ? Color.segmentFill(colorScheme) : Color.clear)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Menu bar replacement for the "✳ NN%" text — a small radial gauge (worst Claude utilization).
/// MenuBarExtra's label closure can't reliably render a live SwiftUI Canvas/Shape view (renders
/// blank — known limitation), so UsageModel rasterizes this to an NSImage via ImageRenderer
/// instead of instantiating it directly in the label; kept internal (not private) for that.
struct MenuBarGaugeView: View {
    let worst: Int?               // nil = "—" (window reset, waiting for an update)
    var onLight = false           // light menu bar: dark ink
    var stale = false             // old data: dimmed
    private var ink: Color { onLight ? .black : .white }

    /// Render canvas — mirrors the ImageRenderer output size in UsageModel.updateGaugeImage() so
    /// the two stay in lockstep. 16pt is the tallest height macOS reliably renders unclipped in
    /// the menu bar.
    static let canvasSize: CGFloat = 16
    // 14% margin on every side (ring diameter = 72% of canvasSize) so the stroke's outer edge
    // never reaches the frame edge — that's what the menu bar was clipping top/bottom.
    private static let ringPadding: CGFloat = canvasSize * 0.14

    private var displayText: String {
        guard let worst else { return "—" }
        return worst >= 100 ? "99+" : "\(worst)"
    }

    // Per-digit-count ink-centroid correction, measured with the `--gauge-measure` pixel-centroid
    // harness (main.swift) against the ACTUAL production raster (ImageRenderer scale=4, same as
    // updateGaugeImage() below) — not an idealized continuous layout, which measures near-centered
    // but doesn't reflect what actually lands once text gets pixel-snapped onto this 64x64px
    // canvas. The snap lands differently per digit count, so 1-digit/2-digit/"99+" each need their
    // own x and y.
    private var digitOffset: (x: CGFloat, y: CGFloat) {
        if worst == nil { return (0, 0) }
        switch displayText.count {
        case 1: return (0.137, 0.383)
        case 2: return (-0.103, 0.385)
        default: return (0.768, -0.104) // "99+"
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(ink.opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: CGFloat(min(max(worst ?? 0, 0), 100)) / 100)
                .stroke(hue(for: worst ?? 0), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            // Scaled down from the old 7/8pt to match the smaller (72%) ring so digits still clear
            // the stroke; "99+" shrinks further to keep clearing at 3 chars.
            Text(displayText)
                .font(.system(size: displayText.count > 2 ? 4.5 : 5.5, weight: .bold))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .foregroundStyle(ink)
                .offset(x: digitOffset.x, y: digitOffset.y)
        }
        .opacity(stale ? 0.4 : 1)
        .padding(Self.ringPadding)
        .frame(width: Self.canvasSize, height: Self.canvasSize)
    }
}

/// Hero-column ring: 64pt, 7pt stroke, hue-colored fill arc, centered % numeral. Fill sweeps in
/// with the same spring as the bars.
private struct HeroRingGauge: View {
    let pct: Int? // nil = no data: empty ring and "—"
    var pacePct: Double? = nil // 0-100, nil = no pace marker (unknown window length)
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var animatedPct: Int = 0
    private var color: Color { pct.map { hue(for: $0) } ?? Color.textMuted(colorScheme) }

    // "%" reads as a superscripted unit — smaller, baseline-raised — while the numeral keeps the
    // full serif size. Composed via Text string interpolation (the `+` concatenation operator is
    // deprecated as of macOS 26).
    private var numeral: Text {
        Text("\(pct ?? 0)").font(.system(size: 23, weight: .semibold, design: .serif))
    }
    private var percentSign: Text {
        Text("%")
            .font(.system(size: 23 * 0.55, weight: .semibold, design: .serif))
            .baselineOffset(8)
    }

    // Pace-zone colors mirror HatchOverlay / BarView's pace tick — same scheme-aware opacities.
    private var paceArcColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.25)
    }
    private var paceTickColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.35) : Color.black.opacity(0.30)
    }

    @ViewBuilder
    private var ring: some View {
        ZStack {
            Circle().stroke(Color.hairline(colorScheme), lineWidth: 7)
            // Dashed pace arc — only when under pace; static (final pct, not animatedPct), same
            // as BarView's pace hatch/tick (see comment at line ~259).
            if let pacePct, let pct, pacePct > Double(pct) + 1 {
                Circle()
                    .trim(from: CGFloat(pct) / 100, to: CGFloat(min(pacePct, 100)) / 100)
                    .stroke(paceArcColor, style: StrokeStyle(lineWidth: 5, dash: [1.2, 1.8]))
                    .rotationEffect(.degrees(-90))
            }
            Circle()
                .trim(from: 0, to: CGFloat(min(max(animatedPct, 0), 100)) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
            // Radial tick at the pace point — offset-then-rotate orbits it around the ZStack
            // center; ring path radius is 32.
            if let pacePct, pacePct > 1, pacePct < 99 {
                Rectangle()
                    .fill(paceTickColor)
                    .frame(width: 1.5, height: 11)
                    .offset(y: -32)
                    .rotationEffect(.degrees(pacePct / 100 * 360))
            }
            (pct == nil ? Text("—").font(.system(size: 23, weight: .semibold, design: .serif)) : Text("\(numeral)\(percentSign)"))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(color)
                .contentTransition(.numericText(value: Double(pct ?? 0)))
                .animation(.default, value: pct)
        }
    }

    var body: some View {
        Group {
            if pacePct != nil {
                ring.help(paceTooltip(windowDays: 5.0 / 24.0))
            } else {
                ring
            }
        }
        .frame(width: 64, height: 64)
        .onAppear {
            withAnimation(fillSpring) { animatedPct = pct ?? 0 }
        }
        .onChange(of: pct) { _, newValue in
            withAnimation(fillSpring) { animatedPct = newValue ?? 0 }
        }
    }
}

private struct RangePill: View {
    let title: String
    let isActive: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isActive ? Color.textPrimary(colorScheme) : Color.textMuted(colorScheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(isActive ? Color.segmentFill(colorScheme) : Color.clear)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private func dollars(_ v: Double) -> String {
    "$" + v.rounded().formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "en_US")))
}

private func tokenLabel(_ t: Int64) -> String {
    if t >= 1_000_000 { return String(format: "%.1fM", Double(t) / 1_000_000) }
    if t >= 1_000 { return String(format: "%.0fK", Double(t) / 1_000) }
    return "\(t)"
}

private func rangeLabel(_ range: InsightsRange, firstDay: String?) -> String {
    switch range {
    case .last7: return "last 7 days"
    case .last30: return "last 30 days"
    case .all:
        guard let day = firstDay.flatMap(CostScanner.dayFormatter.date(from:)) else { return "all logs" }
        return "since " + day.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// "Claude $X · Codex $Y", only when both tools have logs. In the All range, when their logs start
/// on different days, one line each with its own start date.
/// Hero heading: what the big figure is, and for when.
func costHeading(_ range: String) -> String {
    range.hasPrefix("since ") ? "API cost \(range)" : "API cost, \(range)"
}

func breakdownText(_ summary: CostSummary, range: InsightsRange) -> String? {
    guard let claude = summary.claude, let codex = summary.codex else { return nil }
    let parts = ["Claude \(dollars(claude))", "Codex \(dollars(codex))"]
    if range == .all, let a = summary.claudeFirstDay, let b = summary.codexFirstDay, a != b {
        return "\(parts[0]) \(rangeLabel(.all, firstDay: a))\n\(parts[1]) \(rangeLabel(.all, firstDay: b))"
    }
    return parts.joined(separator: " · ")
}

private struct CostBreakdown: View {
    let summary: CostSummary
    let range: InsightsRange
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let text = breakdownText(summary, range: range) {
            Text(text)
                .font(.system(size: 11))
                .monospacedDigit()
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.textMuted(colorScheme))
        }
    }
}

private var noLogsMessage: String {
    let paths = [AppPaths.claudeLogs, AppPaths.codexLogs].map { ($0.path as NSString).abbreviatingWithTildeInPath }
    return "No logs found. Looked in \(paths.joined(separator: " and "))"
}

/// Local-only spend breakdown — Claude from CostScanner's cache, Codex from CodexCostScanner's.
/// The hero's 7D/30D/All pills scope the chart, by-model split, and by-folder list.
private struct InsightsView: View {
    let model: UsageModel
    let range: InsightsRange
    @Environment(\.colorScheme) private var colorScheme

    private var claude: CostScanner.Insights? { model.insightsByRange[range] }
    private var codex: CodexCostScanner.Insights? { model.codexInsightsByRange[range] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let summary = model.costSummary(range), summary.hasData {
                if let claude, claude.hasData {
                    claudeSpendChart(claude.dailyLast30)
                    byModel(claude.byModel, total: claude.rangeTotal)
                    byFolder(claude.topProjects, total: claude.rangeTotal)
                }
                if let codex, codex.hasData {
                    if claude?.hasData == true {
                        Rectangle().fill(Color.hairline(colorScheme)).frame(height: 1)
                    }
                    codexSection(codex)
                }
            } else {
                Text(model.costSummary(range) != nil ? noLogsMessage : model.isCostComputing ? "computing…" : "no cost data yet")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.textMuted(colorScheme))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            }
        }
    }

    private func claudeSpendChart(_ days: [CostScanner.DayCost]) -> some View {
        spendChart("Claude · spend", days.map { ($0.day, $0.costUSD) }, peak: dollars)
    }

    private func spendChart(_ title: String, _ bars: [(day: String, value: Double)], peak: (Double) -> String) -> some View {
        let top = bars.map(\.value).max() ?? 0
        let unit = bars.first?.day.contains("-W") == true ? "week" : "day"
        let todayKey = CostScanner.dayFormatter.string(from: Date())
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.textMuted(colorScheme))
                Spacer()
                Text("peak \(peak(top))/\(unit)")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(Color.textMuted(colorScheme))
            }
            GeometryReader { geo in
                // Bar width is capped so a handful of buckets (7D) don't stretch into wide blobs;
                // center the row instead of letting the HStack force them to fill the width.
                let layout = barLayout(width: geo.size.width, count: bars.count)
                HStack(alignment: .bottom, spacing: layout.gap) {
                    ForEach(bars, id: \.day) { b in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(b.day != todayKey ? Color.statusGreen : colorScheme == .dark ? .white : Color.textPrimary(colorScheme))
                            .frame(width: layout.bar, height: b.value > 0 ? max(3, 40 * CGFloat(b.value / top)) : 1.5)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .frame(height: 40)
        }
    }

    private func byModel(_ models: [CostScanner.ModelCost], total: Double) -> some View {
        let maxCost = max(models.map(\.costUSD).max() ?? 0, 0.01)
        let shares = roundedShares(models.map(\.costUSD), total: total)
        return VStack(alignment: .leading, spacing: 8) {
            Text("By model")
                .font(.system(size: 12))
                .foregroundStyle(Color.textMuted(colorScheme))
            VStack(spacing: 6) {
                ForEach(Array(zip(models, shares)), id: \.0.id) { m, share in
                    HStack(spacing: 8) {
                        Text(m.model)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.textPrimary(colorScheme))
                            .frame(width: 90, alignment: .leading)
                        BarView(pct: Int((m.costUSD / maxCost * 100).rounded()), color: .statusGreen, height: 6)
                        Text(dollars(share))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(Color.textPrimary(colorScheme))
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }
        }
    }

    // "By folder" — attribution is by working directory, not a real project registry.
    private func byFolder(_ projects: [CostScanner.ProjectCost], total: Double) -> some View {
        let shares = roundedShares(projects.map(\.costUSD), total: total)
        return VStack(alignment: .leading, spacing: 8) {
            Text("By folder")
                .font(.system(size: 12))
                .foregroundStyle(Color.textMuted(colorScheme))
            VStack(spacing: 6) {
                ForEach(Array(zip(projects, shares)), id: \.0.id) { p, share in
                    HStack {
                        Text(p.name)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.textPrimary(colorScheme))
                        Spacer()
                        Text(dollars(share))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(Color.textPrimary(colorScheme))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func codexSection(_ codex: CodexCostScanner.Insights) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            codexSpendChart(codex.dailyLast30)
            codexByModel(codex.byModel, total: codex.rangeTotalUSD)
        }
    }

    private func codexSpendChart(_ days: [CodexCostScanner.DayTokens]) -> some View {
        spendChart("Codex · tokens", days.map { ($0.day, Double($0.tokens)) }, peak: { tokenLabel(Int64($0)) })
    }

    private func codexByModel(_ models: [CodexCostScanner.ModelTokens], total: Double) -> some View {
        let shares = roundedShares(models.map(\.usd), total: total)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Codex · by model")
                .font(.system(size: 12))
                .foregroundStyle(Color.textMuted(colorScheme))
            VStack(spacing: 6) {
                ForEach(Array(zip(models, shares)), id: \.0.id) { m, share in
                    HStack(spacing: 8) {
                        Text(m.model)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.textPrimary(colorScheme))
                            .frame(width: 90, alignment: .leading)
                        if m.showsTokens {   // no price: no bar to compare with the dollar rows
                            Spacer()
                            Text("\(tokenLabel(m.tokens)) tokens")
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(Color.textPrimary(colorScheme))
                        } else {
                            BarView(pct: Int((m.barFraction(in: models) * 100).rounded()), color: .statusGreen, height: 6)
                            Text(dollars(share))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(Color.textPrimary(colorScheme))
                                .frame(width: 52, alignment: .trailing)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Popover

struct PopoverContentView: View {
    let model: UsageModel
    @Environment(\.colorScheme) private var colorScheme

    // Not private: AppDelegate's debug auto-open (TOKENBURN_DEBUG_TAB) picks a starting tab.
    enum Tab { case limits, insights }
    @ViewState private var selectedTab: Tab

    /// Called when the content's height changes, so the panel can be resized to match.
    var onResize: () -> Void = {}

    init(model: UsageModel, initialTab: Tab = .limits, onResize: @escaping () -> Void = {}) {
        self.model = model
        self.onResize = onResize
        _selectedTab = State(initialValue: initialTab)
    }

    // One range for the hero total and everything in Insights.
    @ViewState private var heroRange: InsightsRange = .all

    private var remainingWindows: [UsageWindow] {
        model.windows
            .filter { $0.id != "session" && $0.id != "five_hour" }
            .filter { !($0.id == "extra_usage" && $0.utilization == 0 && $0.resetsAt == nil) }
    }

    private static let costFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.groupingSeparator = ","
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header and footer stay put; only the middle scrolls when the screen is too short.
            VStack(alignment: .leading, spacing: 14) {
                headerRow
                heroRow
                tabRow
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in onResize() }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .limits:
                        claudeSection
                        codexBlock
                    case .insights:
                        InsightsView(model: model, range: heroRange)
                    }
                }
                .padding(.horizontal, 16)   // the scroller sits at the panel edge, not over the text
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in onResize() }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.horizontal, -16)
            .id(selectedTab)   // a new tab starts at the top
            footerRow
        }
        .padding(16)
        .frame(width: 360)
        .environment(\.panelOpen, model.panelOpen)
        // Material: on macOS 26+, real Liquid Glass (.glassEffect) is the SOLE material — the
        // panel skips its NSVisualEffectView entirely on that OS (see AppDelegate.makePanel) so
        // the two don't stack into a muddy double-blur. On macOS <26: unchanged — the
        // NSVisualEffectView (.hudWindow, forced darkAqua) beneath the NSHostingView does the
        // actual behind-window blur; this is the ONE tint layer above it. AppKit's
        // cornerRadius+masksToBounds on the effectView already clips that path to the panel's
        // rounded corners; on 26 .glassEffect's own shape does the clipping.
        .background {
            if #available(macOS 26, *) {
                Color.clear.glassEffect(.regular.tint(Color.black.opacity(glassTintOS26)), in: .rect(cornerRadius: 16))
            } else {
                Color.black.opacity(glassTint)
            }
        }
        .onAppear { Task { await model.refreshOnPopoverOpen() } }
    }

    // MARK: Header

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text("🔥 TokenBurn")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
        }
        .foregroundStyle(Color.textPrimary(colorScheme))
    }

    // MARK: Tabs

    private var tabRow: some View {
        HStack(spacing: 6) {
            TabPill(title: "Limits", isActive: selectedTab == .limits) { selectedTab = .limits }
            TabPill(title: "Insights", isActive: selectedTab == .insights) { selectedTab = .insights }
            Spacer()
        }
    }

    // MARK: Hero

    private var heroRow: some View {
        HStack(alignment: .top, spacing: 24) {
            // Both columns stretch to the row's full (tallest-content) height, so they render as
            // equal-height siblings; heroLeft's naturally top-down text stays top-aligned, while
            // heroRight's caption/ring/reset/eta block centers as one optical unit within that
            // same height instead of floating at the top.
            heroLeft
                .frame(maxHeight: .infinity, alignment: .top)
            heroRight
                .frame(maxHeight: .infinity, alignment: .center)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var heroLeft: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(costHeading(rangeLabel(heroRange, firstDay: heroSummary?.firstDay)))
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(Color.textMuted(colorScheme))
            costDisplay
            if let summary = heroSummary {
                CostBreakdown(summary: summary, range: heroRange)
                if !summary.unpriced.isEmpty {
                    Text("+ \(tokenLabel(summary.unpriced.values.reduce(0, +))) tokens on models without a known price")
                        .font(.system(size: 10))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Color.textMuted(colorScheme))
                        .help(summary.unpriced.keys.sorted().joined(separator: ", "))
                }
            }
            HStack(spacing: 6) {
                ForEach(InsightsRange.allCases, id: \.self) { r in
                    RangePill(title: r.label, isActive: heroRange == r) { heroRange = r }
                }
            }
            let today = (model.todayCostUSD ?? 0).rounded() + (model.codexTodayCostUSD ?? 0).rounded()
            if model.costIsToday && today > 0 {
                Text("today \(dollars(today))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(Color.textMuted(colorScheme))
            }
            HStack(spacing: 4) {
                Image(systemName: "checkmark.seal")
                Text("estimate at API prices, not your bill")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 11))
            .foregroundStyle(Color.textMuted(colorScheme))
        }
        // Takes the remainder after heroRight's fixed width — was starved by heroRight's old
        // .layoutPriority(1), crushing this column to "A…"/"$1"/"t…".
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heroSummary: CostSummary? { model.costSummary(heroRange) }

    @ViewBuilder
    private var costDisplay: some View {
        if let summary = heroSummary, !summary.hasData {
            Text(noLogsMessage)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.textMuted(colorScheme))
        } else if let summary = heroSummary, !summary.hasPrice {
            Text("no known price yet")
                .font(.system(size: 14))
                .foregroundStyle(Color.textMuted(colorScheme))
        } else if let cost = heroSummary?.total {
            // "$" and the numeral composed as one Text via string interpolation so they share a
            // real baseline (was a hand-tuned .baselineOffset guess that left a floating gap).
            // Verified worst case "$99,999" (110pt numeral + 10pt sign) fits the 184pt column at
            // full scale — minimumScaleFactor is a floor, not something this actually hits.
            let dollarSign = Text("$")
                .font(.system(size: 20, weight: .semibold, design: .serif))
            let numeral = Text(Self.costFormatter.string(from: NSNumber(value: cost)) ?? "0")
                .font(.system(size: 40, weight: .semibold, design: .serif))
            Text("\(dollarSign)\(numeral)")
                .contentTransition(.numericText(value: cost))
                .animation(.default, value: cost)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(Color.textPrimary(colorScheme))
        } else {
            Text("computing…")
                .font(.system(size: 14))
                .foregroundStyle(Color.textMuted(colorScheme))
        }
    }

    private var heroRight: some View {
        // Session window, else the most-used one under its own name (a Codex one if no Claude limits).
        let (w, asOf) = model.headline
        let isSession = w?.isSession ?? true
        let pct = LimitsDisplay.pct(w, now: model.now)
        return VStack(alignment: .leading, spacing: 6) {
            Text(isSession ? "Session" : w?.label ?? "")
                .font(.system(size: 12))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.textMuted(colorScheme))
            // An old figure says so up here too: Claude by its section header's rule, Codex by age.
            if let w, w.id.hasPrefix("codex:") {
                if LimitsDisplay.isGaugeStale(lastSuccess: asOf, now: model.now) {
                    Text(LimitsDisplay.status(lastSuccess: asOf, failed: true, now: model.now))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.statusAmber)
                }
            } else if w != nil, claudeStatus.text != "live" {
                Text(claudeStatus.text)
                    .font(.system(size: 11))
                    .foregroundStyle(claudeStatus.color)
            }
            HeroRingGauge(pct: pct, pacePct: isSession && pct != nil ? expectedPct(resetsAt: w?.resetsAt, windowDays: 5.0 / 24.0) : nil)
            if w == nil && model.windows.isEmpty && model.codexWindows.isEmpty {
                Text("no limits to show")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.textMuted(colorScheme))
            }
            if let w {
                // "NN% left" merged into the reset line; pace note below. Verified real
                // word-wrap: worst case "100% left · resets 23:59 · in 23h 59m" needs exactly 2
                // lines at this column's width, both under it with margin.
                Text(pct.map { sessionResetLine(pct: $0, resetsAt: w.resetsAt) } ?? "reset, waiting for update")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.textMuted(colorScheme))
                if let pct {
                    paceView(LimitsDisplay.paceNote(pct: pct, resetsAt: w.resetsAt,
                                                    samples: isSession ? model.samples : [], now: model.now))
                }
            }
        }
        // Fixed width, no layoutPriority — this is what was starving heroLeft.
        .frame(width: 120, alignment: .leading)
    }

    @ViewBuilder
    private func paceView(_ note: PaceNote) -> some View {
        switch note {
        case .limitReached:
            Text("limit reached")
                .font(.system(size: 11))
                .foregroundStyle(Color.statusRed)
        case .caps(let eta):
            // Two short lines: one sentence doesn't fit the 120pt column.
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text("limit hit ~\(hhmmFormatter.string(from: eta))")
                        .monospacedDigit()
                        .lineLimit(1)
                    Image(systemName: "info.circle")
                        .font(.system(size: 10))
                        .help(etaTooltip)
                }
                Text("at this rate")
            }
            .font(.system(size: 11))
            .foregroundStyle(Color.textMuted(colorScheme))
        case .withinPace, .none:
            EmptyView()
        }
    }

    // MARK: Claude section

    private var claudeStatus: (text: String, color: Color) {
        let text = LimitsDisplay.status(lastSuccess: model.lastFetchDate, failed: model.errorMessage != nil,
                                        waiting: model.windows.contains { $0.isExpired(model.now) }, now: model.now)
        if text == "live" { return (text, .statusGreen) }
        return (text, model.errorIsNoLogin ? Color.textMuted(colorScheme) : .statusAmber)
    }

    @ViewBuilder
    private var claudeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                title: "Claude",
                badge: model.claudePlan,
                statusText: claudeStatus.text,
                statusColor: claudeStatus.color,
                isFetching: model.isFetching,
                onRefresh: { Task { await model.manualRefresh() } }
            )
            // After a later failure the last-good mini-cards stay, under the error.
            if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: model.errorIsNoLogin ? 11 : 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(model.errorIsNoLogin ? Color.textMuted(colorScheme) : .statusAmber)
            }
            // No more full-width session row here — redundant with the hero ring.
            if !remainingWindows.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                    ForEach(remainingWindows) { w in
                        MiniCard(
                            label: shortWindowName(w),
                            pct: LimitsDisplay.pct(w, now: model.now),
                            resetsAt: w.resetsAt,
                            expected: w.label.hasPrefix("Weekly") ? expectedPct(resetsAt: w.resetsAt) : nil
                        )
                    }
                }
            }
        }
    }

    // MARK: Codex section

    private var codexStatus: (text: String, color: Color) {
        guard let source = model.codexSource else { return ("no data", Color.textMuted(colorScheme)) }
        var failed = false
        if case .localLog = source { failed = true }
        let text = LimitsDisplay.status(lastSuccess: model.codexAsOf, failed: failed,
                                        waiting: model.codexWindows.contains { $0.isExpired(model.now) }, now: model.now)
        return (text, text == "live" ? .statusGreen : .statusAmber)
    }

    @ViewBuilder
    private var codexBlock: some View {
        // Codex logs but no limit figures yet still gets its heading, not a silently missing section.
        if !model.codexWindows.isEmpty || model.costSummary(.all)?.codex != nil {
            Rectangle().fill(Color.hairline(colorScheme)).frame(height: 1)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(
                    title: "Codex",
                    badge: model.codexPlanType,
                    statusText: codexStatus.text,
                    statusColor: codexStatus.color,
                    isFetching: model.isFetching,
                    onRefresh: { Task { await model.manualRefresh() } }
                )
                // Same mini-card style as Claude's weekly tiles. The usual case is a single
                // (weekly) window — spans the full panel width instead of sitting half-width
                // and alone in a 2-col grid. 2+ windows keep the 2-col grid.
                if model.codexWindows.isEmpty {
                    Text("No Codex limit data. Limits need a ChatGPT sign-in in Codex; API-key use shows cost only.")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Color.textMuted(colorScheme))
                } else if model.codexWindows.count == 1, let w = model.codexWindows.first {
                    MiniCard(
                        label: w.label.lowercased(),
                        pct: codexPct(w),
                        resetsAt: w.resetsAt,
                        expected: codexExpectedPct(for: w),
                        paceWindowDays: w.label == "Session (5h)" ? 5.0 / 24.0 : 7
                    )
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                        ForEach(model.codexWindows) { w in
                            // Weekly = 7d window, session (5h) = 5h window; same expectedPct math,
                            // just a different period. Unknown window lengths get no pace marker.
                            MiniCard(
                                label: w.label.lowercased(),
                                pct: codexPct(w),
                                resetsAt: w.resetsAt,
                                expected: codexExpectedPct(for: w),
                                paceWindowDays: w.label == "Session (5h)" ? 5.0 / 24.0 : 7
                            )
                        }
                    }
                }
            }
        }
    }

    private func codexPct(_ w: CodexWindow) -> Int? {
        w.isExpired(model.now) ? nil : Int(w.usedPercent.rounded())
    }

    private func codexExpectedPct(for w: CodexWindow) -> Double? {
        if w.label == "Weekly" { return expectedPct(resetsAt: w.resetsAt, windowDays: 7) }
        if w.label == "Session (5h)" { return expectedPct(resetsAt: w.resetsAt, windowDays: 5.0 / 24.0) }
        return nil
    }

    // MARK: Footer

    private var footerRow: some View {
        VStack(spacing: 10) {
            Rectangle().fill(Color.hairline(colorScheme)).frame(height: 1)
            HStack {
                Button {
                    launchAtLoginBinding.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: launchAtLoginBinding.wrappedValue ? "checkmark.square.fill" : "square")
                        Text("Launch at Login")
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                Button("dethok") {
                    NSWorkspace.shared.open(URL(string: "https://dethok.github.io")!)
                }
                .buttonStyle(.plain)
                .font(.system(size: 9))
                .foregroundStyle(Color.textMuted(colorScheme).opacity(0.25))
                Button("quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
            }
            .font(.system(size: 12))
            .foregroundStyle(Color.textMuted(colorScheme))
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { SMAppService.mainApp.status == .enabled },
            set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                } catch {
                    // ponytail: best-effort toggle; UI re-reads actual status next render
                }
            }
        )
    }
}

// MARK: - App

/// MenuBarExtra(.window)'s hosting NSPanel is opaque no matter what material/glass is applied
/// above it — verified via a window-walk diagnostic (its only subview is MenuBarExtraHostingView,
/// isOpaque/backgroundColor clearing doesn't stick). Owning the NSStatusItem + NSPanel directly
/// sidesteps that entirely: we set isOpaque/backgroundColor on OUR panel at creation, and an
/// NSVisualEffectView we add ourselves genuinely blurs the desktop behind it (how real HUD-style
/// menu bar apps do this).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = UsageModel()
    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var effectView: NSVisualEffectView!
    private var hostingView: NSHostingView<PopoverContentView>!
    private var outsideClickMonitor: Any?
    private var keyMonitor: Any?
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.target = self
        updateStatusButton()
        observeGaugeChanges()
        // The menu bar's light/dark follows the wallpaper, so ask the button, not the system setting.
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance, options: [.initial]) { [weak self] button, _ in
            Task { @MainActor in
                self?.model.menuBarIsDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            }
        }

        panel = makePanel()

        if ProcessInfo.processInfo.environment["TOKENBURN_DEBUG_OPEN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.showPanel() }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient]
        panel.isReleasedWhenClosed = false

        // ponytail: env-only, screenshot-automation hook — not a user preference, so no UI for it.
        let initialTab: PopoverContentView.Tab = ProcessInfo.processInfo.environment["TOKENBURN_DEBUG_TAB"] == "insights" ? .insights : .limits
        hostingView = NSHostingView(rootView: PopoverContentView(model: model, initialTab: initialTab) { [weak self] in
            DispatchQueue.main.async { if self?.panel.isVisible == true { self?.fitPanel() } }
        })
        hostingView.translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 26, *) {
            // Real Liquid Glass (SwiftUI's .glassEffect, applied in PopoverContentView.body) is
            // the sole material on 26+ — stacking the NSVisualEffectView underneath it double-
            // blurs into a muddy look, so skip the effect view entirely and host the content
            // directly. panel.isOpaque=false/backgroundColor=.clear above still lets it show
            // through.
            panel.contentView = hostingView
        } else {
            effectView = NSVisualEffectView()
            // Dark liquid glass: .hudWindow is Apple's actual dark translucent HUD material — shows
            // more of the desktop through it than .popover while staying dark. Forcing darkAqua keeps
            // it dark regardless of the system's light/dark setting (the SwiftUI content's own
            // colorScheme-driven text colors are unaffected — that's read from the environment
            // separately, not from this NSAppearance).
            effectView.appearance = NSAppearance(named: .darkAqua)
            effectView.material = .hudWindow
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.wantsLayer = true
            effectView.layer?.cornerRadius = 16
            effectView.layer?.masksToBounds = true

            effectView.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
                hostingView.topAnchor.constraint(equalTo: effectView.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            ])

            panel.contentView = effectView
        }
        return panel
    }

    /// @Observable has no Combine/delegate hook outside SwiftUI views — withObservationTracking
    /// is the supported way to watch it from plain AppKit code; re-register after each fire since
    /// tracking is one-shot per call.
    private func observeGaugeChanges() {
        withObservationTracking {
            _ = model.gaugeImage
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateStatusButton()
                self?.observeGaugeChanges()
            }
        }
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }
        // No limits at all (nothing to gauge): a plain flame, tinted by the menu bar.
        button.image = model.gaugeImage ?? NSImage(systemSymbolName: "flame", accessibilityDescription: "TokenBurn")
    }

    @objc private func statusItemClicked() {
        if panel.isVisible { hidePanel() } else { showPanel() }
    }

    /// Sizes the panel to its content, hung under the menu bar icon and no taller than the screen.
    private func fitPanel() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let buttonFrame = buttonWindow.convertToScreen(button.frame)
        let top = buttonFrame.minY - 4
        let floor = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame.minY ?? 0

        let fitting = hostingView.fittingSize
        let width = max(fitting.width, 360)
        let height = min(fitting.height, top - floor - 4)
        panel.setFrame(NSRect(x: buttonFrame.midX - width / 2, y: top - height, width: width, height: height), display: true)
    }

    private func showPanel() {
        model.panelOpen = true
        fitPanel()

        panel.makeKeyAndOrderFront(nil)
        Task { await model.refreshOnPopoverOpen() }
        startOutsideMonitors()
    }

    private func hidePanel() {
        panel.orderOut(nil)
        model.panelOpen = false
        stopOutsideMonitors()
    }

    private func startOutsideMonitors() {
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            // macOS 27 also reports clicks on our own icon here; hiding now would make the icon's action reopen the panel.
            if let button = self?.statusItem.button, let frame = button.window?.convertToScreen(button.frame),
               frame.contains(NSEvent.mouseLocation) { return }
            self?.hidePanel()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 53 else { return event } // Esc
            self?.hidePanel()
            return nil
        }
    }

    private func stopOutsideMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        outsideClickMonitor = nil
        keyMonitor = nil
    }
}

/// Plain AppKit start instead of a SwiftUI `App`: that needs a scene, and macOS 27 opens even an
/// empty Settings scene as a blank window at launch.
@MainActor
func runMenuBarApp() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let appMenu = NSMenu()   // never shown; it makes Cmd-Q work while the panel is open
    appMenu.addItem(withTitle: "Quit TokenBurn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let mainMenu = NSMenu()
    mainMenu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
    app.mainMenu = mainMenu
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }   // app.delegate is weak
}
