//
//  nal.swift
//  QLVideo
//
//  Parse H264/HEVC stream to extract parameter sets for VideoToolbox
//

import Foundation

struct NALunits {
    var units: [Data] = []  // VPS/SPS/PPS/SPS_EXT
    var headerLength = 0  // 4/2/1

    init(units: [Data], headerLength: Int) {
        self.units = units
        self.headerLength = headerLength
    }

    // Just the parameter sets required by CMVideoFormatDescriptionCreateFromH264ParameterSets
    init?(H264SampleData: Data) {
        guard let nals = splitNALUnits(from: H264SampleData) else { return nil }
        self.headerLength = nals.headerLength
        var sps_count = 0
        var pps_count = 0
        for nal in nals.units {
            guard !nal.isEmpty else { continue }
            let nalType = nal[0] & 0x1F
            switch nalType {
            case 7:  // SPS
                sps_count += 1
                units.append(nal)
            case 8:  // PPS
                pps_count += 1
                units.append(nal)
            case 13:  // SPS_EXT
                units.append(nal)
            default:
                continue
            }
        }
        // CMVideoFormatDescriptionCreateFromH264ParameterSets requires at least one SPS and one PPS
        guard sps_count > 0, pps_count > 0 else { return nil }
    }

    // Just the parameter sets required by CMVideoFormatDescriptionCreateFromHEVCParameterSets
    init?(HEVCSampleData: Data) {
        guard let nals = splitNALUnits(from: HEVCSampleData) else { return nil }
        self.headerLength = nals.headerLength
        var vps_count = 0
        var sps_count = 0
        var pps_count = 0
        for nal in nals.units {
            guard nal.count >= 2 else { continue }
            let nalType = (nal[0] >> 1) & 0x3F
            switch nalType {
            case 32:  // VPS
                vps_count += 1
                units.append(nal)
            case 33:  // SPS
                sps_count += 1
                units.append(nal)
            case 34:  // PPS
                pps_count += 1
                units.append(nal)
            default:
                continue
            }
        }
        // CMVideoFormatDescriptionCreateFromHEVCParameterSets requires at least one VPS+SPS+PPS
        guard vps_count > 0, sps_count > 0, pps_count > 0 else { return nil }
    }

    private func splitNALUnits(from sampleData: Data) -> NALunits? {
        let b = [UInt8](sampleData.prefix(4))
        if sampleData.count < 4 || (b[0] == 0 && b[1] == 0 && b[2] == 1) || (b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 1) {
            return nil  // Annex-B is not supported by VideoToolbox
        }
        // Try common length-prefix sizes
        for lenSize in [4, 2, 1] {
            let units = splitLengthPrefixedNALUnits(sampleData, lengthFieldBytes: lenSize)
            if !units.isEmpty {
                return NALunits(units: units, headerLength: lenSize)
            }
        }
        return nil  // fail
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
}
