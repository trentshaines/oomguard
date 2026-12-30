import Testing
@testable import OOMGuardCore

@Suite struct MissingConfigTests {
    @Test func aNamedPathThatIsMissingIsAnError() {
        #expect {
            try Config.load(path: "/no/such/file", mustExist: true)
        } throws: { error in
            "\(error)".contains("/no/such/file")
        }
    }

    @Test func theDefaultPathThatIsMissingGivesTheDefaults() throws {
        #expect(try Config.load(path: "/no/such/file") == Config())
    }
}
