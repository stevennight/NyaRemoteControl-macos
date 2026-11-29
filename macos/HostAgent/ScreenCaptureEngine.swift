import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

/// Captures display video and system audio natively using macOS 13+ ScreenCaptureKit.
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.nyaremote.host.capture", qos: .userInteractive)

    var onVideoBuffer: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudioBuffer: ((CMSampleBuffer) -> Void)?

    func start(displayId: CGDirectDisplayID? = nil, fps: Int = 60, captureAudio: Bool = true) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let target: SCDisplay
        if let id = displayId, let matched = content.displays.first(where: { $0.displayID == id }) {
            target = matched
        } else if let first = content.displays.first {
            target = first
        } else {
            throw NSError(domain: "ScreenCaptureEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器"])
        }

        let filter = SCContentFilter(display: target, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = target.width
        cfg.height = target.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = false
        cfg.capturesAudio = captureAudio
        cfg.sampleRate = 48_000
        cfg.channelCount = 2

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if captureAudio {
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        try await s.startCapture()
        self.stream = s
    }

    func stop() async {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onVideoBuffer?(pb, pts)
        case .audio:
            onAudioBuffer?(sampleBuffer)
        @unknown default:
            break
        }
    }
}
