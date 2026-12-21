import AppKit
import FilmSimCore
import SwiftUI

// MARK: - Grain Microscope Panel

/// Floating panel over the top right of the canvas: the live sub-micron crystal view at the reticle.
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
        VStack(alignment: .leading, spacing: 9) {
            header
            microscopeImage
            SliderRow(
                label: "Field of View",
                valueText: String(format: "%.2f mm · %.2f µm/px", model.microscopeFovMm, pitchUmPerPx),
                value: $model.microscopeFovMm,
                range: 0.15...0.80,
                step: 0.01,
                defaultValue: 0.35
            )
            HStack {
                Text(String(format: "X %.1f%%  Y %.1f%%", model.microscopeCenter.x * 100, model.microscopeCenter.y * 100))
                Spacer()
                if let m = model.microscopeMetrics {
                    Text("\(DarkroomViewModel.formatCrystals(m.simulatedCrystals)) · \(DarkroomViewModel.formatMs(m.gpuMilliseconds))")
                }
            }
            .font(.system(size: 10.5))
            .monospacedDigit()
            .foregroundStyle(DarkroomTheme.secondaryText)

            Text("Click or drag on the photo to move the reticle. Hold Option to pan while zoomed.")
                .font(.system(size: 10.5))
                .foregroundStyle(DarkroomTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .floatingBackground(RoundedRectangle(cornerRadius: 22))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Grain Microscope")
                .font(.system(size: 12.5, weight: .semibold))
            if model.isRenderingMicroscope {
                ProgressView().controlSize(.mini)
            }
            Spacer()
            Button {
                if model.is3DMicroscopeOpen {
                    model.close3DMicroscope()
                } else {
                    model.open3DMicroscope()
                }
            } label: {
                Text("3D")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .foregroundStyle(model.is3DMicroscopeOpen ? Color.black.opacity(0.85) : Color.primary)
                    .background(
                        Capsule().fill(model.is3DMicroscopeOpen ? DarkroomTheme.amber : Color.white.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
            .help(model.is3DMicroscopeOpen ? "Close the 3D Emulsion Cutaway" : "Open the 3D Emulsion Cutaway")
            .accessibilityLabel("3D Emulsion Cutaway")

            Button {
                model.microscopeEnabled = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help("Close the Grain Microscope (M)")
            .accessibilityLabel("Close Grain Microscope")
        }
    }

    private var microscopeImage: some View {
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
            .clipShape(RoundedRectangle(cornerRadius: 12))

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
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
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
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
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
    }
}
