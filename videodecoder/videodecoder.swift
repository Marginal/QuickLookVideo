//
//  videodecoder.swift
//  QLVideo
//
//  Created by Jonathan Harris on 21/01/2026.
//

import Accelerate
import CoreMedia
import CoreVideo
import Foundation
import MediaExtension
import VideoToolbox

#if DEBUG
    let TRACE_VIDEODECODER: Bool = true
#else
    let TRACE_VIDEODECODER: Bool = false
#endif

// Swift Error wrapper for CoreVideo CVReturn codes
struct CVReturnError: LocalizedError, CustomNSError {
    let errorCode: Int
    let context: String?

    static var errorDomain: String { "CoreVideoErrorDomain" }
    var errorDescription: String? { "\(context ?? "") failed with CVReturn \(errorCode)" }
}

class VideoDecoder: NSObject, MEVideoDecoder {

    // Supported fourCCs that might be sent to us by the CoreMedia demuxer i.e. seen in .asf, .avi or .mov files
    static let supported: [CMVideoCodecType: AVCodecID] = [
        kCMVideoCodecType_Animation: AV_CODEC_ID_QTRLE,  // 'rle '
        0x7270_7a61: AV_CODEC_ID_RPZA,  // 'rpza'
        0x6963_6f64: AV_CODEC_ID_AIC,  // 'icod'
        kCMVideoCodecType_Cinepak: AV_CODEC_ID_CINEPAK,  // 'cvid'
        0x4861_7031: AV_CODEC_ID_HAP,  // 'Hap1'
        0x4861_7035: AV_CODEC_ID_HAP,  // 'Hap5'
        0x4861_7059: AV_CODEC_ID_HAP,  // 'HapY'
        0x4861_704D: AV_CODEC_ID_HAP,  // 'HapM'
        0x4861_7041: AV_CODEC_ID_HAP,  // 'HapA'
        0x4458_4449: AV_CODEC_ID_DXV,  // 'DXDI'
        0x4458_4433: AV_CODEC_ID_DXV,  // 'DXD3'
        0x666C_6963: AV_CODEC_ID_FLIC,  // 'flic'
        0x4146_4C43: AV_CODEC_ID_FLIC,  // 'AFLC'
        0x6e63_6c63: AV_CODEC_ID_NOTCHLC,  // 'nclc'
        0x5254_3231: AV_CODEC_ID_INDEO2,  // 'RT21'
        0x4956_3331: AV_CODEC_ID_INDEO3,  // 'IV31'
        0x4956_3332: AV_CODEC_ID_INDEO3,  // 'IV32'
        0x4956_3431: AV_CODEC_ID_INDEO4,  // 'IV41'
        0x4956_3530: AV_CODEC_ID_INDEO5,  // 'IV50'
        kCMVideoCodecType_SorensonVideo: AV_CODEC_ID_SVQ1,  // 'SVQ1'
        kCMVideoCodecType_SorensonVideo3: AV_CODEC_ID_SVQ3,  // 'SVQ3'
        0x464d_5034: AV_CODEC_ID_MPEG4,  // 'FMP4'
        0x4449_5658: AV_CODEC_ID_MPEG4,  // 'DIVX'
        0x5856_4944: AV_CODEC_ID_MPEG4,  // 'XVID'
        0x4458_3530: AV_CODEC_ID_MPEG4,  // 'DX50'
        0x4d50_3431: AV_CODEC_ID_MSMPEG4V1,  // 'MP41'
        0x4d50_4734: AV_CODEC_ID_MSMPEG4V1,  // 'MPG4'
        0x4d50_3432: AV_CODEC_ID_MSMPEG4V2,  // 'MP42'
        0x4449_5632: AV_CODEC_ID_MSMPEG4V2,  // 'DIV2'
        0x4d50_3433: AV_CODEC_ID_MSMPEG4V3,  // 'MP43'
        0x4449_5633: AV_CODEC_ID_MSMPEG4V3,  // 'DIV3'
        0x4449_5634: AV_CODEC_ID_MSMPEG4V3,  // 'DIV4'
        0x4449_5635: AV_CODEC_ID_MSMPEG4V3,  // 'DIV5'
        0x4449_5636: AV_CODEC_ID_MSMPEG4V3,  // 'DIV6'
        0x6176_6333: AV_CODEC_ID_H264,  // 'avc3'
        // 'dva1'/'dvav' Dolby Vision Profile 9 for avc1/avc3. But can't find any samples to test.
        0x6865_7631: AV_CODEC_ID_HEVC,  // 'hev1'
        0x6476_6865: AV_CODEC_ID_HEVC,  // 'dvhe' Dolby Vision Profile 5, 7, 8 or 20
    ]

    let codecType: CMVideoCodecType
    let formatDescription: CMVideoFormatDescription
    let specifications: [String: Any]
    let manager: MEVideoDecoderPixelBufferManager

    // properties
    var actualThreadCount: Int { return Int(dec_ctx?.pointee.thread_count ?? 0) }
    var contentHasInterframeDependencies: Bool {
        let Bframes = dec_ctx?.pointee.has_b_frames ?? 0 > 0  // actually property of decoder rather than content
        if TRACE_VIDEODECODER { logger.debug("VideoDecoder contentHasInterframeDependencies = \(Bframes)") }
        return Bframes
    }
    var isReadyForMoreMediaData = true  // Let the demuxer queue as much as it likes

    var params = avcodec_parameters_alloc()!
    var dec_ctx: UnsafeMutablePointer<AVCodecContext>?
    private var nativeHEVC: NativeHEVCDecoder?
    private var triedNativeHEVC = false

    // Cached pixel buffer config - rebuilt only when frame dimensions, color properties or HDR metadata change
    var pixelBufferKey: PixelBufferCacheKey? = nil
    var pixelBufferConfig: PixelBufferConfig? = nil

    // For format conversion using macOS Accelerate API
    var conversionInfo: vImage_YpCbCrToARGB? = nil
    var scaleYBuffer: vImage_Buffer? = nil
    var scaleCbBuffer: vImage_Buffer? = nil
    var scaleCrBuffer: vImage_Buffer? = nil
    var scaleYTemp: UnsafeMutableRawPointer? = nil
    var scaleCbTemp: UnsafeMutableRawPointer? = nil
    var scaleCrTemp: UnsafeMutableRawPointer? = nil

    // For RGB conversion using FFmpeg's swscale
    var sws_ctx: UnsafeMutablePointer<SwsContext>? = nil
    var qtPalette: Data? = nil  // 1024-byte AV_PKT_DATA_PALETTE for PAL8 codecs when available

    // For format conversion using FFmpeg's zscale filter
    var filterGraph: UnsafeMutablePointer<AVFilterGraph>? = nil
    var src_ctx: UnsafeMutablePointer<AVFilterContext>? = nil
    var sink_ctx: UnsafeMutablePointer<AVFilterContext>? = nil

    // For managing pending requests
    private let decoderQueue = DispatchQueue(label: "uk.org.marginal.qlvideo.videodecoder", qos: .userInitiated)
    var inFlight: [Int64: @Sendable (CVImageBuffer?, MEDecodeFrameStatus, (any Error)?) -> Void] = [:]  // output completionHandlers ordered by PTS

    // For draining inFlight packets
    var watchdog: DispatchSourceTimer?
    var baselineDTS: CMTime = .zero
    var baselineTime = DispatchTime(uptimeNanoseconds: 0)
    var lastPacketTime = DispatchTime.now()  // timestamp of last call to decodeFrame

    // MARK: - init: parse CMVideoFormatDescription

    init(
        codecType: CMVideoCodecType,
        videoFormatDescription: CMVideoFormatDescription,
        videoDecoderSpecifications: [String: Any],
        pixelBufferManager: MEVideoDecoderPixelBufferManager
    ) throws {
        self.codecType = codecType
        self.formatDescription = videoFormatDescription
        self.specifications = videoDecoderSpecifications
        self.manager = pixelBufferManager

        super.init()

        // Recreate stream's AVCodecParameters from CMVideoFormatDescription extension

        if let imported = formatDescription.extensions["QLVideo" as CFString] as? [CFString: Any],
            let importedParams = imported["AVCodecParameters" as CFString] as? Data,
            importedParams.count == MemoryLayout<AVCodecParameters>.size
        {
            withUnsafeMutableBytes(of: &params.pointee) { $0.copyBytes(from: importedParams) }

            if let importedExtraData = imported["ExtraData" as CFString] as? Data {
                // must pad https://ffmpeg.org/doxygen/8.0/structAVCodecParameters.html#a9befe0b86412646017afb0051d144d13
                let extraData = av_mallocz(Int(params.pointee.extradata_size + AV_INPUT_BUFFER_PADDING_SIZE))!
                params.pointee.extradata = extraData.assumingMemoryBound(to: UInt8.self)
                let dst = params.pointee.extradata  // avoid capturing self in closure
                importedExtraData.withUnsafeBytes { src in
                    let base = src.baseAddress!
                    memcpy(dst, base, importedExtraData.count)
                }
            }

            var nb_sd: Int32 = 0
            while nb_sd < Int(params.pointee.nb_coded_side_data) {
                let importedSideData = imported["SideData\(nb_sd)" as CFString] as! Data
                let importedSideDataType = imported["SideData\(nb_sd)Type" as CFString] as! CFNumber
                let sideData = av_malloc(importedSideData.count)!
                importedSideData.withUnsafeBytes { src in
                    let base = src.baseAddress!
                    memcpy(sideData, base, importedSideData.count)
                }
                if nb_sd == 0 {
                    params.pointee.coded_side_data = av_mallocz(
                        Int(params.pointee.nb_coded_side_data) * MemoryLayout<AVPacketSideData>.stride
                    )!
                    .assumingMemoryBound(to: AVPacketSideData.self)
                }
                av_packet_side_data_add(
                    &params.pointee.coded_side_data,
                    &nb_sd,  // will be incremented
                    AVPacketSideDataType((importedSideDataType) as! UInt32),
                    sideData,
                    importedSideData.count,
                    0
                )
            }
        } else if let codecID = VideoDecoder.supported[codecType] {
            // Came from a macOS demuxer, not from our formatreader. e.g. from .avi, .mov or .mp4. Try to decode anyway.
            switch codecID {

            // RGB
            case AV_CODEC_ID_QTRLE, AV_CODEC_ID_RPZA, AV_CODEC_ID_CINEPAK, AV_CODEC_ID_DXV, AV_CODEC_ID_FLIC:
                // Pixel format is set from codec_tag and/or bits_per_coded_sample in codec _init() under avcodec_open2()
                params.pointee.color_range = AVCOL_RANGE_JPEG
                params.pointee.color_space = AVCOL_SPC_RGB

            case AV_CODEC_ID_HAP:
                params.pointee.color_range = AVCOL_RANGE_JPEG
                params.pointee.color_space = AVCOL_SPC_RGB
                params.pointee.alpha_mode = AVALPHA_MODE_PREMULTIPLIED  // Appears to be in practice

            // YUV
            case AV_CODEC_ID_AIC, AV_CODEC_ID_INDEO2, AV_CODEC_ID_INDEO3, AV_CODEC_ID_INDEO4, AV_CODEC_ID_INDEO5,
                AV_CODEC_ID_NOTCHLC:
                // Pixel format is set in codec _init() under avcodec_open2()
                params.pointee.color_range = AVCOL_RANGE_MPEG  // will be overridden by some codecs e.g. notch
            case AV_CODEC_ID_SVQ1, AV_CODEC_ID_SVQ3:
                params.pointee.color_range = AVCOL_RANGE_MPEG  // For SVQ1. For SVQ3 svq3_decode_init() will override
                // see FFmpeg svq3_decode_extradata()
                if let sampleDesc = formatDescription.extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms]
                    as? [CFString: Data],
                    let SMI = sampleDesc["SMI " as CFString]
                {
                    // must pad https://ffmpeg.org/doxygen/8.0/structAVCodecParameters.html#a9befe0b86412646017afb0051d144d13
                    params.pointee.extradata_size = Int32(SMI.count + 8)
                    let extraData = av_mallocz(Int(params.pointee.extradata_size + AV_INPUT_BUFFER_PADDING_SIZE))!
                    params.pointee.extradata = extraData.assumingMemoryBound(to: UInt8.self)
                    let bytes: [UInt8] =
                        [
                            0, 0, UInt8(params.pointee.extradata_size >> 8), UInt8(params.pointee.extradata_size & 0xff),  // size
                            0x53, 0x4d, 0x49, 0x20,  // 'SMI '
                        ] + [UInt8](SMI)
                    memcpy(params.pointee.extradata, bytes, bytes.count)
                }
            case AV_CODEC_ID_MPEG4, AV_CODEC_ID_MSMPEG4V1, AV_CODEC_ID_MSMPEG4V2, AV_CODEC_ID_MSMPEG4V3:
                // DivX or other MPEG4 variant other than 'mp4v'. May or may not have an esds atom.
                params.pointee.format = AV_PIX_FMT_YUV420P.rawValue  // may be overridden
                params.pointee.color_range = AVCOL_RANGE_MPEG
                if let sampleDesc = formatDescription.extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms]
                    as? [CFString: Data],
                    let esds = sampleDesc["esds" as CFString]
                {
                    func decodeLength(_ bytes: Data, _ offset: inout Int) -> Int? {
                        var len = 0
                        var count = 4
                        while count > 0 && offset < bytes.count {
                            count -= 1
                            let c = Int(bytes[offset])
                            offset += 1
                            len = (len << 7) | (c & 0x7f)
                            if c & 0x80 == 0 { break }
                        }
                        return len
                    }

                    // extradata should contain just the contents of the DecSpecificInfoTag (0x5) - see FFmpeg ff_mp4_read_dec_config_descr()
                    var offset = esds.count >= 4 ? 4 : 0  // Skip version (1 byte) + flags (3 bytes) if present
                    var decoderSpecific: Data? = nil
                    while offset < esds.count {
                        let tag = esds[offset]
                        offset += 1
                        guard let length = decodeLength(esds, &offset) else { break }
                        if tag == 0x05 {  // DecoderSpecificInfoTag
                            decoderSpecific = esds.subdata(in: offset..<min(offset + length, esds.count))
                            break
                        }
                        offset += length
                    }
                    if let dsi = decoderSpecific, dsi.isEmpty == false {
                        params.pointee.extradata_size = Int32(dsi.count)
                        let extraData = av_mallocz(Int(params.pointee.extradata_size + AV_INPUT_BUFFER_PADDING_SIZE))!
                        params.pointee.extradata = extraData.assumingMemoryBound(to: UInt8.self)
                        dsi.withUnsafeBytes { src in
                            _ = memcpy(params.pointee.extradata, src.baseAddress!, dsi.count)
                        }
                    }
                }
            case AV_CODEC_ID_H264, AV_CODEC_ID_HEVC:
                // H.264 or HEVC with or without Dolby Vision, but if we got here then without SPS/PPS
                let atom = codecID == AV_CODEC_ID_H264 ? "avcC" as CFString : "hvcC" as CFString
                guard
                    let sampleDesc = formatDescription.extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms]
                        as? [CFString: Data],
                    let desc = sampleDesc[atom]
                else {
                    throw MEError(.invalidParameter)  // FFmpeg won't be able to decode so better to fail now
                }
                params.pointee.extradata_size = Int32(desc.count)
                let extraData = av_mallocz(Int(params.pointee.extradata_size + AV_INPUT_BUFFER_PADDING_SIZE))!
                params.pointee.extradata = extraData.assumingMemoryBound(to: UInt8.self)
                desc.copyBytes(to: params.pointee.extradata, count: desc.count)

                // Dolby Vision. See ff_isom_parse_dvcc_dvvc(). CoreVideo doesn't support setting DV (or HDR10+) metadata
                // on CVPixelBuffers so we don't actually do anything in decodeFrame() with the per-frame metadata
                var dovi_size = 0
                if let doviDesc = sampleDesc["dvcC" as CFString] ?? sampleDesc["dvvC" as CFString],
                    doviDesc.count >= 4,
                    let dovi = av_dovi_alloc(&dovi_size)
                {
                    dovi.pointee.dv_version_major = doviDesc.bytes[0]
                    dovi.pointee.dv_version_minor = doviDesc.bytes[1]
                    let buf: UInt32 = (UInt32(doviDesc.bytes[2]) << 8) + UInt32(doviDesc.bytes[3])
                    dovi.pointee.dv_profile = UInt8((buf >> 9) & 0x7f)  // 7 bits
                    dovi.pointee.dv_level = UInt8((buf >> 3) & 0x3f)  // 6 bits
                    dovi.pointee.rpu_present_flag = UInt8((buf >> 2) & 0x01)  // 1 bit
                    dovi.pointee.el_present_flag = UInt8((buf >> 1) & 0x01)  // 1 bit
                    dovi.pointee.bl_present_flag = UInt8(buf & 0x01)  // 1 bit
                    if doviDesc.count >= 5 {
                        dovi.pointee.dv_bl_signal_compatibility_id = (doviDesc.bytes[4] >> 4) & 0x0f  // 4 bits
                        dovi.pointee.dv_md_compression = (doviDesc.bytes[4] >> 2) & 0x03  // 2 bits
                    } else {
                        dovi.pointee.dv_bl_signal_compatibility_id = 0
                        dovi.pointee.dv_md_compression = 0
                    }
                    av_packet_side_data_add(
                        &params.pointee.coded_side_data,
                        &params.pointee.nb_coded_side_data,
                        AV_PKT_DATA_DOVI_CONF,
                        dovi,
                        dovi_size,
                        0
                    )
                }

            default:
                // Shouldn't get here
                logger.error(
                    "VideoDecoder: No AVCodecParameters in \(String(describing: self.formatDescription), privacy: .public))"
                )
                throw MEError(.unsupportedFeature)
            }
            params.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            params.pointee.codec_id = codecID
            params.pointee.codec_tag = codecType.byteSwapped  // Supplied codecType is big endian
            params.pointee.width = formatDescription.dimensions.width
            params.pointee.height = formatDescription.dimensions.height
            if let depth = formatDescription.extensions[kCMFormatDescriptionExtension_Depth] as? NSNumber {
                params.pointee.bits_per_coded_sample = depth.int32Value
            }
            if let sar = formatDescription.extensions[kCMFormatDescriptionExtension_PixelAspectRatio] as? [CFString: NSNumber],
                let num = sar[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing],
                let den = sar[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing],
                num != den
            {
                params.pointee.sample_aspect_ratio = AVRational(num: num.int32Value, den: den.int32Value)
            }
            if let colorRange = formatDescription.extensions[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool,
                let colorRangeFFmpeg = CMToFFmpeg.colorRange[colorRange as CFBoolean]
            {
                params.pointee.color_range = colorRangeFFmpeg
            }
            if let colorPrimaries = formatDescription.extensions[kCMFormatDescriptionExtension_ColorPrimaries] as? String,
                let colorPrimariesFFmpeg = CMToFFmpeg.primaries[colorPrimaries as CFString]
            {
                params.pointee.color_primaries = colorPrimariesFFmpeg
            }
            if let colorTransfer = formatDescription.extensions[kCMFormatDescriptionExtension_TransferFunction] as? String,
                let colorTransferFFmpeg = CMToFFmpeg.transfer[colorTransfer as CFString]
            {
                params.pointee.color_trc = colorTransferFFmpeg
            }
            if let colorSpace = formatDescription.extensions[kCMFormatDescriptionExtension_YCbCrMatrix] as? String,
                let colorSpaceFFmpeg = CMToFFmpeg.matrix[colorSpace as CFString]
            {
                params.pointee.color_space = colorSpaceFFmpeg
            }
            if let chromaLocation = formatDescription.extensions[kCMFormatDescriptionExtension_ChromaLocationTopField] as? String,
                let chromaLocationFFmpeg = CMToFFmpeg.location[chromaLocation as CFString]
            {
                params.pointee.chroma_location = chromaLocationFFmpeg
            }
            logger.warning(
                "VideoDecoder: No AVCodecParameters in \(String(describing: self.formatDescription), privacy: .public))"
            )
        } else {
            logger.error("VideoDecoder: No AVCodecParameters in \(String(describing: self.formatDescription), privacy: .public))")
            throw MEError(.unsupportedFeature)
        }

        // Set up decode context

        guard let codec = avcodec_find_decoder(params.pointee.codec_id) else {
            logger.error(
                "VideoDecoder: No decoder for codec \(String(cString:avcodec_get_name(self.params.pointee.codec_id)), privacy: .public)"
            )
            throw MEError(.unsupportedFeature)
        }

        dec_ctx = avcodec_alloc_context3(codec)
        if dec_ctx == nil {
            logger.error(
                "VideoDecoder: Can't create decoder context for codec \(String(cString:avcodec_get_name(self.params.pointee.codec_id)), privacy: .public)"
            )
            throw MEError(.unsupportedFeature)
        }

        dec_ctx!.pointee.thread_type = FF_THREAD_SLICE  // Prefer slice threading to reduce delay
        var len = MemoryLayout.size(ofValue: dec_ctx!.pointee.thread_count)
        // Get number of *performance* cores /usr/include/sys/sysctl.h
        if sysctlbyname("hw.perflevel0.logicalcpu", &dec_ctx!.pointee.thread_count, &len, nil, 0) != 0 {
            dec_ctx!.pointee.thread_count = 0  // auto
        }

        var ret = avcodec_parameters_to_context(dec_ctx, params)
        if ret < 0 {
            let error = AVERROR(errorCode: ret)
            logger.error(
                "VideDecoder: Can't set decoder parameters for codec \(String(cString:avcodec_get_name(self.params.pointee.codec_id)), privacy: .public): \(error.localizedDescription)"
            )
            throw MEError(.unsupportedFeature)
        }
        ret = avcodec_open2(dec_ctx, codec, nil)
        if ret < 0 {
            let error = AVERROR(errorCode: ret)
            logger.error(
                "VideoDecoder: Can't open codec \(String(cString:avcodec_get_name(self.params.pointee.codec_id)), privacy: .public): \(error.localizedDescription)"
            )
            throw MEError(.unsupportedFeature)
        }

        // Reconstruct QuickTime palette from VerbatimSampleDescription when available (but not for FLIC where the palette is in-stream).
        if dec_ctx!.pointee.pix_fmt == AV_PIX_FMT_PAL8 && params.pointee.codec_id != AV_CODEC_ID_FLIC {
            qtPalette = VideoDecoder.makeQuickTimePalette(formatDescription: formatDescription)
            guard qtPalette != nil else {
                // We don't have the palette so pointless to decode
                logger.error(
                    "VideoDecoder: Unsupported depth: \(self.params.pointee.bits_per_coded_sample) in \(String(describing: self.formatDescription), privacy: .public))"
                )
                throw MEError(.unsupportedFeature)
            }
        }

        let pix_fmt_name = av_get_pix_fmt_name(dec_ctx!.pointee.pix_fmt)
        let color_space_name = av_color_space_name(dec_ctx!.pointee.colorspace)
        logger.log(
            "VideoDecoder: Decoding \(self.dec_ctx!.pointee.width)x\(self.dec_ctx!.pointee.height), \(pix_fmt_name != nil ? String(cString: pix_fmt_name!) : "unknown", privacy: .public) \(color_space_name != nil ? String(cString: color_space_name!) : "unknown", privacy: .public), B frames:\(self.dec_ctx!.pointee.has_b_frames) Delay:\(self.dec_ctx!.pointee.delay), with \(self.dec_ctx!.pointee.active_thread_type == FF_THREAD_FRAME ? "frame" : (self.dec_ctx!.pointee.active_thread_type == FF_THREAD_SLICE ? "slice" : "no"), privacy: .public) threading \(self.dec_ctx!.pointee.thread_count) threads"
        )
    }

    deinit {
        if dec_ctx != nil { avcodec_free_context(&dec_ctx) }
        if sws_ctx != nil { sws_freeContext(sws_ctx) }
        if sink_ctx != nil { avfilter_free(sink_ctx) }
        if src_ctx != nil { avfilter_free(src_ctx) }
        if filterGraph != nil { avfilter_graph_free(&filterGraph) }
        vImageFreeScaleBuffers()
    }

    // MARK: - Primary business of this codec

    //
    // Observed behaviour / assumptions:
    // - The MEVideoDecoder API assumes that over time number of input sampleBuffers == number of output CVImageBuffers.
    // - After the first sampleBuffer, AVFoundation will call decodeFrame with samples/packets in decodeTimeStamp order, and in
    //   one of two modes:- Either a batch of ~850ms worth of packets, or one packet at a time. AVFoundation may start in one
    //   mode and switch to the other. Trying to be power efficient?
    // - Before issuing a seek AVFoundation will pause sending sampleBuffers until all outstanding requests are completed
    //   (i.e. inFlight must be drained).
    // - The first sampleBuffer after a seek will be marked with kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding and
    //   maybe kCMSampleAttachmentKey_DisplayImmediately. If DisplayImmediately is set AVFoundation won't call decodeFrame again
    //   'til we return a pixelBuffer.
    // - Initially these sampleBuffers may be marked as discardable until AVFoundation reaches the desired seek point.
    // - The first non-discardable sampleBuffer after one or more discardable sampleBuffers must return a pixelBuffer.
    // - There are two ways of indicating that a sampleBuffer should be discarded - MEDecodeFrameOptions.doNotOutputFrame and
    //   kCMSampleAttachmentKey_DoNotDisplay. Mostly they agree, but sometimes .doNotOutputFrame==false while
    //   kCMSampleAttachmentKey_DoNotDisplay==true. We use MEDecodeFrameOptions.doNotOutputFrame.
    // - FFmpeg emits frames in PTS order. When the stream contains B frames we need to match up the emitted frame's
    //   best_effort_timestamp PTS value with the completionHandler associated with the input sampleBuffer that had the
    //   corresponding presentationTimeStamp (stored in inFlight).
    //

    func decodeFrame(
        from sampleBuffer: CMSampleBuffer,
        options: MEDecodeFrameOptions,
        completionHandler: @escaping @Sendable (CVImageBuffer?, MEDecodeFrameStatus, (any Error)?) -> Void
    ) {
        if TRACE_VIDEODECODER {
            let now = DispatchTime.now()
            let delay: UInt64 = (now.uptimeNanoseconds - lastPacketTime.uptimeNanoseconds) / 1_000_000
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as NSArray?
            let attachment = attachments?.firstObject as? NSDictionary ?? [:]
            logger.debug(
                "VideoDecoder decodeFrame <- dts:\(sampleBuffer.decodeTimeStamp, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp, privacy: .public) dur:\(sampleBuffer.duration, privacy: .public) index:\(attachment["QLVideoIndex" as CFString] as? Int64 ?? -1) flags:\((attachment[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false ? "_" : "K", privacy: .public)\(options.doNotOutputFrame ? "D" : "_", privacy: .public)_ \(sampleBuffer.attachments[.resetDecoderBeforeDecoding]?.value as? Bool ?? false ? "Reset" : "", privacy: .public) \((sampleBuffer.attachments[.resumeOutput]?.value as? Int ?? 0 > 0) ? "Resume" : "", privacy: .public) \(sampleBuffer.attachments[.drainAfterDecoding]?.value as? Bool ?? false ? "Drain" : "", privacy: .public) \((attachment[kCMSampleAttachmentKey_DisplayImmediately] as? Bool) ?? false ? "Immediate" : "", privacy: .public) \((attachment[kCMSampleAttachmentKey_DoNotDisplay] as? Bool) ?? false ? "DoNotDisplay" : "", privacy: .public) \(delay)ms"
            )
            lastPacketTime = now
        }

        assert(sampleBuffer.numSamples == 1, "Unexpected \(sampleBuffer.numSamples) samples")
        assert(sampleBuffer.decodeTimeStamp.isNumeric, "Non-numeric dts:\(sampleBuffer.decodeTimeStamp)")
        assert(sampleBuffer.presentationTimeStamp.isNumeric, "Non-numeric pts:\(sampleBuffer.presentationTimeStamp)")
        assert(sampleBuffer.duration.isNumeric && sampleBuffer.duration.value > 0, "Non-numeric duration:\(sampleBuffer.duration)")
        assert(
            sampleBuffer.decodeTimeStamp.timescale == sampleBuffer.duration.timescale,
            "Mismatched timescales dts:\(sampleBuffer.decodeTimeStamp) duration:\(sampleBuffer.duration)"
        )

        // Input samples/packets are already serialised on VTRemoteDecoderInstanceXPC's "vtdecoder-async-handler-queue-NNN",
        // but since we don't have a reference to that queue we use our own DispatchQueue to handle serialisation between
        // calls to decodeFrame and watchdog timeouts
        decoderQueue.async { [weak self] in
            guard let self else { return completionHandler(nil, .frameDropped, MEError(.internalFailure)) }

            // Cancel any pending watchdog
            watchdog?.cancel()
            watchdog = nil

            // Discontinuous seek
            if sampleBuffer.attachments[.resetDecoderBeforeDecoding]?.value as? Bool ?? false
                || baselineTime == DispatchTime(uptimeNanoseconds: 0)  // decoder (re)initted without a Reset
            {
                // Rebase watchdog
                baselineTime = DispatchTime.now()
                baselineDTS = sampleBuffer.decodeTimeStamp

                // Cancel everything
                assert(inFlight.count == 0, "Discontinuous seek with pending requests inFlight=\(self.inFlight.count)")
                while let req = self.inFlight.popFirst() { req.value(nil, .frameDropped, MEError(.parsingFailure)) }
                avcodec_flush_buffers(dec_ctx)  // Flush codec
                nativeHEVC = nil
                triedNativeHEVC = false
            }

            if !triedNativeHEVC {
                triedNativeHEVC = true
                if self.codecType == 0x6865_7631, formatDescription.dimensions.width >= 7680 {
                    nativeHEVC = NativeHEVCDecoder(firstSample: sampleBuffer, inputFormat: formatDescription, manager: manager)
                    if nativeHEVC != nil { pixelBufferKey = nil }
                }
            }
            if let nativeHEVC {
                return nativeHEVC.decode(sampleBuffer, discard: options.doNotOutputFrame, completion: completionHandler)
            }

            // Queue completionHandler for this item
            inFlight[sampleBuffer.presentationTimeStamp.value] = completionHandler

            // Decode
            decodeOne(sampleBuffer: sampleBuffer, options: options)

            // Ensure that the decode pipeline is drained if it becomes stalled pending a seek
            if sampleBuffer.attachments[.drainAfterDecoding]?.value as? Bool ?? false {  // Sadly this is never set in practice
                while let req = self.inFlight.popFirst() { req.value(nil, .frameDropped, nil) }
            } else if inFlight.count > 0 {
                let timer = DispatchSource.makeTimerSource(queue: decoderQueue)  // have to re-create since we can't re-use after .cancel
                timer.setEventHandler(handler: { [weak self] in
                    guard let self else { return }
                    if TRACE_VIDEODECODER { logger.debug("VideoDecoder draining \(inFlight.count) frames: \(inFlight.keys)") }
                    while let req = self.inFlight.popFirst() { req.value(nil, .frameDropped, nil) }
                })
                let durationMS = Int(sampleBuffer.duration.seconds * 1000.0)
                let offsetMS: Int = Int(CMTimeSubtract(sampleBuffer.decodeTimeStamp, baselineDTS).seconds * 1000.0)
                let expected = max(
                    DispatchTime.now(),  // Don't set in the past if decode is not keeping up
                    baselineTime.advanced(by: .milliseconds(offsetMS))
                )
                timer.schedule(deadline: expected.advanced(by: .milliseconds(5 * durationMS)), leeway: .milliseconds(durationMS))
                timer.resume()
                watchdog = timer
            }
        }

    }

    // MARK: - Decode one packet

    private func decodeOne(
        sampleBuffer: CMSampleBuffer,
        options: MEDecodeFrameOptions,
    ) {
        assert(inFlight[sampleBuffer.presentationTimeStamp.value] != nil, "VideoDecoder decodeFrame: Overrun")
        guard let blockBuffer = sampleBuffer.dataBuffer, blockBuffer.isEmpty == false, blockBuffer.isContiguous else {
            logger.error(
                "VideoDecoder at dts:\(sampleBuffer.decodeTimeStamp, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp, privacy: .public) dur:\(sampleBuffer.duration, privacy: .public) decodeFrame: Supplied sample data is not contiguous"
            )
            let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, MEError(.invalidParameter))
        }
        var totalLength: Int = 0
        var data: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &data
        )
        guard status == kCMBlockBufferNoErr else {
            logger.error(
                "VideoDecoder at dts:\(sampleBuffer.decodeTimeStamp, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp, privacy: .public) dur:\(sampleBuffer.duration, privacy: .public) decodeFrame: Failed to get sample data:  \(status)"
            )
            let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, MEError(.invalidParameter))
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as NSArray?
        let attachment = attachments?.firstObject as? NSDictionary ?? [:]

        // Populate an AVPacket with the sample buffer's data

        var pkt = av_packet_alloc()
        guard pkt != nil else {
            let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, MEError(.allocationFailure))
        }
        pkt!.pointee.data = UnsafeMutableRawPointer(data!).assumingMemoryBound(to: UInt8.self)
        pkt!.pointee.size = Int32(totalLength)
        pkt!.pointee.time_base = AVRational(num: 1, den: Int32(sampleBuffer.decodeTimeStamp.timescale))
        pkt!.pointee.dts = sampleBuffer.decodeTimeStamp.value
        pkt!.pointee.pts = sampleBuffer.presentationTimeStamp.value
        pkt!.pointee.duration = sampleBuffer.duration.value
        let notSync = (attachment[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        pkt!.pointee.flags = (!notSync ? AV_PKT_FLAG_KEY : 0) | (options.doNotOutputFrame ? AV_PKT_FLAG_DISCARD : 0)
        var nb_sd: Int32 = 0
        while true {
            guard let importedSideData = attachment["SideData\(nb_sd)" as CFString] as? Data else { break }
            let importedSideDataType = attachment["SideData\(nb_sd)Type" as CFString] as! CFNumber
            let sideData = av_malloc(importedSideData.count)!
            importedSideData.withUnsafeBytes { src in
                let base = src.baseAddress!
                memcpy(sideData, base, importedSideData.count)
            }
            guard
                av_packet_side_data_add(
                    &pkt!.pointee.side_data,
                    &nb_sd,  // will be incremented
                    AVPacketSideDataType((importedSideDataType) as! UInt32),
                    sideData,
                    importedSideData.count,
                    0
                ) != nil
            else { break }
        }
        pkt!.pointee.side_data_elems = nb_sd

        // If demuxing via CoreMedia omitted palette side data, inject one reconstructed from stsd/ctab.
        if let palette = qtPalette, av_packet_get_side_data(pkt, AV_PKT_DATA_PALETTE, nil) == nil,
            let sideData = av_packet_new_side_data(pkt, AV_PKT_DATA_PALETTE, palette.count)
        {
            palette.copyBytes(to: UnsafeMutableRawBufferPointer(start: sideData, count: palette.count))
        }

        // Decode
        let ret = avcodec_send_packet(dec_ctx, pkt)
        av_packet_free(&pkt)  // Free regardless of result since we don't need this any more - actual data lives in CMBlockBuffer
        if ret < 0 {
            let error = AVERROR(errorCode: ret, context: "avcodec_send_packet")
            logger.error(
                "VideoDecoder decodeFrame at dts:\(sampleBuffer.decodeTimeStamp, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp, privacy: .public): \(error.errorDescription, privacy: .public)"
            )
            let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
            return completionHandler(nil, .frameDropped, options.doNotOutputFrame ? nil : MEError(.parsingFailure))
        }

        // Drain any frames the codec is ready to emit
        var displayNextFrame = (attachment[kCMSampleAttachmentKey_DisplayImmediately] as? Bool) ?? false
        while true {
            var frame = av_frame_alloc()
            let ret = avcodec_receive_frame(dec_ctx, frame)
            if ret == AVERROR_EAGAIN {
                av_frame_free(&frame)
                if options.doNotOutputFrame {
                    // Discarded packets won't produce anything from avcodec_receive_frame (but it appears we still have to call it).
                    if TRACE_VIDEODECODER {
                        logger.debug(
                            "VideoDecoder decodeFrame -> dts:\(sampleBuffer.decodeTimeStamp.value, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp.value, privacy: .public) discarded"
                        )
                    }
                    let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
                    return completionHandler(nil, .frameDropped, nil)
                } else if displayNextFrame {
                    // AVFoundation won't send any more input until the first non-discarded sampleBuffer after a seek produces output. So we have to return something.
                    let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value)!
                    do {
                        if TRACE_VIDEODECODER {
                            logger.debug(
                                "VideoDecoder decodeFrame -> dts:\(sampleBuffer.decodeTimeStamp.value, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp.value, privacy: .public) dummy"
                            )
                        }
                        if pixelBufferKey == nil {
                            // We've never seen an output frame.
                            pixelBufferKey = PixelBufferCacheKey(dec_ctx: dec_ctx!)  // best effort, may be updated later on a real frame
                            pixelBufferConfig = makePixelBufferConfig()
                            manager.pixelBufferAttributes = pixelBufferConfig!.pixelBufferAttributes
                        }
                        let pixelBuffer = try manager.makePixelBuffer()
                        pixelBuffer.fillWithBlack()  // otherwise green which is very noticeable
                        completionHandler(pixelBuffer, .frameDropped, nil)
                    } catch {
                        completionHandler(nil, .frameDropped, MEError(.allocationFailure))
                    }
                    // drop any other pending to prevent a stall and timeout
                    while let req = self.inFlight.popFirst() {
                        if TRACE_VIDEODECODER {
                            logger.debug("VideoDecoder decodeFrame -> pts:\(req.key) discarded")
                        }
                        req.value(nil, .frameDropped, nil)
                    }
                    return
                }
                break
            }
            guard ret == 0 else {
                av_frame_free(&frame)
                let error = AVERROR(errorCode: ret, context: "avcodec_receive_frame")
                guard let completionHandler = inFlight.removeValue(forKey: sampleBuffer.presentationTimeStamp.value) else {
                    logger.error(
                        "VideoDecoder decodeFrame -> dts:\(sampleBuffer.decodeTimeStamp.value, privacy: .public) pts:\(sampleBuffer.presentationTimeStamp.value, privacy: .public): \(error.errorDescription, privacy: .public) dropped"
                    )
                    return
                }
                return completionHandler(nil, .frameDropped, MEError(.parsingFailure))
            }
            displayNextFrame = false

            // Complete this frame using the target PTS. best_effort_timestamp is more reliable than pts for older formats e.g. SVQ3 & XVID
            guard let completionHandler = inFlight.removeValue(forKey: frame!.pointee.best_effort_timestamp) else {
                // We don't expect to recieve a frame for which we haven't previously seen exacty one packet with matching PTS
                logger.warning(
                    "VideoDecoder decodeFrame -> dts:\(frame!.pointee.pkt_dts) pts:\(frame!.pointee.pts) best:\(frame!.pointee.best_effort_timestamp) dropped"
                )
                break
            }
            do {
                let pixelBuffer = try convertFrame(&frame!)
                if TRACE_VIDEODECODER {
                    logger.debug(
                        "VideoDecoder decodeFrame -> dts:\(frame!.pointee.pkt_dts) pts:\(frame!.pointee.pts) best:\(frame!.pointee.best_effort_timestamp)"
                    )
                }
                completionHandler(pixelBuffer, [], nil)
            } catch {
                logger.error(
                    "VideoDecoder decodeFrame -> dts:\(frame!.pointee.pkt_dts) pts:\(frame!.pointee.pts) best:\(frame!.pointee.best_effort_timestamp): \(error.localizedDescription)"
                )
                completionHandler(nil, [], MEError(.internalFailure))
            }
            av_frame_free(&frame)
        }
    }

    // MARK: - Frame conversion

    private func convertFrame(_ frame: inout UnsafeMutablePointer<AVFrame>) throws -> CVPixelBuffer {
        // Fix up color info on the decoded frame
        VideoDecoder.fixupColors(frame: frame)

        let dts = frame.pointee.pkt_dts
        let pts = frame.pointee.pts
        var pixelBuffer: CVPixelBuffer
        do {
            // Only update manager.pixelBufferAttributes if frame properties have changed since the last frame
            let newKey = PixelBufferCacheKey(frame: frame)
            if newKey != pixelBufferKey {
                pixelBufferKey = newKey
                pixelBufferConfig = makePixelBufferConfig()
                manager.pixelBufferAttributes = pixelBufferConfig!.pixelBufferAttributes
            }
            pixelBuffer = try manager.makePixelBuffer()
        } catch {
            logger.error(
                "VideoDecoder at dts:\(dts, privacy: .public) pts:\(pts, privacy: .public) decodeFrame: Failed to obtain a pixel buffer: \(error.localizedDescription, privacy: .public)"
            )
            throw error
        }

        // HDR passthrough: shift and interleave into biplanar pixel buffer
        if pixelBufferConfig!.isHDR {
            if let error = hdrConvertToBiPlanar(frame: frame, pixelBuffer: pixelBuffer) {
                logger.error(
                    "VideoDecoder at dts:\(dts, privacy: .public) pts:\(pts, privacy: .public) decodeFrame: HDR conversion failed: \(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
            return pixelBuffer
        }

        // can we use macOS's accelerated conversions?
        if let error = vImageConvertToBGRA(frame: &frame.pointee, pixelBuffer: &pixelBuffer) {
            if error.errorCode != kvImageUnsupportedConversion {
                logger.error(
                    "VideoDecoder at dts:\(dts, privacy: .public) pts:\(pts, privacy: .public) decodeFrame: vImage conversion failed: \(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        } else {
            return pixelBuffer
        }

        if let error = RGBConvertToBGRA(frame: &frame.pointee, pixelBuffer: &pixelBuffer) {
            if error.errorCode != kCVReturnUnsupported {
                logger.error(
                    "VideoDecoder at dts:\(dts, privacy: .public) pts:\(pts, privacy: .public) decodeFrame: RGB conversion failed: \(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        } else {
            return pixelBuffer
        }

        // Fall back to zscale conversion. Should work for pretty-much any source format.
        var error = zscaleConvertToGBRP(frame: &frame, pixelBuffer: &pixelBuffer)
        if error == nil {
            error = vImageCopyToBGRA(frame: &frame.pointee, pixelBuffer: &pixelBuffer)
        }
        guard error == nil else {
            logger.error(
                "VideoDecoder at dts:\(dts, privacy: .public) pts:\(pts, privacy: .public) decodeFrame: zScale conversion failed: \(error!.localizedDescription, privacy: .public)"
            )
            throw error!
        }
        return pixelBuffer
    }

    // Infer color info from the decoded frame. Make educated guesses for unspecified values.
    // Mutates the frame's color_primaries, color_trc and colorspace fields in place.
    class func fixupColors(frame: UnsafeMutablePointer<AVFrame>) {

        // RGB space. Set color info in case we somehow end up on the zscale path.
        if frame.pointee.colorspace == AVCOL_SPC_RGB {
            frame.pointee.color_range = AVCOL_RANGE_JPEG
            frame.pointee.color_primaries = AVCOL_PRI_BT709
            frame.pointee.color_trc = AVCOL_TRC_IEC61966_2_1
            return
        }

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

    // Cached pixel buffer configuration. Covers both HDR biplanar and SDR BGRA paths.
    // Includes the fully-built pixelBufferAttributes dictionary for MEVideoDecoderPixelBufferManager.
    struct PixelBufferConfig {
        let pixelBufferAttributes: [String: Any]
        // HDR conversion parameters. nil for SDR frames.
        let bitDepth: UInt32
        let uvShiftX: UInt32  // 0=n/a,444, 1=422,420
        let uvShiftY: UInt32  // 0=n/a,444,422, 1=420
        var isHDR: Bool { bitDepth > 8 }
    }

    // Lightweight key capturing the frame and display properties that affect PixelBufferConfig / CVPixelBuffer attributes.
    // The frame's color fields must already be fixed up by fixupColors() before calling this.
    // Compared each frame to decide whether to rebuild the config or reuse the cached one.
    // In practice this almost always matches because resolution and color properties are
    // uniform within a stream, and FFmpeg propagates the same static MDM/CLL metadata onto every frame.
    struct PixelBufferCacheKey: Equatable {
        let width: Int32
        let height: Int32
        let sar_num: Int32
        let sar_den: Int32
        let format: Int32
        let colorTrc: AVColorTransferCharacteristic
        let colorPrimaries: AVColorPrimaries
        let colorspace: AVColorSpace
        let colorRange: AVColorRange
        let chromaLocation: AVChromaLocation
        let mdmBytes: Data?  // 88 bytes raw AVMasteringDisplayMetadata, or nil
        let cllBytes: Data?  // 8 bytes raw AVContentLightMetadata, or nil
        let aveBytes: Data?  // 24 bytes raw AVAmbientViewingEnvironment, or nil

        init(frame: UnsafePointer<AVFrame>) {
            self.width = frame.pointee.width
            self.height = frame.pointee.height
            self.sar_num = frame.pointee.sample_aspect_ratio.num
            self.sar_den = frame.pointee.sample_aspect_ratio.den
            self.format = frame.pointee.format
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
            self.format = dec_ctx.pointee.pix_fmt.rawValue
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

    }

    // Build PixelBufferConfig from the PixelBufferCacheKey.
    // Handles both HDR biplanar and SDR BGRA paths.
    // The returned config includes the fully-built pixelBufferAttributes dictionary
    // suitable for assigning directly to MEVideoDecoderPixelBufferManager.
    func makePixelBufferConfig() -> PixelBufferConfig {
        let pixelBufferKey = pixelBufferKey!
        var width = Int(pixelBufferKey.width)
        let height = Int(pixelBufferKey.height)

        let config =
            hdrPixelBufferConfig()
            ?? {  // SDR path
                // Adjust destination width for anamorphic so vImage/zscale will scale into the CVPixelBuffer.
                if pixelBufferKey.sar_num != 0 && (pixelBufferKey.sar_num != 1 || pixelBufferKey.sar_den != 1) {
                    width = Int(
                        av_rescale_rnd(
                            Int64(width),
                            Int64(pixelBufferKey.sar_num),
                            Int64(pixelBufferKey.sar_den),
                            AV_ROUND_NEAR_INF
                        )
                    )
                }
                return PixelBufferConfig(
                    pixelBufferAttributes: [
                        kCVPixelBufferWidthKey as String: width as CFNumber,
                        kCVPixelBufferHeightKey as String: height as CFNumber,
                        kCVPixelBufferBytesPerRowAlignmentKey as String: 64 as CFNumber,
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                        kCVPixelBufferMetalCompatibilityKey as String: kCFBooleanTrue as CFBoolean,
                        kCVBufferPropagatedAttachmentsKey as String: [
                            kCVImageBufferColorPrimariesKey as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
                            kCVImageBufferTransferFunctionKey as String: kCVImageBufferTransferFunction_sRGB,
                            kCVImageBufferYCbCrMatrixKey as String: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                        ],
                    ],
                    bitDepth: 8,
                    uvShiftX: 0,
                    uvShiftY: 0
                )
            }()
        return config
    }
}

// MARK: - Native HEVC decoding

private final class NativeHEVCDecoder {
    private let format: CMVideoFormatDescription
    private let session: VTDecompressionSession
    private let manager: MEVideoDecoderPixelBufferManager
    private let configuration: [UInt8: Data]

    init?(firstSample: CMSampleBuffer, inputFormat: CMVideoFormatDescription, manager: MEVideoDecoderPixelBufferManager) {
        guard
            let atoms = inputFormat.extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [CFString: Data],
            let record = atoms["hvcC" as CFString], record.count >= 23
        else {
            logger.log("Native HEVC configuration unavailable in input")
            return nil
        }
        guard record[21] & 3 == 3, record[17] & 7 == 0, record[18] & 7 == 0, record[22] == 0 else {
            logger.log("Native HEVC configuration outside 8-bit, length-4, empty hvcC test path")
            return nil
        }
        guard let block = firstSample.dataBuffer, let units = Self.nalUnits(block) else {
            logger.log("Native HEVC could not parse first sample")
            return nil
        }
        let parameters = Self.parameterSets(block, units)
        guard let vps = parameters[32], let sps = parameters[33], let pps = parameters[34] else {
            logger.log("Native HEVC first sample parameter types: \(String(describing: parameters.keys.sorted()), privacy: .public)")
            return nil
        }
        var description: CMFormatDescription?
        let status = vps.withUnsafeBytes { vpsBytes in
            sps.withUnsafeBytes { spsBytes in
                pps.withUnsafeBytes { ppsBytes in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: 3,
                        parameterSetPointers: [vpsBytes, spsBytes, ppsBytes].map { $0.bindMemory(to: UInt8.self).baseAddress! },
                        parameterSetSizes: [vps.count, sps.count, pps.count],
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description
                    )
                }
            }
        }
        guard status == noErr, let description, description.mediaSubType.rawValue == kCMVideoCodecType_HEVC else {
            logger.error("Native HEVC configuration failed: \(status, privacy: .public)")
            return nil
        }
        var decoder: VTDecompressionSession?
        let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        logger.notice("Native HEVC requesting a nested VideoToolbox session")
        // Keep the existing FFmpeg decoder when a hardware session cannot be opened.
        let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let result = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: specification,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: pixelFormat] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &decoder
        )
        guard result == noErr, let decoder else {
            logger.error("Native HEVC session creation failed: \(result, privacy: .public)")
            return nil
        }
        var accelerated: CFTypeRef?
        _ = VTSessionCopyProperty(
            decoder, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: nil, valueOut: &accelerated
        )
        logger.log("Native HEVC session created, hardware decode: \(accelerated as? Bool ?? false, privacy: .public)")
        _ = VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        configuration = parameters
        format = description
        session = decoder
        self.manager = manager
        manager.pixelBufferAttributes = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: Int(description.dimensions.width),
            kCVPixelBufferHeightKey as String: Int(description.dimensions.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    deinit {
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
    }

    func decode(
        _ sample: CMSampleBuffer, discard: Bool,
        completion: @escaping @Sendable (CVImageBuffer?, MEDecodeFrameStatus, (any Error)?) -> Void
    ) {
        guard let input = nativeSample(sample) else {
            return completion(nil, .frameDropped, MEError(.parsingFailure))
        }
        // Submit frames without temporal processing. The client handles presentation order.
        var flags: VTDecodeFrameFlags = ._EnableAsynchronousDecompression
        if discard { flags.insert(._DoNotOutputFrame) }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: input, flags: flags, infoFlagsOut: nil
        ) { [manager] status, _, image, _, _ in
            guard status == noErr else {
                logger.error("Native HEVC decode failed: \(status, privacy: .public)")
                return completion(nil, .frameDropped, discard ? nil : MEError(.parsingFailure))
            }
            guard !discard, let image else {
                return completion(nil, .frameDropped, nil)
            }
            do {
                let target = try manager.makePixelBuffer()
                guard Self.copy(image, to: target) else {
                    return completion(nil, .frameDropped, MEError(.internalFailure))
                }
                completion(target, [], nil)
            } catch {
                logger.error("Native HEVC pixel buffer allocation failed: \(error.localizedDescription, privacy: .public)")
                completion(nil, .frameDropped, MEError(.allocationFailure))
            }
        }
        // When submission fails, VideoToolbox does not run the output handler.
        if status != noErr {
            logger.error("Native HEVC submission failed: \(status, privacy: .public)")
            return completion(nil, .frameDropped, discard ? nil : MEError(.parsingFailure))
        }
    }

    private struct NALUnit {
        let range: Range<Int>
        let type: UInt8
    }

    private static func nalUnits(_ block: CMBlockBuffer) -> [NALUnit]? {
        var data: UnsafeMutablePointer<Int8>?
        var length = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &data) == noErr,
              let data, block.isContiguous
        else { return nil }
        let bytes = UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        var units = [NALUnit]()
        while offset < length {
            guard length - offset >= 6 else { return nil }
            let size = Int(UInt32(bigEndian: UnsafeRawPointer(bytes + offset).loadUnaligned(as: UInt32.self)))
            guard size >= 2, size <= length - offset - 4 else { return nil }
            let end = offset + 4 + size
            units.append(NALUnit(range: offset..<end, type: (bytes[offset + 4] >> 1) & 63))
            offset = end
        }
        return units
    }

    private static func parameterSets(_ block: CMBlockBuffer, _ units: [NALUnit]) -> [UInt8: Data] {
        var sets = [UInt8: Data]()
        for unit in units where (32...34).contains(unit.type) {
            let size = unit.range.count - 4
            guard size <= UInt16.max else { return [:] }
            var parameter = Data(count: size)
            guard parameter.withUnsafeMutableBytes({
                CMBlockBufferCopyDataBytes(block, atOffset: unit.range.lowerBound + 4, dataLength: size, destination: $0.baseAddress!)
            }) == noErr else { return [:] }
            if let previous = sets[unit.type], previous != parameter { return [:] }
            sets[unit.type] = parameter
        }
        return sets
    }

    private func nativeSample(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let block = sample.dataBuffer, let units = Self.nalUnits(block) else { return nil }
        let content: CMBlockBuffer
        if units.contains(where: { (32...34).contains($0.type) }) {
            let sets = Self.parameterSets(block, units)
            guard !sets.isEmpty, sets.allSatisfy({ configuration[$0.key] == $0.value }) else { return nil }
            let pictures = units.filter { !(32...34).contains($0.type) }
            var filtered: CMBlockBuffer?
            guard CMBlockBufferCreateEmpty(allocator: nil, capacity: UInt32(pictures.count), flags: 0, blockBufferOut: &filtered) == noErr,
                  let filtered
            else { return nil }
            for unit in pictures {
                guard CMBlockBufferAppendBufferReference(filtered, targetBBuf: block, offsetToData: unit.range.lowerBound,
                                                         dataLength: unit.range.count, flags: 0) == noErr
                else { return nil }
            }
            content = filtered
        } else {
            content = block
        }
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                        decodeTimeStamp: sample.decodeTimeStamp)
        var size = CMBlockBufferGetDataLength(content)
        var native: CMSampleBuffer?
        guard size > 0,
              CMSampleBufferCreateReady(
                  allocator: nil, dataBuffer: content, formatDescription: format, sampleCount: 1,
                  sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &native
              ) == noErr
        else { return nil }
        return native
    }

    private static func copy(_ source: CVPixelBuffer, to target: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(target),
              CVPixelBufferGetPlaneCount(source) == 2, CVPixelBufferGetPlaneCount(target) == 2,
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess
        else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        for plane in 0..<2 {
            guard let input = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                  let output = CVPixelBufferGetBaseAddressOfPlane(target, plane)
            else { return false }
            let rows = CVPixelBufferGetHeightOfPlane(source, plane)
            let width = CVPixelBufferGetWidthOfPlane(source, plane)
            let rowBytes = width * (plane == 0 ? 1 : 2)
            let inputStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let outputStride = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            guard rows == CVPixelBufferGetHeightOfPlane(target, plane), width == CVPixelBufferGetWidthOfPlane(target, plane),
                  rowBytes <= inputStride, rowBytes <= outputStride
            else { return false }
            if inputStride == outputStride {
                memcpy(output, input, rows * inputStride)
            } else {
                for row in 0..<rows {
                    memcpy(output + row * outputStride, input + row * inputStride, rowBytes)
                }
            }
        }
        CVBufferPropagateAttachments(source, target)
        return true
    }
}

// MARK: - Pixel buffer fill helper

extension CVPixelBuffer {
    func fillWithBlack() {
        if CVPixelBufferGetPixelFormatType(self) == kCVPixelFormatType_32BGRA {
            CVPixelBufferLockBaseAddress(self, [])
            defer { CVPixelBufferUnlockBaseAddress(self, []) }
            var buf = vImage_Buffer(
                data: CVPixelBufferGetBaseAddress(self),
                height: vImagePixelCount(CVPixelBufferGetHeight(self)),
                width: vImagePixelCount(CVPixelBufferGetWidth(self)),
                rowBytes: CVPixelBufferGetBytesPerRow(self)
            )
            vImageBufferFill_ARGB8888(&buf, [0, 0, 0, 0xff], vImage_Flags(kvImageNoFlags))
            return
        }

        let yBlack10: UInt16 =
            [
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
            ].contains(CVPixelBufferGetPixelFormatType(self)) ? 0 : UInt16(64 << 6)  // left-justified 10-bit in 16 bits
        let uvNeutral10: UInt16 = UInt16(512 << 6)

        let yWidth = CVPixelBufferGetWidthOfPlane(self, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(self, 0)
        let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(self, 0)

        let uvWidth = CVPixelBufferGetWidthOfPlane(self, 1)  // number of Cb samples per row
        let uvHeight = CVPixelBufferGetHeightOfPlane(self, 1)
        let uvRowBytes = CVPixelBufferGetBytesPerRowOfPlane(self, 1)

        let status = CVPixelBufferLockBaseAddress(self, [])
        guard status == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(self, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(self, 0) {
            let dst = yBase.assumingMemoryBound(to: UInt16.self)
            y_fill_u16(dst, Int32(yWidth), Int32(yHeight), Int32(yRowBytes / 2), yBlack10)
        }

        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(self, 1) {
            let dst = uvBase.assumingMemoryBound(to: UInt16.self)
            uv_fill_interleaved_u16(dst, Int32(uvWidth), Int32(uvHeight), Int32(uvRowBytes / 2), uvNeutral10, uvNeutral10)
        }
    }
}
