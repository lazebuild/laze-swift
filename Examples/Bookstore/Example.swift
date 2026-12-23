import Laze

typealias Book = Bookstore.Book

/// Why a request was refused.
enum Refusal: Error, Equatable {
    case rule(String, path: String)
}

/// Reads a book from JSON that a client sent, checks it, and answers with its next edition.
///
/// `arena` and `work` are the caller's working memory, a pair for each task. Used again, they keep their
/// buffers.
func revise(json: Span<UInt8>, rules: Rules, arena: Arena, work: Arena) throws -> [UInt8] {
    arena.clear()

    // Decode into the arena. Its max bounds what a client can make this task allocate.
    let value = try Value(json: json, as: Bookstore.bookType, in: arena)

    // Check the rules of the schema in place, up to the first violation.
    try rules.check(value, work: work) { violation in
        throw Refusal.rule(violation.message, path: violation.path)
    }

    // Read and write the book where it is. Nothing is copied.
    let book = Book(value.view)
    book.edition += 1
    book.published = true
    return try value.json(work: work)
}

/// Builds a book in `arena`, beside what it holds.
func makeBook(path: String, by familyNames: [String], in arena: Arena) throws -> Book {
    let book = try Book(in: arena)
    book.path = try ArenaString(path, in: arena)
    book.edition = 1

    let authors = try ArenaList<Bookstore.Author>(count: familyNames.count, in: arena)
    for (author, name) in zip(authors, familyNames) {
        author.familyName = try ArenaString(name, in: arena)
    }
    book.author = authors
    return book
}

/// The host code that the pages import.
struct Shop: Pages.Links {
    func book(book: Book, in arena: Arena) throws -> Html.Url {
        try Html.Url(sanitizing: "https://books.example/\(book.path)", in: arena)
    }
}

/// The page of a book. Each value is escaped for where it is written.
private let source = """
    {% define book %}
    <h1>{{ book.path }}</h1>
    {% for author in book.author %}<p>{{ author.familyName }}</p>{% end %}
    <a href="{{ links.book(book) }}">Buy edition {{ book.edition }}</a>
    {% end %}
    """

/// Compiles the pages and links them to the shop. Do it once, at startup. Every task shares the client.
func loadPages() throws -> Pages.PagesClient {
    let (file, _) = try compile([TemplateSource(label: "book.tmpl", text: source)], as: .html, for: Pages.compiled)
    let set = try TemplateSet(file: file, packages: [Pages.compiled])
    let instance = try set.instantiate(with: [Pages.LinksImplementation(Shop())])
    return try Pages.PagesClient(instance.export(named: "pages")!)
}

/// Renders the page of a book. `call` is the caller's, one for each task.
func render(_ book: Book, pages: Pages.PagesClient, call: Call) throws -> String {
    var page: [UInt8] = []
    try pages.book(
        book: book, out: { page.append(copying: $0) },
        reports: { print(Html.Report($0)) }, call)
    return String(decoding: page, as: UTF8.self)
}
