//
//  videodecoder-vt.swift
//  QLVideo
//

import CoreVideo
import MediaExtension

extension VideoDecoder {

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
