import Cocoa
import FlutterMacOS
import Testing
@testable import novel_reader

struct RunnerTests {
  @Test func dictionaryChannelNameMatchesContract() {
    #expect(SystemDictionaryPlugin.channelName == "com.novelreader/system_dictionary")
  }

  @Test func dictionaryUrlEncodesChineseTerms() {
    let url = SystemDictionaryPlugin.makeDictionaryURL(for: "  静阅  ")
    #expect(url != nil)
    #expect(url?.scheme == "dict")
  }

  @Test func dictionaryUrlRejectsBlankInput() {
    #expect(SystemDictionaryPlugin.makeDictionaryURL(for: "   ") == nil)
  }
}
