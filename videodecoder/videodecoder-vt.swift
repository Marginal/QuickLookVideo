//
//  videodecoder-vt.swift
//  QLVideo
//

import CoreVideo
import MediaExtension

extension VideoDecoder {

    // Build the VideoToolbox version of a PixelBufferConfig. Called from makePixelBufferConfig() in videodecoder.swift
    func vtPixelBufferConfig() -> PixelBufferConfig? {
        // Must be a VideoToolBox format
        guard let pixelBufferKey, AVPixelFormat(pixelBufferKey.format) == AV_PIX_FMT_VIDEOTOOLBOX, pixelBufferKey.cvFormat != 0
        else {
            return nil
        }

        // Build propagated attachments from the frame's color properties
        var attachments: [String: Any] = [:]
        if let colorPrimaries = FFmpegToCM.primaries[pixelBufferKey.colorPrimaries] {
            attachments[kCVImageBufferColorPrimariesKey as String] = colorPrimaries
        }
        if let colorTransfer = FFmpegToCM.transfer[pixelBufferKey.colorTrc] {
            attachments[kCVImageBufferTransferFunctionKey as String] = colorTransfer
        }
        if let colorMatrix = FFmpegToCM.matrix[pixelBufferKey.colorspace] {
            attachments[kCVImageBufferYCbCrMatrixKey as String] = colorMatrix
        }
        if let chromaLocation = FFmpegToCM.location[pixelBufferKey.chromaLocation] {
            attachments[kCVImageBufferChromaLocationTopFieldKey as String] = chromaLocation
        }

        // Let the display system handle anamorphic stretch
        if pixelBufferKey.sar_num != 0 && (pixelBufferKey.sar_num != 1 || pixelBufferKey.sar_den != 1) {
            attachments[kCVImageBufferPixelAspectRatioKey as String] =
                [
                    kCVImageBufferPixelAspectRatioHorizontalSpacingKey: pixelBufferKey.sar_num as CFNumber,
                    kCVImageBufferPixelAspectRatioVerticalSpacingKey: pixelBufferKey.sar_den as CFNumber,
                ] as CFDictionary
        }

        // Add mastering display, content light level, and ambient viewing environment metadata
        if let mdmBytes = pixelBufferKey.mdmBytes {
            mdmBytes.withUnsafeBytes { raw in
                if let mdm = raw.bindMemory(to: AVMasteringDisplayMetadata.self).baseAddress,
                    let bytes = VideoDecoder.serializeMasteringDisplayMetadata(mdm.pointee)
                {
                    attachments[kCVImageBufferMasteringDisplayColorVolumeKey as String] = bytes
                }
            }
        }
        if let cllBytes = pixelBufferKey.cllBytes {
            cllBytes.withUnsafeBytes { raw in
                if let cll = raw.bindMemory(to: AVContentLightMetadata.self).baseAddress,
                    let bytes = VideoDecoder.serializeContentLightLevel(cll.pointee)
                {
                    attachments[kCVImageBufferContentLightLevelInfoKey as String] = bytes
                }
            }
        }
        if let aveBytes = pixelBufferKey.aveBytes {
            aveBytes.withUnsafeBytes { raw in
                if let ave = raw.bindMemory(to: AVAmbientViewingEnvironment.self).baseAddress,
                    let bytes = VideoDecoder.serializeAmbientViewingEnvironment(ave.pointee)
                {
                    attachments[kCVImageBufferAmbientViewingEnvironmentKey as String] = bytes
                }
            }
        }

        logger.log("VideoDecoder using VideoToolbox for format conversion")

        return PixelBufferConfig(
            pixelBufferAttributes: [
                kCVPixelBufferWidthKey as String: pixelBufferKey.width as CFNumber,
                kCVPixelBufferHeightKey as String: pixelBufferKey.height as CFNumber,
                kCVPixelBufferBytesPerRowAlignmentKey as String: 64 as CFNumber,
                kCVPixelBufferPixelFormatTypeKey as String: pixelBufferKey.cvFormat as CFNumber,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as CFBoolean,
                kCVBufferPropagatedAttachmentsKey as String: attachments as CFDictionary,
            ],
            isVideoToolbox: true,
            bitDepth: 0,
            uvShiftX: 0,
            uvShiftY: 0,
        )
    }

    // Copy the (typically biplanar) planes from the CVPixelBuffer output by VideoToolbox to
    // a CVPixelBuffer obtained from MEVideoDecoderPixelBufferManager's pool.
    // Assumes that source and destination CVPixelBuffer have matching format, dimensions, etc.
    func vtCopyFrame(frame: UnsafePointer<AVFrame>, pixelBuffer: CVPixelBuffer) -> Error? {
        guard AVPixelFormat(frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX,
            let opaque = frame.pointee.data.3  // FFmpeg returns the CVPixelBufferRef in data[3]
        else { return MEError(.internalFailure) }
        let src = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(opaque)).takeUnretainedValue()
        assert(
            CVPixelBufferGetWidth(src) == CVPixelBufferGetWidth(pixelBuffer)
                && CVPixelBufferGetHeight(src) == CVPixelBufferGetHeight(pixelBuffer)
                && CVPixelBufferGetPixelFormatType(src) == CVPixelBufferGetPixelFormatType(pixelBuffer)
                && CVPixelBufferGetPlaneCount(src) == CVPixelBufferGetPlaneCount(pixelBuffer),
            "mismatched CVPixelBuffers"
        )
        var status = CVPixelBufferLockBaseAddress(src, [.readOnly])
        guard status == kCVReturnSuccess else {
            return CVReturnError(errorCode: Int(status), context: "CVPixelBufferLockBaseAddress")
        }
        defer { CVPixelBufferUnlockBaseAddress(src, [.readOnly]) }
        status = CVPixelBufferLockBaseAddress(pixelBuffer, [])
        guard status == kCVReturnSuccess else {
            return CVReturnError(errorCode: Int(status), context: "CVPixelBufferLockBaseAddress")
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        for plane in 0..<CVPixelBufferGetPlaneCount(src) {
            guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                let dstBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane)
            else { return MEError(.internalFailure) }
            let rows = CVPixelBufferGetHeightOfPlane(src, plane)
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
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

}
