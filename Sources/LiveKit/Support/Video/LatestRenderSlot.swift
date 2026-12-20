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

/// The latest raw input and a single reservation to drain it on the consumer's serial queue.
final class LatestRenderSlot<Value>: Sendable {
    private struct State {
        var pending: Value?
        var draining = false
    }

    private let state = StateSync(State())

    /// Returns true only for the producer responsible for scheduling the drain.
    func offer(_ value: Value) -> Bool {
        state.mutateWithoutObservation {
            $0.pending = value
            guard !$0.draining else { return false }
            $0.draining = true
            return true
        }
    }

    func next() -> Value? {
        state.mutateWithoutObservation {
            guard let value = $0.pending else {
                $0.draining = false
                return nil
            }
            $0.pending = nil
            return value
        }
    }

    func finishIfEmpty() -> Bool {
        state.mutateWithoutObservation {
            guard $0.pending == nil else { return false }
            $0.draining = false
            return true
        }
    }

    /// Stop draining without throwing away the final frame if the sink is temporarily full.
    func suspend() {
        state.mutateWithoutObservation { $0.draining = false }
    }

    func resume() -> Bool {
        state.mutateWithoutObservation {
            guard !$0.draining, $0.pending != nil else { return false }
            $0.draining = true
            return true
        }
    }
}
