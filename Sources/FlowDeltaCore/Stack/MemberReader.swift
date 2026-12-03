/// The members one side of an entity reads, for `MemberReferences` and call resolution.
package struct MemberReads: Sendable {
    /// Each member read, with one receiver per read: the names after `.` or `?.` in source order, then in a Swift
    /// callable in a type the members it reads through implicit `self`, as reads through `.type` of its type, and in
    /// TypeScript and JavaScript the members its destructurings name, through the destructured value. In Python,
    /// TypeScript and JavaScript, a plain assignment's target is not a read.
    package let receivers: [String: [MemberReceiver]]
    /// The receiver of each name after `.` or `?.`, by the UTF-16 offset in the file where the name's token starts,
    /// such as `foo`'s in `x.foo()`. Unlike `receivers`, it includes the targets of plain assignments. A name that is
    /// not an identifier token, such as Swift's `.init`, has none.
    package let receiverAt: [Int: MemberReceiver]
    /// The type the entity is or is in.
    package let selfType: String?
    /// The identifiers in the entity's tokens and declaration header.
    package let names: Set<String>
}

/// Reads the members that one side of a file's entities read, and what each read's receiver says about its type.
package struct MemberReader: Sendable {
    private let entities: [SourceEntity]
    private let typeNames: MemberTypeNames
    /// The modules and packages the file imports, by the names its code uses for them.
    package let imports: Set<String>

    /// A reader of the entities of one side of a file, whose snapshot gives its imports.
    package init(entities: [SourceEntity], snapshot: SourceSnapshot?, typeNames: MemberTypeNames) {
        self.entities = entities
        self.typeNames = typeNames
        imports = snapshot.map { MemberImports.names(in: $0.text, language: $0.language) } ?? []
    }

    package func reads(of entity: SourceEntity, language: SourceLanguage) -> MemberReads {
        let nested = nestedRanges(of: entity)
        let tokens = MemberDeclarations.leaves(of: entity.body, outside: nested)
        // A Python or script assignment such as `self.x = 1` can declare its member; a Swift or Go one needs the
        // declaration, so it uses the member.
        let writes = switch MemberFamily(language) {
        case .python, .script: MemberSyntax.writtenMembers(in: entity.body, language: language, outside: nested)
        case .swift, .go: Set<Int>()
        }
        let context = readingContext(of: entity, language: language)
        var receivers: [String: [MemberReceiver]] = [:]
        var receiverAt: [Int: MemberReceiver] = [:]
        for index in tokens.indices.dropFirst() {
            let token = tokens[index]
            let dot = tokens[index - 1]
            guard token.isNamed, dot.text == "." || dot.text == "?.", MemberReferences.isIdentifier(token.text)
            else { continue }
            let classified = receiver(ofDotAt: index - 1, in: tokens, context: context)
            receiverAt[token.range.start.utf16Offset] = classified
            if !writes.contains(token.range.start.utf16Offset) {
                receivers[token.text, default: []].append(classified)
            }
        }
        switch context.family {
        case .swift:
            // A bare `width` in a method reads the same member as `self.width`, so rewriting one as the other changes
            // no read.
            if let selfType = context.selfType {
                for member in MemberImplicitReads.reads(of: entity) {
                    receivers[member, default: []].append(.type(selfType))
                }
            }
        case .script:
            let destructured = destructuredReads(of: entity, language: language, in: (tokens, nested), context: context)
            for read in destructured {
                receivers[read.member, default: []].append(read.receiver)
            }
        case .python, .go:
            break
        }
        let names = tokens.map(\.text).filter(MemberReferences.isIdentifier) + (entity.declarationHeader ?? [])
        return MemberReads(receivers: receivers, receiverAt: receiverAt, selfType: context.selfType, names: Set(names))
    }

    /// The tokens that an entity's reads come from: its body's leaves in source order, without comments and, for a
    /// type, without the entities declared inside it.
    package func tokens(of entity: SourceEntity) -> [SyntaxNode] {
        MemberDeclarations.leaves(of: entity.body, outside: nestedRanges(of: entity))
    }

    /// What a receiver means inside one entity.
    package struct Context: Sendable {
        /// The entity's language family.
        package let family: MemberFamily
        /// The type the entity is or is in.
        package let selfType: String?
        /// The names that mean `selfType`: `self`, `this`, `Self`, `cls`, and a Go method's receiver.
        package let selfNames: Set<String>
    }

    /// The context in which `receiver(at:in:context:)` classifies the entity's receivers.
    package func readingContext(of entity: SourceEntity, language: SourceLanguage) -> Context {
        Context(
            family: MemberFamily(language),
            selfType: MemberDeclarations.container(of: entity),
            selfNames: selfNames(of: entity, language: language)
        )
    }

    /// The members that the entity's destructurings read, in source order, each with the receiver of the expression
    /// it destructures: `.variable("frame")` for `const {width} = frame`.
    private func destructuredReads(
        of entity: SourceEntity,
        language: SourceLanguage,
        in body: (tokens: [SyntaxNode], nested: [SourceRange]),
        context: Context
    ) -> [(member: String, receiver: MemberReceiver)] {
        let tokens = body.tokens
        let destructurings = MemberSyntax.destructuredMembers(in: entity.body, language: language, outside: body.nested)
        guard !destructurings.isEmpty else { return [] }
        var tokenAt: [Int: Int] = [:]
        for index in tokens.indices where tokenAt[tokens[index].range.start.utf16Offset] == nil {
            tokenAt[tokens[index].range.start.utf16Offset] = index
        }
        return destructurings.flatMap { destructuring in
            // The value's last token ends the expression, as the token before a dot ends a receiver.
            var last = destructuring.value
            while let child = last.children.last(where: { !$0.kind.hasSuffix("comment") }) {
                last = child
            }
            let classified = tokenAt[last.range.start.utf16Offset]
                .map { receiver(at: $0, in: tokens, context: context) } ?? .opaque
            return destructuring.members.filter(MemberReferences.isIdentifier).map { ($0, classified) }
        }
    }

    /// The ranges of the entities declared inside a type, which its reads leave out; none for any other entity.
    private func nestedRanges(of entity: SourceEntity) -> [SourceRange] {
        MemberDeclarations.ownType(of: entity) == nil
            ? []
            : MemberDeclarations.nestedRanges(in: entity, entities: entities)
    }

    /// The names that mean the entity's own type: `self`, `this`, `Self`, `cls`, and a Go method's receiver.
    private func selfNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        var names: Set = ["self", "this", "Self", "cls"]
        // `func (p *Panel) Area()` lists its receiver first, after `func (`; an unnamed receiver lists none.
        if language == .go, entity.kind == .method, let receiver = entity.parameterNames?.first,
           entity.declarationHeader?.dropFirst(2).first == receiver
        {
            names.insert(receiver)
        }
        return names
    }

    /// The receiver of the member read after the dot at `dot`: a Swift implicit member or key path, or else the
    /// expression that ends before the dot and any `?` or `!` after it.
    private func receiver(ofDotAt dot: Int, in tokens: [SyntaxNode], context: Context) -> MemberReceiver {
        var position = dot - 1
        if position >= 0, tokens[position].text == "?" || tokens[position].text == "!" {
            position -= 1
        }
        // Swift parses an implicit member's dot as a prefix operator, and a key path's `\.name` has no type.
        if context.family == .swift,
           tokens[dot].fieldName == "operation" || position < 0 || tokens[position].text == "\\"
        {
            return .implicit
        }
        return receiver(at: position, in: tokens, context: context)
    }

    /// What the expression that ends at the token at `tokenIndex` says about its type, as a receiver: `self` and its
    /// kin, a type name or alias, a constructor call or a call with a declared result, a variable, or nothing
    /// (`.opaque`) for a subscript result, a literal, `super`, an import, a well-known global, or an index outside
    /// `tokens`. In Swift a keyword such as `case` or `return` ends no expression, so a dot after it starts an
    /// implicit member, and the keyword gives `.implicit`.
    package func receiver(at tokenIndex: Int, in tokens: [SyntaxNode], context: Context) -> MemberReceiver {
        guard tokens.indices.contains(tokenIndex) else { return .opaque }
        let text = tokens[tokenIndex].text
        if text == ")" {
            return callResult(endingAt: tokenIndex, in: tokens, family: context.family)
        }
        if context.selfNames.contains(text) {
            return context.selfType.map(MemberReceiver.type) ?? .opaque
        }
        // A subscript result, a literal or `super` names no type.
        guard text != "super", MemberReferences.isIdentifier(text) else { return .opaque }
        // After a keyword, such as Swift's `case .swift:`, the dot starts an implicit member.
        guard tokens[tokenIndex].isNamed else { return context.family == .swift ? .implicit : .opaque }
        if context.family == .swift, let type = typeNames.aliases[text] {
            return .type(type)
        }
        if typeNames.declared[context.family]?.contains(text) == true {
            return .type(text)
        }
        if imports.contains(text) || MemberImports.globals(of: context.family).contains(text) {
            return .opaque
        }
        return text.first?.isUppercase == true ? .type(text) : .variable(text)
    }
}

extension MemberReader {
    /// The type of the call that ends at `close`: a constructor such as `Canvas()` or `new Canvas()`, or a callable
    /// whose every declaration in the analyzed files returns the same type name.
    ///
    /// It scans back to the matching `(`, so the work is the call's length.
    private func callResult(endingAt close: Int, in tokens: [SyntaxNode], family: MemberFamily) -> MemberReceiver {
        var depth = 0
        var index = close
        while index >= 0 {
            if tokens[index].text == ")", !tokens[index].isNamed {
                depth += 1
            } else if Self.opensParenthesis(tokens[index]) {
                depth -= 1
                if depth == 0 {
                    break
                }
            }
            index -= 1
        }
        guard index > 0, tokens[index - 1].isNamed else { return .opaque }
        let callee = tokens[index - 1].text
        if family == .swift, let type = typeNames.aliases[callee] {
            return .type(type)
        }
        if typeNames.declared[family]?.contains(callee) == true || family != .go && callee.first?.isUppercase == true {
            return .type(callee)
        }
        return typeNames.result(of: callee, family: family).map(MemberReceiver.type) ?? .opaque
    }

    /// Whether the token opens what a plain `)` closes: `(`, or a Swift string interpolation's `\(` or `\#(`. A `(`
    /// inside a string literal is part of a named token, so it opens nothing.
    private static func opensParenthesis(_ token: SyntaxNode) -> Bool {
        token.isNamed ? token.kind == "raw_str_interpolation_start" : token.text == "(" || token.text == "\\("
    }
}

/// The module and package names a file imports, read from its text, and each language's well-known globals.
enum MemberImports {
    static func names(in text: String, language: SourceLanguage) -> Set<String> {
        var names: Set<String> = []
        var inBlock = false
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = String(line.drop { $0 == " " || $0 == "\t" })
            switch MemberFamily(language) {
            case .go:
                names.formUnion(goImports(trimmed, inBlock: &inBlock))
            case .python:
                names.formUnion(pythonImports(trimmed, inBlock: &inBlock))
            case .script:
                names.formUnion(scriptImports(trimmed))
            case .swift:
                let words = trimmed.split(separator: " ")
                if let index = words.firstIndex(of: "import"), index + 1 < words.count {
                    names.formUnion(words[words.count - 1].split(separator: ".").prefix(1).map(String.init))
                }
            }
        }
        return names
    }

    /// The Swift type aliases a file declares, such as `typealias Review = GraphAccessibilityReview`, as each alias's
    /// name and its target's last name component.
    static func aliases(in text: String) -> [(name: String, target: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let index = words.firstIndex(of: "typealias"), index + 3 < words.count, words[index + 2] == "="
            else { return nil }
            let target = words[index + 3].prefix { $0 != "<" && $0 != "?" && $0 != "!" }
            guard let type = target.split(separator: ".").last, MemberReferences.isIdentifier(String(type)),
                  MemberReferences.isIdentifier(String(words[index + 1]))
            else { return nil }
            return (String(words[index + 1]), String(type))
        }
    }

    static func globals(of family: MemberFamily) -> Set<String> {
        switch family {
        case .script: scriptGlobals
        case .python: pythonGlobals
        case .go: goGlobals
        case .swift: []
        }
    }

    private static let scriptGlobals: Set<String> = [
        "Array", "Boolean", "Buffer", "Date", "Error", "Intl", "JSON", "Map", "Math", "Number", "Object", "Promise",
        "Reflect", "Set", "String", "Symbol", "console", "document", "exports", "globalThis", "localStorage",
        "location", "module", "navigator", "process", "require", "sessionStorage", "window"
    ]

    private static let pythonGlobals: Set<String> = [
        "argparse", "asyncio", "collections", "copy", "dataclasses", "datetime", "enum", "functools", "inspect",
        "io", "itertools", "json", "logging", "math", "os", "pathlib", "random", "re", "shutil", "string",
        "struct", "subprocess", "sys", "threading", "time", "typing", "unittest"
    ]

    private static let goGlobals: Set<String> = [
        "atomic", "bufio", "bytes", "context", "errors", "exec", "filepath", "fmt", "http", "io", "ioutil", "json",
        "log", "maps", "math", "os", "path", "rand", "reflect", "regexp", "slices", "sort", "strconv", "strings",
        "sync", "template", "time", "unicode", "url", "utf8"
    ]

    /// `import "fmt"`, `import al "path/x"` and the specs of an `import ( … )` block.
    private static func goImports(_ line: String, inBlock: inout Bool) -> [String] {
        var spec = Substring(line)
        if inBlock {
            if line.hasPrefix(")") {
                inBlock = false
                return []
            }
        } else if line.hasPrefix("import ") {
            spec = spec.dropFirst("import ".count).drop { $0 == " " }
            if spec.hasPrefix("(") {
                inBlock = true
                spec = spec.dropFirst()
            }
        } else {
            return []
        }
        let words = spec.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let path = words.first(where: { $0.hasPrefix("\"") }) else { return [] }
        if let alias = words.first, alias != path {
            return alias == "_" || alias == "." ? [] : [String(alias)]
        }
        let parts = path.trimmingQuotes.split(separator: "/")
        guard let last = parts.last else { return [] }
        let isVersion = last.first == "v" && last.dropFirst().allSatisfy(\.isNumber) && last.count > 1
        return [String(isVersion && parts.count > 1 ? parts[parts.count - 2] : last)]
    }

    /// `import a.b as c, d`, and the names of `from x import y` across a parenthesized list.
    private static func pythonImports(_ line: String, inBlock: inout Bool) -> [String] {
        var list: Substring
        if inBlock {
            list = Substring(line)
        } else if line.hasPrefix("import ") {
            list = line.dropFirst("import ".count)
            return list.split(separator: ",").compactMap { importedName($0, dotted: true) }
        } else if line.hasPrefix("from "),
                  let clause = line.split(separator: " import ", maxSplits: 1).dropFirst().first
        {
            list = clause.drop { $0 == " " }
            inBlock = list.hasPrefix("(")
        } else {
            return []
        }
        if list.contains(")") {
            inBlock = false
        }
        return list.split(separator: ",").compactMap { importedName($0, dotted: false) }
    }

    /// `import * as Y`, `import X, { a, b as c }`, and `const X = require(…)`.
    private static func scriptImports(_ line: String) -> [String] {
        let isImport = line.hasPrefix("import ") && line.contains(" from ")
        let isRequire = (line.hasPrefix("const ") || line.hasPrefix("let ") || line.hasPrefix("var "))
            && line.contains("require(")
        guard isImport || isRequire else { return [] }
        let head = line.split(separator: isImport ? " from " : "=", maxSplits: 1).first ?? ""
        let words = head.dropFirst(isImport ? "import ".count : 0)
            .split(whereSeparator: { $0 == "," || $0 == "{" || $0 == "}" })
        return words.compactMap { word in
            let parts = word.split(separator: " ")
            guard let last = parts.last, !["const", "let", "var", "type"].contains(String(last)) else { return nil }
            return MemberReferences.isIdentifier(String(last)) ? String(last) : nil
        }
    }

    /// The name an import clause binds: its alias, or its first (or only) dotted component.
    private static func importedName(_ clause: Substring, dotted: Bool) -> String? {
        let words = clause.split(whereSeparator: { " \t()\\".contains($0) })
        guard let first = words.first else { return nil }
        let name = words.count >= 3 && words[words.count - 2] == "as"
            ? String(words[words.count - 1])
            : String(dotted ? first.split(separator: ".").first ?? first : first)
        return MemberReferences.isIdentifier(name) ? name : nil
    }
}

private extension Substring {
    var trimmingQuotes: Substring {
        drop { $0 == "\"" }.prefix { $0 != "\"" }
    }
}
