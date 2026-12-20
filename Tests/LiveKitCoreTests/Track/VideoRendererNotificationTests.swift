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

import Foundation
@testable import LiveKit
import Testing

@Suite struct VideoRendererNotificationTests {
    private final class Renderer: NSObject, Sendable {
        let frames = StateSync<[Int]>([])
    }

    @Test
    func aBlockedRendererReceivesOnlyTheLatestPendingFrame() async throws {
        let delegates = MulticastDelegate<Renderer>(label: "VideoRendererNotificationTests")
        let renderer = Renderer()
        let replacement = Renderer()
        let entered = AsyncCompleter<Void>(label: "FirstFrameEntered", defaultTimeout: 3)
        let latestDelivered = AsyncCompleter<Void>(label: "LatestFrameDelivered", defaultTimeout: 3)
        let release = DispatchSemaphore(value: 0)
        delegates.add(delegate: renderer)
        defer { release.signal() }

        delegates.notifyLatest {
            $0.frames.mutate { $0.append(1) }
            entered.resume(returning: ())
            release.wait()
        }
        try await entered.wait()

        for frame in 2 ... 20 {
            delegates.notifyLatest {
                $0.frames.mutate { $0.append(frame) }
                if frame == 20 { latestDelivered.resume(returning: ()) }
            }
        }
        delegates.remove(delegate: renderer)
        delegates.add(delegate: replacement)
        delegates.notify { $0.frames.mutate { $0.append(21) } }
        release.signal()

        try await latestDelivered.wait()
        await delegates.notifyAsync { $0.frames.mutate { $0.append(22) } }
        #expect(renderer.frames.copy() == [1, 20])
        #expect(replacement.frames.copy() == [21, 22])
    }
}
