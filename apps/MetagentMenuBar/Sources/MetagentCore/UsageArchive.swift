import Darwin
import Foundation

enum UsageArchive {
    static func matches(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && name.hasSuffix(".jsonl.zst")
    }

    // A private, unlinked scratch file keeps the ordinary bounded JSONL reader
    // seekable without expanding any session into the user's Codex directory.
    static func open(path: String) throws -> UnsafeMutablePointer<FILE> {
        let candidates = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
        guard let binary = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw NSError(domain: "MetagentSkillUsage", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Compressed usage history requires zstd. Omit --include-archives or install zstd."
            ])
        }
        guard let file = tmpfile() else { throw CocoaError(.fileWriteUnknown) }
        let pipe = Pipe()
        let decoder = Process()
        decoder.executableURL = URL(fileURLWithPath: binary)
        decoder.arguments = ["-qdc", "--", path]
        decoder.standardOutput = pipe
        decoder.standardInput = FileHandle.nullDevice
        decoder.standardError = FileHandle.nullDevice
        let finished = DispatchGroup()
        finished.enter()
        decoder.terminationHandler = { _ in finished.leave() }
        do {
            try decoder.run()
            defer {
                try? pipe.fileHandleForReading.close()
                finished.wait()
            }
            var bytes = 0
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 256 * 1024), !chunk.isEmpty {
                bytes += chunk.count
                guard bytes <= 3 * 1024 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                let written = chunk.withUnsafeBytes { fwrite($0.baseAddress, 1, $0.count, file) }
                guard written == chunk.count else { throw CocoaError(.fileWriteUnknown) }
            }
            finished.wait()
            guard decoder.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
            guard fflush(file) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return file
        } catch {
            fclose(file)
            throw error
        }
    }
}
