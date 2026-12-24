import SwiftUI

/// Connects the panel to the host: the data source, the cursor and the actions.
struct ProcessPanelHost: View {
    let vm: ServerViewModel
    @Bindable var model: FullViewModel
    let ref: ProcessRef
    let frame: WorkbenchFrame
    var node: Node? = nil
    var onIgnore: ((String, LongProcIgnore.Scope) -> Void)? = nil
    private let isCloud: Bool
    private let breakdown: WindowServerBreakdownModel?

    @Environment(ServerSettings.self) private var settings
    @Environment(CloudSession.self) private var session: CloudSession?
    @State private var panel: ProcessPanelModel
    @State private var killTarget: KillTarget?

    private struct LoadKey: Hashable {
        let from: Date
        let to: Date
        let latest: Date?
    }

    init(
        vm: ServerViewModel, model: FullViewModel, ref: ProcessRef, frame: WorkbenchFrame,
        node: Node? = nil, cloud: (any CloudHistoryLoader)? = nil,
        onIgnore: ((String, LongProcIgnore.Scope) -> Void)? = nil
    ) {
        self.vm = vm
        self.model = model
        self.ref = ref
        self.frame = frame
        self.node = node
        self.onIgnore = onIgnore
        let source: any ProcessDetailSource
        if let cloud {
            source = CloudProcessSource(host: vm.id, loader: cloud)
        } else {
            source = LocalProcessSource(vm: vm)
        }
        isCloud = cloud != nil
        breakdown = WindowServerBreakdownModel.applies(to: ref, hostKind: node?.kind, liveSource: vm.liveSource)
            ? model.windowServerBreakdown(procs: vm) : nil
        _panel = State(initialValue: ProcessPanelModel(ref: ref, source: source))
    }

    var body: some View {
        let latest = vm.procs.latest?.t
        let grid: TimeInterval = isCloud ? 60 : 10
        let key = LoadKey(
            from: Self.round(frame.window.lowerBound, grid), to: Self.round(frame.window.upperBound, grid),
            latest: isCloud ? nil : latest.map { Self.round($0, 10) }
        )
        ProcessPanel(
            model: panel,
            cursor: model.effectiveTimestamp(latest: latest),
            cursorState: CursorState(model: model),
            window: frame.window,
            canKill: livePid != nil && node != nil,
            ignoredScope: ignoredScope,
            hostId: node?.id,
            canCompare: model.tab != .processes,
            hostCores: vm.cpuCores,
            hostMemTotal: vm.memTotalBytes,
            longRunningFor: longProc.map { $0.highFor(at: Date()) },
            bucketLabel: isCloud ? ProcBucket.of(model.effectiveTimestamp(latest: latest) ?? Date(), now: Date()).label : "each sample",
            alerts: alerts,
            breakdown: breakdown,
            onIgnore: { name, scope in onIgnore?(name, scope) },
            onCompare: { model.compare(ref) },
            onKill: { if let p = liveProc { killTarget = KillTarget(pid: p.pid, name: ref.name, start: p.startTS) } },
            onClose: { model.openProcess = nil }
        )
        .stopProcessSheet(node: node, target: $killTarget)
        .task(id: key) { await panel.load(window: frame.window) }
        .task { await breakdown?.run() }
    }

    /// The window moves each second. A key of 10 s (60 s for Cloud) steps reloads rarely.
    private static func round(_ d: Date, _ grid: TimeInterval) -> Date {
        Date(timeIntervalSince1970: (d.timeIntervalSince1970 / grid).rounded(.down) * grid)
    }

    private var longProc: LongProc? {
        vm.longProcs.first {
            ProcessRef.key(name: $0.name, cmd: $0.cmd) == ref.key || ($0.pid == ref.pid && $0.name == ref.name)
        }
    }

    /// The process that runs now. The row may hold a PID of an older run.
    private var liveProc: ProcSample? {
        let items = vm.procs.latest?.items.filter { ProcessRef.key(of: $0) == ref.key } ?? []
        return items.first { $0.pid == ref.pid } ?? items.first
    }

    private var livePid: Int32? { liveProc?.pid }

    private var ignoredScope: LongProcIgnore.Scope? {
        let name = ref.name.lowercased()
        if let node, node.isCloud {
            guard let rules = session?.rules else { return nil }
            if rules.org?.longProc.ignoreSet().contains(name) == true { return .allHosts }
            if rules.host(node.id)?.ignoredProcs.contains(where: { $0.lowercased() == name }) == true { return .host(node.id) }
            return nil
        }
        if settings.longProc.ignoreSet().contains(name) { return .allHosts }
        if let node, node.ignoredProcs.contains(where: { $0.lowercased() == name }) { return .host(node.id) }
        return nil
    }

    private var alerts: [ProcessAlertLine] {
        guard let p = longProc else { return [] }
        return [ProcessAlertLine(
            id: "long-\(p.pid)", tint: .warn,
            text: "Long-running · \(Int(p.cpuPct.rounded()))% CPU for " + ShortDuration.long(p.highFor(at: Date())),
            detail: p.highSince.formatted(date: .abbreviated, time: .shortened) + " · open"
        )]
    }
}
