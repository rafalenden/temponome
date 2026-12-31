import XCTest
@testable import Temponome

final class PreferencesTests: XCTestCase {
    func test_audio_source_defaults_to_system_audio_and_persists() {
        // Tests run inside the app, so put the user's own choice back afterwards.
        let key = "audioSource"
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(Preferences.audioSource, .systemAudio)
        Preferences.audioSource = .microphone
        XCTAssertEqual(Preferences.audioSource, .microphone)
        UserDefaults.standard.set("unknown", forKey: key)
        XCTAssertEqual(Preferences.audioSource, .systemAudio)
    }

    func test_audio_source_menu_selects_one_source_and_saves_it() throws {
        let delegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let menu = try XCTUnwrap(delegate.statusBarController).audioSourceMenu
        XCTAssertEqual(menu.items.map(\.title), ["System Audio", "Microphone"])
        let original = try XCTUnwrap(AudioSource.allCases.firstIndex(of: Preferences.audioSource))
        defer { menu.performActionForItem(at: original) }

        for (index, source) in [(1, AudioSource.microphone), (0, .systemAudio)] {
            menu.performActionForItem(at: index)
            XCTAssertEqual(Preferences.audioSource, source)
            XCTAssertEqual(menu.items.map(\.state), menu.items.indices.map { $0 == index ? .on : .off })
        }
    }
}
