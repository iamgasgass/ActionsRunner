import Foundation
import Testing
@testable import OnDeviceKit

/// L'interprete degli script, confrontato con la shell vera quando c'è.
@Suite struct ShellTests {
    private struct Outcome: Equatable { let output: String; let code: Int32; let files: [String: String] }

    private static func contents(_ folder: URL) -> [String: String] {
        Dictionary(FileTree.allFiles(in: folder).map { ($0.0, (try? String(contentsOf: $0.1, encoding: .utf8)) ?? "?") }, uniquingKeysWith: { a, _ in a })
    }

    static let files = ["a.txt": "uno\ndue\ntre\ndue\n", "dir/b.swift": "let versione = \"1.0\"\nlet nome = \"App\"\n", "dir/con spazio.txt": "x y\n", "dir/sotto/c.json": "{\"v\": 12}\n",
                        "script/altro.sh": "VALORE=letto\nsaluta() { echo \"ciao $1\"; return 3; }\n", "script/figlio.sh": "#!/bin/bash\necho \"figlio $# $1 [$PRIVATA] [$PUBBLICA]\"\nexit 4\n"]

    private static func mine(_ script: String, _ environment: [String: String] = [:]) throws -> (Outcome, String) {
        let temp = try TempProject(), root = temp.root.appendingPathComponent("p", isDirectory: true)
        defer { withExtendedLifetime(temp) {} }
        for (path, text) in files { try temp.write("p/\(path)", text) }
        let shell = ShellFiles(root: root, shadow: temp.root.appendingPathComponent("s"), writable: [], temporary: temp.root.appendingPathComponent("t"))
        for name in ["s", "t"] { try FileManager.default.createDirectory(at: temp.root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let output = ShellOutput(), error = ShellOutput()
        let interpreter = ShellInterpreter(files: shell, folder: root, environment: ["HOME": "/casa", "PATH": "/usr/bin:/bin"].merging(environment) { $1 })
        let code = try interpreter.run(try ShellParser.parse(script), streams: ShellStreams(input: ShellInput(), output: output, error: error))
        // I sorgenti veri non si toccano mai.
        #expect(contents(root) == files)
        var all = files
        for name in shell.removed { all = all.filter { $0.key != name && !$0.key.hasPrefix(name + "/") } }
        all.merge(contents(shell.shadow)) { $1 }
        return (Outcome(output: String(decoding: output.data, as: UTF8.self).replacingOccurrences(of: root.path, with: "ROOT"), code: code, files: all), String(decoding: error.data, as: UTF8.self))
    }

    #if os(macOS) || os(Linux)
    /// La shell vera lavora in una cartella temporanea e gli esempi scrivono solo lì, con percorsi relativi.
    private static func real(_ script: String) throws -> Outcome {
        let temp = try TempProject(), root = temp.root.appendingPathComponent("p", isDirectory: true)
        defer { withExtendedLifetime(temp) {} }
        for (path, text) in files { try temp.write("p/\(path)", text) }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script, "script"]
        process.currentDirectoryURL = root
        process.environment = ["HOME": "/casa", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(output: String(decoding: data, as: UTF8.self).replacingOccurrences(of: "/private\(root.path)", with: "ROOT").replacingOccurrences(of: root.path, with: "ROOT"), code: process.terminationStatus, files: contents(root))
    }

    static let scripts = [
        #"echo "a  b" 'c $x' d\ e; echo -n fine"#,
        #"x=1; y="$x-2"; echo $y ${y} "${y}z" '$y'; z=; echo [$z] [$w]"#,
        #"v="a  b c"; for i in $v; do echo "<$i>"; done; for i in "$v"; do echo "<$i>"; done; echo $v"#,
        #"set -- uno "due tre" quattro; echo $# "$1" "$2"; for a in "$@"; do echo "[$a]"; done; for a; do echo $a; done; for a in $*; do echo $a; done; shift 2; echo $#$1; echo "$*""#,
        #"echo ${n:-pred} ${n-p} ${n:=ass} $n ${n:+alt} "${m:+alt}" ${#n} "${m:-"a b"}" ${m:-$n}"#,
        #"p=/a/b/c.tar.gz; echo ${p##*/} ${p#*/} ${p%.*} ${p%%.*} ${p%/*} ${p/b/X} ${p//a/Z} ${p/#\/a/Q} ${p/%gz/bz} ${p:3} ${p:1:3} ${p: -3}"#,
        #"a=(uno "due tre" x); echo ${#a[@]} ${a[1]} "${a[@]}"; for i in "${a[@]}"; do echo "[$i]"; done; a+=(y); echo ${a[3]} ${a[@]:1:2}; a[0]=z; echo ${a[*]}"#,
        #"echo $((1+2*3)) $(( (1+2)*3 )) $((7/2)) $((7%4)) $((1<2)) $((2==2&&0)) $((-3+1)); i=5; echo $((i++)) $i $((++i)) $((i+=2)); ((i>3)) && echo si; echo $((i>3?1:0)) $((0x10))"#,
        #"if [ -f a.txt ] && [ ! -d a.txt ]; then echo f; elif true; then echo no; else echo x; fi; [ -d dir ] && echo d; [ -e niente ] || echo manca; test 3 -gt 2 && echo gt; [ "a" = "b" ] || echo diversi; [ -z "" -a -n x ] && echo ok"#,
        #"if [[ "abc.swift" == *.swift && ! -f zz || 1 -eq 2 ]]; then echo ok; fi; [[ v1.23 =~ ^v([0-9]+)\.([0-9]+)$ ]] && echo ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}; [[ a < b ]] && echo min; [[ -n "" ]]; echo $?"#,
        #"case "Release-iphoneos" in Debug*) echo d;; Release|Rel*os) echo r;; *) echo altro;; esac; case x in y) ;; esac; echo $?; case $u in "") echo vuoto; esac"#,
        #"f() { local x=2; y=3; echo "in $1 $x $#"; return 7; }; x=1; f a b; echo $? $x $y; function g { echo g; }; g"#,
        #"i=0; while [ $i -lt 5 ]; do i=$((i+1)); [ $i = 2 ] && continue; [ $i = 4 ] && break; echo $i; done; until [ $i -eq 0 ]; do i=$((i-1)); done; echo $i; for a in 1 2; do for b in 1 2; do [ $b = 2 ] && continue 2; echo $a$b; done; done"#,
        #"x=$(echo uno; echo; echo); echo "[$x]"; y=`echo \`echo dentro\``; echo $y; echo "$(echo "a  b" | tr a-z A-Z)"; (cd dir; x=2; pwd); pwd; echo $x"#,
        "cat <<FINE\nvalore $((1+1)) $HOME \\$no `echo q`\nFINE\ncat <<'FINE'\n$HOME\nFINE\ncat <<-X\n\t\tindentato\n\tX\ncat <<< \"qui\"",
        "cat > dir/nuovo.swift <<EOF\n// Generato\nenum V { static let a = \"$(cat a.txt | head -1)\" }\nEOF\necho altro >> dir/nuovo.swift; cat dir/nuovo.swift; echo x > a.txt; cat a.txt",
        #"set -e; false || echo continua; if false; then :; fi; ! true; echo qui; false; echo mai"#,
        #"set -e; f() { false; echo dopo; }; f || echo no; x=$(false) || echo catturato; f; echo mai"#,
        #"set -euo pipefail; false | true && echo no; echo mai"#,
        #"set -u; echo ${a:-b}; echo $a; echo mai"#,
        #"false | true; echo $?; set -o pipefail; false | true; echo $?; true | false; echo $?"#,
        #"sed 's/due/DUE/' a.txt; sed -n '2p' a.txt; sed '1d;$d' a.txt; sed -e 's/\(.\)\(.\)/\2\1/' -e 's/e/E/g' a.txt; sed -E 's/(u|t)([a-z]+)/<\2&>/' a.txt; sed -n '/due/,/tre/p' a.txt; sed 's#/#-#g' <<< a/b/c; sed '/uno/!s/e/_/' a.txt; sed 's/[[:space:]]*$//;s/[^a-z]//g' <<< "a 1 b  ""#,
        #"sed 's/.*versione = "\([^"]*\)".*/\1/;q' dir/b.swift; sed 's/\./\\./g' <<< 1.2.3; sed 's/a*/x/' <<< baa; sed 's/b*/x/g' <<< abc; sed 's/\//|/g' <<< a/b"#,
        #"grep due a.txt; grep -n due a.txt; grep -c due a.txt; grep -v due a.txt; grep -q niente a.txt; echo $?; grep -E 'uno|tre' a.txt; grep -oE '[0-9]+' dir/sotto/c.json; grep -i DUE a.txt | wc -l | tr -d ' '; grep -rl versione dir; grep '^t.e$' a.txt; grep -w ue a.txt; echo $?; grep -F . dir/b.swift"#,
        #"sort a.txt; sort -u a.txt; sort -r a.txt | uniq -c | sed 's/^ *//'; printf '10\n9\n' | sort -n; echo a:b:c | cut -d: -f2; echo a:b:c | cut -d: -f2-; echo abcdef | cut -c2-3; tail -n 2 a.txt; head -n1 a.txt; tail -n +3 a.txt; head -c 2 a.txt"#,
        #"echo 'a,b,,c' | tr ',' '\n'; echo aabbc | tr -s a-c; echo a1b2 | tr -d '[:digit:]'; echo a1b2 | tr -cd '0-9'; echo; echo abc | tr '[:lower:]' '[:upper:]'"#,
        #"mkdir -p x/y/z; cp a.txt x/y; cp -R dir x/copia; mv x/y/a.txt x/m.txt; ls x; ls -1 x/y; cp a.txt dir/*.swift x/y/z; ls x/y/z; cp manca x; echo $?; mkdir x; echo $?"#,
        #"find dir -name '*.swift'; find dir -type f | sort; find . -name '*.json' -o -name 'a.txt' | sort; find dir -type f -name '*.txt' -exec echo trovato {} \;; find dir -maxdepth 1 -type d; find dir -type f -not -name '*o*'"#,
        #"echo dir/*.swift *.txt nessuno*.x "*.txt" dir/*; for f in dir/*.txt; do echo "$f"; done; echo {a,b}.txt x{1,2}y"#,
        #"basename /a/b.txt; basename /a/b.txt .txt; dirname /a/b.txt; dirname b; basename "$(dirname /a/b/c)"; dirname /a"#,
        #"printf '%s-%s\n' a b c; printf '%05d|%-4s|%3s|%%\n' 42 x y; printf 'a\tb\n'; printf '%x %.2f\n' 255 1.5; printf "%s\n" "${HOME}""#,
        #". script/altro.sh; echo $VALORE; saluta mondo; echo $?; source ./script/altro.sh && echo ok"#,
        #"PRIVATA=1; export PUBBLICA=2; bash script/figlio.sh "a b" c; echo $?; PRIVATA=9 sh script/figlio.sh; echo $PRIVATA; bash -c 'echo $0 $1 $PUBBLICA' nome arg; env X=5 bash -c 'echo $X'"#,
        #"while read -r a b; do echo "$b/$a"; done < dir/b.swift; while IFS=: read -r a b; do echo "$b"; done <<< "x:y z:w"; cat a.txt | while read l; do echo "$l."; done; IFS=,; for i in $(echo a,b); do echo $i; done; echo a,b | { IFS=, read x y; echo $y; }"#,
        #"echo a > /dev/null; echo b 2>/dev/null; echo c >&2; { echo d; echo e >&2; } 2>&1 | sort; ls niente 2>&1 >/dev/null | wc -l | tr -d ' '; echo f &> x.txt; cat x.txt; for i in 1 2; do echo $i; done > y.txt; cat y.txt; : > y.txt; [ -s y.txt ] || echo vuoto"#,
        #"echo a b c | xargs -n1 echo -; printf 'x y\nz\n' | xargs -I{} echo "[{}]"; seq 3; expr 3 + 4; echo uno | tee t.txt; cat t.txt; diff a.txt a.txt && echo uguali; diff -q a.txt t.txt > /dev/null || echo diversi; cmp -s a.txt t.txt; echo $?"#,
        "x=\"a \\\n b\"; echo $x # commento\necho uno \\\n  due\nif true\nthen echo si\nfi\ntrue &&\n  echo dopo\necho a#b '#c'",
        #"command -v cat >/dev/null && echo c; f() { :; }; type f > /dev/null && echo fun; eval 'q=3; echo $q'; unset q; echo [$q]; trap_=1; echo ${trap_}; readonly r=2; echo $r"#,
        #"x=5; [ $x -ge 5 ] && [ $x -le 5 ] && echo c; a="1.10.2"; IFS=. read -r M m p <<< "$a"; echo $M $m $((p+1)); s="  x "; echo "${s// /}"; e='a*b'; echo "${e%\*b}" "${e#a"*"}"; t="ab"; echo ${t}c$t"#,
        #"f() { case $1 in a) echo A;; *) if true; then echo B; fi esac }; f a; f b; if (exit 1) then echo no; else { echo si; } fi"#,
        #"echo prima; exit 5; echo mai"#,
        #"(exit 3); echo $?; { false; }; echo $?; x() { exit 2; }; (x); echo $?; x; echo mai"#,
        #"n=0; cat a.txt | while read l; do n=$((n+1)); done; echo $n; while read l; do n=$((n+1)); done < a.txt; echo $n"#,
        #"echo "a\"b\$c\\d\e" a\"b '\n'; echo $'t\tn' ; echo "${HOME}/x"$HOME; echo ~ ~/x "~"; echo "$(printf 'a\n\n')"."#,
    ]

    @Test(arguments: scripts) func matchesBash(_ script: String) throws {
        let (mine, error) = try Self.mine(script), real = try Self.real(script)
        #expect(mine == real, "\(error)")
    }
    #endif

    #if os(macOS) || os(Linux)
    /// Dove zsh si comporta in modo diverso dalle altre shell.
    static let zshScripts = [
        #"v="a  b c"; for i in $v; do echo "<$i>"; done; e=; echo $e x; for i in $(echo uno due); do echo "<$i>"; done; p="*.txt"; echo $p *.txt"#,
        #"a=(uno "due tre" quattro); echo ${a[1]} ${a[-1]} ${#a} ${#a[@]}; for i in $a; do echo "[$i]"; done; echo "$a"; a[2]=x; a+=(y); echo ${a[@]}; b=ciao; echo ${#b}"#,
        #"f=/a/b/c.tar.gz; echo ${f:h} ${f:t} ${f:t:r} ${f:e} ${f:h:h}; echo 'x\ty'; n=0; cat a.txt | while read l; do n=$((n+1)); done; echo $n"#,
        #"setopt pipefail; false | true; echo $?; f() { echo $0; }; f; [[ abc1 =~ '([a-z]+)([0-9])' ]] && echo $MATCH ${match[1]}; echo niente*; echo mai"#,
        #"set -e; x=${y:-z}; if [ "$x" = z ]; then echo ok; fi; case $x in z) echo z;; esac; echo ${x:0:1}; false; echo mai"#,
    ]
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/bin/zsh")), arguments: zshScripts) func matchesZsh(_ script: String) throws {
        let quoted = "zsh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "'", (mine, error) = try Self.mine(quoted), real = try Self.real(quoted)
        #expect(mine == real, "\(error)")
    }
    #endif

    /// Le modifiche restano nella cartella a parte: `mine` controlla che i file del progetto siano intatti.
    @Test func removesOnlyFromTheCopy() throws {
        let result = try Self.mine("mkdir x; cp a.txt x; rm x/a.txt a.txt; rm -r dir/sotto; rmdir x; ls; ls dir; [ -f a.txt ] || echo tolto; echo nuovo > a.txt; cat a.txt").0
        #expect(result.output == "dir\nscript\nb.swift\ncon spazio.txt\ntolto\nnuovo\n" && result.code == 0)
        #expect(result.files["a.txt"] == "nuovo\n" && result.files["dir/sotto/c.json"] == nil)
    }

    @Test func refusesWhatItDoesNotKnow() throws {
        for script in ["git clone x", "echo a & echo b", "awk '{ print | \"sort\" }' a.txt", "awk 'BEGIN { system(\"ls\") }'", "ruby x.rb", "swiftgen", "which swiftgen", "cp --strano a b", "cat <(ls)", "xcrun simctl list", "ls ${!x}", "select x in a; do :; done",
                       "while true; do :; done", "sed --strano x", "a=1; a[9]=2", "touch /Users/x", "zsh -c 'echo ${(U)a}'", "zsh -c 'a=(1 2); echo $a[1]'", "zsh -c 'print a'", "zsh -c 'ls **/*.swift'"] {
            #expect(throws: ShellUnsupported.self, "\(script)") { try Self.mine(script) }
        }
    }

    @Test func skipsWhatDoesNotChangeTheApp() throws {
        let lint = "export PATH=\"$PATH:/opt/homebrew/bin\"\nif which swiftlint > /dev/null; then\n  swiftlint\nelse\n  echo \"warning: SwiftLint not installed\"\nfi"
        #expect(try Self.mine(lint).0.code == 0)
        #expect(try Self.mine(#""${BUILD_DIR%/Build/*}/SourcePackages/checkouts/firebase-ios-sdk/Crashlytics/run""#, ["BUILD_DIR": "/x/Build/Products"]).0.code == 0)
        #expect(try Self.mine(#"set -e; "${PODS_ROOT}/SwiftLint/swiftlint" --fix; echo ok"#, ["PODS_ROOT": "/x"]).0.output == "ok\n")
    }

    @Test func editsPlists() throws {
        let script = """
        P=/usr/libexec/PlistBuddy; F=dir/Info.plist
        $P -c "Add :CFBundleVersion string 1" -c "Add :Numero integer 4" -c "Add :Attivo bool true" -c "Add :Lista array" -c "Add :Lista:0 string a" -c "Add :Dentro:Chiave string b" $F > /dev/null
        $P -c "Set :CFBundleVersion 1.2.3 beta" "$F"; $P -c "Set Numero 7" $F; $P -c "Set :Attivo NO" $F
        $P -c "Print :CFBundleVersion" $F; $P -c "Print :Numero" $F; $P -c "Print Attivo" $F; $P -c "Print :Lista:0" $F; $P -c "Print :Dentro" $F
        $P -c "Print :Manca" $F 2>/dev/null || echo manca
        $P -c "Set :Manca 1" $F 2>/dev/null || $P -c "Add :Manca string nuovo" $F
        $P -c "Delete :Lista" $F; plutil -replace Dentro.Chiave -string c $F; plutil -extract Dentro.Chiave raw -o - $F; plutil -convert xml1 -o - $F | grep -c Lista
        defaults write "$PWD/dir/Info" Altro -bool YES; defaults read "$PWD/dir/Info.plist" Altro
        """
        let (result, error) = try Self.mine(script)
        #expect(result.output == "1.2.3 beta\n7\nfalse\na\nDict {\n    Chiave = b\n}\nmanca\nc\n0\n1\n", "\(error)")
        #if os(macOS)
        #expect(try Self.real(script).output.replacingOccurrences(of: "Print: Entry, \":Manca\", Does Not Exist\n", with: "").replacingOccurrences(of: "Set: Entry, \":Manca\", Does Not Exist\n", with: "") == result.output)
        #endif
    }

    /// Un Info.plist creato da zero, come fa chi incorpora un framework che non ne ha uno.
    @Test func createsPlists() throws {
        let script = """
        P=dir/Nuovo.plist; plutil -create xml1 "$P"; plutil -insert CFBundleName -string Prova "$P"; plutil -insert CFBundleSupportedPlatforms -array "$P"
        plutil -insert CFBundleSupportedPlatforms.0 -string iPhoneOS "$P"; plutil -extract CFBundleName raw -o - "$P"; plutil -extract CFBundleSupportedPlatforms.0 raw -o - "$P"; plutil -lint "$P"
        """
        let (result, error) = try Self.mine(script)
        #expect(result.output == "Prova\niPhoneOS\ndir/Nuovo.plist: OK\n", "\(error)")
        #if os(macOS)
        #expect(try Self.real(script).output == result.output)
        #endif
    }
}
