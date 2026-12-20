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

import CoreVideo
import Foundation
@testable import LiveKit
import LiveKitWebRTC
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite struct VideoCaptureQueueTests {
    private final class SlowFirstFrame: VideoProcessor, Sendable {
        let entered = StateSync(false)
        let processed = StateSync<[Int64]>([])
        private let semaphore = DispatchSemaphore(value: 0)

        func process(frame: VideoFrame) -> VideoFrame? {
            processed.mutate { $0.append(frame.timeStampNs) }
            if frame.timeStampNs == 1 {
                entered.mutate { $0 = true }
                _ = semaphore.wait(timeout: .now() + .seconds(3))
            }
            return frame
        }

        func resume() { semaphore.signal() }
    }

    private final class Sink: NSObject, VideoRenderer, Sendable {
        let timestamps = StateSync<[Int64]>([])
        let onFrame: @Sendable (Int64) -> Void

        init(onFrame: @escaping @Sendable (Int64) -> Void = { _ in }) {
            self.onFrame = onFrame
        }

        @MainActor var isAdaptiveStreamEnabled: Bool { false }
        @MainActor var adaptiveStreamSize: CGSize { .zero }

        func render(frame: VideoFrame) {
            onFrame(frame.timeStampNs)
            timestamps.mutate { $0.append(frame.timeStampNs) }
        }
    }

    private final class Outgoing: NSObject, LKRTCVideoCapturerDelegate, Sendable {
        let timestamps = StateSync<[Int64]>([])

        func capturer(_: LKRTCVideoCapturer, didCapture frame: LKRTCVideoFrame) {
            timestamps.mutate { $0.append(frame.timeStampNs) }
        }
    }

    private func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return try #require(buffer)
    }

    @Test
    func aSlowFrameIsFollowedByTheMostRecentCapture() async throws {
        let track = await LocalVideoTrack.createBufferTrack(source: .camera)
        let capturer = try #require(track.capturer as? BufferCapturer)
        let buffer = try makeBuffer()
        let slow = SlowFirstFrame()
        let sink = Sink()
        track.processor = slow
        track.add(videoRenderer: sink)
        defer { slow.resume() }

        capturer.capture(buffer, timeStampNs: 1)
        try await poll(timeout: 1, interval: 0.01, for: "first frame held in the processor") { slow.entered.copy() }
        for timestamp in Int64(2) ... 20 { capturer.capture(buffer, timeStampNs: timestamp) }
        slow.resume()

        try await poll(timeout: 1, interval: 0.01, for: "latest pending frame is rendered") { sink.timestamps.copy().contains(20) }
        capturer.capture(buffer, timeStampNs: 21)
        try await poll(timeout: 1, interval: 0.01, for: "drain accepts new frames after catching up") { sink.timestamps.copy().contains(21) }
        #expect(slow.processed.copy() == [1, 20, 21])
        #expect(sink.timestamps.copy().suffix(2) == [20, 21])
    }

    @Test
    func aBlockedLocalRendererDoesNotDelayWebRTC() async throws {
        let outgoing = Outgoing()
        let capturer = BufferCapturer(delegate: outgoing, options: BufferCaptureOptions())
        let buffer = try makeBuffer()
        let entered = StateSync(false)
        let release = DispatchSemaphore(value: 0)
        let sink = Sink { timestamp in
            if timestamp == 1 {
                entered.mutate { $0 = true }
                _ = release.wait(timeout: .now() + .seconds(3))
            }
        }
        defer { release.signal() }
        capturer.rendererDelegates.add(delegate: sink)

        capturer.capture(buffer, timeStampNs: 1)
        try await poll(timeout: 1, interval: 0.01, for: "first local frame held at the renderer") { entered.copy() }

        for timestamp in Int64(2) ... 8 {
            capturer.capture(buffer, timeStampNs: timestamp)
            try await poll(timeout: 1, interval: 0.01, for: "frame reaching WebRTC before local rendering unblocks") {
                outgoing.timestamps.copy().last == timestamp
            }
        }

        release.signal()
        try await poll(timeout: 1, interval: 0.01, for: "latest frame reaches the unblocked renderer") { sink.timestamps.copy().contains(8) }
        #expect(outgoing.timestamps.copy() == Array(Int64(1) ... 8))
        #expect(sink.timestamps.copy() == [1, 8])
    }

    @Test
    func restartDoesNotRenderOldPendingOrInFlightFrames() async throws {
        let track = await LocalVideoTrack.createBufferTrack(source: .camera)
        let capturer = try #require(track.capturer as? BufferCapturer)
        let buffer = try makeBuffer()
        let slow = SlowFirstFrame()
        let sink = Sink()
        track.processor = slow
        track.add(videoRenderer: sink)
        defer { slow.resume() }

        try await track.start()
        capturer.capture(buffer, timeStampNs: 1)
        try await poll(timeout: 1, interval: 0.01, for: "first frame held in the processor") { slow.entered.copy() }
        capturer.capture(buffer, timeStampNs: 2)
        try await track.stop()
        try await track.start()
        capturer.capture(buffer, timeStampNs: 3)
        slow.resume()

        try await poll(timeout: 1, interval: 0.01, for: "a frame from the restarted capture") { sink.timestamps.copy().contains(3) }
        #expect(sink.timestamps.copy() == [3])
        try await track.stop()
    }

    @Test
    func aScreenFrameCapturedBeforeStartStillRepeatsWhenIdle() async throws {
        let track = await LocalVideoTrack.createBufferTrack()
        let capturer = try #require(track.capturer as? BufferCapturer)
        let sink = Sink()
        track.add(videoRenderer: sink)
        capturer.capture(try makeBuffer(), timeStampNs: 1)
        try await poll(timeout: 1, interval: 0.01, for: "screen primed with one frame") { sink.timestamps.copy() == [1] }
        try await track.start()
        try await poll(timeout: 3, interval: 0.02, for: "a fresh timestamp for the idle frame") {
            sink.timestamps.copy().contains { $0 > 1 }
        }
        try await track.stop()
    }
}
