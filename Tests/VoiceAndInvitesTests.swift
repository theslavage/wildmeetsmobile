import Foundation
import XCTest
@testable import WildMeets

final class VoiceAndInvitesTests: XCTestCase {
    func testTranslationReplacesOriginalAtZero() {
        let mixer = VoiceMixer()
        mixer.configure(.init(enabled: true, original: 0, translated: 1))
        let translated: [Int16] = [2_000, -3_000, 900]
        mixer.append(translated.withUnsafeBytes { Data($0) })
        let original: [Float] = [7_000, 7_000, 7_000]
        XCTAssertEqual(process(mixer, original), [2_000, -3_000, 900])
        XCTAssertEqual(process(mixer, original), [0, 0, 0])
        mixer.configure(.init(enabled: false))
        XCTAssertEqual(process(mixer, original), original)
    }

    func testMixingUsesIndependentGains() {
        let mixer = VoiceMixer()
        mixer.configure(.init(enabled: true, original: 0.25, translated: 0.5))
        let translated: [Int16] = [4_000]
        mixer.append(translated.withUnsafeBytes { Data($0) })
        XCTAssertEqual(process(mixer, [8_000]), [4_000])
    }

    func testAcceptsDesktopInviteAndRoutesSignallingThroughMobileGateway() throws {
        let server = try ServerAddress("https://192.168.1.226:3544/")
        let slug = "6iEHi47iQ9ortonChFhdCO"
        XCTAssertEqual(try server.slug(from: "https://192.168.1.226:3542/join/\(slug)"), slug)
        XCTAssertEqual(try server.slug(from: "wildmeets://join/\(slug)"), slug)
        XCTAssertThrowsError(try server.slug(from: "https://example.test/join/\(slug)"))
        XCTAssertEqual(try server.mediaURL(for: "wss://192.168.1.226:3542"), "wss://192.168.1.226:3544")
    }

    private func process(_ mixer: VoiceMixer, _ original: [Float]) -> [Float] {
        var result = original
        result.withUnsafeMutableBufferPointer { samples in
            mixer.process(rate: 16_000, frames: samples.count, channels: 1) { _ in samples.baseAddress! }
        }
        return result
    }
}
