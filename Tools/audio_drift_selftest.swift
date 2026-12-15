import Foundation
@main struct AudioDriftSelfTest {
    static func main() async {
        setbuf(stdout, nil)
        do {
            try AudioDriftChecks.timeline()
            print("PASS 5/30/60-minute clocks, both drift directions, source gaps and clock resets")
            try await AudioDriftChecks.backpressure()
            print("PASS temporary/permanent backpressure and concurrent finish")
            try await AudioDriftChecks.mixedSources()
            print("PASS two-source mix preserves start offsets, source gaps and short recordings")
            try await AudioDriftChecks.mixedSources(bitrate: .compact)
            print("PASS compact 32-kbit/s mix preserves two sources, offsets and gaps")
            try await AudioDriftChecks.segmentBoundaries()
            print("PASS continuous tone across resampling boundaries")
            try await AudioDriftChecks.export()
            print("PASS production normalizer → writer → export → decoded markers")
        } catch { print("FAIL \(error)"); exit(1) }
    }
}
