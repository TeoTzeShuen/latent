import CryptoKit
import Foundation
import Metal

public struct GPUInfo: Sendable {
    public let name: String
    public let recommendedMaxWorkingSetMB: UInt64
    public let hasUnifiedMemory: Bool
    public let maxThreadgroupMemoryBytes: Int
    public let shaderCacheHit: Bool
}

public enum MetalContextError: Error, LocalizedError {
    case noMetalDevice
    case cannotCreateCommandQueue
    case missingShaderResource(String)
    case missingKernelFunction(String)

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice:
            return "No Metal-capable GPU device found"
        case .cannotCreateCommandQueue:
            return "Failed to create MTLCommandQueue"
        case let .missingShaderResource(name):
            return "Could not locate bundled Metal shader '\(name).metal'"
        case let .missingKernelFunction(name):
            return "Metal compute function '\(name)' not found in compiled library"
        }
    }
}

public enum RenderBlendMode: Sendable {
    case opaque
    case alpha
    case premultipliedAlpha
    case additive
}

/// Manages the Metal device, command queue, runtime MSL compilation, and on-disk `MTLBinaryArchive` cache.
public final class MetalContext: @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let library: MTLLibrary
    public let binaryArchive: MTLBinaryArchive?
    public let cacheURL: URL
    public let shaderCacheHit: Bool

    private let archiveLock = NSLock()
    private static let globalArchiveIOLock = NSLock()
    private var archiveDirty: Bool = false

    /// Shared MSL utility fragments always prepended ahead of feature shaders so kernels in
    /// `SilverHalide.metal` and `Microscope3D.metal` are independent of feature shader load order.
    public static let sharedShaderNames: [String] = ["CrystalCommon"]

    /// Default feature shader modules compiled into the runtime Metal library.
    public static let defaultShaderNames: [String] = [
        "Passthrough",
        "FilmMacro",
        "HalationFFT",
        "BayerHDR",
        "SilverHalide",
        "DisplayBlit",
        "CropResample",
        "Microscope3D"
    ]

    public init(shaderNames: [String] = MetalContext.defaultShaderNames, cacheDirectory: URL? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MetalContextError.noMetalDevice
        }
        guard let queue = device.makeCommandQueue() else {
            throw MetalContextError.cannotCreateCommandQueue
        }

        // Prepend shared MSL helpers before feature shaders so individual shader modules never
        // depend on implicit concatenation order.
        let orderedNames = Self.sharedShaderNames + shaderNames.filter { !Self.sharedShaderNames.contains($0) }
        var combinedSource = ""
        for name in orderedNames {
            guard let url = Bundle.module.url(forResource: name, withExtension: "metal", subdirectory: "Shaders") else {
                throw MetalContextError.missingShaderResource(name)
            }
            let src = try String(contentsOf: url, encoding: .utf8)
            combinedSource += "\n// --- \(name).metal ---\n" + src + "\n"
        }

        let compileOptions = MTLCompileOptions()
        compileOptions.mathMode = .fast
        let library = try device.makeLibrary(source: combinedSource, options: compileOptions)

        // Key binary archive on shader source + GPU name + macOS version.
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let fingerprint = "\(device.name)|\(osVersion)|\(combinedSource)"
        let digest = SHA256.hash(data: Data(fingerprint.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()

        let baseCacheDir = cacheDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FilmSimulation", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseCacheDir, withIntermediateDirectories: true)
        let archiveURL = baseCacheDir.appendingPathComponent("pipelines-\(digest).metallib")

        var archive: MTLBinaryArchive?
        var cacheHit = false
        Self.globalArchiveIOLock.withLock {
            let exists = FileManager.default.fileExists(atPath: archiveURL.path)
            if exists {
                let loadDesc = MTLBinaryArchiveDescriptor()
                loadDesc.url = archiveURL
                if let loaded = try? device.makeBinaryArchive(descriptor: loadDesc) {
                    archive = loaded
                    cacheHit = true
                } else {
                    // Existing archive is corrupt or incompatible — delete and recreate a clean archive.
                    try? FileManager.default.removeItem(at: archiveURL)
                    archive = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
                    cacheHit = false
                }
            } else {
                archive = try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
                cacheHit = false
            }
        }

        self.device = device
        self.commandQueue = queue
        self.library = library
        self.binaryArchive = archive
        self.cacheURL = archiveURL
        self.shaderCacheHit = cacheHit
    }

    public var info: GPUInfo {
        GPUInfo(
            name: device.name,
            recommendedMaxWorkingSetMB: device.recommendedMaxWorkingSetSize / (1024 * 1024),
            hasUnifiedMemory: device.hasUnifiedMemory,
            maxThreadgroupMemoryBytes: device.maxThreadgroupMemoryLength,
            shaderCacheHit: shaderCacheHit
        )
    }

    /// Longest side of a 2D texture. Metal ends the process when asked for a larger one.
    static let maxTextureSide = 16_384

    /// Every 2D texture whose size depends on the picture is made here, so that one that is too large becomes an error.
    func makeTexture2D(_ desc: MTLTextureDescriptor) throws -> MTLTexture {
        guard max(desc.width, desc.height) <= Self.maxTextureSide else {
            throw FilmPipelineError.pictureTooLarge(width: desc.width, height: desc.height)
        }
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw FilmPipelineError.textureAllocationFailed
        }
        return tex
    }

    /// Atomically persists any newly added pipeline binaries to `cacheURL`.
    public func flushBinaryArchive() {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        guard archiveDirty else { return }
        serializeArchiveLocked()
    }

    private func serializeArchiveLocked() {
        guard let archive = binaryArchive else { return }
        Self.globalArchiveIOLock.withLock {
            let parentDir = cacheURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let tmpURL = parentDir.appendingPathComponent(".tmp-\(UUID().uuidString)-\(cacheURL.lastPathComponent)")
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            do {
                try archive.serialize(to: tmpURL)
                if FileManager.default.fileExists(atPath: cacheURL.path) {
                    _ = try FileManager.default.replaceItemAt(cacheURL, withItemAt: tmpURL)
                } else {
                    try FileManager.default.moveItem(at: tmpURL, to: cacheURL)
                }
                archiveDirty = false
            } catch {
                // Best-effort cache write; keep archiveDirty so a later flush can retry.
            }
        }
    }

    /// Creates a compute pipeline state, reading from / populating the on-disk `MTLBinaryArchive`.
    public func makeComputePipeline(functionName: String, serialize: Bool = true) throws -> MTLComputePipelineState {
        guard let fn = library.makeFunction(name: functionName) else {
            throw MetalContextError.missingKernelFunction(functionName)
        }

        let desc = MTLComputePipelineDescriptor()
        desc.computeFunction = fn
        if let archive = binaryArchive {
            desc.binaryArchives = [archive]
            archiveLock.lock()
            let cached = try? device.makeComputePipelineState(
                descriptor: desc,
                options: .failOnBinaryArchiveMiss,
                reflection: nil
            )
            archiveLock.unlock()
            if let cached {
                return cached
            }
            desc.binaryArchives = nil
        }

        let pso = try device.makeComputePipelineState(descriptor: desc, options: [], reflection: nil)

        if let archive = binaryArchive {
            archiveLock.lock()
            if (try? archive.addComputePipelineFunctions(descriptor: desc)) != nil {
                archiveDirty = true
                if serialize {
                    serializeArchiveLocked()
                }
            }
            archiveLock.unlock()
        }
        return pso
    }

    /// Creates a graphics render pipeline state for zero-copy `CAMetalLayer` presentation or 3D rendering.
    public func makeRenderPipeline(
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormat: MTLPixelFormat,
        depthPixelFormat: MTLPixelFormat = .invalid,
        blendMode: RenderBlendMode = .opaque,
        sampleCount: Int = 1,
        serialize: Bool = true
    ) throws -> MTLRenderPipelineState {
        guard let vfn = library.makeFunction(name: vertexFunction) else {
            throw MetalContextError.missingKernelFunction(vertexFunction)
        }
        guard let ffn = library.makeFunction(name: fragmentFunction) else {
            throw MetalContextError.missingKernelFunction(fragmentFunction)
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.rasterSampleCount = sampleCount
        desc.depthAttachmentPixelFormat = depthPixelFormat

        let att = desc.colorAttachments[0]!
        att.pixelFormat = colorPixelFormat
        switch blendMode {
        case .opaque:
            att.isBlendingEnabled = false
        case .alpha:
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .premultipliedAlpha:
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .additive:
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .one
        }

        if let archive = binaryArchive {
            desc.binaryArchives = [archive]
            archiveLock.lock()
            let cached = try? device.makeRenderPipelineState(
                descriptor: desc,
                options: .failOnBinaryArchiveMiss,
                reflection: nil
            )
            archiveLock.unlock()
            if let cached {
                return cached
            }
            desc.binaryArchives = nil
        }

        let pso = try device.makeRenderPipelineState(descriptor: desc)
        if let archive = binaryArchive {
            archiveLock.lock()
            if (try? archive.addRenderPipelineFunctions(descriptor: desc)) != nil {
                archiveDirty = true
                if serialize {
                    serializeArchiveLocked()
                }
            }
            archiveLock.unlock()
        }
        return pso
    }
}
