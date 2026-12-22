import Foundation
import Metal
import Testing
@testable import FilmSimCore

/// Makes Metal fail on purpose. It replaces methods of the Metal driver's classes, so use it only in an exit test, which has
/// a process of its own.
private final class MetalFaults: @unchecked Sendable {
    /// Textures and buffers asked for since the last `reset`.
    private(set) var allocations = 0
    private var failingAllocation = Int.max
    private var failingCommands = false

    func reset(failingAllocation: Int = .max, failingCommands: Bool = false) {
        allocations = 0
        self.failingAllocation = failingAllocation
        self.failingCommands = failingCommands
    }

    private func nextFails() -> Bool {
        allocations += 1
        return allocations - 1 == failingAllocation
    }

    init(_ context: MetalContext) throws {
        // Unmanaged keeps the ownership of the returned objects as it is.
        typealias NewTexture = @convention(c) (AnyObject, Selector, MTLTextureDescriptor) -> Unmanaged<AnyObject>?
        typealias NewBuffer = @convention(c) (AnyObject, Selector, Int, UInt) -> Unmanaged<AnyObject>?
        typealias GetError = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?

        try Self.replace("newTextureWithDescriptor:", of: context.device) { selector, original in
            let original = unsafeBitCast(original, to: NewTexture.self)
            let block: @convention(block) (AnyObject, MTLTextureDescriptor) -> Unmanaged<AnyObject>? = { device, descriptor in
                self.nextFails() ? nil : original(device, selector, descriptor)
            }
            return imp_implementationWithBlock(block)
        }
        try Self.replace("newBufferWithLength:options:", of: context.device) { selector, original in
            let original = unsafeBitCast(original, to: NewBuffer.self)
            let block: @convention(block) (AnyObject, Int, UInt) -> Unmanaged<AnyObject>? = { device, length, options in
                self.nextFails() ? nil : original(device, selector, length, options)
            }
            return imp_implementationWithBlock(block)
        }
        let outOfMemory = NSError(domain: MTLCommandBufferErrorDomain, code: Int(MTLCommandBufferError.outOfMemory.rawValue))
        try Self.replace("error", of: #require(context.commandQueue.makeCommandBuffer())) { selector, original in
            let original = unsafeBitCast(original, to: GetError.self)
            let block: @convention(block) (AnyObject) -> Unmanaged<AnyObject>? = { commands in
                self.failingCommands ? Unmanaged.passUnretained(outOfMemory) : original(commands, selector)
            }
            return imp_implementationWithBlock(block)
        }
    }

    private static func replace(_ name: String, of object: AnyObject, with make: (Selector, IMP) -> IMP) throws {
        let selector = NSSelectorFromString(name)
        let method = try #require(class_getInstanceMethod(object_getClass(object), selector))
        method_setImplementation(method, make(selector, method_getImplementation(method)))
    }
}

/// A bright square on grey, for halation to spread.
private func testPicture(width: Int, height: Int) -> LinearImage {
    var pixels = [Float](repeating: 0.18, count: width * height * 4)
    for y in height / 4..<height / 2 { for x in width / 4..<width / 2 { for c in 0..<3 { pixels[(y * width + x) * 4 + c] = 6 } } }
    return LinearImage(width: width, height: height, pixels: pixels)
}

/// The starter pack too, for its print paper.
private let addons = AddonLibrary(userAddonsRoot: URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Packs/KodakStarterPack", isDirectory: true))

/// Settings that between them use both halation models, exhaustion and the print optics.
private let demandingOptions = [
    RenderOptions(developerExhaustion: 0.5, grainMode: .none),
    RenderOptions(halationModel: .gaussianMultiBounce, grainMode: .none),
    RenderOptions(readout: .print2383, enlargerMtfSigmaMm: 0.02, enlargerFlare: 0.02, grainMode: .none)
]

/// REVIEW.md M18: a throw with an open encoder ended the process. M17: a halation kernel of a render that failed was reused.
@Test func aFailedAllocationIsReportedAndTheNextRenderIsRight() async {
    await #expect(processExitsWith: .success) {
        let context = try makeTestContext()
        let faults = try MetalFaults(context)
        // The long picture takes the reduced-size blurs, the small one the full-size ones.
        let small = testPicture(width: 320, height: 216), long = testPicture(width: 2400, height: 24)
        for (image, options) in demandingOptions.map({ (small, $0) }) + [(long, demandingOptions[0])] {
            faults.reset()
            let expected = try FilmPipeline(context: context, addons: addons).render(image, options: options).image.pixels
            var failures = 0
            while true {
                faults.reset()
                let pipeline = try FilmPipeline(context: context, addons: addons)
                faults.reset(failingAllocation: failures)
                do {
                    // The pool releases the encoder here, as the app does sooner or later.
                    _ = try autoreleasepool { try pipeline.render(image, options: options) }
                    break
                } catch FilmPipelineError.textureAllocationFailed, FilmPipelineError.bufferAllocationFailed {}
                faults.reset()
                let next = try pipeline.render(image, options: options).image.pixels
                #expect(next == expected, "Wrong picture after allocation \(failures) failed")
                failures += 1
            }
            #expect(failures > 10)
        }
    }
}

/// REVIEW.md M17.
@Test func theHalationKernelIsOnlyKeptIfTheGPUFinishedIt() async {
    await #expect(processExitsWith: .success) {
        let context = try makeTestContext()
        let faults = try MetalFaults(context)
        let pipeline = try FilmPipeline(context: context, addons: addons)
        let image = testPicture(width: 320, height: 216)
        func allocations(failing: Bool) -> Int {
            faults.reset(failingCommands: failing)
            let rendered = (try? pipeline.render(image, options: demandingOptions[0])) != nil
            #expect(rendered != failing)
            return faults.allocations
        }
        _ = allocations(failing: true)
        let second = allocations(failing: false), third = allocations(failing: false), fourth = allocations(failing: false)
        // The second render makes the kernel again; the later ones reuse it.
        #expect(third == second - 1)
        #expect(fourth == third)
    }
}
