import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import DarkfieldCore
import DarkfieldImaging
import Vision

/// Turns a raw camera frame into Darkfield Camera's frame: the background blurred behind the
/// presenter, cropped by `Framing`, scaled to `CameraIDs`' size (the one format the extension
/// advertises) in BGRA. Used from the capture queue only.
final class CameraProcessor {

    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var framing = Framing()
    private var lastTime: CMTime?
    private lazy var masks = MaskSmoother(context: context)
    private let segmentation: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private let faces = VNDetectFaceRectanglesRequest()

    init() {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: CameraIDs.width,
            kCVPixelBufferHeightKey as String: CameraIDs.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    func process(_ pixels: CVPixelBuffer, time: CMTime, settings: CameraSettings) -> CMSampleBuffer? {
        let source = CIImage(cvPixelBuffer: pixels)
        let extent = source.extent
        let dt = lastTime.map { min(max((time - $0).seconds, 0), 0.1) } ?? 1.0 / Double(CameraIDs.frameRate)
        lastTime = time

        var requests: [VNRequest] = []
        if settings.blur { requests.append(segmentation) }
        if settings.framing { requests.append(faces) }
        if !requests.isEmpty { try? VNImageRequestHandler(cvPixelBuffer: pixels).perform(requests) }

        let face = settings.framing ? Self.largestFace(faces.results) : nil
        let crop = framing.step(subject: face?.rect, frontal: face?.frontal ?? true, tightness: settings.framingTightness,
                                sourceAspect: extent.width / extent.height, dt: dt)
        if framing.retargeted {
            CameraController.log.info("framing retarget: face \(String(describing: face?.rect), privacy: .public) yaw \(face?.yaw ?? .nan, privacy: .public) pitch \(face?.pitch ?? .nan, privacy: .public) frontal \(face?.frontal ?? true, privacy: .public) → crop width \(crop.width, privacy: .public)")
        }
        // The crop in Core Image's bottom-left pixel space.
        let r = CGRect(x: crop.minX * extent.width, y: (1 - crop.maxY) * extent.height,
                       width: crop.width * extent.width, height: crop.height * extent.height)

        var image = source
        if settings.blur, let mask = smoothedMask(extent: extent) {
            // The radius is set in output pixels; the crop is scaled up to the output, so blur the
            // source by the radius shrunk by that scale.
            let radius = BlurScale.radius(strength: settings.blurStrength, height: Double(CameraIDs.height)) * Double(r.height) / Double(CameraIDs.height)
            let blurred = source.clampedToExtent().applyingGaussianBlur(sigma: radius / 2).cropped(to: extent)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = source
            blend.backgroundImage = blurred
            blend.maskImage = mask
            image = blend.outputImage ?? source
        } else {
            masks.reset()
        }

        let scaled = image.cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY)
                .concatenating(CGAffineTransform(scaleX: CGFloat(CameraIDs.width) / r.width, y: CGFloat(CameraIDs.height) / r.height)))
        guard let pool, let out = Self.buffer(from: pool) else { return nil }
        context.render(scaled, to: out, bounds: CGRect(x: 0, y: 0, width: CameraIDs.width, height: CameraIDs.height),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return Self.sampleBuffer(out, time: time)
    }

    /// A face turned or tilted past this many radians is not frontal: its box no longer measures
    /// the head, so `Framing` holds the zoom.
    private static let frontalLimit = 0.35

    /// Largest face, flipped from Vision's bottom-left origin to `Framing`'s top-left, with its pose.
    private static func largestFace(_ results: [VNFaceObservation]?) -> (rect: CGRect, yaw: Double, pitch: Double, frontal: Bool)? {
        guard let o = results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return nil }
        let b = o.boundingBox
        let yaw = o.yaw?.doubleValue ?? 0, pitch = o.pitch?.doubleValue ?? 0
        return (CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), yaw, pitch,
                abs(yaw) <= frontalLimit && abs(pitch) <= frontalLimit)
    }

    /// This frame's person mask, smoothed by `MaskSmoother`, scaled to the source.
    private func smoothedMask(extent: CGRect) -> CIImage? {
        guard let raw = segmentation.results?.first?.pixelBuffer else { return nil }
        let mask = masks.smooth(raw)
        let size = mask.extent.size
        return mask.transformed(by: CGAffineTransform(scaleX: extent.width / size.width, y: extent.height / size.height))
    }

    private static func buffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        return b
    }

    static func sampleBuffer(_ pixels: CVPixelBuffer, time: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(CameraIDs.frameRate)), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }
}
