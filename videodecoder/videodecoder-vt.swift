//
//  videodecoder-vt.swift
//  QLVideo
//

import CoreVideo
import MediaExtension
import VideoToolbox

// Return the CVPixelBuffer allocated by VT directly, rather than by copying into a CVPixelBuffer obtained from
// MEVideoDecoderPixelBufferManager's pool
let BYPASS_MEVideoDecoderPixelBufferManager = false

extension VideoDecoder {

    // Create a VideoToolbox VTDecompressionSession from the input CMVideoFormatDescription, rewriting
    // it to include a codec that VideoToolbox supports and storing that in vtCompatibleFormatDescription,
    // since we wouldn't be here if VideoToolbox supported the current reported codec.
    func createVtSession(formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        guard let vtCompatibleCodecType = VideoDecoder.vtSupported[codecType],
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: vtCompatibleCodecType,
                width: formatDescription.dimensions.width,
                height: formatDescription.dimensions.height,
                extensions: CMFormatDescriptionGetExtensions(formatDescription),
                formatDescriptionOut: &vtCompatibleFormatDescription
            ) == noErr
        else { return nil }
        return createCompatibleVtSession()
    }

    // Create a VideoToolbox VTDecompressionSession from the input CMSampleBuffer, creating a new
    // CMVideoFormatDescription from extracted VPS/SPS/PPS and storing that in vtCompatibleFormatDescription,
    // since we wouldn't be here if VideoToolbox supported the current formatDescription.
    func createVtSession(sampleBuffer: CMSampleBuffer) -> VTDecompressionSession? {
        if let formatDescription = createVtCompatibleFormatDescription(sampleBuffer: sampleBuffer) {
            vtCompatibleFormatDescription = formatDescription
            return createCompatibleVtSession()
        }
        return nil
    }

    // Create a VideoToolbox VTDecompressionSession from vtCompatibleFormatDescription
    func createCompatibleVtSession() -> VTDecompressionSession? {
        guard let vtCompatibleFormatDescription else { return nil }
        VTRegisterSupplementalVideoDecoderIfAvailable(vtCompatibleFormatDescription.mediaSubType.rawValue)  // for VP9
        var session: VTDecompressionSession? = nil
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: vtCompatibleFormatDescription,
            decoderSpecification: [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: kCFBooleanTrue]
                as CFDictionary,
            imageBufferAttributes: [
                // Prevent compressed formats which we can't copy by specifying acceptable biplanar formats.
                kCVPixelBufferPixelFormatTypeKey: [
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,  // 420v
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,  // 420f
                    kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,  // 422v
                    kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,  // 422f
                    kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,  // 444v
                    kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,  // 444f
                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,  // x420
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,  // xf20
                    kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,  // x422
                    kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,  // xf22
                    kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,  // x444
                    kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,  // xf44
                ] as CFArray,
                kCVPixelBufferBytesPerRowAlignmentKey: 32 as CFNumber,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as CFBoolean,
            ] as CFDictionary,
            decompressionSessionOut: &session
        )
        guard status == noErr, session != nil else {
            // Typically -12906:kVTCouldNotFindVideoDecoderErr, or -12907:kVTCouldNotCreateInstanceErr,
            // or -12911:kVTVideoDecoderMalfunctionErr for e.g. 12 or 16 bit HEVC,
            // or -12913:kVTVideoDecoderNotAvailableNowErr for e.g. 10bit H264 on Intel
            if TRACE_VIDEODECODER { logger.debug("VideoDecoder failed to create VideoToolbox session: \(status)") }
            return nil
        }
        VTSessionSetProperty(
            session!,
            key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
            value: kCFBooleanTrue
        )
        VTSessionSetProperty(
            session!,
            key: kVTDecompressionPropertyKey_GeneratePerFrameHDRDisplayMetadata,
            value: kCFBooleanTrue
        )
        return session
    }

    func decodeVt(sampleBuffer: CMSampleBuffer, options: MEDecodeFrameOptions) {
        #if DEBUG
            withStateLock { assert(inFlight[sampleBuffer.presentationTimeStamp.value] != nil, "VideoDecoder decodeFrame: Overrun") }
        #endif
        // We have to change the formatDescription on the sampleBuffer to vtCompatibleFormatDescription
        // otherwise we get error -12916 kVTFormatDescriptionChangeNotSupportedErr
        var vtCompatibleSampleBuffer: CMSampleBuffer?
        var timingCount: CMItemCount = 0
        var timingArray = CMSampleTimingInfo()
        CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 1,
            arrayToFill: &timingArray,
            entriesNeededOut: &timingCount
        )
        var sizeCount: CMItemCount = 0
        var sizeArray: Int = 0
        CMSampleBufferGetSampleSizeArray(sampleBuffer, entryCount: 1, arrayToFill: &sizeArray, entriesNeededOut: &sizeCount)
        guard timingCount == 1, sizeCount == 1,
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: sampleBuffer.dataBuffer,
                formatDescription: vtCompatibleFormatDescription,
                sampleCount: sampleBuffer.numSamples,
                sampleTimingEntryCount: timingCount,
                sampleTimingArray: &timingArray,
                sampleSizeEntryCount: sizeCount,
                sampleSizeArray: &sizeArray,
                sampleBufferOut: &vtCompatibleSampleBuffer
            ) == noErr
        else {
            let completionHandler = inFlightRemove(sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, MEError(.invalidParameter))
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
            let attachment = (attachments as NSArray).firstObject as? NSDictionary,
            attachment.count > 0,
            let dstAttachments = CMSampleBufferGetSampleAttachmentsArray(vtCompatibleSampleBuffer!, createIfNecessary: true)
                as NSArray?,
            let dstAttachment = dstAttachments.firstObject as? NSMutableDictionary
        {
            dstAttachment.setDictionary(attachment as! [AnyHashable: Any])
        }

        let status = VTDecompressionSessionDecodeFrame(
            vtDecompressionSession!,
            sampleBuffer: vtCompatibleSampleBuffer!,
            flags: options.doNotOutputFrame
                ? [._DoNotOutputFrame, ._EnableAsynchronousDecompression] : [._EnableAsynchronousDecompression],
            frameOptions: [:] as CFDictionary,
            infoFlagsOut: nil
        ) {
            [weak self] status, infoFlags, imageBuffer, presentationTimeStamp, presentationDuration in
            // This runs on an arbitrary shared queue
            guard let self else { return }
            guard presentationTimeStamp.isValid else {
                logger.warning("VideoDecoder decodeFrame -> ??? Error \(status)")
                return
            }
            guard let completionHandler = inFlightRemove(presentationTimeStamp.value) else {
                // We don't expect to receive a frame for which we haven't previously seen exactly one packet with matching PTS
                logger.warning("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public) dropped")
                return
            }
            guard status == noErr else {
                if TRACE_VIDEODECODER {
                    logger.debug("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public) Error \(status)")
                }
                return completionHandler(nil, .frameDropped, MEError(.parsingFailure))
            }
            guard (infoFlags.rawValue & VTDecodeInfoFlags.frameDropped.rawValue) == 0 else {
                // Unsure about under what conditions this happens
                if TRACE_VIDEODECODER {
                    logger.debug("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public) discarded/dropped")
                }
                return completionHandler(nil, .frameDropped, nil)
            }
            guard imageBuffer != nil else {
                // _DoNotOutputFrame causes status==0 but no frame
                if TRACE_VIDEODECODER {
                    logger.debug("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public) discarded")
                }
                return completionHandler(nil, .frameDropped, nil)
            }

            if BYPASS_MEVideoDecoderPixelBufferManager {
                if TRACE_VIDEODECODER {
                    logger.debug("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public)")
                }
                // yay!
                completionHandler(imageBuffer, [], nil)
            } else {
                let attributes =
                    [
                        kCVPixelBufferWidthKey as String: CVPixelBufferGetWidth(imageBuffer!) as CFNumber,
                        kCVPixelBufferHeightKey as String: CVPixelBufferGetHeight(imageBuffer!) as CFNumber,
                        kCVPixelBufferBytesPerRowAlignmentKey: 32 as CFNumber,
                        kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(imageBuffer!),
                        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                        kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as CFBoolean,
                        kCVBufferPropagatedAttachmentsKey as String: CVBufferCopyAttachments(imageBuffer!, .shouldPropagate)
                            as Any,
                    ] as CFDictionary
                withStateLock {
                    if self.vtPixelBufferAttributes == nil || attributes != self.vtPixelBufferAttributes {
                        // Note may change on every frame with dynamic HDR data e.g. DolbyVisionRPUData attachment
                        self.vtPixelBufferAttributes = attributes
                        if TRACE_VIDEODECODER {
                            logger.debug(
                                "VideoDecoder VideoToolbox pixelFormat '\(self.fourCCString(CVPixelBufferGetPixelFormatType(imageBuffer!)), privacy: .public)'\n\(String(describing: attributes), privacy: .public)"
                            )
                        }
                        self.manager.pixelBufferAttributes = self.vtPixelBufferAttributes as! [String: Any]
                    }
                }
                do {
                    let pixelBuffer = try self.manager.makePixelBuffer()
                    if let error = vtCopyPlanes(src: imageBuffer!, dst: pixelBuffer) {
                        if TRACE_VIDEODECODER {
                            logger.debug(
                                "VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public) \(error.localizedDescription, privacy: .public)"
                            )
                        }
                        return completionHandler(nil, .frameDropped, error)
                    }
                    if TRACE_VIDEODECODER {
                        logger.debug("VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public)")
                    }
                    // yay!
                    completionHandler(pixelBuffer, [], nil)
                } catch {
                    logger.error(
                        "VideoDecoder decodeFrame -> pts:\(presentationTimeStamp, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                    return completionHandler(nil, .frameDropped, MEError(.internalFailure))
                }
            }
        }

        // "If the VTDecompressionSessionDecodeFrameWithOutputHandler call returns an error, the block will not be called."
        guard status == noErr else {
            logger.error(
                "VideoDecoder decodeFrame at dts:\(sampleBuffer.decodeTimeStamp, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp, privacy: .public): Error \(status)"
            )
            let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, options.doNotOutputFrame ? nil : MEError(.parsingFailure))
        }
    }

    // Copy the (typically biplanar) planes from the CVPixelBuffer output by VideoToolbox to
    // a CVPixelBuffer obtained from MEVideoDecoderPixelBufferManager's pool.
    // Assumes that source and destination CVPixelBuffer have matching format, dimensions, etc.
    private func vtCopyPlanes(src: CVPixelBuffer, dst: CVPixelBuffer) -> Error? {
        assert(
            CVPixelBufferGetWidth(src) == CVPixelBufferGetWidth(dst)
                && CVPixelBufferGetHeight(src) == CVPixelBufferGetHeight(dst)
                && CVPixelBufferGetPixelFormatType(src) == CVPixelBufferGetPixelFormatType(dst)
                && CVPixelBufferGetPlaneCount(src) == CVPixelBufferGetPlaneCount(dst),
            "mismatched CVPixelBuffers"
        )
        var status = CVPixelBufferLockBaseAddress(src, [.readOnly])
        guard status == kCVReturnSuccess else {
            return CVReturnError(errorCode: Int(status), context: "CVPixelBufferLockBaseAddress")
        }
        defer { CVPixelBufferUnlockBaseAddress(src, [.readOnly]) }
        status = CVPixelBufferLockBaseAddress(dst, [])
        guard status == kCVReturnSuccess else {
            return CVReturnError(errorCode: Int(status), context: "CVPixelBufferLockBaseAddress")
        }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        for plane in 0..<CVPixelBufferGetPlaneCount(src) {
            guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                let dstBase = CVPixelBufferGetBaseAddressOfPlane(dst, plane)
            else { return MEError(.internalFailure) }
            let rows = CVPixelBufferGetHeightOfPlane(src, plane)
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            if srcStride == dstStride {
                memcpy(dstBase, srcBase, rows * srcStride)  // common case
            } else {
                for row in 0..<rows {
                    memcpy(
                        dstBase.advanced(by: row * dstStride),
                        srcBase.advanced(by: row * srcStride),
                        Swift.min(srcStride, dstStride)
                    )
                }
            }
        }
        return nil
    }

    // Version of the above that copies from the CVPixelBuffer referenced by an FFmpeg AVFrame
    func vtCopyFrame(frame: UnsafePointer<AVFrame>, pixelBuffer: CVPixelBuffer) -> Error? {
        guard AVPixelFormat(frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX,
            let opaque = frame.pointee.data.3  // FFmpeg returns the CVPixelBufferRef in data[3]
        else { return MEError(.internalFailure) }
        let src = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(opaque)).takeUnretainedValue()
        return vtCopyPlanes(src: src, dst: pixelBuffer)
    }

    // MARK: Extract SPS/PPS/VPS from a sampleBuffer

    // Build a VT-compatible CMVideoFormatDescription from in-band parameter sets found in one compressed sample.
    // Supports media subtypes avc3 (H.264) and hev1 (HEVC), and both Annex-B + length-prefixed layouts.
    func createVtCompatibleFormatDescription(sampleBuffer: CMSampleBuffer) -> CMVideoFormatDescription? {
        var totalLength = 0
        var data: UnsafeMutablePointer<Int8>?
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
            let blockBuffer = sampleBuffer.dataBuffer,
            blockBuffer.isEmpty == false, blockBuffer.isContiguous,
            CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &totalLength,
                dataPointerOut: &data
            ) == kCMBlockBufferNoErr
        else { return nil }
        let sampleData = Data(bytesNoCopy: data!, count: totalLength, deallocator: .none)

        switch formatDescription.mediaSubType.rawValue {
        case 0x6176_6333:  // 'avc3'
            // CMVideoFormatDescriptionGetH264ParameterSetAtIndex requires at least one SPS and one PPS
            let parsed = extractH264ParameterSets(from: sampleData)
            let storage = parsed.ps.map { Array($0) }  // [[UInt8]]
            let psPointers: [UnsafePointer<UInt8>] = storage.map { data in
                data.withUnsafeBytes { $0.bindMemory(to: UInt8.self).baseAddress! }
            }
            let psSizes: [Int] = parsed.ps.map(\.count)

            var newFormatDescription: CMFormatDescription?
            let status = psPointers.withUnsafeBufferPointer { pPtr in
                psSizes.withUnsafeBufferPointer { sPtr in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.ps.count,
                        parameterSetPointers: pPtr.baseAddress!,
                        parameterSetSizes: sPtr.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.nalUnitHeaderLength),
                        formatDescriptionOut: &newFormatDescription
                    )
                }
            }
            guard status == noErr else { return nil }
            if TRACE_VIDEODECODER {
                logger.debug("VideDecoder: new \(String(describing: newFormatDescription!), privacy: .public)")
            }
            return newFormatDescription

        case 0x6865_7631:  // 'hev1'
            // CMVideoFormatDescriptionGetHEVCParameterSetAtIndex requires at least one VPS+SPS+PPS
            let parsed = extractHEVCParameterSets(from: sampleData)
            guard !parsed.ps.isEmpty else { return nil }
            let parameterSetBytes = Data(parsed.ps.joined())
            let psSizes: [Int] = parsed.ps.map(\.count)

            var newFormatDescription: CMFormatDescription?
            let status = parameterSetBytes.withUnsafeBytes { bytes in
                let base = bytes.bindMemory(to: UInt8.self).baseAddress!
                var offset = 0
                let pointers = psSizes.map { size in
                    defer { offset += size }
                    return base.advanced(by: offset)
                }
                return psSizes.withUnsafeBufferPointer { sPtr in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.ps.count,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sPtr.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.nalUnitHeaderLength),
                        extensions: nil,
                        formatDescriptionOut: &newFormatDescription
                    )
                }
            }
            let atomsKey = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
            guard status == noErr, let newFormatDescription,
                let rebuiltAtoms = CMFormatDescriptionGetExtension(newFormatDescription, extensionKey: atomsKey)
                    as? [String: Any],
                let rebuiltConfiguration = rebuiltAtoms["hvcC"] as? Data
            else { return nil }

            // Passing the original atoms to the parameter-set API overrides the generated hvcC.
            // Replace that atom while preserving the other atoms and metadata such as HDR colour information.
            var extensions = CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any] ?? [:]
            var atoms = extensions[atomsKey as String] as? [String: Any] ?? [:]
            atoms["hvcC"] = rebuiltConfiguration
            extensions[atomsKey as String] = atoms
            var mergedFormatDescription: CMFormatDescription?
            guard CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: newFormatDescription.mediaSubType.rawValue,
                width: newFormatDescription.dimensions.width,
                height: newFormatDescription.dimensions.height,
                extensions: extensions as CFDictionary,
                formatDescriptionOut: &mergedFormatDescription
            ) == noErr, let mergedFormatDescription else { return nil }
            if TRACE_VIDEODECODER {
                logger.debug("VideDecoder: new \(String(describing: mergedFormatDescription), privacy: .public)")
            }
            return mergedFormatDescription

        default:
            return nil
        }
    }

    // MARK: - NAL parsing (Annex-B or length-prefixed)

    private struct ParsedNALs {
        var units: [Data] = []
        var ps: [Data] = []  // VPS/SPS/PPS/SPS_EXT
        var nalUnitHeaderLength = 0  // 4 for Annex-B or 4/2/1 for length-prefixed
    }

    private func extractH264ParameterSets(from sampleData: Data) -> ParsedNALs {
        var nals = parseNALUnits(from: sampleData)
        for nal in nals.units {
            guard !nal.isEmpty else { continue }
            let nalType = nal[0] & 0x1F
            if [7, 8, 13].contains(nalType) {  // SPS, PPS, SPS_EXT
                nals.ps.append(nal)
            }
        }
        return nals
    }

    private func extractHEVCParameterSets(from sampleData: Data) -> ParsedNALs {
        var nals = parseNALUnits(from: sampleData)
        for nal in nals.units {
            guard nal.count >= 2 else { continue }
            let nalType = (nal[0] >> 1) & 0x3F
            if [32, 33, 34].contains(nalType) {  // VPS, SPS, PPS
                nals.ps.append(nal)
            }
        }
        return nals
    }

    private func parseNALUnits(from sampleData: Data) -> ParsedNALs {
        let b = [UInt8](sampleData.prefix(4))
        if sampleData.count >= 4,
            (b[0] == 0 && b[1] == 0 && b[2] == 1) || (b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 1)
        {
            // Annex-B
            return ParsedNALs(units: splitAnnexBNALUnits(sampleData), nalUnitHeaderLength: 4)
        }

        // Try common length-prefix sizes. 4 first, then 2, then 1.
        for lenSize in [4, 2, 1] {
            let units = splitLengthPrefixedNALUnits(sampleData, lengthFieldBytes: lenSize)
            if !units.isEmpty {
                return ParsedNALs(units: units, nalUnitHeaderLength: lenSize)
            }
        }

        return ParsedNALs()
    }

    private func splitAnnexBNALUnits(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var starts: [Int] = []
        var i = 0

        while i + 3 < n {
            if i + 4 < n, bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                starts.append(i)
                i += 4
            } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                starts.append(i)
                i += 3
            } else {
                i += 1
            }
        }

        guard !starts.isEmpty else { return [] }
        var out: [Data] = []
        out.reserveCapacity(starts.count)

        for idx in 0..<starts.count {
            let startCodePos = starts[idx]
            let nextStart = (idx + 1 < starts.count) ? starts[idx + 1] : n

            let scLen: Int
            if startCodePos + 3 < n,
                bytes[startCodePos] == 0, bytes[startCodePos + 1] == 0, bytes[startCodePos + 2] == 0, bytes[startCodePos + 3] == 1
            {
                scLen = 4
            } else {
                scLen = 3
            }

            let nalStart = startCodePos + scLen
            if nalStart < nextStart {
                var nalEnd = nextStart
                // Trim trailing zero padding.
                while nalEnd > nalStart && bytes[nalEnd - 1] == 0 { nalEnd -= 1 }
                if nalEnd > nalStart {
                    out.append(Data(bytes[nalStart..<nalEnd]))
                }
            }
        }
        return out
    }

    private func splitLengthPrefixedNALUnits(_ data: Data, lengthFieldBytes: Int) -> [Data] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var out: [Data] = []

        func readLength(_ offset: Int) -> Int {
            switch lengthFieldBytes {
            case 1:
                return Int(bytes[offset])
            case 2:
                return (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
            case 4:
                return (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
                    | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            default:
                return -1
            }
        }

        while i + lengthFieldBytes <= n {
            let nalLen = readLength(i)
            if nalLen <= 0 { return [] }
            i += lengthFieldBytes
            if i + nalLen > n { return [] }

            out.append(Data(bytes[i..<(i + nalLen)]))
            i += nalLen
        }

        return (i == n) ? out : []  // Should match if we've got the right lengthFieldBytes
    }

    // Helper to convert FourCC to readable string
    func fourCCString(_ f: OSType) -> String {
        let chars: [CChar] = [
            CChar((f >> 24) & 0xFF),
            CChar((f >> 16) & 0xFF),
            CChar((f >> 8) & 0xFF),
            CChar(f & 0xFF),
            0,
        ]
        return String(cString: chars)
    }
}
