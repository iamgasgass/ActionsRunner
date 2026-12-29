import Foundation
import Testing
@testable import OnDeviceKit

#if os(macOS) || os(Linux)
/// `awk` e `git` degli script, confrontati con quelli veri.
@Suite struct AwkGitTests {
    private static func run(_ words: [String], in folder: URL, environment: [String: String] = [:]) throws -> (output: String, code: Int32) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = words
        process.currentDirectoryURL = folder
        process.environment = ["HOME": folder.path, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "LC_ALL": "C", "TZ": "UTC", "GIT_CONFIG_NOSYSTEM": "1"].merging(environment) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    private static func mine(_ script: String, in root: URL, _ temp: TempProject) throws -> (output: String, code: Int32) {
        let place = temp.root.appendingPathComponent("lavoro-\(UUID().uuidString)")
        for name in ["s", "t"] { try FileManager.default.createDirectory(at: place.appendingPathComponent(name), withIntermediateDirectories: true) }
        let files = ShellFiles(root: root, shadow: place.appendingPathComponent("s"), writable: [], temporary: place.appendingPathComponent("t")), output = ShellOutput(), error = ShellOutput()
        let shell = ShellInterpreter(files: files, folder: root, environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"])
        let code = try shell.run(try ShellParser.parse(script), streams: ShellStreams(input: ShellInput(), output: output, error: error))
        return (String(decoding: output.data, as: UTF8.self), code)
    }

    static let data = "MARKETING_VERSION = 1.2.3;\nCURRENT_PROJECT_VERSION = 45;\n\n  nome: \"App, prova\"  x\na,b,,d\n10 9 abc 3.5\n<string>7</string>\n// inizio\nriga uno\nriga due\n// fine\nultima 1e2 0x1A\n"

    static let programs = [
        "awk '{print $1}' d.txt", "awk '{ print $NF, NF, NR }' d.txt", "awk -F= '/VERSION/ { print $2 }' d.txt", #"awk -F '[ =;]+' '/MARKETING_VERSION/ {print $2; exit}' d.txt"#,
        #"awk -F'[<>]' '/string/{print $3}' d.txt"#, "awk -F, 'NF > 2 { print $3 \"|\" $4; $2 = \"z\"; print; print NF }' d.txt", "awk '/inizio/,/fine/' d.txt", "awk '/inizio/{f=1;next} /fine/{f=0} f' d.txt",
        "awk 'END { print NR, $0 }' d.txt", "awk 'BEGIN { x[\"a\"] = 1; x[\"b\"]; for (k in x) n++; print n, (\"a\" in x), (\"c\" in x), length(x); delete x[\"a\"]; print length(x) }'",
        #"awk '{ gsub(/[0-9]+/, "<&>"); sub(/a/, "\\&"); print }' d.txt"#, #"awk 'BEGIN { s = "uno due tre"; n = split(s, p, " "); print n, p[1], p[3]; print substr(s, 5, 3), substr(s, 9), index(s, "due"), toupper(s), length(s) }'"#,
        #"awk 'BEGIN { printf "%5d|%-5s|%05.2f|%x|%c|%s|%%|%.2s\n", 42, "ab", 3.14159, 255, 65, 1/4, "xyz" }'"#, "awk 'BEGIN { print 1/3, 100000 * 10, 1e6, 0.1 + 0.2, 2 ^ 10, 7 % 3, -2 ^ 2, 1 - 1, 1 \" \" -1 }'",
        "awk 'BEGIN { print (3 > 2 ? \"si\" : \"no\"), (\"10\" < \"9\"), (10 < 9), !0, !\"a\", (1 == 1.0), (\"a\" \"b\" == \"ab\") }'", "awk '$1 == 10 { print \"ok\" } $1 > $2 { print \"maggiore\", NR }' d.txt",
        "awk -v n=5 -v 't=a\\tb' 'BEGIN { print n + 1, t }'", "awk 'BEGIN { i = 0; do { i++; if (i == 3) continue; if (i > 5) break; printf \"%d \", i } while (1); print \"\"; for (;;) { if (++j > 3) break }; print j; while (j-- > 0) k += j; print k }'",
        "awk 'function f(a, b) { a[\"x\"] = 9; b = 3; return b * 2 }\nBEGIN { print f(t), t[\"x\"], b }'", "awk 'function fatt(n) { return n <= 1 ? 1 : n * fatt(n - 1) } BEGIN { print fatt(10) }'",
        "awk 'BEGIN { while ((getline riga < \"d.txt\") > 0) n++; close(\"d.txt\"); print n; getline riga < \"d.txt\"; print riga }'", "awk 'match($0, /[0-9]+\\.[0-9]+/) { print RSTART, RLENGTH, substr($0, RSTART, RLENGTH) }' d.txt",
        "awk 'BEGIN { RS = \"\" } { print NR \": \" $1 }' d.txt", "awk 'BEGIN { FS = \",\"; OFS = \"-\" } { $1 = $1 } 1' d.txt", "awk 'BEGIN { exit 3 } END { print \"fine\" }'", "awk '!v[$1]++ { c++ } END { print c }' d.txt",
        "echo '1.2.3' | awk -F. -v OFS=. '{ $NF = $NF + 1; print }'", "awk 'NR == 2 || NR == 4 { print NR; if (NR == 2) print \"due\"; else print \"quattro\" }' d.txt", "awk '{ print > \"fuori.txt\" } END { close(\"fuori.txt\") }' d.txt; cat fuori.txt",
        "awk '{ $3 = \"\"; print; NF = 2; print $0 }' d.txt", "awk 'BEGIN { a = \"x\"; b = a++ ; print a, b; c = d = 4; print c + d; print length(), 1,2; x = 5; x ^= 2; x %= 7; print x }'", "awk '$0 ~ \"^riga\" && $2 !~ /due/ { print FILENAME, FNR }' d.txt",
        "awk 'BEGIN { print length(\"abc\") length(\"de\"); print 1 + 2 \" \" 3; print \"a\" > \"/dev/stdout\"; print -1 \" \" -1; print (1==1) }'", "awk '{ n = $1 + 0; s += n } END { print s, int(3.9), int(-3.9), sqrt(16) }' d.txt",
        "awk 'BEGIN { m[1, 2] = 3; for (k in m) { split(k, p, SUBSEP); print p[1], p[2] }; if ((1, 2) in m) print \"c\" }'", "awk '/^[[:space:]]+[a-z]+:/ { sub(/^[ \\t]+/, \"\"); print }' d.txt", "awk 'BEGIN{print substr(\"ciao\",2)}{next}END{print (ENVIRON[\"HOME\"]!=\"\")}' d.txt",
    ]

    @Test(arguments: programs) func matchesAwk(_ script: String) throws {
        let temp = try TempProject(), real = try TempProject()
        try temp.write("p/d.txt", Self.data)
        try real.write("d.txt", Self.data)
        let ours = try Self.mine(script, in: temp.root.appendingPathComponent("p", isDirectory: true), temp), theirs = try Self.run(["bash", "-c", script], in: real.root)
        #expect(ours.output == theirs.output && ours.code == theirs.code, "\(theirs)")
    }

    static let questions = [
        "git rev-parse HEAD", "git rev-parse --short HEAD", "git rev-parse --short=10 HEAD~3", "git rev-parse --abbrev-ref HEAD", "git rev-parse HEAD^2 HEAD^^ HEAD~2^0 v1.0 'v1.0^{commit}'", "git rev-parse --is-inside-work-tree", "git rev-parse --git-dir", "git rev-parse --verify niente", "git rev-parse niente",
        "git rev-list --count HEAD", "git rev-list HEAD | wc -l | tr -d ' '", "git rev-list HEAD --count --no-merges", "git rev-list --first-parent --count HEAD", "git rev-list --count v1.0..HEAD", "git rev-list --count --all", "git rev-list --max-count=1 HEAD", "git rev-list --tags -n1 2>/dev/null; true",
        "git log -1 --format=%H", "git log -1 --pretty=format:%h; echo", "git log --oneline | cat", "git log --format='%h|%an|%ae|%at|%ct|%s|%P|%T'", "git log -2 --pretty=format:'%ad %cd' --date=short", "git log -1 --format=%cd", "git log -1 --format='%aI %ci %cD'", "git log -1 --date=format:%Y%m%d%H%M --format=%cd", "git log --reverse --format=%s v1.0..HEAD", "git show -s --format=%B HEAD", "git show -s --format=%ct",
        "git describe", "git describe --tags", "git describe --tags --abbrev=0", "git describe --tags --long", "git describe --always --dirty", "git describe --tags --match 'v1*'", "git describe --exact-match", "git describe --tags HEAD~1", "git describe --tags --exclude 'l*' --abbrev=4", "git describe v1.0",
        "git tag", "git tag -l 'v*'", "git tag --points-at HEAD", "git branch --show-current", "git symbolic-ref --short HEAD", "git symbolic-ref HEAD", "git config --get remote.origin.url", "git config remote.origin.url", "git config --get niente.x", "git remote get-url origin", "git remote",
        "git diff --quiet HEAD; echo $?", "git diff-index --quiet HEAD --; echo $?", "cd dir && git rev-parse --short HEAD", "git -C dir rev-list --count HEAD",
    ]

    /// Un repository con rami uniti, tag dei due tipi e molti commit; `packs` lo comprime come dopo un clone.
    private static func repository(packs: Bool, changed: Bool) throws -> (TempProject, URL) {
        let temp = try TempProject(), root = temp.root.appendingPathComponent("p", isDirectory: true)
        try temp.write("p/a.txt", String(repeating: "una riga che si ripete\n", count: 400))
        try temp.write("p/dir/b.txt", "b\n")
        var time = 1_700_000_000
        func git(_ words: String...) throws {
            time += 3600
            let stamp = "\(time) +0130"
            let result = try run(["git", "-c", "user.name=Ada Prova", "-c", "user.email=ada@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"] + words, in: root, environment: ["GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp])
            #expect(result.code == 0, "\(words) \(result.output)")
        }
        try git("init", "-q")
        try git("add", ".")
        try git("commit", "-q", "-m", "Primo")
        try git("tag", "-a", "v1.0", "-m", "Uno")
        for index in 0 ..< 12 { try temp.write("p/a.txt", String(repeating: "una riga che si ripete\n", count: 400) + "\(index)\n"); try git("commit", "-q", "-a", "-m", "Modifica \(index) è\n\nCorpo\ndi più righe") }
        try git("tag", "leggero")
        try git("checkout", "-q", "-b", "lato")
        try temp.write("p/dir/c.txt", "c\n")
        try git("add", ".")
        try git("commit", "-q", "-m", "Laterale")
        try git("checkout", "-q", "main")
        try temp.write("p/dir/b.txt", "bb\n")
        try git("commit", "-q", "-a", "-m", "Titolo\nsu due righe")
        try git("merge", "-q", "--no-ff", "-m", "Unione", "lato")
        try git("remote", "add", "origin", "https://example.com/a/b.git")
        if packs { try git("gc", "-q") }
        if changed { try temp.write("p/dir/b.txt", "cambiato\n") }
        return (temp, root)
    }

    @Test(arguments: [false, true]) func matchesGit(_ packs: Bool) throws {
        let (temp, root) = try Self.repository(packs: packs, changed: packs)
        for script in Self.questions {
            let theirs = try Self.run(["bash", "-c", script], in: root)
            do {
                let ours = try Self.mine(script, in: root, temp)
                #expect(ours.output == theirs.output && ours.code == theirs.code, "\(script): \(ours) invece di \(theirs)")
            } catch let error as ShellUnsupported { #expect(script.contains("--tags -n1"), "\(script): \(error)") }
        }
        #expect(try Self.mine("git rev-parse --show-toplevel", in: root, temp).output == root.path + "\n")
    }

    /// Un progetto importato da uno zip non ha la cronologia: `git` risponde come farebbe su un Mac.
    @Test func answersLikeGitWithoutARepository() throws {
        let temp = try TempProject()
        try temp.write("p/a.txt", "a")
        let result = try Self.mine("git rev-list --count HEAD; echo $?; v=$(git describe --tags 2>/dev/null || echo 0); echo $v", in: temp.root.appendingPathComponent("p", isDirectory: true), temp)
        #expect(result.output == "128\n0\n")
    }
}
#endif
