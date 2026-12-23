import Foundation
import Laze
import Testing

/// A shop of one book, "Dune" at 9.
private struct Seller: Catalog.Catalog {
    struct NoSuchBook: Error {}

    func find(title: ArenaString, out: Catalog.Book) throws {
        guard title == "Dune" else {
            throw NoSuchBook()
        }
        out.title = try ArenaString(copying: title, in: out._view.arena)
        out.price = 9
    }

    func count(format: Catalog.Format, shelf: Catalog.Shelf, inStock: Bool) -> UInt32 {
        format == .paper && shelf.contains(.new) && inStock ? 1 : 0
    }

    func price(book: Catalog.Book) -> UInt64 { UInt64(book.price) * 100 }

    func blurb(book: Catalog.Book, out: Html.Html, in arena: Arena) throws -> Html.Html {
        Html.Html(trusting: try ArenaString(copying: out.text, in: arena))
    }

    func cover(data: ArenaList<UInt8>, in arena: Arena) throws -> ArenaList<UInt8> { try ArenaList(data, in: arena) }

    func title(book: Catalog.Book, in arena: Arena) throws -> ArenaString { try ArenaString(copying: book.title, in: arena) }

    func restock() {}

    func name(in arena: Arena) throws -> ArenaString { try ArenaString("Books", in: arena) }
}

/// An implementation whose calls `answer` gives.
private struct Answers: Implementation {
    let interface: Interface
    var height: UInt32 { 0 }
    let answer: @Sendable (UInt32, [Argument], Call) throws -> UInt64

    func call(_ member: UInt32, _ arguments: [Argument], _ call: Call) throws -> UInt64 {
        try answer(member, arguments, call)
    }
}

struct CallTests {
    @Test func clientCallsHostCode() throws {
        let client = try Catalog.CatalogClient(Catalog.CatalogImplementation(Seller()))
        let (call, held) = (Call(out: Arena()), Arena())
        // A result is in the call's arena: copy it to keep it past the next call.
        let found = try client.find(title: "Dune", call)
        #expect(found.title == "Dune" && found.price == 9)
        let book = Catalog.Book(try Value(found).copy(to: held).view)
        #expect(try client.price(book: book, call) == 900)
        #expect(try client.title(book: book, call) == "Dune")
        let blurb = Html.Html(trusting: try ArenaString("<i>Dune</i>", in: held))
        #expect(try client.blurb(book: book, out: blurb, call).text == "<i>Dune</i>")
        #expect(try client.count(format: .paper, shelf: [.new, .sale], inStock: true, call) == 1)
        #expect(try client.count(format: .ebook, shelf: .new, inStock: true, call) == 0)
        #expect(try Array(client.cover(data: ArenaList([1, 2], in: held), call)) == [1, 2])
        try client.restock(call)
        #expect(try client.name(call) == "Books")
        #expect(throws: Seller.NoSuchBook.self) { try client.find(title: "Emma", call) }

        // The implementation validates a value.
        let bad = Catalog.Book(RawView(arena: Arena(Array(repeating: 0xff, count: 32)), offset: 8))
        let error = #expect(throws: CallError.self) { try client.price(book: bad, call) }
        guard case .failed = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    /// Adds all the numbers it is given. It calls `next` first, if it is set, with the same arguments.
    private struct Desk: Maps.Desk {
        var next: Maps.DeskClient?

        func sum(numbers: Maps.Numbers, ages: Maps.Ages, next box: Maps.Next) throws -> UInt32 {
            if let next {
                return try next.sum(numbers: numbers, ages: ages, next: box, Call(out: Arena()))
            }
            return numbers.reduce(0, +) + ages.reduce(0) { $0 + $1.value } + box.value.reduce(0, +)
        }
    }

    /// A client passes lists, maps and boxes in the memory they are in, and leaves its arena as it was.
    @Test func clientPassesHandles() throws {
        let arena = Arena(max: 200)
        let numbers = try ArenaList<UInt32>([1, 2], in: arena)
        var ages = ArenaMap<ArenaString, UInt32>.Builder(in: arena)
        try ages.insert(ArenaString("ada", in: arena), 36)
        let map = try ages.finish()
        let next = try Box<ArenaList<UInt32>>(in: arena)
        next.value = numbers
        let count = arena.count
        let desk = try Maps.DeskClient(Maps.DeskImplementation(Desk()))
        // One host lends the arguments to the other while the client's call holds their arena.
        let twice = try Maps.DeskClient(Maps.DeskImplementation(Desk(next: desk)))
        for client in [desk, twice] {
            #expect(try client.sum(numbers: numbers, ages: map, next: next, Call(out: Arena())) == 42)
            #expect(arena.count == count)
        }
        _ = try ArenaList<UInt8>(count: Int(200 - arena.count) - 10, in: arena)
        #expect(throws: TooLargeError()) { try desk.sum(numbers: numbers, ages: map, next: next, Call(out: Arena())) }
        #expect(arena.count == 190)
    }

    /// A handle that was read from its arena passes from where it was read, also if that is the arena's end, and
    /// takes no room. One whose field was set again since still passes as it was read.
    @Test func clientPassesHandlesInPlace() throws {
        let arena = Arena(max: 100)
        let keys = try ArenaList<Maps.Numbers>([ArenaList([1, 2], in: arena), ArenaList([4], in: arena)], in: arena)
        let next = try Box<Maps.Numbers>(in: arena)
        next.value = keys[0]
        let ages = try ArenaList<Maps.Ages>(count: 1, in: arena)
        let boxes = try ArenaList<Maps.Next>([next], in: arena)
        let old = keys[0]
        keys[0] = keys[1]
        _ = try ArenaList<UInt8>(count: Int(92 - arena.count), in: arena)
        let desk = try Maps.DeskClient(Maps.DeskImplementation(Desk()))
        let call = Call(out: Arena())
        #expect(try desk.sum(numbers: old, ages: ages[0], next: boxes[0], call) == 6)
        _ = try ArenaList<UInt8>(count: 8, in: arena)
        #expect(try desk.sum(numbers: keys[0], ages: ages[0], next: boxes[0], call) == 7)
        #expect(throws: TooLargeError()) { try desk.sum(numbers: old, ages: ages[0], next: boxes[0], call) }
        #expect(arena.count == 100)
    }

    /// The arguments that a render lends to host code are those of every render of the instance.
    @Test func hostCodeCantChangeArguments() async {
        await #expect(processExitsWith: .failure) {
            // An error is not a trap.
            _ = try? CallTests().writeArgument()
        }
    }

    private func writeArgument() throws {
        let declarations = """
            "p":{"$type":"record","x":"u8"},
            "h":{"$type":"interface","p":"p","f":{"$type":"func","params":{"p":"p"},"result":"u8"}}
            """
        let page = try page("{{ h.f(h.p) }}", declarations) { _, arguments, call in
            guard case .value(let p) = arguments.first else {
                _ = try call._allocate(UInt8.self)
                return 0
            }
            p.store(1 as UInt8, at: 0)
            return 0
        }
        _ = try render(page)
    }

    /// An imported list of a fixed length is stored in the record that has it, and passes as a value.
    @Test func importedFixedLists() throws {
        struct Packer: Library.Packer {
            func pack(dims: Api.Dims, labels: Api.Labels, out: Api.Labels) throws {
                out[0] = try ArenaString("\(labels[0]) \(Array(dims))", in: out._view.arena)
            }
        }
        let json = #"{"dims":[1,2,3],"labels":["box"]}"#
        let value = try Value(json: json.utf8.span, as: Library.parcelType, in: Arena())
        let parcel = Library.Parcel(value.view)
        #expect(Array(parcel.dims) == [1, 2, 3] && parcel.labels[0] == "box")
        let client = try Library.PackerClient(Library.PackerImplementation(Packer()))
        #expect(try client.pack(dims: parcel.dims, labels: parcel.labels, Call(out: Arena()))[0] == "box [1, 2, 3]")
    }

    /// Host code of the set `pages`, whose templates call it from many tasks at once.
    private struct Site: Pages.Data, Pages.I18n {
        func site(out: Shop.Site) throws {
            let text = try Data(contentsOf: conformance.appending(path: "gen/set/pages/site.json"))
            try Value(json: Array(text).span, as: Shop.siteType, in: Arena()).copy(over: out._view)
        }

        func tags(in arena: Arena) throws -> Shop.Tags { try ArenaList([ArenaString("new", in: arena), ArenaString("sale", in: arena)], in: arena) }

        func t(key: ArenaString, in arena: Arena) throws -> ArenaString { try ArenaString(key == "order" ? "Order" : "?", in: arena) }

        func label(i: Shop.Item, in arena: Arena) throws -> Html.Html {
            try Html.Html(escaping: "\(i.title)", in: arena)
        }
    }

    @Test func tasksShareAnInstance() async throws {
        let directory = conformance.appending(path: "gen/set/pages")
        let read = { (name: String) in String(decoding: try Data(contentsOf: directory.appending(path: name)), as: UTF8.self) }
        let source = TemplateSource(label: "pages.tmpl", text: try read("pages.tmpl"))
        let file = try compile([source], as: .html, for: Pages.compiled).file
        let set = try TemplateSet(file: file, packages: [Pages.compiled])
        #expect(set.imports.map(\.name) == ["data", "i18n"])
        let instance = try set.instantiate(with: [Pages.I18nImplementation(Site()), Pages.DataImplementation(Site())])
        let client = try Pages.PagesClient(instance.export(named: "pages")!)
        let (order, want) = (try read("order.json"), try read("order.html"))
        try await withThrowingTaskGroup { group in
            for _ in 0..<8 {
                group.addTask {
                    let (call, arena) = (Call(out: Arena()), Arena())
                    for _ in 0..<20 {
                        arena.clear()
                        let value = try Value(json: order.utf8.span, as: Shop.orderType, in: arena)
                        var page: [UInt8] = []
                        var reports: [String] = []
                        try client.order(
                            o: Shop.Order(value.view), coupon: "TEN", out: { page.append(copying: $0) },
                            reports: { reports.append("\(Html.Report($0))") }, call)
                        #expect(String(decoding: page, as: UTF8.self) == want && reports.count == 1)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: Limits

    /// The export of a text set of the package `example:set`, which declares `declarations`, an interface `page` with
    /// a func `main`, and a world that imports `imports` and exports `page`. Its one source defines `main` as `body`.
    private func page(
        _ body: String, _ declarations: String = "", package: String = "example:set", imports: String = "", uses: [Linked] = [], use: String = "",
        _ implementations: (Linked) -> [any Implementation] = { _ in [] }
    ) throws -> Export {
        let text = """
            {"$schema":"laze:schema","$package":"\(package)",\(use)\(declarations)
            "page":{"$type":"interface","main":{"$type":"func","params":{"out":{"$type":"sink","of":"u8"}}}},
            "web":{"$type":"world",\(imports)"exports":["page"]}}
            """
        let linked = try build(SchemaDocument(json: text.utf8.span), with: uses.map(SchemaDocument.init(of:)))
        let source = TemplateSource(label: "s.tmpl", text: "{% define main %}\n\(body){% end %}")
        let set = try TemplateSet(file: compile([source], as: .text, for: linked).file, packages: [linked])
        return try set.instantiate(with: implementations(linked)).export(named: "page")!
    }

    /// A page that imports the interface `h`, whose calls `answer` gives.
    private func page(
        _ body: String, _ declarations: String, _ answer: @escaping @Sendable (UInt32, [Argument], Call) throws -> UInt64
    ) throws -> Export {
        try page(body, declarations + ",", imports: #""imports":["h"],"#) {
            [Answers(interface: $0.interface(named: "h")!, answer: answer)]
        }
    }

    /// The output of a page.
    private func render(_ page: Export, _ call: Call = Call(out: Arena())) throws -> String {
        var out: [UInt8] = []
        try page.render(0, [.sink { out.append(copying: $0) }], call)
        return String(decoding: out, as: UTF8.self)
    }

    /// Each call has all of its limits, so a call is used again. A step less than a call spends stops it.
    @Test func callLimits() throws {
        let page = try page("{{ [1, 2, 3].map(x, x + 1).size() }}")
        let call = Call(out: Arena())
        let output = try render(page, call)
        let spent = call.spent
        #expect(output == "3" && spent.steps > 0)
        call.limits = .untrusted(0)
        call.limits!.steps = spent.steps
        for _ in 0..<2 {
            #expect(try render(page, call) == output && call.spent == spent)
        }
        call.limits!.steps -= 1
        let error = #expect(throws: CallError.self) { try render(page, call) }
        #expect(error?.limit == .cost && "\(error!)" == "cost_limit")
        guard case .render(let place) = error else { return }
        #expect(place.label == "s.tmpl" && place.line == 2)
    }

    /// A sink that throws ends the render with its error.
    @Test func sinkErrorsEndRenders() throws {
        struct Gone: Error {}
        let page = try page("a{{ 1 }}b")
        let error = #expect(throws: CallError.self) {
            try page.render(0, [.sink { _ in throw Gone() }], Call(out: Arena()))
        }
        guard case .refused(is Gone) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    /// The calls of a chain of sets share the limits of the first. The output of a call that is a value spends their
    /// bytes, and one that streams spends their output.
    @Test func exportsSpendTheirCallersLimits() throws {
        let ui = try page("xxxx")
        let use = #""$use":{"ui":"example:set"},"#
        func caller(_ body: String) throws -> Export {
            try page(body, package: "example:top", imports: #""imports":["ui.page"],"#, uses: [ui.interface.linked], use: use) { _ in [ui] }
        }
        func call(_ bytes: UInt64, _ output: UInt32) -> Call {
            Call(out: Arena(), limits: Limits(steps: 1 << 30, bytes: bytes, output: output, depth: 64))
        }
        let value = try caller("{{ size(ui.page.main()) }}")
        #expect(value.height == 2)
        // The value takes 8 bytes and its own 4.
        #expect(try render(value, call(12, 100)) == "4")
        let error = #expect(throws: CallError.self) { try render(value, call(11, 100)) }
        #expect(error?.limit == .memory)
        let streamed = try caller("{{ ui.page.main() }}")
        #expect(try render(streamed, call(0, 4)) == "xxxx")
        #expect(throws: CallError.self) { try render(streamed, call(0, 3)) }
    }

    /// A template passes lists, maps and boxes to host code, whether they are in memory or built, and a list of `u8`
    /// inside a built value.
    @Test func argumentsInMemory() throws {
        let declarations = """
            "point":{"$type":"record","x":"u8"},"points":{"$type":"list","of":"point"},
            "ages":{"$type":"map","key":"string","value":"u32"},"next":{"$type":"box","of":"point"},
            "blobs":{"$type":"list","of":{"$type":"list","of":"u8"}},"blob":{"$type":"list","of":"u8"},
            "h":{"$type":"interface","ages":"ages","blob":"blob",
              "f":{"$type":"func","params":{"p":"points","a":"ages","n":"next","b":"blobs"},"result":"string"},
              "next":"next","points":"points"}
            """
        let values = ["points": #"[{"x":1},{"x":2}]"#, "ages": #"{"ada":36}"#, "next": #"{"x":7}"#, "blob": "[3,4]"]
        for (body, want) in [
            ("h.f(h.points, h.ages, h.next, [h.blob])", "2 2 ada 36 7 [3, 4]"),
            ("h.f([h.points[0]], {'bob': 5u}, h.points[1], [h.blob, h.blob])", "1 1 bob 5 2 [3, 4]"),
        ] {
            let page = try page("{{ \(body) }}", declarations + ",", imports: #""imports":["h"],"#) { linked in
                let h = linked.interface(named: "h")!
                return [Answers(interface: h) { member, arguments, call in
                    if let json = values[h.members[Int(member)].name] {
                        let type = linked.type(named: h.members[Int(member)].name)!
                        _ = try Value(json: json.utf8.span, as: type, in: call.out)
                        return 0
                    }
                    try h.check(arguments, of: member, work: Arena())
                    let points: ArenaList<UInt8> = arguments[0]._value()
                    let entry = arguments[1]._value(as: ArenaMap<ArenaString, UInt32>.self).first!
                    let next: Box<UInt8> = arguments[2]._value()
                    let blobs: ArenaList<ArenaList<UInt8>> = arguments[3]._value()
                    let result = try ArenaList<ArenaString>(count: 1, in: call.out)
                    result[0] = try ArenaString(
                        "\(points.count) \(points.last!) \(entry.key) \(entry.value) \(next.value) \(Array(blobs[0]))",
                        in: call.out)
                    return 0
                }]
            }
            #expect(try render(page) == want)
        }
    }

    /// An argument with no room stops the render before host code runs, and so does a result.
    @Test func arenasBoundCalls() throws {
        let long = "'\(String(repeating: "b", count: 20_000))'"
        let declarations = #""strs":{"$type":"list","of":"string"},"h":{"$type":"interface","f":{"$type":"func","params":{"x":"strs"},"result":"u32"}}"#
        let page = try page("{{ h.f([\(long), \(long), \(long), \(long)]) }}", declarations) { _, _, _ in 7 }
        #expect(try render(page) == "7")
        let error = #expect(throws: CallError.self) { try render(page, Call(out: Arena(max: 60_000))) }
        guard case .tooLarge = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    /// A result that is not a value of its type fails its call.
    @Test func invalidResults() throws {
        let declarations = """
            "h":{"$type":"interface","b":{"$type":"func","result":"bool"},"s":{"$type":"func","result":"string"},
              "f":{"$type":"func","result":"rights"}},"rights":{"$type":"flags","flags":["on"]}
            """
        for (body, want) in [
            ("{{ h.b() ? 1 : 2 }}", "2:4: call_failed: h.b: its result is not a value of its type"),
            ("{{ h.s() }}", "2:4: call_failed: h.s: its result is not valid: out_of_bounds at offset 8"),
            ("{{ h.f().on ? 1 : 2 }}", "2:4: call_failed: h.f: its result is not valid: bad_flags at offset 8"),
        ] {
            let page = try page(body, declarations) { _, _, _ in 2 }
            let error = #expect(throws: CallError.self) { try render(page) }
            guard case .render(let failure) = error else {
                Issue.record("\(String(describing: error))")
                continue
            }
            #expect("\(failure)" == "s.tmpl:\(want)")
        }
        let error = #expect(throws: InstantiateError.self) {
            try page("{{ h.v ? 1 : 2 }}", #""h":{"$type":"interface","v":"bool"}"#) { _, _, _ in 2 }
        }
        #expect(error.map { "\($0)" }?.hasPrefix("the value h.v: call_failed: ") == true)
    }
}
