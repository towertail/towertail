import Foundation

/// The cleanup script. The user copies it (`.copy`), or the app runs it
/// after a confirm (`.run`). bash/zsh for Linux and macOS, PowerShell for
/// Windows (from `result.os`). The first command is a hostname guard. The
/// selected recommendations follow in list order, then the items that the
/// user added.
struct CleanupScript: Equatable, Sendable {
    /// `.run` adds `[n/m]` markers and a true exit code. A POSIX run leaves
    /// out the sudo lines. `local` changes only the header text.
    enum Mode: Equatable, Sendable {
        case copy
        case run(local: Bool)

        var isRun: Bool { self != .copy }
    }

    /// A folder or file that the user added, with its size in the tree.
    struct Item: Equatable, Sendable {
        var path: String
        var bytes: Int64
    }

    let result: DiskScanResult
    let selected: Set<String>
    let mode: Mode
    let now: Date
    /// Absolute paths. Paths that are not in the tree are left out.
    let mine: [Item]

    init(result: DiskScanResult, selected: Set<String>, mine: [String] = [], mode: Mode = .copy, now: Date = Date()) {
        self.result = result
        self.selected = selected
        self.mode = mode
        self.now = now
        self.mine = mine.compactMap { p in
            result.names(of: p).flatMap { result.tree.node(at: $0[...]) }.map { Item(path: p, bytes: $0.bytes) }
        }
    }

    var isPowerShell: Bool { result.isWindows }

    var chosen: [DiskRec] { result.recs.filter { selected.contains($0.id) } }

    /// A POSIX run leaves out the recs that need sudo: no TTY can ask for the password.
    var skipped: [DiskRec] {
        guard mode.isRun, !isPowerShell else { return [] }
        return chosen.filter { rec in rec.elevated || result.commands(for: rec).contains { $0.hasPrefix("sudo ") } }
    }

    var runnable: [DiskRec] {
        let skip = Set(skipped.map(\.id))
        return chosen.filter { !skip.contains($0.id) }
    }

    private var included: [DiskRec] { mode.isRun ? runnable : chosen }

    var count: Int { included.count + mine.count }

    var totalBytes: Int64 { included.reduce(0) { $0 + $1.bytes } + mine.reduce(0) { $0 + $1.bytes } }

    /// The remote command that reads the script on stdin. The PowerShell
    /// loader has no `$`, so cmd.exe and PowerShell as the SSH shell read it the same.
    var interpreter: String {
        isPowerShell
            ? #"powershell -NoProfile -NonInteractive -Command "[Console]::In.ReadToEnd() | Invoke-Expression""#
            : "sh -s"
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

    var shellLabel: String {
        switch result.os {
        case "windows": return "PowerShell · Windows"
        case "darwin": return "bash/zsh · macOS"
        default: return "bash · Linux"
        }
    }

    var text: String {
        if case .run(let local) = mode { return runText(local: local) }
        let recs = chosen
        let n = count
        let host = result.hostname
        var lines: [String] = []
        lines.append("# Towertail cleanup for \(host) · \(Self.stamp(now))")
        lines.append("# Root: \(result.root) · scanned \(Self.stamp(result.startedAt ?? now))")
        lines.append("# \(n) \(n == 1 ? "item" : "items") · \(DiskSize.text(totalBytes)). Read each line before you run it.")
        guard n > 0 else {
            lines.append("# Select items above to build the script.")
            return lines.joined(separator: "\n") + "\n"
        }
        let elevated = recs.contains { $0.elevated } || mine.contains { !isBelowHome($0.path) }
        if isPowerShell {
            if elevated { lines.append("# Lines marked admin need an elevated PowerShell.") }
            lines.append("& {")
            lines.append("  if ([System.Net.Dns]::GetHostName() -ne \(Self.psQuote(host))) { Write-Host \(Self.psQuote("wrong host: this script is for \(host)")); return }")
            for rec in recs {
                lines.append("")
                lines.append("  # \(rec.label) · \(DiskSize.text(rec.bytes))")
                for c in result.commands(for: rec) { lines.append("  " + c) }
            }
            for item in mine {
                lines.append("")
                lines.append("  # \(itemComment(item))")
                lines.append("  Remove-Item -LiteralPath \(Self.psQuote(item.path)) -Recurse -Force")
            }
            lines.append("}")
        } else {
            if elevated { lines.append("# sudo lines ask for your password.") }
            lines.append("set -u")
            lines.append("[ \"$(hostname)\" = \(Self.shQuote(host)) ] || { echo \(Self.shQuote("wrong host: this script is for \(host)")); exit 1; }")
            for rec in recs {
                lines.append("")
                lines.append("# \(rec.label) · \(DiskSize.text(rec.bytes))")
                lines.append(contentsOf: result.commands(for: rec))
            }
            for item in mine {
                lines.append("")
                lines.append("# \(itemComment(item))")
                lines.append("rm -rf -- \(shPath(item.path))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func runText(local: Bool) -> String {
        let host = result.hostname
        let recs = runnable
        let n = count
        var lines = [
            local ? "# Towertail runs this script on this Mac." : "# Towertail runs this script on \(host) over SSH.",
            "# Made from the scan of \(Self.stamp(result.startedAt ?? now)). \(n) \(n == 1 ? "item" : "items"), \(DiskSize.text(totalBytes)).",
        ]
        lines += skipped.map { "# Skipped, needs sudo: \($0.label) · \(DiskSize.text($0.bytes))" }
        var steps: [(label: String, commands: [String])] = recs.map { ($0.label, result.commands(for: $0)) }
        if isPowerShell {
            steps += mine.map { (result.displayPath($0.path), ["Remove-Item -LiteralPath \(Self.psQuote($0.path)) -Recurse -Force"]) }
            if recs.contains(where: \.elevated) || mine.contains(where: { !isBelowHome($0.path) }) {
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

    private func itemComment(_ item: Item) -> String {
        var c = "Added by you · \(DiskSize.text(item.bytes))"
        if !isBelowHome(item.path) { c += isPowerShell ? " · admin" : " · may need sudo" }
        return c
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
