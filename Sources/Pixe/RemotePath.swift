import Foundation

/// An SSH host as passed to `ssh`. `name` is `[user@]host`; the port is kept
/// separately because the scp-style path form has no room for it.
struct RemoteHost: Hashable {
    let name: String
    let port: Int?

    /// Destination argument for `ssh`, with IPv6 brackets removed.
    var sshDestination: String {
        guard let at = name.lastIndex(of: "@") else {
            return Self.stripBrackets(name)
        }
        let user = name[..<at]
        let host = name[name.index(after: at)...]
        return user + "@" + Self.stripBrackets(String(host))
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}

/// A file or directory on an SSH host.
///
/// Inside pixe a remote path is the string `[user@]host:/absolute/path`, the
/// same form scp uses. Local paths are always absolute (start with `/`), so the
/// two never collide, and NSString path helpers (`lastPathComponent`,
/// `deletingLastPathComponent`, `pathExtension`) keep working on it.
struct RemotePath: Hashable {
    let host: RemoteHost
    let path: String

    var string: String {
        host.name + ":" + path
    }

    func appending(_ child: String) -> RemotePath {
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        return RemotePath(host: host, path: base + "/" + child)
    }

    static func isRemote(_ string: String) -> Bool {
        !string.hasPrefix("/") && parse(string) != nil
    }

    /// Parse the internal `host:/abs/path` form.
    static func parse(_ string: String) -> RemotePath? {
        guard !string.hasPrefix("/"),
              let (hostName, rest) = splitHost(string),
              rest.hasPrefix("/")
        else {
            return nil
        }
        return RemotePath(host: RemoteHost(name: hostName, port: RemoteHostRegistry.port(for: hostName)), path: rest)
    }

    /// Parse a command-line argument: `ssh://[user@]host[:port]/path` or
    /// scp-style `[user@]host:path`. The path in the result may be relative to
    /// the remote home directory, or empty, and needs resolving on the host.
    static func parseArgument(_ arg: String) -> (host: RemoteHost, path: String)? {
        if arg.hasPrefix("ssh://") {
            let rest = arg.dropFirst("ssh://".count)
            let authority: Substring
            let path: String
            if let slash = rest.firstIndex(of: "/") {
                authority = rest[..<slash]
                path = String(rest[slash...])
            } else {
                authority = rest
                path = ""
            }
            guard !authority.isEmpty else { return nil }
            var hostName = String(authority)
            var port: Int?
            if let colon = authority.lastIndex(of: ":"),
               !authority[colon...].contains("]"),
               let parsed = Int(authority[authority.index(after: colon)...])
            {
                hostName = String(authority[..<colon])
                port = parsed
            }
            return (RemoteHost(name: hostName, port: port), path)
        }

        // scp rule: a colon before any slash marks a remote path.
        guard !arg.hasPrefix("/"), !arg.hasPrefix("~"), !arg.hasPrefix("."),
              let (hostName, rest) = splitHost(arg)
        else {
            return nil
        }
        return (RemoteHost(name: hostName, port: nil), rest)
    }

    /// Split `host:rest` where `host` may be `user@[v6addr]`. The host part must
    /// be non-empty and contain no `/`.
    private static func splitHost(_ string: String) -> (String, String)? {
        let colon: String.Index
        if let open = string.firstIndex(of: "["),
           string[..<open].allSatisfy({ $0 != "/" && $0 != ":" })
        {
            guard let close = string[open...].firstIndex(of: "]"),
                  string.index(after: close) < string.endIndex,
                  string[string.index(after: close)] == ":"
            else {
                return nil
            }
            colon = string.index(after: close)
        } else {
            guard let c = string.firstIndex(of: ":") else { return nil }
            colon = c
        }
        let host = string[..<colon]
        guard !host.isEmpty, !host.contains("/") else { return nil }
        return (String(host), String(string[string.index(after: colon)...]))
    }
}

/// Remembers non-default ports given as `ssh://host:port/...` so the internal
/// `host:/path` strings can be mapped back to a full `RemoteHost`.
enum RemoteHostRegistry {
    private static let lock = NSLock()
    private static var ports: [String: Int] = [:]

    static func register(_ host: RemoteHost) {
        guard let port = host.port else { return }
        lock.lock()
        ports[host.name] = port
        lock.unlock()
    }

    static func port(for hostName: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return ports[hostName]
    }
}

enum RemoteArgumentResolution {
    case notRemote
    case failed
    case directory(String)
    case file(String)
}

extension RemotePath {
    /// Turn a command-line argument into an absolute remote path, checking on
    /// the host whether it is a file or directory. Opens the SSH connection,
    /// which may prompt on the terminal.
    static func resolveArgument(_ arg: String) -> RemoteArgumentResolution {
        // An existing local file whose name merely contains a colon wins.
        if FileManager.default.fileExists(atPath: arg) {
            return .notRemote
        }
        guard let (host, rawPath) = parseArgument(arg) else {
            return .notRemote
        }
        RemoteHostRegistry.register(host)

        // ssh starts in the home directory, so "~/x" is just "x".
        var path = rawPath
        if path.isEmpty || path == "~" {
            path = "."
        } else if path.hasPrefix("~/") {
            path = String(path.dropFirst(2))
        }

        let script = """
        p=\(SSHConnection.quote(path))
        if [ -d "$p" ]; then
          cd -- "$p" && printf 'd\\n%s' "$(pwd -P)"
        elif [ -f "$p" ]; then
          b=$(basename -- "$p")
          cd -- "$(dirname -- "$p")" || exit 1
          d=$(pwd -P)
          printf 'f\\n%s/%s\\n' "${d%/}" "$b"
          if find "$b" -maxdepth 0 -printf '' >/dev/null 2>&1; then
            find "$b" -maxdepth 0 -printf '%T@ %s'
          fi
        else
          printf 'x'
        fi

        """
        let connection = SSHConnection.shared(for: host)
        guard connection.connect() else { return .failed }
        guard let result = connection.run(script: script), result.status == 0,
              let output = String(data: result.output, encoding: .utf8)
        else {
            fputs("pixe: ssh: \(arg): could not read remote path\n", stderr)
            return .failed
        }

        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines[1].hasPrefix("/") else {
            fputs("pixe: \(arg): No such file or directory\n", stderr)
            return .failed
        }
        let resolved = RemotePath(host: host, path: lines[1]).string
        switch lines[0] {
        case "d":
            return .directory(resolved)
        case "f":
            if lines.count >= 3 {
                let parts = lines[2].split(separator: " ")
                if parts.count == 2, let mtime = Double(parts[0]), let size = Int64(parts[1]) {
                    RemoteFileIndex.record(resolved, FileSignature(mtime: mtime, size: size))
                }
            }
            return .file(resolved)
        default:
            fputs("pixe: \(arg): No such file or directory\n", stderr)
            return .failed
        }
    }
}
