import Laze
import Testing

@testable import Hello

/// Runs `Examples/Hello`.
struct HelloTests {
    @Test func greets() throws {
        let rules = try Rules(Hello.userType)
        let (arena, work) = (Arena(), Arena())
        #expect(try greet(#"{"name": "Ada"}"#, rules: rules, arena: arena, work: work) == #"{"greeting":"Hello, Ada"}"#)
        #expect(throws: Refusal(path: "/name", message: "value is required")) {
            try greet(#"{"name": ""}"#, rules: rules, arena: arena, work: work)
        }
    }
}
