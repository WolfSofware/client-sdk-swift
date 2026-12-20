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

class SampleBufferVideoRenderer: NativeView, Loggable {
    let sampleBufferDisplayLayer: AVSampleBufferDisplayLayer

    private struct State {
        var isMirrored: Bool = false
        var videoRotation: VideoRotation = ._0
    }

    private let _state = StateSync(State())
    private let pixelBuffers = SampleBufferDisplayPixelBufferProvider()
    // Set during initialization, before WebRTC can call renderFrame.
    private nonisolated(unsafe) var submitModernFrame: (@Sendable (LKRTCVideoFrame) -> Void)?

    override init(frame: CGRect) {
        sampleBufferDisplayLayer = AVSampleBufferDisplayLayer()
        super.init(frame: frame)
        sampleBufferDisplayLayer.videoGravity = .resizeAspectFill
        if #available(macOS 14.0, iOS 17.0, tvOS 17.0, visionOS 1.0, *) {
            let pipeline = SampleBufferFramePipeline(output: sampleBufferDisplayLayer.sampleBufferRenderer,
                                                     pixelBuffers: pixelBuffers) { [weak self] rotation in
                self?.updateRotation(rotation)
            }
            submitModernFrame = { pipeline.submit($0) }
        }
        #if os(macOS)
        // this is required for macOS
        wantsLayer = true
        layer?.insertSublayer(sampleBufferDisplayLayer, at: 0)
        #elseif os(iOS) || os(visionOS) || os(tvOS)
        layer.insertSublayer(sampleBufferDisplayLayer, at: 0)
        #else
        fatalError("Unimplemented")
        #endif
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func performLayout() {
        super.performLayout()

        let (rotation, isMirrored) = _state.read { ($0.videoRotation, $0.isMirrored) }
        sampleBufferDisplayLayer.transform = CATransform3D.from(rotation: rotation, isMirrored: isMirrored)
        sampleBufferDisplayLayer.frame = bounds

        sampleBufferDisplayLayer.removeAllAnimations()
    }
}

extension SampleBufferVideoRenderer: LKRTCVideoRenderer {
    nonisolated func setSize(_: CGSize) {}

    nonisolated func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        if let submitModernFrame {
            submitModernFrame(frame)
            return
        }

        guard let sampleBuffer = pixelBuffers.makeSampleBuffer(from: frame) else { return }
        updateRotation(frame.rotation.toLKType())
        Task { @MainActor [weak self] in
            guard let layer = self?.sampleBufferDisplayLayer else { return }
            if layer.status == .failed || layer.requiresFlushToResumeDecoding {
                self?.log("Sample buffer display layer needs to be flushed: \(String(describing: layer.error))", .warning)
                layer.flush()
            }
            layer.enqueue(sampleBuffer)
        }
    }

    private nonisolated func updateRotation(_ rotation: VideoRotation) {
        let changed = _state.mutateWithoutObservation { state in
            guard state.videoRotation != rotation else { return false }
            state.videoRotation = rotation
            return true
        }
        if changed { Task { @MainActor [weak self] in self?.setNeedsLayout() } }
    }
}

/// AVFoundation's video renderer can enqueue off-main. Keep only the newest raw frame while it
/// is full; in particular, do not crop or wrap frames that the renderer cannot accept.
@available(macOS 14.0, iOS 17.0, tvOS 17.0, visionOS 1.0, *)
private final class SampleBufferFramePipeline: @unchecked Sendable, Loggable {
    private let output: AVSampleBufferVideoRenderer
    private let pixelBuffers: SampleBufferDisplayPixelBufferProvider
    private let onPresented: @Sendable (VideoRotation) -> Void
    private let queue = DispatchQueue(label: "io.livekit.render.samplebuffer", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let frames = LatestRenderSlot<LKRTCVideoFrame>()

    // Confined to queue.
    private var waitingForOutput = false
    private var statusObservation: NSKeyValueObservation?

    init(output: AVSampleBufferVideoRenderer, pixelBuffers: SampleBufferDisplayPixelBufferProvider,
         onPresented: @escaping @Sendable (VideoRotation) -> Void)
    {
        self.output = output
        self.pixelBuffers = pixelBuffers
        self.onPresented = onPresented
        statusObservation = output.observe(\.status, options: [.new]) { [weak self] _, change in
            guard change.newValue == .failed else { return }
            self?.queue.async { [weak self] in
                guard let self, frames.resume() else { return }
                drain()
            }
        }
    }

    deinit {
        if waitingForOutput { output.stopRequestingMediaData() }
    }

    func submit(_ frame: LKRTCVideoFrame) {
        guard frames.offer(frame) else { return }
        queue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        while !frames.finishIfEmpty() {
            if output.status == .failed || output.requiresFlushToResumeDecoding {
                log("Sample buffer renderer needs to be flushed: \(String(describing: output.error))", .warning)
                output.flush()
            }
            guard output.isReadyForMoreMediaData else {
                frames.suspend()
                waitForOutput()
                return
            }
            stopWaiting()
            guard let frame = frames.next() else { return }
            autoreleasepool {
                guard let sample = pixelBuffers.makeSampleBuffer(from: frame) else { return }
                output.enqueue(sample)
                onPresented(frame.rotation.toLKType())
            }
        }
    }

    private func waitForOutput() {
        guard !waitingForOutput else { return }
        waitingForOutput = true
        output.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, waitingForOutput else { return }
            stopWaiting()
            if frames.resume() { drain() }
        }
    }

    private func stopWaiting() {
        guard waitingForOutput else { return }
        output.stopRequestingMediaData()
        waitingForOutput = false
    }
}

extension SampleBufferVideoRenderer: Mirrorable {
    func set(isMirrored: Bool) {
        let didUpdateIsMirrored = _state.mutate {
            let result = $0.isMirrored != isMirrored
            $0.isMirrored = isMirrored
            return result
        }

        if didUpdateIsMirrored {
            setNeedsLayout()
        }
    }
}

/// Produces `CVPixelBuffer`s that match the logical frame geometry expected by
/// `AVSampleBufferDisplayLayer`, including any WebRTC crop/scale metadata.
final class SampleBufferDisplayPixelBufferProvider: @unchecked Sendable, Loggable {
    private struct PoolConfiguration: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: OSType
    }

    private struct State {
        var poolConfiguration: PoolConfiguration?
        var pixelBufferPool: CVPixelBufferPool?
    }

    private let _state = StateSync(State())

    func makeSampleBuffer(from frame: LKRTCVideoFrame) -> CMSampleBuffer? {
        guard let pixelBuffer = makePixelBuffer(from: frame.buffer), let sample = CMSampleBuffer.from(pixelBuffer) else {
            log("Failed to prepare a video sample buffer", .error)
            return nil
        }
        return sample
    }

    func makePixelBuffer(from buffer: LKRTCVideoFrameBuffer) -> CVPixelBuffer? {
        if let rtcPixelBuffer = buffer as? LKRTCCVPixelBuffer {
            return makePixelBuffer(from: rtcPixelBuffer)
        }

        if let rtcI420Buffer = buffer as? any LKRTCI420BufferProtocol {
            return rtcI420Buffer.toPixelBuffer()
        }

        log("Unsupported video frame buffer type: \(type(of: buffer))", .error)
        return nil
    }

    private func makePixelBuffer(from buffer: LKRTCCVPixelBuffer) -> CVPixelBuffer? {
        let requiresScaling = buffer.requiresScaling(toWidth: buffer.width, height: buffer.height)
        // Fast path: the backing CVPixelBuffer already matches the logical frame.
        if !requiresScaling, !buffer.requiresCropping() {
            return buffer.pixelBuffer
        }

        let pixelBufferPool: CVPixelBufferPool? = _state.mutate { state in
            let configuration = PoolConfiguration(width: Int(buffer.width),
                                                  height: Int(buffer.height),
                                                  pixelFormat: CVPixelBufferGetPixelFormatType(buffer.pixelBuffer))

            if state.poolConfiguration != configuration {
                state.poolConfiguration = configuration
                state.pixelBufferPool = Self.makePixelBufferPool(configuration: configuration)
            }

            return state.pixelBufferPool
        }

        guard let pixelBufferPool else {
            log("Failed to create pixel buffer pool for sample-buffer rendering", .error)
            return nil
        }

        // Materialize a new CVPixelBuffer because AVSampleBufferDisplayLayer
        // cannot interpret RTCCVPixelBuffer crop metadata on its own.
        guard let outputPixelBuffer = Self.makePixelBuffer(from: pixelBufferPool) else {
            log("Failed to allocate pixel buffer for sample-buffer rendering", .error)
            return nil
        }

        // WebRTC's NV12 crop-only path copies the visible planes without touching scratch space.
        let tempBufferSize = requiresScaling ? Int(buffer.bufferSizeForCroppingAndScaling(toWidth: buffer.width,
                                                                                          height: buffer.height)) : 0

        let didCropAndScale: Bool
        if tempBufferSize > 0 {
            // The NV12 scaler writes its scratch planes before reading them.
            didCropAndScale = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: tempBufferSize) {
                buffer.cropAndScale(to: outputPixelBuffer, withTempBuffer: $0.baseAddress)
            }
        } else {
            didCropAndScale = buffer.cropAndScale(to: outputPixelBuffer, withTempBuffer: nil)
        }

        guard didCropAndScale else {
            log("Failed to crop and scale RTCCVPixelBuffer for sample-buffer rendering", .error)
            return nil
        }

        return outputPixelBuffer
    }

    private static func makePixelBufferPool(configuration: PoolConfiguration) -> CVPixelBufferPool? {
        let options = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferWidthKey as String: configuration.width,
            kCVPixelBufferHeightKey as String: configuration.height,
            kCVPixelBufferPixelFormatTypeKey as String: configuration.pixelFormat,
        ] as [String: Any]

        let poolAttributes = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 4,
        ] as CFDictionary

        var pixelBufferPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                             poolAttributes,
                                             options as CFDictionary,
                                             &pixelBufferPool)

        guard status == kCVReturnSuccess else {
            return nil
        }

        return pixelBufferPool
    }

    private static func makePixelBuffer(from pixelBufferPool: CVPixelBufferPool) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                        pixelBufferPool,
                                                        &pixelBuffer)

        guard status == kCVReturnSuccess else {
            return nil
        }

        return pixelBuffer
    }
}

extension CATransform3D {
    static let mirror = CATransform3DMakeScale(-1.0, 1.0, 1.0)

    static func from(rotation: VideoRotation, isMirrored: Bool) -> CATransform3D {
        var transform: CATransform3D = switch rotation {
        case ._0:
            CATransform3DIdentity
        case ._90:
            CATransform3DMakeRotation(.pi / 2.0, 0, 0, 1)
        case ._180:
            CATransform3DMakeRotation(.pi, 0, 0, 1)
        case ._270:
            CATransform3DMakeRotation(-.pi / 2.0, 0, 0, 1)
        }

        if isMirrored {
            transform = CATransform3DConcat(transform, mirror)
        }

        return transform
    }
}
