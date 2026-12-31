import CryptoKit
import EvooCore
import Foundation
import TinyASR

/// Telegram's TinyASR (Apache-2.0): int4 speech models of ~32 MB, one per small group of languages, on the CPU.
/// About 2.5× faster than Parakeet and ~100 MB of memory, but less accurate in English — it's what gives Evoo the
/// languages Parakeet doesn't speak, and an option for English.
public final class TinyASREngine: SpeechEngine, @unchecked Sendable {
    public let id = ASREngineID.tiny
    public let pack: TinyPack

    private let lock = NSLock()
    private var models: Models?

    public init(pack: TinyPack) { self.pack = pack }

    public var isLoaded: Bool { lock.withLock { models != nil } }

    public func load(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !isLoaded else { return }
        try await TinyPackStore.install(pack, progress: progress)
        let loaded = try await Task.detached(priority: .userInitiated) { [pack] in try Models(pack) }.value
        lock.withLock { models = loaded }
        progress(1)
    }

    public func transcribe(_ samples: [Float], language: DictationLanguage) async throws -> String {
        guard let models = lock.withLock({ self.models }) else { throw EngineError.notLoaded }
        // The language can change a moment before its pack is ready: never read Tamil with the French model.
        guard pack.codes.contains(language.code) else { throw EngineError.notLoaded }
        return try await Task.detached(priority: .userInitiated) {
            try models.transcribe(samples, code: language.code)
        }.value
    }

    /// Any language of this pack, to warm it up with.
    var warmUpLanguage: DictationLanguage? { DictationLanguage.allCases.first { $0.tinyPack == pack } }

    public func unload() async { lock.withLock { models = nil } }

    /// Owns the C models. A transcription keeps it alive, so unloading can't free it halfway through.
    private final class Models: @unchecked Sendable {
        let pointer: OpaquePointer

        init(_ pack: TinyPack) throws {
            var error = [CChar](repeating: 0, count: 512)
            guard let p = tinyasr_load_file(pack.file.path, TinyPack.vadFile.path, &error, error.count) else {
                throw TinyPackStore.Failure(String(cString: error))
            }
            var cores: Int32 = 4
            var size = MemoryLayout<Int32>.size
            sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0)
            tinyasr_set_threads(p, UInt32(max(1, min(cores, 4))))
            pointer = p
        }

        deinit { tinyasr_free(pointer) }

        func transcribe(_ samples: [Float], code: String) throws -> String {
            // Half a second of silence around the speech: without it the model misses short commands ("Mute.").
            let quiet = [Float](repeating: 0, count: 8_000)
            let padded = quiet + samples + quiet
            var error = [CChar](repeating: 0, count: 512)
            guard let file = tinyasr_file_new(pointer, code, 0, &error, error.count) else {
                throw TinyPackStore.Failure(String(cString: error))
            }
            defer { tinyasr_file_free(file) }
            padded.withUnsafeBufferPointer { tinyasr_file_push(file, $0.baseAddress, $0.count) }
            tinyasr_file_finish(file)
            var text = ""
            while let json = tinyasr_file_next(file) {
                for word in try JSONDecoder().decode([Word].self, from: Data(String(cString: json).utf8)) {
                    if !text.isEmpty, word.join != true { text += " " }
                    text += word.text
                }
            }
            // "…" is how the model marks a sentence it thinks isn't finished; nobody dictated it.
            if text.hasSuffix("...") { text = String(text.dropLast(3)) }
            return text
        }
    }

    private struct Word: Decodable {
        let text: String
        let join: Bool?
    }
}

/// Downloads language packs, checks each against its pinned SHA-256, and unpacks it.
public enum TinyPackStore {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    public static func isInstalled(_ pack: TinyPack) -> Bool {
        [pack.file, TinyPack.vadFile].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func install(_ pack: TinyPack, progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: TinyPack.folder, withIntermediateDirectories: true)
        try await fetch(TinyPack.vadURL, sha256: TinyPack.vad.sha256, to: TinyPack.vadFile) { _ in }
        try await fetch(pack.url, sha256: pack.sha256, to: pack.file, progress: progress)
    }

    private static func fetch(_ url: URL, sha256: String, to file: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws
    {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) else { return }
        let packed = fm.temporaryDirectory.appendingPathComponent("evoo-\(UUID().uuidString).gz")
        let unpacked = packed.appendingPathExtension("out")
        defer { for f in [packed, unpacked] { try? fm.removeItem(at: f) } }
        let delegate = DownloadProgress(progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (temp, _) = try await session.download(from: url)
        try fm.moveItem(at: temp, to: packed)
        let digest = SHA256.hash(data: try Data(contentsOf: packed, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw Failure("The language download was corrupted. Please try again.") }
        fm.createFile(atPath: unpacked.path, contents: nil)
        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", packed.path]
        gunzip.standardOutput = try FileHandle(forWritingTo: unpacked)
        try gunzip.run()
        gunzip.waitUntilExit()
        guard gunzip.terminationStatus == 0 else { throw Failure("Couldn't unpack the language download.") }
        // Moved into place only when complete, so a half-written pack is never mistaken for an installed one.
        try fm.moveItem(at: unpacked, to: file)
    }

    private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_: URLSession, downloadTask _: URLSessionDownloadTask, didWriteData _: Int64,
                        totalBytesWritten written: Int64, totalBytesExpectedToWrite total: Int64)
        {
            if total > 0 { report(Double(written) / Double(total)) }
        }
        func urlSession(_: URLSession, downloadTask _: URLSessionDownloadTask, didFinishDownloadingTo _: URL) {}
    }
}
