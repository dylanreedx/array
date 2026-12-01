import ContinuumRevivedRelayNIO
import Foundation

/// The admin form parser reads text any loopback client can send. A field
/// named twice must not end the relay: the first value is kept.
func runRelayFormFieldChecks() throws {
    let fields = RelayServer.formFields("csrf=one&hours=5&csrf=two&hours=%37&flag")
    guard fields["csrf"] == "one", fields["hours"] == "5", fields.count == 2 else {
        throw NSError(domain: "RelayFormFieldChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: "repeated fields keep their first value, got \(fields)"])
    }
    print("relay form fields: a repeated field keeps its first value and does not trap")
}
