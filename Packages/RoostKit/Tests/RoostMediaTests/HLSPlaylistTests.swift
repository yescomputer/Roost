import Foundation
import RoostMedia
import Testing

struct HLSPlaylistTests {
  let base = URL(string: "https://video.example.invalid/path/master.m3u8?token=synthetic")!
  @Test func masterKeepsQuotedCommasRelativeURLsAndDefaultAudio() throws {
    let result = try HLSPlaylist.parse(
      """
      #EXTM3U
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English, default",DEFAULT=YES,URI="../audio/index.m3u8"
      #EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360,CODECS="avc1.42e01e,mp4a.40.2",AUDIO="a"
      low/index.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080,AUDIO="a"
      high/index.m3u8
      """, base: base)
    guard case .master(let variants, let audio) = result else {
      Issue.record("Expected master")
      return
    }
    #expect(variants.first?.url.path == "/path/high/index.m3u8")
    #expect(variants.first?.audioGroup == "a" && audio.first?.isDefault == true)
    #expect(audio.first?.url?.path == "/audio/index.m3u8")
  }

  @Test func embeddedDefaultAudioRenditionWithoutURIIsPreservedOverAlternateRendition() throws {
    let result = try HLSPlaylist.parse(
      """
      #EXTM3U
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Original",DEFAULT=YES,AUTOSELECT=YES
      #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Spanish",DEFAULT=NO,URI="alt/es.m3u8"
      #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080,AUDIO="a"
      high/index.m3u8
      """, base: base)
    guard case .master(_, let audio) = result else {
      Issue.record("Expected master")
      return
    }
    try #require(audio.count == 2)
    #expect(audio[0].group == "a" && audio[0].isDefault && audio[0].url == nil)
    #expect(
      audio[1].group == "a" && !audio[1].isDefault && audio[1].url?.path == "/path/alt/es.m3u8")
  }
  @Test func rangesAndInitializationRetainTheirExactResourceIdentity() throws {
    let result = try HLSPlaylist.parse(
      """
      #EXTM3U
      #EXT-X-MAP:URI="packed.mp4",BYTERANGE="100@0"
      #EXTINF:1,
      #EXT-X-BYTERANGE:200@100
      packed.mp4
      #EXTINF:1,
      #EXT-X-BYTERANGE:300
      packed.mp4
      #EXT-X-ENDLIST
      """, base: base)
    guard case .media(let segments) = result else {
      Issue.record("Expected media")
      return
    }
    #expect(segments.count == 2 && segments[0].initialization?.range?.length == 100)
    #expect(segments[1].resource.range?.offset == 300 && segments[1].resource.range?.length == 300)
  }
  @Test func malformedRangesMissingDurationsAndInsecureResourcesFailClosed() {
    for text in [
      "#EXTM3U\n#EXTINF:\nx.ts\n#EXT-X-ENDLIST",
      "#EXTM3U\nx.ts\n#EXT-X-ENDLIST",
      "#EXTM3U\n#EXTINF:1,\nfile:///tmp/secret\n#EXT-X-ENDLIST",
      "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:20\nx.ts\n#EXT-X-ENDLIST",
      "#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:20@9223372036854775800\nx.ts\n#EXT-X-ENDLIST",
      "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=4,AUDIO=\"broken\nx.m3u8",
    ] {
      #expect(throws: HLSFailure.self) { try HLSPlaylist.parse(text, base: base) }
    }
  }
  @Test func liveEncryptionAndDiscontinuitiesHaveExplicitFailures() {
    #expect(throws: HLSFailure.liveStream) {
      try HLSPlaylist.parse("#EXTM3U\n#EXTINF:1,\nx.ts", base: base)
    }
    #expect(throws: HLSFailure.encryptedStream) {
      try HLSPlaylist.parse("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key\"", base: base)
    }
    #expect(throws: HLSFailure.unsupportedLayout) {
      try HLSPlaylist.parse(
        "#EXTM3U\n#EXTINF:1,\nx.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:1,\ny.ts\n#EXT-X-ENDLIST",
        base: base)
    }
  }
  /// A byte order mark, low-latency parts beside full segments and an empty quoted attribute
  /// are all valid playlists.
  @Test func byteOrderMarkPartsAndEmptyQuotedValuesAreAccepted() throws {
    let result = try HLSPlaylist.parse(
      "\u{FEFF}#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\",NAME=\"\"\n"
        + "#EXT-X-PART:DURATION=0.5,URI=\"part0.mp4\"\n#EXTINF:1,\nfull0.mp4\n"
        + "#EXT-X-PART:DURATION=0.5,URI=\"part1.mp4\"\n#EXTINF:1,\nfull1.mp4\n#EXT-X-ENDLIST",
      base: base)
    guard case .media(let segments) = result else {
      Issue.record("Expected media")
      return
    }
    #expect(segments.map(\.resource.url.lastPathComponent) == ["full0.mp4", "full1.mp4"])
    #expect(throws: HLSFailure.invalidPlaylist) {
      try HLSPlaylist.parse("#EXTM3U\n#EXT-X-MAP:URI=\n#EXT-X-ENDLIST", base: base)
    }
  }
}
