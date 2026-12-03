import Foundation
import Testing
@testable import SocialForgeKit

@Suite("Source song from a link")
struct YouTubeAudioTests {
    @Test func readsLinks() {
        #expect(YouTubeAudio.link("https://www.youtube.com/watch?v=abc")?.host == "www.youtube.com")
        #expect(YouTubeAudio.link("  youtu.be/abc ")?.absoluteString == "https://youtu.be/abc")
        #expect(YouTubeAudio.link("www.youtube.com/watch?v=abc")?.scheme == "https")
        #expect(YouTubeAudio.link("not a link") == nil)
        #expect(YouTubeAudio.link("ftp://example.com/a.mp3") == nil)
        #expect(YouTubeAudio.isYouTube(URL(string: "https://music.youtube.com/watch?v=a")!))
        #expect(YouTubeAudio.isYouTube(URL(string: "https://youtu.be/a")!))
        #expect(!YouTubeAudio.isYouTube(URL(string: "https://notyoutube.com/a")!))
    }

    @Test func argumentsMakeOneMP3AndCut() {
        let folder = URL(fileURLWithPath: "/tmp/out")
        let url = URL(string: "https://youtu.be/a?list=PL1")!
        let plain = YouTubeAudio.arguments(url: url, folder: folder, ffmpeg: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"))
        #expect(plain.contains("--no-playlist") && plain.contains("mp3") && plain.last == url.absoluteString)
        #expect(!plain.contains("--download-sections"))
        #expect(plain.contains("/opt/homebrew/bin"))
        let cut = YouTubeAudio.arguments(url: url, start: 30, length: 60, folder: folder, ffmpeg: nil)
        #expect(cut.contains("*30-90"))
        let tail = YouTubeAudio.arguments(url: url, start: 45, folder: folder, ffmpeg: nil)
        #expect(tail.contains("*45-inf"))
    }

    @Test func readsProgress() {
        #expect(YouTubeAudio.progress(in: "[download]  42.5% of 3.20MiB at 1.2MiB/s ETA 00:02") == 0.425)
        #expect(YouTubeAudio.progress(in: "[download] 100% of 3.20MiB") == 1)
        #expect(YouTubeAudio.progress(in: "[ExtractAudio] Destination: a.mp3") == nil)
    }

    @Test func findsToolsOutsideAShortPath() {
        let found = YouTubeAudio.locate("yt-dlp", environment: ["HOME": "/Users/x", "PATH": "/usr/bin"]) { $0 == "/opt/homebrew/bin/yt-dlp" }
        #expect(found?.path == "/opt/homebrew/bin/yt-dlp")
        #expect(YouTubeAudio.locate("yt-dlp", environment: ["PATH": "/usr/bin"]) { _ in false } == nil)
    }
}
