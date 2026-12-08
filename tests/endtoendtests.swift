//
//  endtoendtests.swift
//  QLVideo
//

import AVFoundation
import CoreVideo
import Foundation
import MediaExtension
import Testing

class EndToEndBenchmarkTests {

    let testdir: URL

    static let testfiles = [
        "formatBunny_svq1.mkv",
        "formatBunny_avc3.mp4",
        "formatBunny_hev1.mp4",
        "formatBunny_hev1_b.mp4",
        "formatBunny_vp9.mkv",
        "HDR VP9 The World in HDR.mkv",
        // "HDR Patterns_Of_Nature_HDR10-P8.1_HD_30_H265-2Mbps_DD+JOC-768Kbps.mkv",
        // "HDR AV1 Dolby Vision 10 Awaken Sample.mkv",
        // "HDR First_8K_Video_from_Space_-_Ultra_HD_VP9.webm",
    ]

    init() throws {
        let testdirName = try #require(ProcessInfo.processInfo.environment["TESTDIR"])  // Must be set in the XCTest plan
        testdir = URL(filePath: testdirName)
        try #require(testdir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory ?? false)
    }

    @Test("Saturation benchmark", .serialized, arguments: testfiles)
    func endToEndSaturationBenchmark(fileName: String) async throws {

        MTRegisterProfessionalVideoWorkflowFormatReaders()
        VTRegisterProfessionalVideoWorkflowVideoDecoders()

        let fileURL = testdir.appending(path: fileName)
        try #require(FileManager.default.fileExists(atPath: fileURL.path))

        let warmupFrames = 1

        var delivered = 0
        var measured = 0
        var startNs: UInt64 = 0

        var pixFmt: OSType = 0
        var width = 0
        var height = 0

        let asset = AVURLAsset(url: fileURL)
        let reader = try AVAssetReader(asset: asset)
        let videoTrack = try await asset.load(.tracks).first { $0.mediaType == .video }!
        let formatDesc = try await videoTrack.load(.formatDescriptions).first!
        let codecType = CMFormatDescriptionGetMediaSubType(formatDesc)

        // Must supply some settings because "A value of nil configures the output to vend samples in their original format as stored by the specified track" - i.e. undecoded sampleBuffers
        let outputSettings: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false  // obsolete?
        reader.add(output)

        reader.startReading()
        while reader.status == .reading {
            let now = DispatchTime.now().uptimeNanoseconds
            if let sbuf = output.copyNextSampleBuffer(),
                let pixelBuffer = CMSampleBufferGetImageBuffer(sbuf)
            {
                delivered += 1
                if delivered > warmupFrames {
                    measured += 1
                    if startNs == 0 {
                        startNs = now
                        width = CVPixelBufferGetWidth(pixelBuffer)
                        height = CVPixelBufferGetHeight(pixelBuffer)
                        pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
                    }
                }
            }
        }
        let interFrameNs = DispatchTime.now().uptimeNanoseconds &- startNs
        try #require(reader.error == nil)
        try #require(reader.status == .completed)
        try #require(measured > 10)

        let avgMs = Double(interFrameNs) / Double(measured * 1_000_000)
        let fps = Double(measured) * 1_000_000_000.0 / Double(interFrameNs)
        print(
            "\(fileName) \(width)x\(height) \(fourCCString(codecType)) \(fourCCString(pixFmt)): \(measured) frames, \(String(format: "%.1f", fps))fps, avg=\(String(format: "%.3f", avgMs))ms"
        )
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
