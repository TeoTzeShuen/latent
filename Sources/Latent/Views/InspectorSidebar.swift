import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Right Inspector

struct InspectorSidebar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stockSection
                    mediumSection
                    exposureColorSection
                    opticsChemistrySection
                    grainSection
                    historySection
                    recipesAndAddonsSection
                }
                .padding(14)
            }

            Divider().overlay(DarkroomTheme.subtleBorder)

            VStack(spacing: 8) {
                if model.isDeveloping {
                    Button(role: .destructive) {
                        model.cancelDevelop()
                    } label: {
                        Label("Cancel Development", systemImage: "xmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                } else {
                    Button {
                        model.developFullResolution()
                    } label: {
                        Label("Develop Full-Res (Crystal)", systemImage: "sparkles")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DarkroomTheme.amber)
                    .foregroundStyle(.black)
                    .controlSize(.large)
                    .disabled(model.isLoadingFrame || model.activeFrameID == nil)
                }

                Button {
                    model.presentExportPanel()
                } label: {
                    Label("Export TIFF / PNG…", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .disabled(model.isLoadingFrame || model.isDeveloping || model.activeFrameID == nil)
            }
            .padding(14)
        }
        .background(DarkroomTheme.panelBg)
    }

    private var stockSection: some View {
        InspectorGroup(title: "Film Stock") {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        model.presentImportAddonPanel()
                    } label: {
                        Label("Import…", systemImage: "plus")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Import a .latentstock, .latentpaper, .cube LUT, or .latentrecipe")

                    Button {
                        model.openAddonsFolder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Open Add-ons folder in Finder")

                    Button {
                        model.reloadAddons()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Reload installed add-ons")

                    Spacer()

                    Text("\(model.loadedStocks.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                ForEach(model.loadedStocks, id: \.profile.id) { item in
                    let stock = item.profile
                    let selected = (stock.id == model.stockID)
                    Button {
                        model.stockID = stock.id
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(stock.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    if item.source.isUser {
                                        Text("USER")
                                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                                            .foregroundStyle(DarkroomTheme.amber)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(DarkroomTheme.amber.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                                    }
                                }
                                Text("ISO \(stock.iso) • \(Int(stock.balancedKelvin))K • RMS \(String(format: "%.1f", stock.grain.targetRMS48))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(stock.kind == .bwNegative ? "B&W" : (stock.kind == .colorReversal ? "E-6" : (stock.balancedKelvin < 4000 ? "T" : "D")))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(selected ? .black : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    selected ? DarkroomTheme.amber : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(selected ? DarkroomTheme.cardBg : Color.white.opacity(0.03))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(selected ? DarkroomTheme.amber.opacity(0.65) : DarkroomTheme.subtleBorder, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Export as .latentstock Template…") {
                            model.exportStockTemplate(stockID: stock.id)
                        }
                        if let fileURL = item.source.fileURL {
                            Divider()
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                            }
                            Button("Remove User Stock", role: .destructive) {
                                model.removeUserAddon(at: fileURL)
                            }
                        }
                    }
                }

                if let firstWarn = model.addonWarnings.first {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DarkroomTheme.amber)
                        Text("\(model.addonWarnings.count) add-on issue(s): \(firstWarn.fileName) — \(firstWarn.message)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DarkroomTheme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private var mediumSection: some View {
        InspectorGroup(title: "Print Medium & Gauge") {
            VStack(spacing: 10) {
                HStack {
                    Text("Readout")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Readout", selection: $model.readout) {
                        Text("Scanner").tag(ReadoutMode.scanner)
                        if !model.loadedPapers.isEmpty {
                            Divider()
                            ForEach(model.loadedPapers, id: \.profile.id) { item in
                                Text(item.source.isUser ? "\(item.profile.name) ★" : item.profile.name)
                                    .tag(ReadoutMode.print(paperID: item.profile.id))
                            }
                        }
                        if !model.loadedLUTs.isEmpty {
                            Divider()
                            ForEach(model.loadedLUTs, id: \.lut.id) { item in
                                Text("LUT: \(item.lut.title)")
                                    .tag(ReadoutMode.lut(id: item.lut.id))
                            }
                        }
                        Divider()
                        Text("Negative").tag(ReadoutMode.negative)
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.readout.isScannerLike && model.activeStock?.kind != .colorReversal {
                    HStack {
                        Text("Scanner")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Scanner", selection: $model.scannerProfile) {
                            ForEach(ScannerProfile.allCases, id: \.self) { sp in
                                Text(sp.displayName).tag(sp)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if case .lut = model.readout {
                    HStack {
                        Text("LUT Input")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("LUT Input", selection: $model.lutInputSpace) {
                            ForEach(CubeLUTInputSpace.allCases, id: \.self) { sp in
                                Text(sp.displayName).tag(sp)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if case .print = model.readout {
                    HStack {
                        Text("Viewing Light")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Viewing Light", selection: $model.viewingKelvin) {
                            Text("Paper Default").tag(Optional<Float>.none)
                            Divider()
                            Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                            Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                            Text("D50 (5000K)").tag(Optional<Float>.some(5000))
                            Text("Gallery (3200K)").tag(Optional<Float>.some(3200))
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }

                    SliderRow(
                        label: "Enlarger Flare",
                        valueText: model.enlargerFlare < 1e-4 ? "Off" : String(format: "%.1f%%", model.enlargerFlare * 100.0),
                        value: $model.enlargerFlare,
                        range: 0.0...0.05,
                        step: 0.002,
                        defaultValue: 0.0
                    )

                    SliderRow(
                        label: "Enlarger MTF",
                        valueText: model.enlargerMtfSigmaMm < 1e-4 ? "Sharp" : String(format: "%.0f µm", model.enlargerMtfSigmaMm * 1000.0),
                        value: $model.enlargerMtfSigmaMm,
                        range: 0.0...0.04,
                        step: 0.002,
                        defaultValue: 0.0
                    )
                } else if model.activeStock?.kind == .colorReversal {
                    HStack {
                        Text("Light Table")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Light Table", selection: $model.viewingKelvin) {
                            Text("D50 Slide (5000K)").tag(Optional<Float>.none)
                            Divider()
                            Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                            Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                            Text("Projector (3200K)").tag(Optional<Float>.some(3200))
                        }
                        .labelsHidden()
                        .frame(width: 165)
                    }
                }

                if model.activeStock?.kind == .bwNegative {
                    SliderRow(
                        label: "Callier Q",
                        valueText: model.callierSpecularity < 0.05
                            ? "Diffused"
                            : String(format: "%.0f%% Cond.", model.callierSpecularity * 100.0),
                        value: $model.callierSpecularity,
                        range: 0.0...1.0,
                        step: 0.05,
                        defaultValue: 0.0
                    )
                }

                Picker("Gauge", selection: $model.gauge) {
                    Text("Half").tag(FilmGauge.halfFrame)
                    Text("35mm").tag(FilmGauge.fullFrame35mm)
                    Text("120").tag(FilmGauge.mediumFormat120)
                    Text("4×5").tag(FilmGauge.largeFormat4x5)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    private var exposureColorSection: some View {
        InspectorGroup(title: "Exposure & Color") {
            VStack(spacing: 10) {
                SliderRow(
                    label: "Exposure",
                    valueText: String(format: "%+.2f EV", model.exposureEV),
                    value: $model.exposureEV,
                    range: -4.0...4.0,
                    step: 0.05,
                    defaultValue: 0.0
                )

                if model.activeFrame?.sourceURL != nil {
                    if model.activeMetadata.isFloatHDRSource {
                        HStack(spacing: 6) {
                            Text("FLOAT HDR")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(DarkroomTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                            if let peak = model.activeMetadata.peakLinearValue {
                                Text(String(format: "Peak %.2f (%.1f EV)", peak, log2(max(peak, 0.01) / 0.18)))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    } else {
                        HStack {
                            Text("RAW WB")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("RAW WB", selection: $model.decodeMode) {
                                Text("Camera").tag(RawDecodeMode.cameraWB)
                                Text("Ambient").tag(RawDecodeMode.physicalAmbient)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 150)
                        }

                        HStack {
                            Text("Highlights")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("Highlights", selection: $model.highlightMode) {
                                ForEach(RawHighlightMode.allCases, id: \.self) { m in
                                    Text(m.displayName).tag(m)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                        }
                    }

                    if let cct = model.activeMetadata.asShotKelvin {
                        HStack(spacing: 6) {
                            let duvStr = model.activeMetadata.asShotDuv.map { String(format: " Δuv %+.4f", $0) } ?? ""
                            Text("Ambient \(Int(cct.rounded()))K\(duvStr)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            if model.decodeMode != .physicalAmbient {
                                Button("Apply") {
                                    model.applyRawAmbientWB()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .help("Set Scene Light to the camera's extracted ambient CCT and Δuv")
                            }
                        }
                    }
                }

                HStack {
                    Text("Illuminant")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Illuminant", selection: $model.illuminantPreset) {
                        ForEach(SceneIlluminantPreset.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.illuminantPreset == .blackbodyDaylight {
                    let wbLabel = (model.decodeMode == .physicalAmbient && model.activeFrame?.sourceURL != nil)
                        ? "Auto Ambient Reference (D65)"
                        : "Native Stock Balance (\(Int(model.activeStock?.balancedKelvin ?? 5500))K)"
                    Toggle(wbLabel, isOn: $model.useNativeWB)
                        .font(.caption)
                        .tint(DarkroomTheme.amber)

                    if !model.useNativeWB {
                        SliderRow(
                            label: "Scene Light",
                            valueText: "\(Int(model.manualKelvin)) K",
                            value: $model.manualKelvin,
                            range: 2400...10000,
                            step: 50,
                            defaultValue: model.activeStock?.balancedKelvin ?? 5500
                        )

                        SliderRow(
                            label: "Tint (Δuv)",
                            valueText: String(format: "%+.4f", model.manualDuv),
                            value: $model.manualDuv,
                            range: -0.015...0.015,
                            step: 0.0005,
                            defaultValue: 0.0
                        )
                    }
                }

                HStack {
                    Text("Lens Filter")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Lens Filter", selection: $model.opticalFilter) {
                        ForEach(OpticalFilter.allCases, id: \.self) { f in
                            Text(f.displayName).tag(f)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                }

                if model.readout.isScannerLike {
                    SliderRow(
                        label: "Scan Contrast",
                        valueText: String(format: "%.2f", model.scanContrast),
                        value: $model.scanContrast,
                        range: 0.60...1.50,
                        step: 0.02,
                        defaultValue: 1.0
                    )
                }
            }
        }
    }

    private var opticsChemistrySection: some View {
        InspectorGroup(title: "Optics & Chemistry") {
            VStack(spacing: 10) {
                SliderRow(
                    label: "Halation",
                    valueText: String(format: "%.2f×", model.halationScale),
                    value: $model.halationScale,
                    range: 0.0...2.5,
                    step: 0.05,
                    defaultValue: 1.0
                )

                if model.halationScale > 0.01 {
                    HStack {
                        Text("Halation PSF")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Halation PSF", selection: $model.halationModel) {
                            Text("Fresnel FFT").tag(HalationModel.fresnelFFT)
                            Text("Gaussian").tag(HalationModel.gaussianMultiBounce)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 155)
                    }

                    Toggle("EXIF Chief-Ray Corner Tilt", isOn: $model.chiefRayTilt)
                        .font(.caption)
                        .tint(DarkroomTheme.amber)
                }

                Toggle("DIR Interlayer Couplers", isOn: $model.enableDIR)
                    .font(.caption)
                    .tint(DarkroomTheme.amber)

                SliderRow(
                    label: "Push / Pull",
                    valueText: abs(model.pushPullStops) < 0.05 ? "Normal" : String(format: "%+.1f EV", model.pushPullStops),
                    value: $model.pushPullStops,
                    range: -2.0...3.0,
                    step: 0.25,
                    defaultValue: 0.0
                )

                SliderRow(
                    label: "Dev Exhaustion",
                    valueText: String(format: "%.0f%%", model.developerExhaustion * 100.0),
                    value: $model.developerExhaustion,
                    range: 0.0...1.0,
                    step: 0.05,
                    defaultValue: 0.0
                )

                let exifShutterLabel: String = {
                    guard let s = model.activeMetadata.shutterSeconds, s > 0 else { return "Auto (EXIF)" }
                    if s >= 0.5 { return String(format: "Auto (%.1fs)", s) }
                    return String(format: "Auto (1/%ds)", max(1, Int((1.0 / s).rounded())))
                }()
                Toggle("Reciprocity: \(exifShutterLabel)", isOn: $model.useAutoShutter)
                    .font(.caption)
                    .tint(DarkroomTheme.amber)

                if !model.useAutoShutter {
                    SliderRow(
                        label: "Shutter Time",
                        valueText: model.manualShutterSeconds < 1.0
                            ? String(format: "%.2f s", model.manualShutterSeconds)
                            : String(format: "%.0f s", model.manualShutterSeconds),
                        value: $model.manualShutterSeconds,
                        range: 0.5...120.0,
                        step: 0.5,
                        defaultValue: 1.0
                    )
                }
            }
        }
    }

    private var grainSection: some View {
        InspectorGroup(title: "Silver Halide Grain") {
            VStack(spacing: 10) {
                HStack {
                    Text("Live Preview")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Preview Grain", selection: $model.previewGrainMode) {
                        Text("Fast").tag(GrainMode.fast)
                        Text("Off").tag(GrainMode.none)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                }

                SliderRow(
                    label: "Grain Scale",
                    valueText: String(format: "%.2f×", model.grainScale),
                    value: $model.grainScale,
                    range: 0.0...2.0,
                    step: 0.05,
                    defaultValue: 1.0
                )

                if model.activeStock?.kind != .bwNegative {
                    SliderRow(
                        label: "Micro-DIR",
                        valueText: String(format: "%.0f%%", model.microDirStrength * 100),
                        value: $model.microDirStrength,
                        range: 0.0...1.0,
                        step: 0.05,
                        defaultValue: 0.0
                    )
                }

                HStack {
                    Text("Crystal Seed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("#\(model.seed)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button {
                        model.randomizeSeed()
                    } label: {
                        Image(systemName: "die.face.5")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Randomize silver halide crystal field")
                }
            }
        }
    }

    private var historySection: some View {
        InspectorGroup(title: "History") {
            let steps = model.activeHistorySteps
            if steps.count <= 1 {
                Text("No edits yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let cursor = model.activeHistoryCursor
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(steps.enumerated().reversed()), id: \.offset) { index, step in
                            let isCurrent = index == cursor
                            Button {
                                model.jumpToHistoryStep(index)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(step.label)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .foregroundStyle(isCurrent ? DarkroomTheme.amber : Color.primary)
                                    Spacer(minLength: 4)
                                    Text(step.date, style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    isCurrent ? DarkroomTheme.amber.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                                .contentShape(Rectangle())
                                .opacity(index > cursor ? 0.45 : 1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private var recipesAndAddonsSection: some View {
        InspectorGroup(title: "Recipes & LUTs") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button {
                        model.presentSaveRecipePanel()
                    } label: {
                        Label("Save Recipe…", systemImage: "square.and.arrow.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button {
                        model.presentImportAddonPanel()
                    } label: {
                        Label("Import .cube / Pack…", systemImage: "tray.and.arrow.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if model.loadedRecipes.isEmpty {
                    Text("Drop .latentstock, .latentpaper, .cube, or .latentrecipe files anywhere to install.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 4) {
                        ForEach(model.loadedRecipes, id: \.recipe.id) { item in
                            Button {
                                model.applyRecipe(item.recipe)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.recipe.name)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                        Text("\(item.recipe.stockID) • \(item.recipe.readout.rawValue)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(DarkroomTheme.subtleBorder, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if let url = item.source.fileURL {
                                    Button("Reveal in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    Button("Delete Recipe", role: .destructive) {
                                        model.removeUserAddon(at: url)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
