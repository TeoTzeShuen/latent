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
        case .colorNegative: self = (stock.hasRemjet == true) ? .cinema : .colorNegative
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
}

/// A section card: header (title, ↺ reset, optional switch, collapse chevron) and its rows.
struct InspectorSectionCard<Content: View>: View {
    @Bindable var model: DarkroomViewModel
    let section: InspectorSection
    var isOn: Binding<Bool>? = nil
    /// When the switch is off, dim and disable the rows (Halation). Grain's switch is preview-only, so it keeps them live.
    var switchDisablesContent: Bool = true
    var hasContent: Bool = true
    @ViewBuilder let content: () -> Content

    private var collapsed: Bool { model.isCollapsed(section) }
    private var contentDisabled: Bool { switchDisablesContent && !(isOn?.wrappedValue ?? true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if hasContent && !collapsed {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
                .disabled(contentDisabled)
                .opacity(contentDisabled ? 0.45 : 1.0)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        // A plain fill: the inspector itself is glass, and glass should not sit on glass. Darkening rather than
        // lightening keeps small text readable when a bright photo shows through.
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text(section.title)
                .font(.system(size: 12.5, weight: .semibold))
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
            if let isOn {
                Toggle("", isOn: isOn)
                    .toggleStyle(.switch)
                    .tint(DarkroomTheme.amber)
                    .controlSize(.mini)
                    .labelsHidden()
                    .accessibilityLabel(section.title)
            }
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
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .tint(DarkroomTheme.amber)
                .controlSize(.mini)
                .labelsHidden()
                .accessibilityLabel(label)
        }
    }
}
