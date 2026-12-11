/// Whether a display can take the projector output, the one rule the output panel and the projector
/// window share: it must be connected, extended rather than mirrored, and never the main display,
/// since the projector window covers its whole screen and takes its clicks.
public enum ProjectorTarget: Equatable, Sendable {
    case usable
    case disconnected
    case mirrored
    case mainDisplay

    public init(connected: Bool, mirrored: Bool, isMain: Bool) {
        if !connected { self = .disconnected }
        else if mirrored { self = .mirrored }
        else if isMain { self = .mainDisplay }
        else { self = .usable }
    }

    /// The notice when projection falls back to the Meeting window, or nil for a usable display.
    public var fallbackNotice: String? {
        switch self {
        case .usable: return nil
        case .disconnected: return "Projector disconnected. Showing the Meeting window."
        case .mirrored: return "Displays are mirrored. Showing the Meeting window; set them to extended to project."
        case .mainDisplay: return "The projector is now the main display. Showing the Meeting window."
        }
    }
}
