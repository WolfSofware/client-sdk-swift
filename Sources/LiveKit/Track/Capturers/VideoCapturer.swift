/*
 * Copyright 2026 LiveKit
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

internal import LiveKitWebRTC
@preconcurrency import AVFoundation
import Foundation

#if canImport(ReplayKit)
import ReplayKit
#endif

protocol VideoCapturerProtocol {
    var capturer: LKRTCVideoCapturer { get }
}

extension VideoCapturerProtocol {
    public var capturer: LKRTCVideoCapturer { fatalError("Must be implemented") }
}

@objc
public protocol VideoCapturerDelegate: AnyObject, Sendable {
    @objc(capturer:didUpdateDimensions:) optional
    func capturer(_ capturer: VideoCapturer, didUpdate dimensions: Dimensions?)

    @objc(capturer:didUpdateState:) optional
    func capturer(_ capturer: VideoCapturer, didUpdate state: VideoCapturer.CapturerState)
}

// Intended to be a base class for video capturers
public class VideoCapturer: NSObject, @unchecked Sendable, Loggable, VideoCapturerProtocol {
    // MARK: - MulticastDelegate

    public let delegates = MulticastDelegate<VideoCapturerDelegate>(label: "VideoCapturerDelegate")
    public let rendererDelegates = MulticastDelegate<VideoRenderer>(label: "VideoCapturerRendererDelegate")

    private let processingQueue = DispatchQueue(label: "io.livekit.videocapturer.processing", autoreleaseFrequency: .workItem)

    // Constant set, no libwebrtc proxy: nothing to wait on.
    /// Array of supported pixel formats that can be used to capture a frame.
    ///
    /// Usually the following formats are supported but it is recommended to confirm at run-time:
    /// `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`,
    /// `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`,
    /// `kCVPixelFormatType_32BGRA`,
    /// `kCVPixelFormatType_32ARGB`.
    public static let supportedPixelFormats = LKRTCCVPixelBuffer.supportedPixelFormats()

    public static func createTimeStampNs() -> Int64 {
        let systemTime = ProcessInfo.processInfo.systemUptime
        return Int64(systemTime * Double(NSEC_PER_SEC))
    }

    @objc
    public enum CapturerState: Int, Sendable {
        case stopped
        case started
    }

    private weak var delegate: LKRTCVideoCapturerDelegate?

    let dimensionsCompleter = AsyncCompleter<Dimensions>(label: "Dimensions", defaultTimeout: .defaultCaptureStart)

    struct State {
        // Counts calls to start/stopCapturer so multiple Tracks can use the same VideoCapturer.
        var startStopCounter: Int = 0
        var dimensions: Dimensions?
        weak var processor: VideoProcessor?
        var captureGeneration: UInt64 = 0
        var isDrainingFrames = false
        var pendingCapture: Capture?
        var repeatsLastFrameWhileIdle = false
        var lastCapture: Capture?
        var hasFreshCapture = false
    }

    struct Capture {
        let frame: LKRTCVideoFrame
        let capturer: LKRTCVideoCapturer
        let device: AVCaptureDevice?
        let options: VideoCaptureOptions
    }

    private let idleRepeatTimer = AsyncTimer(interval: 1)

    /// Resends the last frame once per second while the source delivers none (a static screen), so a
    /// keyframe request from a new subscriber or after packet loss always has a frame to encode.
    func set(repeatsLastFrameWhileIdle newValue: Bool) {
        _state.mutate { $0.repeatsLastFrameWhileIdle = newValue }
    }

    let _state: StateSync<State>

    public var dimensions: Dimensions? { _state.dimensions }

    public weak var processor: VideoProcessor? {
        get { _state.processor }
        set { _state.mutate { $0.processor = newValue } }
    }

    @discardableResult
    func set(dimensions newValue: Dimensions?, forGeneration generation: UInt64? = nil) -> Bool {
        let didUpdate = _state.mutateWithoutObservation { state -> Bool? in
            if let generation, generation != state.captureGeneration { return nil }
            let oldDimensions = state.dimensions
            state.dimensions = newValue
            return newValue != oldDimensions
        }

        guard let didUpdate else { return false }
        if didUpdate {
            delegates.notify { $0.capturer?(self, didUpdate: newValue) }

            if let newValue {
                log("[publish] dimensions: \(String(describing: newValue))")
                dimensionsCompleter.resume(returning: newValue)
            } else {
                dimensionsCompleter.reset()
            }
        }
        return true
    }

    public var captureState: CapturerState {
        _state.startStopCounter == 0 ? .stopped : .started
    }

    init(delegate: LKRTCVideoCapturerDelegate, processor: VideoProcessor? = nil) {
        self.delegate = delegate
        _state = StateSync(State(processor: processor))
        super.init()

        _state.onDidMutate = { [weak self] newState, oldState in
            guard let self else { return }
            if oldState.startStopCounter != newState.startStopCounter {
                log("startStopCounter \(oldState.startStopCounter) -> \(newState.startStopCounter)")
            }
        }
    }

    deinit {
        if captureState != .stopped {
            log("captureState is not .stopped, capturer must be stopped before deinit.", .error)
        }
    }

    /// Requests video capturer to start generating frames. ``Track/start()-dk8x`` calls this automatically.
    ///
    /// ``startCapture()`` and ``stopCapture()`` calls must be balanced. For example, if ``startCapture()`` is called 2 times, ``stopCapture()`` must be called 2 times also.
    /// Returns true when capturing should start, returns fals if capturing already started.
    @objc
    @discardableResult
    public func startCapture() async throws -> Bool {
        let didStart = _state.mutate {
            // Counter was 0, so did start capturing with this call
            let didStart = $0.startStopCounter == 0
            $0.startStopCounter += 1
            return didStart
        }

        guard didStart else {
            // Already started
            return false
        }

        delegates.notify(label: { "capturer.didUpdate state: \(CapturerState.started)" }) {
            $0.capturer?(self, didUpdate: .started)
        }

        if _state.repeatsLastFrameWhileIdle {
            idleRepeatTimer.setTimerBlock { [weak self] in self?.repeatLastFrameIfIdle() }
            idleRepeatTimer.restart()
        }

        return true
    }

    /// Requests video capturer to stop generating frames. ``Track/stop()-6jeq0`` calls this automatically.
    ///
    /// See ``startCapture()`` for more details.
    /// Returns true when capturing should stop, returns fals if capturing already stopped.
    @objc
    @discardableResult
    public func stopCapture() async throws -> Bool {
        let stoppedGeneration = _state.mutate { state -> UInt64? in
            guard state.startStopCounter > 0 else { return nil }
            state.startStopCounter -= 1
            guard state.startStopCounter == 0 else { return nil }
            state.captureGeneration &+= 1
            state.pendingCapture = nil
            state.lastCapture = nil
            state.hasFreshCapture = false
            return state.captureGeneration
        }

        guard let stoppedGeneration else {
            // Already stopped
            return false
        }

        delegates.notify(label: { "capturer.didUpdate state: \(CapturerState.stopped)" }) {
            $0.capturer?(self, didUpdate: .stopped)
        }

        idleRepeatTimer.cancel()
        set(dimensions: nil, forGeneration: stoppedGeneration)

        return true
    }

    @objc
    @discardableResult
    public func restartCapture() async throws -> Bool {
        try await stopCapture()
        return try await startCapture()
    }
}

extension VideoCapturer {
    // Capture a RTCVideoFrame
    func capture(frame: LKRTCVideoFrame,
                 capturer: LKRTCVideoCapturer,
                 device: AVCaptureDevice? = nil,
                 options: VideoCaptureOptions)
    {
        _process(frame: frame,
                 capturer: capturer,
                 device: device,
                 options: options)
    }

    // Capture a CVPixelBuffer
    func capture(pixelBuffer: CVPixelBuffer,
                 capturer: LKRTCVideoCapturer,
                 timeStampNs: Int64 = VideoCapturer.createTimeStampNs(),
                 rotation: VideoRotation = ._0,
                 options: VideoCaptureOptions)
    {
        // check if pixel format is supported by WebRTC
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard VideoCapturer.supportedPixelFormats.contains(where: { $0.uint32Value == pixelFormat }) else {
            // kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            // kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            // kCVPixelFormatType_32BGRA
            // kCVPixelFormatType_32ARGB
            log("Skipping capture for unsupported pixel format: \(pixelFormat.toString())", .warning)
            return
        }

        let sourceDimensions = Dimensions(width: Int32(CVPixelBufferGetWidth(pixelBuffer)),
                                          height: Int32(CVPixelBufferGetHeight(pixelBuffer)))

        guard sourceDimensions.isEncodeSafe else {
            log("Skipping capture for dimensions: \(sourceDimensions)", .warning)
            return
        }

        let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let rtcFrame = LKRTCVideoFrame(buffer: rtcBuffer,
                                       rotation: rotation.toRTCType(),
                                       timeStampNs: timeStampNs)

        capture(frame: rtcFrame,
                capturer: capturer,
                options: options)
    }

    // Capture a CMSampleBuffer
    func capture(sampleBuffer: CMSampleBuffer,
                 capturer: LKRTCVideoCapturer,
                 options: VideoCaptureOptions)
    {
        // Check if buffer is ready
        guard CMSampleBufferGetNumSamples(sampleBuffer) == 1,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer)
        else {
            log("Failed to capture, buffer is not ready", .warning)
            return
        }

        // attempt to determine rotation information if buffer is coming from ReplayKit
        var rotation: LKRTCVideoRotation?
        if #available(macOS 11.0, *),
           // Check rotation tags. Extensions see these tags, but `RPScreenRecorder` does not appear to set them.
           // On iOS 12.0 and 13.0 rotation tags (other than up) are set by extensions.
           let sampleOrientation = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil),
           let coreSampleOrientation = sampleOrientation.uint32Value
        {
            rotation = CGImagePropertyOrientation(rawValue: coreSampleOrientation)?.toRTCRotation()
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            log("Failed to capture, pixel buffer not found", .warning)
            return
        }

        let timeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timeStampNs = Int64(CMTimeGetSeconds(timeStamp) * Double(NSEC_PER_SEC))

        capture(pixelBuffer: pixelBuffer,
                capturer: capturer,
                timeStampNs: timeStampNs,
                rotation: rotation?.toLKType() ?? ._0,
                options: options)
    }

    /// Asks WebRTC's own adapter to scale frames down to `dimensions`.
    ///
    /// Frames handed to WebRTC must not be pre-scaled: when WebRTC adapts an
    /// `LKRTCCVPixelBuffer` whose adapted size differs from its crop size, it
    /// applies crop coordinates of the adapted frame to the raw buffer and
    /// encodes only a corner of it. The size limit goes through here instead.
    func requestOutputFormat(_ dimensions: Dimensions, fps: Int) {
        (delegate as? LKRTCVideoSource)?.adaptOutputFormat(toWidth: dimensions.width,
                                                          height: dimensions.height,
                                                          fps: Int32(fps))
    }

    // Process the captured frame
    private func _process(frame: LKRTCVideoFrame,
                          capturer: LKRTCVideoCapturer,
                          device: AVCaptureDevice?,
                          options: VideoCaptureOptions)
    {
        let schedule = _state.mutateWithoutObservation { state in
            // A buffer track can be primed before publishing.
            guard state.startStopCounter > 0 || self is BufferCapturer else { return false }
            let capture = Capture(frame: frame, capturer: capturer, device: device, options: options)
            state.pendingCapture = capture
            if state.repeatsLastFrameWhileIdle {
                state.lastCapture = capture
                state.hasFreshCapture = true
            }
            guard !state.isDrainingFrames else { return false }
            state.isDrainingFrames = true
            return true
        }
        if schedule { drainFrames() }
    }

    private func drainFrames() {
        processingQueue.async { [weak self] in
            guard let self else { return }
            while autoreleasepool(invoking: deliverNextFrame) {}
        }
    }

    private func deliverNextFrame() -> Bool {
        let next = _state.mutateWithoutObservation { state -> (Capture, UInt64)? in
            guard let capture = state.pendingCapture else {
                state.isDrainingFrames = false
                return nil
            }
            state.pendingCapture = nil
            return (capture, state.captureGeneration)
        }
        guard let (capture, generation) = next else { return false }
        deliver(capture, generation: generation)
        return true
    }

    /// Repeats only when the drain is idle. A new frame can replace a pending repeat, never vice versa.
    private func repeatLastFrameIfIdle() {
        let schedule = _state.mutateWithoutObservation { state in
            guard state.startStopCounter > 0 else { return false }
            guard !state.hasFreshCapture else {
                state.hasFreshCapture = false
                return false
            }
            guard !state.isDrainingFrames, let last = state.lastCapture else { return false }

            let frame = LKRTCVideoFrame(buffer: last.frame.buffer,
                                        rotation: last.frame.rotation,
                                        timeStampNs: Self.createTimeStampNs())
            state.pendingCapture = Capture(frame: frame, capturer: last.capturer, device: nil, options: last.options)
            state.isDrainingFrames = true
            return true
        }
        if schedule { drainFrames() }
    }

    private func deliver(_ capture: Capture, generation: UInt64) {
        var rtcFrame = capture.frame
        guard var lkFrame = rtcFrame.toLKType() else {
            log("Failed to convert a RTCVideoFrame to VideoFrame.", .error)
            return
        }

        // Apply processing if we have a processor attached.
        if let processor = _state.processor {
            guard let processedFrame = processor.process(frame: lkFrame) else {
                log("VideoProcessor didn't return a frame, skipping frame.", .warning)
                return
            }
            lkFrame = processedFrame
            rtcFrame = processedFrame.toRTCType()
        }

        // The processor can return after a stop or a restart.
        let dimensions = Dimensions(width: rtcFrame.width, height: rtcFrame.height).apply(rotation: rtcFrame.rotation)
        guard set(dimensions: dimensions, forGeneration: generation) else { return }

        delegate?.capturer(capture.capturer, didCapture: rtcFrame)

        let (device, options) = (capture.device, capture.options)
        rendererDelegates.notifyLatest { [weak self, lkFrame] renderer in
            guard self?._state.captureGeneration == generation else { return }
            renderer.render?(frame: lkFrame)
            renderer.render?(frame: lkFrame, captureDevice: device, captureOptions: options)
        }
    }
}
