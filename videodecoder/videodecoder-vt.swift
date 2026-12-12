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
    // Supports media subtypes avc3 (H.264) and hev1 (HEVC), but not Annex-B since VideoToolbox doesn't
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
        case 0x6176_6333, 0x4832_3634:  // 'avc3', 'H264'
            guard let parsed = NALunits(H264SampleData: sampleData) else { return nil }
            let storage = parsed.units.map { Array($0) }  // [[UInt8]]
            let psPointers: [UnsafePointer<UInt8>] = storage.map { data in
                data.withUnsafeBytes { $0.bindMemory(to: UInt8.self).baseAddress! }
            }
            let psSizes: [Int] = parsed.units.map(\.count)

            var newFormatDescription: CMFormatDescription?
            let status = psPointers.withUnsafeBufferPointer { pPtr in
                psSizes.withUnsafeBufferPointer { sPtr in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.units.count,
                        parameterSetPointers: pPtr.baseAddress!,
                        parameterSetSizes: sPtr.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.headerLength),
                        formatDescriptionOut: &newFormatDescription
                    )
                }
            }
            guard status == noErr else { return nil }
            if TRACE_VIDEODECODER {
                logger.debug("VideDecoder: new \(String(describing: newFormatDescription!), privacy: .public)")
            }
            return newFormatDescription

        case 0x6865_7631, 0x6476_6865:  // 'hev1', 'dvhe' but we drop DV
            guard let parsed = NALunits(HEVCSampleData: sampleData) else { return nil }
            let storage = parsed.units.map { Array($0) }  // [[UInt8]]
            let psPointers: [UnsafePointer<UInt8>] = storage.map { data in
                data.withUnsafeBytes { $0.bindMemory(to: UInt8.self).baseAddress! }
            }
            let psSizes: [Int] = parsed.units.map(\.count)

            var newFormatDescription: CMFormatDescription?
            let status = psPointers.withUnsafeBufferPointer { pPtr in
                psSizes.withUnsafeBufferPointer { sPtr in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.units.count,
                        parameterSetPointers: pPtr.baseAddress!,
                        parameterSetSizes: sPtr.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.headerLength),
                        extensions: nil, // Existing extensions unlikely to contain anything of value and risk upsetting the codec
                        formatDescriptionOut: &newFormatDescription
                    )
                }
            }
            guard status == noErr else { return nil }
            if TRACE_VIDEODECODER {
                logger.debug("VideDecoder: new \(String(describing: newFormatDescription!), privacy: .public)")
            }
            return newFormatDescription

        default:
            return nil
        }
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
