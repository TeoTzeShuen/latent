import FilmSimCore
import Foundation

/// Everything that determines the pixels of a decode: which file(s) and how LibRaw is configured.
/// `url == nil` is the synthetic HDR chart.
struct FrameSource: Sendable, Hashable {
    let url: URL?
    let bracketURLs: [URL]?
    let decodeMode: RawDecodeMode
    let highlightMode: RawHighlightMode
    /// The file's version when the decode was asked for.
    var stamp: FileStamp? = nil

    /// Whether both decode the same photo in the same way. One that was only moved or renamed is still the same file.
    func isSameDecode(as other: FrameSource) -> Bool {
        decodeMode == other.decodeMode && highlightMode == other.highlightMode && stamp == other.stamp && (stamp != nil || url == other.url)
    }

    /// Read from the file, so not for the main thread. A merge has the details of its first photo, the test chart none.
    var captureDetails: CaptureDetails? { (bracketURLs?.first ?? url).map(CaptureDetails.init(of:)) }

    private var isBracketMerge: Bool { (bracketURLs?.count ?? 0) >= 2 }

    /// Sources that never use the half-size proxy decode (proxy-cache spec section 9): HDR bracket merges (no half-size
    /// path, and the merge is expensive), Fujifilm `.raf` (X-Trans half-size is untested) and the synthetic chart.
    /// These decode full-size on open and keep that image for Develop / Export.
    var keepsFullDecodeOnOpen: Bool {
        isBracketMerge || url == nil || url?.pathExtension.lowercased() == "raf"
    }
}

struct DecodedFrame: Sendable {
    let proxy: LinearImage
    /// The full-resolution decode, only when the caller asked to keep it. Never stored in the proxy cache.
    let full: LinearImage?
    /// Size the full decode produces (the proxy may come from a half-size decode).
    let fullWidth: Int
    let fullHeight: Int
    let metadata: RawImageMetadata

    /// Copy without the full image, for the proxy cache.
    var proxyOnly: DecodedFrame {
        DecodedFrame(proxy: proxy, full: nil, fullWidth: fullWidth, fullHeight: fullHeight, metadata: metadata)
    }
}

/// Serial LibRaw decoder, separate from `RenderWorker` so decoding (and batch preview generation) never blocks
/// rendering, and at most one decode is in memory at a time.
actor RawDecodeQueue {
    /// How many decodes were started.
    private(set) var started = 0

    /// Decodes one frame into an editing proxy. A half-size decode is used unless the source is an exception
    /// (`keepsFullDecodeOnOpen`) or `keepFull` is set; `keepFull` also returns the full image.
    /// Cancelling the calling task while it waits its turn drops the decode; one that has started is finished.
    func decode(_ source: FrameSource, proxyMaxEdge: Int, keepFull: Bool) throws -> DecodedFrame {
        try Task.checkCancellation()
        let useHalfSize = !keepFull && !source.keepsFullDecodeOnOpen
        let img = try load(source, halfSize: useHalfSize)
        let proxy = img.downsampled(maxLongEdge: proxyMaxEdge)
        return DecodedFrame(
            proxy: proxy,
            full: keepFull ? img : nil,
            fullWidth: img.metadata.fullWidth ?? img.width,
            fullHeight: img.metadata.fullHeight ?? img.height,
            metadata: img.metadata
        )
    }

    /// Full-size decode, as used by Develop / Export.
    func decodeFull(_ source: FrameSource, cancelFlag: AtomicCancelFlag) throws -> LinearImage {
        if cancelFlag.isCancelled { throw FilmPipelineError.cancelled }
        return try autoreleasepool { try load(source, halfSize: false) }
    }

    private func load(_ source: FrameSource, halfSize: Bool) throws -> LinearImage {
        started += 1
        if let brackets = source.bracketURLs, brackets.count >= 2 {
            return try RawLoader.mergeExposureBrackets(
                urls: brackets,
                colorSpace: .linearDisplayP3,
                decodeMode: source.decodeMode,
                highlightMode: source.highlightMode
            )
        } else if let url = source.url {
            return try RawLoader.load(
                url: url,
                colorSpace: .linearDisplayP3,
                decodeMode: source.decodeMode,
                highlightMode: source.highlightMode,
                halfSize: halfSize
            )
        } else {
            return RawLoader.makeSyntheticChart(width: 1440, height: 960, colorSpace: .linearDisplayP3)
        }
    }
}
