import Foundation

/// The script that the app runs after the user confirms it. POSIX sh for
/// Linux and macOS, PowerShell for Windows (from `result.os`). The first
/// command is a hostname guard. The selected recommendations follow in list
/// order, then the items that the user added.
struct CleanupScript: Equatable, Sendable {
    /// A folder or file that the user added, with its size in the tree.
    struct Item: Equatable, Sendable {
        var path: String
        var bytes: Int64
    }

    let result: DiskScanResult
    let selected: Set<String>
    /// Changes only the header text.
    let local: Bool
    /// The script runs as root, so `sudo` asks for no password.
    let isRoot: Bool
    /// Absolute paths. Paths that are not in the tree are left out.
    let mine: [Item]

    init(result: DiskScanResult, selected: Set<String>, mine: [String] = [], local: Bool = false, isRoot: Bool = false) {
        self.result = result
        self.selected = selected
        self.local = local
        self.isRoot = isRoot
        self.mine = mine.compactMap { p in
            result.names(of: p).flatMap { result.tree.node(at: $0[...]) }.map { Item(path: p, bytes: $0.bytes) }
        }
    }

    var isPowerShell: Bool { result.isWindows }

    var chosen: [DiskRec] { result.recs.filter { selected.contains($0.id) } }

    var count: Int { chosen.count + mine.count }

    var totalBytes: Int64 { chosen.reduce(0) { $0 + $1.bytes } + mine.reduce(0) { $0 + $1.bytes } }

    func needsAdmin(_ rec: DiskRec) -> Bool {
        rec.elevated || result.commands(for: rec).contains { $0.hasPrefix("sudo ") }
    }

    /// A POSIX run with admin items reads the sudo password from stdin.
    var needsPassword: Bool { !isPowerShell && !isRoot && chosen.contains(where: needsAdmin) }

    static let passwordShell = #"IFS= read -r TT_PW; eval "$(cat)""#

    /// The remote command that reads the script on stdin. The PowerShell
    /// loader has no `$`, so cmd.exe and PowerShell as the SSH shell read it the same.
    var interpreter: String {
        if isPowerShell {
            return #"powershell -NoProfile -NonInteractive -Command "[Console]::In.ReadToEnd() | Invoke-Expression""#
        }
        return needsPassword ? "sh -c '\(Self.passwordShell)'" : "sh -s"
    }

    /// Reads a `[n/m] ` marker at the start of a stdout line.
    static func progress(in line: Substring) -> (done: Int, total: Int)? {
        guard line.first == "[", let slash = line.firstIndex(of: "/"),
              let close = line[slash...].firstIndex(of: "]") else { return nil }
        let after = line.index(after: close)
        guard after < line.endIndex, line[after] == " ",
              let done = Int(line[line.index(after: line.startIndex)..<slash]),
              let total = Int(line[line.index(after: slash)..<close]) else { return nil }
        return (done, total)
    }

    var text: String {
        let host = result.hostname
        let n = count
        let scanned = result.startedAt.map { " Scanned \(Self.stamp($0))." } ?? ""
        var lines = [
            local ? "# Towertail runs this script on this Mac." : "# Towertail runs this script on \(host) over SSH.",
            "# \(n) \(n == 1 ? "item" : "items"), \(DiskSize.text(totalBytes)).\(scanned)",
        ]
        var steps: [(label: String, commands: [String])] = chosen.map { ($0.label, result.commands(for: $0)) }
        if isPowerShell {
            steps += mine.map { (result.displayPath($0.path), ["Remove-Item -LiteralPath \(Self.psQuote($0.path)) -Recurse -Force"]) }
            if chosen.contains(where: \.elevated) || mine.contains(where: { !isBelowHome($0.path) }) {
                lines.append("# Lines marked admin need an elevated PowerShell.")
            }
            // No blank lines in the block: a console reader can end it early there.
            lines.append("& {")
            lines.append("  if ([System.Net.Dns]::GetHostName() -ne \(Self.psQuote(host))) { Write-Host \(Self.psQuote("wrong host: this script is for \(host)")); exit 1 }")
            lines.append("  $Error.Clear()")
            for (i, step) in steps.enumerated() {
                lines.append("  Write-Output \(Self.psQuote("[\(i + 1)/\(n)] \(step.label)"))")
                lines += step.commands.map { "  " + $0 }
            }
            lines.append("  if ($Error.Count -gt 0) { exit 1 }; exit 0")
            lines.append("}")
        } else {
            steps += mine.map { (result.displayPath($0.path), ["rm -rf -- \(shPath($0.path))"]) }
            lines.append("set -u")
            lines.append("[ \"$(hostname)\" = \(Self.shQuote(host)) ] || { echo \(Self.shQuote("wrong host: this script is for \(host)")); exit 1; }")
            if needsPassword {
                // The builtin printf keeps the password out of the process list.
                // The deleted command gets no stdin, so it cannot read the password.
                lines.append(#"sudo() { printf '%s\n' "$TT_PW" | command sudo -k -S -p '' sh -c 'exec "$@" </dev/null' sh "$@"; }"#)
                lines.append("sudo true || exit 77")
            }
            lines.append("rc=0")
            for (i, step) in steps.enumerated() {
                lines.append("echo \(Self.shQuote("[\(i + 1)/\(n)] \(step.label)"))")
                lines += step.commands.map { $0 + " || rc=1" }
            }
            lines.append("exit \"$rc\"")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func isBelowHome(_ path: String) -> Bool {
        !result.home.isEmpty && path.hasPrefix(result.home + result.separator)
    }

    /// `"$HOME"/'rest'` below home, so that the line is easy to read.
    private func shPath(_ path: String) -> String {
        guard isBelowHome(path) else { return Self.shQuote(path) }
        return "\"$HOME\"/" + Self.shQuote(String(path.dropFirst(result.home.count + 1)))
    }

    static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func psQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}
