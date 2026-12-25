import AppKit
import FilmSimCore
import SwiftUI

/// The inspector's collapsible sections. `resetFields` defines what each section's ↺ button resets.
enum InspectorSection: String, CaseIterable, Sendable {
    case cropTilt
    case printScan
    case exposureLight
    case halation
    case dir
    case development
    case grain
    // 3D cutaway window
    case cutawayPatch
    case cutawayShow
    case cutawayStats

    var title: String {
        switch self {
        case .cropTilt: return "Crop & Tilt"
        case .printScan: return "Print & Scan"
        case .exposureLight: return "Exposure & Light"
        case .halation: return "Halation"
        case .dir: return "DIR Couplers"
        case .development: return "Development"
        case .grain: return "Grain"
        case .cutawayPatch: return "Patch"
        case .cutawayShow: return "Show"
        case .cutawayStats: return "Patch Stats"
        }
    }

    /// Copies this section's fields from `defaults` into `edit`; everything else is left alone.
    func resetFields(of edit: inout CatalogFrameEdit, to defaults: CatalogFrameEdit) {
        let d = defaults.settings
        switch self {
        case .cropTilt:
            edit.crop = defaults.crop
        case .printScan:
            edit.settings.readout = d.readout
            edit.settings.gauge = d.gauge
            edit.settings.viewingKelvin = d.viewingKelvin
            edit.settings.scannerProfile = d.scannerProfile
            edit.settings.lutInputSpace = d.lutInputSpace
            edit.settings.callierSpecularity = d.callierSpecularity
            edit.settings.enlargerMtfSigmaMm = d.enlargerMtfSigmaMm
            edit.settings.enlargerFlare = d.enlargerFlare
        case .exposureLight:
            edit.settings.exposureEV = d.exposureEV
            edit.settings.whiteBalanceKelvin = d.whiteBalanceKelvin
            edit.settings.whiteBalanceDuv = d.whiteBalanceDuv
            edit.settings.illuminantPreset = d.illuminantPreset
            edit.settings.opticalFilter = d.opticalFilter
            edit.settings.scanContrast = d.scanContrast
            edit.decodeMode = defaults.decodeMode
            edit.highlightMode = defaults.highlightMode
        case .halation:
            edit.settings.halationScale = d.halationScale
            edit.settings.halationModel = d.halationModel
            edit.settings.chiefRayTilt = d.chiefRayTilt
        case .dir:
            edit.settings.enableDIR = d.enableDIR
        case .development:
            edit.settings.developerExhaustion = d.developerExhaustion
            edit.settings.shutterSeconds = d.shutterSeconds
            edit.settings.pushPullStops = d.pushPullStops
        case .grain:
            // The seed is kept: resetting grain strength shouldn't reshuffle the crystal field.
            edit.settings.grainScale = d.grainScale
            edit.settings.microDirStrength = d.microDirStrength
        case .cutawayPatch, .cutawayShow, .cutawayStats:
            break
        }
    }

    var isResettable: Bool {
        switch self {
        case .cutawayShow, .cutawayStats: return false
        default: return true
        }
    }

    /// Sections of the cutaway window reset view settings, not the frame's edit.
    var isCutaway: Bool {
        switch self {
        case .cutawayPatch, .cutawayShow, .cutawayStats: return true
        default: return false
        }
    }
}

/// How the app groups stocks (stock menu now, film strip later).
enum StockGroup: Int, CaseIterable, Comparable, Sendable {
    case blackAndWhite
    case colorNegative
    case cinema
    case reversal

    init(_ stock: FilmStockProfile) {
        switch stock.kind {
        case .bwNegative: self = .blackAndWhite
        case .colorReversal: self = .reversal
        case .colorNegative: self = (stock.hasRemjet == true || stock.remjetRemoved == true) ? .cinema : .colorNegative
        }
    }

    static func < (a: StockGroup, b: StockGroup) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .blackAndWhite: return "Black & White"
        case .colorNegative: return "Color Negative"
        case .cinema: return "Cinema"
        case .reversal: return "Reversal (E-6)"
        }
    }

    var tag: String {
        switch self {
        case .blackAndWhite: return "BW"
        case .colorNegative: return "CN"
        case .cinema: return "CINE"
        case .reversal: return "E-6"
        }
    }

    var tagColor: Color {
        switch self {
        case .blackAndWhite: return Color(white: 0.95)
        case .colorNegative: return Color(red: 0.91, green: 0.51, blue: 0.23)
        case .cinema: return Color(red: 0.35, green: 0.66, blue: 0.88)
        case .reversal: return Color(red: 0.65, green: 0.86, blue: 0.35)
        }
    }
}

// MARK: - Shared inspector components

enum InspectorStyle {
    static let labelFont = Font.system(size: 11.5)
    static let valueFont = Font.system(size: 11.5).monospacedDigit()
    static let titleFont = Font.system(size: 12.5, weight: .semibold)
    static let cardShape = RoundedRectangle(cornerRadius: 14)
    /// A plain fill: the inspector itself is glass, and glass should not sit on glass. Darkening rather than
    /// lightening keeps small text readable when a bright photo shows through.
    static let cardFill = Color.black.opacity(0.22)
}

extension View {
    /// The inspector's dark rounded card around this view.
    func inspectorCard() -> some View {
        padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(InspectorStyle.cardFill, in: InspectorStyle.cardShape)
    }

    /// A small coloured box behind a word: a film's group, "Slow".
    func inspectorTag(_ color: Color) -> some View {
        font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.black.opacity(0.85))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color, in: RoundedRectangle(cornerRadius: 4))
    }
}

/// The inspector's small amber switch, without its label.
struct InspectorSwitch: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle("", isOn: $isOn)
            .toggleStyle(.switch)
            .tint(DarkroomTheme.amber)
            .controlSize(.mini)
            .labelsHidden()
            .accessibilityLabel(label)
    }
}

/// The menu button with a film's name, and films by group in the menu.
struct FilmMenu<Mark: View>: View {
    let films: [LoadedStock]
    /// The chosen one, ticked if the menu has it; nil if it isn't installed.
    let film: FilmStockProfile?
    let name: String
    /// What it is for.
    let title: String
    let choose: (String) -> Void
    @ViewBuilder let mark: (StockGroup) -> Mark

    var body: some View {
        Menu {
            ForEach(StockGroup.allCases, id: \.self) { group in
                let items = films.filter { StockGroup($0.profile) == group }
                if !items.isEmpty {
                    Section(group.title) {
                        ForEach(items, id: \.profile.id) { item in
                            Toggle(isOn: Binding(get: { item.profile.id == film?.id }, set: { if $0 { choose(item.profile.id) } })) {
                                Text(item.source.isUser ? "\(item.profile.name) ★" : item.profile.name)
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if let film { mark(StockGroup(film)) }
                Text(name)
                    .font(InspectorStyle.titleFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let film {
                    Text("ISO \(film.iso)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DarkroomTheme.secondaryText)
                        .fixedSize()
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DarkroomTheme.secondaryText)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel("\(title): \(name)")
    }
}

/// A section card: header (title, ↺ reset, optional switch, collapse chevron) and its rows.
struct InspectorSectionCard<Content: View>: View {
    @Bindable var model: DarkroomViewModel
    let section: InspectorSection
    /// The switch leaves the rows alone: Grain's is about the preview only, and Halation's Strength can also turn it on again.
    var isOn: Binding<Bool>? = nil
    var hasContent: Bool = true
    @ViewBuilder let content: () -> Content

    private var collapsed: Bool { model.isCollapsed(section) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if hasContent && !collapsed {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
            }
        }
        .inspectorCard()
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text(section.title)
                .font(InspectorStyle.titleFont)
            Spacer(minLength: 4)
            if section.isResettable {
                Button {
                    if section == .cutawayPatch {
                        model.resetCutawayPatch()
                    } else {
                        model.resetSection(section)
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help("Reset \(section.title)")
                .accessibilityLabel("Reset \(section.title)")
                .disabled(!section.isCutaway && model.activeFrameID == nil)
            }
            if let isOn { InspectorSwitch(label: section.title, isOn: isOn) }
            if hasContent {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { model.toggleCollapsed(section) }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help(collapsed ? "Expand" : "Collapse")
                .accessibilityLabel(collapsed ? "Expand \(section.title)" : "Collapse \(section.title)")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard hasContent else { return }
            withAnimation(.easeInOut(duration: 0.18)) { model.toggleCollapsed(section) }
        }
    }
}

/// Label on the left, a control (picker, segmented control, button) on the right.
struct InspectorRow<Control: View>: View {
    let label: String
    var controlWidth: CGFloat? = 150
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(InspectorStyle.labelFont)
                .lineLimit(1)
            Spacer(minLength: 6)
            control()
                .controlSize(.small)
                .buttonSizing(controlWidth == nil ? .automatic : .flexible)
                .frame(width: controlWidth)
        }
    }
}

/// A switch row inside a section ("EXIF chief-ray corner tilt").
struct InspectorToggleRow: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(label)
                .font(InspectorStyle.labelFont)
                .lineLimit(2)
            Spacer(minLength: 6)
            InspectorSwitch(label: label, isOn: $isOn)
        }
    }
}
