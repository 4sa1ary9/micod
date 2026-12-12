// 改编自 Caby 的原生 Markdown 与代码渲染实现。
import Foundation

enum CodeSyntaxHighlighter {
    struct Token: Equatable, Sendable {
        enum Kind: Hashable, Sendable {
            case comment, keyword, string, number, typeOrFunction, property, plain
        }

        let range: NSRange
        let kind: Kind
    }

    /// 返回原文中按顺序排列、互不重叠的 UTF-16 范围。空白和标点沿用默认样式。
    static func tokenize(_ code: String, language: String?) -> [Token] {
        let hint = language?.split(maxSplits: 1, whereSeparator: \.isWhitespace).first
        let syntax = hint.flatMap { languages[normalizedHint(String($0))] } ?? .unknown
        var scanner = Scanner(code, language: syntax)
        return scanner.scan()
    }

    private struct Scanner {
        typealias Kind = Token.Kind

        let source: String.UnicodeScalarView
        let language: SnippetLanguage
        let keywords: Set<String>
        var index: String.Index
        var offset = 0
        var previous: UnicodeScalar?

        init(_ code: String, language: SnippetLanguage) {
            source = code.unicodeScalars
            self.language = language
            keywords = CodeSyntaxHighlighter.keywords[language] ?? []
            index = source.startIndex
        }

        private var shell: Bool { language == .shell || language == .git }
        private var script: Bool { language == .javascript || language == .typescript }
        private var startsShellWord: Bool {
            guard let previous else { return true }
            return previous.properties.isWhitespace || "|&;()<>".unicodeScalars.contains(previous)
        }

        mutating func scan() -> [Token] {
            var tokens: [Token] = []
            var expectsName = false
            while let scalar = peek() {
                let start = offset
                if scalar.properties.isWhitespace {
                    advance()
                    continue
                }
                let kind: Kind
                switch scalar {
                case "#" where language == .python || language == .unknown || shell && startsShellWord:
                    lineComment()
                    kind = .comment
                case "#" where language == .c || language == .cpp:
                    advance()
                    while peek() == " " || peek() == "\t" { advance() }
                    identifier()
                    kind = .keyword
                case "/" where peek(1) == "/" && !shell && ![.python, .lua, .sql, .json].contains(language):
                    lineComment()
                    kind = .comment
                case "/" where peek(1) == "*" && !shell && ![.python, .lua, .json].contains(language):
                    blockComment()
                    kind = .comment
                case "-" where peek(1) == "-" && (language == .sql || language == .lua ||
                    language == .unknown && (peek(2) == nil || peek(2)?.properties.isWhitespace == true)):
                    advance()
                    advance()
                    if language != .lua || !longString(lua: true) {
                        lineComment()
                    }
                    kind = .comment
                case "[" where language == .lua:
                    guard longString(lua: true) else {
                        advance()
                        expectsName = false
                        continue
                    }
                    kind = .string
                case "\"" where language == .json:
                    quoted(scalar)
                    kind = nextNonblank(acrossLines: true) == ":" ? .property : .string
                case "'" where language == .rust && isIdentifierStart(peek(1)):
                    advance()
                    identifier()
                    if peek() == "'" {
                        advance()
                        kind = .string
                    } else {
                        kind = .property
                    }
                case "'", "\"":
                    quoted(scalar)
                    kind = .string
                case "`" where shell || script || [.go, .sql, .unknown].contains(language):
                    quoted(scalar)
                    kind = .string
                case "$" where shell && (isIdentifierStart(peek(1)) || digit(peek(1)) ||
                    peek(1) == "{" && isIdentifierStart(peek(2))):
                    advance()
                    let braced = peek() == "{"
                    if braced { advance() }
                    identifier()
                    if braced && peek() == "}" { advance() }
                    kind = .property
                case "-" where language == .json && digit(peek(1)):
                    advance()
                    number()
                    kind = .number
                case "." where language != .rust && language != .json && previous != "." && digit(peek(1)):
                    number()
                    kind = .number
                case _ where digit(scalar):
                    number()
                    kind = .number
                case _ where isIdentifierStart(scalar):
                    let wordStart = index
                    let member = previous == "."
                    identifier()
                    let word = String(source[wordStart..<index])
                    if language == .rust, word == "r" || word == "br",
                        longString(lua: false) {
                        kind = .string
                    } else if language == .python, Self.pythonPrefixes.contains(word.lowercased()),
                              let quote = peek(), quote == "\"" || quote == "'" {
                        quoted(quote)
                        kind = .string
                    } else if keywords.contains(language == .sql ? word.lowercased() : word) {
                        tokens.append(Token(range: NSRange(location: start, length: offset - start), kind: .keyword))
                        expectsName = Self.declarations.contains(word)
                        continue
                    } else {
                        let next = nextNonblank()
                        if expectsName || next == "(" || language == .rust && peek() == "!" ||
                            shell && Self.shellCommands.contains(word) {
                            kind = .typeOrFunction
                        } else if member || script && next == ":" {
                            kind = .property
                        } else if !shell && language != .sql && word.unicodeScalars.first?.properties.isUppercase == true {
                            kind = .typeOrFunction
                        } else {
                            kind = .plain
                        }
                    }
                default:
                    advance()
                    expectsName = false
                    continue
                }
                if kind != .comment { expectsName = false }
                tokens.append(Token(range: NSRange(location: start, length: offset - start), kind: kind))
            }
            return tokens
        }

        private func peek(_ distance: Int = 0) -> UnicodeScalar? {
            let position = distance == 0 ? index : source.index(index, offsetBy: distance, limitedBy: source.endIndex)
            guard let position,
                  position != source.endIndex else { return nil }
            return source[position]
        }

        private mutating func advance() {
            let scalar = source[index]
            offset += scalar.value > 0xFFFF ? 2 : 1
            previous = scalar
            source.formIndex(after: &index)
        }

        private func nextNonblank(acrossLines: Bool = false) -> UnicodeScalar? {
            var position = index
            while position != source.endIndex {
                let scalar = source[position]
                if scalar != " " && scalar != "\t" && !(acrossLines && isNewline(scalar)) { return scalar }
                source.formIndex(after: &position)
            }
            return nil
        }

        private func isIdentifierStart(_ scalar: UnicodeScalar?) -> Bool {
            scalar == "_" || scalar == "$" && script || scalar?.properties.isXIDStart == true
        }

        private mutating func identifier() {
            while let scalar = peek(),
                  scalar == "_" || scalar == "$" && script || scalar.properties.isXIDContinue {
                advance()
            }
        }

        private func isNewline(_ scalar: UnicodeScalar) -> Bool {
            scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
        }

        private mutating func lineComment() {
            while let scalar = peek(), !isNewline(scalar) { advance() }
        }

        private mutating func blockComment() {
            let nested = [.rust, .swift, .kotlin, .sql].contains(language)
            var depth = 1
            advance()
            advance()
            while let scalar = peek(), depth > 0 {
                advance()
                if scalar == "*", peek() == "/" {
                    advance()
                    depth -= 1
                } else if nested, scalar == "/", peek() == "*" {
                    advance()
                    depth += 1
                }
            }
        }

        private mutating func quoted(_ quote: UnicodeScalar) {
            let triple = [.python, .swift, .kotlin, .java, .unknown].contains(language)
                && quote != "`" && peek(1) == quote && peek(2) == quote
            let multiline = triple || quote == "`" || shell || language == .sql || language == .rust
            let escapes = !(shell && quote == "'") && !(language == .go && quote == "`")
                && !(language == .kotlin && triple)
            advance()
            if triple {
                advance()
                advance()
            }
            while let scalar = peek(), multiline || !isNewline(scalar) {
                advance()
                if scalar == "\\" && escapes {
                    if let next = peek() {
                        advance()
                        if next == "\r", peek() == "\n" { advance() }
                    }
                } else if scalar == quote {
                    if triple {
                        if peek() == quote, peek(1) == quote {
                            advance()
                            advance()
                            break
                        }
                    } else if language == .sql && peek() == quote {
                        advance()
                    } else {
                        break
                    }
                }
            }
        }

        private mutating func longString(lua: Bool) -> Bool {
            // Lua 使用 [=*[ … ]=*]，Rust 使用 r#*" … "#*。
            let marker: UnicodeScalar = lua ? "=" : "#"
            let open: UnicodeScalar = lua ? "[" : "\""
            let close: UnicodeScalar = lua ? "]" : "\""
            var probe = self
            if lua {
                guard probe.peek() == "[" else { return false }
                probe.advance()
            }
            let markerStart = probe.offset
            while probe.peek() == marker { probe.advance() }
            let count = probe.offset - markerStart
            guard probe.peek() == open else { return false }
            probe.advance()
            self = probe
            while let scalar = peek() {
                advance()
                guard scalar == close else { continue }
                let start = offset
                while offset - start < count, peek() == marker { advance() }
                if offset - start == count, !lua || peek() == close {
                    if lua { advance() }
                    break
                }
            }
            return true
        }

        private func digit(_ scalar: UnicodeScalar?, radix: UInt32 = 10) -> Bool {
            guard let value = scalar?.value else { return false }
            switch value {
            case 48...57: return value - 48 < radix
            case 65...70: return value - 55 < radix
            case 97...102: return value - 87 < radix
            default: return false
            }
        }

        private mutating func digits(radix: UInt32 = 10) {
            while digit(peek(), radix: radix) || language != .json &&
                (peek() == "_" || language == .cpp && peek() == "'") && digit(peek(1), radix: radix) {
                advance()
            }
        }

        private mutating func number() {
            var radix: UInt32 = 10
            if language != .json, peek() == "0" {
                switch peek(1) {
                case "x", "X": radix = 16
                case "o", "O": radix = 8
                case "b", "B": radix = 2
                default: break
                }
                if radix != 10 {
                    advance()
                    advance()
                }
            }
            digits(radix: radix)
            if (radix == 10 || radix == 16), peek() == ".", digit(peek(1), radix: radix) {
                advance()
                digits(radix: radix)
            }
            let exponent = peek()
            if radix == 16 ? exponent == "p" || exponent == "P" : radix == 10 && (exponent == "e" || exponent == "E") {
                let signed = peek(1) == "-" || peek(1) == "+"
                if digit(peek(signed ? 2 : 1)) {
                    advance()
                    if signed { advance() }
                    digits()
                }
            }
            if [.c, .cpp, .rust, .java, .kotlin, .go].contains(language) {
                identifier()
            } else if script && peek() == "n" || language == .python && (peek() == "j" || peek() == "J") {
                advance()
            }
        }

        private static let declarations: Set<String> = [
            "class", "def", "enum", "fn", "fun", "func", "function", "interface", "namespace",
            "protocol", "record", "struct", "trait", "type", "typealias", "union"
        ]
        private static let pythonPrefixes: Set<String> = ["b", "br", "f", "fr", "r", "rb", "rf", "u"]
        private static let shellCommands: Set<String> = [
            "cd", "echo", "git", "printf", "pwd", "read", "source", "test", "alias", "eval"
        ]
    }

    private static let keywords: [SnippetLanguage: Set<String>] = [
        .python: "and as assert async await break case class continue def del elif else except False finally for from global if import in is lambda match None nonlocal not or pass raise return True try type while with yield",
        .c: "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while _Atomic _Bool _Generic",
        .cpp: "alignas alignof asm auto bool break case catch char char8_t char16_t char32_t class concept const consteval constexpr constinit const_cast continue co_await co_return co_yield decltype default delete do double dynamic_cast else enum explicit export extern false float for friend goto if inline int long mutable namespace new noexcept nullptr operator private protected register reinterpret_cast requires return short signed sizeof static static_assert static_cast struct switch template this thread_local throw true try typedef typeid typename union unsigned using virtual void volatile wchar_t while",
        .java: "abstract assert boolean break byte case catch char class const continue default do double else enum extends false final finally float for goto if implements import instanceof int interface long native new null package private protected record return sealed short static super switch synchronized this throw throws transient true try var void volatile while yield",
        .go: "break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var",
        .rust: "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while",
        .javascript: "async await break case catch class const continue debugger default delete do else export extends false finally for from function if import in instanceof let new null of return static super switch this throw true try typeof undefined var void while with yield",
        .typescript: "abstract any as asserts async await bigint boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function if implements import in infer instanceof interface is keyof let module namespace never new null number object of private protected readonly return satisfies static string super switch symbol this throw true try type typeof undefined unique unknown var void while with yield",
        .shell: "break case continue do done elif else esac export fi for function if in local readonly return set then time trap typeset unset until while",
        .git: "break case continue do done elif else esac export fi for function if in local readonly return set then time trap typeset unset until while",
        .json: "false null true",
        .swift: "actor any as associatedtype async await break case catch class continue convenience default defer deinit didSet do else enum extension fallthrough false fileprivate final for func get guard if import in init inout internal is lazy let mutating nil nonisolated open operator override package private protocol repeat required rethrows return self Self set some static struct subscript super switch throw throws true try typealias var weak where while willSet",
        .kotlin: "actual annotation as break by catch class companion const constructor continue crossinline data delegate do else enum expect external false final finally for fun get if import in infix init inline inner interface internal is lateinit noinline null object open operator out override package private protected reified return sealed set super suspend tailrec this throw true try typealias val var vararg when where while",
        .sql: "add all alter and as asc begin between by case check column commit constraint create cross database default delete desc distinct drop else end exists false foreign from full group having in index inner insert into is join key left like limit not null offset on or order outer over partition primary references right rollback select set table then true union unique update using values view when where with",
        .lua: "and break do else elseif end false for function goto if in local nil not or repeat return then true until while",
        .unknown: "and as async await break case catch class const continue def defer do else enum export false fn for from func function if import in interface let loop match new nil not null or pass private return static struct switch then throw true try type use val var while yield",
    ].mapValues { Set($0.split(separator: " ").map(String.init)) }

    private static func normalizedHint(_ hint: String) -> String {
        hint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    }

    private static let languages: [String: SnippetLanguage] = [
        "py": .python, "pyw": .python, "python": .python, "python3": .python,
        "c": .c, "h": .c, "c++": .cpp, "cpp": .cpp, "cc": .cpp, "cxx": .cpp,
        "hpp": .cpp, "hh": .cpp, "hxx": .cpp, "c-cpp": .cpp, "c / c++": .cpp,
        "java": .java, "go": .go, "golang": .go, "rust": .rust, "rs": .rust,
        "typescript": .typescript, "ts": .typescript, "tsx": .typescript, "mts": .typescript, "cts": .typescript,
        "javascript": .javascript, "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript,
        "shell": .shell, "sh": .shell, "bash": .shell, "zsh": .shell, "fish": .shell, "shellscript": .shell,
        "git": .git, "json": .json, "swift": .swift, "kotlin": .kotlin, "kt": .kotlin, "kts": .kotlin,
        "sql": .sql, "lua": .lua,
    ]
}

private enum SnippetLanguage: Hashable {
    case python, c, cpp, java, go, rust, typescript, javascript, shell, git
    case json, swift, kotlin, sql, lua, unknown
}
