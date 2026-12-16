import Foundation

/// The shell scripts behind `hobo exec`, `hobo cp` and `hobo rm` in an Android emulator, which has
/// no agent: adb runs each as Android's `shell` user, and what they do is what hobo-agent does in
/// the other guests (`Agent/copy.go`, `Agent/remove.go`).
public enum AndroidFiles {
    /// The `shell` user's home, as far as hobo is concerned: Android gives it `/`, where it can write
    /// nothing. This is the folder it can write to and run things from, so `exec` starts there, and
    /// a relative path, or one from `~`, is from there.
    public static let home = "/data/local/tmp"

    /// Where hobo keeps its own files in the guest.
    public static let toolDirectory = home + "/.hobo"

    /// Where the guest path `typed` is: absolute, with no `.`, `..` or doubled slash left in it.
    static func path(_ typed: String) -> String {
        let absolute = if typed == "~" || typed.hasPrefix("~/") { home + typed.dropFirst() } else if typed.hasPrefix("/") { typed } else { home + "/" + typed }
        var parts: [Substring] = []
        for part in absolute.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func parent(_ path: String) -> String {
        let parent = path[..<(path.lastIndex(of: "/") ?? path.startIndex)]
        return parent.isEmpty ? "/" : String(parent)
    }

    static func name(_ path: String) -> String { String(path[path.index(after: path.lastIndex(of: "/") ?? path.startIndex)...]) }

    private static func complain(_ message: String) -> String { "echo \(shellQuote(message)) >&2" }

    /// What a script starts with for everything it runs to end with its client. adb hangs up on the
    /// script alone when that goes (an `exec` interrupted, or past its `--timeout`), so this passes it
    /// on to the process group, which is the script's own. It runs once what the script waits for
    /// has ended, so nothing long can be run but by `&` and `wait`.
    private static let endsWithClient = #"trap 'trap "" TERM; kill -TERM 0; exit 129' HUP"#

    /// Passes on what the process `pid` writes to Android's log until it has gone, which logcat
    /// alone doesn't notice.
    public static func logScript(pid: Int32) -> String {
        """
        \(endsWithClient)
        logcat --pid=\(pid) &
        while [ -d /proc/\(pid) ]; do sleep 0.2; done
        sleep 0.5
        kill $!
        """
    }

    /// Runs `command` as it is, from the home.
    public static func execScript(_ command: [String]) -> String {
        """
        \(endsWithClient)
        export HOME=\(home); cd \(home)
        \(shellQuote(command)) &
        wait $!
        """
    }

    /// Extracts the tar stream of `sources` on its stdin as `scp` would: into a directory that
    /// exists, or a single source as `typed` itself, which a single directory also is when `typed`
    /// is a directory of its own name. `single` is whether the user gave one source. What a source
    /// lands on must be of its own kind, and with `replace` is removed first. Nothing changes before
    /// every source has been checked. `id` makes the name of the folder a copy under a new name is
    /// put together in.
    ///
    /// tar is told to leave the owner alone (`-o`), since it can't set one on shared storage, and
    /// takes that as a failure.
    public static func putScript(to typed: String, sources: [GuestCopy.Entry], single: Bool, replace: Bool, id: String) -> String {
        let destination = path(typed)
        let d = shellQuote(destination)
        // `.` and `~` name a directory to copy into, whatever it is called.
        let becomesItself = single && sources.count == 1 && sources[0].isDirectory && !typed.hasSuffix("/") && sources[0].name == name("/" + typed)
        func checks(_ target: (GuestCopy.Entry) -> String) -> String {
            let checks = sources.map { source in
                let at = shellQuote(target(source))
                return source.isDirectory
                    ? "if [ ! -d \(at) ] && { [ -e \(at) ] || [ -L \(at) ]; }; then \(complain("\(target(source)): is not a directory, and \(source.name) is")); exit 1; fi"
                    : "if [ -d \(at) ]; then \(complain("\(target(source)): is a directory, and \(source.name) is not")); exit 1; fi"
            }
            return (checks + (replace ? ["rm -rf " + sources.map { shellQuote(target($0)) }.joined(separator: " ") + " || exit 1"] : [])).joined(separator: "\n  ")
        }
        let into = becomesItself ? parent(destination) : destination
        let staging = shellQuote(parent(destination) + (parent(destination) == "/" ? "" : "/") + ".hobo-cp-\(id)")
        let renamed = if typed.hasSuffix("/") {
            "\(complain("\(typed): no such directory")); exit 1"
        } else if !single {
            "\(complain("\(typed): not a directory")); exit 1"
        } else {
            """
            \(checks { _ in destination })
              staging=\(staging)
              mkdir -p \(shellQuote(parent(destination))) && mkdir "$staging" || exit 1
              trap 'rm -rf "$staging"' EXIT
              trap 'exit 1' HUP INT TERM
              tar -x -o -f - -C "$staging"
              status=$?
              mv -f "$staging"/\(shellQuote(sources[0].name)) \(d) || exit 1
              exit $status
            """
        }
        return """
        if [ -d \(d) ]; then
          \(checks { into + (into == "/" ? "" : "/") + $0.name })
          tar -x -o -f - -C \(shellQuote(into))
        else
          \(renamed)
        fi
        """
    }

    /// Writes a tar stream of the source `typed` to stdout, with one entry at its top: itself, or
    /// what it points to if it is a link, as `scp` takes it, so under that one's name.
    public static func getScript(_ typed: String) -> String {
        let p = shellQuote(path(typed))
        return """
        if [ ! -e \(p) ]; then \(complain("\(typed): no such file or directory")); exit 1; fi
        real=$(realpath \(p)) || exit 1
        if [ "$real" = / ]; then \(complain("\(typed): is the filesystem root (copy a directory in it)")); exit 1; fi
        cd "$(dirname "$real")" && tar -c -f - "./$(basename "$real")"
        """
    }

    /// The name the source `typed` is copied out under.
    public static func sourceName(_ typed: String) -> String { name(path(typed)) }

    /// Removes each path, a directory with everything in it. One that isn't there fails it unless
    /// `force`; the root, the home and what holds the home are refused. The rest are removed whatever
    /// became of the others.
    public static func removeScript(_ paths: [String], force: Bool) -> String {
        let steps = paths.map { typed in
            func refuse(_ message: String) -> String { "\(complain(message)); status=1" }
            if typed.isEmpty { return refuse("refusing an empty path") }
            let path = path(typed)
            if path == "/" { return refuse("\(typed): refusing to remove the filesystem root") }
            if path == home { return refuse("\(typed): refusing to remove the home directory") }
            if home.hasPrefix(path + "/") { return refuse("\(typed): refusing to remove a directory that holds the home directory") }
            let p = shellQuote(path)
            let missing = force ? "" : " else \(refuse("\(typed): no such file or directory"));"
            return "if [ -e \(p) ] || [ -L \(p) ]; then rm -rf \(p) || status=1;\(missing) fi"
        }
        return (["status=0"] + steps + ["exit $status"]).joined(separator: "\n")
    }
}
