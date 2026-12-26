import CoreGraphics
import FilmSimCore
import SwiftUI

/// One key-value row in the Stock inspector's facts or source card.
struct StockInspectorFact: Equatable, Sendable {
    let label: String
    let value: String
}

/// Pure display model for a film in the Stock inspector.
struct StockInspectorPresentation: Equatable, Sendable {
    let name: String
    let isDefault: Bool
    let remjetRemoved: Bool
    let compareHint: String?
    let descriptionText: String?
    let facts: [StockInspectorFact]
    let curveSeriesCount: Int
    let sourceNotes: String?
    let author: String?
    let license: String?

    var hasSourceInfo: Bool {
        sourceNotes != nil || author != nil || license != nil
    }

    /// The 3D cutaway's remjet rule when the film file omits `hasRemjet`.
    static func hasRemjet(_ film: FilmStockProfile) -> Bool {
        film.resolvedHasRemjet
    }

    /// Shortens trailing parenthetical tags like `(Vision3 500T)` or `(Starter)` for compact compare hints.
    static func shortFilmName(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else {
            return name
        }
        let prefix = name[..<open.lowerBound].trimmingCharacters(in: .whitespaces)
        return prefix.isEmpty ? name : prefix
    }

    static func photoCountText(_ count: Int) -> String {
        switch count {
        case 0: "No photos"
        case 1: "1 photo"
        default: "\(count) photos"
        }
    }

    static func typeText(for kind: FilmKind) -> String {
        switch kind {
        case .bwNegative: "Black & white"
        case .colorNegative: "Color negative"
        case .colorReversal: "Reversal (E-6)"
        }
    }

    static func make(
        film: FilmStockProfile,
        defaultFilmName: String,
        isDefault: Bool,
        photoCount: Int
    ) -> StockInspectorPresentation {
        let split = film.splitDescription
        let trimmedAuthor = film.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
        let trimmedLicense = film.license?.trimmingCharacters(in: .whitespacesAndNewlines)
        let license = (trimmedLicense?.isEmpty == false) ? trimmedLicense : nil

        var facts: [StockInspectorFact] = [
            StockInspectorFact(label: "Type", value: typeText(for: film.kind)),
            StockInspectorFact(label: "Speed", value: "ISO \(film.iso)")
        ]
        if film.kind != .bwNegative {
            let balance = film.balancedKelvin < 4500 ? "Tungsten" : "Daylight"
            facts.append(StockInspectorFact(label: "Balance", value: "\(balance), \(Int(film.balancedKelvin)) K"))
            let remjetValue: String
            if film.remjetRemoved == true {
                remjetValue = "Removed"
            } else if hasRemjet(film) {
                remjetValue = "Yes"
            } else {
                remjetValue = "No"
            }
            facts.append(StockInspectorFact(label: "Remjet", value: remjetValue))
        }
        facts.append(StockInspectorFact(label: "Used by", value: photoCountText(photoCount)))

        return StockInspectorPresentation(
            name: film.name,
            isDefault: isDefault,
            remjetRemoved: film.remjetRemoved == true,
            compareHint: isDefault ? nil : "Hold to compare with \(shortFilmName(defaultFilmName))",
            descriptionText: split.look,
            facts: facts,
            curveSeriesCount: film.kind == .bwNegative ? 1 : 3,
            sourceNotes: split.sourceNotes,
            author: author,
            license: license
        )
    }
}

extension FilmStockProfile {
    /// Splits `description` at the first empty line into the look (first paragraph) and source notes (the rest).
    /// A description without an empty line is shown whole as the look, with `nil` source notes.
    var splitDescription: (look: String?, sourceNotes: String?) {
        guard let raw = description else { return (nil, nil) }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return (nil, nil) }

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if let blankIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let look = lines[..<blankIndex].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = lines[(blankIndex + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return (look.isEmpty ? nil : look, notes.isEmpty ? nil : notes)
        }
        return (normalized, nil)
    }

    var lookDescription: String? { splitDescription.look }
    var sourceNotes: String? { splitDescription.sourceNotes }
}

/// Right-hand panel of the Stock window: film header, photo preview, grain patches, description, facts, curves, and source.
struct StockInspectorPanel: View {
    let model: DarkroomViewModel
    @Bindable var state: StockWindowState
    let inspector: StockInspector
    let selectedStock: LoadedStock?

    var body: some View {
        if let stock = selectedStock {
            let film = stock.profile
            let isDefault = film.id == model.defaultStockID
            let defaultName = model.loadedStocks.first { $0.profile.id == model.defaultStockID }?.profile.name ?? model.defaultStockID
            let presentation = StockInspectorPresentation.make(
                film: film,
                defaultFilmName: defaultName,
                isDefault: isDefault,
                photoCount: model.library.photosByStockID[film.id] ?? 0
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    header(film: film, presentation: presentation)
                    if presentation.remjetRemoved {
                        remjetCard
                    }
                    photoSection(presentation: presentation)
                    grainSection
                    if let description = presentation.descriptionText {
                        Text(description)
                            .font(InspectorStyle.labelFont)
                            .foregroundStyle(.white.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .inspectorCard()
                    }
                    factsCard(presentation.facts)
                    curvesCard(film: film, isMonochrome: presentation.curveSeriesCount == 1)
                    sourceCard(presentation: presentation)
                }
                .padding(12)
            }
            .scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            Text("No film selected")
                .font(.system(size: 13))
                .foregroundStyle(DarkroomTheme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(film: FilmStockProfile, presentation: StockInspectorPresentation) -> some View {
        let isOn = model.isStockEnabled(film.id)
        return HStack(alignment: .top, spacing: 10) {
            Text(presentation.name)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            InspectorSwitch(
                label: film.name,
                isOn: Binding(get: { isOn }, set: { model.setStock(film.id, enabled: $0) })
            )
            .disabled(presentation.isDefault || model.isLocked)
            .help(
                model.isAgentLocked
                    ? LatentSettingsView.lockedText
                    : presentation.isDefault
                        ? "This is the default film, so it can’t be turned off. Make another film the default first."
                        : "Include \(film.name) in the film strip"
            )
            .padding(.top, 2)
        }
    }

    private var remjetCard: some View {
        HStack(alignment: .center, spacing: 10) {
            RemjetBadge(height: 30)
                .fixedSize()
            Text("Remjet Removed")
                .font(InspectorStyle.titleFont)
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(RemjetBadge.red.opacity(0.22), in: InspectorStyle.cardShape)
        .accessibilityElement(children: .combine)
    }

    private func photoSection(presentation: StockInspectorPresentation) -> some View {
        let showingCompare = state.isComparing && !presentation.isDefault
        let displayed = showingCompare ? (inspector.defaultPhotoImage ?? inspector.photoImage) : inspector.photoImage
        let dimmed = inspector.isPhotoDimmed && !showingCompare
        return VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 10)
                .fill(InspectorStyle.cardFill)
                .frame(maxWidth: .infinity)
                .frame(height: 240)
                .overlay {
                    if let displayed {
                        Image(decorative: displayed, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .opacity(dimmed ? 0.45 : 1)
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !presentation.isDefault && !state.isComparing {
                                state.isComparing = true
                            }
                        }
                        .onEnded { _ in
                            state.isComparing = false
                        }
                )
            if let hint = presentation.compareHint {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private var grainSection: some View {
        HStack(alignment: .top, spacing: 10) {
            grainPatch(image: inspector.grainImage, caption: "Grain · 0.4 mm")
            grainPatch(image: inspector.structureImage, caption: "Structure · 0.1 mm")
        }
    }

    private func grainPatch(image: CGImage?, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            RoundedRectangle(cornerRadius: 10)
                .fill(InspectorStyle.cardFill)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .opacity(inspector.isGrainDimmed ? 0.45 : 1)
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(DarkroomTheme.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func factsCard(_ facts: [StockInspectorFact]) -> some View {
        VStack(spacing: 4) {
            ForEach(facts, id: \.label) { fact in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(fact.label)
                        .font(InspectorStyle.labelFont)
                        .foregroundStyle(DarkroomTheme.secondaryText)
                    Spacer(minLength: 8)
                    Text(fact.value)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.95))
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inspectorCard()
    }

    private func curvesCard(film: FilmStockProfile, isMonochrome: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            disclosureButton(title: "Curves", isExpanded: $state.showCurves)
            if state.showCurves {
                StockHDCurveChart(film: film, isMonochrome: isMonochrome)
                StockSensitivityChart(film: film, isMonochrome: isMonochrome)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inspectorCard()
    }

    private func sourceCard(presentation: StockInspectorPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            disclosureButton(title: "Source", isExpanded: $state.showSource)
            if state.showSource {
                if !presentation.hasSourceInfo {
                    Text("No source information")
                        .font(InspectorStyle.labelFont)
                        .foregroundStyle(DarkroomTheme.secondaryText)
                } else {
                    if let notes = presentation.sourceNotes {
                        Text(notes)
                            .font(InspectorStyle.labelFont)
                            .foregroundStyle(.white.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if presentation.author != nil || presentation.license != nil {
                        VStack(spacing: 4) {
                            if let author = presentation.author {
                                sourceRow(label: "Author", value: author)
                            }
                            if let license = presentation.license {
                                sourceRow(label: "Licence", value: license)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .inspectorCard()
    }

    private func sourceRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(InspectorStyle.labelFont)
                .foregroundStyle(DarkroomTheme.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .multilineTextAlignment(.trailing)
        }
    }

    private func disclosureButton(title: String, isExpanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { isExpanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                    .frame(width: 10)
                Text(title)
                    .font(InspectorStyle.titleFont)
                    .foregroundStyle(.white.opacity(0.95))
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
    }
}

// MARK: - Curve Charts

private enum StockCurvePalette {
    static let rgb: [Color] = [
        Color(red: 0.94, green: 0.36, blue: 0.33),
        Color(red: 0.38, green: 0.82, blue: 0.45),
        Color(red: 0.36, green: 0.62, blue: 0.96)
    ]
    static let mono = Color.white.opacity(0.9)
    static let grid = Color.white.opacity(0.09)
    static let border = Color.white.opacity(0.14)
}

private struct StockHDCurveChart: View {
    let film: FilmStockProfile
    let isMonochrome: Bool

    var body: some View {
        let available = min(film.hdLogE.count, film.hdDensity.count)
        let count = isMonochrome ? min(1, available) : min(3, available)
        let xs = (0..<count).flatMap { film.hdLogE[$0] }
        let ys = (0..<count).flatMap { film.hdDensity[$0] }
        let xMin = xs.min() ?? -3
        let xMax = max(xs.max() ?? 1, xMin + 0.001)
        let yMin = min(0, ys.min() ?? 0)
        let yMax = max(ys.max() ?? 2, yMin + 0.001)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Density vs exposure")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                Spacer()
                Text(String(format: "D %.2f–%.2f", yMin, yMax))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(DarkroomTheme.secondaryText.opacity(0.85))
            }
            Canvas { context, size in
                drawGrid(in: &context, size: size, xSteps: 4, ySteps: 3)
                for ch in 0..<count {
                    let logE = film.hdLogE[ch]
                    let density = film.hdDensity[ch]
                    let n = min(logE.count, density.count)
                    guard n >= 2 else { continue }
                    var path = Path()
                    for i in 0..<n {
                        let px = CGFloat((logE[i] - xMin) / (xMax - xMin)) * size.width
                        let py = size.height - CGFloat((density[i] - yMin) / (yMax - yMin)) * size.height
                        if i == 0 {
                            path.move(to: CGPoint(x: px, y: py))
                        } else {
                            path.addLine(to: CGPoint(x: px, y: py))
                        }
                    }
                    let color = isMonochrome ? StockCurvePalette.mono : StockCurvePalette.rgb[ch]
                    context.stroke(path, with: .color(color), lineWidth: 1.5)
                }
            }
            .frame(height: 104)
            HStack {
                Text(String(format: "%.1f", xMin))
                Spacer()
                Text("Log exposure")
                Spacer()
                Text(String(format: "%.1f", xMax))
            }
            .font(.system(size: 9.5).monospacedDigit())
            .foregroundStyle(DarkroomTheme.secondaryText.opacity(0.8))
        }
    }
}

private struct StockSensitivityChart: View {
    let film: FilmStockProfile
    let isMonochrome: Bool

    var body: some View {
        let count = isMonochrome ? min(1, film.sensitivity.count) : min(3, film.sensitivity.count)
        let peak = max((0..<count).flatMap { film.sensitivity[$0] }.max() ?? 1, 0.0001)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Spectral sensitivity")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DarkroomTheme.secondaryText)
                Spacer()
                Text("380–780 nm")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(DarkroomTheme.secondaryText.opacity(0.85))
            }
            Canvas { context, size in
                drawGrid(in: &context, size: size, xSteps: 4, ySteps: 3)
                for ch in 0..<count {
                    let values = film.sensitivity[ch]
                    guard values.count >= 2 else { continue }
                    let last = Float(values.count - 1)
                    var path = Path()
                    for (i, value) in values.enumerated() {
                        let px = CGFloat(Float(i) / last) * size.width
                        let py = size.height - CGFloat(value / peak) * (size.height - 4) - 2
                        if i == 0 {
                            path.move(to: CGPoint(x: px, y: py))
                        } else {
                            path.addLine(to: CGPoint(x: px, y: py))
                        }
                    }
                    let color = isMonochrome ? StockCurvePalette.mono : StockCurvePalette.rgb[ch]
                    context.stroke(path, with: .color(color), lineWidth: 1.5)
                }
            }
            .frame(height: 92)
            HStack {
                Text("380")
                Spacer()
                Text("500")
                Spacer()
                Text("600")
                Spacer()
                Text("700")
                Spacer()
                Text("780 nm")
            }
            .font(.system(size: 9.5).monospacedDigit())
            .foregroundStyle(DarkroomTheme.secondaryText.opacity(0.8))
        }
    }
}

private func drawGrid(in context: inout GraphicsContext, size: CGSize, xSteps: Int, ySteps: Int) {
    var gridPath = Path()
    for step in 1..<xSteps {
        let x = size.width * CGFloat(step) / CGFloat(xSteps)
        gridPath.move(to: CGPoint(x: x, y: 0))
        gridPath.addLine(to: CGPoint(x: x, y: size.height))
    }
    for step in 1..<ySteps {
        let y = size.height * CGFloat(step) / CGFloat(ySteps)
        gridPath.move(to: CGPoint(x: 0, y: y))
        gridPath.addLine(to: CGPoint(x: size.width, y: y))
    }
    context.stroke(gridPath, with: .color(StockCurvePalette.grid), lineWidth: 0.75)
    context.stroke(
        Path(CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)),
        with: .color(StockCurvePalette.border),
        lineWidth: 0.75
    )
}
