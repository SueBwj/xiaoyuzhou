import Foundation

/// Pure-Swift ISO/IEC 18004 QR code encoder (Byte mode, Error Correction Level M, versions 1–10)
/// and UTF-8 half-block terminal renderer.
public enum TerminalQR {
    public struct Matrix: Equatable, Sendable {
        public let size: Int
        /// Row-major booleans (`true` = dark module, `false` = light module), excluding quiet zone.
        public let modules: [Bool]

        public subscript(row: Int, col: Int) -> Bool {
            modules[row * size + col]
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case payloadTooLong
    }

    // Version specs for Error Correction Level M (versions 1...10).
    // (totalCodewords, ecCodewordsPerBlock, group1Blocks, group1Data, group2Blocks, group2Data, alignments)
    private struct VersionSpec {
        let version: Int
        let dataCapacityBytes: Int
        let ecPerBlock: Int
        let g1Blocks: Int
        let g1Data: Int
        let g2Blocks: Int
        let g2Data: Int
        let alignments: [Int]
    }

    private static let specs: [VersionSpec] = [
        VersionSpec(version: 1, dataCapacityBytes: 14, ecPerBlock: 10, g1Blocks: 1, g1Data: 16, g2Blocks: 0, g2Data: 0, alignments: []),
        VersionSpec(version: 2, dataCapacityBytes: 26, ecPerBlock: 16, g1Blocks: 1, g1Data: 28, g2Blocks: 0, g2Data: 0, alignments: [6, 18]),
        VersionSpec(version: 3, dataCapacityBytes: 42, ecPerBlock: 26, g1Blocks: 1, g1Data: 44, g2Blocks: 0, g2Data: 0, alignments: [6, 22]),
        VersionSpec(version: 4, dataCapacityBytes: 62, ecPerBlock: 18, g1Blocks: 2, g1Data: 32, g2Blocks: 0, g2Data: 0, alignments: [6, 26]),
        VersionSpec(version: 5, dataCapacityBytes: 84, ecPerBlock: 24, g1Blocks: 2, g1Data: 43, g2Blocks: 0, g2Data: 0, alignments: [6, 30]),
        VersionSpec(version: 6, dataCapacityBytes: 106, ecPerBlock: 16, g1Blocks: 4, g1Data: 27, g2Blocks: 0, g2Data: 0, alignments: [6, 34]),
        VersionSpec(version: 7, dataCapacityBytes: 122, ecPerBlock: 18, g1Blocks: 4, g1Data: 31, g2Blocks: 0, g2Data: 0, alignments: [6, 22, 38]),
        VersionSpec(version: 8, dataCapacityBytes: 152, ecPerBlock: 22, g1Blocks: 2, g1Data: 38, g2Blocks: 2, g2Data: 39, alignments: [6, 24, 42]),
        VersionSpec(version: 9, dataCapacityBytes: 180, ecPerBlock: 22, g1Blocks: 3, g1Data: 36, g2Blocks: 2, g2Data: 37, alignments: [6, 26, 46]),
        VersionSpec(version: 10, dataCapacityBytes: 213, ecPerBlock: 26, g1Blocks: 4, g1Data: 43, g2Blocks: 1, g2Data: 44, alignments: [6, 28, 50]),
    ]

    public static func encode(_ bytes: [UInt8]) throws -> Matrix {
        guard let spec = specs.first(where: { bytes.count <= $0.dataCapacityBytes }) else {
            throw Failure.payloadTooLong
        }
        let codewords = buildCodewords(bytes: bytes, spec: spec)
        let size = spec.version * 4 + 17
        var grid = [Bool](repeating: false, count: size * size)
        var reserved = [Bool](repeating: false, count: size * size)

        placeFunctionPatterns(spec: spec, size: size, grid: &grid, reserved: &reserved)
        placeDataBits(codewords: codewords, size: size, grid: &grid, reserved: reserved)

        var bestScore = Int.max
        var bestGrid = grid
        for mask in 0..<8 {
            var candidate = grid
            applyMask(mask, size: size, grid: &candidate, reserved: reserved)
            writeFormatInfo(mask: mask, size: size, grid: &candidate)
            if spec.version >= 7 {
                writeVersionInfo(version: spec.version, size: size, grid: &candidate)
            }
            let score = penaltyScore(size: size, grid: candidate)
            if score < bestScore {
                bestScore = score
                bestGrid = candidate
            }
        }
        return Matrix(size: size, modules: bestGrid)
    }

    public static func renderTerminal(_ text: String, quietZone: Int = 2) throws -> String {
        let matrix = try encode(Array(text.utf8))
        return renderTerminal(matrix, quietZone: quietZone)
    }

    public static func renderTerminal(_ matrix: Matrix, quietZone: Int = 2) -> String {
        let pad = max(1, quietZone)
        let total = matrix.size + pad * 2
        func isDark(_ r: Int, _ c: Int) -> Bool {
            let mr = r - pad
            let mc = c - pad
            guard mr >= 0, mr < matrix.size, mc >= 0, mc < matrix.size else { return false }
            return matrix[mr, mc]
        }

        // Render two rows per line with light modules as "█" so dark terminals form a bright quiet zone.
        var lines: [String] = []
        var r = 0
        while r < total {
            var line = ""
            for c in 0..<total {
                let topLight = !isDark(r, c)
                let bottomLight = (r + 1 < total) ? !isDark(r + 1, c) : true
                switch (topLight, bottomLight) {
                case (true, true): line.append("█")
                case (true, false): line.append("▀")
                case (false, true): line.append("▄")
                case (false, false): line.append(" ")
                }
            }
            lines.append(line)
            r += 2
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Bitstream & Reed-Solomon

    private static func buildCodewords(bytes: [UInt8], spec: VersionSpec) -> [UInt8] {
        let totalDataCodewords = spec.g1Blocks * spec.g1Data + spec.g2Blocks * spec.g2Data
        var bits: [UInt8] = []
        func appendBits(_ value: Int, count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                bits.append(UInt8((value >> shift) & 1))
            }
        }

        // Byte mode indicator (0100) + character count indicator (8 bits for V1-9, 16 bits for V10+).
        appendBits(0b0100, count: 4)
        appendBits(bytes.count, count: spec.version >= 10 ? 16 : 8)
        for byte in bytes {
            appendBits(Int(byte), count: 8)
        }

        let totalBits = totalDataCodewords * 8
        let terminatorCount = min(4, totalBits - bits.count)
        for _ in 0..<terminatorCount { bits.append(0) }
        while bits.count % 8 != 0 { bits.append(0) }

        var dataBytes: [UInt8] = []
        for idx in stride(from: 0, to: bits.count, by: 8) {
            var b: UInt8 = 0
            for j in 0..<8 {
                b = (b << 1) | bits[idx + j]
            }
            dataBytes.append(b)
        }
        let padBytes: [UInt8] = [0xEC, 0x11]
        var padIdx = 0
        while dataBytes.count < totalDataCodewords {
            dataBytes.append(padBytes[padIdx % 2])
            padIdx += 1
        }

        var dataBlocks: [[UInt8]] = []
        var ecBlocks: [[UInt8]] = []
        let generator = rsGenerator(degree: spec.ecPerBlock)
        var offset = 0
        for i in 0..<(spec.g1Blocks + spec.g2Blocks) {
            let blockLen = i < spec.g1Blocks ? spec.g1Data : spec.g2Data
            let block = Array(dataBytes[offset..<(offset + blockLen)])
            offset += blockLen
            dataBlocks.append(block)
            ecBlocks.append(rsRemainder(data: block, generator: generator))
        }

        var interleaved: [UInt8] = []
        let maxDataLen = max(spec.g1Data, spec.g2Data)
        for col in 0..<maxDataLen {
            for block in dataBlocks where col < block.count {
                interleaved.append(block[col])
            }
        }
        for col in 0..<spec.ecPerBlock {
            for ec in ecBlocks {
                interleaved.append(ec[col])
            }
        }
        return interleaved
    }

    private static let gfTables: (exp: [UInt8], log: [UInt8]) = {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [UInt8](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            exp[i + 255] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11D }
        }
        return (exp, log)
    }()

    private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        let sum = Int(gfTables.log[Int(a)]) + Int(gfTables.log[Int(b)])
        return gfTables.exp[sum]
    }

    private static func rsGenerator(degree: Int) -> [UInt8] {
        var poly: [UInt8] = [1]
        for i in 0..<degree {
            let factor: [UInt8] = [1, gfTables.exp[i]]
            var next = [UInt8](repeating: 0, count: poly.count + 1)
            for (pIdx, pVal) in poly.enumerated() {
                for (fIdx, fVal) in factor.enumerated() {
                    next[pIdx + fIdx] ^= gfMul(pVal, fVal)
                }
            }
            poly = next
        }
        return poly
    }

    private static func rsRemainder(data: [UInt8], generator: [UInt8]) -> [UInt8] {
        var buffer = data + [UInt8](repeating: 0, count: generator.count - 1)
        for i in 0..<data.count {
            let coef = buffer[i]
            if coef == 0 { continue }
            for j in 0..<generator.count {
                buffer[i + j] ^= gfMul(generator[j], coef)
            }
        }
        return Array(buffer.suffix(generator.count - 1))
    }

    // MARK: - Matrix Construction

    private static func placeFunctionPatterns(
        spec: VersionSpec,
        size: Int,
        grid: inout [Bool],
        reserved: inout [Bool]
    ) {
        func set(_ r: Int, _ c: Int, _ dark: Bool) {
            guard r >= 0, r < size, c >= 0, c < size else { return }
            grid[r * size + c] = dark
            reserved[r * size + c] = true
        }

        func placeFinder(top: Int, left: Int) {
            for r in -1...7 {
                for c in -1...7 {
                    let gr = top + r
                    let gc = left + c
                    guard gr >= 0, gr < size, gc >= 0, gc < size else { continue }
                    let inBorder = r == -1 || r == 7 || c == -1 || c == 7
                    let dark: Bool
                    if inBorder {
                        dark = false
                    } else if r == 0 || r == 6 || c == 0 || c == 6 {
                        dark = true
                    } else if (2...4).contains(r) && (2...4).contains(c) {
                        dark = true
                    } else {
                        dark = false
                    }
                    set(gr, gc, dark)
                }
            }
        }

        placeFinder(top: 0, left: 0)
        placeFinder(top: 0, left: size - 7)
        placeFinder(top: size - 7, left: 0)

        for ar in spec.alignments {
            for ac in spec.alignments {
                if reserved[ar * size + ac] { continue }
                for r in -2...2 {
                    for c in -2...2 {
                        let dark = max(abs(r), abs(c)) != 1
                        set(ar + r, ac + c, dark)
                    }
                }
            }
        }

        for i in 8..<(size - 8) {
            if !reserved[6 * size + i] { set(6, i, i % 2 == 0) }
            if !reserved[i * size + 6] { set(i, 6, i % 2 == 0) }
        }

        // Dark module
        set(size - 8, 8, true)

        // Reserve format info strips
        for i in 0...8 {
            if !reserved[8 * size + i] { reserved[8 * size + i] = true }
            if !reserved[i * size + 8] { reserved[i * size + 8] = true }
        }
        for i in 0..<8 {
            reserved[8 * size + (size - 1 - i)] = true
        }
        for i in 0..<7 {
            reserved[(size - 1 - i) * size + 8] = true
        }

        if spec.version >= 7 {
            for i in 0..<6 {
                for j in 0..<3 {
                    reserved[i * size + (size - 11 + j)] = true
                    reserved[(size - 11 + j) * size + i] = true
                }
            }
        }
    }

    private static func placeDataBits(
        codewords: [UInt8],
        size: Int,
        grid: inout [Bool],
        reserved: [Bool]
    ) {
        var bitIndex = 0
        let totalBits = codewords.count * 8
        var col = size - 1
        var upward = true
        while col > 0 {
            if col == 6 { col -= 1 }
            let rows = upward ? Array(stride(from: size - 1, through: 0, by: -1)) : Array(0..<size)
            for row in rows {
                for delta in 0...1 {
                    let c = col - delta
                    if reserved[row * size + c] { continue }
                    let dark: Bool
                    if bitIndex < totalBits {
                        let byte = codewords[bitIndex >> 3]
                        let shift = 7 - (bitIndex & 7)
                        dark = ((byte >> shift) & 1) == 1
                        bitIndex += 1
                    } else {
                        dark = false
                    }
                    grid[row * size + c] = dark
                }
            }
            upward.toggle()
            col -= 2
        }
    }

    private static func applyMask(_ mask: Int, size: Int, grid: inout [Bool], reserved: [Bool]) {
        for r in 0..<size {
            for c in 0..<size where !reserved[r * size + c] {
                let invert: Bool = switch mask {
                case 0: (r + c) % 2 == 0
                case 1: r % 2 == 0
                case 2: c % 3 == 0
                case 3: (r + c) % 3 == 0
                case 4: (r / 2 + c / 3) % 2 == 0
                case 5: ((r * c) % 2) + ((r * c) % 3) == 0
                case 6: (((r * c) % 2) + ((r * c) % 3)) % 2 == 0
                case 7: (((r + c) % 2) + ((r * c) % 3)) % 2 == 0
                default: false
                }
                if invert { grid[r * size + c].toggle() }
            }
        }
    }

    private static func writeFormatInfo(mask: Int, size: Int, grid: inout [Bool]) {
        // Error correction level M = 0b00.
        let data = (0b00 << 3) | (mask & 0b111)
        var rem = data << 10
        for shift in stride(from: 14, through: 10, by: -1) {
            if (rem >> shift) & 1 == 1 {
                rem ^= 0b10100110111 << (shift - 10)
            }
        }
        let bits = ((data << 10) | rem) ^ 0b101010000010010

        for i in 0..<15 {
            // Bit 14 (MSB) starts at (8, 0) / (size - 1, 8); bit 0 (LSB) ends at (0, 8) / (8, size - 1).
            let dark = ((bits >> (14 - i)) & 1) == 1
            if i < 6 {
                grid[8 * size + i] = dark
            } else if i < 8 {
                grid[8 * size + i + 1] = dark
            } else {
                grid[(14 - i) * size + 8] = dark
            }

            if i < 7 {
                grid[(size - 1 - i) * size + 8] = dark
            } else {
                grid[8 * size + (size - 15 + i)] = dark
            }
        }
    }

    private static func writeVersionInfo(version: Int, size: Int, grid: inout [Bool]) {
        var rem = version << 12
        for shift in stride(from: 17, through: 12, by: -1) {
            if (rem >> shift) & 1 == 1 {
                rem ^= 0b1111100100101 << (shift - 12)
            }
        }
        let bits = (version << 12) | rem
        for i in 0..<18 {
            let dark = ((bits >> i) & 1) == 1
            let a = i / 3
            let b = i % 3
            grid[a * size + (size - 11 + b)] = dark
            grid[(size - 11 + b) * size + a] = dark
        }
    }

    private static func penaltyScore(size: Int, grid: [Bool]) -> Int {
        var penalty = 0
        // Rule 1: 5+ consecutive same-color modules in row or col.
        for r in 0..<size {
            var runColor = grid[r * size]
            var runLen = 1
            for c in 1..<size {
                let color = grid[r * size + c]
                if color == runColor {
                    runLen += 1
                } else {
                    if runLen >= 5 { penalty += 3 + (runLen - 5) }
                    runColor = color
                    runLen = 1
                }
            }
            if runLen >= 5 { penalty += 3 + (runLen - 5) }
        }
        for c in 0..<size {
            var runColor = grid[c]
            var runLen = 1
            for r in 1..<size {
                let color = grid[r * size + c]
                if color == runColor {
                    runLen += 1
                } else {
                    if runLen >= 5 { penalty += 3 + (runLen - 5) }
                    runColor = color
                    runLen = 1
                }
            }
            if runLen >= 5 { penalty += 3 + (runLen - 5) }
        }
        // Rule 2: 2x2 blocks.
        for r in 0..<(size - 1) {
            for c in 0..<(size - 1) {
                let v = grid[r * size + c]
                if grid[r * size + c + 1] == v && grid[(r + 1) * size + c] == v && grid[(r + 1) * size + c + 1] == v {
                    penalty += 3
                }
            }
        }
        // Rule 3: finder-like patterns.
        let p1 = [true, false, true, true, true, false, true, false, false, false, false]
        let p2 = [false, false, false, false, true, false, true, true, true, false, true]
        for r in 0..<size {
            for c in 0...(size - 11) {
                let slice = (0..<11).map { grid[r * size + c + $0] }
                if slice == p1 || slice == p2 { penalty += 40 }
            }
        }
        for c in 0..<size {
            for r in 0...(size - 11) {
                let slice = (0..<11).map { grid[(r + $0) * size + c] }
                if slice == p1 || slice == p2 { penalty += 40 }
            }
        }
        // Rule 4: dark ratio.
        let darkCount = grid.filter { $0 }.count
        let percent = (darkCount * 100) / (size * size)
        let prev5 = abs(percent / 5 * 5 - 50) / 5
        let next5 = abs((percent / 5 + 1) * 5 - 50) / 5
        penalty += min(prev5, next5) * 10
        return penalty
    }
}
