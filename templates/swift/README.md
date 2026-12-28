# Swift code

```sh
laze gen -t templates/swift -D access=internal -o Sources/App schema.json
```

writes `Bookstore.swift` and `Bookstore.laze` for the package `example:bookstore`, and a pair for each
package that it uses and that is not built in. The Swift file holds one enum, `Bookstore`, with a type for each
type of the schema and the code of its interfaces. The `.laze` file is the compiled package, which the target
embeds:

```swift
.target(
    name: "App",
    dependencies: [.product(name: "Laze", package: "laze-swift")],
    resources: [.embedInCode("Bookstore.laze")])
```

| Option | Gives |
| --- | --- |
| `-D access=internal` | the access level of the code: `internal`, `package` or `public`. It is required. |
| `-use api.json` | the document of a package that the schema uses |
| `-L example:api=Api` | the enum of a package whose code exists already, which this run does not write. `Module.Api` also imports `Module`. |

A schema that uses `laze:html` needs `-L laze:html=Laze.Html`, since the library has that code.

`main.tmpl` holds `path` and `main`, `defs.tmpl` the defines they call, `interfaces.tmpl` the code of
interfaces, and `names.tmpl` the Swift names.

## Types

| Schema | Swift |
| --- | --- |
| record, tuple | a struct with a property for each field: `book.title`, `pair._0` |
| variant, result | a struct with `` `case` ``, an enum of the cases with their payloads, and `setX` for each case |
| enum | an `enum` with a raw value |
| flags | an `OptionSet` |
| string | `ArenaString` |
| list | `ArenaList<Element>`, or `FixedList<3, Element>` for a fixed length |
| map | `ArenaMap<Key, Value>` |
| option | `Option<Wrapped>` |
| box | `Box<Wrapped>` |
| trusted type | a struct of an `ArenaString`, made by `init(trusting:)` |
| refinement, or another declared name | a `typealias` |
| list, map, option or box that leads back to itself | a struct with `contents`, since a `typealias` can't refer to itself |

A type's `$doc` follows the sentence that says what the type is. A field's or a case's `$doc` is the comment of
its property or case.

Records, tuples, variants, results, options and fixed lists are stored where their field is. Each is read and
written through its view, so its property has no setter: `book.publisher.name = name`. Strings, lists, maps and
boxes are handles, so their properties have one. Allocate a value in the arena, then set the field to it. Only
allocation throws.

```swift
let book = try Bookstore.Book(in: arena)
book.path = try ArenaString("publishers/1/books/2", in: arena)
book.author = try ArenaList(count: 2, in: arena)
book.author[0].familyName = try ArenaString("Pratchett", in: arena)
```

`ArenaList.Builder` and `ArenaMap.Builder` build a list of unknown length and a map.
`Value(book).validate(work:)` checks the bytes of a value against its type, and `copy(to:)` copies one.

## JSON, CBOR and rules

| | JSON | CBOR |
| --- | --- | --- |
| Decode bytes in memory | `Value(json:as:in:)` | `Value(cbor:as:in:)` |
| Decode what a source gives | `Value(json:as:in:work:)` | `Value(cbor:as:in:work:)` |
| Encode to memory | `value.json(work:)` | `value.cbor(options:work:)` |
| Encode to a sink | `value.json(to:work:)` | `value.cbor(to:options:work:)` |

CBOR is written in the map form, which names each field, for a reader that may not have the schema. With
`CBOREncodeOptions(form: .array)` it is in the array form, which is smaller and faster, for a reader that has the
schema. A decoder takes both. Each of these throws a `CodecError`.

An error that the closure of a check throws ends the check, so throw one to stop at the first violation.

## The package

`Bookstore.compiled` is the package, a `Linked`. `Bookstore.bookType` is the `LinkedType` of the declaration
`book`, for `Rules(Bookstore.bookType)` or a decode. `Value(book)` is a value with the type of its structure. For
a declaration that adds rules to another type, name it: `Value(type: Library.taggedType, view: book._view)`.

`Bookstore.schemaHash` is the package's identity. Code that uses the package was generated with one hash. If it
runs with another, the first read of its `compiled` traps and says to run `laze gen` again.

## Interfaces

For an interface `catalog`:

| Swift | Is |
| --- | --- |
| `catalogInterface` | the `Interface` |
| `Catalog` | a protocol for host code, with a method for each member |
| `CatalogImplementation(host)` | an `Implementation` that checks the arguments of a call, then calls the host |
| `CatalogClient(implementation)` | calls any `Implementation` of the interface |

```swift
struct Shop: Catalog.Catalog {
    func find(title: ArenaString, out: Catalog.Book) throws {
        out.title = try ArenaString(copying: title, in: out._view.arena)
        out.price = 9
    }
    func title(book: Catalog.Book, in arena: Arena) throws -> ArenaString {
        try ArenaString(copying: book.title, in: arena)
    }
    // ...
}

let client = try Catalog.CatalogClient(Catalog.CatalogImplementation(Shop()))
let call = Call(out: Arena())  // one for each task

call.out.clear()
let book = try client.find(title: "Dune", call)
```

A host method returns a scalar. It writes a result that is stored inline to `out`, and allocates any other
result in `arena`. A client takes a string as a `String`, and any other argument as its type. A `sink` of `u8`
is a `Sink`, another `sink` a `ValueSink`, and a `source` a `Source`.

Clear the call's `out` before each call. A call adds a result in memory to `out`, so earlier results stay until
you clear it. An argument can't be in the `out` of its own call, so copy a result to another arena before you
pass it on.

`Call(out:limits:)` takes the limits of each call, which are those for untrusted values if there are none, and
`call.spent` is what the last call spent. The error of a call or a check that went past a limit has it as `limit`.

A list, a map or a box that was allocated, and not read from a field, takes a few bytes at the end of its arena
until the call returns. The call throws `TooLargeError` if that arena has no room.

## Templates

An export of a template set is an `Implementation`, so a client calls it, and so does another set. A render that
throws may have written a part of its output, so discard it. Code without a generated client renders a func by its
index:

```swift
let pages = instance.export(named: "pages")!
let book = pages.interface.member(named: "book")!
try pages.render(book, [.value(value.view), .sink { page.append(copying: $0) }, .values { _ in }], call)
```

## Names

A schema's names are camelCase, and so are its members in Swift. Types are PascalCase, and an anonymous type is
named by its path: the field `suspended` of `status` has the type `StatusSuspended`, and `Item` stands for an
element. A Swift keyword is in backticks. A type named `Any`, `Case`, `Laze`, `Protocol`, `Self`, `Swift` or
`Type`, or as the enum of another package, gets `_` after it.

If two schema names make one Swift name, the output has an `#error` that names both.

## Checks

`tools/gen.sh` writes every generated file of this package again. `tools/gen.sh check` fails if one is out of
date, or if the code of one of laze's conformance schemas doesn't compile.
