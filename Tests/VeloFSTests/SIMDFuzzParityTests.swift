import CVeloCore
import Foundation
import VeloCoreSwift
import XCTest

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    mutating func nextBool(percentTrue: Int = 50) -> Bool {
        nextInt(upperBound: 100) < percentTrue
    }
}

final class SIMDFuzzParityTests: XCTestCase {

    // MARK: - 1. Stage 1 NEON vs Scalar Parity

    func testStage1ScalarVsFuzzySearchNeonParityNonMultipleOf8AndTombstones() throws {
        // Test across non-multiple-of-8 counts, including below and above the 16,384 GCD threshold.
        let nodeCounts: [Int] = [1, 3, 7, 9, 15, 63, 129, 1003, 16383, 16385, 16391, 20005]
        let alphabet: [String] = [
            "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
            "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
            "A", "B", "Z", "0", "1", "5", "9", ".", "_", "-", "+", "$", "@",
            "é", "東", "京", "م", "🚀"
        ]

        var rng = SeededRNG(seed: 0xDEADBEEF_CAFEBABE)

        for nodeCount in nodeCounts {
            guard let arena = velo_arena_create(UInt32(nodeCount)) else {
                XCTFail("velo_arena_create failed for \(nodeCount)")
                return
            }
            defer { velo_arena_destroy(arena) }

            var pathBlooms = [UInt64](repeating: 0, count: nodeCount)
            var flagsArr = [UInt32](repeating: 0, count: nodeCount)
            var foldedBuf = [CChar](repeating: 0, count: 256)

            for i in 0..<nodeCount {
                let tokenCount = 3 + rng.nextInt(upperBound: 10)
                var name = ""
                name.reserveCapacity(tokenCount * 2)
                for _ in 0..<tokenCount {
                    name.append(alphabet[rng.nextInt(upperBound: alphabet.count)])
                }

                let nodeFlags: UInt32 = UInt32(VELO_FLAG_FILE.rawValue)
                let nid = name.withCString { cName -> VeloNodeID in
                    velo_arena_add_node(
                        arena,
                        VELO_NODE_INVALID,
                        cName,
                        UInt16(name.utf8.count),
                        nodeFlags,
                        UInt64(i * 64),
                        UInt64(i * 64),
                        1_700_000_000,
                        1_700_000_000,
                        UInt64(i + 1),
                        1,
                        0,
                        0
                    )
                }
                XCTAssertEqual(nid, UInt32(i))

                let utf8 = Array(name.utf8)
                let flen = utf8.withUnsafeBytes { raw in
                    foldedBuf.withUnsafeMutableBufferPointer { out in
                        velo_fold_nfc_utf8(
                            raw.bindMemory(to: CChar.self).baseAddress,
                            utf8.count,
                            out.baseAddress,
                            out.count
                        )
                    }
                }
                let bloom = foldedBuf.withUnsafeBufferPointer { b in
                    velo_bloom64(b.baseAddress, flen)
                }
                pathBlooms[i] = bloom

                if rng.nextBool(percentTrue: 12) {
                    velo_arena_mark_tombstone(arena, nid)
                    flagsArr[i] = nodeFlags | UInt32(VELO_FLAG_TOMBSTONE.rawValue)
                } else {
                    flagsArr[i] = nodeFlags
                }
            }

            // Test 8 randomized 64-bit bloom masks per nodeCount:
            // - 4 constructed from random query strings via velo_query_parse
            // - 4 arbitrary 64-bit masks sampled from node blooms / random bits via VeloParsedQuery
            for qIdx in 0..<8 {
                if qIdx < 4 {
                    let qLen = 1 + rng.nextInt(upperBound: 4)
                    var qStr = ""
                    for _ in 0..<qLen {
                        // Avoid query DSL syntax characters ('!', '^', '$', ':', ' ', '\'')
                        let safeChars = "abcdefghijklmnopqrstuvwxyz0123456789._-+@é東م🚀"
                        let idx = rng.nextInt(upperBound: safeChars.count)
                        qStr.append(safeChars[safeChars.index(safeChars.startIndex, offsetBy: idx)])
                    }

                    var parsed = VeloParsedQuery()
                    let prc = qStr.withCString { velo_query_parse($0, &parsed) }
                    XCTAssertEqual(prc, 0)
                    defer { velo_query_free(&parsed) }

                    var qMask: UInt64 = 0
                    if parsed.atom_count > 0, let atoms = parsed.atoms {
                        qMask = atoms[0].bloom64
                    }

                    var scalarIndices = [UInt32](repeating: 0, count: nodeCount)
                    let scalarCount = pathBlooms.withUnsafeBufferPointer { bPtr in
                        flagsArr.withUnsafeBufferPointer { fPtr in
                            scalarIndices.withUnsafeMutableBufferPointer { oPtr in
                                velo_stage1_scalar(
                                    bPtr.baseAddress,
                                    fPtr.baseAddress,
                                    UInt32(nodeCount),
                                    qMask,
                                    oPtr.baseAddress,
                                    nodeCount
                                )
                            }
                        }
                    }

                    var results = VeloFuzzyResults()
                    let src = velo_fuzzy_search(arena, &parsed, VELO_NODE_INVALID, nodeCount, &results)
                    XCTAssertEqual(src, 0)
                    defer { velo_fuzzy_results_free(&results) }

                    XCTAssertEqual(
                        results.stage1_survivors,
                        scalarCount,
                        "Stage 1 survivor count mismatch for nodeCount=\(nodeCount) query='\(qStr)' mask=0x\(String(qMask, radix: 16))"
                    )
                } else {
                    // Arbitrary 64-bit bloom mask test with empty pattern so Stage 2 returns all Stage 1 survivors
                    let randomMask: UInt64
                    if qIdx == 4 {
                        // Subset of an actual node's bloom64 to guarantee dense hits across high & low bits
                        let sampleBloom = pathBlooms[rng.nextInt(upperBound: nodeCount)]
                        randomMask = sampleBloom & (rng.next() | 0xF)
                    } else if qIdx == 5 {
                        randomMask = 0 // all alive nodes survive
                    } else {
                        randomMask = rng.next() & rng.next() // sparse randomized 64-bit mask
                    }

                    var emptyPattern: [CChar] = [0]
                    emptyPattern.withUnsafeMutableBufferPointer { patPtr in
                        var atom = VeloQueryAtom(
                            pattern: patPtr.baseAddress,
                            folded_pattern: patPtr.baseAddress,
                            bloom64: randomMask,
                            mode: VELO_ATOM_FUZZY,
                            negated: false
                        )
                        withUnsafeMutablePointer(to: &atom) { atomPtr in
                            var pq = VeloParsedQuery()
                            pq.atoms = atomPtr
                            pq.atom_count = 1
                            pq.min_size = -1
                            pq.max_size = -1
                            pq.modified_after_sec = -1
                            pq.modified_before_sec = -1
                            pq.git_filter = -1
                            pq.dataless_filter = -1

                            var scalarIndices = [UInt32](repeating: 0, count: nodeCount)
                            let scalarCount = pathBlooms.withUnsafeBufferPointer { bPtr in
                                flagsArr.withUnsafeBufferPointer { fPtr in
                                    scalarIndices.withUnsafeMutableBufferPointer { oPtr in
                                        velo_stage1_scalar(
                                            bPtr.baseAddress,
                                            fPtr.baseAddress,
                                            UInt32(nodeCount),
                                            randomMask,
                                            oPtr.baseAddress,
                                            nodeCount
                                        )
                                    }
                                }
                            }

                            var results = VeloFuzzyResults()
                            let src = velo_fuzzy_search(arena, &pq, VELO_NODE_INVALID, nodeCount, &results)
                            XCTAssertEqual(src, 0)
                            defer { velo_fuzzy_results_free(&results) }

                            XCTAssertEqual(
                                results.stage1_survivors,
                                scalarCount,
                                "Stage 1 count mismatch for nodeCount=\(nodeCount) mask=0x\(String(randomMask, radix: 16))"
                            )
                            XCTAssertEqual(results.count, scalarCount)

                            var neonSet = Set<UInt32>()
                            if let matches = results.matches {
                                for m in 0..<results.count {
                                    neonSet.insert(matches[m].node_id)
                                }
                            }
                            let scalarSet = Set(scalarIndices.prefix(scalarCount))
                            XCTAssertEqual(
                                neonSet,
                                scalarSet,
                                "Stage 1 exact index set mismatch for nodeCount=\(nodeCount) mask=0x\(String(randomMask, radix: 16))"
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 2. Stage 2 Smith-Waterman Scalar vs NEON Batch8 Parity (2,400+ Candidates)

    func testSmithWatermanScalarVsNeonBatch8BitExactParity() {
        let asciiPool = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_-. +$@!#%")
        var rng = SeededRNG(seed: 0x12345678_9ABCDEF0)

        let batchCount = 320 // 320 * 8 = 2,560 randomized candidates (> 2,000)
        var totalTested = 0

        for batchIdx in 0..<batchCount {
            let caseSensitive = (batchIdx % 2 == 1)
            let patLen: Int
            switch batchIdx % 10 {
            case 0: patLen = 0
            case 1: patLen = 1
            case 2: patLen = 2
            case 9: patLen = 12 + rng.nextInt(upperBound: 20)
            default: patLen = 3 + rng.nextInt(upperBound: 9)
            }

            var patBytes = [UInt8](repeating: 0, count: patLen)
            for p in 0..<patLen {
                let ch = asciiPool[rng.nextInt(upperBound: asciiPool.count)]
                patBytes[p] = ch.asciiValue ?? UInt8(ascii: "a")
            }

            var candArrays: [[UInt8]] = []
            var candLens = [UInt16](repeating: 0, count: 8)
            candArrays.reserveCapacity(8)

            for lane in 0..<8 {
                let len: Int
                if batchIdx % 25 == 0 && lane == 0 {
                    len = 0
                } else if batchIdx % 17 == 0 && lane == 3 {
                    // Exercise cand_len < pat_len
                    len = max(1, patLen > 1 ? patLen - 1 : 1)
                } else if batchIdx % 40 == 0 && lane == 7 {
                    // Exercise > 512 byte heap fallback path in NEON batch8
                    len = 540
                } else {
                    len = 1 + rng.nextInt(upperBound: 256)
                }

                var bytes = [UInt8](repeating: 0, count: max(1, len))
                for j in 0..<len {
                    // Mix random pool chars and occasional pattern characters to ensure high hit rate
                    if patLen > 0 && rng.nextBool(percentTrue: 35) {
                        var pc = patBytes[rng.nextInt(upperBound: patLen)]
                        if !caseSensitive && rng.nextBool(percentTrue: 40) {
                            if pc >= UInt8(ascii: "a") && pc <= UInt8(ascii: "z") {
                                pc &-= 32
                            } else if pc >= UInt8(ascii: "A") && pc <= UInt8(ascii: "Z") {
                                pc &+= 32
                            }
                        }
                        bytes[j] = pc
                    } else {
                        let ch = asciiPool[rng.nextInt(upperBound: asciiPool.count)]
                        bytes[j] = ch.asciiValue ?? UInt8(ascii: "x")
                    }
                }
                candArrays.append(bytes)
                candLens[lane] = UInt16(len)
            }

            // Build C pointers for all 8 lanes
            var neonScores = [Int32](repeating: 0, count: 8)
            var ptrs = [UnsafePointer<CChar>?](repeating: nil, count: 8)

            func callBatch(_ idx: Int) {
                if idx == 8 {
                    let rc = ptrs.withUnsafeBufferPointer { pBuf in
                        candLens.withUnsafeBufferPointer { lBuf in
                            patBytes.withUnsafeBytes { patRaw in
                                neonScores.withUnsafeMutableBufferPointer { outBuf in
                                    velo_sw_score_neon_batch8(
                                        pBuf.baseAddress,
                                        lBuf.baseAddress,
                                        patRaw.bindMemory(to: CChar.self).baseAddress,
                                        patLen,
                                        caseSensitive,
                                        outBuf.baseAddress
                                    )
                                }
                            }
                        }
                    }
                    XCTAssertEqual(rc, 0)
                    return
                }
                candArrays[idx].withUnsafeBytes { raw in
                    ptrs[idx] = (candLens[idx] == 0 && batchIdx % 25 == 0 && idx == 0)
                        ? nil
                        : raw.bindMemory(to: CChar.self).baseAddress
                    callBatch(idx + 1)
                }
            }

            callBatch(0)

            for lane in 0..<8 {
                let isNullLane = (candLens[lane] == 0 && batchIdx % 25 == 0 && lane == 0)
                let scalarScore: Int32 = candArrays[lane].withUnsafeBytes { cRaw in
                    patBytes.withUnsafeBytes { pRaw in
                        velo_sw_score_scalar(
                            isNullLane ? nil : cRaw.bindMemory(to: CChar.self).baseAddress,
                            Int(candLens[lane]),
                            pRaw.bindMemory(to: CChar.self).baseAddress,
                            patLen,
                            caseSensitive,
                            false,
                            nil,
                            nil
                        )
                    }
                }
                XCTAssertEqual(
                    neonScores[lane],
                    scalarScore,
                    "SW parity mismatch at batch=\(batchIdx) lane=\(lane) caseSensitive=\(caseSensitive) patLen=\(patLen) candLen=\(candLens[lane])"
                )
                totalTested += 1
            }
        }

        XCTAssertGreaterThanOrEqual(totalTested, 2000)
    }

    // MARK: - 3. Unicode NFD/NFC Equivalence, CJK, Arabic, Emoji & PATH_MAX

    func testUnicodeNFDvsNFCEquivalenceAndMultilingualPaths() throws {
        // Explicit raw UTF-8 byte sequences so Swift literal normalization never masks NFD vs NFC
        // NFD: "cafe\u{0301}.txt" -> c a f e CC 81 . t x t
        let nfdBytes: [UInt8] = [0x63, 0x61, 0x66, 0x65, 0xCC, 0x81, 0x2E, 0x74, 0x78, 0x74]
        // NFC: "caf\u{00E9}.txt" -> c a f C3 A9 . t x t
        let nfcBytes: [UInt8] = [0x63, 0x61, 0x66, 0xC3, 0xA9, 0x2E, 0x74, 0x78, 0x74]
        // Uppercase NFD: "CAFE\u{0301}.TXT"
        let upperNfdBytes: [UInt8] = [0x43, 0x41, 0x46, 0x45, 0xCC, 0x81, 0x2E, 0x54, 0x58, 0x54]

        func fold(_ bytes: [UInt8]) -> [UInt8] {
            var out = [CChar](repeating: 0, count: 128)
            let len = bytes.withUnsafeBytes { raw in
                out.withUnsafeMutableBufferPointer { dst in
                    velo_fold_nfc_utf8(
                        raw.bindMemory(to: CChar.self).baseAddress,
                        bytes.count,
                        dst.baseAddress,
                        dst.count
                    )
                }
            }
            return out.prefix(len).map { UInt8(bitPattern: $0) }
        }

        let foldedNFD = fold(nfdBytes)
        let foldedNFC = fold(nfcBytes)
        let foldedUpperNFD = fold(upperNfdBytes)

        XCTAssertEqual(foldedNFD, foldedNFC)
        XCTAssertEqual(foldedNFD, foldedUpperNFD)

        func bloom(_ folded: [UInt8]) -> UInt64 {
            folded.withUnsafeBytes { raw in
                velo_bloom64(raw.bindMemory(to: CChar.self).baseAddress, folded.count)
            }
        }

        let bloomNFD = bloom(foldedNFD)
        let bloomNFC = bloom(foldedNFC)
        XCTAssertEqual(bloomNFD, bloomNFC)
        XCTAssertNotEqual(bloomNFD, 0)

        // End-to-end VeloArena + velo_fuzzy_search NFD-stored vs NFC-query and NFC-stored vs NFD-query
        let arena = try VeloArenaHandle(initialCapacity: 128)
        let nfdName = String(decoding: nfdBytes, as: UTF8.self)
        let nfcName = String(decoding: nfcBytes, as: UTF8.self)

        let nfdNodeID = nfdBytes.withUnsafeBytes { raw -> VeloNodeID in
            velo_arena_add_node(
                arena.rawPointer,
                VELO_NODE_INVALID,
                raw.bindMemory(to: CChar.self).baseAddress,
                UInt16(nfdBytes.count),
                UInt32(VELO_FLAG_FILE.rawValue),
                100, 100, 1, 1, 10, 1, 0, 0
            )
        }
        XCTAssertNotEqual(nfdNodeID, VELO_NODE_INVALID)

        // Query using NFC bytes against NFD node
        let nfcQueryRes = try arena.fuzzySearch(query: nfcName)
        XCTAssertTrue(nfcQueryRes.matches.contains { $0.nodeID == nfdNodeID })

        let cjkName = "東京レポート_設計書.pdf"
        let arabicName = "ملف_التقرير.txt"
        let emojiName = "🚀_launch_notes.md"

        let cjkID = arena.addNode(name: cjkName, flags: UInt32(VELO_FLAG_FILE.rawValue))
        let arabicID = arena.addNode(name: arabicName, flags: UInt32(VELO_FLAG_FILE.rawValue))
        let emojiID = arena.addNode(name: emojiName, flags: UInt32(VELO_FLAG_FILE.rawValue))

        XCTAssertTrue(try arena.fuzzySearch(query: "設計書").matches.contains { $0.nodeID == cjkID })
        XCTAssertTrue(try arena.fuzzySearch(query: "التقرير").matches.contains { $0.nodeID == arabicID })
        XCTAssertTrue(try arena.fuzzySearch(query: "🚀").matches.contains { $0.nodeID == emojiID })
        XCTAssertTrue(try arena.fuzzySearch(query: "launch").matches.contains { $0.nodeID == emojiID })

        // Verify NFC-stored node matched by NFD query
        let arena2 = try VeloArenaHandle(initialCapacity: 16)
        let nfcNodeID = nfcBytes.withUnsafeBytes { raw -> VeloNodeID in
            velo_arena_add_node(
                arena2.rawPointer,
                VELO_NODE_INVALID,
                raw.bindMemory(to: CChar.self).baseAddress,
                UInt16(nfcBytes.count),
                UInt32(VELO_FLAG_FILE.rawValue),
                100, 100, 1, 1, 11, 1, 0, 0
            )
        }
        let nfdQueryRes = try arena2.fuzzySearch(query: nfdName)
        XCTAssertTrue(nfdQueryRes.matches.contains { $0.nodeID == nfcNodeID })

        // 1,023-byte PATH_MAX-scale path in VeloArena
        // Build nested directories: "/root" + 15 segments of 63 chars ("dXX_" + 59 'a's) + leaf file = 1,023 bytes
        var parentID: UInt32 = arena.addNode(name: "/root", flags: UInt32(VELO_FLAG_DIR.rawValue))
        var expectedLen = 5 // "/root"
        for seg in 0..<15 {
            let prefix = String(format: "s%02d_", seg)
            let segName = prefix + String(repeating: "a", count: 60 - prefix.count)
            parentID = arena.addNode(
                parentID: parentID,
                name: segName,
                flags: UInt32(VELO_FLAG_DIR.rawValue)
            )
            expectedLen += 1 + segName.utf8.count // '/' + 60 = 61 per segment -> 5 + 15*61 = 920
        }
        let leafLen = 1023 - expectedLen - 1
        XCTAssertGreaterThan(leafLen, 10)
        let leafName = "deep_" + String(repeating: "z", count: leafLen - 9) + ".log"
        let leafID = arena.addNode(
            parentID: parentID,
            name: leafName,
            flags: UInt32(VELO_FLAG_FILE.rawValue)
        )
        let fullPath = arena.getPath(nodeID: leafID)
        XCTAssertNotNil(fullPath)
        XCTAssertEqual(fullPath?.utf8.count, 1023)
        XCTAssertEqual(arena.findByPath(fullPath!), leafID)
        let deepRes = try arena.fuzzySearch(query: "deep_zzz")
        XCTAssertTrue(deepRes.matches.contains { $0.nodeID == leafID })
    }
}
