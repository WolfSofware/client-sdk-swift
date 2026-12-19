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

#if os(macOS) && canImport(ScreenCaptureKit)

import CoreVideo
import Foundation
@testable import LiveKit
import LiveKitWebRTC
import ScreenCaptureKit
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ScreenStreamStopTests {
    private final class Capturer: ScreenCapturer, @unchecked Sendable {
        let stopCalls = StateSync(0)

        override func stopCapture() async throws -> Bool {
            stopCalls.mutate { $0 += 1 }
            await teardownStream()
            return try await super.stopCapture()
        }
    }

    @Test
    func systemStopDeliversTheActiveStreamsErrorWithoutCallingStopAgain() async throws {
        let source = RTC.createVideoSource(forScreenShare: true)
        let capturer = Capturer(delegate: source, options: ScreenShareCaptureOptions())
        let old = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let current = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let (errors, continuation) = AsyncStream<NSError>.makeStream()
        capturer.onStreamStopped = {
            continuation.yield($0)
            continuation.finish()
        }

        try #require(await capturer.startCapture())
        capturer._screenCapturerState.mutate { $0.scStream = current }
        capturer.stream(old, didStopWithError: NSError(domain: SCStreamErrorDomain, code: -3808))
        capturer.stream(current, didStopWithError: NSError(domain: SCStreamErrorDomain, code: -3821))
        let error = try #require(await errors.first { _ in true })
        #expect(error.domain == SCStreamErrorDomain)
        #expect(error.code == -3821)
        #expect(capturer.captureState == .stopped)
        #expect(capturer.stopCalls.copy() == 0)
    }
}

/// What WebRTC hands on when it scales a screen frame down by itself (under load, with
/// maintain-framerate): the part of the raw capture buffer that reaches the encoder.
@Suite struct ScreenFrameAdaptationTests {
    private final class Sink: NSObject, LKRTCVideoRenderer, @unchecked Sendable {
        var last: LKRTCCVPixelBuffer?
        func setSize(_: CGSize) {}
        func renderFrame(_ frame: LKRTCVideoFrame?) {
            if let buffer = frame?.buffer as? LKRTCCVPixelBuffer { last = buffer }
        }
    }

    /// The buffer WebRTC delivers for `buffer` once its adapter is capped at `width`×`height`.
    private func delivered(_ buffer: LKRTCCVPixelBuffer, cappedAt width: Int32, _ height: Int32) -> LKRTCCVPixelBuffer? {
        let source = RTC.createVideoSource(forScreenShare: true)
        let track = RTC.createVideoTrack(source: source)
        let sink = Sink()
        track.add(sink)
        source.adaptOutputFormat(toWidth: width, height: height, fps: 30)
        source.capturer(LKRTCVideoCapturer(), didCapture: LKRTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: 1_000_000_000))
        track.remove(sink)
        return sink.last
    }

    private func rawBuffer() throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 400, 200, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer)
        return try #require(pixelBuffer)
    }

    @Test("a pre-scaled buffer loses all but a corner when WebRTC scales it down")
    func preScaledBufferIsCroppedToACorner() throws {
        // The way frames used to be built: content 400×200 already scaled to 200×100.
        let preScaled = try LKRTCCVPixelBuffer(pixelBuffer: rawBuffer(), adaptedWidth: 200, adaptedHeight: 100,
                                               cropWidth: 400, cropHeight: 200, cropX: 0, cropY: 0)
        let out = try #require(delivered(preScaled, cappedAt: 100, 50))
        // Crop coordinates of the 200×100 frame land on the 400×200 raw buffer.
        #expect(out.cropWidth == 200 && out.cropHeight == 100)
    }

    @Test("a screen frame keeps the whole content when WebRTC scales it down")
    func screenFrameKeepsTheWholeContent() throws {
        let raw = try rawBuffer()
        let (buffer, target) = try #require(ScreenCapturer.frameBuffer(raw,
                                                                      contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
                                                                      scaleFactor: 2,
                                                                      maxDimension: 100))
        #expect(target.width == 100 && target.height == 50, "the cap keeps the content's aspect ratio")
        // Under load WebRTC goes below our cap: half of it here.
        let out = try #require(delivered(buffer, cappedAt: target.width / 2, target.height / 2))
        // Even-size alignment may trim a few rows; a corner would be half of each side.
        #expect(out.cropWidth >= 380 && out.cropHeight >= 180, "the whole content, not a corner")
        #expect(out.width <= 50 && out.height <= 25, "scaled down by WebRTC")
    }

    @Test
    func captureSurfacesPreserveDisplayAspectRatioAndAllowWindowResize() {
        let retina = Dimensions(width: 2940, height: 1912)
        let display = MacOSScreenCapturer.captureSize(retina, maxDimension: 1920, isDisplay: true)
        #expect(display == Dimensions(width: 1920, height: 1248))
        let portrait = MacOSScreenCapturer.captureSize(retina.swapped(), maxDimension: 1920, isDisplay: true)
        #expect(portrait == display.swapped())
        #expect(MacOSScreenCapturer.captureSize(retina, maxDimension: 3840, isDisplay: true) == retina)

        let windowCanvas = Dimensions(width: 2940, height: 1912)
        let window = MacOSScreenCapturer.captureSize(windowCanvas, maxDimension: 1920, isDisplay: false)
        #expect(window == Dimensions(width: 1920, height: 1912))
        #expect(MacOSScreenCapturer.captureSize(windowCanvas, maxDimension: 3840, isDisplay: false) == windowCanvas)
    }

    @Test
    func downscaledWindowKeepsItsOffsetAndResizedAspectRatio() throws {
        let raw = try rawBuffer()
        // The output surface is 400×200. SCK reports its already-downscaled content in points.
        let (wide, target) = try #require(ScreenCapturer.frameBuffer(raw,
                                                                    contentRect: CGRect(x: 20, y: 10, width: 160, height: 80),
                                                                    scaleFactor: 2,
                                                                    maxDimension: 320))
        let deliveredWide = try #require(delivered(wide, cappedAt: 160, 80))
        #expect(target == Dimensions(width: 320, height: 160))
        #expect(deliveredWide.width == 160 && deliveredWide.height == 80)
        #expect(CVPixelVideoBuffer(rtcCVPixelBuffer: deliveredWide).contentRect == CGRect(x: 40, y: 20, width: 320, height: 160))

        let (tall, _) = try #require(ScreenCapturer.frameBuffer(raw,
                                                                contentRect: CGRect(x: 70, y: 5, width: 45, height: 90),
                                                                scaleFactor: 2,
                                                                maxDimension: 320))
        #expect(CVPixelVideoBuffer(rtcCVPixelBuffer: tall).contentRect == CGRect(x: 140, y: 10, width: 90, height: 180))
        let deliveredTall = try #require(delivered(tall, cappedAt: 48, 96))
        #expect(deliveredTall.width <= 48 && deliveredTall.height <= 96)
        #expect(abs(2 * deliveredTall.width - deliveredTall.height) <= 2)
        #expect(deliveredTall.cropWidth == 90 && deliveredTall.cropHeight == 180)
    }
}

#endif
