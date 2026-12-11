import OSLog

/// The presenting half's log channels, beside the camera's (`CameraController.log`). Window ids,
/// error codes and domains are public; window titles are never logged.
enum Log {
    /// Window sharing and fitting: shares, unshares and fits, and each way a capture, a window
    /// list fetch, a wallpaper or a fit fails.
    static let capture = Logger(subsystem: "com.lockyc.darkfield", category: "capture")
    /// The output: projector fallbacks, the share picker's handshake, and hotkeys refused.
    static let output = Logger(subsystem: "com.lockyc.darkfield", category: "output")
}
