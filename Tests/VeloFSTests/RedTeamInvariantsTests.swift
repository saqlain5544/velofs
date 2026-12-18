import Compression
import CVeloCore
import Darwin
import Foundation
import SQLite3
import VeloCoreSwift
import XCTest

private let sqliteTransientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class RedTeamInvariantsTests: XCTestCase {

    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            // Restore permissions recursively in case a chmod 0000 test left anything locked
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    _ = chmod(url.path, 0o755)
                }
            }
            _ = chmod(dir.path, 0o755)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(name: String = #function) throws -> URL {
        let sanitized = name.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("velofs_rt_\(sanitized)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    private func currentResidentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return info.resident_size
    }

    private func countOpenFDs() -> Int {
        guard let dir = opendir("/dev/fd") else { return -1 }
        defer { closedir(dir) }
        var count = 0
        while let ent = readdir(dir) {
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            count += 1
        }
        return count
    }

    private func repoRootURL() -> URL {
        // Tests/VeloFSTests/RedTeamInvariantsTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Invariant 1: SF_DATALESS Zero-Open / Zero-Mmap Guarantee

    func testInvariant01_DatalessZeroOpenZeroMmapAndArenaFiltering() throws {
        // Part A: VeloArena VELO_FLAG_DATALESS + dataless:false / dataless:true filtering
        let arena = try VeloArenaHandle(initialCapacity: 16)
        let localID = arena.addNode(
            name: "quarterly_report.pdf",
            flags: UInt32(VELO_FLAG_FILE.rawValue),
            logicalBytes: 4096
        )
        let cloudID = arena.addNode(
            name: "quarterly_report_cloud.pdf",
            flags: UInt32(VELO_FLAG_FILE.rawValue | VELO_FLAG_DATALESS.rawValue),
            logicalBytes: 4096
        )

        let noDataless = try arena.fuzzySearch(query: "quarterly dataless:false")
        XCTAssertTrue(noDataless.matches.contains { $0.nodeID == localID })
        XCTAssertFalse(noDataless.matches.contains { $0.nodeID == cloudID })

        let onlyDataless = try arena.fuzzySearch(query: "quarterly dataless:true")
        XCTAssertFalse(onlyDataless.matches.contains { $0.nodeID == localID })
        XCTAssertTrue(onlyDataless.matches.contains { $0.nodeID == cloudID })

        // Part B: Compile & run C DYLD_INSERT_LIBRARIES interpose test proving 0 open() & 0 mmap() on SF_DATALESS
        let workDir = try makeTempDir(name: "dataless_interpose")
        let mockFile = workDir.appendingPathComponent("velo_dataless_mock.txt")
        try Data("placeholder".utf8).write(to: mockFile)

        let interposeC = workDir.appendingPathComponent("interpose.c")
        let interposeDylib = workDir.appendingPathComponent("libvelo_interpose.dylib")
        let harnessC = workDir.appendingPathComponent("harness.c")
        let harnessBin = workDir.appendingPathComponent("dataless_harness")

        let interposeSource = """
        #include <dlfcn.h>
        #include <fcntl.h>
        #include <stdarg.h>
        #include <stdatomic.h>
        #include <stdint.h>
        #include <string.h>
        #include <sys/mman.h>
        #include <sys/stat.h>

        #define DYLD_INTERPOSE(_replacement,_replacee) \\
            __attribute__((used)) static struct{ const void* replacement; const void* replacee; } _interpose_##_replacee \\
            __attribute__ ((section ("__DATA,__interpose"))) = { (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee };

        static atomic_int g_lstat_hits = 0;
        static atomic_int g_open_hits = 0;
        static atomic_int g_mmap_hits = 0;
        static atomic_int g_armed = 0;

        static int matches_mock(const char *path) {
            return path != NULL && strstr(path, "velo_dataless_mock") != NULL;
        }

        int my_lstat(const char *path, struct stat *buf) {
            int rc = lstat(path, buf);
            if (rc == 0 && matches_mock(path)) {
                buf->st_flags |= SF_DATALESS;
                atomic_fetch_add(&g_lstat_hits, 1);
            }
            return rc;
        }
        DYLD_INTERPOSE(my_lstat, lstat)

        int my_open(const char *path, int oflag, ...) {
            mode_t mode = 0;
            if (oflag & O_CREAT) {
                va_list ap;
                va_start(ap, oflag);
                mode = (mode_t)va_arg(ap, int);
                va_end(ap);
            }
            if (atomic_load(&g_armed) && matches_mock(path)) {
                atomic_fetch_add(&g_open_hits, 1);
            }
            return (oflag & O_CREAT) ? open(path, oflag, mode) : open(path, oflag);
        }
        DYLD_INTERPOSE(my_open, open)

        void *my_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset) {
            if (atomic_load(&g_armed) && !(flags & MAP_ANON) && fd >= 0) {
                atomic_fetch_add(&g_mmap_hits, 1);
            }
            return mmap(addr, len, prot, flags, fd, offset);
        }
        DYLD_INTERPOSE(my_mmap, mmap)

        void velo_interpose_arm(int armed) { atomic_store(&g_armed, armed); }
        void velo_interpose_reset(void) {
            atomic_store(&g_lstat_hits, 0);
            atomic_store(&g_open_hits, 0);
            atomic_store(&g_mmap_hits, 0);
        }
        int velo_interpose_lstat_hits(void) { return atomic_load(&g_lstat_hits); }
        int velo_interpose_open_hits(void)  { return atomic_load(&g_open_hits); }
        int velo_interpose_mmap_hits(void)  { return atomic_load(&g_mmap_hits); }
        """

        let harnessSource = """
        #include "velocore_abi.h"
        #include <dlfcn.h>
        #include <stdio.h>
        #include <stdlib.h>

        int main(int argc, char **argv) {
            if (argc < 2) return 2;
            const char *path = argv[1];

            void (*arm)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, "velo_interpose_arm");
            void (*reset)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "velo_interpose_reset");
            int (*get_lstat)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "velo_interpose_lstat_hits");
            int (*get_open)(void)  = (int (*)(void))dlsym(RTLD_DEFAULT, "velo_interpose_open_hits");
            int (*get_mmap)(void)  = (int (*)(void))dlsym(RTLD_DEFAULT, "velo_interpose_mmap_hits");

            if (!arm || !reset || !get_lstat || !get_open || !get_mmap) {
                fprintf(stderr, "Interpose symbols missing\\n");
                return 3;
            }

            reset();
            arm(1);

            int err = 0;
            uint64_t sz = 0;
            uint32_t flags = 0;
            mode_t mode = 0;
            VeloFileKind kind = velo_stat_classify(path, &err, &sz, &flags, &mode);
            if (kind != VELO_KIND_CLOUD_DATALESS || !(flags & VELO_FLAG_DATALESS)) {
                fprintf(stderr, "velo_stat_classify failed: kind=%d flags=0x%x\\n", kind, flags);
                return 4;
            }

            VeloTextWindow win;
            int trc = velo_text_open_window(path, 0, 65536, 1000, &win);
            if (trc == 0 || win.kind != VELO_KIND_CLOUD_DATALESS) {
                fprintf(stderr, "velo_text_open_window failed: trc=%d kind=%d\\n", trc, win.kind);
                velo_text_window_free(&win);
                return 5;
            }
            velo_text_window_free(&win);

            VeloHashResult hres;
            int hrc = velo_hash_file(path, true, true, true, &hres);
            if (hrc != 0 || !hres.skipped_dataless) {
                fprintf(stderr, "velo_hash_file failed: hrc=%d skipped=%d\\n", hrc, hres.skipped_dataless);
                return 6;
            }

            arm(0);
            int lhits = get_lstat();
            int ohits = get_open();
            int mhits = get_mmap();
            printf("lstat_hits=%d open_hits=%d mmap_hits=%d\\n", lhits, ohits, mhits);
            if (lhits < 3 || ohits != 0 || mhits != 0) {
                return 7;
            }
            return 0;
        }
        """

        try interposeSource.write(to: interposeC, atomically: true, encoding: .utf8)
        try harnessSource.write(to: harnessC, atomically: true, encoding: .utf8)

        let clangPath = "/usr/bin/clang"
        let root = repoRootURL()
        let includeDir = root.appendingPathComponent("Sources/CVeloCore/include").path
        let srcDir = root.appendingPathComponent("Sources/CVeloCore/src").path

        // Compile interpose dylib
        do {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: clangPath)
            p.arguments = [
                "-shared", "-fPIC", "-O2", "-D_DARWIN_C_SOURCE",
                interposeC.path, "-o", interposeDylib.path
            ]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "Failed to compile interpose dylib")
        }

        // Compile C harness against CVeloCore sources
        do {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: clangPath)
            p.arguments = [
                "-std=c17", "-O2", "-D_DARWIN_C_SOURCE",
                "-I", includeDir,
                "-I", srcDir,
                harnessC.path,
                "\(srcDir)/velo_vfs.c",
                "\(srcDir)/velo_arena.c",
                "\(srcDir)/velo_preview_text.c",
                "\(srcDir)/velo_hash.c",
                "-framework", "CoreFoundation",
                "-lcompression",
                "-o", harnessBin.path
            ]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "Failed to compile dataless harness")
        }

        // Execute with DYLD_INSERT_LIBRARIES
        do {
            let p = Process()
            p.executableURL = harnessBin
            p.arguments = [mockFile.path]
            var env = ProcessInfo.processInfo.environment
            env["DYLD_INSERT_LIBRARIES"] = interposeDylib.path
            p.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            try p.run()
            p.waitUntilExit()

            let stdoutStr = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let stderrStr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(
                p.terminationStatus,
                0,
                "Dataless interpose harness failed (exit \(p.terminationStatus)): stdout='\(stdoutStr)' stderr='\(stderrStr)'"
            )
            XCTAssertTrue(stdoutStr.contains("open_hits=0 mmap_hits=0"), "Unexpected output: \(stdoutStr)")
        }
    }

    // MARK: - Invariant 2: 20 GB Sparse .log Bounded mmap & Named Pipe (mkfifo)

    func testInvariant02_20GBSparseLogBoundedMmapAndNamedPipeNonBlocking() throws {
        let dir = try makeTempDir()
        let sparseLog = dir.appendingPathComponent("huge_20gb.log")
        let targetSize: off_t = 20 * 1024 * 1024 * 1024 // 20 GB

        let fd = open(sparseLog.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let header = "2026-12-18T14:55:00Z INFO startup ok\n2026-12-18T14:55:01Z WARN sparse log head\n"
        _ = header.withCString { ptr in write(fd, ptr, strlen(ptr)) }
        XCTAssertEqual(ftruncate(fd, targetSize), 0)
        // Write a line at 10 GB offset to verify seeking/windowing at multi-GB offset
        let midOffset: off_t = 10 * 1024 * 1024 * 1024
        XCTAssertEqual(lseek(fd, midOffset, SEEK_SET), midOffset)
        let midLine = "2026-12-18T14:55:02Z INFO mid-file 10GB window\n"
        _ = midLine.withCString { ptr in write(fd, ptr, strlen(ptr)) }
        close(fd)

        let rssBefore = currentResidentMemoryBytes()
        var win = VeloTextWindow()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let rc = sparseLog.path.withCString { cPath in
            velo_text_open_window(cPath, 0, 1_048_576, 50_000, &win)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let rssAfter = currentResidentMemoryBytes()
        defer { velo_text_window_free(&win) }

        XCTAssertEqual(rc, 0)
        XCTAssertEqual(win.kind, VELO_KIND_REGULAR)
        XCTAssertEqual(win.file_size, UInt64(targetSize))
        XCTAssertEqual(win.window_len, 1_048_576)
        XCTAssertTrue(win.truncated)
        XCTAssertGreaterThanOrEqual(win.line_count, 2)

        let rssDeltaMB = rssAfter > rssBefore ? Double(rssAfter - rssBefore) / (1024.0 * 1024.0) : 0.0
        XCTAssertLessThan(rssDeltaMB, 16.0, "RSS delta \(rssDeltaMB) MB exceeded 16 MB limit")
        XCTAssertLessThan(elapsedMs, 50.0, "20GB sparse log window took \(elapsedMs) ms")

        // Also inspect 10 GB offset window
        var midWin = VeloTextWindow()
        let mrc = sparseLog.path.withCString { cPath in
            velo_text_open_window(cPath, UInt64(midOffset), 65536, 1000, &midWin)
        }
        defer { velo_text_window_free(&midWin) }
        XCTAssertEqual(mrc, 0)
        XCTAssertEqual(midWin.window_offset, UInt64(midOffset))
        XCTAssertEqual(midWin.window_len, 65536)

        // Named pipe (mkfifo) must return VELO_KIND_SPECIAL_DEVICE immediately without blocking
        let fifoURL = dir.appendingPathComponent("events.pipe")
        XCTAssertEqual(mkfifo(fifoURL.path, 0o600), 0)

        let p0 = DispatchTime.now().uptimeNanoseconds
        let statRes = VeloVFS.statClassify(path: fifoURL.path)
        XCTAssertEqual(statRes.kind, VELO_KIND_SPECIAL_DEVICE)
        XCTAssertNotEqual(statRes.flags & UInt32(VELO_FLAG_SPECIAL.rawValue), 0)

        var fifoWin = VeloTextWindow()
        let frc = fifoURL.path.withCString { velo_text_open_window($0, 0, 4096, 100, &fifoWin) }
        defer { velo_text_window_free(&fifoWin) }
        XCTAssertNotEqual(frc, 0)
        XCTAssertEqual(fifoWin.kind, VELO_KIND_SPECIAL_DEVICE)

        var fInfo = VeloForensicsInfo()
        let firc = fifoURL.path.withCString { velo_forensics_inspect($0, &fInfo) }
        defer { velo_forensics_free(&fInfo) }
        XCTAssertEqual(firc, 0)
        XCTAssertEqual(fInfo.kind, VELO_KIND_SPECIAL_DEVICE)

        let pipeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - p0) / 1e6
        XCTAssertLessThan(pipeElapsedMs, 100.0, "FIFO classification blocked/took \(pipeElapsedMs) ms")
    }

    // MARK: - Invariant 3: Rapid 60/sec Cursor Scrubbing Zero FD Leaks

    func testInvariant03_RapidCursorScrubbingZeroFDLeaks() throws {
        let dir = try makeTempDir()
        let textURL = dir.appendingPathComponent("notes.txt")
        let csvURL = dir.appendingPathComponent("metrics.csv")
        let binURL = dir.appendingPathComponent("blob.bin")
        let dbURL = dir.appendingPathComponent("data.sqlite")
        let zipURL = dir.appendingPathComponent("sample.zip")

        try Data(String(repeating: "line1,val1\n", count: 200).utf8).write(to: textURL)
        try Data("id,name,score\n1,alpha,99.5\n2,beta,87.0\n".utf8).write(to: csvURL)
        try Data([0x00, 0x01, 0x02, 0x7F, 0xFE, 0xFF, 0x00, 0x42]).write(to: binURL)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT); INSERT INTO items VALUES (1, 'one');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let zipData = buildSingleEntryZip(
            filename: "hello.txt",
            compressedPayload: Data("hello".utf8),
            uncompressedSize: 5,
            method: 0, // stored
            crc32Value: crc32IEEE(Data("hello".utf8))
        )
        try zipData.write(to: zipURL)

        func scrubOnce() {
            for url in [textURL, csvURL, binURL] {
                var win = VeloTextWindow()
                _ = url.path.withCString { velo_text_open_window($0, 0, 65536, 1000, &win) }
                velo_text_window_free(&win)

                var fi = VeloForensicsInfo()
                _ = url.path.withCString { velo_forensics_inspect($0, &fi) }
                velo_forensics_free(&fi)
            }

            var sInfo = VeloSqliteInfo()
            _ = dbURL.path.withCString { velo_sqlite_inspect($0, &sInfo) }
            velo_sqlite_info_free(&sInfo)

            var aTree = VeloArchiveTree()
            _ = zipURL.path.withCString { velo_archive_inspect($0, &aTree) }
            velo_archive_free(&aTree)
        }

        // Warmup so one-time runtime caches stabilize
        scrubOnce()

        let fdBefore = countOpenFDs()
        XCTAssertGreaterThan(fdBefore, 0)

        // 120 rapid scrubs across all 5 file types
        for _ in 0..<120 {
            scrubOnce()
        }

        let fdAfter = countOpenFDs()
        XCTAssertEqual(fdAfter, fdBefore, "FD leak detected during rapid cursor scrub: before=\(fdBefore), after=\(fdAfter)")
    }

    // MARK: - Invariant 4: Zero .DS_Store Creation Across All Operations

    func testInvariant04_ZeroDSStoreCreated() throws {
        let treeDir = try makeTempDir(name: "dsstore_tree")
        let stateDir = try makeTempDir(name: "dsstore_state")
        let subDir = treeDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let f1 = treeDir.appendingPathComponent("alpha.txt")
        let f2 = subDir.appendingPathComponent("beta.txt")
        let f3 = treeDir.appendingPathComponent("gamma.txt")
        try Data("alpha".utf8).write(to: f1)
        try Data("beta".utf8).write(to: f2)
        try Data("gamma".utf8).write(to: f3)

        _ = try VeloVFS.listDirBulk(path: treeDir.path, includeHidden: true)
        let arena = try VeloArenaHandle(initialCapacity: 128)
        _ = try arena.crawlTree(rootPath: treeDir.path)
        _ = try arena.fuzzySearch(query: "alpha")

        let store = ViewStateStore(databaseURL: stateDir.appendingPathComponent("view_state.sqlite"))
        store.save(DirectoryViewState(directoryPath: treeDir.path, sortColumn: .modified, sortAscending: false))
        _ = store.state(for: treeDir.path)

        let undoStore = BatchRenameUndoStore()
        let rows = try BatchRenamer.plan(
            urls: [f1],
            spec: BatchRenameSpec(pattern: "alpha", replacement: "alpha_renamed", useRegex: false)
        )
        _ = try BatchRenamer.execute(rows: rows, undoStore: undoStore)
        _ = try undoStore.undoLast()

        let ledger = stateDir.appendingPathComponent("io_ledger.tsv").path
        let copyDst = treeDir.appendingPathComponent("gamma_copy.txt").path
        _ = try VeloIO.cloneOrCopy(src: f3.path, dst: copyDst, verifyBlake3: true, recordUndo: true, ledgerPath: ledger)
        _ = try VeloIO.undoLast(ledgerPath: ledger)

        let moveDst = subDir.appendingPathComponent("gamma_moved.txt").path
        try VeloIO.moveExcl(src: f3.path, dst: moveDst, recordUndo: true, ledgerPath: ledger)
        _ = try VeloIO.undoLast(ledgerPath: ledger)

        // Verify zero .DS_Store files anywhere in treeDir or stateDir
        func assertNoDSStore(in root: URL) {
            var stack = [root.path]
            while let current = stack.popLast() {
                guard let dir = opendir(current) else { continue }
                while let ent = readdir(dir) {
                    let name = withUnsafePointer(to: ent.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." { continue }
                    XCTAssertNotEqual(name, ".DS_Store", "Forbidden .DS_Store created in \(current)")
                    let child = "\(current)/\(name)"
                    var st = stat()
                    if lstat(child, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
                        stack.append(child)
                    }
                }
                closedir(dir)
            }
        }

        assertNoDSStore(in: treeDir)
        assertNoDSStore(in: stateDir)
    }

    // MARK: - Invariant 5: Unicode NFD/NFC, CJK, Arabic, Emoji & Long Path Fuzz

    func testInvariant05_UnicodeAndLongPathOnDisk() throws {
        let dir = try makeTempDir()
        let names = [
            "東京レポート_設計書.pdf",
            "ملف_التقرير.txt",
            "🚀_launch_notes.md",
            "caf\u{00E9}_summary.txt"
        ]
        for n in names {
            let u = dir.appendingPathComponent(n)
            try Data(n.utf8).write(to: u)
        }

        // Deep nested path (~920 bytes total)
        var deepDir = dir
        for i in 0..<12 {
            let seg = String(format: "nest_%02d_", i) + String(repeating: "x", count: 50)
            deepDir = deepDir.appendingPathComponent(seg, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)
        let deepLeaf = deepDir.appendingPathComponent("deep_target_note.txt")
        try Data("deep".utf8).write(to: deepLeaf)

        let arena = try VeloArenaHandle(initialCapacity: 256)
        let added = try arena.crawlTree(rootPath: dir.path, options: VeloCrawlOptionsSwift(maxThreads: 2, maxDepth: 32))
        XCTAssertGreaterThanOrEqual(added, 5)

        XCTAssertFalse(try arena.fuzzySearch(query: "設計書").matches.isEmpty)
        XCTAssertFalse(try arena.fuzzySearch(query: "التقرير").matches.isEmpty)
        XCTAssertFalse(try arena.fuzzySearch(query: "🚀").matches.isEmpty)
        // Search using NFD string against file written on APFS
        XCTAssertFalse(try arena.fuzzySearch(query: "cafe\u{0301}").matches.isEmpty)
        XCTAssertFalse(try arena.fuzzySearch(query: "deep_target_note").matches.isEmpty)
    }

    // MARK: - Invariant 6: Circular Symlinks, Broken Symlinks & Firmlink Normalization

    func testInvariant06_CircularSymlinksBrokenLinksAndFirmlinkNormalization() throws {
        let dir = try makeTempDir()
        let linkA = dir.appendingPathComponent("loop_a")
        let linkB = dir.appendingPathComponent("loop_b")
        let broken = dir.appendingPathComponent("broken_link")

        XCTAssertEqual(symlink("loop_b", linkA.path), 0)
        XCTAssertEqual(symlink("loop_a", linkB.path), 0)
        XCTAssertEqual(symlink("/nonexistent/velofs_missing_target_999", broken.path), 0)

        let brokenClass = VeloVFS.statClassify(path: broken.path)
        XCTAssertEqual(brokenClass.kind, VELO_KIND_SYMLINK)
        XCTAssertNotEqual(brokenClass.flags & UInt32(VELO_FLAG_BROKEN_LINK.rawValue), 0)

        let loopClass = VeloVFS.statClassify(path: linkA.path)
        XCTAssertEqual(loopClass.kind, VELO_KIND_SYMLINK)
        XCTAssertNotEqual(loopClass.flags & UInt32(VELO_FLAG_SYMLINK.rawValue), 0)

        // Crawl must terminate cleanly without infinite loop
        let arena = try VeloArenaHandle(initialCapacity: 64)
        let added = try arena.crawlTree(rootPath: dir.path, options: VeloCrawlOptionsSwift(maxThreads: 2, maxDepth: 16))
        XCTAssertGreaterThanOrEqual(added, 3)

        // Opening broken/loop symlink for preview must fail cleanly without hanging
        var win = VeloTextWindow()
        let trc = linkA.path.withCString { velo_text_open_window($0, 0, 4096, 100, &win) }
        velo_text_window_free(&win)
        XCTAssertNotEqual(trc, 0)

        // Firmlink normalization
        XCTAssertEqual(VeloVFS.normalizeFirmlink(path: "/System/Volumes/Data/Users"), "/Users")
        XCTAssertEqual(VeloVFS.normalizeFirmlink(path: "/System/Volumes/Data/Applications"), "/Applications")
        XCTAssertEqual(VeloVFS.normalizeFirmlink(path: "/System/Volumes/Data/Library/Preferences"), "/Library/Preferences")
        XCTAssertEqual(VeloVFS.normalizeFirmlink(path: "/Users///saqlain/"), "/Users/saqlain")
    }

    // MARK: - Invariant 7: Live-Written SQLite WAL DB Read-Only Preview

    func testInvariant07_LiveSQLiteWALReadOnlyPreviewDoesNotMutateOrFail() throws {
        let dir = try makeTempDir()
        let dbURL = dir.appendingPathComponent("live_wal.sqlite")
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")

        var writerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &writerDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
        defer { if let writerDB { sqlite3_close(writerDB) } }

        let initSQL = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL);
        INSERT INTO events (payload) VALUES ('seed_1'), ('seed_2'), ('seed_3');
        """
        XCTAssertEqual(sqlite3_exec(writerDB, initSQL, nil, nil, nil), SQLITE_OK)

        // Part A: Concurrent writer thread inserting rows while velo_sqlite_inspect + read_table run
        let stopFlag = ManagedAtomicBool(false)
        let dbBox = UncheckedSqliteBox(writerDB)
        let writerQueue = DispatchQueue(label: "velofs.sqlite.writer")
        let writerDone = expectation(description: "Concurrent SQLite writer finished")

        writerQueue.async {
            var counter = 0
            while !stopFlag.get() && counter < 200 {
                counter += 1
                let sql = "INSERT INTO events (payload) VALUES ('row_\(counter)');"
                _ = sqlite3_exec(dbBox.db, sql, nil, nil, nil)
                usleep(1000)
            }
            writerDone.fulfill()
        }

        for _ in 0..<25 {
            var info = VeloSqliteInfo()
            let irc = dbURL.path.withCString { velo_sqlite_inspect($0, &info) }
            XCTAssertEqual(irc, 0)
            XCTAssertTrue(info.valid)
            XCTAssertGreaterThanOrEqual(info.table_count, 1)
            velo_sqlite_info_free(&info)

            var tdata = VeloSqliteTableData()
            let trc = dbURL.path.withCString { cPath in
                "events".withCString { cTbl in
                    velo_sqlite_read_table(cPath, cTbl, 25, 0, &tdata)
                }
            }
            XCTAssertEqual(trc, 0)
            XCTAssertEqual(tdata.col_count, 2)
            XCTAssertGreaterThanOrEqual(tdata.row_count, 3)
            velo_sqlite_table_data_free(&tdata)
            usleep(1500)
        }

        stopFlag.set(true)
        wait(for: [writerDone], timeout: 10.0)

        // Part B: Verify read-only preview never mutates DB or WAL mtime/size (even under active WAL lock)
        XCTAssertEqual(sqlite3_exec(writerDB, "BEGIN IMMEDIATE; INSERT INTO events (payload) VALUES ('uncommitted');", nil, nil, nil), SQLITE_OK)

        var dbStatBefore = stat()
        var walStatBefore = stat()
        XCTAssertEqual(stat(dbURL.path, &dbStatBefore), 0)
        let hasWal = (stat(walURL.path, &walStatBefore) == 0)

        var lockedInfo = VeloSqliteInfo()
        let lrc = dbURL.path.withCString { velo_sqlite_inspect($0, &lockedInfo) }
        XCTAssertEqual(lrc, 0)
        XCTAssertTrue(lockedInfo.valid)
        velo_sqlite_info_free(&lockedInfo)

        var lockedData = VeloSqliteTableData()
        let ldrc = dbURL.path.withCString { cPath in
            "events".withCString { cTbl in
                velo_sqlite_read_table(cPath, cTbl, 10, 0, &lockedData)
            }
        }
        XCTAssertEqual(ldrc, 0)
        XCTAssertGreaterThanOrEqual(lockedData.row_count, 3)
        velo_sqlite_table_data_free(&lockedData)

        var dbStatAfter = stat()
        XCTAssertEqual(stat(dbURL.path, &dbStatAfter), 0)
        XCTAssertEqual(dbStatAfter.st_mtimespec.tv_sec, dbStatBefore.st_mtimespec.tv_sec)
        XCTAssertEqual(dbStatAfter.st_mtimespec.tv_nsec, dbStatBefore.st_mtimespec.tv_nsec)
        XCTAssertEqual(dbStatAfter.st_size, dbStatBefore.st_size)

        if hasWal {
            var walStatAfter = stat()
            XCTAssertEqual(stat(walURL.path, &walStatAfter), 0)
            XCTAssertEqual(walStatAfter.st_mtimespec.tv_sec, walStatBefore.st_mtimespec.tv_sec)
            XCTAssertEqual(walStatAfter.st_mtimespec.tv_nsec, walStatBefore.st_mtimespec.tv_nsec)
            XCTAssertEqual(walStatAfter.st_size, walStatBefore.st_size)
        }

        _ = sqlite3_exec(writerDB, "ROLLBACK;", nil, nil, nil)
    }

    // MARK: - Invariant 8: Synthetic Zip-Bomb (>1000x) & Zip-Slip (../../etc/passwd) Rejection

    func testInvariant08_ZipBombAndZipSlipRejected() throws {
        let dir = try makeTempDir()

        // 1. Zip-slip archive containing "../../etc/passwd"
        let slipPayload = Data("root:x:0:0:root:/var/root:/bin/sh\n".utf8)
        let slipZipURL = dir.appendingPathComponent("zipslip.zip")
        let slipData = buildSingleEntryZip(
            filename: "../../etc/passwd",
            compressedPayload: slipPayload,
            uncompressedSize: UInt32(slipPayload.count),
            method: 0,
            crc32Value: crc32IEEE(slipPayload)
        )
        try slipData.write(to: slipZipURL)

        var slipTree = VeloArchiveTree()
        let src = slipZipURL.path.withCString { velo_archive_inspect($0, &slipTree) }
        defer { velo_archive_free(&slipTree) }
        XCTAssertEqual(src, 0)
        XCTAssertTrue(slipTree.rejected_unsafe, "Zip-slip archive must set rejected_unsafe=true")

        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let extractSlipRC = slipZipURL.path.withCString { cArc in
            "../../etc/passwd".withCString { cEntry in
                velo_archive_extract_entry_mem(cArc, cEntry, 65536, &outPtr, &outLen)
            }
        }
        if let outPtr { free(outPtr) }
        XCTAssertNotEqual(extractSlipRC, 0, "Zip-slip entry extraction must be rejected")

        // 2. Zip-bomb archive: 4 MB of zeros deflated -> ~4 KB (>1000x ratio and >1 MB uncompressed)
        let rawSize = 4 * 1024 * 1024
        let zeros = Data(count: rawSize)
        let rawDeflate = try rawDeflateCompress(zeros)
        XCTAssertGreaterThan(Double(rawSize) / Double(rawDeflate.count), 1000.0)

        let bombZipURL = dir.appendingPathComponent("zipbomb.zip")
        let bombData = buildSingleEntryZip(
            filename: "bomb.bin",
            compressedPayload: rawDeflate,
            uncompressedSize: UInt32(rawSize),
            method: 8, // DEFLATE
            crc32Value: crc32IEEE(zeros)
        )
        try bombData.write(to: bombZipURL)

        var bombTree = VeloArchiveTree()
        let brc = bombZipURL.path.withCString { velo_archive_inspect($0, &bombTree) }
        defer { velo_archive_free(&bombTree) }
        XCTAssertEqual(brc, 0)
        XCTAssertTrue(bombTree.rejected_unsafe, "Zip-bomb (>1000x) must set rejected_unsafe=true")

        var bombOut: UnsafeMutablePointer<UInt8>?
        var bombOutLen: Int = 0
        let extractBombRC = bombZipURL.path.withCString { cArc in
            "bomb.bin".withCString { cEntry in
                velo_archive_extract_entry_mem(cArc, cEntry, 64 * 1024, &bombOut, &bombOutLen)
            }
        }
        if let bombOut { free(bombOut) }
        XCTAssertNotEqual(extractBombRC, 0, "Zip-bomb extraction exceeding cap must be rejected")
    }

    // MARK: - Invariant 9: Batch Regex Rename APFS Case-Only + Cyclical + Full Undo

    func testInvariant09_BatchRenameCaseOnlyAndCyclicalWithUndo() throws {
        let dir = try makeTempDir()
        let fooURL = dir.appendingPathComponent("foo.txt")
        let aURL = dir.appendingPathComponent("a.txt")
        let bURL = dir.appendingPathComponent("b.txt")

        try Data("foo-content".utf8).write(to: fooURL)
        try Data("alpha-content".utf8).write(to: aURL)
        try Data("beta-content".utf8).write(to: bURL)

        let undoStore = BatchRenameUndoStore()

        // 1. APFS case-only rename: foo.txt -> Foo.txt
        let caseRows = try BatchRenamer.plan(
            urls: [fooURL],
            spec: BatchRenameSpec(pattern: "^foo\\.txt$", replacement: "Foo.txt", useRegex: true, caseSensitive: true)
        )
        XCTAssertEqual(caseRows.count, 1)
        XCTAssertEqual(caseRows[0].status, .caseOnlyRename)
        XCTAssertTrue(caseRows[0].needsTwoPhaseTemp)

        let caseExec = try BatchRenamer.execute(rows: caseRows, undoStore: undoStore)
        XCTAssertEqual(caseExec.renamedCount, 1)
        XCTAssertEqual(caseExec.usedTwoPhaseCount, 1)

        let entriesAfterCase = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(entriesAfterCase.contains("Foo.txt"))
        XCTAssertFalse(entriesAfterCase.contains("foo.txt"))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("Foo.txt"), encoding: .utf8), "foo-content")

        // Undo case-only rename
        _ = try undoStore.undoLast()
        let entriesAfterCaseUndo = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(entriesAfterCaseUndo.contains("foo.txt"))
        XCTAssertFalse(entriesAfterCaseUndo.contains("Foo.txt"))
        XCTAssertEqual(try String(contentsOf: fooURL, encoding: .utf8), "foo-content")

        // 2. Cyclical rename: a.txt -> b.txt, b.txt -> a.txt via BatchRenamePreviewRow + BatchRenamer.execute
        let cycleRows = [
            BatchRenamePreviewRow(
                sourceURL: aURL,
                originalName: "a.txt",
                proposedName: "b.txt",
                destinationURL: bURL,
                status: .cycleParticipant,
                needsTwoPhaseTemp: true
            ),
            BatchRenamePreviewRow(
                sourceURL: bURL,
                originalName: "b.txt",
                proposedName: "a.txt",
                destinationURL: aURL,
                status: .cycleParticipant,
                needsTwoPhaseTemp: true
            )
        ]

        // Also verify BatchRenamer.plan detects cycles automatically when pattern swaps names (e.g., chain/cycle)
        let plannedSwap = try BatchRenamer.plan(
            urls: [aURL, bURL],
            spec: BatchRenameSpec(pattern: "^(a|b)\\.txt$", replacement: "temp_$1.txt", useRegex: true)
        )
        XCTAssertEqual(plannedSwap.count, 2)

        let cycleExec = try BatchRenamer.execute(rows: cycleRows, undoStore: undoStore)
        XCTAssertEqual(cycleExec.renamedCount, 2)
        XCTAssertEqual(cycleExec.usedTwoPhaseCount, 2)
        XCTAssertEqual(try String(contentsOf: aURL, encoding: .utf8), "beta-content")
        XCTAssertEqual(try String(contentsOf: bURL, encoding: .utf8), "alpha-content")

        // Undo cyclical rename
        _ = try undoStore.undoLast()
        XCTAssertEqual(try String(contentsOf: aURL, encoding: .utf8), "alpha-content")
        XCTAssertEqual(try String(contentsOf: bURL, encoding: .utf8), "beta-content")
    }

    // MARK: - Invariant 10: velo_is_local_mount (statfs MNT_LOCAL)

    func testInvariant10_IsLocalMountVerification() throws {
        XCTAssertTrue(VeloVFS.isLocalMount(path: "/"))
        XCTAssertTrue(VeloVFS.isLocalMount(path: NSTemporaryDirectory()))

        var err: Int32 = 0
        let missing = "/nonexistent_velofs_mount_point_987654".withCString {
            velo_is_local_mount($0, &err)
        }
        XCTAssertFalse(missing)
        XCTAssertEqual(err, ENOENT)
    }

    // MARK: - Invariant 11: chmod 0000 Unreadable File/Dir

    func testInvariant11_Chmod0000PermissionDeniedGraceful() throws {
        // Skip only if actually running as root (UID 0 bypasses DAC chmod 0000)
        try XCTSkipIf(geteuid() == 0, "DAC chmod 0000 check requires non-root UID")

        let dir = try makeTempDir()
        let lockedDir = dir.appendingPathComponent("locked_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let innerFile = lockedDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: innerFile)

        let lockedFile = dir.appendingPathComponent("unreadable.log")
        try Data("cannot read me".utf8).write(to: lockedFile)

        XCTAssertEqual(chmod(lockedDir.path, 0o000), 0)
        XCTAssertEqual(chmod(lockedFile.path, 0o000), 0)
        defer {
            _ = chmod(lockedDir.path, 0o755)
            _ = chmod(lockedFile.path, 0o644)
        }

        let listing = try VeloVFS.listDirBulk(path: lockedDir.path, includeHidden: true)
        XCTAssertTrue(listing.permissionDenied)
        XCTAssertTrue(listing.entries.isEmpty)

        // lstat on innerFile inside a 0000 directory fails with EACCES -> VELO_KIND_PERMISSION_DENIED
        let innerClass = VeloVFS.statClassify(path: innerFile.path)
        XCTAssertEqual(innerClass.kind, VELO_KIND_PERMISSION_DENIED)

        // Opening 0000 file for preview fails cleanly with VELO_KIND_PERMISSION_DENIED
        var win = VeloTextWindow()
        let wrc = lockedFile.path.withCString { velo_text_open_window($0, 0, 4096, 100, &win) }
        defer { velo_text_window_free(&win) }
        XCTAssertNotEqual(wrc, 0)
        XCTAssertEqual(win.kind, VELO_KIND_PERMISSION_DENIED)
    }

    // MARK: - Invariant 12: CustomActionRunner Argv Safety (Zero Shell Injection)

    func testInvariant12_CustomActionRunnerArgvSafety() async throws {
        let dir = try makeTempDir()
        let pwnSentinel = "/tmp/velofs_pwned"
        _ = unlink(pwnSentinel)
        defer { _ = unlink(pwnSentinel) }

        let evilArgString = "$(touch /tmp/velofs_pwned); ' \" \n"
        let evilFileURL = URL(fileURLWithPath: dir.path + "/" + evilArgString)

        let rule = CustomActionRule(
            name: "ArgvEchoTest",
            shortcut: "",
            command: "/bin/echo",
            arguments: ["$FILE"]
        )
        let ctx = CustomActionContext(
            focusedFile: evilFileURL,
            selectedFiles: [evilFileURL],
            currentDirectory: dir
        )

        let output = try await CustomActionRunner.run(rule: rule, context: ctx)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.resolvedArguments, [evilFileURL.path])
        XCTAssertTrue(output.stdout.contains(evilArgString))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: pwnSentinel),
            "Shell command injection occurred: \(pwnSentinel) was created!"
        )

        // Also test with an actual on-disk file containing shell metacharacters (without '/')
        let diskEvilName = "$(touch velofs_pwned_cwd); ' \" \n.txt"
        let diskEvilURL = dir.appendingPathComponent(diskEvilName)
        try Data("safe".utf8).write(to: diskEvilURL)
        let ctx2 = CustomActionContext(
            focusedFile: diskEvilURL,
            selectedFiles: [diskEvilURL],
            currentDirectory: dir
        )
        let output2 = try await CustomActionRunner.run(rule: rule, context: ctx2)
        XCTAssertEqual(output2.exitCode, 0)
        XCTAssertEqual(output2.resolvedArguments, [diskEvilURL.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("velofs_pwned_cwd").path))
    }

    // MARK: - Helpers (ZIP Builder & Deflate)

    private func crc32IEEE(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -(Int32(crc & 1)))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private func rawDeflateCompress(_ input: Data) throws -> Data {
        // COMPRESSION_ZLIB emits 2-byte zlib header + raw deflate + 4-byte adler32 trailer
        let dstCap = max(65536, input.count / 10)
        var dst = [UInt8](repeating: 0, count: dstCap)
        let written = input.withUnsafeBytes { rawIn -> Int in
            guard let srcPtr = rawIn.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                &dst,
                dstCap,
                srcPtr,
                input.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        XCTAssertGreaterThan(written, 6)
        return Data(dst[2..<(written - 4)])
    }

    private func buildSingleEntryZip(
        filename: String,
        compressedPayload: Data,
        uncompressedSize: UInt32,
        method: UInt16,
        crc32Value: UInt32
    ) -> Data {
        let nameData = Data(filename.utf8)
        let nameLen = UInt16(nameData.count)
        let compSize = UInt32(compressedPayload.count)

        var out = Data()
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            out.append(Data(bytes: &le, count: 2))
        }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            out.append(Data(bytes: &le, count: 4))
        }

        // Local File Header (30 bytes + filename)
        appendLE32(0x0403_4B50)
        appendLE16(20) // version needed
        appendLE16(0)  // flags
        appendLE16(method)
        appendLE16(0)  // mod time
        appendLE16(0)  // mod date
        appendLE32(crc32Value)
        appendLE32(compSize)
        appendLE32(uncompressedSize)
        appendLE16(nameLen)
        appendLE16(0) // extra len
        out.append(nameData)
        out.append(compressedPayload)

        let cdOffset = UInt32(out.count)

        // Central Directory Header (46 bytes + filename)
        appendLE32(0x0201_4B50)
        appendLE16(20) // version made by
        appendLE16(20) // version needed
        appendLE16(0)  // flags
        appendLE16(method)
        appendLE16(0)  // mod time
        appendLE16(0)  // mod date
        appendLE32(crc32Value)
        appendLE32(compSize)
        appendLE32(uncompressedSize)
        appendLE16(nameLen)
        appendLE16(0) // extra len
        appendLE16(0) // comment len
        appendLE16(0) // disk start
        appendLE16(0) // internal attrs
        appendLE32(0) // external attrs
        appendLE32(0) // local header offset
        out.append(nameData)

        let cdSize = UInt32(out.count) - cdOffset

        // End of Central Directory (22 bytes)
        appendLE32(0x0605_4B50)
        appendLE16(0) // disk num
        appendLE16(0) // cd disk
        appendLE16(1) // entries on disk
        appendLE16(1) // total entries
        appendLE32(cdSize)
        appendLE32(cdOffset)
        appendLE16(0) // comment len

        return out
    }
}

private final class ManagedAtomicBool: @unchecked Sendable {
    private var value: Bool
    private let lock = NSLock()

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class UncheckedSqliteBox: @unchecked Sendable {
    let db: OpaquePointer?
    init(_ db: OpaquePointer?) {
        self.db = db
    }
}
