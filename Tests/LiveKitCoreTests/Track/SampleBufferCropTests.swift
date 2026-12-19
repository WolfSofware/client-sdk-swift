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

#if os(macOS) || os(iOS) || os(tvOS) || os(visionOS)
import CoreGraphics
import CoreVideo
@testable import LiveKit
import LiveKitWebRTC
import Testing

@Suite struct SampleBufferCropTests {
    private static let crop = CGRect(x: 16, y: 8, width: 64, height: 48)
    private static let luma: [UInt8] = [62, 107, 151, 196]
    private static let cb: [UInt8] = [95, 119, 145, 164]
    private static let cr: [UInt8] = [78, 102, 136, 176]

    @Test
    func preservesLumaAndChromaWhenSwitchingBetweenCropAndScale() throws {
        let provider = SampleBufferDisplayPixelBufferProvider()
        let source = try Self.makePattern()

        for (width, height) in [(64, 48), (32, 24), (48, 36), (64, 48)] as [(Int32, Int32)] {
            let rtc: LKRTCVideoFrameBuffer = LKRTCCVPixelBuffer(pixelBuffer: source,
                                                               adaptedWidth: width, adaptedHeight: height,
                                                               cropWidth: Int32(Self.crop.width), cropHeight: Int32(Self.crop.height),
                                                               cropX: Int32(Self.crop.minX), cropY: Int32(Self.crop.minY))
            let output = try #require(provider.makePixelBuffer(from: rtc))
            #expect(CVPixelBufferGetWidth(output) == Int(width))
            #expect(CVPixelBufferGetHeight(output) == Int(height))
            try Self.withPlanes(output, .readOnly) { luma, lumaStride, chroma, chromaStride in
                for i in 0 ..< 4 {
                    let x = i.isMultiple(of: 2) ? 2 : Int(width) - 4
                    let y = i < 2 ? 2 : Int(height) - 4
                    let uv = y / 2 * chromaStride + x
                    #expect(luma[y * lumaStride + x] == Self.luma[i])
                    #expect(chroma[uv] == Self.cb[i])
                    #expect(chroma[uv + 1] == Self.cr[i])
                }
            }
        }
    }

    private static func makePattern() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        let source = try #require(buffer)
        try withPlanes(source, []) { luma, lumaStride, chroma, chromaStride in
            for y in stride(from: 0, to: 64, by: 2) {
                for x in stride(from: 0, to: 96, by: 2) {
                    let point = CGPoint(x: x, y: y)
                    let value = (point.y < crop.midY ? 0 : 2) + (point.x < crop.midX ? 0 : 1)
                    let inside = crop.contains(point)
                    let uv = y / 2 * chromaStride + x
                    chroma[uv] = inside ? cb[value] : 128
                    chroma[uv + 1] = inside ? cr[value] : 128
                    for dy in 0 ... 1 {
                        for dx in 0 ... 1 {
                            luma[(y + dy) * lumaStride + x + dx] = inside ? Self.luma[value] : 16
                        }
                    }
                }
            }
        }
        return source
    }

    private static func withPlanes(_ buffer: CVPixelBuffer, _ flags: CVPixelBufferLockFlags,
                                   _ use: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>, Int) -> Void) throws
    {
        try #require(CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let uv = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        use(y, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uv, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
    }
}
#endif
