import COrt
import Foundation
import Testing

/// Microsoft's builds of ONNX Runtime report usage unless this is set before the library loads.
@Test func turnsUsageReportsOffBeforeLoadingTheRuntime() {
    unsetenv("ORT_DISABLE_TELEMETRY")
    var error = [CChar](repeating: 0, count: 300)
    #expect(cort_open("/no/such/library.dylib", "", &error, error.count) == nil)
    #expect(getenv("ORT_DISABLE_TELEMETRY").map { String(cString: $0) } == "1")
}
