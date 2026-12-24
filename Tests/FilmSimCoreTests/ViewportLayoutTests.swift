import CoreGraphics
import simd
import Testing

@testable import FilmSimCore

private func near(_ a: CGFloat, _ b: CGFloat, _ tol: CGFloat = 0.01) -> Bool { abs(a - b) <= tol }

/// What `DisplayBlit.metal` samples at a canvas point, for a given shader zoom and pan.
private func shaderUV(_ point: CGPoint, canvas: CGSize, image: CGSize, zoom: Float, pan: SIMD2<Float>) -> SIMD2<Float> {
    let vpAspect = Float(canvas.width / canvas.height)
    let imgAspect = Float(image.width / image.height)
    let fit = imgAspect > vpAspect ? SIMD2<Float>(1, vpAspect / imgAspect) : SIMD2<Float>(imgAspect / vpAspect, 1)
    let uv = SIMD2<Float>(Float(point.x / canvas.width), Float(point.y / canvas.height))
    return (uv - 0.5) / (fit * max(zoom, 0.1)) + 0.5 - pan
}

private let canvas = CGSize(width: 1400, height: 900)
private let panels = ViewportLayout.Insets(top: 60, left: 240, bottom: 110, right: 300)

@Test func viewportWithoutInsetsMatchesTheOldMapping() {
    let layout = ViewportLayout(canvasSize: canvas, insets: .init(), imageSize: CGSize(width: 4024, height: 3016),
                                zoom: 2.5, pan: SIMD2(0.12, -0.2))
    let shader = layout.shaderTransform
    #expect(abs(shader.zoom - 2.5) < 1e-4)
    #expect(simd_length(shader.pan - SIMD2(0.12, -0.2)) < 1e-4)
}

@Test func fitCentresThePhotoInTheClearArea() {
    for image in [CGSize(width: 4000, height: 3000), CGSize(width: 3000, height: 4000), CGSize(width: 6000, height: 1000)] {
        let layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: image, zoom: 1, pan: .zero)
        let frame = layout.imageFrame, area = layout.clearArea
        #expect(near(frame.midX, area.midX) && near(frame.midY, area.midY))
        #expect(area.insetBy(dx: -0.01, dy: -0.01).contains(frame))
        #expect(near(frame.width, area.width) || near(frame.height, area.height))
    }
}

@Test func clicksAndShaderAgree() throws {
    for zoom: Float in [1, 3, 12] {
        let image = CGSize(width: 4024, height: 3016)
        let layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: image, zoom: zoom, pan: SIMD2(0.05, -0.08))
        let shader = layout.shaderTransform
        let uv = SIMD2<Float>(0.47, 0.55)
        let point = layout.canvasPoint(for: uv)
        #expect(simd_length(try #require(layout.imagePosition(at: point)) - uv) < 1e-4)
        #expect(simd_length(shaderUV(point, canvas: canvas, image: image, zoom: shader.zoom, pan: shader.pan) - uv) < 1e-4)
    }
}

@Test func draggingMovesThePhotoWithThePointer() {
    var layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: CGSize(width: 4024, height: 3016),
                                zoom: 4, pan: .zero)
    let before = layout.imageFrame
    layout.pan = layout.pan(draggedBy: CGSize(width: 40, height: -25))
    #expect(near(layout.imageFrame.minX - before.minX, 40) && near(layout.imageFrame.minY - before.minY, -25))
    layout.pan = layout.pan(draggedBy: CGSize(width: 1e6, height: -1e6))
    #expect(layout.pan == SIMD2(0.5, -0.5))
}

@Test func splitMovesWithThePhoto() {
    var layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: CGSize(width: 3, height: 2), zoom: 1, pan: .zero)
    for (zoom, pan) in [(1, .zero), (3, SIMD2(0.1, 0)), (6, SIMD2(-0.3, 0.2))] as [(CGFloat, SIMD2<Float>)] {
        layout.zoom = zoom
        layout.pan = pan
        #expect(near(layout.canvasX(ofSplit: 0.3), layout.canvasPoint(for: SIMD2(0.3, 0.5)).x))
    }
}

@Test func splitDragStopsAtTheVisiblePhoto() {
    // Fit, portrait photo: the clear area is wider than the photo, so the photo's edges are the limit.
    var layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: CGSize(width: 2, height: 3), zoom: 1, pan: .zero)
    #expect(abs(layout.splitX(draggedTo: 0)) < 1e-4 && abs(layout.splitX(draggedTo: 5000) - 1) < 1e-4)
    let middle = layout.imageFrame.midX + 20
    #expect(near(layout.canvasX(ofSplit: layout.splitX(draggedTo: middle)), middle))
    // Zoomed in, the photo runs under the panels, so the panels are the limit.
    layout.zoom = 8
    #expect(near(layout.canvasX(ofSplit: layout.splitX(draggedTo: 0)), panels.left))
}

@Test func splitTurnedOnOffScreenStartsInView() {
    let layout = ViewportLayout(canvasSize: canvas, insets: panels, imageSize: CGSize(width: 3, height: 2), zoom: 6, pan: SIMD2(0.4, 0))
    #expect(!(layout.clearArea.minX...layout.clearArea.maxX).contains(layout.canvasX(ofSplit: 0.5)))
    #expect(near(layout.canvasX(ofSplit: layout.splitXInView(0.5)), layout.clearArea.midX))
    let visible = layout.splitX(draggedTo: 600)
    #expect(layout.splitXInView(visible) == visible)
}

@Test func tinyCanvasDoesNotDivideByZero() {
    let layout = ViewportLayout(canvasSize: CGSize(width: 100, height: 50), insets: panels,
                                imageSize: CGSize(width: 3, height: 2), zoom: 1, pan: .zero)
    let shader = layout.shaderTransform
    #expect(shader.zoom.isFinite && shader.pan.x.isFinite && shader.pan.y.isFinite)
}

@Test func borderWidthFollowsTheShorterSideWithinItsLimits() {
    #expect(ViewportLayout.borderWidth(freeArea: CGSize(width: 900, height: 700)) == 35)
    #expect(ViewportLayout.borderWidth(freeArea: CGSize(width: 610, height: 900)) == 31)  // 30.5, whole points
    #expect(ViewportLayout.borderWidth(freeArea: CGSize(width: 200, height: 100)) == 16)
    #expect(ViewportLayout.borderWidth(freeArea: .zero) == 16)
    #expect(ViewportLayout.borderWidth(freeArea: CGSize(width: 5000, height: 3000)) == 60)
}
