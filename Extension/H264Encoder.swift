import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class H264Encoder {
    struct Settings {
        let fps: Int
        let bitrateMbps: Double
    }

    private let settings: Settings
    private let onPacket: (Data) -> Void
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var forceKeyframe = false

    init(settings: Settings, onPacket: @escaping (Data) -> Void) {
        self.settings = settings
        self.onPacket = onPacket
    }

    deinit {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    func encode(_ sampleBuffer: CMSampleBuffer) throws {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if session == nil {
            try createSession(width: CVPixelBufferGetWidth(imageBuffer),
                              height: CVPixelBufferGetHeight(imageBuffer))
        }
        guard let session else { return }

        lock.lock()
        let force = forceKeyframe
        forceKeyframe = false
        lock.unlock()

        let frameProperties: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMSampleBufferGetDuration(sampleBuffer),
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func createSession(width: Int, height: Int) throws {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.outputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }

        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: settings.fps))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: settings.fps))
        let bitrate = Int(settings.bitrateMbps * 1_000_000)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrate))
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(created)
        guard prepareStatus == noErr else {
            VTCompressionSessionInvalidate(created)
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(prepareStatus))
        }
        session = created
    }

    private static let outputCallback: VTCompressionOutputCallback = {
        outputRefCon, _, status, _, sampleBuffer in
        guard status == noErr,
              let outputRefCon,
              let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let encoder = Unmanaged<H264Encoder>.fromOpaque(outputRefCon).takeUnretainedValue()
        encoder.handle(sampleBuffer)
    }

    private func handle(_ sampleBuffer: CMSampleBuffer) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        var avcc = [UInt8](repeating: 0, count: totalLength)
        let copyStatus = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength,
                                       destination: bytes.baseAddress!)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]]
        let isKeyframe = attachments?.first?[kCMSampleAttachmentKey_NotSync] == nil
        var payload = Data()

        if isKeyframe, let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            var nalLength = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalLength
            )
            if status == noErr {
                for index in 0..<count {
                    var parameterSet: UnsafePointer<UInt8>?
                    var size = 0
                    let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        description,
                        parameterSetIndex: index,
                        parameterSetPointerOut: &parameterSet,
                        parameterSetSizeOut: &size,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    )
                    guard result == noErr, let parameterSet else { continue }
                    payload.append(contentsOf: [0, 0, 0, 1])
                    payload.append(parameterSet, count: size)
                }
            }
        }

        var offset = 0
        while offset + 4 <= avcc.count {
            let nalSize = (Int(avcc[offset]) << 24) | (Int(avcc[offset + 1]) << 16)
                | (Int(avcc[offset + 2]) << 8) | Int(avcc[offset + 3])
            offset += 4
            guard nalSize > 0, offset + nalSize <= avcc.count else { return }
            payload.append(contentsOf: [0, 0, 0, 1])
            payload.append(contentsOf: avcc[offset..<offset + nalSize])
            offset += nalSize
        }
        guard !payload.isEmpty else { return }

        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let timestamp = UInt64(max(0, seconds.isFinite ? seconds * 1_000_000 : 0))
        var packet = Data()
        packet.appendBigEndian(UInt32(payload.count))
        packet.append(1)
        packet.append(isKeyframe ? 1 : 0)
        packet.append(1)
        packet.append(0)
        packet.appendBigEndian(timestamp)
        packet.append(payload)
        onPacket(packet)
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}
