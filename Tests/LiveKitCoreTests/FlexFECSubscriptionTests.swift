import CoreVideo
import Foundation
@testable import LiveKit
import Testing
#if canImport(LiveKitTestSupport)
import LiveKitTestSupport
#endif

@Suite(.tags(.media, .e2e), TestLimits.e2e)
struct FlexFECSubscriptionTests {
    @Test func singleLayerPausesAndSubscriberReceivesRepairs() async throws {
        let roomName = UUID().uuidString
        let url = TestEnvironment.liveKitServerUrl()
        try await TestEnvironment.waitForServer(url)
        let publisher = Room()
        let viewer = Room()

        do {
            let publishToken = try TestEnvironment.liveKitServerToken(for: roomName, identity: "publisher", canPublish: true)
            let viewerToken = try TestEnvironment.liveKitServerToken(for: roomName, identity: "viewer")
            try await publisher.connect(url: url, token: publishToken, roomOptions: RoomOptions(dynacast: true))
            try await viewer.connect(url: url, token: viewerToken, connectOptions: ConnectOptions(autoSubscribe: false),
                                     roomOptions: RoomOptions(reportRemoteTrackStatistics: true))

            let track = await LocalVideoTrack.createBufferTrack(reportStatistics: true)
            let capturer = try #require(track.capturer as? BufferCapturer)
            let capture = Task.detached {
                var pixelBuffer: CVPixelBuffer?
                let result = CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
                guard result == kCVReturnSuccess, let pixelBuffer else { return }
                while !Task.isCancelled {
                    capturer.capture(pixelBuffer)
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            defer { capture.cancel() }

            let local = try await publisher.localParticipant.publish(videoTrack: track,
                options: VideoPublishOptions(simulcast: false, preferredCodec: .h264, preferredBackupCodec: .none))
            let identity = try #require(publisher.localParticipant.identity)
            try await poll(timeout: 10, interval: 0.1, for: "remote publication without subscription") {
                viewer.remoteParticipants[identity]?.trackPublications[local.sid] is RemoteTrackPublication
            }
            let remote = try #require(viewer.remoteParticipants[identity]?.trackPublications[local.sid] as? RemoteTrackPublication)
            let sender = try #require(track._state.rtpSender)
            try await expectEncoding(sender, active: false, "without viewers")

            try await remote.set(subscribed: true)
            try await expectEncoding(sender, active: true, "with the first viewer")
            try await poll(timeout: 10, interval: 0.1, for: "first subscriber to receive the track") {
                remote.track != nil
            }
            let received = try #require(remote.track as? RemoteVideoTrack)
            try await remote.set(fecProtection: .fixed(.low))
            try await poll(timeout: 10, interval: 0.1, for: "server FlexFEC repair packets") {
                received.statistics?.inboundRtpStream.contains { ($0.fecPacketsReceived ?? 0) > 0 } == true
            }

            try await remote.set(subscribed: false)
            try await expectEncoding(sender, active: false, "after the last viewer left")

            try await remote.set(subscribed: true)
            try await poll(timeout: 10, interval: 0.1, for: "resubscription and FlexFEC replay") {
                guard let track = remote.track as? RemoteVideoTrack, track !== received else { return false }
                return track.statistics?.inboundRtpStream.contains { ($0.fecPacketsReceived ?? 0) > 0 } == true
            }
        } catch {
            await viewer.disconnect()
            await publisher.disconnect()
            throw error
        }
        await viewer.disconnect()
        await publisher.disconnect()
    }

    private func expectEncoding(_ sender: RTCSender, active: Bool, _ context: String) async throws {
        for _ in 0..<100 {
            if await RTC.run({ sender.raw.parameters.encodings.first?.isActive == active }) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try #require(await RTC.run { sender.raw.parameters.encodings.first?.isActive == active }, "Expected encoding active=\(active) \(context)")
    }
}
