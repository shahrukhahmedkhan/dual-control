#if canImport(Darwin)
    import Darwin
    import Foundation
    import ImageIO
    import Testing

    @testable import DualControlSandbox

    /// D29: the DMG window. tools/release/dmg-layout.swift writes the volume's .DS_Store from fixed values; it is run
    /// here on a folder laid out like the image, and the file is read back with a reader of its own (the format as
    /// Finder writes it: a buddy-allocated B-tree of records).
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let release = repo.appendingPathComponent("tools/release")

    /// One record: the file it is about, its code, its type and its raw value.
    private struct Record: Equatable {
        let name: String
        let code: String
        let type: String
        let value: Data
    }

    private struct Reader {
        let bytes: [UInt8]

        func u32(_ at: Int) throws -> Int {
            try #require(at + 4 <= bytes.count, "read past the end at \(at)")
            return bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
        }

        func text(_ at: Int, _ count: Int) -> String { String(decoding: bytes[at..<(at + count)], as: UTF8.self) }

        /// The records, in file order. Offsets count from byte 4.
        func records() throws -> [Record] {
            #expect(try u32(0) == 1)
            #expect(text(4, 4) == "Bud1")
            let info = try u32(8) + 4
            #expect(try u32(12) == 2048 && u32(16) + 4 == info)
            let count = try u32(info)
            var blocks: [(offset: Int, size: Int)] = []
            for index in 0..<count {
                let address = try u32(info + 8 + 4 * index)
                blocks.append((address & ~0x1F, 1 << (address & 0x1F)))
            }
            // Block 0 is the allocator's own block, at the offset the header names.
            #expect(blocks.first?.offset == info - 4)
            var at = info + 8 + 4 * ((count + 255) / 256 * 256)
            #expect(try u32(at) == 1)
            #expect(bytes[at + 4] == 4 && text(at + 5, 4) == "DSDB")
            let dsdb = try blocks[u32(at + 9)].offset + 4
            at += 13
            // The 32 free lists, then nothing used overlaps anything free.
            var free: [(Int, Int)] = []
            for level in 0..<32 {
                let entries = try u32(at)
                for entry in 0..<entries { free.append((try u32(at + 4 + 4 * entry), 1 << level)) }
                at += 4 + 4 * entries
            }
            let used = [(0, 32)] + blocks.map { ($0.offset, $0.size) }
            for (start, size) in used {
                #expect(start % size == 0, "a block at \(start) is not aligned to its size \(size)")
                for (other, length) in free {
                    #expect(start + size <= other || other + length <= start, "block \(start) is also free")
                }
            }
            let root = try u32(dsdb)
            #expect(try u32(dsdb + 4) == 0, "one leaf, no levels above it")
            let total = try u32(dsdb + 8)
            #expect(try u32(dsdb + 16) == 0x1000)
            var node = blocks[root].offset + 4
            #expect(try u32(node) == 0, "a leaf")
            let inNode = try u32(node + 4)
            #expect(inNode == total)
            node += 8
            var found: [Record] = []
            for _ in 0..<inNode {
                let length = try u32(node)
                let units = stride(from: node + 4, to: node + 4 + 2 * length, by: 2).map {
                    UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])
                }
                node += 4 + 2 * length
                let code = text(node, 4)
                let type = text(node + 4, 4)
                node += 8
                let value: Data
                switch type {
                case "long", "shor", "type":
                    value = Data(bytes[node..<(node + 4)])
                    node += 4
                case "blob":
                    let size = try u32(node)
                    value = Data(bytes[(node + 4)..<(node + 4 + size)])
                    node += 4 + size
                default:
                    Issue.record("unexpected type \(type)")
                    return found
                }
                found.append(
                    Record(name: String(decoding: units, as: UTF16.self), code: code, type: type, value: value)
                )
            }
            return found
        }
    }

    private func plist(_ data: Data) throws -> [String: Any] {
        try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func theWindowIsLaidOutFromFixedValues() throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent("dc-dmg-layout-\(getpid())")
        try FileManager.default.createDirectory(
            at: volume.appendingPathComponent(".background"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: volume) }
        try FileManager.default.createDirectory(
            at: volume.appendingPathComponent("DualControl.app"),
            withIntermediateDirectories: true
        )
        #expect(symlink("/Applications", volume.appendingPathComponent("Applications").path) == 0)
        let picture = volume.appendingPathComponent(".background/background.tiff")
        try FileManager.default.copyItem(at: release.appendingPathComponent("dmg/background.tiff"), to: picture)

        let result = try #require(
            Subprocess.run([
                "/usr/bin/xcrun", "swift", release.appendingPathComponent("dmg-layout.swift").path, volume.path,
            ])
        )
        #expect(result.status == 0, "\(result.output)")
        let file = try Data(contentsOf: volume.appendingPathComponent(".DS_Store"))
        let records = try Reader(bytes: Array(file)).records()

        // Sorted as Finder looks them up: the folder's own records, then each item's.
        #expect(
            records.map { "\($0.name) \($0.code)" } == [
                ". bwsp", ". icvp", ". pBBk", ". vSrn", ". vstl", "Applications Iloc", "DualControl.app Iloc",
            ]
        )
        func record(_ name: String, _ code: String) throws -> Record {
            try #require(records.first { $0.name == name && $0.code == code })
        }
        let window = try plist(record(".", "bwsp").value)
        #expect(window["WindowBounds"] as? String == "{{200, 120}, {600, 400}}")
        for key in ["ShowToolbar", "ShowSidebar", "ShowStatusBar", "ShowPathbar"] {
            #expect(window[key] as? Bool == false, "\(key)")
        }
        let view = try plist(record(".", "icvp").value)
        #expect(view["backgroundType"] as? Int == 2)
        #expect(view["iconSize"] as? Double == 128)
        #expect(view["arrangeBy"] as? String == "none")
        #expect((view["backgroundImageAlias"] as? Data)?.isEmpty == false)
        // The bookmark finds the picture, and carries no sandbox extension.
        let bookmark = try record(".", "pBBk").value
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale)
        #expect(resolved.resolvingSymlinksInPath().path == picture.resolvingSymlinksInPath().path)
        #expect(!String(decoding: bookmark, as: UTF8.self).contains("com.apple.app-sandbox"))
        #expect(try record(".", "vstl").value == Data("icnv".utf8))
        // Icon centres: the app on the left, Applications on the right, on the arrow's line.
        func centre(_ name: String) throws -> [UInt32] {
            let data = try record(name, "Iloc").value
            #expect(data.count == 16)
            return stride(from: 0, to: 8, by: 4).map { at in data[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        }
        #expect(try centre("DualControl.app") == [150, 190])
        #expect(try centre("Applications") == [450, 190])
    }

    /// The committed picture: one TIFF, the window's size at 1× and 2×.
    @Test func theBackgroundFitsTheWindow() throws {
        let url = release.appendingPathComponent("dmg/background.tiff")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        var sizes: [[Int]] = []
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
            sizes.append([
                properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
                properties[kCGImagePropertyPixelHeight] as? Int ?? 0,
            ])
        }
        #expect(sizes == [[600, 400], [1200, 800]])
    }

    /// make-dmg.sh: read-write image, the layout written into it, then the compressed image, and the result checked.
    /// Finder is never scripted.
    @Test func makeDMGLaysOutTheWindowWithoutFinder() throws {
        let text = try String(contentsOfFile: release.appendingPathComponent("make-dmg.sh").path, encoding: .utf8)
        let order = [
            "/bin/cp \"$repo/tools/release/dmg/background.tiff\" \"$work/stage/.background/background.tiff\"",
            "-format UDRW", "/usr/bin/hdiutil attach -quiet -readwrite", "dmg-layout.swift\" \"$mounted\"",
            "/usr/bin/hdiutil detach", "/usr/bin/hdiutil convert -quiet \"$work/rw.dmg\" -format UDZO",
            "\".DS_Store .background Applications DualControl.app \"",
            "/usr/bin/cmp -s \"$repo/tools/release/dmg/background.tiff\"",
        ]
        var last = text.startIndex
        for step in order {
            let found = try #require(text.range(of: step, range: last..<text.endIndex), "\(step)")
            last = found.upperBound
        }
        #expect(text.contains("work=$(/usr/bin/mktemp -d /tmp/dc-dmg.XXXXXX)"))
        #expect(text.contains("volume=\"/Volumes/Dual Control $version\""))
        #expect(!text.contains("osascript") && !text.contains("Finder\""))
        #expect(!text.contains("bookmarkData(options: [],"))
    }
#endif
