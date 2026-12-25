import Foundation
import Metal
import simd

/// GPU-side 3D crystal instance matching `Crystal3DInstance` in `Microscope3D.metal` (48 bytes).
public struct Crystal3DInstance: Sendable {
    public var posAndRadius: SIMD4<Float>
    public var rotQuat: SIMD4<Float>
    public var channel: UInt32
    public var sublayer: UInt32
    public var developed: UInt32
    public var mass: Float
}

/// Vertex matching `CrystalMeshVertex` in `Microscope3D.metal` (32 bytes).
public struct Microscope3DCrystalVertex: Sendable {
    public var pos: SIMD4<Float>
    public var normal: SIMD4<Float>

    public init(pos: SIMD4<Float>, normal: SIMD4<Float>) {
        self.pos = pos
        self.normal = normal
    }
}

/// Vertex matching `SlabVertex` in `Microscope3D.metal` (48 bytes).
public struct Microscope3DSlabVertex: Sendable {
    public var pos: SIMD4<Float>
    public var normal: SIMD4<Float>
    public var color: SIMD4<Float>

    public init(pos: SIMD4<Float>, normal: SIMD4<Float>, color: SIMD4<Float>) {
        self.pos = pos
        self.normal = normal
        self.color = color
    }
}

/// Vertex matching `LineVertex` in `Microscope3D.metal` (32 bytes).
public struct Microscope3DLineVertex: Sendable {
    public var posAndPhase: SIMD4<Float>
    public var color: SIMD4<Float>

    public init(posAndPhase: SIMD4<Float>, color: SIMD4<Float>) {
        self.posAndPhase = posAndPhase
        self.color = color
    }
}

/// Uniform block matching `Scene3DUniforms` in `Microscope3D.metal`.
public struct Microscope3DSceneUniforms: Sendable {
    public var viewProj: simd_float4x4
    public var cameraPos: SIMD4<Float>
    public var cameraRight: SIMD4<Float>
    public var cameraUp: SIMD4<Float>
    public var layerMinY: SIMD4<Float>
    public var layerMaxY: SIMD4<Float>
    public var backingY: SIMD4<Float>
    public var halation: SIMD4<Float>
    public var fovUm: Float
    public var crystalScale: Float
    public var cloudOpacity: Float
    public var isBW: UInt32
    public var stage: UInt32
    public var showUndeveloped: UInt32
    public var hasRemjet: UInt32
    public var rayGridRes: UInt32
    /// `GrainHabit.gpuCode` (0 = tabular, 1 = cubic, 2 = octahedral).
    public var grainHabit: UInt32
    public var isReversal: UInt32

    public init(
        viewProj: simd_float4x4,
        cameraPos: SIMD4<Float>,
        cameraRight: SIMD4<Float>,
        cameraUp: SIMD4<Float>,
        layerMinY: SIMD4<Float>,
        layerMaxY: SIMD4<Float>,
        backingY: SIMD4<Float>,
        halation: SIMD4<Float>,
        fovUm: Float,
        crystalScale: Float,
        cloudOpacity: Float,
        isBW: UInt32,
        stage: UInt32,
        showUndeveloped: UInt32,
        hasRemjet: UInt32,
        rayGridRes: UInt32,
        grainHabit: UInt32,
        isReversal: UInt32 = 0
    ) {
        self.viewProj = viewProj
        self.cameraPos = cameraPos
        self.cameraRight = cameraRight
        self.cameraUp = cameraUp
        self.layerMinY = layerMinY
        self.layerMaxY = layerMaxY
        self.backingY = backingY
        self.halation = halation
        self.fovUm = fovUm
        self.crystalScale = crystalScale
        self.cloudOpacity = cloudOpacity
        self.isBW = isBW
        self.stage = stage
        self.showUndeveloped = showUndeveloped
        self.hasRemjet = hasRemjet
        self.rayGridRes = rayGridRes
        self.grainHabit = grainHabit
        self.isReversal = isReversal
    }
}

/// Vertical stack coordinates (in µm) for the 3D cutaway emulsion, base, and backing layers.
public struct Microscope3DLayerLayout: Sendable, Equatable {
    public var backMinY: Float
    public var backMaxY: Float
    public var baseMinY: Float
    public var baseMaxY: Float
    public var redMinY: Float
    public var redMaxY: Float
    public var greenMinY: Float
    public var greenMaxY: Float
    public var yFilterMinY: Float
    public var yFilterMaxY: Float
    public var blueMinY: Float
    public var blueMaxY: Float
    public var totalTopY: Float
    public var totalBottomY: Float

    public static func compute(isBW: Bool, explode: Float, fovUm: Float) -> Microscope3DLayerLayout {
        // Keep a tiny 0.08 um physical clearance even at 0% explode so adjacent slab faces
        // (especially Carbon Remjet top vs Celluloid Base bottom) are never coplanar / Z-fighting.
        let minSep: Float = 0.08
        let gap = minSep + explode * max(fovUm * 0.14, 4.2)
        let backH: Float = 2.0
        let baseH: Float = 7.4

        if isBW {
            let emulH: Float = 12.0
            let backMin: Float = 0.0
            let backMax = backMin + backH
            let baseMin = backMax + gap
            let baseMax = baseMin + baseH
            let emulMin = baseMax + gap
            let emulMax = emulMin + emulH
            let center = 0.5 * (backMin + emulMax)

            return Microscope3DLayerLayout(
                backMinY: backMin - center, backMaxY: backMax - center,
                baseMinY: baseMin - center, baseMaxY: baseMax - center,
                redMinY: emulMin - center, redMaxY: emulMax - center,
                greenMinY: emulMin - center, greenMaxY: emulMax - center,
                yFilterMinY: emulMax - center, yFilterMaxY: emulMax - center,
                blueMinY: emulMin - center, blueMaxY: emulMax - center,
                totalTopY: emulMax - center, totalBottomY: backMin - center
            )
        } else {
            let layerH: Float = 4.6
            let yFiltH: Float = 0.7
            let backMin: Float = 0.0
            let backMax = backMin + backH
            let baseMin = backMax + gap
            let baseMax = baseMin + baseH
            let redMin = baseMax + gap
            let redMax = redMin + layerH
            let greenMin = redMax + gap
            let greenMax = greenMin + layerH
            let yFiltMin = greenMax + gap * 0.55
            let yFiltMax = yFiltMin + yFiltH
            let blueMin = yFiltMax + gap * 0.55
            let blueMax = blueMin + layerH
            let center = 0.5 * (backMin + blueMax)

            return Microscope3DLayerLayout(
                backMinY: backMin - center, backMaxY: backMax - center,
                baseMinY: baseMin - center, baseMaxY: baseMax - center,
                redMinY: redMin - center, redMaxY: redMax - center,
                greenMinY: greenMin - center, greenMaxY: greenMax - center,
                yFilterMinY: yFiltMin - center, yFilterMaxY: yFiltMax - center,
                blueMinY: blueMin - center, blueMaxY: blueMax - center,
                totalTopY: blueMax - center, totalBottomY: backMin - center
            )
        }
    }
}

public struct Microscope3DSlabGeometry: Sendable {
    public let opaqueBack: [Microscope3DSlabVertex]
    public let translucent: [Microscope3DSlabVertex]
    public let edges: [Microscope3DLineVertex]
}

/// Backing classification for the 3D cutaway, determined solely from the film stock profile (never the Halation slider).
public enum Microscope3DBacking: Equatable, Sendable {
    case blackAndWhite
    case carbonRemjet
    case remjetRemoved
    case noAntiHalationLayer
    case antiHalationDye

    public init(_ stock: FilmStockProfile) {
        if stock.kind == .bwNegative {
            self = .blackAndWhite
        } else if stock.resolvedHasRemjet {
            self = .carbonRemjet
        } else if stock.remjetRemoved == true {
            self = .remjetRemoved
        } else if stock.optics.halationStrength[0] > 0.12 {
            self = .noAntiHalationLayer
        } else {
            self = .antiHalationDye
        }
    }

    public var calloutTitle: String {
        switch self {
        case .blackAndWhite: return " Anti-Halation Coat "
        case .carbonRemjet: return " Carbon Remjet Coat "
        case .remjetRemoved: return " Remjet Removed (Halation) "
        case .noAntiHalationLayer: return " No Anti-Halation Layer "
        case .antiHalationDye: return " Anti-Halation Backing "
        }
    }

    public var rowText: String {
        switch self {
        case .blackAndWhite: return "Anti-halation dye"
        case .carbonRemjet: return "Carbon remjet"
        case .remjetRemoved: return "Remjet removed"
        case .noAntiHalationLayer: return "No anti-halation layer"
        case .antiHalationDye: return "Anti-halation dye"
        }
    }

    public var isTranslucent: Bool {
        switch self {
        case .remjetRemoved, .noAntiHalationLayer: return true
        case .blackAndWhite, .carbonRemjet, .antiHalationDye: return false
        }
    }

    public var slabColor: SIMD4<Float> {
        switch self {
        case .carbonRemjet: return SIMD4<Float>(0.11, 0.115, 0.125, 1.0)
        case .remjetRemoved, .noAntiHalationLayer: return SIMD4<Float>(0.34, 0.16, 0.12, 0.14)
        case .blackAndWhite, .antiHalationDye: return SIMD4<Float>(0.22, 0.20, 0.20, 1.0)
        }
    }

    public var edgeColor: SIMD4<Float> {
        switch self {
        case .carbonRemjet: return SIMD4<Float>(0.42, 0.44, 0.48, 0.72)
        case .remjetRemoved, .noAntiHalationLayer: return SIMD4<Float>(0.96, 0.42, 0.25, 0.65)
        case .blackAndWhite, .antiHalationDye: return SIMD4<Float>(0.50, 0.48, 0.48, 0.65)
        }
    }
}

/// Shared pure-Metal geometry, attachment, and projection helpers for the 3D Emulsion Cutaway.
public enum Microscope3DGeometry {
    /// Crystal shapes in `buildCrystalMeshAtlas()`, in slot order. `m3d_crystal_vert` picks a slot per crystal:
    /// tabular stocks mix hexagon / truncated triangle / triangle, cubic and octahedral stocks use one shape.
    public enum CrystalShape: Int, CaseIterable, Sendable {
        case hexagon = 0
        case truncatedTriangle = 1
        case triangle = 2
        case cube = 3
        case octahedron = 4
    }

    /// Vertices per atlas slot (`M3D_CRYSTAL_VERTS_PER_SHAPE` in `Microscope3D.metal`).
    /// Shapes with fewer vertices are padded with degenerate triangles, which the rasterizer skips.
    public static let crystalVertsPerShape = 108

    /// Builds every crystal shape into one vertex buffer of `CrystalShape.allCases.count * crystalVertsPerShape` vertices.
    public static func buildCrystalMeshAtlas() -> [Microscope3DCrystalVertex] {
        let pad = Microscope3DCrystalVertex(pos: SIMD4<Float>(0, 0, 0, 1), normal: SIMD4<Float>(0, 1, 0, 0))
        var atlas: [Microscope3DCrystalVertex] = []
        for shape in CrystalShape.allCases {
            let verts = buildCrystalMesh(shape)
            precondition(verts.count <= crystalVertsPerShape, "\(shape) mesh exceeds the atlas slot")
            atlas += verts
            atlas += Array(repeating: pad, count: crystalVertsPerShape - verts.count)
        }
        return atlas
    }

    /// Builds one convex crystal mesh centred on the origin. Every shape has the same top-down silhouette area
    /// as the unit-circumradius hexagon (3√3/2), so switching shape doesn't change apparent grain size.
    public static func buildCrystalMesh(_ shape: CrystalShape) -> [Microscope3DCrystalVertex] {
        let hexArea: Float = 1.5 * sqrt(3.0)
        switch shape {
        case .hexagon:
            return tabularPlateMesh(outline: regularPolygon(sides: 6, radius: 1.0, startAngle: 0))
        case .triangle:
            // Equilateral triangle area = (3√3/4) R², so R = √2 matches the hexagon.
            return tabularPlateMesh(outline: regularPolygon(sides: 3, radius: sqrt(2.0), startAngle: .pi / 2))
        case .truncatedTriangle:
            // Cut a fraction `t` of each edge off every corner; the area shrinks by (1 - 3t²).
            let t: Float = 0.2
            let corners = regularPolygon(sides: 3, radius: sqrt(2.0 / (1.0 - 3.0 * t * t)), startAngle: .pi / 2)
            var outline: [SIMD2<Float>] = []
            for k in 0..<3 {
                let c = corners[k]
                outline.append(c + t * (corners[(k + 2) % 3] - c))
                outline.append(c + t * (corners[(k + 1) % 3] - c))
            }
            return tabularPlateMesh(outline: outline)
        case .cube:
            let h = 0.5 * sqrt(hexArea)
            var verts: [Microscope3DCrystalVertex] = []
            for axis in 0..<3 {
                for sign: Float in [-1, 1] {
                    var n = SIMD3<Float>(repeating: 0)
                    n[axis] = sign * h
                    var u = SIMD3<Float>(repeating: 0)
                    u[(axis + 1) % 3] = h
                    var v = SIMD3<Float>(repeating: 0)
                    v[(axis + 2) % 3] = h
                    appendOutwardTri(&verts, n - u - v, n + u - v, n + u + v)
                    appendOutwardTri(&verts, n - u - v, n + u + v, n - u + v)
                }
            }
            return verts
        case .octahedron:
            let k = sqrt(0.5 * hexArea)
            var verts: [Microscope3DCrystalVertex] = []
            for sx: Float in [-1, 1] {
                for sy: Float in [-1, 1] {
                    for sz: Float in [-1, 1] {
                        appendOutwardTri(&verts, SIMD3<Float>(sx * k, 0, 0), SIMD3<Float>(0, sy * k, 0), SIMD3<Float>(0, 0, sz * k))
                    }
                }
            }
            return verts
        }
    }

    /// Outline points on a circle (x, z), in increasing angle order.
    private static func regularPolygon(sides: Int, radius: Float, startAngle: Float) -> [SIMD2<Float>] {
        (0..<sides).map { i in
            let a = startAngle + (Float(i) / Float(sides)) * 2.0 * .pi
            return SIMD2<Float>(cos(a) * radius, sin(a) * radius)
        }
    }

    /// Faceted tabular plate: the outline at mid-height, bevelled in to 86% on the flat top and bottom faces.
    /// The vertex shader scales Y by the per-crystal thickness ratio.
    private static func tabularPlateMesh(outline: [SIMD2<Float>]) -> [Microscope3DCrystalVertex] {
        var verts: [Microscope3DCrystalVertex] = []
        let n = outline.count
        let halfH: Float = 0.55
        let faceScale: Float = 0.86

        func ring(_ i: Int, _ scale: Float, _ y: Float) -> SIMD3<Float> {
            let p = outline[i % n] * scale
            return SIMD3<Float>(p.x, y, p.y)
        }

        let topCenter = SIMD3<Float>(0, halfH, 0)
        let botCenter = SIMD3<Float>(0, -halfH, 0)

        for i in 0..<n {
            let t0 = ring(i, faceScale, halfH)
            let t1 = ring(i + 1, faceScale, halfH)
            let m0 = ring(i, 1.0, 0.0)
            let m1 = ring(i + 1, 1.0, 0.0)
            let b0 = ring(i, faceScale, -halfH)
            let b1 = ring(i + 1, faceScale, -halfH)

            appendOutwardTri(&verts, topCenter, t1, t0)
            appendOutwardTri(&verts, t0, t1, m1)
            appendOutwardTri(&verts, t0, m1, m0)
            appendOutwardTri(&verts, m0, m1, b1)
            appendOutwardTri(&verts, m0, b1, b0)
            appendOutwardTri(&verts, botCenter, b0, b1)
        }
        return verts
    }

    /// Appends a flat-shaded triangle of a convex, origin-centred solid, flipping its winding if needed so the normal points outward.
    private static func appendOutwardTri(
        _ verts: inout [Microscope3DCrystalVertex],
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        _ c: SIMD3<Float>
    ) {
        var (b, c) = (b, c)
        var n = simd_normalize(simd_cross(b - a, c - a))
        if simd_dot(n, a + b + c) < 0 {
            swap(&b, &c)
            n = -n
        }
        let n4 = SIMD4<Float>(n.x, n.y, n.z, 0)
        verts.append(Microscope3DCrystalVertex(pos: SIMD4<Float>(a.x, a.y, a.z, 1), normal: n4))
        verts.append(Microscope3DCrystalVertex(pos: SIMD4<Float>(b.x, b.y, b.z, 1), normal: n4))
        verts.append(Microscope3DCrystalVertex(pos: SIMD4<Float>(c.x, c.y, c.z, 1), normal: n4))
    }

    /// Builds opaque backing, translucent emulsion/base slabs, and wireframe edges for a 3D cutaway.
    /// On color stocks `translucent` (up to 10,512 B) and `edges` (4,864 B) exceed Metal's 4,096 B
    /// `setVertexBytes` limit and must be uploaded into `MTLBuffer`s before binding.
    public static func buildSlabGeometry(
        halfFov: Float,
        layout: Microscope3DLayerLayout,
        isBW: Bool,
        backing: Microscope3DBacking
    ) -> Microscope3DSlabGeometry {
        var opaqueBack: [Microscope3DSlabVertex] = []
        var translucent: [Microscope3DSlabVertex] = []
        var edges: [Microscope3DLineVertex] = []

        func appendBox(
            minY: Float,
            maxY: Float,
            color: SIMD4<Float>,
            edgeColor: SIMD4<Float>,
            into target: inout [Microscope3DSlabVertex]
        ) {
            let h = halfFov
            let p000 = SIMD3<Float>(-h, minY, -h)
            let p100 = SIMD3<Float>( h, minY, -h)
            let p101 = SIMD3<Float>( h, minY,  h)
            let p001 = SIMD3<Float>(-h, minY,  h)
            let p010 = SIMD3<Float>(-h, maxY, -h)
            let p110 = SIMD3<Float>( h, maxY, -h)
            let p111 = SIMD3<Float>( h, maxY,  h)
            let p011 = SIMD3<Float>(-h, maxY,  h)

            func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, _ n: SIMD3<Float>) {
                let n4 = SIMD4<Float>(n.x, n.y, n.z, 0)
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(a, 1), normal: n4, color: color))
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(b, 1), normal: n4, color: color))
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(c, 1), normal: n4, color: color))
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(a, 1), normal: n4, color: color))
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(c, 1), normal: n4, color: color))
                target.append(Microscope3DSlabVertex(pos: SIMD4<Float>(d, 1), normal: n4, color: color))
            }

            quad(p010, p110, p111, p011, SIMD3<Float>(0, 1, 0))
            quad(p001, p101, p100, p000, SIMD3<Float>(0, -1, 0))
            quad(p001, p011, p111, p101, SIMD3<Float>(0, 0, 1))
            quad(p100, p110, p010, p000, SIMD3<Float>(0, 0, -1))
            quad(p101, p111, p110, p100, SIMD3<Float>(1, 0, 0))
            quad(p000, p010, p011, p001, SIMD3<Float>(-1, 0, 0))

            func seg(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
                edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(a, -1.0), color: edgeColor))
                edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(b, -1.0), color: edgeColor))
            }
            seg(p000, p100); seg(p100, p101); seg(p101, p001); seg(p001, p000)
            seg(p010, p110); seg(p110, p111); seg(p111, p011); seg(p011, p010)
            seg(p000, p010); seg(p100, p110); seg(p101, p111); seg(p001, p011)
        }

        if backing.isTranslucent {
            appendBox(
                minY: layout.backMinY, maxY: layout.backMaxY,
                color: backing.slabColor,
                edgeColor: backing.edgeColor,
                into: &translucent
            )
        } else {
            appendBox(
                minY: layout.backMinY, maxY: layout.backMaxY,
                color: backing.slabColor,
                edgeColor: backing.edgeColor,
                into: &opaqueBack
            )
        }

        let baseCol = isBW
            ? SIMD4<Float>(0.36, 0.39, 0.44, 0.20)
            : SIMD4<Float>(0.44, 0.33, 0.24, 0.20)
        appendBox(
            minY: layout.baseMinY, maxY: layout.baseMaxY,
            color: baseCol,
            edgeColor: SIMD4<Float>(0.72, 0.74, 0.78, 0.48),
            into: &translucent
        )

        if isBW {
            appendBox(
                minY: layout.redMinY, maxY: layout.redMaxY,
                color: SIMD4<Float>(0.62, 0.65, 0.70, 0.10),
                edgeColor: SIMD4<Float>(0.85, 0.88, 0.92, 0.52),
                into: &translucent
            )
        } else {
            appendBox(
                minY: layout.redMinY, maxY: layout.redMaxY,
                color: SIMD4<Float>(0.85, 0.22, 0.22, 0.08),
                edgeColor: SIMD4<Float>(0.95, 0.36, 0.32, 0.56),
                into: &translucent
            )
            appendBox(
                minY: layout.greenMinY, maxY: layout.greenMaxY,
                color: SIMD4<Float>(0.22, 0.82, 0.38, 0.08),
                edgeColor: SIMD4<Float>(0.34, 0.90, 0.48, 0.56),
                into: &translucent
            )
            appendBox(
                minY: layout.yFilterMinY, maxY: layout.yFilterMaxY,
                color: SIMD4<Float>(0.98, 0.80, 0.16, 0.20),
                edgeColor: SIMD4<Float>(1.0, 0.84, 0.26, 0.62),
                into: &translucent
            )
            appendBox(
                minY: layout.blueMinY, maxY: layout.blueMaxY,
                color: SIMD4<Float>(0.24, 0.54, 0.98, 0.08),
                edgeColor: SIMD4<Float>(0.38, 0.68, 1.0, 0.58),
                into: &translucent
            )
        }

        let yTop = layout.totalTopY
        let arrowGap = max(halfFov * 0.09, 1.3)
        let arrowLen = max(halfFov * 0.22, 3.2)
        let arrowHalfW = arrowLen * 0.56
        let zBase = -halfFov - arrowGap
        let zTip = zBase - arrowLen

        let pTip = SIMD3<Float>(0, yTop, zTip)
        let pLeft = SIMD3<Float>(-arrowHalfW, yTop, zBase)
        let pRight = SIMD3<Float>(arrowHalfW, yTop, zBase)
        let amberFill = SIMD4<Float>(0.96, 0.68, 0.25, 0.88)
        let amberEdge = SIMD4<Float>(1.0, 0.78, 0.34, 0.96)
        let upN = SIMD4<Float>(0, 1, 0, 0)

        translucent.append(Microscope3DSlabVertex(pos: SIMD4<Float>(pTip, 1), normal: upN, color: amberFill))
        translucent.append(Microscope3DSlabVertex(pos: SIMD4<Float>(pRight, 1), normal: upN, color: amberFill))
        translucent.append(Microscope3DSlabVertex(pos: SIMD4<Float>(pLeft, 1), normal: upN, color: amberFill))

        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pTip, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pLeft, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pLeft, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pRight, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pRight, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(pTip, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>(-halfFov, yTop, -halfFov, -1.0), color: amberEdge))
        edges.append(Microscope3DLineVertex(posAndPhase: SIMD4<Float>( halfFov, yTop, -halfFov, -1.0), color: amberEdge))

        return Microscope3DSlabGeometry(opaqueBack: opaqueBack, translucent: translucent, edges: edges)
    }

    /// Allocates transient MSAA color and depth attachments (`.memoryless` on Apple Silicon).
    public static func makeAttachments(
        device: MTLDevice,
        width: Int,
        height: Int,
        sampleCount: Int = 4,
        colorPixelFormat: MTLPixelFormat = .bgra8Unorm
    ) -> (msaaColor: MTLTexture, depth: MTLTexture)? {
        let safeW = max(1, width)
        let safeH = max(1, height)
        let transientStorage: MTLStorageMode = device.supportsFamily(.apple1) ? .memoryless : .private

        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: colorPixelFormat,
            width: safeW,
            height: safeH,
            mipmapped: false
        )
        colorDesc.textureType = .type2DMultisample
        colorDesc.sampleCount = sampleCount
        colorDesc.storageMode = transientStorage
        colorDesc.usage = .renderTarget

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: safeW,
            height: safeH,
            mipmapped: false
        )
        depthDesc.textureType = .type2DMultisample
        depthDesc.sampleCount = sampleCount
        depthDesc.storageMode = transientStorage
        depthDesc.usage = .renderTarget

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc) else {
            return nil
        }
        return (colorTex, depthTex)
    }

    /// Right-handed look-at view matrix matching Metal NDC (`Z in [0, 1]`).
    public static func makeLookAtMatrix(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        )
    }

    /// Right-handed perspective projection matrix matching Metal NDC (`Z in [0, 1]`).
    public static func makePerspectiveMatrix(fovYRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovYRadians * 0.5)
        let xs = ys / max(aspect, 0.01)
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, nearZ * zs, 0)
        )
    }
}

/// Extracted 3D cutaway crystal field + local exposure grid for a microscopic film patch.
public final class Microscope3DData: @unchecked Sendable {
    public let instanceBuffer: MTLBuffer
    /// Total instances written (developed + undeveloped).
    public let instanceCount: Int
    /// Developed instances occupy `instanceBuffer[0 ..< developedInstanceCount]`.
    public let developedInstanceCount: Int
    /// Undeveloped instances occupy `instanceBuffer[undevelopedInstanceStart ..< undevelopedInstanceStart + undevelopedInstanceCount]`.
    public let undevelopedInstanceStart: Int
    public var undevelopedInstanceCount: Int { instanceCount - developedInstanceCount }
    public let totalCrystalsInPatch: UInt64
    public let developedCrystalsInPatch: UInt64
    public let wasCapped: Bool
    public let maxInstances: Int
    public let fovUm: Float
    public let isBW: Bool
    /// Slide film: its "developed" crystals are the ones that form dye, which light did not reach.
    public let isReversal: Bool
    public let stockID: String
    public let stockName: String
    /// Effective halation strength per [R, G, B] layer (`stock.optics.halationStrength * options.halationScale`).
    public let halationStrength: SIMD3<Float>
    public let halationBounceDecay: Float
    /// True for remjet-backed stocks (e.g. Vision3 500T), false for stocks without remjet (e.g. Liminal 640T).
    public let hasRemjet: Bool
    /// Backing label, row text, and slab appearance resolved from the stock profile alone.
    public let backing: Microscope3DBacking
    /// Crystal habit drawn in the cutaway (`stock.resolvedGrainHabit`).
    public let grainHabit: GrainHabit
    /// `rayGridRes x rayGridRes` normalized [R, G, B, lum] exposure/density samples across the patch.
    public let rayGridRes: Int
    public let rayGridSamples: [SIMD4<Float>]
    public let gpuMilliseconds: Double

    public init(
        instanceBuffer: MTLBuffer,
        instanceCount: Int,
        developedInstanceCount: Int,
        undevelopedInstanceStart: Int,
        totalCrystalsInPatch: UInt64,
        developedCrystalsInPatch: UInt64,
        wasCapped: Bool,
        maxInstances: Int,
        fovUm: Float,
        isBW: Bool,
        isReversal: Bool,
        stockID: String,
        stockName: String,
        halationStrength: SIMD3<Float>,
        halationBounceDecay: Float,
        hasRemjet: Bool,
        backing: Microscope3DBacking,
        grainHabit: GrainHabit,
        rayGridRes: Int,
        rayGridSamples: [SIMD4<Float>],
        gpuMilliseconds: Double
    ) {
        self.instanceBuffer = instanceBuffer
        self.instanceCount = instanceCount
        self.developedInstanceCount = developedInstanceCount
        self.undevelopedInstanceStart = undevelopedInstanceStart
        self.totalCrystalsInPatch = totalCrystalsInPatch
        self.developedCrystalsInPatch = developedCrystalsInPatch
        self.wasCapped = wasCapped
        self.maxInstances = maxInstances
        self.fovUm = fovUm
        self.isBW = isBW
        self.isReversal = isReversal
        self.stockID = stockID
        self.stockName = stockName
        self.halationStrength = halationStrength
        self.halationBounceDecay = halationBounceDecay
        self.hasRemjet = hasRemjet
        self.backing = backing
        self.grainHabit = grainHabit
        self.rayGridRes = rayGridRes
        self.rayGridSamples = rayGridSamples
        self.gpuMilliseconds = gpuMilliseconds
    }
}

private struct Microscope3DExtractUniforms {
    var seed: UInt32
    var maxInstances: UInt32
    var cellsX: UInt32
    var cellsY: UInt32
    var cx0: Int32
    var cy0: Int32
    var sublayer: UInt32
    var channel: UInt32
    var originXUm: Float
    var originYUm: Float
    var fovUm: Float
    var filmWidthUm: Float
    var filmHeightUm: Float
    var cellUm: Float
    var crystalsPerSqUm: Float
    var cloudRadiusUm: Float
    var sizeSpread: Float
    var dSpanCh: Float
    var isReversal: Float = 0.0
    var grainHabit: UInt32
    var keepFraction: Float
}

private struct Microscope3DRayGridUniforms {
    var gridRes: UInt32
    var isBW: UInt32
    var originXUm: Float
    var originYUm: Float
    var fovUm: Float
    var filmWidthUm: Float
    var filmHeightUm: Float
    var isReversal: Float
    var dSpan: SIMD4<Float>
}

extension FilmPipeline {
    /// Extracts individual 3D silver-halide crystals & local exposure grid inside a microscopic film patch
    /// using the exact same `PCG32` spatial crystal hash as `SilverHalide.metal`.
    func runMicroscope3DExtractPass(
        macroDensityTex: MTLTexture,
        filmWidth: Int,
        filmHeight: Int,
        prepared: PreparedStock,
        options: RenderOptions,
        centerNormX: Float,
        centerNormY: Float,
        fovUm: Float,
        maxInstances: Int = 220_000,
        rayGridRes: Int = 5
    ) throws -> Microscope3DData {
        let clampedFovUm = FilmPipeline.clampFloat(fovUm, 12.0, 120.0, fallback: 35.0)
        let clampedMax = max(1024, maxInstances)

        let stock = prepared.stock
        let grain = stock.grain
        let isReversal = stock.kind == .colorReversal
        // Grain Scale 0 is "no crystals", as in the 2D view, which ignores the grain mode too.
        var crystalOptions = options
        crystalOptions.grainMode = .crystal
        let hasGrain = FilmPipeline.shouldRunGrain(prepared: prepared, options: crystalOptions)
        let gp = FilmPipeline.resolveGrainParams(
            prepared: prepared,
            options: options,
            filmWidth: filmWidth,
            filmHeight: filmHeight,
            isFast: false
        )
        let (originXUm, originYUm) = gp.patchOrigin(centerNormX: centerNormX, centerNormY: centerNormY, fovUm: clampedFovUm)

        // Estimate instance capacity tightly while respecting the safety cap.
        let expectedTotal = !hasGrain ? 0.0 : gp.expectedCrystalsDouble(areaSqUm: Double(clampedFovUm * clampedFovUm))
        let cappedEstimate = expectedTotal.isFinite ? min(expectedTotal * 1.35 + 512.0, Double(clampedMax)) : Double(clampedMax)
        let allocCapacity = min(clampedMax, max(2048, Int(cappedEstimate)))
        // More crystals than fit: leave out the same share of every layer, instead of filling the buffer layer by layer until
        // the last ones get nothing. Aims 3 sigma below the capacity, because the real count varies around the expected one.
        let capacity = Double(allocCapacity)
        let keepFraction = expectedTotal > capacity ? Float((capacity - 3.0 * capacity.squareRoot()) / expectedTotal) : 1.0

        guard let instBuf = context.device.makeBuffer(
            length: allocCapacity * MemoryLayout<Crystal3DInstance>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        var zeroStats: [UInt32] = [0, 0, 0, 0, 0, 0]
        guard let statsBuf = context.device.makeBuffer(
            bytes: &zeroStats,
            length: zeroStats.count * MemoryLayout<UInt32>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        guard let rayBuf = context.device.makeBuffer(
            length: rayGridRes * rayGridRes * MemoryLayout<SIMD4<Float>>.stride,
            options: .storageModeShared
        ) else {
            throw FilmPipelineError.bufferAllocationFailed
        }

        guard let cmdBuf = context.commandQueue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            throw FilmPipelineError.commandBufferFailed("Could not create 3D microscope command buffer")
        }

        // 1. Extract all crystals across channels & Fast/Mid/Slow sublayers
        enc.setComputePipelineState(microscope3DExtractPSO)
        enc.setTexture(macroDensityTex, index: 0)
        enc.setBuffer(prepared.probLUTBuf, offset: 0, index: 1)
        enc.setBuffer(instBuf, offset: 0, index: 2)
        enc.setBuffer(statsBuf, offset: 0, index: 3)

        for ch in 0..<(hasGrain ? gp.channelCount : 0) {
            let dSpanCh = gp.dSpan[ch]
            for s in 0..<3 {
                let cellUm = gp.cellSize[s]
                let cx0 = Int32(floor(originXUm / cellUm))
                let cx1 = Int32(floor((originXUm + clampedFovUm) / cellUm))
                let cy0 = Int32(floor(originYUm / cellUm))
                let cy1 = Int32(floor((originYUm + clampedFovUm) / cellUm))
                let cellsX = max(1, Int(cx1 - cx0 + 1))
                let cellsY = max(1, Int(cy1 - cy0 + 1))

                var u = Microscope3DExtractUniforms(
                    seed: options.seed,
                    maxInstances: UInt32(allocCapacity),
                    cellsX: UInt32(cellsX),
                    cellsY: UInt32(cellsY),
                    cx0: cx0,
                    cy0: cy0,
                    sublayer: UInt32(s),
                    channel: UInt32(ch),
                    originXUm: originXUm,
                    originYUm: originYUm,
                    fovUm: clampedFovUm,
                    filmWidthUm: gp.filmWidthUm,
                    filmHeightUm: gp.filmHeightUm,
                    cellUm: cellUm,
                    crystalsPerSqUm: gp.effN[s] * gp.channelCrystalScale[ch],
                    cloudRadiusUm: gp.cloudRadiusUm[s] * gp.channelRadiusScale[ch],
                    sizeSpread: grain.sizeSpread,
                    dSpanCh: dSpanCh,
                    isReversal: isReversal ? 1.0 : 0.0,
                    grainHabit: prepared.stock.resolvedGrainHabit.gpuCode,
                    keepFraction: keepFraction
                )
                enc.setBytes(&u, length: MemoryLayout<Microscope3DExtractUniforms>.stride, index: 0)

                let tgW = min(16, microscope3DExtractPSO.threadExecutionWidth)
                let tgH = min(16, microscope3DExtractPSO.maxTotalThreadsPerThreadgroup / tgW)
                enc.dispatchThreads(
                    MTLSize(width: cellsX, height: cellsY, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
                )
            }
        }

        // 2. Sample local exposure grid for halation optical rays
        var rayU = Microscope3DRayGridUniforms(
            gridRes: UInt32(rayGridRes),
            isBW: gp.isBWFlag,
            originXUm: originXUm,
            originYUm: originYUm,
            fovUm: clampedFovUm,
            filmWidthUm: gp.filmWidthUm,
            filmHeightUm: gp.filmHeightUm,
            isReversal: isReversal ? 1.0 : 0.0,
            dSpan: gp.dSpan
        )
        enc.setComputePipelineState(microscope3DRayGridPSO)
        enc.setTexture(macroDensityTex, index: 0)
        enc.setBytes(&rayU, length: MemoryLayout<Microscope3DRayGridUniforms>.stride, index: 0)
        enc.setBuffer(rayBuf, offset: 0, index: 1)
        enc.dispatchThreads(
            MTLSize(width: rayGridRes, height: rayGridRes, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(8, rayGridRes), height: min(8, rayGridRes), depth: 1)
        )

        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            throw FilmPipelineError.commandBufferFailed(err.localizedDescription)
        }

        let statsPtr = statsBuf.contents().bindMemory(to: UInt32.self, capacity: 6)
        let written = min(Int(statsPtr[0]), allocCapacity)
        let developedWritten = min(Int(statsPtr[4]), written)
        let totalInPatch = UInt64(statsPtr[1])
        let developedInPatch = UInt64(statsPtr[2])
        let wasCapped = keepFraction < 1.0 || (statsPtr[3] != 0) || (totalInPatch > UInt64(allocCapacity))

        let rayPtr = rayBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: rayGridRes * rayGridRes)
        let raySamples = Array(UnsafeBufferPointer(start: rayPtr, count: rayGridRes * rayGridRes))

        let halo = SIMD3<Float>(
            stock.optics.halationStrength[0] * options.halationScale,
            stock.optics.halationStrength[1] * options.halationScale,
            stock.optics.halationStrength[2] * options.halationScale
        )
        let hasRemjet = stock.resolvedHasRemjet
        let backing = Microscope3DBacking(stock)
        let gpuMs = max(0.0, (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0)

        return Microscope3DData(
            instanceBuffer: instBuf,
            instanceCount: written,
            developedInstanceCount: developedWritten,
            undevelopedInstanceStart: allocCapacity - (written - developedWritten),
            totalCrystalsInPatch: totalInPatch,
            developedCrystalsInPatch: developedInPatch,
            wasCapped: wasCapped,
            // When capped, the limit actually hit is the allocated buffer capacity, not the requested maximum.
            maxInstances: wasCapped ? allocCapacity : clampedMax,
            fovUm: clampedFovUm,
            isBW: gp.isBW,
            isReversal: isReversal,
            stockID: stock.id,
            stockName: stock.name,
            halationStrength: halo,
            halationBounceDecay: stock.optics.halationBounceDecay,
            hasRemjet: hasRemjet,
            backing: backing,
            grainHabit: stock.resolvedGrainHabit,
            rayGridRes: rayGridRes,
            rayGridSamples: raySamples,
            gpuMilliseconds: gpuMs
        )
    }
}

extension FilmRenderSession {
    /// Extracts a live 3D crystal cutaway patch at `(centerNormX, centerNormY)`, reusing the cached
    /// `PreparedStock` and `macroDensityTex` whenever macro parameters haven't changed.
    public func extractMicroscope3D(
        options: RenderOptions,
        centerNormX: Float = 0.5,
        centerNormY: Float = 0.5,
        fovUm: Float = 35.0,
        maxInstances: Int = 220_000
    ) throws -> Microscope3DData {
        let prepared = try getOrPrepareStock(options: options)
        let (macroTex, _, _) = try getOrRunMacroDensity(prepared: prepared, options: options)
        return try pipeline.runMicroscope3DExtractPass(
            macroDensityTex: macroTex,
            filmWidth: width,
            filmHeight: height,
            prepared: prepared,
            options: options,
            centerNormX: centerNormX,
            centerNormY: centerNormY,
            fovUm: fovUm,
            maxInstances: maxInstances
        )
    }
}
