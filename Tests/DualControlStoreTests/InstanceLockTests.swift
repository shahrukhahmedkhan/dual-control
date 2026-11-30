#if canImport(Darwin)
    import Darwin
    import Foundation
    import Testing

    @testable import DualControlStore

    @Test func onlyOneInstanceHoldsTheLock() throws {
        var template = Array("/tmp/dc-lock-XXXXXX".utf8CString)
        let root = try #require(mkdtemp(&template).map { String(cString: $0) })
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = root + "/DualControl/instance.lock"

        var first = try InstanceLock.acquire(path)
        #expect(first != nil)
        #expect(try InstanceLock.acquire(path) == nil)
        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(lstat(root + "/DualControl", &info) == 0 && info.st_mode & 0o777 == 0o700)

        first = nil
        #expect(try InstanceLock.acquire(path) != nil)
    }

    @Test func aLinkInPlaceOfTheLockIsRefused() throws {
        var template = Array("/tmp/dc-lock-XXXXXX".utf8CString)
        let root = try #require(mkdtemp(&template).map { String(cString: $0) })
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(mkdir(root + "/DualControl", 0o700) == 0)
        #expect(symlink(root + "/elsewhere", root + "/DualControl/instance.lock") == 0)
        #expect(throws: (any Error).self) { try InstanceLock.acquire(root + "/DualControl/instance.lock") }
    }
#endif
