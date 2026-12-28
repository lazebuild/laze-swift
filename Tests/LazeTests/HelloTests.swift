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

    /// The CBOR of the README.
    @Test func repliesInCBOR() throws {
        let (arena, work) = (Arena(), Arena())
        let reply = try Hello.Reply(in: arena)
        reply.greeting = try ArenaString("Hello, Ada", in: arena)
        let message = try Value(reply).cbor(options: CBOREncodeOptions(form: .array), work: work)
        let value = try Value(cbor: message.span, as: Hello.replyType, in: arena)
        #expect(Hello.Reply(value.view).greeting == "Hello, Ada")
        #expect(try message.count == 12 && Value(reply).cbor(work: work).count == 21)
    }
}
