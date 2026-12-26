@testable import Aletheia
import Foundation
import XCTest

/// The app turns encryption on and off without waiting for it on the main thread.
/// For tests that only need it done before their next line. Not from an `async`
/// test, whose main actor these would hold up: that one awaits the real thing.
extension EncryptionManager {
    @discardableResult
    func enableAndWait(
        passphrase: String, recoveryKey: String? = nil, iterations: Int = PassphraseKDF.defaultIterations
    ) throws -> DataMigrator.Result {
        try finishOnTheMainRunLoop {
            try await self.enable(passphrase: passphrase, recoveryKey: recoveryKey, iterations: iterations)
        }
    }

    func disableAndWait() throws {
        try finishOnTheMainRunLoop { try await self.disable() }
    }

    /// After an unlock that found a conversion to finish.
    func waitWhileConverting(file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(60)
        while isConverting, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(isConverting, "the conversion didn't end", file: file, line: line)
    }
}

private final class Outcome<Value> {
    var result: Result<Value, Error>?
}

private func finishOnTheMainRunLoop<Value>(_ work: @escaping @MainActor () async throws -> Value) throws -> Value {
    let outcome = Outcome<Value>()
    Task { @MainActor in
        do {
            outcome.result = .success(try await work())
        } catch {
            outcome.result = .failure(error)
        }
    }
    let deadline = Date().addingTimeInterval(60)
    while outcome.result == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return try XCTUnwrap(outcome.result, "the conversion didn't end").get()
}
