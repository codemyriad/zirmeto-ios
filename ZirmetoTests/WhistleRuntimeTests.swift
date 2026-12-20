import XCTest
import CryptoKit
import ZirmetoWhistle

/// D-1662 / D-1665: Whistle weights and exclusive Needle runtime are retired and must not ship in the app bundle,
/// while shared Silero VAD v6.3 remains bundled and hash-verified.
final class WhistleRuntimeTests: XCTestCase {
    func testRetiredWhistleWeightsAndRuntimeAreNotBundledWhileSharedSileroVADRemains() async throws {
        let bundle = Bundle.main
        let resources = try XCTUnwrap(bundle.resourceURL)
        let whistleDir = resources.appendingPathComponent("Whistle", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: whistleDir.appendingPathComponent("whistle.cact").path),
                       "Retired Whistle weights must not ship in the app bundle")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.bundleURL.appendingPathComponent("Frameworks/ZirmetoWhistleRuntime.framework").path),
                       "Retired Whistle runtime must not ship in the app bundle")
        let verified = await WhistleRuntime.verifyBundle(bundle)
        XCTAssertFalse(verified, "Bundle verification must reject absent retired Whistle runtime/weights")
        let vad = try Data(contentsOf: whistleDir.appendingPathComponent("silero-vad-6.3.onnx"), options: .mappedIfSafe)
        XCTAssertEqual(vad.count, 2_204_103)
        XCTAssertEqual(SHA256.hash(data: vad).map { String(format: "%02x", $0) }.joined(),
                       "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31")
    }
}
