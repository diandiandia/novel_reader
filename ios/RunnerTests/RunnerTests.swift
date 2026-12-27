import Flutter
import Testing
import UIKit
@testable import Runner

struct RunnerTests {
  @Test func dictionaryChannelNameMatchesContract() {
    #expect(SystemDictionaryPlugin.channelName == "com.novelreader/system_dictionary")
  }

  @Test func dictionaryNormalizeTermTrimsAndRejectsBlank() {
    #expect(SystemDictionaryPlugin.normalizeTerm("  书局  ") == "书局")
    #expect(SystemDictionaryPlugin.normalizeTerm("   ") == nil)
  }

  @Test func backgroundAudioModeIsEnabledForLockScreenTts() {
    let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
    #expect(modes.contains("audio"))
  }
}
