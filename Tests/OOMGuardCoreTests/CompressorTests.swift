import Testing
@testable import OOMGuardCore

private func compressor(_ values: [String: UInt64], inRAM: UInt64 = 0, swapUsed: UInt64 = 0) -> System.Compressor {
    System.compressor(read: { values[$0] }, inRAM: inRAM, swapUsed: swapUsed)
}

@Test func readsTheCompressorOnMacOS26AndLater() {
    let c = compressor([
        "vm.compressor.segment.total": 60, "vm.compressor.segment.limit": 100,
        "vm.compressor.pages_compressed": 300, "vm.compressor.pages_compressed_limit": 800,
    ], swapUsed: 1 << 40)
    #expect(c == System.Compressor(segments: 0.6, pages: 0.375, segmentsEstimated: false))
}

/// Limits from an 8GB virtual Mac on macOS 15.7.7, filled until it froze; oomguard used to see 0%.
@Test func readsTheCompressorOnMacOS15() {
    let c = compressor([
        "vm.compressor_segment_limit": 837_756, "vm.compressor_segment_buffer_size": 65536,
        "vm.compressor_segment_pages_compressed": 1_617_359, "vm.compressor_segment_pages_compressed_limit": 3_351_024,
    ], inRAM: 6 << 30, swapUsed: 19 << 30)
    #expect(c.segmentsEstimated)
    #expect(abs(c.segments! - 0.489) < 0.001)
    #expect(abs(c.pages! - 0.483) < 0.001)
}

@Test func anUnknownMacOSIsNotAnEmptyCompressor() {
    #expect(!compressor([:]).readable)
    #expect(!compressor(["vm.compressor.segment.total": 5]).readable)
}

/// Fails on a macOS whose names oomguard does not know, instead of guarding with a blind trigger.
@Test func thisMacReportsItsCompressor() {
    let c = System.compressor()
    #expect(c.segments != nil && c.pages != nil)
    #expect(System.signals().compressorReadable)
}
