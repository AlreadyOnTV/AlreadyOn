#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import AlreadyOnCore

final class ScopedPlaylistTests: XCTestCase {
    private let token = "lease_-123"

    func testServerPlaylistsKeepTimingAndOnlyLocalNames() throws {
        let master = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-STREAM-INF:BANDWIDTH=1700000,RESOLUTION=640x360,CODECS="avc1.64001f,mp4a.40.2"
        stream-0.m3u8?token=\(token)
        #EXT-X-STREAM-INF:BANDWIDTH=5200000,RESOLUTION=1280x720
        stream-1.m3u8?token=\(token)
        """
        let media = """
        #EXTM3U
        #EXT-X-TARGETDURATION:2
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXTINF:2.000000,
        #EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00.000+0000
        segment-1-000000007.ts?token=\(token)
        #EXT-X-ENDLIST

        """
        for playlist in [master, media, media.replacingOccurrences(of: "segment-1-", with: "segment-")] {
            let expected = playlist.replacingOccurrences(of: "?token=\(token)", with: "")
            for input in [playlist, playlist.replacingOccurrences(of: "\n", with: "\r\n")] {
                XCTAssertEqual(try ScopedPlaylist.rewrite(Data(input.utf8), token: token), Data(expected.utf8))
            }
        }
    }

    func testOneUnsafeEntryRejectsTheWholePlaylist() {
        let child = "stream-0.m3u8?token=\(token)"
        for line in [
            "https://media.test/\(child)", "//media.test/\(child)", "../\(child)", "%2e%2e/\(child)",
            "stream-0.m3u8", "stream-0.m3u8?token=wrong", "\(child)&token=\(token)", "\(child)#extra",
            "segment-00000001.ts?token=\(token)", "segment-11-000000001.ts?token=\(token)",
            "stream-10.m3u8?token=\(token)", "index.m3u8?token=\(token)",
            "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"", "#EXT-X-MAP:URI=\"init\"",
            "#EXT-X-STREAM-INF:BANDWIDTH=42,URI=\"other\"", "#EXTINF:2,\r\(child)"
        ] {
            let data = Data("#EXTM3U\n\(child)\n\(line)\n".utf8)
            XCTAssertThrowsError(try ScopedPlaylist.rewrite(data, token: token)) { error in
                guard case PlaybackProblem.invalidMedia = error else { return XCTFail("Unexpected error") }
            }
        }
    }

    func testRejectsMalformedPlaylists() {
        for data in [Data([0xff]), Data("#EXTM3U\n".utf8), Data("stream-1.m3u8?token=\(token)".utf8)] {
            XCTAssertThrowsError(try ScopedPlaylist.rewrite(data, token: token))
        }
    }
}
#endif
