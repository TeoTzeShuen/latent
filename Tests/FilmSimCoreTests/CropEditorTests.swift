import CoreGraphics
import Foundation
import Testing
import simd
@testable import FilmSimCore

private let sw = 6000.0, sh = 4000.0

private func editor(_ crop: FrameCrop? = nil) -> CropEditor {
    CropEditor(entry: crop, sourceWidth: sw, sourceHeight: sh)
}

// MARK: - Steps and undo

@Test func eachActionIsOneUndoStep() {
    var e = editor()
    #expect(!e.canUndo && !e.hasChanges && e.result == nil)
    e.selectRatio(.fixed(3, 2))
    e.turn(clockwise: true)
    e.commitAngle(5)
    e.swapOrientation()
    #expect(e.undoSteps.count == 4 && e.hasChanges)
    // Undo walks back one step at a time to the start, redo forward again.
    let states = [e.crop]
    _ = states
    let step1 = e.undo()
    #expect(step1 && (e.crop.angle == 5 && e.crop.quarterTurns == 1))
    let step2 = e.undo()
    #expect(step2 && (e.crop.angle == 0 && e.crop.quarterTurns == 1))
    let step3 = e.undo()
    #expect(step3 && (e.crop.quarterTurns == 0 && e.crop.ratio == .fixed(3, 2)))
    let step4 = e.undo()
    #expect(step4 && (e.crop.isNoOp && !e.canUndo))
    let noMore = e.undo()
    #expect(!noMore)
    let step5 = e.redo()
    #expect(step5 && (e.crop.ratio == .fixed(3, 2)))
    #expect(e.canRedo)
    // A new step drops what was undone.
    e.commitAngle(-2)
    #expect(!e.canRedo)
}

@Test func aDragIsOneStepAndAClickIsNone() {
    var e = editor()
    e.beginDrag()
    e.endDrag()
    #expect(!e.canUndo, "a click without movement changes nothing")

    e.beginDrag()
    e.dragMove(dx: -0.1, dy: 0.05)
    e.dragMove(dx: -0.2, dy: 0.1)
    e.dragMove(dx: -0.3, dy: 0.1)
    e.endDrag()
    #expect(e.undoSteps.count == 1)
    let step6 = e.undo()
    #expect(step6)
    #expect(e.result == nil)
}

@Test func slidingTheAngleOutAndBackRestoresTheBox() {
    var e = editor()
    e.selectRatio(.fixed(3, 2))
    e.beginDrag()
    e.dragResize(handleX: 1, handleY: 1, dx: -0.1, dy: -0.1)
    e.endDrag()
    let box = e.box
    e.beginStep()
    for a in [3.0, 12.0, 30.0, 44.0, 20.0, 0.0] { e.setAngle(a) }
    e.endStep()
    #expect(e.crop.angle == 0)
    #expect(abs(e.box.width - box.width) < 1e-9 && abs(e.box.height - box.height) < 1e-9)
    #expect(abs(e.box.centerX - box.centerX) < 1e-9 && abs(e.box.centerY - box.centerY) < 1e-9)
}

@Test func doneWithNothingChangedStoresNothing() {
    var e = editor()
    #expect(!e.hasChanges)
    // Something done and undone again.
    e.selectRatio(.fixed(16, 9))
    #expect(e.hasChanges)
    e.undo()
    #expect(!e.hasChanges)
    // A drag that returns the full frame is no change from none.
    e.reset()
    #expect(!e.hasChanges && e.result == nil)
    // An existing crop that is left as it was is no change either.
    let stored = FrameCrop(angle: -3.4)
    var again = editor(stored)
    #expect(!again.hasChanges)
    again.commitAngle(-3.4)
    #expect(!again.hasChanges)
    again.commitAngle(-3.5)
    #expect(again.hasChanges)
    // A level photo with the whole frame as its box is full frame.
    var whole = editor()
    whole.beginDrag()
    whole.dragMove(dx: 0, dy: 0)
    whole.endDrag()
    #expect(whole.result == nil)
}

@Test func resetGoesToFullFrameAndCanBeUndone() {
    var e = editor(FrameCrop(quarterTurns: 1, angle: 7, rect: .init(centerX: 0.4, centerY: 0.5, width: 0.3, height: 0.3), ratio: .free))
    e.reset()
    #expect(e.result == nil && e.crop == FrameCrop())
    let step7 = e.undo()
    #expect(step7 && (e.crop.quarterTurns == 1 && e.crop.angle == 7))
}

@Test func swapIsOnlyForFixedRatiosThatAreNotSquare() {
    var e = editor()
    #expect(!e.canSwapOrientation)
    e.selectRatio(.free)
    #expect(!e.canSwapOrientation)
    e.selectRatio(.fixed(1, 1))
    #expect(!e.canSwapOrientation)
    e.selectRatio(.fixed(3, 2))
    #expect(e.canSwapOrientation)
    let before = e.box
    e.swapOrientation()
    #expect(e.crop.ratio == .fixed(2, 3) && e.box.height > e.box.width && before.width > before.height)
}

/// REVIEW.md A6-6: X keeps the box's size as far as the photo allows, and pressed twice it gives the box back.
@Test func swapKeepsTheSizeOfTheBox() {
    func area(_ r: FrameCrop.Rect) -> Double { r.width * r.height * sw * sw }
    func crop(_ x: Double, _ y: Double, _ width: Double, _ height: Double, angle: Double = 0) -> FrameCrop {
        FrameCrop(angle: angle, rect: .init(centerX: x, centerY: y, width: width / sw, height: height / sw), ratio: .fixed(3, 2))
    }
    // The reviewer's case: 1800 × 1200 became 2400 × 3600, then 5400 × 3600. Also near an edge, where it has to move, tilted,
    // and too large to stand up.
    let boxes = [crop(0.4, 0.4, 1800, 1200), crop(0.5, 0.15, 1800, 1200), crop(0.3, 0.6, 1800, 1200, angle: 20), crop(0.6, 0.5, 4500, 3000)]
    for (n, start) in boxes.enumerated() {
        var e = editor(start)
        let before = e.box
        #expect(before == start.rect)
        e.swapOrientation()
        #expect(e.crop.ratio == .fixed(2, 3))
        #expect(e.crop.fits(e.box, sourceWidth: sw, sourceHeight: sh, tolerance: 1e-6))
        if n < 3 {
            #expect(abs(area(e.box) - area(before)) < 1)
        } else {
            #expect(abs(e.box.height * sw - sh) < 1e-6)
        }
        if n != 1 { #expect(abs(e.box.centerX - before.centerX) < 1e-9) }
        e.swapOrientation()
        #expect(e.crop == start && e.box == before)
        e.swapOrientation()
        e.undo()
        #expect(e.crop == start)
        // After another change it is the new box that turns.
        e.swapOrientation()
        e.beginDrag()
        e.dragResize(handleX: 1, handleY: 1, dx: -0.02, dy: -0.03)
        e.endDrag()
        let resized = e.box
        e.swapOrientation()
        #expect(abs(area(e.box) - area(resized)) < 1)
    }
}

@Test func choosingRatiosFollowsTheSpec() {
    var e = editor()
    e.selectRatio(.fixed(65, 24))
    #expect(abs(e.box.width / e.box.height - 65.0 / 24) < 1e-9)
    // Original goes back to the full frame, centred.
    e.selectRatio(.original)
    #expect(e.result == nil)
    // Free keeps the box.
    e.selectRatio(.fixed(4, 3))
    let box = e.box
    e.selectRatio(.free)
    #expect(e.box == box)
}

@Test func ninetyDegreeTurnsCarryTheBoxAndTheRatio() {
    var e = editor()
    e.selectRatio(.fixed(3, 2))
    let box = e.box
    e.turn(clockwise: true)
    #expect(e.crop.quarterTurns == 1 && e.crop.ratio == .fixed(2, 3))
    #expect(abs(e.box.width - box.height) < 1e-9 && abs(e.box.height - box.width) < 1e-9)
    e.turn(clockwise: false)
    #expect(e.crop.quarterTurns == 0 && e.box == box)
    for _ in 0..<4 { e.turn(clockwise: true) }
    #expect(e.crop.quarterTurns == 0 && e.crop.ratio == .fixed(3, 2))
}

@Test func totalRotationIsTurnsPlusAngle() {
    var e = editor()
    e.turn(clockwise: true)
    e.commitAngle(-12.5)
    #expect(e.totalDegrees == 77.5)
}

@Test func resultNeverReachesOutsideThePhotoWhileDragging() {
    var e = editor()
    e.commitAngle(25)
    e.selectRatio(.fixed(3, 2))
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<300 {
        e.beginDrag()
        switch Int.random(in: 0..<3, using: &rng) {
        case 0: e.dragMove(dx: Double.random(in: -1...1, using: &rng), dy: Double.random(in: -1...1, using: &rng))
        case 1: e.dragResize(handleX: Int.random(in: -1...1, using: &rng), handleY: Int.random(in: -1...1, using: &rng),
                             dx: Double.random(in: -1...1, using: &rng), dy: Double.random(in: -1...1, using: &rng))
        default: e.dragRotate(to: Double.random(in: -60...60, using: &rng))
        }
        e.endDrag()
        #expect(e.crop.fits(e.box, sourceWidth: sw, sourceHeight: sh, tolerance: 1e-6))
    }
}

// MARK: - Hit testing

@Test func hitTestFindsHandlesInsideAndOutside() {
    let center = SIMD2(400.0, 300.0), half = SIMD2(200.0, 100.0)
    func hit(_ x: Double, _ y: Double) -> CropHit { CropHitTest.hit(point: SIMD2(x, y), center: center, halfSize: half) }
    #expect(hit(400, 300) == .inside)
    #expect(hit(250, 250) == .inside)
    #expect(hit(100, 100) == .outside)
    #expect(hit(600, 300) == .handle(x: 1, y: 0))      // right edge
    #expect(hit(590, 300) == .handle(x: 1, y: 0))      // within 18 pt inside the edge
    #expect(hit(610, 300) == .handle(x: 1, y: 0))      // and outside it
    #expect(hit(200, 300) == .handle(x: -1, y: 0))
    #expect(hit(400, 200) == .handle(x: 0, y: -1))     // top edge
    #expect(hit(400, 400) == .handle(x: 0, y: 1))
    #expect(hit(200, 200) == .handle(x: -1, y: -1))    // corners
    #expect(hit(605, 405) == .handle(x: 1, y: 1))
    #expect(hit(215, 395) == .handle(x: -1, y: 1))
    #expect(hit(625, 300) == .outside)                 // 25 pt past the edge
    #expect(hit(400, 330) == .inside)
    // Along an edge beyond its end by more than the margin is outside.
    #expect(hit(600, 150) == .outside)
}

// MARK: - Canvas geometry

@Test func screenMapPutsTheBoxWhereTheRotatedPhotoIs() {
    let frame = CropMapping.rotatedFrame(sourceWidth: sw, sourceHeight: sh, degrees: 0)
    #expect(frame.boxWidth == sw && frame.boxHeight == sh && frame.outputSize.width == 6000)
    let map = CropScreenMap(canvasSize: CGSize(width: 1000, height: 800), insets: .init(top: 50, left: 50, bottom: 50, right: 50), frame: frame)
    // The 6000 x 4000 photo fits 900 wide: 0.15 pt per pixel.
    #expect(abs(map.scale - 0.15) < 1e-9)
    let full = map.boxGeometry(.init(centerX: 0.5, centerY: 0.5, width: 1, height: 4.0 / 6))
    #expect(abs(full.center.x - 500) < 1e-6 && abs(full.center.y - 400) < 1e-6)
    #expect(abs(full.halfSize.x - 450) < 1e-6 && abs(full.halfSize.y - 300) < 1e-6)
    // Screen and source positions are each other's inverse, at any turn.
    for degrees in [0.0, 12.5, -30, 90, 135, 200] {
        let rotated = CropScreenMap(
            canvasSize: CGSize(width: 1000, height: 800), insets: .init(top: 50, left: 50, bottom: 50, right: 50),
            frame: .rotatedFrame(sourceWidth: sw, sourceHeight: sh, degrees: degrees)
        )
        let p = SIMD2(1234.0, 3210.0)
        let back = rotated.sourcePixel(ofScreenPoint: rotated.screenPoint(ofSourcePixel: p))
        #expect(simd_length(back - p) < 1e-6, "degrees \(degrees)")
        #expect(rotated.isOnPhoto(screenPoint: rotated.screenPoint(ofSourcePixel: p)))
        #expect(!rotated.isOnPhoto(screenPoint: rotated.screenPoint(ofSourcePixel: SIMD2(-50, 100))))
    }
    // A point turned clockwise by 90°: the photo's top-left corner is at the top right.
    let turned = CropScreenMap(
        canvasSize: CGSize(width: 1000, height: 1000), insets: .init(), frame: .rotatedFrame(sourceWidth: sw, sourceHeight: sh, degrees: 90)
    )
    let corner = turned.screenPoint(ofSourcePixel: SIMD2(0, 0))
    let other = turned.screenPoint(ofSourcePixel: SIMD2(sw, sh))
    #expect(corner.x > other.x && corner.y < other.y)
}

// MARK: - Tilt to Horizon

@Test func horizonLineAngleBecomesACorrection() {
    func line(_ degrees: Double) -> HorizonLine {
        let r = degrees * .pi / 180
        return HorizonLine(a: SIMD2(100, 100), b: SIMD2(100 + 400 * cos(r), 100 + 400 * sin(r)))
    }
    #expect(abs(line(3).tilt - 3) < 1e-9 && abs(line(3).correction + 3) < 1e-9 && !line(3).levelsToVertical)
    #expect(abs(line(-3).correction - 3) < 1e-9)
    #expect(abs(line(44).correction + 44) < 1e-9 && !line(44).levelsToVertical)
    // Steeper than 45°: level to vertical, so 46° is 44° short of vertical, the other way.
    #expect(line(46).levelsToVertical && abs(line(46).correction - 44) < 1e-9)
    #expect(line(-46).levelsToVertical && abs(line(-46).correction + 44) < 1e-9)
    #expect(line(90).levelsToVertical && abs(line(90).correction) < 1e-9)
    #expect(abs(line(93).correction + 3) < 1e-9)
    // The ring order doesn't matter.
    let flipped = HorizonLine(a: line(3).b, b: line(3).a)
    #expect(abs(flipped.correction - line(3).correction) < 1e-9)
}

@Test func levelWithTheLineGivesAnAngleWithinATenthOfADegree() {
    // A photo with a horizon that descends 3.4° to the right, drawn as a line on screen.
    let r = 3.4 * Double.pi / 180
    let line = HorizonLine(a: SIMD2(200, 400), b: SIMD2(200 + 600 * cos(r), 400 + 600 * sin(r)))
    var e = editor()
    e.level(lineAngle: line.degrees)
    #expect(abs(e.crop.angle + 3.4) < 0.1 + 1e-9)
    // Again on the tilted photo, for a line left 1.2° after that: the correction is added.
    e.level(lineAngle: 1.2)
    #expect(abs(e.crop.angle + 4.6) < 0.1 + 1e-9)
    #expect(e.undoSteps.count == 2)
    #expect(e.crop.fits(e.box, sourceWidth: sw, sourceHeight: sh))
}

@Test func ringsStayOnThePhotoAndApart() {
    let frame = CropMapping.rotatedFrame(sourceWidth: sw, sourceHeight: sh, degrees: 20)
    let map = CropScreenMap(canvasSize: CGSize(width: 1000, height: 800), insets: .init(), frame: frame)
    var line = HorizonLine(map: map)
    #expect(map.isOnPhoto(screenPoint: line.a) && map.isOnPhoto(screenPoint: line.b))
    #expect(abs(line.a.y - line.b.y) < 1e-9 && line.a.x < line.b.x)
    let onPhoto = { (p: SIMD2<Double>) in map.isOnPhoto(screenPoint: p) }
    // Dragging a ring off the canvas stops it at the photo's edge.
    line.moveRing(.ringA, to: SIMD2(-500, -500), isOnPhoto: onPhoto)
    #expect(onPhoto(line.a))
    // It can't come closer than 40 pt to the other ring.
    line.moveRing(.ringA, to: line.b + SIMD2(10, 0), isOnPhoto: onPhoto)
    #expect(simd_length(line.a - line.b) >= HorizonLine.minRingDistance - 1e-6)
    // Moving the whole line keeps both rings on the photo and keeps its angle.
    var moving = HorizonLine(map: map)
    let start = moving
    moving.move(by: SIMD2(5000, 5000), from: start, isOnPhoto: onPhoto)
    #expect(onPhoto(moving.a) && onPhoto(moving.b))
    #expect(abs(moving.degrees - start.degrees) < 1e-9)
    // Grabbing: a ring, else the line anywhere along it, else nothing.
    let h = HorizonLine(a: SIMD2(100, 100), b: SIMD2(500, 100))
    #expect(h.grab(at: SIMD2(110, 105)) == .ringA && h.grab(at: SIMD2(495, 95)) == .ringB)
    #expect(h.grab(at: SIMD2(300, 108)) == .line && h.grab(at: SIMD2(800, 100)) == .line)
    #expect(h.grab(at: SIMD2(300, 140)) == nil)
}

@Test func typedRatioKeepsTheOrderItWasTypedIn() {
    var editor = CropEditor(entry: nil, sourceWidth: 4000, sourceHeight: 3000)
    // Typing 4 over 7:6, then 5: the first number must not trade places with the second.
    editor.selectRatio(.fixed(4, 6), asWritten: true)
    #expect(editor.crop.ratio == .fixed(4, 6))
    editor.selectRatio(.fixed(4, 5), asWritten: true)
    #expect(editor.crop.ratio == .fixed(4, 5))
    #expect(abs(editor.box.width / editor.box.height - 0.8) < 1e-9)
    // A preset still takes the box's orientation, here portrait.
    editor.selectRatio(.fixed(3, 2))
    #expect(editor.crop.ratio == .fixed(2, 3))
}

@Test func levelAnimationTakesTheShortWay() {
    var editor = CropEditor(entry: nil, sourceWidth: 4000, sourceHeight: 3000)
    editor.commitAngle(-44)
    let from = editor.totalDegrees
    editor.level(lineAngle: 3)
    #expect(editor.crop.quarterTurns == 3 && abs(editor.crop.angle - 43) < 1e-9)
    let to = CropEditor.nearestDegrees(from: from, to: editor.totalDegrees)
    #expect(abs(to - from + 3) < 1e-9)
}
