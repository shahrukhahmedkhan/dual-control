#if canImport(Darwin)
    import CMembership
    import Darwin
    import DualControlCore
    import Foundation

    /// D19: takes one principal's ACL entries off a tree, as the owner, without root. Only entries whose qualifier is
    /// that principal's UUID go: no other entry, no mode, owner or file content changes. Walks never follow a link;
    /// what a link points to is cleaned separately, because the copy-paste setup before D16 used `chmod -R +a`, which
    /// put the agent's entry on link targets, even outside the Developer folder. Those walks descend only into
    /// folders the owner owns, as that setup could only change the owner's own files. Blocking.
    public struct AgentACLCleaner: Sendable {
        /// What a clean did.
        public struct Summary: Sendable, Equatable {
            /// Entries removed.
            public var entriesRemoved = 0
            /// Files and folders that had one.
            public var itemsChanged = 0
            /// Items with an entry the owner may not change (the agent's own files), the first few by path.
            public var notChanged: [String] = []
            /// How many there were in all.
            public var notChangedCount = 0
            /// Link targets outside the tree that were cleaned.
            public var linkTargets = 0
            /// Folders that could not be read.
            public var unreadable = 0
            /// True if stopped before the end.
            public var cancelled = false
        }

        /// What happened on one item.
        enum Strip: Equatable {
            /// No entry for the principal.
            case none
            /// That many entries removed.
            case removed(Int)
            /// It has entries for the principal, and they could not be removed.
            case failed
        }

        let principal: uuid_t
        let owner: uid_t

        /// A cleaner for the entries naming `principal`, run by `owner` (only tests pass another).
        public init(principal: uuid_t, owner: uid_t = getuid()) {
            self.principal = principal
            self.owner = owner
        }

        /// The directory UUID of `user`, while the user exists.
        public static func principal(ofUser user: String) -> uuid_t? { SetupCheck.uuid(ofUser: user) }

        /// Cleans `root` (resolved) and everything in it except `skipping` (resolved), then every link target the
        /// walk met outside `root` and `skipping`. `onProgress` gets the number of items seen, now and then.
        public func clean(
            root: String,
            skipping: [String],
            isCancelled: () -> Bool = { false },
            onProgress: (Int) -> Void = { _ in }
        ) -> Summary {
            var summary = Summary()
            var seen = 0
            var links: [String] = []
            var walked: [String] = [root]
            let fenced = skipping + [root]
            guard
                walk(
                    root,
                    ownedOnly: false,
                    skipping: skipping,
                    summary: &summary,
                    seen: &seen,
                    links: &links,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
            else { return summary }
            while !links.isEmpty {
                let link = links.removeFirst()
                guard let target = RealPath.resolve(link), target != "/",
                    !fenced.contains(where: { Self.isSameOrInside(target, $0) }),
                    !walked.contains(where: { Self.isSameOrInside(target, $0) })
                else { continue }
                walked.append(target)
                summary.linkTargets += 1
                guard
                    walk(
                        target,
                        ownedOnly: true,
                        skipping: fenced,
                        summary: &summary,
                        seen: &seen,
                        links: &links,
                        isCancelled: isCancelled,
                        onProgress: onProgress
                    )
                else { return summary }
            }
            return summary
        }

        /// One walk with fts, physical (links are reported, never followed) and on one volume. Returns false if
        /// cancelled.
        private func walk(
            _ start: String,
            ownedOnly: Bool,
            skipping: [String],
            summary: inout Summary,
            seen: inout Int,
            links: inout [String],
            isCancelled: () -> Bool,
            onProgress: (Int) -> Void
        ) -> Bool {
            guard let path = strdup(start) else { return true }
            defer { free(path) }
            var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
            guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
                summary.unreadable += 1
                return true
            }
            defer { fts_close(fts) }
            while let entry = fts_read(fts) {
                let item = String(cString: entry.pointee.fts_path)
                switch Int32(entry.pointee.fts_info) {
                case FTS_D:
                    if skipping.contains(where: { Self.isSameOrInside(item, $0) })
                        || (ownedOnly && entry.pointee.fts_statp.pointee.st_uid != owner)
                    {
                        fts_set(fts, entry, Int32(FTS_SKIP))
                        continue
                    }
                    record(Self.strip(item, principal: principal), item, &summary)
                case FTS_F, FTS_DEFAULT:
                    record(Self.strip(item, principal: principal), item, &summary)
                case FTS_SL, FTS_SLNONE:
                    links.append(item)
                case FTS_DNR, FTS_ERR, FTS_NS:
                    summary.unreadable += 1
                default:
                    continue
                }
                seen += 1
                if seen % 2000 == 0 {
                    onProgress(seen)
                    if isCancelled() {
                        summary.cancelled = true
                        return false
                    }
                }
            }
            return true
        }

        /// `path` is `folder` or inside it; both resolved, so bytes are compared.
        static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
            path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }

        private func record(_ strip: Strip, _ path: String, _ summary: inout Summary) {
            switch strip {
            case .none: break
            case .removed(let count):
                summary.entriesRemoved += count
                summary.itemsChanged += 1
            case .failed:
                summary.notChangedCount += 1
                if summary.notChanged.count < 5 { summary.notChanged.append(path) }
            }
        }

        /// Removes every entry naming `principal` from `path` itself, never through a link.
        static func strip(_ path: String, principal: uuid_t) -> Strip {
            guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return .none }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var removed = 0
            while let entry = firstEntry(in: acl, naming: principal) {
                guard acl_delete_entry(acl, entry) == 0 else { return .failed }
                removed += 1
            }
            guard removed > 0 else { return .none }
            return acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 ? .removed(removed) : .failed
        }

        private static func firstEntry(in acl: acl_t, naming principal: uuid_t) -> acl_entry_t? {
            var wanted = principal
            var entry: acl_entry_t?
            var which = ACL_FIRST_ENTRY.rawValue
            while acl_get_entry(acl, Int32(which), &entry) == 0, let current = entry {
                which = ACL_NEXT_ENTRY.rawValue
                guard let qualifier = acl_get_qualifier(current) else { continue }
                let matches = withUnsafeBytes(of: &wanted) { bytes in
                    memcmp(qualifier, bytes.baseAddress, MemoryLayout<uuid_t>.size) == 0
                }
                acl_free(qualifier)
                if matches { return current }
            }
            return nil
        }
    }
#endif
