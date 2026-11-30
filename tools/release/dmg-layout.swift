// Dual Control: the DMG window's layout (D29). make-dmg.sh runs it on the image while it is mounted read-write:
//
//     /usr/bin/xcrun swift tools/release/dmg-layout.swift <mounted volume>
//
// It writes the volume's .DS_Store: a 600 × 400 window without toolbar or sidebar, 128-point icons, the app on the
// left and the Applications link on the right, and .background/background.tiff (from tools/release/dmg) behind
// them. Finder reads the window from that file; nothing here drives Finder, so the same inputs give the same layout.
// The picture is named twice, the way Finder itself does: as an alias (older Finder) and as a bookmark (newer).
// Both are made from the mounted volume, so they point into the image, not into the build folder; make-dmg.sh mounts
// it where a downloaded copy mounts, /Volumes/<its name>, so the path they hold is the one a user's Mac has too.
import CoreServices
import Foundation

let window = (x: 200, y: 120, width: 600, height: 400)
let iconSize = 128.0
// Icon centres, in points from the window's top left.
let positions = ["DualControl.app": (x: 150, y: 190), "Applications": (x: 450, y: 190)]
let background = ".background/background.tiff"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dmg-layout: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("usage: dmg-layout.swift <mounted volume>") }
let volume = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let picture = volume.appendingPathComponent(background)
guard FileManager.default.fileExists(atPath: picture.path) else { fail("\(picture.path) is missing") }
for name in positions.keys where !FileManager.default.fileExists(atPath: volume.appendingPathComponent(name).path) {
    // The Applications link points outside the image, so only the link itself is checked.
    var info = stat()
    if lstat(volume.appendingPathComponent(name).path, &info) != 0 { fail("\(name) is missing in \(volume.path)") }
}

// MARK: - The picture, as an alias and as a bookmark

// Swift does not import the alias calls (deprecated, still in CoreServices), so they are looked up by name.
typealias Handle = UnsafeMutablePointer<UnsafeMutableRawPointer?>
typealias NewAliasFromPath =
    @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>, UInt32, UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<UInt8>?
    ) -> Int32
typealias GetHandleSize = @convention(c) (Handle) -> Int
typealias DisposeHandle = @convention(c) (Handle) -> Void

func symbol<T>(_ name: String, _: T.Type) -> T {
    guard let found = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { fail("\(name) is not available") }
    return unsafeBitCast(found, to: T.self)
}

func aliasData(_ path: String) -> Data {
    let newAlias = symbol("FSNewAliasFromPath", NewAliasFromPath.self)
    var handle: Handle?
    guard newAlias(nil, path, 0, &handle, nil) == 0, let handle, let record = handle.pointee else {
        fail("no alias could be made for \(path)")
    }
    defer { symbol("DisposeHandle", DisposeHandle.self)(handle) }
    return Data(bytes: record, count: symbol("GetHandleSize", GetHandleSize.self)(handle))
}

let alias = aliasData(picture.path)
// Without a sandbox extension: the bookmark names the file, nothing of the Mac that made it.
guard
    let bookmark = try? picture.bookmarkData(
        options: [.withoutImplicitSecurityScope],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
    )
else { fail("no bookmark could be made for \(picture.path)") }

// MARK: - The records

enum Value {
    case blob(Data)
    case long(UInt32)
    case type(String)
}

struct Record {
    let name: String
    let code: String
    let value: Value
}

func plist(_ object: [String: Any]) -> Data {
    guard let data = try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0) else {
        fail("a property list could not be made")
    }
    return data
}

func location(_ x: Int, _ y: Int) -> Data {
    var data = Data()
    for value in [UInt32(x), UInt32(y), 0xFFFF_FFFF, 0xFFFF_FFFF] {
        withUnsafeBytes(of: value.bigEndian) { data += $0 }
    }
    return data
}

var records = [
    Record(
        name: ".",
        code: "bwsp",
        value: .blob(
            plist([
                "WindowBounds": "{{\(window.x), \(window.y)}, {\(window.width), \(window.height)}}",
                "ShowToolbar": false, "ShowStatusBar": false, "ShowPathbar": false, "ShowSidebar": false,
                "ContainerShowSidebar": false, "ShowTabView": false, "SidebarWidth": 0,
            ])
        )
    ),
    Record(
        name: ".",
        code: "icvp",
        value: .blob(
            plist([
                "viewOptionsVersion": 1, "backgroundType": 2, "backgroundImageAlias": alias,
                "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
                "iconSize": iconSize, "textSize": 13.0, "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
                "labelOnBottom": true, "showIconPreview": true, "showItemInfo": false, "arrangeBy": "none",
                "scrollPositionX": 0.0, "scrollPositionY": 0.0,
            ])
        )
    ),
    Record(name: ".", code: "pBBk", value: .blob(bookmark)),
    Record(name: ".", code: "vSrn", value: .long(1)),
    Record(name: ".", code: "vstl", value: .type("icnv")),
]
for (name, at) in positions { records.append(Record(name: name, code: "Iloc", value: .blob(location(at.x, at.y)))) }
// Finder looks records up in this order: name without case, then the code as bytes.
records.sort { a, b in
    let (left, right) = (a.name.lowercased(), b.name.lowercased())
    return left != right ? left < right : Array(a.code.utf8).lexicographicallyPrecedes(Array(b.code.utf8))
}

// MARK: - The file: one leaf node of records in Finder's buddy-allocated B-tree

func u32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
func fourCC(_ text: String) -> Data { Data(text.utf8) }

func encode(_ record: Record) -> Data {
    let name = Array(record.name.utf16)
    var data = u32(name.count)
    for unit in name { withUnsafeBytes(of: unit.bigEndian) { data += $0 } }
    data += fourCC(record.code)
    switch record.value {
    case .blob(let blob): data += fourCC("blob") + u32(blob.count) + blob
    case .long(let value): data += fourCC("long") + u32(Int(value))
    case .type(let code): data += fourCC("type") + fourCC(code)
    }
    return data
}

let leaf = records.reduce(u32(0) + u32(records.count)) { $0 + encode($1) }
guard leaf.count <= 4096 else { fail("the records do not fit in one node") }

// Buddy allocation, as Finder does it: free lists by size, each block at a multiple of its size, the 32-byte
// header first at 0. Offsets count from byte 4 of the file.
var free: [[Int]] = Array(repeating: [], count: 32)
free[31] = [0]
func allocate(_ size: Int) -> Int {
    let width = Int.bitWidth - (size - 1).leadingZeroBitCount
    var level = width
    while free[level].isEmpty { level += 1 }
    let offset = free[level].removeFirst()
    // Split down to the size asked for, keeping the lower half each time.
    while level > width {
        level -= 1
        free[level].append(offset + (1 << level))
        free[level].sort()
    }
    return offset
}
_ = allocate(32)
let infoOffset = allocate(2048)
let dsdbOffset = allocate(32)
let leafOffset = allocate(4096)
func address(_ offset: Int, _ size: Int) -> Int { offset | (Int.bitWidth - 1 - size.leadingZeroBitCount) }

// The B-tree: the leaf is the root, no levels above it.
let dsdb = u32(2) + u32(0) + u32(records.count) + u32(1) + u32(0x1000)
// The allocator's own block: three blocks (itself, DSDB, the leaf), padded to 256 addresses, the table of contents,
// and the 32 free lists.
var info = u32(3) + u32(0)
for (offset, size) in [(infoOffset, 2048), (dsdbOffset, 32), (leafOffset, 4096)] { info += u32(address(offset, size)) }
info += Data(count: 4 * (256 - 3))
info += u32(1) + Data([4]) + fourCC("DSDB") + u32(1)
for list in free { info = list.reduce(info + u32(list.count)) { $0 + u32($1) } }
guard info.count <= 2048 else { fail("the allocator block does not fit") }

var body = Data(count: leafOffset + 4096)
// The same 16 bytes Finder and other writers put after the header.
let header =
    fourCC("Bud1") + u32(infoOffset) + u32(2048) + u32(infoOffset)
    + Data([0, 0, 0x10, 0x0C, 0, 0, 0, 0x87, 0, 0, 0x20, 0x0B, 0, 0, 0, 0])
body.replaceSubrange(0..<header.count, with: header)
body.replaceSubrange(infoOffset..<(infoOffset + info.count), with: info)
body.replaceSubrange(dsdbOffset..<(dsdbOffset + dsdb.count), with: dsdb)
body.replaceSubrange(leafOffset..<(leafOffset + leaf.count), with: leaf)

let file = volume.appendingPathComponent(".DS_Store")
do {
    try (u32(1) + body).write(to: file)
} catch {
    fail("\(file.path) could not be written: \(error)")
}
print("wrote \(file.path): \(records.count) records")
