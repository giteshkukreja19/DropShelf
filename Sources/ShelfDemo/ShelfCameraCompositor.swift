import Foundation
@preconcurrency import AVFoundation
import ScreenCaptureKit
import CoreImage
import CoreMedia
import CoreVideo
import AudioToolbox

// Used only by Area/Window with camera enabled. Native SCRecordingOutput remains
// the path for all other takes. All mutable media state lives on one serial queue.
@available(macOS 15.0, *)
final class ShelfCameraCompositor: NSObject, SCStreamOutput, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "DropShelf.camera.compositor", qos: .userInitiated)
    let probe = ShelfRecordingFrameProbe()
    private var microphoneObserver: ((SCStream, CMSampleBuffer) -> Void)?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var cameraFrame: CVPixelBuffer?
    private var cameraReceived: CMTime = .invalid
    private var screenFrame: CVPixelBuffer?
    private var contentRect: CGRect?
    private var screenPTS: CMTime = .invalid
    private var screenReceived: CMTime = .invalid
    private let windowCapture: Bool
    private let size: String, position: String, shape: String
    private var fps = 30, width = 0, height = 0
    private var useMic = false, useAudio = false
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInputs: [SCStreamOutputType: AVAssetWriterInput] = [:]
    private var pendingAudio: [SCStreamOutputType: [CMSampleBuffer]] = [:]
    private var audioCounts: [SCStreamOutputType: Int] = [:]
    private var origin: CMTime = .invalid
    private var originHost: CMTime = .invalid
    private var lastVideo: CMTime = .invalid
    private var timer: DispatchSourceTimer?
    private var segmentDeadline: CMTime = .invalid
    private var lastProgress: CMTime = .invalid
    private var onStarted: (() -> Void)?
    private var onFailure: ((Error) -> Void)?
    private var finalizing = false
    private var closed = false

    init(windowCapture: Bool, size: String, position: String, shape: String) {
        self.windowCapture = windowCapture; self.size = size; self.position = position; self.shape = shape
        super.init()
    }
    private static func now() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
    private func error(_ message: String) -> NSError { NSError(domain: "DropShelf.CameraCompositor", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    func configure(width: Int, height: Int, fps: Int, microphone: Bool, systemAudio: Bool, microphoneObserver: ((SCStream, CMSampleBuffer) -> Void)? = nil) {
        queue.sync { self.width = width; self.height = height; self.fps = fps; useMic = microphone; useAudio = systemAudio; self.microphoneObserver = microphoneObserver }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !closed, CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer), let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        cameraFrame = image; cameraReceived = Self.now()
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !closed, CMSampleBufferIsValid(sampleBuffer) else { return }
        if type == .screen {
            probe.stream(stream, didOutputSampleBuffer: sampleBuffer, of: type)
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let entry = attachments.first, let raw = entry[.status] as? Int else { return }
            if raw == SCFrameStatus.idle.rawValue { return } // retain last complete frame for moving camera on static screen
            guard raw == SCFrameStatus.complete.rawValue, CMSampleBufferDataIsReady(sampleBuffer), let image = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                screenFrame = nil; contentRect = nil; return // never reuse a blank/protected/stopped frame
            }
            let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard stamp.isNumeric else { return }
            let surface = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            if windowCapture {
                // Window content may shrink within a fixed encoder surface on resize.
                if let dict = entry[.contentRect] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                   let scale = entry[.scaleFactor] as? NSNumber {
                    contentRect = ShelfCameraGeometry.contentBounds(rect, scale: CGFloat(scale.doubleValue), surface: surface)
                } else { contentRect = nil }
            } else { contentRect = surface }
            screenFrame = image; screenPTS = stamp; screenReceived = Self.now()
        } else if type == .audio || type == .microphone {
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
            if type == .microphone { microphoneObserver?(stream, sampleBuffer) }
            guard !finalizing, origin.isNumeric, audioInputs[type] != nil else { return }
            let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard stamp.isNumeric, stamp >= origin else { return }
            // Keep a bounded backlog instead of blocking the screen/camera callback queue.
            pendingAudio[type, default: []].append(sampleBuffer)
            if (pendingAudio[type]?.count ?? 0) > 64 { fail(error("Audio encoder could not keep up. Previous segments were preserved.")); return }
            drainAudio()
        }
    }
    func begin(url: URL, codec: AVVideoCodecType, started: @escaping () -> Void, failure: @escaping (Error) -> Void) {
        queue.async {
            guard !self.closed, self.writer == nil, !self.finalizing else { failure(self.error("Camera recording is not ready.")); return }
            self.onStarted = started; self.onFailure = failure
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                // One encoder, original capture dimensions, bounded pixel pool.
                let bitrate = max(750_000, min(45_000_000, Int(Double(self.width * self.height * self.fps) * (codec == .hevc ? 0.065 : 0.10))))
                let settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: self.width, AVVideoHeightKey: self.height,
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: self.fps, AVVideoMaxKeyFrameIntervalKey: self.fps * 2]]
                guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw self.error("Selected camera recording codec or dimensions are unsupported.") }
                let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings); video.expectsMediaDataInRealTime = true
                guard writer.canAdd(video) else { throw self.error("Cannot create camera recording video input.") }; writer.add(video)
                let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: self.width, kCVPixelBufferHeightKey as String: self.height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: attrs)
                var inputs: [SCStreamOutputType: AVAssetWriterInput] = [:]
                for type: SCStreamOutputType in [.audio, .microphone] where (type == .audio ? self.useAudio : self.useMic) {
                    let channels = type == .audio ? 2 : 1
                    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels * 96_000]
                    guard writer.canApply(outputSettings: settings, forMediaType: .audio) else { throw self.error("Audio encoder is unavailable.") }
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings); input.expectsMediaDataInRealTime = true
                    guard writer.canAdd(input) else { throw self.error("Cannot create recording audio input.") }; writer.add(input); inputs[type] = input
                }
                guard writer.startWriting() else { throw writer.error ?? self.error("Cannot start camera recording writer.") }
                self.writer = writer; self.video = video; self.adaptor = adaptor; self.audioInputs = inputs
                self.pendingAudio = [:]; self.audioCounts = [:]; self.origin = .invalid; self.originHost = .invalid; self.lastVideo = .invalid
                self.segmentDeadline = Self.now() + CMTime(seconds: 8, preferredTimescale: 600)
                self.lastProgress = Self.now()
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / self.fps), leeway: .milliseconds(2))
                timer.setEventHandler { [weak self] in self?.renderFrame() }
                self.timer = timer; timer.resume()
            } catch { self.fail(error) }
        }
    }
    private func drainAudio() {
        guard let writer, writer.status == .writing, origin.isNumeric else { return }
        for (type, input) in audioInputs {
            while input.isReadyForMoreMediaData, let sample = pendingAudio[type]?.first {
                pendingAudio[type]?.removeFirst()
                guard input.append(sample) else { fail(writer.error ?? error("Could not write recording audio.")); return }
                audioCounts[type, default: 0] += 1
            }
        }
    }
    private func renderFrame() {
        guard !finalizing, let writer, let video, let adaptor else { return }
        let now = Self.now()
        if writer.status == .failed { fail(writer.error ?? error("Video writer failed.")); return }
        if (!lastVideo.isNumeric && now > segmentDeadline) || (lastVideo.isNumeric && (now - lastProgress).seconds > 3) {
            fail(error("No camera video frames could be encoded. Previous segments were preserved.")); return
        }
        guard let screenFrame, let cameraFrame, let contentRect, screenPTS.isNumeric, screenReceived.isNumeric,
              cameraReceived.isNumeric, (now - cameraReceived).seconds < 2 else {
            if (!origin.isNumeric && now > segmentDeadline) || (origin.isNumeric && (now - lastProgress).seconds > 3) {
                fail(error("Camera or capture frame unavailable. Previous segments were preserved."))
            }
            return
        }
        // SC screen/audio timestamps share the stream clock. Extrapolate from the
        // last screen arrival so static windows still encode live camera motion.
        if !origin.isNumeric {
            origin = screenPTS + (now - screenReceived); originHost = now
            writer.startSession(atSourceTime: origin)
        }
        let stamp = origin + (now - originHost)
        guard stamp.isNumeric, !lastVideo.isNumeric || stamp > lastVideo else { return }
        guard video.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else {
            if (now - lastProgress).seconds > 3 { fail(error("Video encoder could not keep up.")) }; return
        }
        var buffer: CVPixelBuffer?
        let allocation = [kCVPixelBufferPoolAllocationThresholdKey as String: 8] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, allocation, &buffer) == kCVReturnSuccess, let buffer else {
            if (now - lastProgress).seconds > 3 { fail(error("Video buffer pool exhausted.")) }; return
        }
        autoreleasepool {
            let output = CGRect(x: 0, y: 0, width: width, height: height)
            guard let result = Self.composite(screen: CIImage(cvPixelBuffer: screenFrame), camera: CIImage(cvPixelBuffer: cameraFrame), content: contentRect, output: output, size: size, position: position, shape: shape) else {
                fail(error("Camera geometry or mask unavailable.")); return
            }
            context.render(result, to: buffer, bounds: output, colorSpace: colorSpace)
            guard adaptor.append(buffer, withPresentationTime: stamp) else { fail(writer.error ?? error("Could not write camera frame.")); return }
            lastVideo = stamp; lastProgress = now
            let callback = onStarted; onStarted = nil; callback?()
        }
        if writer === self.writer { drainAudio() }
    }
    static func composite(screen: CIImage, camera: CIImage, content: CGRect, output: CGRect, size: String, position: String, shape: String) -> CIImage? {
        guard screen.extent.width > 0, screen.extent.height > 0, camera.extent.width > 0, camera.extent.height > 0 else { return nil }
        let sx = output.width / screen.extent.width, sy = output.height / screen.extent.height
        let screenImage = screen.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).cropped(to: output)
            .composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: output))
        let frame = content.applying(CGAffineTransform(scaleX: sx, y: sy)).intersection(output)
        guard let target = ShelfCameraGeometry.bubble(in: frame, size: size, position: position) else { return nil }
        let factor = max(target.width / camera.extent.width, target.height / camera.extent.height)
        let scaled = camera.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        let cropped = scaled.transformed(by: CGAffineTransform(translationX: target.midX - scaled.extent.midX, y: target.midY - scaled.extent.midY)).cropped(to: target)
        let transparent = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: output)
        let foreground = cropped.composited(over: transparent)
        let radius = ShelfCameraGeometry.radius(for: shape, side: target.width)
        let mask: CIImage
        if radius > 0 {
            guard let rounded = CIFilter(name: "CIRoundedRectangleGenerator", parameters: ["inputExtent": CIVector(cgRect: target), "inputRadius": radius, "inputColor": CIColor(red: 1, green: 1, blue: 1)])?.outputImage else { return nil }
            mask = rounded.cropped(to: target).composited(over: transparent)
        } else { mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: target).composited(over: transparent) }
        return foreground.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: screenImage, kCIInputMaskImageKey: mask]).cropped(to: output)
    }
    func finish() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let writer = self.writer, self.lastVideo.isNumeric, !self.finalizing else { continuation.resume(throwing: self.error("No camera recording segment was finalized.")); return }
                self.timer?.cancel(); self.timer = nil
                self.drainAudio()
                guard self.writer === writer, writer.status == .writing else { continuation.resume(throwing: writer.error ?? self.error("Camera recording failed.")); return }
                guard self.pendingAudio.values.allSatisfy({ $0.isEmpty }) else { self.fail(self.error("Audio was not fully written.")); continuation.resume(throwing: self.error("Audio was not fully written.")); return }
                let missingMicrophone = self.useMic && (self.audioCounts[.microphone] ?? 0) == 0
                self.finalizing = true
                self.video?.markAsFinished(); self.audioInputs.values.forEach { $0.markAsFinished() }
                writer.endSession(atSourceTime: self.lastVideo + CMTime(value: 1, timescale: Int32(self.fps)))
                writer.finishWriting {
                    self.queue.async {
                        let success = writer.status == .completed
                        self.resetSegment()
                        if success && missingMicrophone { continuation.resume(throwing: self.error("No microphone samples received. The finalized video segment was preserved for recovery.")) }
                        else if success { continuation.resume() }
                        else { continuation.resume(throwing: writer.error ?? self.error("Camera recording could not be saved.")) }
                    }
                }
            }
        }
    }
    private func resetSegment() {
        timer?.cancel(); timer = nil; writer = nil; video = nil; adaptor = nil
        audioInputs = [:]; pendingAudio = [:]; audioCounts = [:]; origin = .invalid; originHost = .invalid; lastVideo = .invalid
        onStarted = nil; onFailure = nil; finalizing = false
    }
    private func fail(_ error: Error) {
        let callback = onFailure
        // If finalizing, finishWriting owns the writer and its continuation.
        if finalizing { return }
        writer?.cancelWriting(); resetSegment(); callback?(error)
    }
    func close() {
        queue.async {
            self.closed = true; self.microphoneObserver = nil; self.screenFrame = nil; self.cameraFrame = nil; self.timer?.cancel(); self.timer = nil
            if !self.finalizing { self.writer?.cancelWriting(); self.resetSegment() }
        }
    }
}
