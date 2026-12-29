import Foundation

/// Esegue i programmi di `awk`. Come per la shell, ciò che non si conosce è un errore.
final class AwkInterpreter {
    // MARK: Valori

    enum Value {
        case empty, number(Double), text(String)
        /// Un testo letto da fuori, che vale come numero se ne ha l'aspetto.
        case input(String)
    }

    private final class Table { var items: [String: Value] = [:]; var order: [String] = [] }
    private final class Cell { var value: Value = .empty; var table: Table? }
    private enum Flow: Error { case next, exit, breaks, continues, returns(Value) }

    indirect enum Expression {
        case number(Double), text(String), regex(String)
        case variable(String), field(Expression), element(String, [Expression])
        case assign(Expression, String, Expression), change(Expression, by: Double, isPrefix: Bool)
        case unary(String, Expression), binary(String, Expression, Expression), and(Expression, Expression), or(Expression, Expression), choice(Expression, Expression, Expression)
        case match(Expression, Expression, isNegated: Bool), contains([Expression], String), joined(Expression, Expression), group(Expression)
        case call(String, [Expression]), function(String, [Expression]), getline(into: Expression?, from: Expression?)
    }

    indirect enum Statement {
        case expression(Expression), print([Expression], to: (String, Expression)?), printf([Expression], to: (String, Expression)?)
        case block([Statement]), test(Expression, Statement, Statement?), loop(Expression, Statement), until(Statement, Expression)
        case count(Statement?, Expression?, Statement?, Statement), each(String, in: String, Statement)
        case next, nextFile, exit(Expression?), breaks, continues, returns(Expression?), delete(String, [Expression]?)
    }

    enum Pattern { case begin, end, always, test(Expression), range(Expression, Expression) }

    struct Program {
        var rules: [(pattern: Pattern, action: Statement?)] = []
        var functions: [String: (parameters: [String], body: Statement)] = [:]
    }

    private let program: Program, shell: ShellInterpreter, streams: ShellStreams
    private var globals: [String: Cell] = [:], frames: [[String: Cell]] = []
    private var record = "", fields: [String]? = nil, isRecordStale = false
    private var fieldCache: [Value] = []
    private var regexes: [String: NSRegularExpression] = [:]
    private var outputs: [String: Data] = [:], readers: [String: ShellInput] = [:]
    private var arguments: [String] = [], position = 1, current: ShellInput?, usedInput = false
    private var active = Set<Int>(), steps = 0, code: Int32 = 0
    private var random = SplitMix(state: 1)

    private struct SplitMix { var state: UInt64; mutating func next() -> Double { state &+= 0x9E37_79B9_7F4A_7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return Double((z ^ (z >> 31)) >> 11) / 9007199254740992 } }

    // MARK: Avvio

    static func run(_ a: [String], _ shell: ShellInterpreter, _ streams: ShellStreams) throws -> Int32 {
        var words = a[...], separator: String?, assignments: [(String, String)] = [], source: [String] = []
        while let word = words.first, word.hasPrefix("-"), word != "-" {
            words.removeFirst()
            if word == "--" { break }
            func value() throws -> String { if word.count > 2 { return String(word.dropFirst(2)) }; guard let next = words.popFirst() else { throw ShellUnsupported(detail: "awk \(word)") }; return next }
            switch word.dropFirst().first {
            case "F": separator = try value()
            case "v":
                let text = try value()
                guard let equal = text.firstIndex(of: "=") else { throw ShellUnsupported(detail: "awk -v \(text)") }
                assignments.append((String(text[..<equal]), String(text[text.index(after: equal)...])))
            case "f":
                let path = try value()
                guard let data = shell.files.read(shell.url(path)) else { return ShellTools.fail("awk", "can't open file \(path)", streams, code: 2) }
                source.append(String(decoding: data, as: UTF8.self))
            default: throw ShellUnsupported(detail: "awk \(word)")
            }
        }
        if source.isEmpty { guard let text = words.popFirst() else { return 2 }; source = [text] }
        var parser = try AwkParser(source.joined(separator: "\n"))
        let awk = AwkInterpreter(try parser.program(), shell: shell, streams: streams, arguments: ["awk"] + words)
        if let separator { awk.cell("FS").value = .text(separator == "t" ? "\t" : AwkParser.unescape(separator)) }
        for (name, value) in assignments { awk.cell(name).value = .input(AwkParser.unescape(value)) }
        return try awk.run()
    }

    private init(_ program: Program, shell: ShellInterpreter, streams: ShellStreams, arguments: [String]) {
        self.program = program; self.shell = shell; self.streams = streams; self.arguments = arguments
        for (name, value) in ["FS": " ", "OFS": " ", "ORS": "\n", "RS": "\n", "SUBSEP": "\u{1C}", "OFMT": "%.6g", "CONVFMT": "%.6g", "FILENAME": ""] { cell(name).value = .text(value) }
        for name in ["NR", "NF", "FNR", "RSTART"] { cell(name).value = .number(0) }
        cell("RLENGTH").value = .number(-1)
        let environment = Table(), list = Table()
        for (name, value) in shell.environment { environment.items[name] = .input(value); environment.order.append(name) }
        for (index, value) in arguments.enumerated() { list.items["\(index)"] = .input(value); list.order.append("\(index)") }
        cell("ENVIRON").table = environment
        cell("ARGV").table = list
        cell("ARGC").value = .number(Double(arguments.count))
    }

    private func run() throws -> Int32 {
        func actions(_ isWanted: (Pattern) -> Bool) throws { for rule in program.rules where isWanted(rule.pattern) { if let action = rule.action { try execute(action) } } }
        var isOver = false
        do {
            try actions { if case .begin = $0 { true } else { false } }
            if program.rules.contains(where: { if case .begin = $0.pattern { false } else { true } }) {
                while let line = try nextRecord() {
                    count("NR"); count("FNR")
                    set(record: line)
                    do { for (index, rule) in program.rules.enumerated() where try matches(rule.pattern, index) { if let action = rule.action { try execute(action) } else { streams.output.write(text(try field(0)) + text(cell("ORS").value)) } } } catch Flow.next {}
                }
            }
        } catch Flow.exit { isOver = true }
        do { if !isOver || code >= 0 { try actions { if case .end = $0 { true } else { false } } } } catch Flow.exit {}
        for (path, data) in outputs.sorted(by: { $0.key < $1.key }) where try !shell.files.write(data, to: shell.url(path)) { return ShellTools.fail("awk", path, streams, code: 2) }
        return code
    }

    private func matches(_ pattern: Pattern, _ index: Int) throws -> Bool {
        switch pattern {
        case .begin, .end: return false
        case .always: return true
        case .test(let test): return isTrue(try evaluate(test))
        case .range(let first, let last):
            if !active.contains(index) { guard isTrue(try evaluate(first)) else { return false }; active.insert(index) }
            if isTrue(try evaluate(last)) { active.remove(index) }
            return true
        }
    }

    // MARK: Lettura

    private func count(_ name: String) { cell(name).value = .number(number(cell(name).value) + 1) }

    private func nextRecord() throws -> String? {
        while true {
            if let current, let line = try read(current) { return line }
            current = nil
            var path: String?
            while position < Int(number(cell("ARGC").value)) {
                let word = cell("ARGV").table?.items["\(position)"].map(text) ?? ""
                position += 1
                if word.isEmpty { continue }
                // `nome=valore` tra i file è un'assegnazione.
                if let equal = word.firstIndex(of: "="), word[..<equal].wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil { cell(String(word[..<equal])).value = .input(AwkParser.unescape(String(word[word.index(after: equal)...]))); continue }
                path = word
                break
            }
            guard let path else {
                guard !usedInput else { return nil }
                usedInput = true
                current = streams.input
                continue
            }
            usedInput = true
            cell("FILENAME").value = .text(path)
            cell("FNR").value = .number(0)
            if path == "-" { current = streams.input } else {
                guard let data = shell.files.read(shell.url(path)) else { streams.error.write("awk: can't open file \(path)\n"); code = 2; throw Flow.exit }
                current = ShellInput(data)
            }
        }
    }

    private func read(_ input: ShellInput) throws -> String? {
        let separator = text(cell("RS").value)
        if separator == "\n" { return input.readLine()?.text }
        if separator.isEmpty {
            var lines: [String] = []
            while let line = input.readLine() { if line.text.isEmpty { if lines.isEmpty { continue }; break }; lines.append(line.text) }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        guard separator.utf8.count == 1, let byte = separator.utf8.first else { throw ShellUnsupported(detail: "awk con RS di più caratteri") }
        guard let line = input.read(until: byte) else { return nil }
        // L'ultimo "a capo" del file fa parte dell'ultimo record.
        return line
    }

    // MARK: Campi

    private func set(record line: String) {
        record = line
        fields = nil
        isRecordStale = false
        cell("NF").value = .empty
        isCountStale = true
    }
    private var isCountStale = false

    private func split() throws -> [String] {
        if let fields { return fields }
        let parts = try split(record, by: text(cell("FS").value), isParagraph: text(cell("RS").value).isEmpty)
        fields = parts
        isCountStale = false
        cell("NF").value = .number(Double(parts.count))
        return parts
    }

    private func split(_ text: String, by separator: String, isParagraph: Bool = false) throws -> [String] {
        if separator == " " { return text.split { $0 == " " || $0 == "\t" || $0 == "\n" }.map(String.init) }
        if text.isEmpty { return [] }
        if separator.isEmpty { return text.map(String.init) }
        if separator.count == 1, separator != "\\", !isParagraph { return text.components(separatedBy: separator) }
        let regex = try regex(isParagraph ? "(\(separator.count == 1 && !separator.first!.isLetter ? "[\(separator)]" : separator))|\n" : separator)
        var parts: [String] = [], start = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), !range.isEmpty else { continue }
            parts.append(String(text[start ..< range.lowerBound]))
            start = range.upperBound
        }
        return parts + [String(text[start...])]
    }

    private func field(_ index: Int) throws -> Value {
        guard index >= 0 else { throw ShellUnsupported(detail: "awk $\(index)") }
        if index == 0 {
            if isRecordStale { record = (fields ?? []).joined(separator: text(cell("OFS").value)); isRecordStale = false }
            return .input(record)
        }
        let parts = try split()
        return index <= parts.count ? .input(parts[index - 1]) : .empty
    }

    private func set(field index: Int, _ value: String) throws {
        if index == 0 { set(record: value); return }
        guard index > 0, index < 100_000 else { throw ShellUnsupported(detail: "awk $\(index)") }
        var parts = try split()
        while parts.count < index { parts.append("") }
        parts[index - 1] = value
        fields = parts
        cell("NF").value = .number(Double(parts.count))
        isRecordStale = true
    }

    // MARK: Conversioni

    private func text(_ value: Value) -> String {
        switch value {
        case .empty: ""
        case .text(let text), .input(let text): text
        case .number(let number): Self.format(number, "%.6g")
        }
    }
    private static func format(_ number: Double, _ format: String) -> String {
        if number == number.rounded(), abs(number) < 1e16 { return String(Int(number)) }
        return String(format: format, number)
    }
    private func printed(_ value: Value) -> String { if case .number(let number) = value { Self.format(number, text(cell("OFMT").value)) } else { text(value) } }

    static func prefix(_ text: String) -> Double {
        guard let match = text.prefixMatch(of: #/\s*([-+]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?)/#) else { return 0 }
        return Double(match.1.hasPrefix("+") ? match.1.dropFirst() : match.1) ?? 0
    }
    private static func looksNumeric(_ text: String) -> Bool { text.wholeMatch(of: #/\s*[-+]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?\s*/#) != nil }

    private func number(_ value: Value) -> Double {
        switch value {
        case .empty: 0
        case .number(let number): number
        case .text(let text), .input(let text): Self.prefix(text)
        }
    }
    private func isTrue(_ value: Value) -> Bool {
        switch value {
        case .empty: false
        case .number(let number): number != 0
        case .text(let text): !text.isEmpty
        case .input(let text): Self.looksNumeric(text) ? Self.prefix(text) != 0 : !text.isEmpty
        }
    }
    private func compare(_ a: Value, _ b: Value) -> Int {
        func numeric(_ value: Value) -> Double? {
            switch value {
            case .empty: 0
            case .number(let number): number
            case .text: nil
            case .input(let text): Self.looksNumeric(text) ? Self.prefix(text) : nil
            }
        }
        if let x = numeric(a), let y = numeric(b) { return x < y ? -1 : x > y ? 1 : 0 }
        let x = Array(text(a).utf8), y = Array(text(b).utf8)
        return x == y ? 0 : x.lexicographicallyPrecedes(y) ? -1 : 1
    }

    // MARK: Variabili

    private func cell(_ name: String) -> Cell {
        if let local = frames.last?[name] { return local }
        if let global = globals[name] { return global }
        let new = Cell()
        globals[name] = new
        return new
    }
    private func table(_ name: String) -> Table {
        let cell = cell(name)
        if let table = cell.table { return table }
        let new = Table()
        cell.table = new
        return new
    }
    private func key(_ parts: [Expression]) throws -> String { try parts.map { text(try evaluate($0)) }.joined(separator: parts.count > 1 ? text(cell("SUBSEP").value) : "") }

    private func get(_ name: String) throws -> Value {
        if name == "NF", isCountStale { _ = try split() }
        return cell(name).value
    }

    private func store(_ target: Expression, _ value: Value) throws {
        switch target {
        case .group(let inner): try store(inner, value)
        case .variable("NF"):
            var parts = try split()
            let count = Int(number(value))
            guard count >= 0, count < 100_000 else { throw ShellUnsupported(detail: "awk NF") }
            while parts.count < count { parts.append("") }
            fields = Array(parts.prefix(count))
            cell("NF").value = .number(Double(count))
            isRecordStale = true
        case .variable(let name):
            guard program.functions[name] == nil else { throw ShellUnsupported(detail: "awk") }
            cell(name).value = value
        case .field(let index): try set(field: Int(number(try evaluate(index))), text(value))
        case .element(let name, let parts):
            let table = table(name), key = try key(parts)
            if table.items.updateValue(value, forKey: key) == nil { table.order.append(key) }
        default: throw ShellUnsupported(detail: "un'assegnazione di awk")
        }
    }

    // MARK: Espressioni

    private func regex(_ pattern: String) throws -> NSRegularExpression {
        if let known = regexes[pattern] { return known }
        let made = try ShellRegex.awk(pattern)
        regexes[pattern] = made
        return made
    }
    private func pattern(_ expression: Expression) throws -> NSRegularExpression {
        if case .regex(let source) = expression { return try regex(source) }
        return try regex(text(try evaluate(expression)))
    }
    private func bool(_ value: Bool) -> Value { .number(value ? 1 : 0) }

    private func evaluate(_ expression: Expression) throws -> Value {
        switch expression {
        case .number(let number): return .number(number)
        case .text(let text): return .text(text)
        case .group(let inner): return try evaluate(inner)
        case .regex(let source): let line = text(try field(0)); return bool(try regex(source).firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil)
        case .variable(let name): return try get(name)
        case .field(let index): return try field(Int(number(try evaluate(index))))
        case .element(let name, let parts):
            let table = table(name), key = try key(parts)
            if let value = table.items[key] { return value }
            table.items[key] = .empty
            table.order.append(key)
            return .empty
        case .assign(let target, let operation, let value):
            var result = try evaluate(value)
            if !operation.isEmpty { result = .number(try calculate(operation, number(try evaluate(target)), number(result))) }
            try store(target, result)
            return result
        case .change(let target, let by, let isPrefix):
            let old = number(try evaluate(target))
            try store(target, .number(old + by))
            return .number(isPrefix ? old + by : old)
        case .unary(let operation, let value):
            let value = try evaluate(value)
            return operation == "!" ? bool(!isTrue(value)) : .number(operation == "-" ? -number(value) : number(value))
        case .binary(let operation, let left, let right):
            let a = try evaluate(left), b = try evaluate(right)
            switch operation {
            case "<": return bool(compare(a, b) < 0)
            case "<=": return bool(compare(a, b) <= 0)
            case ">": return bool(compare(a, b) > 0)
            case ">=": return bool(compare(a, b) >= 0)
            case "==": return bool(compare(a, b) == 0)
            case "!=": return bool(compare(a, b) != 0)
            default: return .number(try calculate(operation, number(a), number(b)))
            }
        case .and(let left, let right): return bool(try isTrue(evaluate(left)) && isTrue(evaluate(right)))
        case .or(let left, let right): return bool(try isTrue(evaluate(left)) || isTrue(evaluate(right)))
        case .choice(let test, let yes, let no): return try evaluate(isTrue(try evaluate(test)) ? yes : no)
        case .joined(let left, let right): let a = text(try evaluate(left)); return .text(a + text(try evaluate(right)))
        case .match(let value, let test, let isNegated):
            let line = text(try evaluate(value))
            return bool((try pattern(test).firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil) != isNegated)
        case .contains(let parts, let name): return bool(table(name).items[try key(parts)] != nil)
        case .getline(let target, let source): return try getline(target, source)
        case .function(let name, let arguments): return try call(name, arguments)
        case .call(let name, let arguments): return try builtin(name, arguments)
        }
    }

    private func calculate(_ operation: String, _ a: Double, _ b: Double) throws -> Double {
        switch operation {
        case "+": return a + b
        case "-": return a - b
        case "*": return a * b
        case "/", "%":
            guard b != 0 else { streams.error.write("awk: division by zero\n"); code = 2; throw Flow.exit }
            return operation == "/" ? a / b : fmod(a, b)
        case "^": return pow(a, b)
        default: throw ShellUnsupported(detail: "awk \(operation)")
        }
    }

    private func getline(_ target: Expression?, _ source: Expression?) throws -> Value {
        let line: String?
        if let source {
            let path = text(try evaluate(source))
            if readers[path] == nil { guard let data = path == "-" ? streams.input.readAll() : shell.files.read(shell.url(path)) else { return .number(-1) }; readers[path] = ShellInput(data) }
            line = try read(readers[path]!)
        } else {
            line = try nextRecord()
            if line != nil { count("NR"); count("FNR") }
        }
        guard let line else { return .number(0) }
        if let target { try store(target, .input(line)) } else { set(record: line); if source != nil { count("NR") } }
        return .number(1)
    }

    private func call(_ name: String, _ arguments: [Expression]) throws -> Value {
        guard let function = program.functions[name], arguments.count <= function.parameters.count, frames.count < 200 else { throw ShellUnsupported(detail: "la funzione \(name) di awk") }
        var frame: [String: Cell] = [:]
        for (index, parameter) in function.parameters.enumerated() {
            let cell = Cell()
            if index < arguments.count {
                // Una tabella si passa com'è, il resto si copia. Un nome mai usato può diventare una tabella nella funzione.
                if case .variable(let name) = arguments[index] {
                    let source = self.cell(name)
                    if source.table == nil, case .empty = source.value { source.table = Table() }
                    cell.table = source.table
                    cell.value = try get(name)
                } else { cell.value = try evaluate(arguments[index]) }
            }
            frame[parameter] = cell
        }
        frames.append(frame)
        defer { frames.removeLast() }
        do { try execute(function.body) } catch Flow.returns(let value) { return value }
        return .empty
    }

    private func builtin(_ name: String, _ arguments: [Expression]) throws -> Value {
        func value(_ index: Int) throws -> Value { guard index < arguments.count else { throw ShellUnsupported(detail: "awk \(name)") }; return try evaluate(arguments[index]) }
        switch name {
        case "length":
            if arguments.isEmpty { return .number(Double(text(try field(0)).unicodeScalars.count)) }
            if case .variable(let name) = arguments[0], let table = cell(name).table { if !table.items.isEmpty { return .number(Double(table.items.count)) } }
            return .number(Double(text(try value(0)).unicodeScalars.count))
        case "substr":
            let all = Array(text(try value(0)).unicodeScalars), start = max(1, number(try value(1)).rounded(.towardZero)), end = arguments.count > 2 ? start + number(try value(2)).rounded(.towardZero) : Double(all.count) + 1
            guard !start.isNaN, !end.isNaN else { return .text("") }
            // Come l'awk di macOS: un inizio prima del primo carattere vale 1.
            let from = Int(max(1, min(start, Double(all.count) + 1))), to = Int(max(Double(from), min(end, Double(all.count) + 1)))
            var out = String.UnicodeScalarView()
            out.append(contentsOf: all[(from - 1) ..< (to - 1)])
            return .text(String(out))
        case "index":
            let line = text(try value(0)), other = text(try value(1))
            if other.isEmpty { return .number(0) }
            return .number(line.range(of: other, options: .literal).map { Double(line.unicodeScalars.distance(from: line.startIndex, to: $0.lowerBound) + 1) } ?? 0)
        case "split":
            guard arguments.count >= 2, case .variable(let name) = arguments[1] else { throw ShellUnsupported(detail: "awk split") }
            let line = text(try value(0)), parts: [String]
            if arguments.count > 2 {
                if case .regex(let source) = arguments[2] { parts = source.count == 1 && source != " " ? try split(line, by: source) : try split(line, by: source == " " ? "[ ]" : source) } else { parts = try split(line, by: text(try value(2))) }
            } else { parts = try split(line, by: text(cell("FS").value)) }
            let table = table(name)
            (table.items, table.order) = ([:], [])
            for (index, part) in parts.enumerated() { table.items["\(index + 1)"] = .input(part); table.order.append("\(index + 1)") }
            return .number(Double(parts.count))
        case "sub", "gsub":
            guard arguments.count >= 2 else { throw ShellUnsupported(detail: "awk \(name)") }
            let regex = try pattern(arguments[0]), replacement = Array(text(try value(1))), target = arguments.count > 2 ? arguments[2] : .field(.number(0)), line = text(try evaluate(target))
            var out = "", start = line.startIndex, count = 0
            for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                guard let range = Range(match.range, in: line) else { continue }
                out += line[start ..< range.lowerBound]
                var index = 0
                while index < replacement.count {
                    if replacement[index] == "\\", index + 1 < replacement.count, "\\&".contains(replacement[index + 1]) { out.append(replacement[index + 1]); index += 1 } else if replacement[index] == "&" { out += line[range] } else { out.append(replacement[index]) }
                    index += 1
                }
                start = range.upperBound
                count += 1
                if name == "sub" { break }
            }
            if count > 0 { try store(target, .text(out + line[start...])) }
            return .number(Double(count))
        case "match":
            let line = text(try value(0)), regex = try pattern(arguments[1])
            guard let range = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)).flatMap({ Range($0.range, in: line) }) else { cell("RSTART").value = .number(0); cell("RLENGTH").value = .number(-1); return .number(0) }
            let start = Double(line.unicodeScalars.distance(from: line.startIndex, to: range.lowerBound) + 1)
            cell("RSTART").value = .number(start)
            cell("RLENGTH").value = .number(Double(line[range].unicodeScalars.count))
            return .number(start)
        case "sprintf": return .text(try format(arguments))
        case "tolower": return .text(text(try value(0)).lowercased())
        case "toupper": return .text(text(try value(0)).uppercased())
        case "int": return .number(number(try value(0)).rounded(.towardZero))
        case "sqrt": return .number(number(try value(0)).squareRoot())
        case "sin": return .number(sin(number(try value(0))))
        case "cos": return .number(cos(number(try value(0))))
        case "atan2": return .number(atan2(number(try value(0)), number(try value(1))))
        case "exp": return .number(exp(number(try value(0))))
        case "log": return .number(log(number(try value(0))))
        case "rand": return .number(random.next())
        case "srand": random = SplitMix(state: UInt64(bitPattern: Int64(arguments.isEmpty ? Date().timeIntervalSince1970 : number(try value(0))))); return .number(0)
        case "close": let path = text(try value(0)); readers[path] = nil; if let data = outputs[path] { _ = try shell.files.write(data, to: shell.url(path)) }; return .number(0)
        case "fflush": return .number(0)
        default: throw ShellUnsupported(detail: "awk \(name)")
        }
    }

    private func format(_ arguments: [Expression]) throws -> String {
        guard let first = arguments.first else { throw ShellUnsupported(detail: "awk printf") }
        var values = arguments.dropFirst(), rest = Array(text(try evaluate(first)))[...], out = ""
        func next() throws -> Value { guard let value = values.popFirst() else { throw ShellUnsupported(detail: "awk printf senza abbastanza valori") }; return try evaluate(value) }
        while let c = rest.popFirst() {
            guard c == "%" else { out.append(c); continue }
            var spec = ""
            while let c = rest.first, "-+ #0123456789.*".contains(c) { rest.removeFirst(); if c == "*" { spec += String(Int(number(try next()))) } else { spec.append(c) } }
            switch rest.popFirst() {
            case "%": out += "%"
            case let kind? where "di".contains(kind):
                let value = number(try next()).rounded(.towardZero)
                guard abs(value) < 9e18 else { throw ShellUnsupported(detail: "awk printf %d") }
                out += String(format: "%\(spec)lld", Int64(value))
            case let kind? where "ouxX".contains(kind): out += String(format: "%\(spec)ll\(kind)", Int64(number(try next()).rounded(.towardZero)))
            case let kind? where "fFeEgG".contains(kind): out += String(format: "%\(spec)\(kind)", number(try next()))
            case let kind? where "sc".contains(kind):
                let value = try next()
                var text = text(value)
                if kind == "c" { if case .number(let number) = value { text = Unicode.Scalar(UInt32(max(0, number))).map { String(Character($0)) } ?? "" } else { text = String(text.prefix(1)) } }
                let isLeft = spec.contains("-"), parts = spec.replacingOccurrences(of: "-", with: "").components(separatedBy: "."), width = Int(parts[0]) ?? 0
                if parts.count > 1 { text = String(text.prefix(Int(parts[1]) ?? 0)) }
                let blanks = String(repeating: " ", count: max(0, width - text.count))
                out += isLeft ? text + blanks : blanks + text
            case let kind: throw ShellUnsupported(detail: "awk printf %\(kind.map(String.init) ?? "")")
            }
        }
        return out
    }

    // MARK: Istruzioni

    private func write(_ text: String, to target: (String, Expression)?) throws {
        guard let (mode, expression) = target else { streams.output.write(text); return }
        let path = self.text(try evaluate(expression))
        switch path {
        case "/dev/stderr": streams.error.write(text)
        case "/dev/stdout", "-": streams.output.write(text)
        default:
            if outputs[path] == nil { outputs[path] = mode == ">>" ? shell.files.read(shell.url(path)) ?? Data() : Data() }
            outputs[path]!.append(contentsOf: text.utf8)
        }
    }

    private func execute(_ statement: Statement) throws {
        steps += 1
        guard steps < 20_000_000 else { throw ShellUnsupported(detail: "un ciclo senza fine") }
        /// Vero se il ciclo deve fermarsi.
        func body(_ statement: Statement) throws -> Bool { do { try execute(statement) } catch Flow.breaks { return true } catch Flow.continues {}; return false }
        switch statement {
        case .expression(let expression): _ = try evaluate(expression)
        case .print(let values, let target): try write((values.isEmpty ? text(try field(0)) : try values.map { printed(try evaluate($0)) }.joined(separator: text(cell("OFS").value))) + text(cell("ORS").value), to: target)
        case .printf(let values, let target): try write(try format(values), to: target)
        case .block(let all): for one in all { try execute(one) }
        case .test(let test, let yes, let no): if isTrue(try evaluate(test)) { try execute(yes) } else if let no { try execute(no) }
        case .loop(let test, let inner): while isTrue(try evaluate(test)) { if try body(inner) { break } }
        case .until(let inner, let test): repeat { if try body(inner) { break } } while isTrue(try evaluate(test))
        case .count(let start, let test, let step, let inner):
            if let start { try execute(start) }
            while try test.map({ isTrue(try evaluate($0)) }) ?? true { if try body(inner) { break }; if let step { try execute(step) } }
        case .each(let name, let list, let inner):
            // awk non promette un ordine: qui è quello di inserimento.
            for key in table(list).order where table(list).items[key] != nil { cell(name).value = .input(key); if try body(inner) { break } }
        case .next: throw Flow.next
        case .nextFile: current = nil; throw Flow.next
        case .exit(let value): if let value { code = Int32(truncatingIfNeeded: Int(number(try evaluate(value))) & 255) }; throw Flow.exit
        case .breaks: throw Flow.breaks
        case .continues: throw Flow.continues
        case .returns(let value): throw Flow.returns(try value.map(evaluate) ?? .empty)
        case .delete(let name, let parts):
            let table = table(name)
            guard let parts else { (table.items, table.order) = ([:], []); return }
            let key = try key(parts)
            if table.items.removeValue(forKey: key) != nil { table.order.removeAll { $0 == key } }
        }
    }
}
