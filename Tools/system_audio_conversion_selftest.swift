import Darwin
import Foundation

@main
struct SystemAudioConversionSelfTest {
    static func main() async {
        let cases: [(String, () throws -> Void)] = [
            ("interleaved signal", { try AudioConversionChecks.verifyConversion(layout: .interleaved, silent: false) }),
            ("interleaved silence", { try AudioConversionChecks.verifyConversion(layout: .interleaved, silent: true) }),
            ("planar signal", { try AudioConversionChecks.verifyConversion(layout: .planar, silent: false) }),
            ("planar silence", { try AudioConversionChecks.verifyConversion(layout: .planar, silent: true) }),
            ("mic preserves source clocks", { try MicNormalizationChecks.verifySourceTimestamps() }),
            ("invalid layouts", { try AudioConversionChecks.verifyInvalidLayouts() })
        ]
        var failures = 0
        var total = 7
        let micCases: [(String, () async throws -> Void)] = [
            ("mic mono passthrough", MicNormalizationChecks.verifyMonoPassthrough),
            ("mic 3ch to mono", MicNormalizationChecks.verifyThreeChannelsToMono),
            ("mic 1ch to 3ch switch", MicNormalizationChecks.verifyOneToThreeSwitch),
            ("mic 3ch to 1ch switch", MicNormalizationChecks.verifyThreeToOneSwitch),
            ("mic sample rate switch", MicNormalizationChecks.verifySampleRateSwitch),
            ("mic timestamps monotonic", MicNormalizationChecks.verifyTimestampsStayMonotonic)
        ]
        total += micCases.count
        for (name, run) in micCases {
            do {
                try await run()
                print("PASS \(name)")
            } catch {
                failures += 1
                print("FAIL \(name): \(error.localizedDescription)")
            }
        }
        for (name, run) in cases {
            do {
                try run()
                print("PASS \(name)")
            } catch {
                failures += 1
                print("FAIL \(name): \(error.localizedDescription)")
            }
        }

        do {
            let result = try await AudioConversionChecks.verifyWriter()
            print("PASS production TrackWriter: \(result)")
        } catch {
            failures += 1
            print("FAIL production TrackWriter: \(error.localizedDescription)")
        }

        if failures == 0 {
            print("All \(total) checks passed using the production converter, normalizer and writer.")
        } else {
            print("\(failures) of \(total) checks failed.")
            exit(EXIT_FAILURE)
        }
    }
}
