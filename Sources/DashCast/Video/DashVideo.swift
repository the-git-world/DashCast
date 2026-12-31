// DashCast — the picture for the dash: H.264 Baseline 528x304 sent as RTP to 192.168.1.1:5000.
// The dash's rules (from REau's NalProcessor.kt and RtpPacketizer.kt, AGPL-3.0, after better-dash, Apache-2.0):
//  - Baseline profile, level 4.1 at most, 528x304 (the dash's 526x300 rounded up to 16), a few frames a second, ~400 kbps.
//  - SPS and PPS are never sent alone: each IDR goes as ONE unit, SPS + 00000001 + PPS + 00000001 + IDR.
//  - SEI and AUD are dropped. No STAP-A; FU-A above 1380 bytes; marker bit on the last packet of a frame; 90 kHz clock.
// AGPL-3.0: see NOTICE.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum DashVideo {
    static let width = 528
    static let height = 304
    static let fps = 6
    static let bitrate = 400_000
}

// MARK: - Encoder

/// H.264 encoder that hands out units ready for the dash: (bytes, isKeyframe).
final class DashEncoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let onUnit: ([UInt8], Bool) -> Void
    private let log: (String) -> Void
    /// iOS can end the encoder when the app goes to the background; the session then makes a new one.
    private let onBroken: () -> Void
    private var loggedParams = false
    private var warnedSlices = false

    init(onUnit: @escaping ([UInt8], Bool) -> Void, log: @escaping (String) -> Void, onBroken: @escaping () -> Void) throws {
        self.onUnit = onUnit
        self.onBroken = onBroken
        self.log = log
        // The hardware encoder makes one slice per frame, which is what the dash is known to take; the software one
        // (all the Simulator has) makes several. Ask for hardware, and fall back only so the Simulator still runs.
        func create(_ spec: CFDictionary?) -> (OSStatus, VTCompressionSession?) {
            var s: VTCompressionSession?
            let rc = VTCompressionSessionCreate(
                allocator: nil, width: Int32(DashVideo.width), height: Int32(DashVideo.height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            return (rc, s)
        }
        var (rc, made): (OSStatus, VTCompressionSession?) = (-1, nil)
        if #available(iOS 17.4, macOS 10.9, *) {
            (rc, made) = create([kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary)
        }
        if rc != noErr || made == nil {
            log("No hardware video encoder (normal in the Simulator): using software, several slices per frame")
            (rc, made) = create(nil)
        }
        guard rc == noErr, let s = made else { throw UDPError.system("VTCompressionSessionCreate", rc) }
        let set: (CFString, CFTypeRef) -> Void = { VTSessionSetProperty(s, key: $0, value: $1) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_4_1)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AverageBitRate, DashVideo.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, DashVideo.fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, DashVideo.fps as CFNumber) // one keyframe a second
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    func encode(_ pixels: CVPixelBuffer, frame: Int, forceKeyframe: Bool) {
        guard let session else { return }
        let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(DashVideo.fps))
        let props = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts, duration: .invalid,
                                                     frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            guard status == noErr, let sample else {
                if status != noErr { self.log("encoder error \(status)"); self.onBroken() }
                return
            }
            self.handle(sample)
        }
        if status != noErr { log("encoder error \(status)"); onBroken() }
    }

    private func handle(_ sample: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var sps: [UInt8]?, pps: [UInt8]?
        if keyframe, let fmt = CMSampleBufferGetFormatDescription(sample) {
            sps = Self.parameterSet(fmt, 0).map(Self.spsForDash)
            pps = Self.parameterSet(fmt, 1)
            if !loggedParams, let sps, let pps {
                loggedParams = true
                log("SPS \(sps.hex)  PPS \(pps.hex)")
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var total = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == noErr,
              let ptr else { return }
        let bytes = [UInt8](UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: total))

        // AVCC: each NAL unit has a 4-byte big-endian length in front.
        var units: [[UInt8]] = []
        var bundled = false
        var i = 0
        while i + 4 <= bytes.count {
            let len = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard len > 0, i + len <= bytes.count else { break }
            let nal = Array(bytes[i..<(i + len)])
            i += len
            switch nal[0] & 0x1F {
            case 5:
                if bundled { units.append(nal); continue } // a later slice of the same keyframe
                guard let sps, let pps else { log("IDR without SPS/PPS, held back"); return }
                units.append(sps + [0, 0, 0, 1] + pps + [0, 0, 0, 1] + nal)
                bundled = true
            case 6, 7, 8, 9:
                continue // SEI, SPS, PPS, AUD: never alone
            default:
                units.append(nal)
            }
        }
        if units.count > 1 && !warnedSlices {
            warnedSlices = true
            log("⚠︎ \(units.count) slices per frame; the dash may only take 1")
        }
        for (n, unit) in units.enumerated() { onUnit(unit, n == units.count - 1) }
    }

    private static func parameterSet(_ fmt: CMFormatDescription, _ index: Int) -> [UInt8]? {
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: index, parameterSetPointerOut: &ptr,
                                                                 parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                 nalUnitHeaderLengthOut: nil) == noErr, let ptr else { return nil }
        return [UInt8](UnsafeBufferPointer(start: ptr, count: size))
    }

    /// A Baseline SPS at level 4.1 or lower, its constraint flags cleared and its level set to 4.1, as REau sends it.
    static func spsForDash(_ sps: [UInt8]) -> [UInt8] {
        guard sps.count >= 4, sps[0] & 0x1F == 7, sps[1] == 66, sps[3] <= 41 else { return sps }
        var out = sps
        out[2] = 0x00
        out[3] = 41
        return out
    }
}

// MARK: - RTP

/// RFC 6184 packetizer with the dash's rules (no STAP-A, FU-A above 1380 bytes, payload type 96).
final class RtpPacketizer {
    private static let maxPayload = 1380
    private var seq = UInt16.random(in: 0...UInt16.max)
    private let ssrc = UInt32.random(in: 0...UInt32.max)
    private let tsBase = UInt32.random(in: 0...UInt32.max)
    private let start = DispatchTime.now().uptimeNanoseconds

    private var frameTs: UInt32?

    /// The RTP packets of one unit; the marker bit goes on the last packet of the frame's last unit.
    func packets(for nal: [UInt8], endOfFrame: Bool = true) -> [[UInt8]] {
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let ts = frameTs ?? (tsBase &+ UInt32(truncatingIfNeeded: elapsedMs &* 90)) // one timestamp for all units of a frame
        frameTs = endOfFrame ? nil : ts
        if nal.count <= Self.maxPayload { return [packet(nal, marker: endOfFrame, ts: ts)] }

        var out: [[UInt8]] = []
        let nalType = nal[0] & 0x1F
        let fuIndicator = (nal[0] & 0xE0) | 28
        var offset = 1
        var first = true
        while offset < nal.count {
            let chunk = min(Self.maxPayload - 2, nal.count - offset)
            let last = offset + chunk >= nal.count
            let fuHeader = (first ? 0x80 : 0) | (last ? 0x40 : 0) | nalType
            out.append(packet([fuIndicator, fuHeader] + nal[offset..<(offset + chunk)], marker: last && endOfFrame, ts: ts))
            offset += chunk
            first = false
        }
        return out
    }

    private func packet(_ payload: [UInt8], marker: Bool, ts: UInt32) -> [UInt8] {
        var p: [UInt8] = [0x80, (marker ? 0x80 : 0) | 96, UInt8(seq >> 8), UInt8(seq & 0xFF)]
        p += [UInt8(ts >> 24), UInt8((ts >> 16) & 0xFF), UInt8((ts >> 8) & 0xFF), UInt8(ts & 0xFF)]
        p += [UInt8(ssrc >> 24), UInt8((ssrc >> 16) & 0xFF), UInt8((ssrc >> 8) & 0xFF), UInt8(ssrc & 0xFF)]
        seq &+= 1
        return p + payload
    }
}
