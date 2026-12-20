import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Right Inspector

/// Floating inspector panel: active-stock menu, collapsible sections, Reset All + "…" footer.
struct InspectorSidebar: View {
    @Bindable var model: DarkroomViewModel

    var body: some View {
        VStack(spacing: 0) {
            stockHeader
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    printScanSection
                    exposureLightSection
                    halationSection
                    dirSection
                    developmentSection
                    grainSection
                    recipesSection
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .scrollIndicators(.automatic)

            Divider().overlay(DarkroomTheme.subtleBorder)

            footer
                .padding(10)
        }
        .background(InspectorStyle.panelBg, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: Stock header

    private var stockHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                ForEach(StockGroup.allCases, id: \.self) { group in
                    let items = model.loadedStocks.filter { StockGroup($0.profile) == group }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items, id: \.profile.id) { item in
                                Toggle(isOn: stockBinding(item.profile.id)) {
                                    Text(item.source.isUser ? "\(item.profile.name) ★" : item.profile.name)
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if let stock = model.activeStock {
                        let group = StockGroup(stock)
                        Text(group.tag)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.black.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(group.tagColor, in: RoundedRectangle(cornerRadius: 4))
                    }
                    Text(model.activeStockName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let stock = model.activeStock {
                        Text("ISO \(stock.iso)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .help("Film stock")
            .accessibilityLabel("Film stock: \(model.activeStockName)")

            if let firstWarn = model.addonWarnings.first {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(DarkroomTheme.amber)
                    Text("\(model.addonWarnings.count) add-on issue\(model.addonWarnings.count == 1 ? "" : "s"): \(firstWarn.fileName) — \(firstWarn.message)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    private func stockBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { model.stockID == id },
            set: { if $0 { model.stockID = id } }
        )
    }

    // MARK: Print & Scan

    private var printScanSection: some View {
        InspectorSectionCard(model: model, section: .printScan) {
            InspectorRow(label: "Readout") {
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
            }

            if model.readout.isScannerLike && model.activeStock?.kind != .colorReversal {
                InspectorRow(label: "Scanner") {
                    Picker("Scanner", selection: $model.scannerProfile) {
                        ForEach(ScannerProfile.allCases, id: \.self) { sp in
                            Text(sp.displayName).tag(sp)
                        }
                    }
                    .labelsHidden()
                }
            }

            if case .lut = model.readout {
                InspectorRow(label: "LUT Input") {
                    Picker("LUT Input", selection: $model.lutInputSpace) {
                        ForEach(CubeLUTInputSpace.allCases, id: \.self) { sp in
                            Text(sp.displayName).tag(sp)
                        }
                    }
                    .labelsHidden()
                }
            }

            if case .print = model.readout {
                InspectorRow(label: "Viewing Light") {
                    Picker("Viewing Light", selection: $model.viewingKelvin) {
                        Text("Paper Default").tag(Optional<Float>.none)
                        Divider()
                        Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                        Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                        Text("D50 (5000K)").tag(Optional<Float>.some(5000))
                        Text("Gallery (3200K)").tag(Optional<Float>.some(3200))
                    }
                    .labelsHidden()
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
                InspectorRow(label: "Light Table") {
                    Picker("Light Table", selection: $model.viewingKelvin) {
                        Text("D50 Slide (5000K)").tag(Optional<Float>.none)
                        Divider()
                        Text("D65 (6500K)").tag(Optional<Float>.some(6500))
                        Text("D55 (5500K)").tag(Optional<Float>.some(5500))
                        Text("Projector (3200K)").tag(Optional<Float>.some(3200))
                    }
                    .labelsHidden()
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
            .controlSize(.small)
        }
    }

    // MARK: Exposure & Light

    private var exposureLightSection: some View {
        InspectorSectionCard(model: model, section: .exposureLight) {
            SliderRow(
                label: "Exposure",
                valueText: String(format: "%+.2f EV", model.exposureEV),
                value: $model.exposureEV,
                range: -4.0...4.0,
                step: 0.05,
                defaultValue: 0.0,
                track: .gradient([NSColor(white: 0.10, alpha: 1), NSColor(white: 0.95, alpha: 1)])
            )

            if model.activeFrame?.sourceURL != nil {
                if model.activeMetadata.isFloatHDRSource {
                    HStack(spacing: 6) {
                        Text("Float HDR")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.black.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(DarkroomTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                        if let peak = model.activeMetadata.peakLinearValue {
                            Text(String(format: "Peak %.2f (%.1f EV)", peak, log2(max(peak, 0.01) / 0.18)))
                                .font(InspectorStyle.valueFont)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                } else {
                    InspectorRow(label: "White Balance", controlWidth: 130) {
                        Picker("RAW white balance", selection: $model.decodeMode) {
                            Text("Camera").tag(RawDecodeMode.cameraWB)
                            Text("Ambient").tag(RawDecodeMode.physicalAmbient)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    InspectorRow(label: "Highlights") {
                        Picker("Highlights", selection: $model.highlightMode) {
                            ForEach(RawHighlightMode.allCases, id: \.self) { m in
                                Text(m.displayName).tag(m)
                            }
                        }
                        .labelsHidden()
                    }
                }

                if let cct = model.activeMetadata.asShotKelvin {
                    HStack(spacing: 6) {
                        let duvStr = model.activeMetadata.asShotDuv.map { String(format: " · Δuv %+.4f", $0) } ?? ""
                        Text("Ambient \(Int(cct.rounded())) K\(duvStr)")
                            .font(InspectorStyle.valueFont)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if model.decodeMode != .physicalAmbient {
                            Button("Apply") {
                                model.applyRawAmbientWB()
                            }
                            .controlSize(.mini)
                            .help("Set Scene Light to the camera's extracted ambient CCT and Δuv")
                        }
                    }
                }
            }

            InspectorRow(label: "Illuminant") {
                Picker("Illuminant", selection: $model.illuminantPreset) {
                    ForEach(SceneIlluminantPreset.allCases, id: \.self) { p in
                        Text(p.displayName).tag(p)
                    }
                }
                .labelsHidden()
            }

            if model.illuminantPreset == .blackbodyDaylight {
                let wbLabel = (model.decodeMode == .physicalAmbient && model.activeFrame?.sourceURL != nil)
                    ? "Auto ambient reference (D65)"
                    : "Native stock balance (\(Int(model.activeStock?.balancedKelvin ?? 5500)) K)"
                InspectorToggleRow(label: wbLabel, isOn: $model.useNativeWB)

                if !model.useNativeWB {
                    // Scene light colour: low Kelvin is warm light, high Kelvin is blue light.
                    SliderRow(
                        label: "Scene Light",
                        valueText: "\(Int(model.manualKelvin)) K",
                        value: $model.manualKelvin,
                        range: 2400...10000,
                        step: 50,
                        defaultValue: model.activeStock?.balancedKelvin ?? 5500,
                        track: .gradient([
                            NSColor(red: 0.95, green: 0.62, blue: 0.25, alpha: 1),
                            NSColor(white: 0.90, alpha: 1),
                            NSColor(red: 0.38, green: 0.60, blue: 0.95, alpha: 1)
                        ])
                    )

                    // Δuv: negative is magenta, positive is green.
                    SliderRow(
                        label: "Tint",
                        valueText: String(format: "%+.4f Δuv", model.manualDuv),
                        value: $model.manualDuv,
                        range: -0.015...0.015,
                        step: 0.0005,
                        defaultValue: 0.0,
                        track: .gradient([
                            NSColor(red: 0.84, green: 0.40, blue: 0.80, alpha: 1),
                            NSColor(white: 0.90, alpha: 1),
                            NSColor(red: 0.30, green: 0.72, blue: 0.36, alpha: 1)
                        ])
                    )
                }
            }

            InspectorRow(label: "Lens Filter") {
                Picker("Lens Filter", selection: $model.opticalFilter) {
                    ForEach(OpticalFilter.allCases, id: \.self) { f in
                        Text(f.displayName).tag(f)
                    }
                }
                .labelsHidden()
            }

            if model.readout.isScannerLike {
                SliderRow(
                    label: "Scan Contrast",
                    valueText: String(format: "%.2f", model.scanContrast),
                    value: $model.scanContrast,
                    range: 0.60...1.50,
                    step: 0.02,
                    defaultValue: 1.0,
                    fillOrigin: 1.0
                )
            }
        }
    }

    // MARK: Optics & chemistry

    private var halationSection: some View {
        InspectorSectionCard(model: model, section: .halation, isOn: $model.halationEnabled) {
            SliderRow(
                label: "Strength",
                valueText: String(format: "%.2f×", model.halationScale),
                value: $model.halationScale,
                range: 0.0...2.5,
                step: 0.05,
                defaultValue: 1.0
            )

            Picker("Halation PSF", selection: $model.halationModel) {
                Text("Fresnel FFT").tag(HalationModel.fresnelFFT)
                Text("Gaussian").tag(HalationModel.gaussianMultiBounce)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .help("Halation point-spread model")

            InspectorToggleRow(label: "EXIF chief-ray corner tilt", isOn: $model.chiefRayTilt)
        }
    }

    private var dirSection: some View {
        InspectorSectionCard(model: model, section: .dir, isOn: $model.enableDIR, hasContent: false) {
            EmptyView()
        }
        .help("Developer-inhibitor-releasing interlayer couplers")
    }

    private var developmentSection: some View {
        InspectorSectionCard(model: model, section: .development) {
            SliderRow(
                label: "Push / Pull",
                valueText: abs(model.pushPullStops) < 0.05 ? "Normal" : String(format: "%+.1f EV", model.pushPullStops),
                value: $model.pushPullStops,
                range: -2.0...3.0,
                step: 0.25,
                defaultValue: 0.0,
                fillOrigin: 0.0
            )

            SliderRow(
                label: "Developer Exhaustion",
                valueText: String(format: "%.0f%%", model.developerExhaustion * 100.0),
                value: $model.developerExhaustion,
                range: 0.0...1.0,
                step: 0.05,
                defaultValue: 0.0
            )

            let exifShutterLabel: String = {
                guard let s = model.activeMetadata.shutterSeconds, s > 0 else { return "from EXIF" }
                if s >= 0.5 { return String(format: "%.1f s from EXIF", s) }
                return String(format: "1/%d s from EXIF", max(1, Int((1.0 / s).rounded())))
            }()
            InspectorToggleRow(label: "Reciprocity: \(exifShutterLabel)", isOn: $model.useAutoShutter)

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

    private var grainSection: some View {
        InspectorSectionCard(
            model: model, section: .grain, isOn: $model.previewGrainEnabled, switchDisablesContent: false
        ) {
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

            InspectorRow(label: "Crystal Seed", controlWidth: nil) {
                HStack(spacing: 6) {
                    Text("#\(model.seed)")
                        .font(InspectorStyle.valueFont)
                        .foregroundStyle(.secondary)
                    Button {
                        model.randomizeSeed()
                    } label: {
                        Image(systemName: "die.face.5")
                    }
                    .controlSize(.mini)
                    .help("Randomize the silver halide crystal field")
                    .accessibilityLabel("Randomize crystal seed")
                }
            }
        }
        .help("The switch turns preview grain on or off; Develop always renders crystals")
    }

    // MARK: Recipes

    private var recipesSection: some View {
        InspectorSectionCard(model: model, section: .recipes) {
            if model.loadedRecipes.isEmpty {
                Text("Save the current settings as a recipe, or drop .latentrecipe files anywhere to install them.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.loadedRecipes, id: \.recipe.id) { item in
                        Button {
                            model.applyRecipe(item.recipe)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.recipe.name)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .lineLimit(1)
                                    Text("\(item.recipe.stockID) · \(item.recipe.readout.rawValue)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "arrow.right.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Apply recipe")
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

            Button("Save Recipe…") {
                model.presentSaveRecipePanel()
            }
            .controlSize(.small)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                model.resetSettings()
            } label: {
                Text("Reset All")
                    .frame(maxWidth: .infinity)
            }
            .disabled(model.activeFrameID == nil)
            .help("Reset every setting of this frame (⇧⌘R)")

            Menu {
                Button("Export Stock as Template…") {
                    model.exportStockTemplate(stockID: model.stockID)
                }
                if let fileURL = activeStockFileURL {
                    Button("Reveal Stock in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    Button("Remove User Stock", role: .destructive) {
                        model.removeUserAddon(at: fileURL)
                    }
                }
                Divider()
                Button("Import Add-on…") { model.presentImportAddonPanel() }
                Button("Open Add-ons Folder") { model.openAddonsFolder() }
                Button("Reload Add-ons") { model.reloadAddons() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Stock and add-on actions")
            .accessibilityLabel("Stock and add-on actions")
        }
    }

    private var activeStockFileURL: URL? {
        model.loadedStocks.first(where: { $0.profile.id == model.stockID })?.source.fileURL
    }
}
