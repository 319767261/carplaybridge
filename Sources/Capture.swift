import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import ReplayKit

/// H.264 Annex-B 编码器（VideoToolbox 硬编，低延迟）。
/// 输出：Annex-B 码流 + 关键帧标志，直接喂给 WebCodecs 的 avc.format = 'annexb'。
final class H264Encoder {

    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32
    private let fps: Int32
    private let bitrate: Int

    var onNal: ((Data, Int64, Bool) -> Void)?
    var onLog: ((String) -> Void)?

    private var cachedSPS: Data?
    private var cachedPPS: Data?

    init(width: Int32, height: Int32, fps: Int32 = 30, bitrate: Int = 6_000_000) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
    }

    deinit { teardown() }

    func setup() -> Bool {
        teardown()
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey: Int(width),
            kCVPixelBufferHeightKey: Int(height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var s: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, _, sampleBuffer in
                guard let refcon, status == noErr, let sb = sampleBuffer else { return }
                let encoder = Unmanaged<H264Encoder>.fromOpaque(refcon).takeUnretainedValue()
                encoder.handle(sampleBuffer: sb)
            },
            refcon: refcon,
            compressionSessionOut: &s
        )
        guard status == noErr, let session = s else {
            onLog?("VTCompressionSessionCreate 失败: \(status)")
            return false
        }

        set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        set(session, kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 2))
        set(session, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
        onLog?("编码器就绪 \(width)x\(height)@\(fps) \(bitrate / 1000)kbps")
        return true
    }

    private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef?) {
        guard let value else { return }
        let st = VTSessionSetProperty(session, key: key, value: value)
        if st != noErr { onLog?("设置 \(key) 失败: \(st)") }
    }

    func encode(pixelBuffer: CVPixelBuffer, ptsUs: Int64) {
        guard let session else { return }
        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let duration = CMTime(value: 1, timescale: fps)
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: nil,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        if status != noErr { onLog?("EncodeFrame 失败: \(status)") }
    }

    private func handle(sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let isKey = !Self.isNotSync(sampleBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs = Int64(CMTimeGetSeconds(pts) * 1_000_000)

        if isKey, let (sps, pps) = Self.parameterSets(from: format) {
            cachedSPS = sps
            cachedPPS = pps
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(dataBuffer)
        var bytes = [UInt8](repeating: 0, count: length)
        let copyStatus = CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: &bytes)
        guard copyStatus == noErr else { return }

        var annexB = Data()
        if isKey {
            if let sps = cachedSPS { annexB.append(Self.startCode); annexB.append(sps) }
            if let pps = cachedPPS { annexB.append(Self.startCode); annexB.append(pps) }
        }
        // AVCC（4 字节长度前缀）→ Annex-B
        var offset = 0
        while offset + 4 <= bytes.count {
            let n = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard n > 0, offset + n <= bytes.count else { break }
            annexB.append(Self.startCode)
            annexB.append(contentsOf: bytes[offset..<(offset + n)])
            offset += n
        }
        guard !annexB.isEmpty else { return }
        onNal?(annexB, ptsUs, isKey)
    }

    private static let startCode = Data([0x00, 0x00, 0x00, 0x01])

    private static func isNotSync(_ sb: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[String: Any]],
              let first = arr.first else { return false }
        let key = kCMSampleAttachmentKey_NotSync as String
        if let b = first[key] as? Bool { return b }
        if let n = first[key] as? NSNumber { return n.boolValue }
        return false
    }

    private static func parameterSets(from format: CMFormatDescription) -> (Data, Data)? {
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        guard count >= 2 else { return nil }
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
            parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
            parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard let spsPtr, let ppsPtr, spsSize > 0, ppsSize > 0 else { return nil }
        return (Data(bytes: spsPtr, count: spsSize), Data(bytes: ppsPtr, count: ppsSize))
    }

    func teardown() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }
}

/// ReplayKit 屏幕采集（前台模式：App 在前台时持续采集；退后台会停，需真机验证）
final class ScreenCapture {

    var onPixelBuffer: ((CVPixelBuffer, Int64) -> Void)?
    var onLog: ((String) -> Void)?

    private let recorder = RPScreenRecorder.shared()
    private(set) var isRunning = false

    func start() {
        guard recorder.isAvailable else {
            onLog?("ReplayKit 不可用（模拟器或系统限制）")
            return
        }
        guard !isRunning else { return }
        recorder.isMicrophoneEnabled = false
        recorder.startCapture { [weak self] sampleBuffer, type, error in
            guard let self else { return }
            if let error {
                self.onLog?("采集错误: \(error.localizedDescription)")
                return
            }
            guard type == .video,
                  let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let us = CMTimeGetSeconds(pts)
            let ptsUs = Int64(us * 1_000_000)
            self.onPixelBuffer?(pb, ptsUs)
        } completionHandler: { [weak self] error in
            guard let self else { return }
            if let error {
                self.onLog?("启动采集失败: \(error.localizedDescription)")
                return
            }
            self.isRunning = true
            self.onLog?("屏幕采集已启动")
        }
    }

    func stop() {
        guard isRunning else { return }
        recorder.stopCapture { [weak self] error in
            guard let self else { return }
            self.isRunning = false
            if let error { self.onLog?("停止采集出错: \(error.localizedDescription)") }
            else { self.onLog?("屏幕采集已停止") }
        }
    }
}
