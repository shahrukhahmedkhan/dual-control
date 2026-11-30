#if canImport(Darwin)
    import DualControlCore
    import Foundation

    /// Downloads the pinned Python archive for the owner (`PythonToolchain`, D17) from GitHub over HTTPS. Runs in the
    /// app, as the owner, outside the gatekeeper: it only fetches a file, nothing runs. `PythonToolchainStore.install`
    /// then checks it against the pinned SHA-256 before anything unpacks it.
    public enum PythonDownload {
        /// Why a download failed.
        public struct Problem: Error, Equatable, CustomStringConvertible {
            /// Why, for the owner and the audit log.
            public let description: String
        }

        /// Downloads the archive; it is moved to a new file in `folder`, whose path is returned.
        public static func fetch(into folder: String) async -> Result<String, Problem> {
            guard let url = URL(string: PythonToolchain.archiveURL) else {
                return .failure(Problem(description: "the release URL is not valid"))
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieAcceptPolicy = .never
            configuration.urlCache = nil
            configuration.timeoutIntervalForResource = 900
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            do {
                let (temporary, response) = try await session.download(from: url)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    return .failure(Problem(description: "Python \(PythonToolchain.version) could not be downloaded"))
                }
                let file = folder + "/python-\(PythonToolchain.version)-\(UInt32.random(in: .min ... .max)).tar.gz"
                try FileManager.default.moveItem(at: temporary, to: URL(fileURLWithPath: file))
                return .success(file)
            } catch {
                return .failure(Problem(description: "the download failed: \(error.localizedDescription)"))
            }
        }
    }
#endif
