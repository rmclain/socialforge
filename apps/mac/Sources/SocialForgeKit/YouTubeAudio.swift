import Foundation

/// Downloads a song's audio from a YouTube (or other yt-dlp supported) link on this Mac, as MP3,
/// so it can be a recipe's source audio. Uses the person's own `yt-dlp` and `ffmpeg`
/// (Homebrew: `brew install yt-dlp ffmpeg`); nothing is bundled.
public enum YouTubeAudio {
    public enum Failure: Error, Equatable, LocalizedError {
        case notALink, noYtDlp, noFFmpeg, failed(String), noFile

        public var errorDescription: String? {
            switch self {
            case .notALink: "Paste a full link, like https://www.youtube.com/watch?v=…"
            case .noYtDlp: "yt-dlp is not installed on this Mac. Install it with “brew install yt-dlp ffmpeg deno”, or use the YouTube recipe, which downloads on the ComfyUI machine."
            case .noFFmpeg: "ffmpeg is not installed on this Mac. Install it with “brew install ffmpeg”."
            case .failed(let why): "The download failed: \(why)"
            case .noFile: "yt-dlp finished but wrote no audio file."
            }
        }
    }

    /// The link as a URL when it is an http(s) address. Bare "youtu.be/…" and "www.youtube.com/…" get https.
    public static func link(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://"), t.hasPrefix("youtu") || t.hasPrefix("www.") || t.hasPrefix("music.youtube") || t.hasPrefix("m.youtube") { t = "https://" + t }
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = u.host, host.contains(".") else { return nil }
        return u
    }

    /// True for youtube.com, youtu.be, music.youtube.com and m.youtube.com links.
    public static func isYouTube(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    /// Where a command-line tool lives: Homebrew and user folders first (apps launched from Finder
    /// get a short PATH), then PATH.
    public static func locate(_ tool: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                              exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/bin", "/opt/local/bin"]
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for d in dirs where !d.isEmpty {
            let p = (d as NSString).appendingPathComponent(tool)
            if exists(p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }

    /// yt-dlp's arguments: best audio, converted to MP3, one video only (never the playlist a link may carry),
    /// cut to `start`…`start + length` seconds when given. The finished file's path is printed last.
    public static func arguments(url: URL, start: Int = 0, length: Int = 0, folder: URL, ffmpeg: URL?) -> [String] {
        var args = ["--no-playlist", "--no-colors", "--newline", "--restrict-filenames",
                    "-f", "bestaudio/best", "-x", "--audio-format", "mp3", "--audio-quality", "0",
                    "-o", folder.appending(path: "%(title).80B [%(id)s].%(ext)s").path,
                    "--print", "after_move:filepath"]
        if let ffmpeg { args += ["--ffmpeg-location", ffmpeg.deletingLastPathComponent().path] }
        let s = max(0, start), l = max(0, length)
        if s > 0 || l > 0 {
            args += ["--download-sections", "*\(s)-\(l > 0 ? String(s + l) : "inf")", "--force-keyframes-at-cuts"]
        }
        return args + [url.absoluteString]
    }

    /// "[download]  42.3% of 3.2MiB …" → 0.423.
    public static func progress(in line: String) -> Double? {
        guard line.hasPrefix("[download]"), let pct = line.range(of: #"(\d+(?:\.\d+)?)%"#, options: .regularExpression) else { return nil }
        return Double(line[pct].dropLast()).map { min(1, $0 / 100) }
    }

    /// Downloads to `folder` and returns the MP3. Cancelling the task stops yt-dlp.
    public static func download(_ url: URL, start: Int = 0, length: Int = 0, to folder: URL,
                                onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        guard let ytdlp = locate("yt-dlp") else { throw Failure.noYtDlp }
        guard let ffmpeg = locate("ffmpeg") else { throw Failure.noFFmpeg }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = ytdlp
        proc.arguments = arguments(url: url, start: start, length: length, folder: folder, ffmpeg: ffmpeg)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ([ffmpeg.deletingLastPathComponent().path] + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        proc.environment = env
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err

        let collected = Collected()
        out.fileHandleForReading.readabilityHandler = { h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline).map(String.init) {
                if let p = progress(in: line) { onProgress(p) } else { collected.add(out: line) }
            }
        }
        err.fileHandleForReading.readabilityHandler = { h in collected.add(err: String(decoding: h.availableData, as: UTF8.self)) }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, Error>) in
                proc.terminationHandler = { p in c.resume(returning: p.terminationStatus) }
                do { try proc.run() } catch { proc.terminationHandler = nil; c.resume(throwing: Failure.failed(error.localizedDescription)) }
            }
        } onCancel: {
            if proc.isRunning { proc.terminate() }
        }
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        try Task.checkCancellation()
        guard status == 0 else {
            let why = collected.errorText.split(whereSeparator: \.isNewline).last { $0.contains("ERROR") } ?? collected.errorText.split(whereSeparator: \.isNewline).last ?? "yt-dlp exited with \(status)"
            throw Failure.failed(String(why).replacingOccurrences(of: "ERROR: ", with: ""))
        }
        // The printed path, or else the newest MP3 in the folder.
        if let path = collected.lines.last(where: { $0.hasSuffix(".mp3") }), FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let mp3s = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "mp3" }
        guard let newest = mp3s.max(by: { a, b in
            ((try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }) else { throw Failure.noFile }
        return newest
    }

    /// Output lines gathered from the pipes' background queues.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var out: [String] = []
        private var err = ""
        func add(out line: String) { lock.withLock { out.append(line.trimmingCharacters(in: .whitespaces)) } }
        func add(err text: String) { lock.withLock { err += text } }
        var lines: [String] { lock.withLock { out } }
        var errorText: String { lock.withLock { err } }
    }
}
