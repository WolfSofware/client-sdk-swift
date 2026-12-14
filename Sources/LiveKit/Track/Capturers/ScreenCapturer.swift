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

#if (os(macOS) || (os(iOS) && !targetEnvironment(macCatalyst))) && canImport(ScreenCaptureKit)

import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

internal import LiveKitWebRTC

/// Shared engine for ScreenCaptureKit-backed capturers across platforms.
///
/// Owns the `SCStream` lifecycle, sample-buffer delivery (``ScreenCaptureKit/SCStreamOutput``),
/// the stream delegate, and frame capture. Subclasses supply the
/// `SCContentFilter` and `SCStreamConfiguration` for their platform — see ``MacOSScreenCapturer``
/// (enumerated sources) and ``IOSScreenCapturer`` (system picker, iOS 27+).
@available(macOS 12.3, iOS 27.0, *)
public class ScreenCapturer: VideoCapturer, @unchecked Sendable {
    let capturer = RTC.createVideoCapturer()

    /// The ``ScreenShareCaptureOptions`` used for this capturer.
    public let options: ScreenShareCaptureOptions

    /// Destination for captured app audio; falls back to the mic mixer.
    weak var appAudioSink: AppAudioSink?

    // Only written from the SCStream callback queue.
    private var didWarnMissingAppAudioSink = false

    struct State {
        var scStream: SCStream?
        // Output size last requested from WebRTC's adapter.
        var requestedFormat: Dimensions?
    }

    let _screenCapturerState = StateSync(State())
    private let streamStoppedHandler = StateSync<(@Sendable (NSError) -> Void)?>(nil)

    /// Called only when ScreenCaptureKit ends the active stream, with its original error.
    /// Set before publishing the track; the handler runs off the main actor.
    public var onStreamStopped: (@Sendable (NSError) -> Void)? {
        get { streamStoppedHandler.read { $0 } }
        set { streamStoppedHandler.mutate { $0 = newValue } }
    }

    /// The active `SCStream` while capturing, otherwise `nil`.
    var scStream: SCStream? { _screenCapturerState.read { $0.scStream } }

    init(delegate: LKRTCVideoCapturerDelegate, options: ScreenShareCaptureOptions) {
        self.options = options
        super.init(delegate: delegate)
    }

    /// Creates the `SCStream` for `filter`/`configuration`, registers outputs, and stores it.
    ///
    /// Call `SCStream.startCapture()` on the returned stream to begin sample delivery.
    func makeStream(filter: SCContentFilter, configuration: SCStreamConfiguration) throws -> SCStream {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: nil)
        if options.appAudio, #available(macOS 13.0, *) {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: nil)
        }
        _screenCapturerState.mutate { $0.scStream = stream }
        return stream
    }

    /// Stops and releases only the stream we still own.
    func teardownStream() async {
        guard let stream = takeStream() else { return }
        try? await stream.stopCapture()
        removeOutputs(from: stream)
    }

    private func takeStream(matching expected: SCStream? = nil) -> SCStream? {
        _screenCapturerState.mutate { state in
            guard let stream = state.scStream, expected == nil || stream === expected else { return nil }
            state.scStream = nil
            state.requestedFormat = nil
            return stream
        }
    }

    private func removeOutputs(from stream: SCStream) {
        try? stream.removeStreamOutput(self, type: .screen)
        if options.appAudio, #available(macOS 13.0, *) {
            try? stream.removeStreamOutput(self, type: .audio)
        }
    }

    private func finishSystemStop() async throws {
        // ScreenCaptureKit already stopped the stream. Only reset VideoCapturer.
        try await super.stopCapture()
    }

    // Common capture func
    private func capture(_ sampleBuffer: CMSampleBuffer, contentRect: CGRect, scaleFactor: CGFloat = 1.0) {
        // Get the pixel buffer that contains the image data.
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }

        let timeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timeStampNs = Int64(CMTimeGetSeconds(timeStamp) * Double(NSEC_PER_SEC))

        let (rtcPixelBuffer, targetDimensions) = Self.frameBuffer(pixelBuffer,
                                                                  contentRect: contentRect,
                                                                  scaleFactor: scaleFactor,
                                                                  maxDimension: options.dimensions.max)
        let formatChanged = _screenCapturerState.mutate {
            guard $0.requestedFormat != targetDimensions else { return false }
            $0.requestedFormat = targetDimensions
            return true
        }
        if formatChanged {
            requestOutputFormat(targetDimensions, fps: options.fps)
        }

        let rtcFrame = LKRTCVideoFrame(buffer: rtcPixelBuffer,
                                       rotation: ._0,
                                       timeStampNs: timeStampNs)

        capture(frame: rtcFrame, capturer: capturer, options: options)
    }

    /// The content of a captured frame for WebRTC, and the size to cap it to.
    ///
    /// The buffer is only cropped to the content, never pre-scaled: WebRTC applies its own
    /// crop coordinates (taken in the adapted frame's space) to the raw buffer when it scales
    /// down under load, so a pre-scaled buffer would encode only a corner of the screen. The
    /// cap goes to WebRTC's adapter instead, with the content's aspect ratio, which keeps it
    /// from cropping the edges. See `VideoCapturer.requestOutputFormat`.
    static func frameBuffer(_ pixelBuffer: CVPixelBuffer,
                            contentRect: CGRect,
                            scaleFactor: CGFloat,
                            maxDimension: Int32) -> (LKRTCCVPixelBuffer, Dimensions)
    {
        // Even sizes: the encoder takes the crop as is when no scaling is needed.
        let content = Dimensions(width: Int32((contentRect.width * scaleFactor).rounded(.down)) & ~1,
                                 height: Int32((contentRect.height * scaleFactor).rounded(.down)) & ~1)
        let target = content.aspectFit(size: maxDimension).toEncodeSafeDimensions()
        let buffer = LKRTCCVPixelBuffer(pixelBuffer: pixelBuffer,
                                        adaptedWidth: content.width,
                                        adaptedHeight: content.height,
                                        cropWidth: content.width,
                                        cropHeight: content.height,
                                        cropX: Int32(contentRect.origin.x * scaleFactor),
                                        cropY: Int32(contentRect.origin.y * scaleFactor))
        return (buffer, target)
    }

    // MARK: - SCStreamOutput

    func handle(sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard case .started = captureState else {
            log("Skipping capture since captureState is not .started")
            return
        }

        // Return early if the sample buffer is invalid.
        guard sampleBuffer.isValid else { return }

        if case .audio = outputType {
            guard let pcm = sampleBuffer.toAVAudioPCMBuffer() else { return }
            if let appAudioSink {
                appAudioSink.capture(appAudio: pcm)
            } else if options.appAudioPublishMode == .separateTrack {
                // The separate app-audio track's sink is gone, e.g. the audio
                // track failed to publish or was unpublished mid-share. Drop
                // the buffer instead of silently mixing app audio back into
                // the microphone track.
                if !didWarnMissingAppAudioSink {
                    didWarnMissingAppAudioSink = true
                    log("App audio configured as a separate track but no sink is attached, dropping app audio", .warning)
                }
            } else {
                AudioManager.shared.mixer.capture(appAudio: pcm)
            }
        } else if case .screen = outputType {
            // Retrieve the array of metadata attachments from the sample buffer.
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer,
                                                                                 createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                let attachments = attachmentsArray.first else { return }

            // Validate the status of the frame. If it isn't `.complete`, return nil.
            guard let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRawValue),
                  status == .complete else { return }

            // Retrieve the content rectangle, scale, and scale factor.
            guard let contentRectDict = attachments[.contentRect],
                  let contentRect = CGRect(dictionaryRepresentation: contentRectDict as! CFDictionary), // swiftlint:disable:this force_cast
                  // let contentScale = attachments[.contentScale] as? CGFloat,
                  let scaleFactor = attachments[.scaleFactor] as? CGFloat else { return }

            capture(sampleBuffer, contentRect: contentRect, scaleFactor: scaleFactor)
        }
    }
}

// MARK: - SCStreamDelegate

@available(macOS 12.3, iOS 27.0, *)
extension ScreenCapturer: SCStreamDelegate {
    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard let detached = takeStream(matching: stream) else { return }
        // Only this task removes outputs after claiming the stream.
        nonisolated(unsafe) let stopped = detached
        let cause = error as NSError
        let handler = onStreamStopped
        log("Stream stopped with error: \(cause)", .error)
        Task { [weak self] in
            self?.removeOutputs(from: stopped)
            try? await self?.finishSystemStop()
            handler?(cause)
        }
    }
}

// MARK: - SCStreamOutput

@available(macOS 12.3, iOS 27.0, *)
extension ScreenCapturer: SCStreamOutput {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                       of outputType: SCStreamOutputType)
    {
        guard stream === scStream else { return }
        handle(sampleBuffer: sampleBuffer, of: outputType)
    }
}

#endif
