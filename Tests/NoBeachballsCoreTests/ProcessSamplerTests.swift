import Darwin
import XCTest
@testable import NoBeachballsCore

final class ProcessSamplerTests: XCTestCase {
    private let appleSilicon = mach_timebase_info_data_t(numer: 125, denom: 3)

    func testScaleConvertsTicksToNanoseconds() {
        XCTAssertEqual(ProcessSampler.scale(24_000_000, by: appleSilicon), 1_000_000_000)
        XCTAssertEqual(ProcessSampler.scale(5, by: mach_timebase_info_data_t(numer: 1, denom: 1)), 5)
    }

    // Garbage rusage counters (seen for processes mid-exec/exit) used to trap with arithmetic overflow.
    func testScaleSaturatesInsteadOfTrapping() {
        XCTAssertEqual(ProcessSampler.scale(.max, by: appleSilicon), .max)
        XCTAssertEqual(ProcessSampler.scale(.max / 2, by: appleSilicon), .max)
    }

    func testScaleHandlesZeroDenominator() {
        XCTAssertEqual(ProcessSampler.scale(7, by: mach_timebase_info_data_t(numer: 1, denom: 0)), 7)
    }

    func testSampleReturnsProcesses() {
        let sampler = ProcessSampler()
        _ = sampler.sample()
        XCTAssertFalse(sampler.sample().isEmpty)
    }
}
