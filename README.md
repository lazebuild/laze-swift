<div align="center">

<img src="https://laze.build/laze.svg" alt="Laze" width="96">

# Laze for Swift

**Bounded, typed values, read and written in place.**

[Website](https://laze.build) · [Get started](#get-started) · [Guide](templates/swift/README.md) · [Examples](Examples)

</div>

Laze keeps the values of a request in an arena, a buffer with a byte limit. A schema gives their types
and their rules, and generated code reads and writes each field where it is. A value decoded from JSON or CBOR
is checked and rendered as HTML as the bytes that it is, without a conversion.

laze-swift needs Swift 6.4, and macOS 26, iOS 26 or Linux.

## Get started

Add the library to your `Package.swift`, here for an executable `App`:

```swift
// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "App",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/lazebuild/laze-swift", .upToNextMinor(from: "0.1.0-rc.1"))
    ],
    targets: [
        .executableTarget(
            name: "App",
            dependencies: [.product(name: "Laze", package: "laze-swift")],
            resources: [.embedInCode("Hello.laze")])
    ]
)
```

Install the `laze` tool, which generates code:

```sh
curl -fsSL "https://github.com/lazebuild/laze/releases/download/v0.1.0-rc.1/laze-$(uname -s)-$(uname -m).tar.gz" | tar -xz bin/laze
```

The tool is now `bin/laze`. With Rust, `cargo install lazebuild-cli@0.1.0-rc.1` installs it too.

Describe your types in `schema.json`:

```json
{
  "$schema": "laze:schema",
  "$package": "example:hello",
  "user": {
    "$type": "record",
    "name": { "$type": "string", "$rules": ["required", "maxLength(32)"] }
  },
  "reply": {
    "$type": "record",
    "greeting": "string"
  },
  "greeter": {
    "$type": "interface",
    "greet": { "$type": "func", "params": { "who": "user" }, "result": "reply" }
  },
  "guest": { "$type": "world", "exports": ["greeter"] }
}
```

Generate their Swift code, `Hello.swift`, and the compiled schema `Hello.laze`, which the target embeds:

```sh
swift package resolve
bin/laze gen -t .build/checkouts/laze-swift/templates/swift -D access=internal -o Sources/App schema.json
```

Then decode a user, check it, and encode a reply, in `Sources/App/main.swift`:

```swift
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
```

A user without a name is refused with `value is required` at `/name`. While you build a value, only an
allocation throws, when its arena is full. `Arena(max: 1 << 20)` holds at most 1 MiB, which bounds what a
request and its reply can take. An arena serves one task at a time.

## Lists

A list is allocated and then set, as a string is. `ArenaList.Builder` makes one of a length that is not known
yet:

```swift
let authors = try ArenaList<Books.Author>(count: 1, in: arena)
authors[0].familyName = try ArenaString("Pratchett", in: arena)
book.authors = authors

for author in book.authors { print(author.familyName) }
```

[The guide](templates/swift/README.md) has every type of a schema, and how to read and write it.

## CBOR

A `Value` is also read and written as CBOR (RFC 8949), a compact binary format with libraries in most languages.
A string comes after its length and is copied whole, and a number is binary, so no digits are parsed. This is the
reply above:

```swift
let message = try Value(reply).cbor(work: work)  // 21 bytes
let value = try Value(cbor: message.span, as: Hello.replyType, in: arena)
print(Hello.Reply(value.view).greeting)  // Hello, Ada
```

This is the map form. It names each field, so other CBOR libraries can read it. When both sides have the schema,
leave the names out with the array form, which is the smallest and the fastest:

```swift
let compact = CBOREncodeOptions(form: .array)
let message = try Value(reply).cbor(options: compact, work: work)  // 12 bytes
```

A decoder takes both forms.

## Interfaces

A schema declares funcs too, in interfaces. For `greeter`, the generated code has the protocol `Greeter`, which
your code implements, and `GreeterClient`, which calls any implementation of it:

```swift
struct Host: Hello.Greeter {
    func greet(who: Hello.User, out: Hello.Reply) throws {
        out.greeting = try ArenaString("Hello, \(who.name)", in: out._view.arena)
    }
}

let client = try Hello.GreeterClient(Hello.GreeterImplementation(Host()))
let call = Call(out: Arena())  // one for each task

for user in users {
    call.out.clear()
    print(try client.greet(who: user, call).greeting)
}
```

Clear the result arena before each call. A call adds its result to the arena, so earlier results stay until you
clear it.

The caller does not know what runs the func. It is host code here, and it may be a template.

## Templates

A template is a func of an interface whose code is text with expressions:

```html
{% define book %}
<h1>{{ book.path }}</h1>
{% for author in book.author %}<p>{{ author.familyName }}</p>{% end %}
{% end %}
```

A program compiles a set of templates against the schema that declares their funcs, or loads the file that
`laze compile` made of it:

```swift
let (file, _) = try compile([TemplateSource(label: "book.tmpl", text: source)], as: .html, for: Pages.compiled)
let set = try TemplateSet(file: file, packages: [Pages.compiled])
let instance = try set.instantiate(with: [Pages.LinksImplementation(Shop())])
let pages = try Pages.PagesClient(instance.export(named: "pages")!)

// The page goes to `out`, so the call needs only scratch space.
try pages.book(
    book: book, out: { page.append(copying: $0) },
    reports: { print(Html.Report($0)) }, Call(out: work))
```

A set of HTML templates escapes each value for its place in the page, and reports each one that it replaced. A
render that takes too many steps or too much memory stops at a limit. [`Examples/Bookstore`](Examples/Bookstore)
is the whole program.

## Schemas at run time

Nothing needs generated code. `build` compiles a schema while the program runs, and everything takes its types
as it takes generated ones:

```swift
let shop = try build(SchemaDocument(json: schemaJSON))
let value = try Value(json: request, as: shop.type(named: "item")!, in: arena)
```

`SchemaDocument.uses` names the packages that a document needs. Loading them is up to the program.

## Documentation

The library documents its types where they are declared, so Xcode shows it. [The guide](templates/swift/README.md)
describes the generated code, and [the specification](https://github.com/lazebuild/laze/tree/main/spec) has
schemas, layouts, JSON, CBOR, rules and templates.

## Development

`tools/laze.sh` downloads the release of [laze](https://github.com/lazebuild/laze) that `laze.version` names into
`.laze`. It has Laze's core as a static C library, the conformance suites that the tests read, and the tool
that generates code.

```sh
tools/laze.sh
swift test
tools/gen.sh        # generated code, or with `check`, that it is current
tools/release.sh    # points Package.swift at the release of laze, for a tag
```

[`docs/design.md`](docs/design.md) has the design.

## License

[MIT](LICENSE). [`LICENSE-THIRD-PARTY`](LICENSE-THIRD-PARTY) has the licenses of the parts that come from
other projects.
