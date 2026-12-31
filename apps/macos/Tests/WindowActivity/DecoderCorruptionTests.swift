import AppKit
@preconcurrency import AVFoundation
import VideoToolbox
import XCTest
@testable import OpenUUApp

final class DecoderCorruptionTests: XCTestCase {
    func testMonitorIgnoresHealthyAndWaitingStreams() {
        var monitor = CorruptFrameMonitor()
        XCTAssertFalse(monitor.shouldRecover(corrupted: 0, awaitingKeyframe: false, now: 100))
        XCTAssertTrue(monitor.shouldRecover(corrupted: 3, awaitingKeyframe: false, now: 101))
        // 等关键帧期间迟到的坏帧不算新的故障
        XCTAssertFalse(monitor.shouldRecover(corrupted: 5, awaitingKeyframe: true, now: 101.3))
        // 恢复后第一次读数可能还含着清空前的坏帧
        XCTAssertFalse(monitor.shouldRecover(corrupted: 6, awaitingKeyframe: false, now: 103))
        XCTAssertTrue(monitor.shouldRecover(corrupted: 7, awaitingKeyframe: false, now: 104))
        XCTAssertFalse(monitor.shouldRecover(corrupted: 7, awaitingKeyframe: false, now: 104.3))
        // 一秒内不重复恢复，但坏帧还在涨就不能漏掉
        XCTAssertFalse(monitor.shouldRecover(corrupted: 8, awaitingKeyframe: false, now: 104.6))
        XCTAssertTrue(monitor.shouldRecover(corrupted: 8, awaitingKeyframe: false, now: 105.1))
        // 计数器清零后重新开始数
        XCTAssertFalse(monitor.shouldRecover(corrupted: 0, awaitingKeyframe: false, now: 107))
        XCTAssertTrue(monitor.shouldRecover(corrupted: 1, awaitingKeyframe: false, now: 108))
    }

    /// 正常的流不该请求关键帧；丢一帧后必须请求，收到关键帧后恢复安静。
    @MainActor
    func testLostReferenceFrameRequestsKeyframe() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("需要 macOS 14.4") }
        let encoder = try TestEncoder()
        let renderer = VideoDisplayRenderer()
        let requests = Counter()
        renderer.onRequestKeyframe = { requests.add() }
        renderer.configureOnMainActor()

        var frame = 0
        func play(_ count: Int, dropFirst: Bool = false, keyframe: Bool = false) async throws {
            for i in 0..<count {
                let packet = try encoder.encode(frame, keyframe: frame == 0 || (keyframe && i == 0))
                frame += 1
                if !(dropFirst && i == 0) { renderer.enqueue(packet: packet) }
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: .milliseconds(500))
        }

        try await play(60)
        XCTAssertEqual(requests.value, 0)
        try await play(20, dropFirst: true)
        XCTAssertGreaterThan(requests.value, 0)
        try await play(20, keyframe: true)
        let recovered = requests.value
        try await play(60)
        XCTAssertEqual(requests.value, recovered)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

private final class TestEncoder {
    private let session: VTCompressionSession
    private let width = 640, height = 400

    init() throws {
        var created: VTCompressionSession?
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created
        )
        session = try XCTUnwrap(created)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 100_000 as CFNumber)
    }

    func encode(_ index: Int, keyframe: Bool) throws -> EncodedVideoPacket {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let pixels = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels)!, Int32(index * 7 % 255), CVPixelBufferGetBytesPerRow(pixels) * height)
        CVPixelBufferUnlockBaseAddress(pixels, [])

        nonisolated(unsafe) var output: CMSampleBuffer?
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60),
            duration: .invalid,
            frameProperties: keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { _, _, sample in output = sample }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let sample = try XCTUnwrap(output)

        let startCode = Data([0, 0, 0, 1])
        var annexB = Data()
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            for i in 0..<3 {
                var bytes: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                annexB += startCode + Data(bytes: try XCTUnwrap(bytes), count: size)
            }
        }
        let avcc = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample)).dataBytes()
        var offset = 0
        while offset + 4 <= avcc.count {
            let size = avcc[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            annexB += startCode + avcc[offset + 4..<offset + 4 + size]
            offset += 4 + size
        }
        return EncodedVideoPacket(
            codec: 2, flags: keyframe ? 1 : 0, windowID: 1, timestampUS: UInt64(1_000_000 + index * 16_667),
            width: UInt16(width), height: UInt16(height), data: annexB
        )
    }
}
