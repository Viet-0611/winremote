import Foundation
import CoreMedia
import CoreVideo
import UIKit
import VideoToolbox

/// Hardware-accelerated H.264 Annex-B decoder powered by Apple VideoToolbox.
/// Parses raw Annex-B NAL units (SPS/PPS/IDR/Slice) from WebSocket chunks and outputs CGImage frames.
final class H264Decoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "winremote.h264.decoder", qos: .userInteractive)
    private let onFrame: @Sendable (UIImage) -> Void

    private var buffer = Data()
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(onFrame: @escaping @Sendable (UIImage) -> Void) {
        self.onFrame = onFrame
    }

    func reset() {
        queue.async { [weak self] in
            self?.resetInternal()
        }
    }

    private func resetInternal() {
        buffer.removeAll(keepingCapacity: true)
        sps = nil
        pps = nil
        destroySession()
    }

    private func destroySession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        formatDescription = nil
    }

    func feed(_ annexBChunk: Data) {
        queue.async { [weak self] in
            self?.processChunk(annexBChunk)
        }
    }

    private func processChunk(_ chunk: Data) {
        buffer.append(chunk)

        // Extract complete Annex-B NAL units (keep the trailing incomplete unit in buffer)
        while let nal = extractNextNAL() {
            handleNAL(nal)
        }
    }

    private func findStartCode(in data: Data, from start: Int) -> (offset: Int, length: Int)? {
        let count = data.count
        guard count - start >= 3 else { return nil }
        let bytes = [UInt8](data)
        var i = start
        while i + 3 <= count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    return (i, 3)
                }
                if i + 4 <= count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    return (i, 4)
                }
            }
            i += 1
        }
        return nil
    }

    private func extractNextNAL() -> Data? {
        guard let first = findStartCode(in: buffer, from: 0) else {
            if buffer.count > 2_000_000 {
                buffer.removeAll(keepingCapacity: true)
            }
            return nil
        }
        if first.offset > 0 {
            buffer.removeSubrange(0..<first.offset)
        }
        guard let start = findStartCode(in: buffer, from: 0) else { return nil }
        let payloadStart = start.offset + start.length
        guard let next = findStartCode(in: buffer, from: payloadStart) else {
            return nil
        }
        let nal = buffer.subdata(in: payloadStart..<next.offset)
        buffer.removeSubrange(0..<next.offset)
        return nal.isEmpty ? nil : nal
    }

    private func handleNAL(_ nal: Data) {
        guard let firstByte = nal.first else { return }
        let nalType = firstByte & 0x1F

        switch nalType {
        case 7: // SPS
            if sps != nal {
                sps = nal
                recreateSessionIfReady()
            }
        case 8: // PPS
            if pps != nal {
                pps = nal
                recreateSessionIfReady()
            }
        case 5, 1: // IDR or non-IDR slice
            if session == nil {
                recreateSessionIfReady()
            }
            decodeSliceNAL(nal)
        default:
            break
        }
    }

    private func recreateSessionIfReady() {
        guard let sps, let pps else { return }
        destroySession()

        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let parameterSetPointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let parameterSetSizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: parameterSetPointers,
                    parameterSetSizes: parameterSetSizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDescription
                )
            }
        }

        guard status == noErr, let formatDescription else { return }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]

        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let imageBuffer, let refCon else { return }
                let decoder = Unmanaged<H264Decoder>.fromOpaque(refCon).takeUnretainedValue()
                let ciImage = CIImage(cvPixelBuffer: imageBuffer)
                if let cgImage = decoder.ciContext.createCGImage(ciImage, from: ciImage.extent) {
                    let uiImage = UIImage(cgImage: cgImage)
                    decoder.onFrame(uiImage)
                }
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callback,
            decompressionSessionOut: &newSession
        )
        if createStatus == noErr {
            session = newSession
        }
    }

    private func decodeSliceNAL(_ nal: Data) {
        guard let session, let formatDescription else { return }

        // Convert Annex-B NAL into AVCC (4-byte big-endian length prefix)
        var lengthBE = UInt32(nal.count).bigEndian
        var avccData = Data(capacity: 4 + nal.count)
        withUnsafeBytes(of: &lengthBE) { avccData.append(contentsOf: $0) }
        avccData.append(nal)

        var blockBuffer: CMBlockBuffer?
        let createBlockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createBlockStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = avccData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: ptr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        let sampleSizes = [avccData.count]
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: sampleSizes,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &flagsOut
        )
    }

    deinit {
        destroySession()
    }
}
