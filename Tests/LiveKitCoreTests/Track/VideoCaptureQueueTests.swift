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
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite struct VideoCaptureQueueTests {
    private final class SlowFirstFrame: VideoProcessor, Sendable {
        let entered = StateSync(false)
        private let semaphore = DispatchSemaphore(value: 0)

        func process(frame: VideoFrame) -> VideoFrame? {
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

        @MainActor var isAdaptiveStreamEnabled: Bool { false }
        @MainActor var adaptiveStreamSize: CGSize { .zero }

        func render(frame: VideoFrame) {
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
        #expect(sink.timestamps.copy() == [1, 20, 21])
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
