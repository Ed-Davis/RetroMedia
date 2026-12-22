import XCTest
@testable import RetroMediaCore

/// Images can come from anywhere, so exporting one must never write outside the folder chosen.
final class ExportSafetyTests: XCTestCase {
    private var temp: URL!
    private var out: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("RetroMediaSafety-\(UUID().uuidString)")
        out = temp.appendingPathComponent("out")
        outside = temp.appendingPathComponent("outside")
        for f in [out!, outside!] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    // MARK: A small CD image with whatever names and sizes we like

    private struct Record {
        var name: String
        var lba: Int
        var size: Int
        var isFolder = false
    }

    private func le(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }

    private func bytes(_ r: Record) -> [UInt8] {
        let name = Array(r.name.utf8)
        var b = [UInt8](repeating: 0, count: 33) + name
        if b.count % 2 != 0 { b.append(0) }
        b[0] = UInt8(b.count)
        b.replaceSubrange(2..<6, with: le(r.lba))
        b.replaceSubrange(10..<14, with: le(r.size))
        b[25] = r.isFolder ? 0x02 : 0
        b[32] = UInt8(name.count)
        return b
    }

    /// Sector 18 is the top level, 19 another folder, 20 holds "hello".
    private func medium(top: [Record], inner: [Record] = []) throws -> ISOMedium {
        var image = [UInt8](repeating: 0, count: 21 * 2048)
        func put(_ b: [UInt8], at o: Int) { image.replaceSubrange(o..<o + b.count, with: b) }
        put([1] + Array("CD001".utf8), at: 16 * 2048)
        put(le(21), at: 16 * 2048 + 80)
        put(bytes(Record(name: "\0", lba: 18, size: 2048, isFolder: true)), at: 16 * 2048 + 156)
        put([255] + Array("CD001".utf8), at: 17 * 2048)
        put(top.flatMap(bytes), at: 18 * 2048)
        put(inner.flatMap(bytes), at: 19 * 2048)
        put(Array("hello".utf8), at: 20 * 2048)
        let url = temp.appendingPathComponent("\(UUID().uuidString).iso")
        try Data(image).write(to: url)
        return try ISOMedium(url: url)
    }

    private func names(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    private func export(_ m: ISOMedium, _ conflict: ConflictChoice, limits: TransferLimits = .standard) throws -> TransferReport {
        MediaTransfer.export(try m.list(.root), from: m, to: out, conflict: conflict, limits: limits)
    }

    private let hello = Record(name: "HELLO.TXT", lba: 20, size: 5)

    // MARK: Tests

    func testAnOrdinaryImageStillExports() throws {
        let m = try medium(top: [hello, Record(name: "SUB", lba: 19, size: 2048, isFolder: true)], inner: [hello])
        let report = try export(m, .keepBoth)
        XCTAssertEqual(report.failed, [])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("SUB/HELLO.TXT")), Data("hello".utf8))
        // Replace merges into the folder and replaces the file.
        try Data("old".utf8).write(to: out.appendingPathComponent("SUB/HELLO.TXT"))
        XCTAssertEqual(try export(m, .replace).failed, [])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("SUB/HELLO.TXT")), Data("hello".utf8))
        XCTAssertEqual(try names(in: out), ["HELLO.TXT", "SUB"])
    }

    func testNamesThatMeanSomewhereElseAreRefused() throws {
        for conflict in [ConflictChoice.replace, .keepBoth, .skip] {
            let m = try medium(top: [Record(name: "..", lba: 19, size: 2048, isFolder: true),
                                     Record(name: "../ESCAPE.TXT", lba: 20, size: 5)], inner: [hello])
            let report = try export(m, conflict)
            XCTAssertEqual(report.failed.count, 1, "\(report)")
            XCTAssertEqual(Set(try names(in: temp).filter { !$0.hasSuffix(".iso") }), ["out", "outside"])
        }
        XCTAssertThrowsError(try MediaTransfer.macName(""))
        XCTAssertThrowsError(try MediaTransfer.macName("."))
        XCTAssertThrowsError(try MediaTransfer.macName("a\0b"))
        XCTAssertEqual(try MediaTransfer.macName("a/../b"), "a:..:b")
    }

    func testLinksAlreadyThereAreNeverFollowed() throws {
        let fm = FileManager.default
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("mine".utf8).write(to: precious)
        try fm.createSymbolicLink(at: out.appendingPathComponent("SUB"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: out.appendingPathComponent("HELLO.TXT"), withDestinationURL: precious)
        try fm.createSymbolicLink(at: out.appendingPathComponent("NEW.TXT"), withDestinationURL: outside.appendingPathComponent("made.txt"))
        let m = try medium(top: [hello, Record(name: "NEW.TXT", lba: 20, size: 5),
                                 Record(name: "SUB", lba: 19, size: 2048, isFolder: true)], inner: [hello])
        let report = try export(m, .replace)
        XCTAssertEqual(report.failed, [])
        XCTAssertEqual(try names(in: outside), ["precious.txt"])
        XCTAssertEqual(try Data(contentsOf: precious), Data("mine".utf8))
        XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("SUB 2/HELLO.TXT").path))
    }

    func testFoldersInsideThemselvesStop() throws {
        let loop = Record(name: "LOOP", lba: 19, size: 2048, isFolder: true)
        let m = try medium(top: [loop], inner: [loop, hello])
        XCTAssertEqual(try export(m, .keepBoth).failed.count, 1)
        XCTAssertEqual(try names(in: out.appendingPathComponent("LOOP")), ["HELLO.TXT"])
    }

    func testSizesPastTheEndAndLimits() throws {
        let huge = try medium(top: [Record(name: "HUGE.BIN", lba: 20, size: 0x7FFF_FFFF)])
        XCTAssertEqual(try export(huge, .keepBoth).failed.count, 1)

        var limits = TransferLimits()
        limits.items = 2
        let many = try medium(top: (1...5).map { Record(name: "F\($0).TXT", lba: 20, size: 5) })
        let report = try export(many, .keepBoth, limits: limits)
        XCTAssertEqual(report.copied.count, 2)
        XCTAssertEqual(report.failed.count, 1, "stops once, rather than failing for every file")
    }
}
