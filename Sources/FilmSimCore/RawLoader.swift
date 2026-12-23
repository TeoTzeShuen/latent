import CLibRaw
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import simd

public enum RawLoaderError: Error, LocalizedError {
    case initFailed
    case libRawError(stage: String, code: Int32, message: String)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .initFailed:
            return "Failed to initialize LibRaw handle"
        case let .libRawError(stage, code, message):
            return "LibRaw failed during \(stage) (code \(code)): \(message)"
        case let .unsupportedFormat(detail):
            return "Unsupported decoded RAW image format: \(detail)"
        }
    }
}

public enum RawLoader {
    /// File extensions supported natively as unbounded float HDR inputs via CoreImage/ImageIO.
    public static let floatHDRExtensions: Set<String> = ["exr", "tif", "tiff"]

    /// Decodes a camera RAW file, OpenEXR (`.exr`), 32-bit float TIFF (`.tif`/`.tiff`),
    /// or floating-point HDR DNG into a strictly linear scene-referred float32 RGBA image
    /// preserving unbounded `> 1.0` linear headroom and extracted camera metadata.
    ///
    /// `halfSize` opts into LibRaw's `half_size` mode (each 2x2 Bayer block averaged into one pixel, no demosaic,
    /// a quarter of the pixels) for fast proxy/thumbnail decodes. It has no effect on EXR/TIFF, files without a colour
    /// mosaic (linear DNG) or `highlightMode == .gpuBayer`, which always decode at full resolution.
    public static func load(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip,
        halfSize: Bool = false
    ) throws -> LinearImage {
        try decode(url: url, colorSpace: colorSpace, decodeMode: decodeMode, highlightMode: highlightMode, halfSize: halfSize).image
    }

    /// A decoded file plus what a bracket merge needs to know about its sensor.
    private struct DecodedFrame {
        var image: LinearImage
        /// White balance multipliers the decode applied (R, G, B, second G). nil for float HDR files, one-channel cameras
        /// and files that already have their white balance baked in.
        var whiteBalance: SIMD4<Float>?
        /// See `sensorLevels(of:width:height:)`. Only filled in for a bracket merge.
        var sensorLevels: [UInt8]?
    }

    /// `load`, optionally with the white balance multipliers of another frame (`whiteBalance`) and with sensor levels.
    private static func decode(
        url: URL,
        colorSpace: WorkingColorSpace,
        decodeMode: RawDecodeMode,
        highlightMode: RawHighlightMode,
        halfSize: Bool = false,
        whiteBalance: SIMD4<Float>? = nil,
        wantsSensorLevels: Bool = false
    ) throws -> DecodedFrame {
        let ext = url.pathExtension.lowercased()
        if floatHDRExtensions.contains(ext) {
            return DecodedFrame(image: try loadFloatHDRImage(
                url: url,
                colorSpace: colorSpace,
                baseMetadata: RawImageMetadata(
                    decodeMode: decodeMode,
                    highlightMode: highlightMode,
                    isFloatHDRSource: true
                )
            ))
        }

        guard let lr = libraw_init(0) else {
            throw RawLoaderError.initFailed
        }
        defer { libraw_close(lr) }

        // Configure strictly linear 16-bit scene-referred extraction with optional unclipped headroom.
        libraw_set_output_bps(lr, 16)
        libraw_set_gamma(lr, 0, 1.0)
        libraw_set_gamma(lr, 1, 1.0)
        libraw_set_no_auto_bright(lr, 1)
        libraw_set_output_color(lr, colorSpace.libRawOutputColor)
        libraw_set_highlight(lr, highlightMode.libRawCode)
        // Off: by default LibRaw takes the brightest pixel as white if it lies between 75% and 100% of sensor white,
        // which makes the exposure of the whole photo depend on that pixel.
        libraw_set_adjust_maximum_thr(lr, 0)
        // Off: by default LibRaw turns a floating-point DNG into 14-bit integers, divided by its brightest value.
        lr.pointee.rawparams.options &= ~UInt32(LIBRAW_RAWOPTIONS_CONVERTFLOAT_TO_INT.rawValue)
        switch decodeMode {
        case .cameraWB:
            lr.pointee.params.use_camera_wb = 1
            lr.pointee.params.use_auto_wb = 0
        case .autoWB:
            lr.pointee.params.use_camera_wb = 0
            lr.pointee.params.use_auto_wb = 1
        case .physicalAmbient:
            // Preserve true ambient light chromaticity using daylight pre_mul calibration reference.
            lr.pointee.params.use_camera_wb = 0
            lr.pointee.params.use_auto_wb = 0
        }
        lr.pointee.params.user_qual = 3 // AHD demosaicing
        if halfSize && highlightMode != .gpuBayer {
            lr.pointee.params.half_size = 1
        }

        try check(libraw_open_file(lr, url.path), stage: "open_file")
        var metadata = extractMetadata(from: lr, decodeMode: decodeMode, highlightMode: highlightMode)
        let expectedFullSize = outputSize(of: lr)
        // Before `unpack`, which can't read these and forgets everything about the file when it fails.
        let jpegXL = lr.pointee.idata.dng_version != 0 ? JPEGXLDNG.decode(url: url) : nil
        if jpegXL == nil {
            try check(libraw_unpack(lr), stage: "unpack")
        } else {
            // `unpack` would fill this in.
            withUnsafeMutablePointer(to: &lr.pointee.color) { source in
                withUnsafeMutablePointer(to: &lr.pointee.rawdata.color) { $0.update(from: source, count: 1) }
            }
        }

        // One channel has nothing to recover clipped highlights from. LibRaw's highlight modes would only squeeze it into a
        // few 16-bit steps, because they scale by the largest multiplier, which belongs to a channel that isn't there.
        let isMonochrome = lr.pointee.idata.colors == 1
        if isMonochrome {
            libraw_set_highlight(lr, 0)
        }
        // After open_file, which picks the colour matrix by white balance mode. `rawdata.color` is what LibRaw restores
        // `color` from when it starts processing.
        var decodeMode = decodeMode
        if let wb = whiteBalance {
            lr.pointee.rawdata.color.cam_mul = (wb.x, wb.y, wb.z, wb.w)
            lr.pointee.params.use_camera_wb = 1
            lr.pointee.params.use_auto_wb = 0
            decodeMode = .cameraWB
        }

        if let jpegXL {
            metadata.isFloatHDRSource = jpegXL.isFloat
            return try jpegXL.pixels.withUnsafeBufferPointer { pixels in
                try decodeFloatDNG(
                    lr: lr, samples: pixels.baseAddress!, channels: 4, unpackedSize: (jpegXL.width, jpegXL.height), colorSpace: colorSpace,
                    decodeMode: decodeMode, fullSize: expectedFullSize, metadata: metadata
                )
            }
        }
        if let raw = floatSamples(of: lr) {
            metadata.isFloatHDRSource = true
            return try decodeFloatDNG(
                lr: lr, samples: raw.samples, channels: raw.channels, colorSpace: colorSpace, decodeMode: decodeMode,
                fullSize: expectedFullSize, metadata: metadata
            )
        }

        // Phase 5.12: Pure-Metal GPU Bayer Opposed-Color / Guided-Laplacian Highlight Reconstruction
        // on 2x2 Bayer CFA sensors (gracefully falls back to LibRaw reconstruct on linear DNG / X-Trans).
        if highlightMode == .gpuBayer {
            if var frame = try? decodeGPUBayerHDR(
                lr: lr,
                colorSpace: colorSpace,
                decodeMode: decodeMode,
                metadata: metadata
            ) {
                if wantsSensorLevels {
                    frame.sensorLevels = sensorLevels(of: lr, width: frame.image.width, height: frame.image.height)
                }
                return frame
            }
        }

        try check(libraw_dcraw_process(lr), stage: "dcraw_process")

        // When highlight > 0 (unclip / blend / reconstruct), LibRaw normalizes applied WB multipliers
        // by max(pre_mul) instead of min(pre_mul), scaling the 16-bit buffer down by min/max to create
        // headroom inside [0..65535]. Restoring max/min keeps midtones aligned with highlight=0 while
        // unlocking >1.0 linear headroom for film shoulder roll-off and physical halation.
        var headroomScale: Float = 1.0
        if highlightMode != .clip && !isMonochrome {
            let pm = lr.pointee.color.pre_mul
            let vals = [Double(pm.0), Double(pm.1), Double(pm.2)].filter { $0.isFinite && $0 > 1e-6 }
            if let mn = vals.min(), let mx = vals.max(), mx > mn {
                headroomScale = Float(mx / mn)
            }
        }

        var image = try processedImage(of: lr, colorSpace: colorSpace, scale: headroomScale)
        metadata.peakLinearValue = image.metadata.peakLinearValue
        // Record the full-decode size only when half-size actually shrank the output (it is a no-op on some
        // non-Bayer sources), so `fullWidth/fullHeight` is non-nil exactly when the caller got a reduced image.
        if lr.pointee.params.half_size != 0,
           expectedFullSize.width != image.width || expectedFullSize.height != image.height {
            metadata.fullWidth = expectedFullSize.width
            metadata.fullHeight = expectedFullSize.height
        }
        image.metadata = metadata
        var frame = DecodedFrame(image: image)
        if !isMonochrome && lr.pointee.color.as_shot_wb_applied == 0 {
            let applied = lr.pointee.color.pre_mul
            frame.whiteBalance = SIMD4(applied.0, applied.1, applied.2, applied.3)
        }
        if wantsSensorLevels {
            frame.sensorLevels = sensorLevels(of: lr, width: image.width, height: image.height)
        }
        return frame
    }

    /// The output of `dcraw_process` as a float image, multiplied by `scale`.
    private static func processedImage(
        of lr: UnsafeMutablePointer<libraw_data_t>, colorSpace: WorkingColorSpace, scale: Float = 1.0
    ) throws -> LinearImage {
        var errCode: Int32 = 0
        guard let memImage = libraw_dcraw_make_mem_image(lr, &errCode) else {
            throw RawLoaderError.libRawError(
                stage: "dcraw_make_mem_image",
                code: errCode,
                message: String(cString: libraw_strerror(errCode))
            )
        }
        defer { libraw_dcraw_clear_mem(memImage) }

        let header = memImage.pointee
        let colors = Int(header.colors)
        guard header.type == LIBRAW_IMAGE_BITMAP, header.bits == 16, (colors == 3 || colors == 1) else {
            throw RawLoaderError.unsupportedFormat(
                "type=\(header.type.rawValue) bits=\(header.bits) colors=\(header.colors)"
            )
        }
        guard let dataOffset = MemoryLayout<libraw_processed_image_t>.offset(of: \.data) else {
            throw RawLoaderError.unsupportedFormat("Cannot locate data offset")
        }

        let rawBytes = UnsafeRawPointer(memImage).advanced(by: dataOffset)
        return try unpackBitmap16(
            width: Int(header.width),
            height: Int(header.height),
            colors: colors,
            dataSize: Int(header.data_size),
            rawBytes: rawBytes,
            colorSpace: colorSpace,
            scale: scale
        )
    }

    /// The sensor pixel shown at `x`, `y` of the picture. LibRaw's flip: 4 swaps the axes, 2 mirrors rows, 1 mirrors columns.
    @inline(__always)
    private static func sensorPosition(x: Int, y: Int, sensorWidth: Int, sensorHeight: Int, flip: Int) -> (row: Int, column: Int) {
        var (row, column) = flip & 4 != 0 ? (x, y) : (y, x)
        if flip & 2 != 0 { row = sensorHeight - 1 - row }
        if flip & 1 != 0 { column = sensorWidth - 1 - column }
        return (row, column)
    }

    /// How close the sensor came to clipping around each pixel of the decoded picture: the brightest raw value of any colour
    /// within 4 pixels (as far as demosaicing spreads a clipped one), 255 = sensor white. The decoded colours can't tell,
    /// since white balance and the colour matrix move a clipped channel away from 1.0. nil if the raw data isn't laid out
    /// like the picture (rotated Fuji sensors, for example).
    private static func sensorLevels(of lr: UnsafeMutablePointer<libraw_data_t>, width: Int, height: Int) -> [UInt8]? {
        // Field by field: a copy of `rawdata` would not fit on a worker thread's stack.
        let samples: UnsafePointer<UInt16>
        let channels: Int
        if let p = lr.pointee.rawdata.raw_image {
            (samples, channels) = (UnsafePointer(p), 1)
        } else if let p = lr.pointee.rawdata.color3_image {
            (samples, channels) = (UnsafeRawPointer(p).assumingMemoryBound(to: UInt16.self), 3)
        } else if let p = lr.pointee.rawdata.color4_image {
            (samples, channels) = (UnsafeRawPointer(p).assumingMemoryBound(to: UInt16.self), 4)
        } else {
            return nil
        }
        let sizes = lr.pointee.sizes
        let (w, h, flip) = (Int(sizes.width), Int(sizes.height), Int(sizes.flip))
        guard flip & 4 != 0 ? (width == h && height == w) : (width == w && height == h) else { return nil }
        let pitch = Int(sizes.raw_pitch) / MemoryLayout<UInt16>.stride
        let origin = Int(sizes.top_margin) * pitch + Int(sizes.left_margin) * channels
        let black = Float(lr.pointee.rawdata.color.black)
        let scale = 255 / max(Float(lr.pointee.rawdata.color.maximum) - black, 1)
        let reach = 4

        // Rows write disjoint ranges, so sharing the raw pointers across tasks is race-free.
        nonisolated(unsafe) let src = samples + origin
        var level = [UInt8](repeating: 0, count: width * height)
        level.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let dst = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let (row, column) = sensorPosition(x: x, y: y, sensorWidth: w, sensorHeight: h, flip: flip)
                    let p = src + row * pitch + column * channels
                    var v: UInt16 = 0
                    for c in 0..<channels { v = max(v, p[c]) }
                    dst[y * width + x] = UInt8(min(max((Float(v) - black) * scale, 0), 255))
                }
            }
        }
        // The brightest value within reach, along the rows and then along the columns.
        for alongRows in [true, false] {
            level = [UInt8](unsafeUninitializedCapacity: width * height) { buffer, initialized in
                nonisolated(unsafe) let dst = buffer.baseAddress!
                level.withUnsafeBufferPointer { source in
                    nonisolated(unsafe) let source = source.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: height) { y in
                        let out = dst + y * width
                        let own = source + y * width
                        out.initialize(from: own, count: width)
                        for d in -reach...reach where d != 0 {
                            // Only where the neighbour at distance `d` is still in the picture.
                            if alongRows {
                                for x in stride(from: max(0, -d), to: min(width, width - d), by: 1) { out[x] = max(out[x], own[x + d]) }
                            } else if y + d >= 0 && y + d < height {
                                let neighbour = own + d * width
                                for x in 0..<width { out[x] = max(out[x], neighbour[x]) }
                            }
                        }
                    }
                }
                initialized = width * height
            }
        }
        return level
    }

    /// Output dimensions a full (non-half-size) `dcraw_process` produces, from LibRaw's active-area `sizes`
    /// (`width`/`height`), swapped when `flip` rotates by 90 degrees (LibRaw flip 5 / 6, i.e. `flip & 4`).
    /// Must be read after `open_file` and before any half-size adjustment of `iwidth`/`iheight`.
    private static func outputSize(of lr: UnsafePointer<libraw_data_t>) -> (width: Int, height: Int) {
        let sizesPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.sizes)!)
            .assumingMemoryBound(to: libraw_image_sizes_t.self)
        let w = Int(sizesPtr.pointee.width)
        let h = Int(sizesPtr.pointee.height)
        return Int(sizesPtr.pointee.flip) & 4 != 0 ? (h, w) : (w, h)
    }

    /// Extracts black-subtracted 2x2 Bayer CFA from an unpacked LibRaw handle and executes pure-Metal
    /// Malvar-He-Cutler demosaic + opposed-color / guided-Laplacian highlight reconstruction (+1.0..2.5 stops).
    /// Returns `nil` for non-Bayer sources (linear DNG, X-Trans, monochrome) so `load` falls back cleanly.
    private static func decodeGPUBayerHDR(
        lr: UnsafeMutablePointer<libraw_data_t>,
        colorSpace: WorkingColorSpace,
        decodeMode: RawDecodeMode,
        metadata: RawImageMetadata
    ) throws -> DecodedFrame? {
        let base = UnsafeRawPointer(lr)
        let idataPtr = base.advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.idata)!)
            .assumingMemoryBound(to: libraw_iparams_t.self)
        let filters = idataPtr.pointee.filters
        guard filters != 0 && filters != 9 else {
            return nil // linear DNG or X-Trans -> let LibRaw handle it
        }

        let rawdataPtr = base.advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.rawdata)!)
            .assumingMemoryBound(to: libraw_rawdata_t.self)
        let rawImagePtr = UnsafeRawPointer(rawdataPtr)
            .advanced(by: MemoryLayout<libraw_rawdata_t>.offset(of: \.raw_image)!)
            .assumingMemoryBound(to: UnsafeMutablePointer<UInt16>?.self).pointee
        guard rawImagePtr != nil else {
            return nil
        }

        // Convert raw CFA -> lr->image and apply LibRaw's exact per-channel / 2x2 DNG black-level subtraction.
        try check(libraw_raw2image(lr), stage: "raw2image")
        libraw_subtract_black(lr)

        let sizesPtr = base.advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.sizes)!)
            .assumingMemoryBound(to: libraw_image_sizes_t.self)
        let width = Int(sizesPtr.pointee.iwidth)
        let height = Int(sizesPtr.pointee.iheight)
        let flip = Int(sizesPtr.pointee.flip)
        guard width >= 8, height >= 8 else { return nil }

        let imagePtr = base.advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.image)!)
            .assumingMemoryBound(to: UnsafeMutablePointer<(UInt16, UInt16, UInt16, UInt16)>?.self).pointee
        guard let img4 = imagePtr else { return nil }

        let colorPtr = base.advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.color)!)
            .assumingMemoryBound(to: libraw_colordata_t.self)
        let maximum = Float(
            UnsafeRawPointer(colorPtr)
                .advanced(by: MemoryLayout<libraw_colordata_t>.offset(of: \.maximum)!)
                .assumingMemoryBound(to: UInt32.self).pointee
        )
        guard maximum > 16.0 else { return nil }

        // Read 2x2 Bayer pattern (LibRaw channel 3 = second Green -> map to 1 for shader, keep raw index for img4).
        let rawPat = (
            Int(libraw_COLOR(lr, 0, 0)),
            Int(libraw_COLOR(lr, 0, 1)),
            Int(libraw_COLOR(lr, 1, 0)),
            Int(libraw_COLOR(lr, 1, 1))
        )
        let shaderPat = SIMD4<UInt32>(
            UInt32(rawPat.0 == 3 ? 1 : rawPat.0),
            UInt32(rawPat.1 == 3 ? 1 : rawPat.1),
            UInt32(rawPat.2 == 3 ? 1 : rawPat.2),
            UInt32(rawPat.3 == 3 ? 1 : rawPat.3)
        )

        // Pack the active black-subtracted CFA pixel per site into contiguous [UInt16].
        let pixelCount = width * height
        var sumCh = SIMD3<Double>(0, 0, 0)
        var cntCh = SIMD3<Double>(0, 0, 0)
        let cfa = [UInt16](unsafeUninitializedCapacity: pixelCount) { dst, initCount in
            for y in 0..<height {
                let rowOff = y * width
                let pRow = (y & 1) == 0 ? (rawPat.0, rawPat.1) : (rawPat.2, rawPat.3)
                for x in 0..<width {
                    let c = (x & 1) == 0 ? pRow.0 : pRow.1
                    let px = img4[rowOff + x]
                    let val: UInt16
                    switch c {
                    case 0: val = px.0
                    case 1: val = px.1
                    case 2: val = px.2
                    default: val = px.3
                    }
                    dst[rowOff + x] = val
                }
            }
            initCount = pixelCount
        }
        if decodeMode == .autoWB {
            // Like LibRaw, leave out every 8x8 block with a clipped pixel: its colour isn't that of the scene.
            let clipped = maximum - 25
            for top in stride(from: 0, to: height, by: 8) {
                for left in stride(from: 0, to: width, by: 8) {
                    var sum = SIMD3<Double>(0, 0, 0)
                    var cnt = SIMD3<Double>(0, 0, 0)
                    var isClipped = false
                    for y in top..<min(top + 8, height) {
                        for x in left..<min(left + 8, width) {
                            let val = cfa[y * width + x]
                            if Float(val) > clipped { isClipped = true }
                            let c = Int(shaderPat[(y & 1) * 2 + (x & 1)])
                            sum[c] += Double(val)
                            cnt[c] += 1.0
                        }
                    }
                    if !isClipped {
                        sumCh += sum
                        cntCh += cnt
                    }
                }
            }
        }

        // Resolve white-balance multipliers normalized so min(wb) == 1.0 (matches LibRaw highlight=0 midtone exposure
        // while keeping unclipped Red/Blue channels strictly > 1.0 above Green clip ceiling!).
        let camMulT = UnsafeRawPointer(colorPtr)
            .advanced(by: MemoryLayout<libraw_colordata_t>.offset(of: \.cam_mul)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee
        let preMulT = UnsafeRawPointer(colorPtr)
            .advanced(by: MemoryLayout<libraw_colordata_t>.offset(of: \.pre_mul)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee

        var rawWB: SIMD3<Float>
        switch decodeMode {
        case .cameraWB:
            if camMulT.0 > 1e-4 && camMulT.1 > 1e-4 && camMulT.2 > 1e-4 {
                rawWB = SIMD3<Float>(camMulT.0, camMulT.1, camMulT.2)
            } else {
                rawWB = SIMD3<Float>(max(preMulT.0, 1e-4), max(preMulT.1, 1e-4), max(preMulT.2, 1e-4))
            }
        case .autoWB where sumCh.min() > 0:
            let avg = sumCh / cntCh
            rawWB = SIMD3<Float>(Float(avg.y / avg.x), 1.0, Float(avg.y / avg.z))
        case .physicalAmbient, .autoWB: // auto without an unclipped block to measure: daylight, like LibRaw
            if preMulT.0 > 1e-4 && preMulT.1 > 1e-4 && preMulT.2 > 1e-4 {
                rawWB = SIMD3<Float>(preMulT.0, preMulT.1, preMulT.2)
            } else {
                rawWB = SIMD3<Float>(1, 1, 1)
            }
        }
        let minWB = max(min(rawWB.x, min(rawWB.y, rawWB.z)), 1e-5)
        let wbGain = rawWB / minWB

        guard let camToWork = cameraToWorkingMatrix(lr.pointee.color.rgb_cam, colorSpace) else { return nil }

        let reconstructor = try BayerHDRReconstructor.shared()
        let image = try reconstructor.reconstruct(
            cfa: cfa,
            width: width,
            height: height,
            bayerPattern: shaderPat,
            maximum: maximum,
            wbGain: wbGain,
            camToWork: camToWork,
            flip: flip,
            colorSpace: colorSpace,
            metadata: metadata
        )
        return DecodedFrame(image: image, whiteBalance: SIMD4(wbGain.x, wbGain.y, wbGain.z, wbGain.y))
    }

    /// Composes cameraRGB -> sRGB (LibRaw rgb_cam) -> target WorkingColorSpace.
    private static func cameraToWorkingMatrix(
        _ rgbCam: ((Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float)), _ colorSpace: WorkingColorSpace
    ) -> [Float]? {
        guard let rgbCam = extract3x3From3x4(rgbCam) else { return nil }
        let srgbToWork = Spectral.matMul3(Spectral.xyzToWorkingMatrix(colorSpace), SpectralTables.srgbToXYZ)
        return Spectral.matMul3(srgbToWork, rgbCam.map { Float($0) })
    }

    /// The samples of a floating-point DNG after `unpack`, nil for integer files.
    private static func floatSamples(of lr: UnsafePointer<libraw_data_t>) -> (samples: UnsafePointer<Float>, channels: Int)? {
        if let p = lr.pointee.rawdata.float_image { return (UnsafePointer(p), 1) }
        if let p = lr.pointee.rawdata.float3_image { return (UnsafeRawPointer(p).assumingMemoryBound(to: Float.self), 3) }
        if let p = lr.pointee.rawdata.float4_image { return (UnsafeRawPointer(p).assumingMemoryBound(to: Float.self), 4) }
        return nil
    }

    /// Decodes a 16, 24 or 32-bit floating-point DNG, such as an HDR merge. The file's WhiteLevel becomes 1.0 and values above it
    /// are kept, so there is nothing for the highlight modes to do. Apart from that, white balance and colours follow LibRaw's
    /// processing of integer files. A float file's BaselineExposure counts too: Lightroom stores its HDR merges dark and says there by
    /// how much.
    ///
    /// `unpackedSize`: the samples are a `JPEGXLDNG` picture of that size instead of LibRaw's.
    private static func decodeFloatDNG(
        lr: UnsafeMutablePointer<libraw_data_t>,
        samples: UnsafePointer<Float>,
        channels: Int,
        unpackedSize: (width: Int, height: Int)? = nil,
        colorSpace: WorkingColorSpace,
        decodeMode: RawDecodeMode,
        fullSize: (width: Int, height: Int),
        metadata: RawImageMetadata
    ) throws -> DecodedFrame {
        let colors = Int(lr.pointee.idata.colors)
        let isMosaic = unpackedSize == nil && lr.pointee.idata.filters != 0
        guard colors == 1 || colors == 3, unpackedSize != nil || channels == (isMosaic ? 1 : colors) else {
            throw RawLoaderError.unsupportedFormat("floating-point DNG with \(colors) colors and \(channels) channels")
        }
        let sizes = lr.pointee.sizes
        let flip = Int(sizes.flip)
        let (w, h) = unpackedSize ?? (Int(sizes.width), Int(sizes.height))
        let (rawWidth, rawHeight) = unpackedSize ?? (Int(sizes.raw_width), Int(sizes.raw_height))
        let (top, left) = unpackedSize == nil ? (Int(sizes.top_margin), Int(sizes.left_margin)) : (0, 0)
        guard w > 0, h > 0, top + h <= rawHeight, left + w <= rawWidth else {
            throw RawLoaderError.unsupportedFormat("floating-point DNG with an active area outside the image")
        }

        // Black levels as written in the file: LibRaw's own fields round them to integers. macOS has applied them already.
        var (blackRows, blackColumns) = (1, 1)
        var black = [Float](repeating: 0, count: channels)
        var scale = [Float](repeating: 1, count: channels)
        if unpackedSize == nil {
            let blacks = latent_dng_black_levels(lr)!
            let commonBlack = lr.pointee.rawdata.color.dng_levels.dng_fblack
            (blackRows, blackColumns) = (max(Int(blacks[4]), 1), max(Int(blacks[5]), 1))
            let blackCount = blackRows * blackColumns * channels
            guard blackCount <= Int(LIBRAW_CBLACK_SIZE) - 6 else {
                throw RawLoaderError.unsupportedFormat("floating-point DNG with a \(blackRows)x\(blackColumns) black level pattern")
            }
            black = (0..<blackCount).map { commonBlack + blacks[$0 % channels] + blacks[6 + $0] }
            // WhiteLevel is 1.0 if the file has none.
            let whiteLevel = lr.pointee.rawdata.color.dng_levels.dng_whitelevel
            scale = try (0..<channels).map { c in
                let level = [whiteLevel.0, whiteLevel.1, whiteLevel.2][c]
                let highestBlack = stride(from: c, to: blackCount, by: channels).map { black[$0] }.max()!
                let range = Float(level > 0 ? level : max(whiteLevel.0, 1)) - highestBlack
                guard range > 0 else { throw RawLoaderError.unsupportedFormat("floating-point DNG with black level above white level") }
                return 1 / range
            }
        }
        /// Sensor value with black at 0 and white at 1.
        func sample(_ row: Int, _ column: Int, _ c: Int) -> Float {
            let v = samples[((row + top) * rawWidth + column + left) * channels + c]
            let b = black[((row % blackRows) * blackColumns + column % blackColumns) * channels + c]
            return v.isFinite ? max((v - b) * scale[c], 0) : 0
        }
        // The colour filter pattern repeats within 24 pixels: 2x8 for Bayer, 6x6 for X-Trans.
        let filter: [Int] = !isMosaic ? [] : (0..<24 * 24).map { i in
            let c = Int(libraw_COLOR(lr, Int32(i / 24), Int32(i % 24)))
            return c == 3 ? 1 : c // second green
        }

        var gain = SIMD3<Float>(repeating: 1)
        if colors == 3 {
            let camera = lr.pointee.rawdata.color.cam_mul
            let daylight = lr.pointee.rawdata.color.pre_mul
            gain = SIMD3(daylight.0, daylight.1, daylight.2)
            if decodeMode == .cameraWB && camera.0 > 1e-5 {
                gain = SIMD3(camera.0, camera.1, camera.2)
            } else if decodeMode != .physicalAmbient {
                // Grey world over all 8x8 blocks without a pixel at or above white, like LibRaw.
                var (sum, count) = (SIMD3<Double>(), SIMD3<Double>())
                for blockTop in stride(from: 0, to: h, by: 8) {
                    for blockLeft in stride(from: 0, to: w, by: 8) {
                        var (blockSum, blockCount, peak) = (SIMD3<Double>(), SIMD3<Double>(), Float(0))
                        for row in blockTop..<min(blockTop + 8, h) {
                            for column in blockLeft..<min(blockLeft + 8, w) {
                                for c in 0..<min(channels, 3) {
                                    let v = sample(row, column, c)
                                    let color = isMosaic ? filter[(row % 24) * 24 + column % 24] : c
                                    blockSum[color] += Double(v)
                                    blockCount[color] += 1
                                    peak = max(peak, v)
                                }
                            }
                        }
                        if peak < 1 {
                            sum += blockSum
                            count += blockCount
                        }
                    }
                }
                if sum.min() > 0 { gain = SIMD3<Float>(count / sum) }
            }
            gain = gain.min() > 1e-5 ? gain / gain.min() : SIMD3(repeating: 1)
        }

        var image: LinearImage
        if isMosaic {
            var mosaic = [Float](repeating: 0, count: w * h)
            for row in 0..<h {
                for column in 0..<w {
                    mosaic[row * w + column] = sample(row, column, 0) * gain[filter[(row % 24) * 24 + column % 24]]
                }
            }
            image = try demosaic(mosaic, width: w, height: h, with: lr, colorSpace: colorSpace)
        } else {
            let (width, height) = flip & 4 != 0 ? (h, w) : (w, h)
            let pixels = [Float](unsafeUninitializedCapacity: width * height * 4) { dst, initializedCount in
                for y in 0..<height {
                    for x in 0..<width {
                        let (row, column) = sensorPosition(x: x, y: y, sensorWidth: w, sensorHeight: h, flip: flip)
                        let i = (y * width + x) * 4
                        for c in 0..<3 { dst[i + c] = sample(row, column, channels == 1 ? 0 : c) * gain[c] }
                        dst[i + 3] = 1
                    }
                }
                initializedCount = width * height * 4
            }
            image = LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: pixels)
        }

        // One channel has no colour matrix.
        let matrix = colors == 3 ? cameraToWorkingMatrix(lr.pointee.rawdata.color.rgb_cam, colorSpace) : nil
        // LibRaw's value for a file without the tag is -999.
        let baseline = metadata.isFloatHDRSource ? lr.pointee.color.dng_levels.baseline_exposure : 0
        let exposure = abs(baseline) < 20 ? exp2(baseline) : 1
        let m = (matrix ?? [1, 0, 0, 0, 1, 0, 0, 0, 1]).map { $0 * exposure }
        var peak: Float = 0
        image.pixels.withUnsafeMutableBufferPointer { px in
            for i in stride(from: 0, to: px.count, by: 4) {
                let (r, g, b) = (px[i], px[i + 1], px[i + 2])
                px[i] = max(m[0] * r + m[1] * g + m[2] * b, 0)
                px[i + 1] = max(m[3] * r + m[4] * g + m[5] * b, 0)
                px[i + 2] = max(m[6] * r + m[7] * g + m[8] * b, 0)
                peak = max(peak, px[i], px[i + 1], px[i + 2])
            }
        }
        var metadata = metadata
        metadata.peakLinearValue = peak
        if unpackedSize == nil, fullSize.width != image.width || fullSize.height != image.height {
            metadata.fullWidth = fullSize.width
            metadata.fullHeight = fullSize.height
        }
        image.metadata = metadata
        return DecodedFrame(image: image, whiteBalance: colors == 3 ? SIMD4(gain.x, gain.y, gain.z, gain.y) : nil)
    }

    /// Has LibRaw demosaic white-balanced values of any size. It only works on 16-bit integers, so it gets their square roots:
    /// linear steps would be too coarse in the shadows next to a highlight far over 1.0.
    private static func demosaic(
        _ mosaic: [Float], width: Int, height: Int, with lr: UnsafeMutablePointer<libraw_data_t>, colorSpace: WorkingColorSpace
    ) throws -> LinearImage {
        let peak = max(mosaic.max() ?? 0, 1e-6)
        var encoded = mosaic.map { UInt16(($0 / peak).squareRoot() * 65535 + 0.5) }

        // `dcraw_process` starts from `rawdata`. The values are ready, so everything but the demosaicing is off.
        lr.pointee.rawdata.sizes.raw_width = UInt16(width)
        lr.pointee.rawdata.sizes.raw_height = UInt16(height)
        lr.pointee.rawdata.sizes.raw_pitch = UInt32(width * MemoryLayout<UInt16>.stride)
        lr.pointee.rawdata.sizes.top_margin = 0
        lr.pointee.rawdata.sizes.left_margin = 0
        latent_clear_black_level(lr)
        lr.pointee.rawdata.color.maximum = 65535
        lr.pointee.params.user_mul = (1, 1, 1, 1)
        lr.pointee.params.use_camera_wb = 0
        lr.pointee.params.use_auto_wb = 0
        lr.pointee.params.output_color = 0 // camera colours
        libraw_set_highlight(lr, 0)
        try encoded.withUnsafeMutableBufferPointer { buffer in
            lr.pointee.rawdata.raw_image = buffer.baseAddress
            defer { lr.pointee.rawdata.raw_image = nil }
            try check(libraw_dcraw_process(lr), stage: "dcraw_process")
        }

        var image = try processedImage(of: lr, colorSpace: colorSpace)
        image.pixels.withUnsafeMutableBufferPointer { px in
            for i in px.indices where i % 4 != 3 { px[i] *= px[i] * peak }
        }
        return image
    }

    /// Merges 2 or more exposure-bracketed RAW/HDR files into a single unbounded scene-referred float32 HDR `LinearImage`
    /// using EXIF EV ratios verified photometrically across midtones and photon-shot-noise + Hermite anti-clip weighting.
    /// All frames get the white balance of the reference frame, the middle exposure.
    public static func mergeExposureBrackets(
        urls: [URL],
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        decodeMode: RawDecodeMode = .cameraWB,
        highlightMode: RawHighlightMode = .clip
    ) throws -> LinearImage {
        guard urls.count >= 2 else {
            throw RawLoaderError.unsupportedFormat("Exposure bracket merge requires at least 2 images (got \(urls.count)).")
        }
        func decodeFrame(_ url: URL, whiteBalance: SIMD4<Float>? = nil) throws -> DecodedFrame {
            try decode(
                url: url, colorSpace: colorSpace, decodeMode: decodeMode, highlightMode: highlightMode,
                whiteBalance: whiteBalance, wantsSensorLevels: true
            )
        }
        var frames = try urls.map { try decodeFrame($0) }
        let reference = exposureOrder(frames.map(\.image)).order[frames.count / 2]
        if let wb = frames[reference].whiteBalance {
            for i in frames.indices {
                guard let own = frames[i].whiteBalance, simd_reduce_max(simd_abs(own / own.y - wb / wb.y)) > 1e-3 else { continue }
                frames[i] = try decodeFrame(urls[i], whiteBalance: wb)
            }
        }
        return try mergeExposureBrackets(images: frames.map(\.image), sensorLevels: frames.map(\.sensorLevels))
    }

    /// Merges 2 or more aligned linear `LinearImage` exposure brackets into an unbounded float32 HDR `LinearImage`.
    public static func mergeExposureBrackets(images: [LinearImage]) throws -> LinearImage {
        try mergeExposureBrackets(images: images, sensorLevels: images.map { _ in nil })
    }

    /// Orders brackets from dark to bright. Clipped pixels count as 1.0 instead of being left out: more exposure can then only
    /// raise the mean. Without them a mostly clipped bracket is judged by its shadows alone and passes for the darkest.
    private static func exposureOrder(_ images: [LinearImage]) -> (order: [Int], levels: [Double]) {
        let levels = images.map { img in
            var sum = 0.0
            var cnt = 0.0
            for p in stride(from: 0, to: img.pixelCount, by: max(1, img.pixelCount / 16384)) {
                let idx = p * 4
                let y = 0.2126 * Double(img.pixels[idx]) + 0.7152 * Double(img.pixels[idx + 1]) + 0.0722 * Double(img.pixels[idx + 2])
                if y.isFinite {
                    sum += min(max(y, 0.0), 1.0)
                    cnt += 1.0
                }
            }
            return cnt > 0 ? (sum / cnt) : 0.18
        }
        return (images.indices.sorted { levels[$0] < levels[$1] }, levels)
    }

    private static func mergeExposureBrackets(images: [LinearImage], sensorLevels: [[UInt8]?]) throws -> LinearImage {
        guard images.count >= 2 else {
            throw RawLoaderError.unsupportedFormat("Exposure bracket merge requires at least 2 images (got \(images.count)).")
        }
        let w = images[0].width
        let h = images[0].height
        let cs = images[0].colorSpace
        for img in images.dropFirst() {
            guard img.width == w && img.height == h else {
                throw RawLoaderError.unsupportedFormat("Bracket dimensions mismatch: expected \(w)x\(h), got \(img.width)x\(img.height).")
            }
        }

        let pixelCount = w * h
        let strideStep = max(1, pixelCount / 16384)
        let (sortedIndices, levels) = exposureOrder(images)
        let ordered = sortedIndices.map { images[$0] }
        let sensor = sortedIndices.map { sensorLevels[$0] ?? [] } // empty: unknown
        let refIdx = ordered.count / 2 // middle exposure as 1.0x reference anchor
        let refImg = ordered[refIdx]

        // Compute relative linear exposure multiplier e_i = E_i / E_ref (using EXIF EV with photometric verification).
        func exifExposureScore(_ m: RawImageMetadata) -> Double? {
            guard let t = m.shutterSeconds, t > 0 else { return nil }
            let iso = Double(m.iso ?? 100.0)
            let ap = Double(m.aperture ?? 2.8)
            guard iso > 0 && ap > 0 else { return nil }
            return Double(t) * (iso / 100.0) / (ap * ap)
        }

        // Neither a clipped channel nor its surroundings may take part, even if the brightness looks fine: the channel is too
        // dim in one frame only, so a coloured lamp would give a wrong ratio.
        func isUsable(_ i: Int, _ p: Int) -> Bool {
            let px = ordered[i].pixels
            return max(px[p * 4], px[p * 4 + 1], px[p * 4 + 2]) < 0.75 && (sensor[i].isEmpty || sensor[i][p] < 191)
        }

        func photometricRatio(_ i: Int) -> Double? {
            let (img, ref) = (ordered[i], refImg)
            var ratios: [Double] = []
            ratios.reserveCapacity(4096)
            for p in stride(from: 0, to: pixelCount, by: strideStep) {
                let idx = p * 4
                let a = 0.2126 * Double(img.pixels[idx]) + 0.7152 * Double(img.pixels[idx + 1]) + 0.0722 * Double(img.pixels[idx + 2])
                let b = 0.2126 * Double(ref.pixels[idx]) + 0.7152 * Double(ref.pixels[idx + 1]) + 0.0722 * Double(ref.pixels[idx + 2])
                if a > 0.03 && b > 0.03 && isUsable(i, p) && isUsable(refIdx, p) {
                    ratios.append(a / b)
                }
            }
            guard ratios.count >= 16 else { return nil }
            ratios.sort()
            return ratios[ratios.count / 2]
        }

        let refExif = exifExposureScore(refImg.metadata)
        var relExposures = [Double](repeating: 1.0, count: ordered.count)
        for i in ordered.indices where i != refIdx {
            let photoR = photometricRatio(i)
            if let r0 = refExif, let ri = exifExposureScore(ordered[i].metadata), r0 > 0, ri > 0 {
                let exifR = ri / r0
                if let pr = photoR, abs(log2(max(pr / exifR, 1e-6))) > 0.12 {
                    relExposures[i] = pr
                } else {
                    relExposures[i] = exifR
                }
            } else if let pr = photoR {
                relExposures[i] = pr
            } else {
                // Fallback for completely non-overlapping extreme brackets without EXIF: ratio of mean levels.
                relExposures[i] = max(levels[sortedIndices[i]] / max(levels[sortedIndices[refIdx]], 1e-6), 1e-4)
            }
        }

        // Optimal variance-weighted linear merge with Hermite anti-clip roll-off (0.78 -> 0.96).
        let nBrackets = ordered.count
        let invExp = relExposures.map { Float(1.0 / max($0, 1e-6)) }
        let snrWeight = relExposures.map { Float(($0 * $0) / ($0 + 0.02)) }
        let rgbaCount = pixelCount * 4
        var peak: Float = 0.0

        let merged = [Float](unsafeUninitializedCapacity: rgbaCount) { dst, initCount in
            for p in 0..<pixelCount {
                let idx = p * 4
                var accR: Float = 0.0
                var accG: Float = 0.0
                var accB: Float = 0.0
                var wSum: Float = 0.0

                for b in 0..<nBrackets {
                    let px = ordered[b].pixels
                    let r = max(0.0, px[idx])
                    let g = max(0.0, px[idx + 1])
                    let bl = max(0.0, px[idx + 2])
                    let m = max(max(r, max(g, bl)), sensor[b].isEmpty ? 0 : Float(sensor[b][p]) / 255)
                    let clipW: Float
                    if m >= 0.96 {
                        clipW = 0.0
                    } else if m <= 0.78 {
                        clipW = 1.0
                    } else {
                        let t = (m - 0.78) / 0.18
                        clipW = 1.0 - t * t * (3.0 - 2.0 * t)
                    }
                    let w = clipW * snrWeight[b]
                    if w > 0.0 {
                        let s = invExp[b]
                        accR += (r * s) * w
                        accG += (g * s) * w
                        accB += (bl * s) * w
                        wSum += w
                    }
                }

                let outR: Float
                let outG: Float
                let outB: Float
                if wSum > 1e-9 {
                    let invW = 1.0 / wSum
                    outR = accR * invW
                    outG = accG * invW
                    outB = accB * invW
                } else {
                    // All brackets clipped (e.g. direct sun core): use darkest bracket (index 0) scaled cleanly.
                    let darkPx = ordered[0].pixels
                    let s = invExp[0]
                    outR = max(0.0, darkPx[idx]) * s
                    outG = max(0.0, darkPx[idx + 1]) * s
                    outB = max(0.0, darkPx[idx + 2]) * s
                }
                dst[idx] = outR
                dst[idx + 1] = outG
                dst[idx + 2] = outB
                dst[idx + 3] = 1.0
                let mx = max(outR, max(outG, outB))
                if mx > peak { peak = mx }
            }
            initCount = rgbaCount
        }

        var meta = refImg.metadata
        meta.isFloatHDRSource = true
        meta.peakLinearValue = peak
        return LinearImage(width: w, height: h, colorSpace: cs, pixels: merged, metadata: meta)
    }

    /// Loads an OpenEXR or 32-bit float TIFF into an unbounded scene-linear
    /// float32 `LinearImage` using native macOS CoreImage + extended-range linear `CGColorSpace`.
    public static func loadFloatHDRImage(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        baseMetadata: RawImageMetadata = RawImageMetadata(isFloatHDRSource: true)
    ) throws -> LinearImage {
        let targetCS = colorSpace.linearCGColorSpace
        let ciOptions: [CIImageOption: Any] = [
            .applyOrientationProperty: true,
            .toneMapHDRtoSDR: false
        ]

        guard let ciImage = CIImage(contentsOf: url, options: ciOptions) else {
            throw RawLoaderError.unsupportedFormat("CoreImage could not open HDR image at \(url.lastPathComponent)")
        }

        let extent = ciImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else {
            throw RawLoaderError.unsupportedFormat("Invalid HDR image dimensions \(width)x\(height)")
        }
        let (pixelCount, pixOverflow) = width.multipliedReportingOverflow(by: height)
        let (rgbaCount, rgbaOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4 * MemoryLayout<Float>.size)
        guard !pixOverflow, !rgbaOverflow, !rowOverflow else {
            throw RawLoaderError.unsupportedFormat("HDR image dimensions overflow: \(width)x\(height)")
        }

        let ciContext = CIContext(options: [
            .workingColorSpace: targetCS,
            .workingFormat: CIFormat.RGBAf,
            .cacheIntermediates: false
        ])

        var rgba = [Float](repeating: 0.0, count: rgbaCount)
        rgba.withUnsafeMutableBytes { dst in
            ciContext.render(
                ciImage,
                toBitmap: dst.baseAddress!,
                rowBytes: rowBytes,
                bounds: extent,
                format: .RGBAf,
                colorSpace: targetCS
            )
        }

        var peak: Float = 0.0
        for i in stride(from: 0, to: rgbaCount, by: 4) {
            for c in 0..<3 {
                let v = rgba[i + c]
                if !v.isFinite {
                    rgba[i + c] = 0.0
                } else if v > peak {
                    peak = v
                }
            }
            rgba[i + 3] = 1.0
        }

        var meta = baseMetadata
        meta.isFloatHDRSource = true
        meta.peakLinearValue = peak
        return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: rgba, metadata: meta)
    }

    /// Backward-compatible overload mapping `useCameraWB` to `.cameraWB` or `.autoWB`.
    public static func load(
        url: URL,
        colorSpace: WorkingColorSpace = .linearDisplayP3,
        useCameraWB: Bool
    ) throws -> LinearImage {
        try load(url: url, colorSpace: colorSpace, decodeMode: useCameraWB ? .cameraWB : .autoWB, highlightMode: .clip)
    }

    /// Extracts EXIF exposure/lens fields and computes `(asShotKelvin, asShotDuv)` following
    /// Adobe DNG Spec Ch. 6 (dual-illuminant `ColorMatrix1/2`, falling back to `cam_xyz` or `rgb_cam`).
    /// Takes `UnsafePointer<libraw_data_t>` (never by-value) because `libraw_data_t` exceeds 300 KB
    /// and would overflow Swift Concurrency's 512 KB worker thread stacks if copied.
    private static func extractMetadata(
        from lr: UnsafePointer<libraw_data_t>,
        decodeMode: RawDecodeMode,
        highlightMode: RawHighlightMode
    ) -> RawImageMetadata {
        let otherPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.other)!)
            .assumingMemoryBound(to: libraw_imgother_t.self)
        let idataPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.idata)!)
            .assumingMemoryBound(to: libraw_iparams_t.self)
        let colorPtr = UnsafeRawPointer(lr).advanced(by: MemoryLayout<libraw_data_t>.offset(of: \.color)!)
            .assumingMemoryBound(to: libraw_colordata_t.self)

        let rawShutter = otherPtr.pointee.shutter
        let rawISO = otherPtr.pointee.iso_speed
        let rawAperture = otherPtr.pointee.aperture
        let rawFocal = otherPtr.pointee.focal_len

        let shutter = rawShutter > 0 && rawShutter.isFinite ? rawShutter : nil
        let iso = rawISO > 0 && rawISO.isFinite ? rawISO : nil
        let aperture = rawAperture > 0 && rawAperture.isFinite ? rawAperture : nil
        let focal = rawFocal > 0 && rawFocal.isFinite ? rawFocal : nil
        let focal35 = lr.pointee.lens.FocalLengthIn35mmFormat
        let make = cStringField(idataPtr.pointee.make)
        let model = cStringField(idataPtr.pointee.model)

        let (cct, duv) = extractAsShotCCTDuv(colorPtr: colorPtr)
        return RawImageMetadata(
            decodeMode: decodeMode,
            highlightMode: highlightMode,
            isFloatHDRSource: false,
            peakLinearValue: nil,
            asShotKelvin: cct,
            asShotDuv: duv,
            shutterSeconds: shutter,
            iso: iso,
            aperture: aperture,
            focalLengthMm: focal,
            focalLengthIn35mm: focal35 > 0 ? Float(focal35) : nil,
            cameraMake: make,
            cameraModel: model
        )
    }

    private static func cStringField<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { raw -> String? in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
            let len = strnlen(ptr, raw.count)
            guard len > 0 else { return nil }
            let str = String(decoding: raw.prefix(len), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return str.isEmpty ? nil : str
        }
    }

    private static func extractAsShotCCTDuv(colorPtr: UnsafePointer<libraw_colordata_t>) -> (Float?, Float?) {
        let base = UnsafeRawPointer(colorPtr)
        func fieldPtr<F>(_ keyPath: KeyPath<libraw_colordata_t, F>) -> UnsafePointer<F> {
            base.advanced(by: MemoryLayout<libraw_colordata_t>.offset(of: keyPath)!)
                .assumingMemoryBound(to: F.self)
        }

        let camMulTuple = fieldPtr(\.cam_mul).pointee
        let dngLevelsPtr = fieldPtr(\.dng_levels)
        let asShotTuple = UnsafeRawPointer(dngLevelsPtr)
            .advanced(by: MemoryLayout<libraw_dng_levels_t>.offset(of: \.asshotneutral)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee
        let analogBalTuple = UnsafeRawPointer(dngLevelsPtr)
            .advanced(by: MemoryLayout<libraw_dng_levels_t>.offset(of: \.analogbalance)!)
            .assumingMemoryBound(to: (Float, Float, Float, Float).self).pointee

        let cmul = (Double(camMulTuple.0), Double(camMulTuple.1), Double(camMulTuple.2))
        let asShotN = (Double(asShotTuple.0), Double(asShotTuple.1), Double(asShotTuple.2))
        let camNeutral: SIMD3<Double>
        if asShotN.0 > 1e-6 && asShotN.1 > 1e-6 && asShotN.2 > 1e-6 {
            camNeutral = SIMD3<Double>(asShotN.0, asShotN.1, asShotN.2)
        } else if cmul.0 > 1e-6 && cmul.1 > 1e-6 && cmul.2 > 1e-6 {
            camNeutral = SIMD3<Double>(1.0 / cmul.0, 1.0 / cmul.1, 1.0 / cmul.2)
        } else {
            return (nil, nil)
        }

        // 1. Adobe DNG Spec Ch. 6 dual-illuminant solver when ColorMatrix1 & ColorMatrix2 are populated.
        let dngColorTuple = fieldPtr(\.dng_color).pointee
        let dng0 = dngColorTuple.0
        let dng1 = dngColorTuple.1
        if let t1 = exifLightSourceKelvin(dng0.illuminant),
           let cm1 = extract3x3(dng0.colormatrix),
           isInvertible3x3(cm1) {
            let ab = analogBalance3(analogBalTuple)
            let m1 = composeDNGMatrix(ab: ab, cc: extract3x3(dng0.calibration), cm: cm1)
            if let t2 = exifLightSourceKelvin(dng1.illuminant),
               let cm2 = extract3x3(dng1.colormatrix),
               isInvertible3x3(cm2),
               abs(t1 - t2) > 50.0 {
                let m2 = composeDNGMatrix(ab: ab, cc: extract3x3(dng1.calibration), cm: cm2)
                var tEst = 5500.0
                var lastResult: (Float, Float)? = nil
                let invT1 = 1.0 / t1
                let invT2 = 1.0 / t2
                for _ in 0..<10 {
                    let g = max(0.0, min(1.0, (1.0 / tEst - invT2) / (invT1 - invT2)))
                    var mInterp = [Double](repeating: 0.0, count: 9)
                    for k in 0..<9 {
                        mInterp[k] = g * m1[k] + (1.0 - g) * m2[k]
                    }
                    guard let xyz = solveLinear3x3(mInterp, camNeutral),
                          let est = Spectral.xyzToCCTDuv(xyz) else {
                        break
                    }
                    lastResult = est
                    let nextT = Double(est.kelvin)
                    if abs(nextT - tEst) < 0.25 { break }
                    tEst = nextT
                }
                if let r = lastResult {
                    return (r.0, r.1)
                }
            } else if let xyz = solveLinear3x3(m1, camNeutral),
                      let est = Spectral.xyzToCCTDuv(xyz) {
                return (est.kelvin, est.duv)
            }
        }

        // 2. Single-matrix RAW path via LibRaw `cam_xyz` (XYZ_D65 -> CameraRGB).
        if let camXYZ = extract3x3(fieldPtr(\.cam_xyz).pointee),
           let xyz = solveLinear3x3(camXYZ, camNeutral),
           let est = Spectral.xyzToCCTDuv(xyz) {
            return (est.kelvin, est.duv)
        }

        // 3. Fallback via LibRaw `rgb_cam * (pre_mul / cam_mul)` -> sRGB -> XYZ.
        let preMulTuple = fieldPtr(\.pre_mul).pointee
        let pmul = (Double(preMulTuple.0), Double(preMulTuple.1), Double(preMulTuple.2))
        if let rgbCam = extract3x3From3x4(fieldPtr(\.rgb_cam).pointee),
           pmul.0 > 1e-6 && pmul.1 > 1e-6 && pmul.2 > 1e-6 {
            let ratio = SIMD3<Double>(
                pmul.0 * camNeutral.x,
                pmul.1 * camNeutral.y,
                pmul.2 * camNeutral.z
            )
            let srgb = mul3x3Vec(rgbCam, ratio)
            let s2x = SpectralTables.srgbToXYZ.map { Double($0) }
            let xyz = mul3x3Vec(s2x, srgb)
            if let est = Spectral.xyzToCCTDuv(xyz) {
                return (est.kelvin, est.duv)
            }
        }
        return (nil, nil)
    }

    private static func exifLightSourceKelvin(_ code: UInt16) -> Double? {
        switch code {
        case 1, 4, 9: return 5500.0   // Daylight / Flash / Fine weather
        case 2: return 4200.0         // Fluorescent
        case 3, 17: return 2856.0     // Tungsten / Standard Light A
        case 10, 21: return 6504.0    // Cloudy / D65
        case 11, 22: return 7504.0    // Shade / D75
        case 18: return 4874.0        // Standard Light B
        case 19: return 6774.0        // Standard Light C
        case 20: return 5503.0        // D55
        case 23: return 5003.0        // D50
        case 24: return 3200.0        // ISO Studio Tungsten
        default: return nil
        }
    }

    private static func analogBalance3(_ ab: (Float, Float, Float, Float)) -> SIMD3<Double> {
        SIMD3<Double>(
            ab.0 > 1e-6 && ab.0.isFinite ? Double(ab.0) : 1.0,
            ab.1 > 1e-6 && ab.1.isFinite ? Double(ab.1) : 1.0,
            ab.2 > 1e-6 && ab.2.isFinite ? Double(ab.2) : 1.0
        )
    }

    private static func extract3x3(_ m: ((Float, Float, Float), (Float, Float, Float), (Float, Float, Float), (Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func extract3x3(_ m: ((Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func extract3x3From3x4(_ m: ((Float, Float, Float, Float), (Float, Float, Float, Float), (Float, Float, Float, Float))) -> [Double]? {
        let out = [
            Double(m.0.0), Double(m.0.1), Double(m.0.2),
            Double(m.1.0), Double(m.1.1), Double(m.1.2),
            Double(m.2.0), Double(m.2.1), Double(m.2.2)
        ]
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        let norm = out.reduce(0.0) { $0 + abs($1) }
        return norm > 1e-6 ? out : nil
    }

    private static func composeDNGMatrix(ab: SIMD3<Double>, cc: [Double]?, cm: [Double]) -> [Double] {
        var m = cm
        if let cc, isInvertible3x3(cc) {
            var prod = [Double](repeating: 0.0, count: 9)
            for r in 0..<3 {
                for c in 0..<3 {
                    prod[r * 3 + c] = cc[r * 3 + 0] * cm[0 * 3 + c]
                        + cc[r * 3 + 1] * cm[1 * 3 + c]
                        + cc[r * 3 + 2] * cm[2 * 3 + c]
                }
            }
            m = prod
        }
        for c in 0..<3 {
            m[0 * 3 + c] *= ab.x
            m[1 * 3 + c] *= ab.y
            m[2 * 3 + c] *= ab.z
        }
        return m
    }

    private static func isInvertible3x3(_ m: [Double]) -> Bool {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        return det.isFinite && abs(det) > 1e-9
    }

    private static func mul3x3Vec(_ m: [Double], _ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(
            m[0] * v.x + m[1] * v.y + m[2] * v.z,
            m[3] * v.x + m[4] * v.y + m[5] * v.z,
            m[6] * v.x + m[7] * v.y + m[8] * v.z
        )
    }

    private static func solveLinear3x3(_ m: [Double], _ b: SIMD3<Double>) -> SIMD3<Double>? {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard det.isFinite && abs(det) > 1e-9 else { return nil }
        let inv = 1.0 / det
        let x = ((m[4] * m[8] - m[5] * m[7]) * b.x + (m[2] * m[7] - m[1] * m[8]) * b.y + (m[1] * m[5] - m[2] * m[4]) * b.z) * inv
        let y = ((m[5] * m[6] - m[3] * m[8]) * b.x + (m[0] * m[8] - m[2] * m[6]) * b.y + (m[2] * m[3] - m[0] * m[5]) * b.z) * inv
        let z = ((m[3] * m[7] - m[4] * m[6]) * b.x + (m[1] * m[6] - m[0] * m[7]) * b.y + (m[0] * m[4] - m[1] * m[3]) * b.z) * inv
        guard x.isFinite && y.isFinite && z.isFinite else { return nil }
        return SIMD3<Double>(x, y, z)
    }

    static func unpackBitmap16(
        width: Int,
        height: Int,
        colors: Int,
        dataSize: Int,
        rawBytes: UnsafeRawPointer,
        colorSpace: WorkingColorSpace,
        scale: Float = 1.0
    ) throws -> LinearImage {
        guard width > 0, height > 0 else {
            throw RawLoaderError.unsupportedFormat("Invalid RAW dimensions \(width)x\(height)")
        }
        guard colors == 1 || colors == 3 else {
            throw RawLoaderError.unsupportedFormat("Unsupported channel count \(colors)")
        }
        let (pixelCount, pixOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixOverflow, pixelCount > 0 else {
            throw RawLoaderError.unsupportedFormat("RAW dimensions overflow: \(width)x\(height)")
        }
        let (sampleCount, sampleOverflow) = pixelCount.multipliedReportingOverflow(by: colors)
        let (expectedBytes, byteOverflow) = sampleCount.multipliedReportingOverflow(by: MemoryLayout<UInt16>.stride)
        let (rgbaCount, rgbaOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !sampleOverflow, !byteOverflow, !rgbaOverflow else {
            throw RawLoaderError.unsupportedFormat("RAW buffer byte count overflow for \(width)x\(height)x\(colors)")
        }
        guard dataSize >= expectedBytes else {
            throw RawLoaderError.unsupportedFormat(
                "Decoded RAW buffer size \(dataSize) smaller than expected \(expectedBytes) bytes"
            )
        }

        let srcU16 = rawBytes.bindMemory(to: UInt16.self, capacity: sampleCount)
        let sampleScale: Float = (1.0 / 65535.0) * (scale.isFinite && scale > 0 ? scale : 1.0)
        // Every element is written below, so skip the zero/one fill of a 194-678 MB buffer.
        let rgba = [Float](unsafeUninitializedCapacity: rgbaCount) { dst, initializedCount in
            if colors == 1 {
                for i in 0..<pixelCount {
                    let v = Float(srcU16[i]) * sampleScale
                    let d = i * 4
                    dst[d] = v
                    dst[d + 1] = v
                    dst[d + 2] = v
                    dst[d + 3] = 1.0
                }
            } else {
                for i in 0..<pixelCount {
                    let s = i * 3
                    let d = i * 4
                    dst[d] = Float(srcU16[s]) * sampleScale
                    dst[d + 1] = Float(srcU16[s + 1]) * sampleScale
                    dst[d + 2] = Float(srcU16[s + 2]) * sampleScale
                    dst[d + 3] = 1.0
                }
            }
            initializedCount = rgbaCount
        }

        return LinearImage(
            width: width,
            height: height,
            colorSpace: colorSpace,
            pixels: rgba,
            metadata: RawImageMetadata(peakLinearValue: scale)
        )
    }

    /// Generates a synthetic linear HDR calibration chart (exposure ramp, color patches, and +6 EV specular lights)
    /// for testing spectral curves, halation, and crystal grain without needing a RAW file.
    public static func makeSyntheticChart(
        width: Int = 1200,
        height: Int = 800,
        colorSpace: WorkingColorSpace = .linearDisplayP3
    ) -> LinearImage {
        precondition(width > 0 && height > 0, "Synthetic chart dimensions must be positive")
        var pixels = [Float](repeating: 0.0, count: width * height * 4)

        let swatches: [(Float, Float, Float)] = [
            (0.60, 0.08, 0.06), // deep red
            (0.10, 0.50, 0.14), // foliage green
            (0.06, 0.16, 0.65), // cobalt blue
            (0.75, 0.58, 0.10), // tungsten gold
            (0.08, 0.55, 0.62), // cyan neon
            (0.68, 0.12, 0.48), // magenta neon
            (0.45, 0.28, 0.20), // skin midtone
            (0.18, 0.18, 0.18)  // 18% middle gray
        ]

        let rampHeight = height / 4
        let patchBottom = height / 2

        // Specular HDR lamps in the lower half (dark night scene + bright sources for halation testing).
        let lights: [(cx: Float, cy: Float, r: Float, color: (Float, Float, Float))] = [
            (Float(width) * 0.25, Float(height) * 0.75, Float(min(width, height)) * 0.035, (24.0, 16.0, 8.0)),
            (Float(width) * 0.50, Float(height) * 0.75, Float(min(width, height)) * 0.040, (32.0, 32.0, 32.0)),
            (Float(width) * 0.75, Float(height) * 0.75, Float(min(width, height)) * 0.030, (28.0, 5.0, 14.0))
        ]

        for y in 0..<height {
            for x in 0..<width {
                var r: Float = 0.004
                var g: Float = 0.005
                var b: Float = 0.008

                if y < rampHeight {
                    // 10-stop logarithmic gray ramp: -6 EV to +4 EV relative to 0.18 middle gray.
                    let t = Float(x) / Float(max(width - 1, 1))
                    let stops = -6.0 + t * 10.0
                    let v = 0.18 * powf(2.0, stops)
                    r = v; g = v; b = v
                } else if y < patchBottom {
                    let idx = min((x * swatches.count) / width, swatches.count - 1)
                    let s = swatches[idx]
                    r = s.0; g = s.1; b = s.2
                } else {
                    let fx = Float(x)
                    let fy = Float(y)
                    for light in lights {
                        let dx = fx - light.cx
                        let dy = fy - light.cy
                        let dist2 = dx * dx + dy * dy
                        if dist2 <= light.r * light.r {
                            r += light.color.0
                            g += light.color.1
                            b += light.color.2
                        }
                    }
                }

                let idx = (y * width + x) * 4
                pixels[idx] = r
                pixels[idx + 1] = g
                pixels[idx + 2] = b
                pixels[idx + 3] = 1.0
            }
        }

        return LinearImage(width: width, height: height, colorSpace: colorSpace, pixels: pixels)
    }

    private static func check(_ code: Int32, stage: String) throws {
        guard code == 0 else {
            throw RawLoaderError.libRawError(
                stage: stage,
                code: code,
                message: String(cString: libraw_strerror(code))
            )
        }
    }
}
