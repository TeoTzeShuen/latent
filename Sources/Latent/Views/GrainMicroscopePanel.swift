import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Grain Microscope Panel

struct GrainMicroscopePanel: View {
    @Bindable var model: DarkroomViewModel

    private var pitchUmPerPx: Float {
        (model.microscopeFovMm * 1000.0) / 512.0
    }

    private var scaleBarUm: Float {
        model.microscopeFovMm <= 0.45 ? 50.0 : 100.0
    }

    private var scaleBarFraction: CGFloat {
        CGFloat(min(0.6, scaleBarUm / max(model.microscopeFovMm * 1000.0, 1.0)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Grain Microscope", systemImage: "scope")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DarkroomTheme.amber)
                    .textCase(.uppercase)
                Spacer()
                if model.isRenderingMicroscope {
                    ProgressView().controlSize(.mini)
                }
                Button {
                    model.open3DMicroscope()
                } label: {
                    Label("3D", systemImage: "cube.transparent")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(model.is3DMicroscopeOpen ? DarkroomTheme.amber : Color.white.opacity(0.14))
                .foregroundStyle(model.is3DMicroscopeOpen ? .black : .primary)
                .help("Open 3D Emulsion Cutaway Window")
                Button {
                    model.microscopeEnabled = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderless)
            }

            ZStack(alignment: .bottomLeading) {
                MetalViewportRepresentable(
                    context: model.metalContext,
                    afterTexture: model.microscopeTexture,
                    beforeTexture: nil,
                    transform: ViewportTransform(),
                    compareMode: .after,
                    nearestFilter: false,
                    interactionEnabled: false
                )
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(DarkroomTheme.amber.opacity(0.35), lineWidth: 1)
                )

                // Physical micron scale bar + live 3D cutaway patch border overlay
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        if model.is3DMicroscopeOpen {
                            let rect = model.microscope3DRectIn2D
                            let boxW = max(6.0, rect.width * geo.size.width)
                            let boxH = max(6.0, rect.height * geo.size.height)
                            let boxX = rect.origin.x * geo.size.width
                            let boxY = rect.origin.y * geo.size.height
                            let labelAbove = boxY >= 20.0

                            // Crisp double-stroked optical border around the exact 3D micro-patch
                            Rectangle()
                                .stroke(Color.black.opacity(0.75), lineWidth: 3.0)
                                .frame(width: boxW, height: boxH)
                                .overlay(
                                    Rectangle()
                                        .stroke(DarkroomTheme.amber, lineWidth: 1.5)
                                )
                                .position(x: boxX + boxW * 0.5, y: boxY + boxH * 0.5)

                            Text(String(format: "3D %.0f µm", model.microscope3DFovUm))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1.5)
                                .background(DarkroomTheme.amber, in: RoundedRectangle(cornerRadius: 3))
                                .shadow(color: .black.opacity(0.65), radius: 2)
                                .position(
                                    x: min(max(boxX + boxW * 0.5, 34.0), geo.size.width - 34.0),
                                    y: labelAbove ? (boxY - 10.0) : (boxY + boxH + 10.0)
                                )
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(Int(scaleBarUm)) µm")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .shadow(color: .black, radius: 2)
                            Rectangle()
                                .fill(DarkroomTheme.amber)
                                .frame(width: max(24, geo.size.width * scaleBarFraction), height: 2.5)
                                .shadow(color: .black, radius: 2)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                }
                .allowsHitTesting(false)
            }
            .aspectRatio(1, contentMode: .fit)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Field of View")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f mm • %.2f µm/px", model.microscopeFovMm, pitchUmPerPx))
                        .font(.system(size: 11, design: .monospaced))
                }
                Slider(value: $model.microscopeFovMm, in: 0.15...0.80, step: 0.01)
                    .tint(DarkroomTheme.amber)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Film Position")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "X %.1f%%  Y %.1f%%", model.microscopeCenter.x * 100, model.microscopeCenter.y * 100))
                        .font(.system(size: 11, design: .monospaced))
                }
                if let m = model.microscopeMetrics {
                    HStack {
                        Text("Patch Crystals")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(DarkroomViewModel.formatCrystals(m.simulatedCrystals)) • \(DarkroomViewModel.formatMs(m.gpuMilliseconds))")
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            .padding(10)
            .background(DarkroomTheme.cardBg, in: RoundedRectangle(cornerRadius: 8))

            Text("Click or drag anywhere on the frame to move the optical reticle. Hold Option to pan while zoomed.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(14)
        .background(DarkroomTheme.panelBg)
    }
}
