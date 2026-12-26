import Laze
import Testing

struct ArenaTests {
    @Test func fieldsHoldWhatTheyAreSetTo() throws {
        let arena = Arena()
        let r = try Case.R(in: arena)
        #expect(r.b.isEmpty && r.c.isEmpty)
        r.c = try ArenaString("café", in: arena)
        r.b = try ArenaList([ArenaString("a", in: arena), ArenaString("b", in: arena)], in: arena)
        r.a = try ArenaList<ArenaList<ArenaString>>.Builder(in: arena).finish()
        #expect(r.c == "café" && r.c.count == 5 && r.b.map { String($0) } == ["a", "b"] && r.a.count == 0)

        let bits: Case.Bits = [.clone, .fromUrl]
        #expect(bits.rawValue == 0b101)
        let naming = try Case.Naming(in: arena)
        naming.`self` = 1
        naming.setX = r.c
        naming.x = 2
        #expect(naming.`self` == 1 && naming.setX == "café" && naming.x == 2)

        // A field that is set to a handle shares it, which validation refuses and a copy undoes.
        let work = Arena()
        try Value(naming).validate(work: work)
        r.b = try ArenaList([r.c, r.c], in: arena)
        #expect(throws: ValidationError.self) { try Value(r).validate(work: work) }
        let copy = Case.R(try Value(r).copy(to: Arena()).view)
        try Value(copy).validate(work: work)
        #expect(copy.b.map { String($0) } == ["café", "café"])
    }

    @Test func variantsAreTheirLastCase() throws {
        let arena = Arena()
        let choice = try Case.Choice(in: arena)
        choice.setSetX().check = try ArenaString("x", in: arena)
        guard case .setX(let c) = choice.case, c.check == "x" else {
            Issue.record("\(choice.case)")
            return
        }
        choice.setCase(try ArenaString("y", in: arena))
        guard case .case(let y) = choice.case, y == "y" else {
            Issue.record("\(choice.case)")
            return
        }
        choice.setDisc()
        guard case .disc = choice.case else {
            Issue.record("\(choice.case)")
            return
        }
        #expect(String(decoding: try Value(choice).json(work: Arena()), as: UTF8.self) == #"{"disc":null}"#)

        let ref = try Case.Ref(in: arena)
        let place = try Box<Case.View>(in: arena)
        place.value.key = .self
        place.value.pair._1 = .self
        ref.setPlace(place)
        guard case .place(let box) = ref.case else {
            Issue.record("\(ref.case)")
            return
        }
        #expect(box.value.key == .self && box.value.pair._1 == .self && box.value.pair._0 == [])
    }

    @Test func optionsAndMaps() throws {
        let arena = Arena()
        let shelf = try Library.Shelf(in: arena)
        #expect(shelf.featured.value == nil)
        shelf.featured.insert().title = try ArenaString("Dune", in: arena)
        #expect(shelf.featured.value!.title == "Dune")
        shelf.featured.clear()
        #expect(shelf.featured.value == nil)

        let option = try Option<ArenaString>(in: arena)
        option.value = try ArenaString("a", in: arena)
        #expect(option.value! == "a")
        option.value = nil
        #expect(option.value == nil)

        // Of entries with equal keys the last is kept.
        var numbers = ArenaMap<ArenaString, UInt8>.Builder(in: arena)
        for (i, key) in ["b", "", "a", "b"].enumerated() {
            try numbers.insert(ArenaString(key, in: arena), UInt8(i))
        }
        var chars = ArenaMap<Unicode.Scalar, UInt8>.Builder(in: arena)
        try chars.insert("z", 1)
        try chars.insert("é", 2)
        let keys = try Maps.Keys(in: arena)
        keys.c = try chars.finish()
        keys.s = try numbers.finish()
        #expect(keys.s.map { "\($0.key)=\($0.value)" } == ["=1", "a=2", "b=3"])
        #expect(keys.s["b"] == 3 && keys.s["c"] == nil && keys.c[key: "é"] == 2)
        var records = ArenaMap<ArenaString, Maps.KeysRItem1>.Builder(in: arena)
        try records.insert(ArenaString("k", in: arena)).n = 7
        keys.r = try records.finish()
        #expect(keys.r["k"]?.n == 7)
        try Value(keys).validate(work: Arena())
    }

    @Test func recursiveTypes() throws {
        let arena = Arena()
        var deep = ArenaList<Case.Deep>.Builder(in: arena)
        try deep.append(Case.Deep(ArenaList(count: 2, in: arena)))
        let list = Case.Deep(try deep.finish())
        #expect(list.contents[0].contents.count == 2)
    }

    @Test func buildersInterleave() throws {
        let arena = Arena()
        var outer = ArenaList<ArenaList<UInt32>>.Builder(in: arena)
        for n in 0..<4 {
            var inner = ArenaList<UInt32>.Builder(in: arena)
            for i in 0..<UInt32(100 * n) {
                try inner.append(i)
            }
            try outer.append(inner.finish())
        }
        do {
            // A builder that is not finished drops its elements.
            var dropped = ArenaList<UInt64>.Builder(in: arena)
            try dropped.append(1)
            try outer.append(ArenaList([7], in: arena))
        }
        #expect(try outer.finish().map { Array($0) } == (0..<4).map { n in Array(0..<UInt32(100 * n)) } + [[7]])
    }

    @Test func fixedListsInABuilder() throws {
        let arena = Arena()
        var builder = ArenaList<FixedList<3, UInt16>>.Builder(in: arena)
        for start in [1, 4] as [UInt16] {
            let list = try builder.append()
            for i in 0..<3 {
                list[i] = start + UInt16(i)
            }
        }
        #expect(try builder.finish().map { Array($0) } == [[1, 2, 3], [4, 5, 6]])
    }

    @Test func allocationsFailWithoutRoom() throws {
        let arena = Arena(max: 64)
        let text = try ArenaString(String(repeating: "x", count: 40), in: arena)
        let count = arena.count
        #expect(throws: TooLargeError()) { try ArenaString(String(repeating: "x", count: 40), in: arena) }
        #expect(throws: TooLargeError()) { try ArenaList<UInt64>(count: 1 << 40, in: arena) }
        #expect(throws: TooLargeError()) {
            var builder = ArenaList<UInt64>.Builder(in: arena)
            for i in 0..<9 as Range<UInt64> {
                try builder.append(i)
            }
        }
        #expect(arena.count == count && text.count == 40)
        // Room that a builder took is free again.
        _ = try ArenaList<UInt8>(count: 16, in: arena)
        #expect(arena.count == 64)
    }

    @Test func textCopies() throws {
        let arena = Arena()
        let text = try ArenaString("Dune", in: arena)
        let copies = [try ArenaString(copying: text, in: arena), try ArenaString(copying: text, in: Arena())]
        #expect(copies.allSatisfy { $0 == text } && copies[0].offset != text.offset)
        #expect(!(text < copies[0]) && text == "Dune" && text != "Dunes")
    }

    @Test func truncatesToItsCount() throws {
        for arena in [Arena(), Arena([])] {
            let count = arena.count
            arena.truncate(to: count)
            _ = try ArenaString("Dune", in: arena)
            arena.truncate(to: count)
            #expect(arena.count == Arena.reserved)
        }
    }

    @Test func handleOfAnotherArenaTraps() async {
        await #expect(processExitsWith: .failure) {
            let r = try Case.R(in: Arena())
            r.c = try ArenaString("a", in: Arena())
        }
        await #expect(processExitsWith: .failure) {
            var builder = ArenaList<Case.R>.Builder(in: Arena())
            _ = try Value(builder.append()).json(work: Arena())
        }
        await #expect(processExitsWith: .failure) {
            _ = try ArenaList<UInt8>(count: 1, in: Arena())[1]
        }
    }

    /// Bytes that a call reads don't change under it.
    @Test func writesToAnArenaInUseTrap() async {
        await #expect(processExitsWith: .failure) {
            let r = try Case.R(in: Arena())
            // An error is not a trap.
            try? Value(r).json(to: { _ in r.c = r.c }, work: Arena())
        }
    }

    @Test func linkedPackages() throws {
        let arena = Arena()
        let text = #"{"name":"new","books":[],"byIsbn":{},"short":"a"}"#
        let value = try Value(json: text.utf8.span, as: Library.shelfType, in: arena)
        #expect(Library.Shelf(value.view).name == "new")
        #expect(Library.compiled.imports.map(\.package) == ["example:api"])
        #expect(Branch.compiled.imports.contains { $0 === Library.compiled })

        // A document that uses a compiled package builds with its document, and has its types.
        let document = try SchemaDocument(json: #"{"$schema":"laze:schema","$package":"example:x","$use":{"api":"example:api"},"b":"api.book"}"#.utf8.span)
        let package = try build(document, with: [SchemaDocument(of: Api.compiled)])
        #expect(package.imports[0] === Api.compiled)
        #expect(package.layoutHash(of: "b") == Api.compiled.layoutHash(of: "book"))
    }

    /// A type has the kind and the elements of the one that it names, also through an import.
    @Test func kindsAndElements() async throws {
        #expect([Library.bookType, Library.taggedType, Api.formatType].map(\.kind) == ["record", "record", "enum"])
        #expect(Maps.nextType.element == Maps.numbersType && Maps.agesType.element.kind == "tuple")
        let dims = Library.packerInterface.members[0].params[0].type
        #expect(dims.kind == "list" && dims.element.linked === Api.compiled && dims.element.kind == "u8")
        try Api.formatType.checkScalar(1)
        #expect(throws: CallError.self) { try Api.formatType.checkScalar(2) }
        await #expect(processExitsWith: .failure) { _ = Api.bookType.element }
    }
}
