import Laze
import Testing

@testable import Bookstore

/// Runs `Examples/Bookstore`.
struct BookstoreTests {
    private let arena = Arena()
    private let work = Arena()

    @Test func revises() throws {
        let rules = try Rules(Bookstore.bookType)
        let request = #"{"path":"publishers/1/books/2","isbn":["978-0060853983"],"price":1099,"published":false,"edition":1,"author":[]}"#
        for _ in 0..<2 {
            let answer = try revise(json: request.utf8.span, rules: rules, arena: arena, work: work)
            let want = request.replacing("false", with: "true").replacing(#""edition":1"#, with: #""edition":2"#)
            #expect(String(decoding: answer, as: UTF8.self) == want)
        }
        let bad = request.replacing("1099", with: "-1")
        #expect(throws: Refusal.rule("price must not be negative", path: "/price")) {
            try revise(json: bad.utf8.span, rules: rules, arena: arena, work: work)
        }
        #expect(throws: CodecError.self) { try revise(json: "{".utf8.span, rules: rules, arena: arena, work: work) }
    }

    @Test func tasksShareRules() async throws {
        let rules = try Rules(Bookstore.bookType)
        await withTaskGroup { group in
            for price in 0..<8 {
                group.addTask {
                    let (arena, work) = (Arena(), Arena())
                    for _ in 0..<50 {
                        arena.clear()
                        let json = #"{"path":"publishers/1/books/2","isbn":["978-0060853983"],"price":\#(price - 4),"published":false,"edition":1,"author":[]}"#
                        let answer = try? revise(json: json.utf8.span, rules: rules, arena: arena, work: work)
                        #expect((answer != nil) == (price >= 4))
                    }
                }
            }
        }
    }

    @Test func renders() throws {
        let pages = try loadPages()
        let book = try makeBook(path: "good & omens", by: ["Pratchett", "<Gaiman>"], in: arena)
        let page = try render(book, pages: pages, call: Call(out: work))
        #expect(
            page == """
                <h1>good &amp; omens</h1>
                <p>Pratchett</p><p>&lt;Gaiman&gt;</p>
                <a href="https://books.example/good%20&amp;%20omens">Buy edition 1</a>

                """)
    }
}
