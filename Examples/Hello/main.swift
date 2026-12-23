// Decodes a user from JSON, checks it, and encodes a reply. It is the program of laze-swift's README.
import Laze

struct Refusal: Error, Equatable {
    let path: String
    let message: String
}

/// `arena` holds the request and its reply. `work` is scratch space for the check and the encoder.
func greet(_ request: String, rules: Rules, arena: Arena, work: Arena) throws -> String {
    arena.clear()

    // Decode the JSON into the arena.
    let value = try Value(json: request.utf8.span, as: Hello.userType, in: arena)
    let user = Hello.User(value.view)

    // Check the rules of the schema.
    try rules.check(value, work: work) { violation in
        throw Refusal(path: violation.path, message: violation.message)
    }

    // Build the reply. Allocate what a field points to, then set the field.
    let reply = try Hello.Reply(in: arena)
    reply.greeting = try ArenaString("Hello, \(user.name)", in: arena)

    return try String(decoding: Value(reply).json(work: work), as: UTF8.self)
}

let rules = try Rules(Hello.userType)  // once, shared by every task
let reply = try greet(#"{"name": "Ada"}"#, rules: rules, arena: Arena(), work: Arena())
print(reply)  // {"greeting":"Hello, Ada"}
