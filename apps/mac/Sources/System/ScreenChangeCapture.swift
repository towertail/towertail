import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

protocol ScreenChangeCapturing: Sendable {
    /// Captures the main display for `seconds`. Keeps the dirty rects only, never the images.
    func capture(seconds: Double) async throws -> CaptureResult
}

enum ScreenCaptureError: Error, Equatable {
    case noPermission
    case noDisplay
    case stream(String)
}

extension ScreenCaptureError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .noPermission: return "Screen Recording is off for Towertail."
        case .noDisplay: return "The main display is not available."
        case .stream(let m): return m
        }
    }
}

/// Reads the changed areas of the main display from one scaled-down ScreenCaptureKit stream.
final class SCDirtyRectCapture: ScreenChangeCapturing, @unchecked Sendable {
    /// The stream is this many times smaller than the display. This keeps the cost low.
    private static let downscale = 4

    func capture(seconds: Double) async throws -> CaptureResult {
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.noPermission }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.current
        } catch {
            throw ScreenCaptureError.stream(error.localizedDescription)
        }
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw ScreenCaptureError.noDisplay
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = max(display.width / Self.downscale, 1)
        config.height = max(display.height / Self.downscale, 1)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = false
        config.queueDepth = 3

        let sink = FrameSink()
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        do {
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
            try await stream.startCapture()
        } catch {
            throw ScreenCaptureError.stream(error.localizedDescription)
        }
        sink.begin()
        do {
            try await Task.sleep(for: .seconds(seconds))
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        let elapsed = sink.elapsed()
        try? await stream.stopCapture()
        if let message = sink.failure { throw ScreenCaptureError.stream(message) }

        let (frames, count) = sink.take()
        return CaptureResult(
            frames: frames, frameCount: count, duration: elapsed,
            display: CGRect(x: display.frame.minX, y: display.frame.minY, width: CGFloat(display.width), height: CGFloat(display.height)),
            pixelSize: CGSize(width: config.width, height: config.height),
            backingScale: Double(filter.pointPixelScale)
        )
    }
}

/// Collects the dirty rects of each frame. The queue of the stream calls it.
private final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.towertail.screen-change")
    private let lock = NSLock()
    private var frames: [DirtyFrame] = []
    private var count = 0
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var error: String?

    var failure: String? { lock.withLock { error } }

    func begin() { lock.withLock { startedAt = ProcessInfo.processInfo.systemUptime } }

    func elapsed() -> TimeInterval { lock.withLock { ProcessInfo.processInfo.systemUptime - startedAt } }

    func take() -> ([DirtyFrame], Int) { lock.withLock { (frames, count) } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let list = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = list.first
        else { return }
        let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        guard status == .complete || status == .idle else { return }
        let rects = status == .complete ? Self.rects(info[.dirtyRects]) : []
        lock.withLock {
            count += 1
            if !rects.isEmpty {
                frames.append(DirtyFrame(at: ProcessInfo.processInfo.systemUptime - startedAt, rects: rects))
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { self.error = error.localizedDescription }
    }

    /// The rects come as dictionaries or as NSValue.
    private static func rects(_ any: Any?) -> [CGRect] {
        guard let array = any as? [Any] else { return [] }
        return array.compactMap { item in
            if let d = item as? NSDictionary { return CGRect(dictionaryRepresentation: d) }
            if let v = item as? NSValue { return v.rectValue }
            return nil
        }
    }
}
