//
//  videodecoder-hdr.swift
//  QLVideo
//
//  HDR passthrough: convert planar YUV 10/12/16-bit frames to biplanar P010 CVPixelBuffers
//  with HDR metadata attachments, letting macOS handle display-adaptive tone mapping.
//

import CoreMedia
import CoreVideo
import Foundation
import MediaExtension

extension VideoDecoder {

    // Planar YUV formats supported by hdrConvertToBiPlanar for HDR passthrough.
    // All input formats are converted to 10-bit biplanar for macOS display pipeline.
    static let hdrFormats: Set<Int32> = [
        AV_PIX_FMT_YUV420P9LE.rawValue,
        AV_PIX_FMT_YUV420P10LE.rawValue,
        AV_PIX_FMT_YUV420P12LE.rawValue,
        AV_PIX_FMT_YUV420P16LE.rawValue,
        AV_PIX_FMT_YUV422P9LE.rawValue,
        AV_PIX_FMT_YUV422P10LE.rawValue,
        AV_PIX_FMT_YUV422P12LE.rawValue,
        AV_PIX_FMT_YUV422P16LE.rawValue,
        AV_PIX_FMT_YUV444P9LE.rawValue,
        AV_PIX_FMT_YUV444P10LE.rawValue,
        AV_PIX_FMT_YUV444P12LE.rawValue,
        AV_PIX_FMT_YUV444P16LE.rawValue,
    ]

    // Convert a planar YUV 10/12/16-bit AVFrame to a biplanar 10-bit CVPixelBuffer.
    // Significant bits are left-justified in a 16-bit container (top 10 bits, bottom 6 bits zero).
    // Do this on the CPU since the source data is on the CPU, and the GPU will be busy doing color conversion and tonemapping
    func hdrConvertToBiPlanar(frame: UnsafePointer<AVFrame>, pixelBuffer: CVPixelBuffer) -> Error? {

        guard let config = pixelBufferConfig, config.isHDR else {
            return CVReturnError(errorCode: Int(kCVReturnUnsupported), context: "hdrConvertToBiPlanar")
        }

        let srcWidth = Int(frame.pointee.width)
        let srcHeight = Int(frame.pointee.height)
        let uvWidth = srcWidth >> config.uvShiftX
        let uvHeight = srcHeight >> config.uvShiftY

        let status = CVPixelBufferLockBaseAddress(pixelBuffer, [])
        guard status == kCVReturnSuccess else {
            return CVReturnError(errorCode: Int(status), context: "CVPixelBufferLockBaseAddress")
        }

        // Calculate the bit shift to convert source bit depth to P010's left-justified 10-bit layout.
        // P010: 10 significant bits in bits [15:6], bottom 6 bits zero.
        // Net shift = 16 - bitDepth (always left shift, or no shift for 16-bit).
        // Source 10-bit: value in bits [9:0]  -> shift left by 6
        // Source 12-bit: value in bits [11:0] -> shift left by 4 (loses 2 LSBs)
        // Source 16-bit: value in bits [15:0] -> no shift (loses 6 LSBs)
        let shift = 16 - Int(config.bitDepth)

        // -- Y plane: shift-copy from AVFrame plane 0 to CVPixelBuffer plane 0 --
        let srcYPtr = UnsafeMutableRawPointer(frame.pointee.data.0!).assumingMemoryBound(to: UInt16.self)
        let srcYStride = Int(frame.pointee.linesize.0) / MemoryLayout<UInt16>.size
        let dstYPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!.assumingMemoryBound(to: UInt16.self)
        let dstYStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) / MemoryLayout<UInt16>.size
        hdr_shift_copy(
            srcYPtr,
            dstYPtr,
            Int32(srcWidth),
            Int32(srcYStride),
            Int32(dstYStride),
            Int32(srcHeight),
            Int32(shift)
        )

        // -- CbCr plane: shift and interleave from AVFrame planes 1,2 to CVPixelBuffer plane 1 --
        let srcCbStride: Int =
            withUnsafePointer(to: frame.pointee.linesize) {
                $0.withMemoryRebound(to: Int32.self, capacity: 2) { Int($0[1]) }
            } / MemoryLayout<UInt16>.size
        let srcCrStride: Int =
            withUnsafePointer(to: frame.pointee.linesize) {
                $0.withMemoryRebound(to: Int32.self, capacity: 3) { Int($0[2]) }
            } / MemoryLayout<UInt16>.size
        let srcCbPtr = UnsafeMutableRawPointer(frame.pointee.data.1!).assumingMemoryBound(to: UInt16.self)
        let srcCrPtr = UnsafeMutableRawPointer(frame.pointee.data.2!).assumingMemoryBound(to: UInt16.self)
        let dstCbCrPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)!.assumingMemoryBound(to: UInt16.self)
        let dstCbCrStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) / MemoryLayout<UInt16>.size
        hdr_interleave_and_shift(
            srcCbPtr,
            srcCrPtr,
            dstCbCrPtr,
            Int32(uvWidth),
            Int32(srcCbStride),
            Int32(srcCrStride),
            Int32(dstCbCrStride),
            Int32(uvHeight),
            Int32(shift)
        )
        #if false
            logger.debug(
                "Input  #\(Int(frame.pointee.pts/1000)) y=\(frame.pointee.data.0!.withMemoryRebound(to: UInt16.self, capacity: 1) { $0.pointee }), u=\(frame.pointee.data.1!.withMemoryRebound(to: UInt16.self, capacity: 1) { $0.pointee }), v=\(frame.pointee.data.2!.withMemoryRebound(to: UInt16.self, capacity: 1) { $0.pointee })"
            )
            logger.debug(
                "Output #\(Int(frame.pointee.pts/1000)) y=\(dstYPtr[0]) Cb=\(dstCbCrPtr[0]) Cr=\(dstCbCrPtr[1])"
            )
        #endif

        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return nil
    }

}
