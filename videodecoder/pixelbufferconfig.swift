//
//  pixelbufferconfig.swift
//  QLVideo
//
// Build a set of CVPixelBuffer attributes that describe the output pixel format that we can pass to
// MEVideoDecoderPixelBufferManager.pixelBufferAttributes. MEVideoDecoderPixelBufferManager creates a pool of
// CVPixelBuffers with those attributes from which it doles one out when we call .makePixelBuffer().
//
// To avoid calling .pixelBufferAttributes repeatedly and potentially resetting the pool, we do this in stages:
//  1. On each AVFrame extract the relevant info and encapsulate it in a PixelBufferCacheKey struct.
//  2. When we need a CVPixelBuffer to write output to, compare the PixelBufferCacheKey for the current frame with a
//     cached version.
//  3. If they don't match, build a new PixelBufferConfig from the PixelBufferCacheKey and pass
//     PixelBufferConfig.PixelBufferConfig to MEVideoDecoderPixelBufferManager.pixelBufferAttributes .
//     (In practice they almost always match because resolution and color properties are typically uniform within a
//     stream, and FFmpeg typically propagates the same static MDM/CLL metadata onto every frame).
//

import CoreVideo

// Lightweight key capturing the frame and display properties that affect PixelBufferConfig / CVPixelBuffer attributes.
// The frame's color fields must already be fixed up by fixupColors() before calling this.
struct PixelBufferCacheKey: Equatable {
    let width: Int32
    let height: Int32
    let sar_num: Int32
    let sar_den: Int32
    let format: Int32
    let cvFormat: UInt32
    let colorTrc: AVColorTransferCharacteristic
    let colorPrimaries: AVColorPrimaries
    let colorspace: AVColorSpace
    let colorRange: AVColorRange
    let chromaLocation: AVChromaLocation
    let mdmBytes: Data?  // 88 bytes raw AVMasteringDisplayMetadata, or nil
    let cllBytes: Data?  // 8 bytes raw AVContentLightMetadata, or nil
    let aveBytes: Data?  // 24 bytes raw AVAmbientViewingEnvironment, or nil

    init(frame: UnsafeMutablePointer<AVFrame>) {

        // Fix up color info on the decoded frame
        PixelBufferCacheKey.fixupColors(frame: frame)

        self.width = frame.pointee.width
        self.height = frame.pointee.height
        self.sar_num = frame.pointee.sample_aspect_ratio.num
        self.sar_den = frame.pointee.sample_aspect_ratio.den
        self.format = frame.pointee.format
        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue,
            let opaque = frame.pointee.data.3
        {
            // CVPixelBuffer values *should* be the same as the AVFrame. If they're different conversion will likely fail later.
            let pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(opaque)).takeUnretainedValue()
            self.cvFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        } else {
            self.cvFormat = 0
        }
        self.colorTrc = frame.pointee.color_trc
        self.colorPrimaries = frame.pointee.color_primaries
        self.colorspace = frame.pointee.colorspace
        self.colorRange = frame.pointee.color_range
        self.chromaLocation = frame.pointee.chroma_location
        if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA) {
            self.mdmBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.mdmBytes = nil
        }
        if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL) {
            self.cllBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.cllBytes = nil
        }
        if let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_AMBIENT_VIEWING_ENVIRONMENT) {
            self.aveBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.aveBytes = nil
        }
    }

    // Fallback version from the AVCodecContext for when we need a pixel buffer but we have not yet seen a valid frame
    init(dec_ctx: UnsafePointer<AVCodecContext>) {
        self.width = dec_ctx.pointee.width
        self.height = dec_ctx.pointee.height
        self.sar_num = dec_ctx.pointee.sample_aspect_ratio.num
        self.sar_den = dec_ctx.pointee.sample_aspect_ratio.den
        self.format = dec_ctx.pointee.sw_pix_fmt.rawValue  // .format may be AV_PIX_FMT_VIDEOTOOLBOX
        self.cvFormat = 0
        self.colorTrc = dec_ctx.pointee.color_trc
        self.colorPrimaries = dec_ctx.pointee.color_primaries
        self.colorspace = dec_ctx.pointee.colorspace
        self.colorRange = dec_ctx.pointee.color_range
        self.chromaLocation = dec_ctx.pointee.chroma_sample_location
        if let sd = av_packet_side_data_get(
            dec_ctx.pointee.coded_side_data,
            dec_ctx.pointee.nb_coded_side_data,
            AV_PKT_DATA_MASTERING_DISPLAY_METADATA
        ) {
            self.mdmBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.mdmBytes = nil
        }
        if let sd = av_packet_side_data_get(
            dec_ctx.pointee.coded_side_data,
            dec_ctx.pointee.nb_coded_side_data,
            AV_PKT_DATA_CONTENT_LIGHT_LEVEL
        ) {
            self.cllBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.cllBytes = nil
        }
        if let sd = av_packet_side_data_get(
            dec_ctx.pointee.coded_side_data,
            dec_ctx.pointee.nb_coded_side_data,
            AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT
        ) {
            self.aveBytes = Data(bytes: sd.pointee.data, count: Int(sd.pointee.size))
        } else {
            self.aveBytes = nil
        }
    }

    // Infer color info from the decoded frame. Make educated guesses for unspecified values.
    // Mutates the frame's color_primaries, color_trc and colorspace fields in place.
    private static func fixupColors(frame: UnsafeMutablePointer<AVFrame>) {

        // RGB space. Set color info in case we somehow end up on the zscale path.
        if frame.pointee.colorspace == AVCOL_SPC_RGB {
            frame.pointee.color_range = AVCOL_RANGE_JPEG
            frame.pointee.color_primaries = AVCOL_PRI_BT709
            frame.pointee.color_trc = AVCOL_TRC_IEC61966_2_1
            return
        }

        if frame.pointee.color_range == AVCOL_RANGE_UNSPECIFIED { frame.pointee.color_range = AVCOL_RANGE_MPEG }

        // Let presence of SMPTE 2086:2014 side data override anything else in the AVFrame
        if av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA) != nil
            || av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL) != nil
            || av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA) != nil
        {
            frame.pointee.color_primaries = AVCOL_PRI_BT2020
            frame.pointee.color_trc = AVCOL_TRC_SMPTE2084
            frame.pointee.colorspace = AVCOL_SPC_BT2020_NCL
            return
        }

        // If all fields are specified then assume they're correct
        if frame.pointee.color_primaries != AVCOL_PRI_UNSPECIFIED
            && frame.pointee.color_trc != AVCOL_TRC_UNSPECIFIED
            && frame.pointee.colorspace != AVCOL_SPC_UNSPECIFIED
        {
            return
        }

        // Explicit PQ or HLG
        if frame.pointee.color_trc == AVCOL_TRC_SMPTE2084 || frame.pointee.color_trc == AVCOL_TRC_ARIB_STD_B67 {
            if frame.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { frame.pointee.color_primaries = AVCOL_PRI_BT2020 }
            if frame.pointee.colorspace == AVCOL_SPC_UNSPECIFIED { frame.pointee.colorspace = AVCOL_SPC_BT2020_NCL }
            return
        }

        // >8‑bit *with BT.2020 primaries* is probably HDR10, or HDR with a custom transfer function (F-Log, L-Log etc) which CoreVideo doesn't natively support.
        let pixDesc = av_pix_fmt_desc_get(AVPixelFormat(frame.pointee.format)).pointee
        let bitDepth = pixDesc.comp.0.depth  // not always accurate but works for supported formats
        if bitDepth > 8 && frame.pointee.color_primaries == AVCOL_PRI_BT2020 {
            frame.pointee.color_primaries = AVCOL_PRI_BT2020
            frame.pointee.color_trc = AVCOL_TRC_SMPTE2084
            frame.pointee.colorspace = AVCOL_SPC_BT2020_NCL
            return
        }

        // SDR. Assume values based on input format and whether HD or SD
        // Follow mpv heursitics https://wiki.x266.mov/docs/colorimetry/primaries
        if frame.pointee.width >= 1280 || frame.pointee.height > 576 || frame.pointee.format != AV_PIX_FMT_YUV420P.rawValue {
            if frame.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { frame.pointee.color_primaries = AVCOL_PRI_BT709 }
            if frame.pointee.colorspace == AVCOL_SPC_UNSPECIFIED { frame.pointee.colorspace = AVCOL_SPC_BT709 }
        } else {
            if frame.pointee.color_primaries == AVCOL_PRI_UNSPECIFIED { frame.pointee.color_primaries = AVCOL_PRI_SMPTE170M }
            if frame.pointee.colorspace == AVCOL_SPC_UNSPECIFIED { frame.pointee.colorspace = AVCOL_SPC_SMPTE170M }
        }
        if frame.pointee.color_trc == AVCOL_TRC_UNSPECIFIED {
            frame.pointee.color_trc = frame.pointee.color_range == AVCOL_RANGE_JPEG ? AVCOL_TRC_IEC61966_2_1 : AVCOL_TRC_BT709
        }
    }
}

// Cached pixel buffer configuration. Covers VideoToolbox, HDR biplanar and SDR BGRA paths.
// Includes the fully-built pixelBufferAttributes dictionary for MEVideoDecoderPixelBufferManager.
struct PixelBufferConfig {

    let pixelBufferAttributes: [String: Any]
    let bitDepth: Int32  // -1 for VideoToolbox, 8 for SDR, >8 for HDR
    var isHDR: Bool { bitDepth > 8 }
    var isVideoToolbox: Bool { bitDepth == -1 }
    // HDR conversion parameters. n/a for VideoToolbox / SDR frames.
    let uvShiftX: Int  // 0=n/a,444, 1=422,420
    let uvShiftY: Int  // 0=n/a,444,422, 1=420

    // Build PixelBufferConfig from the PixelBufferCacheKey.
    // Handles VideoToolbox, HDR biplanar and SDR BGRA paths.
    // The returned config includes the fully-built pixelBufferAttributes dictionary
    // suitable for assigning directly to MEVideoDecoderPixelBufferManager.
    init(pixelBufferKey: PixelBufferCacheKey) {
        var width = Int(pixelBufferKey.width)
        let height = Int(pixelBufferKey.height)

        var attachments: [String: Any] = [:]  // Build propagated attachments from the frame's color properties
        let pixelFormat: OSType

        if pixelBufferKey.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            // VideoToolbox copy
            pixelFormat = pixelBufferKey.cvFormat
            bitDepth = -1
            uvShiftX = 0
            uvShiftY = 0
            logger.log("VideoDecoder using VideoToolbox for format conversion")

        } else if VideoDecoder.hdrFormats.contains(pixelBufferKey.format),
            let descPtr = av_pix_fmt_desc_get(AVPixelFormat(pixelBufferKey.format))
        {
            // HDR interleaving to biplanar

            // Luma/component bit depth (use first component's depth as representative)
            bitDepth = descPtr.pointee.comp.0.depth

            // Chroma subsampling
            var hshift: Int32 = 0
            var vshift: Int32 = 0
            av_pix_fmt_get_chroma_sub_sample(AVPixelFormat(pixelBufferKey.format), &hshift, &vshift)
            uvShiftX = Int(hshift)
            uvShiftY = Int(vshift)

            // Map subsampling to a 10-bit biplanar CVPixelFormat type.
            // Note there are other combinations of hshift,vshift e.g. 2,2 for 410p, but not for supported formats in hdrFormats
            switch (uvShiftX, uvShiftY) {
            case (1, 1):  // 4:2:0 AV_PIX_FMT_P010 or AV_PIX_FMT_YUV420Pxx -> x420/xf20
                pixelFormat =
                    pixelBufferKey.colorRange == AVCOL_RANGE_JPEG
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            case (1, 0):  // 4:2:2 AV_PIX_FMT_YUV422Pxx -> x422/xf22
                pixelFormat =
                    pixelBufferKey.colorRange == AVCOL_RANGE_JPEG
                    ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange : kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            default:  // (0, 0) 4:4:4 AV_PIX_FMT_YUV444Pxx -> x444/xf44
                pixelFormat =
                    pixelBufferKey.colorRange == AVCOL_RANGE_JPEG
                    ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange : kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
            }
            logger.log("VideoDecoder using biplanar interleaving for format conversion")

        } else {
            // SDR vImage/sws_scale/zscale
            pixelFormat = kCVPixelFormatType_32BGRA
            bitDepth = 8
            uvShiftX = 0
            uvShiftY = 0
        }

        if pixelFormat == kCVPixelFormatType_32BGRA {
            // SDR vImage/sws_scale/zscale conversion to RGB
            attachments[kCVImageBufferColorPrimariesKey as String] = kCVImageBufferColorPrimaries_ITU_R_709_2
            attachments[kCVImageBufferTransferFunctionKey as String] = kCVImageBufferTransferFunction_sRGB
            attachments[kCVImageBufferYCbCrMatrixKey as String] = kCVImageBufferYCbCrMatrix_ITU_R_709_2

            // Adjust destination width for anamorphic so vImage/sws_scale/zscale will scale into the CVPixelBuffer.
            if pixelBufferKey.sar_num != 0 && (pixelBufferKey.sar_num != 1 || pixelBufferKey.sar_den != 1) {
                width = Int(
                    av_rescale_rnd(Int64(width), Int64(pixelBufferKey.sar_num), Int64(pixelBufferKey.sar_den), AV_ROUND_NEAR_INF)
                )
            }
        } else {
            // HDR or VideoToolbox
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
                        let bytes = PixelBufferConfig.serializeMasteringDisplayMetadata(mdm.pointee)
                    {
                        attachments[kCVImageBufferMasteringDisplayColorVolumeKey as String] = bytes
                    }
                }
            }
            if let cllBytes = pixelBufferKey.cllBytes {
                cllBytes.withUnsafeBytes { raw in
                    if let cll = raw.bindMemory(to: AVContentLightMetadata.self).baseAddress,
                        let bytes = PixelBufferConfig.serializeContentLightLevel(cll.pointee)
                    {
                        attachments[kCVImageBufferContentLightLevelInfoKey as String] = bytes
                    }
                }
            }
            if let aveBytes = pixelBufferKey.aveBytes {
                aveBytes.withUnsafeBytes { raw in
                    if let ave = raw.bindMemory(to: AVAmbientViewingEnvironment.self).baseAddress,
                        let bytes = PixelBufferConfig.serializeAmbientViewingEnvironment(ave.pointee)
                    {
                        attachments[kCVImageBufferAmbientViewingEnvironmentKey as String] = bytes
                    }
                }
            }
        }

        pixelBufferAttributes = [
            kCVPixelBufferWidthKey as String: width as CFNumber,
            kCVPixelBufferHeightKey as String: height as CFNumber,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64 as CFNumber,
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as CFBoolean,
            kCVBufferPropagatedAttachmentsKey as String: attachments as CFDictionary,
        ]
    }

    // Serialize AVMasteringDisplayMetadata to 24 bytes big-endian matching HEVC SEI D.2.28, or nil if empty.
    //   display_primaries[3][2] in G,B,R order (uint16, units of 0.00002)
    //   white_point[2] (uint16, units of 0.00002)
    //   max_display_mastering_luminance (uint32, units of 0.0001 cd/m²)
    //   min_display_mastering_luminance (uint32, units of 0.0001 cd/m²)
    private static func serializeMasteringDisplayMetadata(_ mdm: AVMasteringDisplayMetadata) -> Data? {
        guard mdm.has_primaries != 0 || mdm.has_luminance != 0 else { return nil }

        var bytes = Data(count: 24)
        bytes.withUnsafeMutableBytes { buf in
            let u16 = buf.baseAddress!.assumingMemoryBound(to: UInt16.self)

            // Primaries in G, B, R order per HEVC SEI D.2.28.
            // FFmpeg stores as R=0, G=1, B=2, so (idx+1)%3 maps output 0,1,2 to FFmpeg's G=1, B=2, R=0.
            for idx in 0..<3 {
                let i = (idx + 1) % 3
                let primaries = withUnsafePointer(to: mdm.display_primaries) {
                    $0.withMemoryRebound(to: AVRational.self, capacity: 6) { p in
                        (p[i * 2], p[i * 2 + 1])
                    }
                }
                u16[idx * 2] = UInt16(clamping: Int(av_q2d(primaries.0) * 50000.0 + 0.5)).bigEndian
                u16[idx * 2 + 1] = UInt16(clamping: Int(av_q2d(primaries.1) * 50000.0 + 0.5)).bigEndian
            }

            // White point
            u16[6] = UInt16(clamping: Int(av_q2d(mdm.white_point.0) * 50000.0 + 0.5)).bigEndian
            u16[7] = UInt16(clamping: Int(av_q2d(mdm.white_point.1) * 50000.0 + 0.5)).bigEndian

            // Luminance (units of 0.0001 cd/m²)
            let u32 = buf.baseAddress!.assumingMemoryBound(to: UInt32.self)
            u32[4] = UInt32(clamping: Int64(av_q2d(mdm.max_luminance) * 10000.0 + 0.5)).bigEndian
            u32[5] = UInt32(clamping: Int64(av_q2d(mdm.min_luminance) * 10000.0 + 0.5)).bigEndian
        }
        return bytes
    }

    // Serialize AVContentLightMetadata to 4 bytes big-endian matching HEVC SEI content light level info, or nil if empty.
    //   max_content_light_level (uint16)
    //   max_pic_average_light_level (uint16)
    private static func serializeContentLightLevel(_ cll: AVContentLightMetadata) -> Data? {
        guard cll.MaxCLL > 0 || cll.MaxFALL > 0 else { return nil }

        var bytes = Data(count: 4)
        bytes.withUnsafeMutableBytes { buf in
            let u16 = buf.baseAddress!.assumingMemoryBound(to: UInt16.self)
            u16[0] = UInt16(clamping: cll.MaxCLL).bigEndian
            u16[1] = UInt16(clamping: cll.MaxFALL).bigEndian
        }
        return bytes
    }

    // Serialize AVAmbientViewingEnvironment to 8 bytes big-endian matching Ambient Viewing Environment SEI payload, or nil if empty.
    //   ambient_illuminance (uint32, units of 0.0001 lux)
    //   ambient_light_x (uint16, units of 0.00002)
    //   ambient_light_y (uint16, units of 0.00002)
    private static func serializeAmbientViewingEnvironment(_ ave: AVAmbientViewingEnvironment) -> Data? {
        let illuminance = UInt32(clamping: Int64(av_q2d(ave.ambient_illuminance) * 10000.0 + 0.5))
        guard illuminance > 0 else { return nil }

        var bytes = Data(count: 8)
        bytes.withUnsafeMutableBytes { buf in
            let u32 = buf.baseAddress!.assumingMemoryBound(to: UInt32.self)
            u32[0] = illuminance.bigEndian
            let u16 = buf.baseAddress!.assumingMemoryBound(to: UInt16.self)
            u16[2] = UInt16(clamping: Int(av_q2d(ave.ambient_light_x) * 50000.0 + 0.5)).bigEndian
            u16[3] = UInt16(clamping: Int(av_q2d(ave.ambient_light_y) * 50000.0 + 0.5)).bigEndian
        }
        return bytes
    }
}
