import CoreGraphics
import Foundation

/// Darkfield Camera's auto-framing: a 16:9 crop of the source that follows the presenter the
/// way Center Stage does — a slow, damped zoom and pan that ignores small or brief movements.
///
/// Rects are normalized source coordinates with a top-left origin (0…1). The crop always lies
/// inside the source, and `crop` is the full source until the first `step`.
public struct Framing {
    public private(set) var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The framing the crop is easing towards. A new target replaces it only once it has stayed
    /// outside the dead zone for `dwell`, so the shot holds still while the presenter shifts in
    /// their seat, leans in, or turns away long enough for face detection to drop them.
    private var goal: (cx: CGFloat, cy: CGFloat, w: CGFloat)?
    private var current: (cx: CGFloat, cy: CGFloat, w: CGFloat)?
    /// How long the target has been continuously outside the dead zone.
    private var outsideFor: TimeInterval = 0
    /// The width of the last face seen facing the camera. A turned or lowered face's box is
    /// narrower than the head it belongs to, so sizing from it would zoom in on every glance away.
    private var frontalWidth: CGFloat?
    /// Whether the last `step` replaced the goal, so the caller can log each retarget.
    public private(set) var retargeted = false

    static let halfLife: TimeInterval = 1.2
    static let dwell: TimeInterval = 1.0
    static let deadZoneCentre: CGFloat = 0.15
    static let deadZoneWidth: CGFloat = 0.25
    /// Within this of the goal the crop snaps to it and holds still; an ease that never arrives
    /// would keep the shot drifting by a pixel forever.
    static let settle: CGFloat = 0.002
    static let minWidthFraction: CGFloat = 0.4
    static let outputAspect: CGFloat = 16.0 / 9.0
    /// Where the face's centre sits, from the top of the crop. The face box stops at the
    /// forehead, so mid-frame leaves room above the head, as Google Meet frames it.
    static let subjectFromTop: CGFloat = 0.5
    /// Crop width as a multiple of the face's width, at tightness 0 (wide) and 1 (tight). The
    /// default 0.5 gives 6: the face a sixth of the frame, matching Meet.
    static let wideMultiple: CGFloat = 8
    static let tightMultiple: CGFloat = 4

    public init() {}

    @discardableResult
    /// `frontal` says the subject faces the camera. A turned subject still steers the position,
    /// but the framing keeps the size of the last frontal face.
    public mutating func step(subject: CGRect?, frontal: Bool = true, tightness: Double, sourceAspect: CGFloat, dt: TimeInterval) -> CGRect {
        // Normalized crop height per unit of normalized width, for a 16:9 crop in source pixels.
        let hPerW = sourceAspect / Self.outputAspect
        let maxW = min(1, 1 / hPerW)
        var sized = subject
        if let s = subject {
            if frontal {
                frontalWidth = s.width
            } else if let w = frontalWidth {
                sized = CGRect(x: s.midX - w / 2, y: s.minY, width: w, height: s.height)
            }
        }
        let target = Self.target(subject: sized, tightness: tightness, hPerW: hPerW, maxW: maxW)

        retargeted = false
        if let g = goal {
            let moved = abs(target.cx - g.cx) > Self.deadZoneCentre * g.w || abs(target.cy - g.cy) > Self.deadZoneCentre * g.w
            let resized = abs(target.w - g.w) > Self.deadZoneWidth * g.w
            outsideFor = moved || resized ? outsideFor + dt : 0
            if outsideFor >= Self.dwell { goal = target; outsideFor = 0; retargeted = true }
        } else {
            goal = target
            retargeted = true
        }
        let g = goal!
        var c = current ?? (cx: 0.5, cy: 0.5, w: maxW)
        let k = CGFloat(1 - pow(0.5, dt / Self.halfLife))
        c.cx += (g.cx - c.cx) * k
        c.cy += (g.cy - c.cy) * k
        c.w += (g.w - c.w) * k
        if abs(g.cx - c.cx) < Self.settle, abs(g.cy - c.cy) < Self.settle, abs(g.w - c.w) < Self.settle { c = g }
        current = c

        let w = c.w, h = c.w * hPerW
        crop = CGRect(x: c.cx - w / 2, y: c.cy - h / 2, width: w, height: h)
        return crop
    }

    /// The framing for this subject, clamped so its crop lies inside the source. Easing between
    /// two clamped framings stays inside too: every edge moves linearly between two in-bounds values.
    private static func target(subject: CGRect?, tightness: Double, hPerW: CGFloat, maxW: CGFloat) -> (cx: CGFloat, cy: CGFloat, w: CGFloat) {
        guard let s = subject else { return (0.5, 0.5, maxW) }
        let t = CGFloat(min(max(tightness, 0), 1))
        let w = min(max(s.width * (wideMultiple + (tightMultiple - wideMultiple) * t), minWidthFraction * maxW), maxW)
        let h = w * hPerW
        let cx = min(max(s.midX, w / 2), 1 - w / 2)
        let cy = min(max(s.midY + (0.5 - subjectFromTop) * h, h / 2), 1 - h / 2)
        return (cx, cy, w)
    }
}
