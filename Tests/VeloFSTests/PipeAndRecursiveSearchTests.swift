import AppKit
import CVeloCore
import Darwin
import Foundation
import VeloApp
import VeloCoreSwift
import XCTest

final class PipeAndRecursiveSearchTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("velofs_pipe_tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            VeloSubtreeIndexCache.shared.invalidate(covering: tempRoot.path)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func writeFile(_ relPath: String, content: String) throws -> URL {
        let url = tempRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func writeBytes(_ relPath: String, data: Data) throws -> URL {
        let url = tempRoot.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: - 1. Full Recursive Subtree Fuzzy Search to Leaf Files + Ancestor Cache Reuse

    func testRecursiveLeafFuzzySearchAndAncestorSubtreeReuse() throws {
        let leafA = try writeFile("projects/velofs/src/core/include/velocore_abi.h", content: "#pragma once\n")
        _ = try writeFile("projects/velofs/src/core/velo_pipe.c", content: "int ok = 1;\n")
        _ = try writeFile("docs/guides/architecture_notes.md", content: "# Architecture\n")
        _ = try writeFile("logs/2026/12/telemetry_metrics.jsonl", content: "{\"ok\":true}\n")

        let arena = try VeloArenaHandle(initialCapacity: 256)
        let crawlRes = try arena.crawlTreeStreaming(
            rootPath: tempRoot.path,
            maxThreads: 4,
            maxDepth: 64,
            includeHidden: false
        )
        XCTAssertFalse(crawlRes.cancelled)
        XCTAssertGreaterThanOrEqual(crawlRes.nodesAdded, 10)

        // Search from root -> must find 6-level-deep leaf file `velocore_abi.h`
        let out = VeloPipeQueryEngine.execute(
            rawQuery: "vel abi",
            arena: arena,
            scopeParentID: crawlRes.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(out.errorMessage)
        XCTAssertTrue(out.results.contains(where: { $0.fullPath == leafA.path }), "Expected deep leaf velocore_abi.h in results: \(out.results.map(\.fullPath))")
        XCTAssertEqual(out.results.first?.node.name, "velocore_abi.h")

        // Verify SubtreeIndexCache ancestor coverage: crawl tempRoot once, then lookup projects/velofs in <1ms!
        let exp = expectation(description: "Streaming crawl completes")
        let cancel = VeloCancelFlag()
        VeloSubtreeIndexCache.shared.acquireOrStreamCrawl(
            rootPath: tempRoot.path,
            includeHidden: false,
            cancelFlag: cancel
        ) { snap in
            if snap.isComplete {
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 5.0)

        let subDir = tempRoot.appendingPathComponent("projects/velofs").path
        let covered = VeloSubtreeIndexCache.shared.lookupCoveringIndex(for: subDir, includeHidden: false)
        XCTAssertNotNil(covered, "Cached ancestor root should cover subdirectory without re-crawling")
        XCTAssertTrue(covered?.isComplete == true)

        // Scoped search inside projects/velofs must NOT leak docs/architecture_notes.md!
        let scopedOut = VeloPipeQueryEngine.execute(
            rawQuery: "type:file",
            arena: covered!.arena,
            scopeParentID: covered!.scopeNodeID,
            excludeRootPath: subDir
        )
        let names = Set(scopedOut.results.map(\.node.name))
        XCTAssertTrue(names.contains("velocore_abi.h"))
        XCTAssertTrue(names.contains("velo_pipe.c"))
        XCTAssertFalse(names.contains("architecture_notes.md"))
        XCTAssertFalse(names.contains("telemetry_metrics.jsonl"))
    }

    // MARK: - 2. Pipe: Text Files Greater Than 1 MB (including extensionless UTF-8 vs binary!)

    func testPipeTextFilesGreaterThan1MB() throws {
        let onePointTwoMBText = Data(repeating: UInt8(ascii: "A"), count: 1_200_000)
        var onePointTwoMBBin = Data(repeating: 0x00, count: 1_200_000)
        onePointTwoMBBin[0] = 0x7F
        onePointTwoMBBin[1] = UInt8(ascii: "E")

        _ = try writeBytes("logs/big_log.txt", data: onePointTwoMBText)
        _ = try writeBytes("logs/big_extensionless_readme", data: onePointTwoMBText)
        _ = try writeFile("logs/small_note.txt", content: "tiny text file\n")
        _ = try writeBytes("bin/big_binary.bin", data: onePointTwoMBBin)
        _ = try writeBytes("bin/big_extensionless_blob", data: onePointTwoMBBin)
        _ = try writeBytes("img/big_photo.png", data: onePointTwoMBBin)

        let arena = try VeloArenaHandle(initialCapacity: 256)
        let crawl = try arena.crawlTreeStreaming(rootPath: tempRoot.path, maxDepth: 64)

        let out = VeloPipeQueryEngine.execute(
            rawQuery: "type:text | size:>1MB",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(out.errorMessage)
        let matchedNames = Set(out.results.map(\.node.name))
        XCTAssertEqual(matchedNames, Set(["big_log.txt", "big_extensionless_readme"]),
                       "Expected only text files >1MB (including extensionless UTF-8), got: \(matchedNames)")
    }

    // MARK: - 3. Pipe: JSON / JSONL with Regex & Exact String Content Match + Chained Negation

    func testPipeJsonOrJsonlWithRegexAndExactContent() throws {
        _ = try writeFile("data/events_a.jsonl", content: """
        {"ts":1,"level":"info","msg":"startup ok"}
        {"ts":2,"level":"error","msg":"upstream timeout 504 on gateway"}
        {"ts":3,"level":"info","engine":"ARM64_NEON"}
        """)
        _ = try writeFile("data/config_b.json", content: """
        {
          "simd": "ARM64_NEON",
          "mode": "production"
        }
        """)
        _ = try writeFile("data/ignored_c.jsonl", content: """
        {"level":"error","msg":"upstream timeout 503 ignored_test"}
        """)
        _ = try writeFile("notes/plain.txt", content: "upstream timeout 504 ARM64_NEON\n")

        let arena = try VeloArenaHandle(initialCapacity: 256)
        let crawl = try arena.crawlTreeStreaming(rootPath: tempRoot.path, maxDepth: 64)

        // (a) ext:json,jsonl | contains:/error.*timeout\s+\d{3}/i  (REG_ENHANCED \s \d{3}!)
        let reOut = VeloPipeQueryEngine.execute(
            rawQuery: "ext:json,jsonl | contains:/error.*timeout\\s+\\d{3}/i",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(reOut.errorMessage)
        let reNames = Set(reOut.results.map(\.node.name))
        XCTAssertEqual(reNames, Set(["events_a.jsonl", "ignored_c.jsonl"]))
        if let ev = reOut.results.first(where: { $0.node.name == "events_a.jsonl" }) {
            XCTAssertEqual(ev.contentMatchLine, 2)
            XCTAssertTrue(ev.contentMatchPreview?.contains("timeout 504") == true)
        } else {
            XCTFail("Missing events_a.jsonl")
        }

        // (b) ext:json,jsonl | contains:"ARM64_NEON"  (Exact string NEON Boyer-Moore-Horspool)
        let exactOut = VeloPipeQueryEngine.execute(
            rawQuery: "ext:json,jsonl | contains:\"ARM64_NEON\"",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(exactOut.errorMessage)
        XCTAssertEqual(Set(exactOut.results.map(\.node.name)), Set(["events_a.jsonl", "config_b.json"]))

        // (c) Regex on extension + alternation `|` inside regex (must NOT split pipe!)
        let altOut = VeloPipeQueryEngine.execute(
            rawQuery: "ext:/^(json|jsonl)$/ | contains:/gateway|production/",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(altOut.errorMessage)
        XCTAssertEqual(Set(altOut.results.map(\.node.name)), Set(["events_a.jsonl", "config_b.json"]))

        // (d) Chained positive + negated content pipe: contains:"timeout" | !contains:"ignored_test"
        let chainOut = VeloPipeQueryEngine.execute(
            rawQuery: "ext:json,jsonl | contains:\"timeout\" | !contains:\"ignored_test\"",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(chainOut.errorMessage)
        XCTAssertEqual(Set(chainOut.results.map(\.node.name)), Set(["events_a.jsonl"]))
    }

    // MARK: - 4. Regex on Name, Path, File Types, Glob, Depth, Sort, Limit & Invalid Regex Diagnostics

    func testPipeRegexTargetsSortLimitAndInvalidRegex() throws {
        _ = try writeBytes("src/core/VeloEngine.swift", data: Data(repeating: 65, count: 8_000))
        _ = try writeBytes("src/core/VeloPipe.swift", data: Data(repeating: 65, count: 24_000))
        _ = try writeBytes("src/core/VeloTests.swift", data: Data(repeating: 65, count: 50_000))
        _ = try writeBytes("src/ui/Helper.swift", data: Data(repeating: 65, count: 12_000))
        _ = try writeBytes("src/core/kernel.c", data: Data(repeating: 65, count: 16_000))
        _ = try writeBytes("src/core/abi.h", data: Data(repeating: 65, count: 4_000))

        let arena = try VeloArenaHandle(initialCapacity: 256)
        let crawl = try arena.crawlTreeStreaming(rootPath: tempRoot.path, maxDepth: 64)

        // Regex name + path + negated regex + size range + sort desc + limit
        let out = VeloPipeQueryEngine.execute(
            rawQuery: "is:file | name:/^Velo.*\\.swift$/ | path:/src\\/core/ | !/Tests/ | sort:size desc | limit:1",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(out.errorMessage)
        XCTAssertEqual(out.results.count, 1)
        XCTAssertEqual(out.results.first?.node.name, "VeloPipe.swift")

        // Glob shorthand `*.{c,h}`
        let globOut = VeloPipeQueryEngine.execute(
            rawQuery: "*.{c,h} | sort:name asc",
            arena: arena,
            scopeParentID: crawl.rootNodeID,
            excludeRootPath: tempRoot.path
        )
        XCTAssertNil(globOut.errorMessage)
        XCTAssertEqual(globOut.results.map(\.node.name), ["abi.h", "kernel.c"])

        // Invalid regex returns clean diagnostic, zero crash
        let badOut = VeloPipeQueryEngine.execute(
            rawQuery: "name:/[unclosed/",
            arena: arena,
            scopeParentID: crawl.rootNodeID
        )
        XCTAssertNotNil(badOut.errorMessage)
        XCTAssertTrue(badOut.results.isEmpty)
    }

    // MARK: - 5. 500,000-Node Pipe & Regex Scale Benchmark

    func testPipeScaleBenchmark500kNodes() throws {
        let count = 500_000
        let arena = try VeloArenaHandle(initialCapacity: UInt32(count + 1024))
        let rootID = arena.addNode(parentID: VELO_NODE_INVALID, name: "/bench", flags: UInt32(VELO_FLAG_DIR.rawValue))

        // 100 directories x 5,000 files = 500,000 leaf files
        let exts = ["swift", "json", "jsonl", "txt", "png", "bin", "md", "c", "h", "log"]
        var dirIDs: [UInt32] = []
        dirIDs.reserveCapacity(100)
        for d in 0..<100 {
            dirIDs.append(arena.addNode(
                parentID: rootID,
                name: String(format: "pkg_%03d", d),
                flags: UInt32(VELO_FLAG_DIR.rawValue)
            ))
        }

        for i in 0..<count {
            let dir = dirIDs[i % 100]
            let ext = exts[i % exts.count]
            let name = String(format: "shard_%06d.%@", i, ext)
            // Make every 10,000th file > 1MB with unique sizes to verify exact top-K sorting
            let size: UInt64 = (i % 10_000 == 0) ? UInt64(2_000_000 + i) : UInt64(1024 + (i % 65536))
            _ = arena.addNode(
                parentID: dir,
                name: name,
                flags: UInt32(VELO_FLAG_FILE.rawValue),
                logicalBytes: size,
                physicalBytes: size
            )
        }
        // Inject one deep target for fuzzy lookup
        _ = arena.addNode(
            parentID: dirIDs[42],
            name: "velocore_abi.h",
            flags: UInt32(VELO_FLAG_FILE.rawValue),
            logicalBytes: 18_432,
            physicalBytes: 20_480
        )

        // 1. `type:text | size:>1MB | sort:size desc | limit:10` across 500k nodes
        let t1 = VeloPipeQueryEngine.execute(
            rawQuery: "type:text | size:>1MB | sort:size desc | limit:10",
            arena: arena,
            scopeParentID: VELO_NODE_INVALID
        )
        XCTAssertNil(t1.errorMessage)
        XCTAssertEqual(t1.results.count, 10)
        // Verify strictly descending largest sizes (exact top-K, not FIFO truncated!)
        for idx in 1..<t1.results.count {
            XCTAssertGreaterThanOrEqual(t1.results[idx - 1].node.logicalBytes, t1.results[idx].node.logicalBytes)
        }
        XCTAssertEqual(t1.results.first?.node.logicalBytes, UInt64(2_000_000 + 490_000))
        print(String(format: "[BENCH 500k] type:text | size:>1MB | sort:size desc | limit:10 -> %.2f ms (scanned %d, matched %d)",
                     t1.elapsedMs, t1.nodesScanned, t1.totalArenaMatched))

        // 2. `ext:json,jsonl | name:/^shard_0000[0-9]{2}\.jsonl$/` across 500k nodes
        let t2 = VeloPipeQueryEngine.execute(
            rawQuery: "ext:json,jsonl | name:/^shard_0000[0-9]{2}\\.jsonl$/",
            arena: arena,
            scopeParentID: VELO_NODE_INVALID
        )
        XCTAssertNil(t2.errorMessage)
        XCTAssertEqual(t2.results.count, 10) // 000002, 000012, ..., 000092
        print(String(format: "[BENCH 500k] ext:json,jsonl | name:/^shard_0000[0-9]{2}\\.jsonl$/ -> %.2f ms (hits %d)",
                     t2.elapsedMs, t2.results.count))

        // 3. NEON fuzzy search across 500k nodes
        let t3 = VeloPipeQueryEngine.execute(
            rawQuery: "vel abi",
            arena: arena,
            scopeParentID: VELO_NODE_INVALID
        )
        XCTAssertNil(t3.errorMessage)
        XCTAssertEqual(t3.results.first?.node.name, "velocore_abi.h")
        print(String(format: "[BENCH 500k] fuzzy 'vel abi' -> %.2f ms (top=%@)",
                     t3.elapsedMs, t3.results.first?.node.name ?? "none"))
    }

    // MARK: - 6. FIFO Safety & Cancellation

    func testNamedPipeNeverBlocksAndCancellationWorks() throws {
        let fifoPath = tempRoot.appendingPathComponent("blocking_fifo").path
        XCTAssertEqual(mkfifo(fifoPath, 0o644), 0)

        let t0 = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(VeloVFS.isTextFileProbe(path: fifoPath))
        let out = try VeloVFS.contentSearchFiles(
            paths: [fifoPath],
            pattern: "hello",
            useRegex: false,
            caseSensitive: false,
            stopAfterFirstPerFile: true,
            maxMatches: 10
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertEqual(out.matches.count, 0)
        XCTAssertLessThan(elapsed, 200.0, "FIFO probe/search must never block")

        // Pre-cancelled crawl exits immediately with cancelled == true
        let arena = try VeloArenaHandle(initialCapacity: 64)
        let flag = VeloCancelFlag()
        flag.cancel()
        let res = try arena.crawlTreeStreaming(rootPath: tempRoot.path, cancelFlag: flag)
        XCTAssertTrue(res.cancelled)
    }

    // MARK: - 7. Full Native CommonMark + GFM Markdown Renderer Test

    @MainActor
    func testFullGFMMarkdownRenderer() throws {
        // Create a tiny real PNG next to the markdown doc to test local image attachment embedding
        let imgURL = tempRoot.appendingPathComponent("diagram.png")
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        try rep.representation(using: .png, properties: [:])!.write(to: imgURL)

        let md = """
        # VeloFS Engine Spec

        > [!IMPORTANT]
        > Zero WebViews — 100% native AppKit `NSTextTable` + `NSTextBlock`.

        ## Features

        - [x] **ARM64 NEON** fuzzy search with ~~legacy~~ *zero-alloc* slabs
        - [ ] Live [Apple Docs](https://developer.apple.com) & footnote[^1]

        | Stage | Latency | Status |
        | :--- | ---: | :---: |
        | Bloom64 | `0.4 ms` | PASS |
        | Pipe Regex | `1.8 ms` | **FAST** |

        ```swift
        let out = VeloPipeQueryEngine.execute(rawQuery: "type:text | size:>1MB", arena: arena)
        ```

        $$
        T(n) = \\sum_{i=1}^{n} \\alpha_i \\le \\infty
        $$

        ![Architecture Diagram](diagram.png)

        ---

        [^1]: Verified on Apple Silicon.
        """

        let rendered = VeloMarkdownRenderer.render(markdown: md, baseURL: tempRoot, maxImageWidth: 320)
        let attr = rendered.attributedString
        let plain = attr.string

        // Headings TOC extracted
        XCTAssertEqual(rendered.headings.map(\.title), ["VeloFS Engine Spec", "Features"])
        XCTAssertEqual(rendered.headings.map(\.level), [1, 2])

        // Task list checkboxes, alert badge, beautified math symbols, footnote
        XCTAssertTrue(plain.contains("IMPORTANT"))
        XCTAssertTrue(plain.contains("☑"))
        XCTAssertTrue(plain.contains("☐"))
        XCTAssertTrue(plain.contains("∑"))
        XCTAssertTrue(plain.contains("≤"))
        XCTAssertTrue(plain.contains("∞"))

        // Verify real NSTextTableBlock, clickable NSLink, and NSTextAttachment (local image) exist!
        var foundTableBlock = false
        var foundLink = false
        var foundAttachment = false
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, _, _ in
            if let para = attrs[.paragraphStyle] as? NSParagraphStyle,
               para.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                foundTableBlock = true
            }
            if attrs[.link] != nil {
                foundLink = true
            }
            if attrs[.attachment] is NSTextAttachment {
                foundAttachment = true
            }
        }
        XCTAssertTrue(foundTableBlock, "Expected native NSTextTableBlock for GFM table")
        XCTAssertTrue(foundLink, "Expected clickable .link attribute for Markdown link")
        XCTAssertTrue(foundAttachment, "Expected NSTextAttachment for local diagram.png image")
    }
}
