import Foundation

enum NodeKind: String, Codable, Sendable, CaseIterable {
    case local
    case ssh
    /// A host known only from Cloud. It has no SSH fields.
    case cloud
}

/// The Cloud side of a host. The sampler on the host sends its data to
/// Cloud, so the app takes the samples from the Cloud stream.
struct CloudLink: Codable, Equatable, Sendable {
    var enrolledAt: Date
    var reboot: String?
    var samplerVersion: String?
    /// The last `status` of the sampler that the app read over SSH.
    var lastStatus: SamplerStatus?
    /// True after the first node sync of the link. From then on the cloud
    /// holds the name and tags. Nil in links that are older than this field.
    var seeded: Bool?
    /// The orders that the sampler accepts, from the server. Nil when the
    /// server does not know (an old sampler or server).
    var samplerAllows: [String]?
    /// The switches that this Mac turned on over SSH. They count only
    /// when `samplerAllows` is nil.
    var allowedOverSSH: [String]?

    /// True or false when known, else nil.
    func allows(_ s: SamplerSwitch) -> Bool? {
        if let samplerAllows { return samplerAllows.contains(s.rawValue) }
        return allowedOverSSH?.contains(s.rawValue) == true ? true : nil
    }

    mutating func setAllowedOverSSH(_ s: SamplerSwitch, _ on: Bool) {
        var list = (allowedOverSSH ?? []).filter { $0 != s.rawValue }
        if on { list.append(s.rawValue) }
        allowedOverSSH = list.isEmpty ? nil : list
    }
}

/// A host switch of the sampler. Only the host can turn it on.
enum SamplerSwitch: String, Sendable, CaseIterable {
    case diskScan = "disk_scan"

    var flag: String {
        switch self {
        case .diskScan: return "--allow-disk-scan"
        }
    }

    /// The command for a host that the app cannot reach over SSH.
    var command: String { "towertail-sampler start \(flag)" }
}

/// How we authenticate to an SSH host. "Key" covers both on-disk private
/// keys in ~/.ssh and ssh-agent / Pageant; "Password" pulls the plaintext
/// from Keychain (Mac) or DPAPI (Windows) at connect time.
enum AuthMethod: String, Codable, Sendable, CaseIterable {
    case key
    case password
}

struct Node: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var displayName: String
    var kind: NodeKind
    var sshUser: String?
    var sshHost: String?
    /// SSH port; nil → default 22. Stored as optional so existing records
    /// round-trip unchanged without stamping an implicit 22 everywhere.
    var sshPort: Int?
    /// How to authenticate. Defaults to .key for back-compat — existing
    /// records with no field on disk keep their current (key-only) behavior.
    var authMethod: AuthMethod
    /// SHA256-base64 fingerprint of the remote host key we trust for this
    /// node. nil → no key pinned yet; first connect prompts the user.
    /// Mismatch at connect time refuses rather than silently accepting.
    var knownHostFingerprint: String?
    var tags: [String]
    var enabled: Bool
    // Per-level menu-bar contribution: lets the user say "yellow when vm
    // complains, but only go red for production". Each flag gates its
    // corresponding severity independently of notifications.
    var iconOnWarn: Bool
    var iconOnCritical: Bool
    var notifyOnWarn: Bool
    var notifyOnCritical: Bool
    /// Per-metric threshold overrides. Nil (or an unset metric) uses the
    /// global thresholds. Stored under `thresholdOverrides`; the old
    /// all-or-nothing `customThresholds` key is read for migration only.
    var thresholdOverrides: ThresholdOverrides?
    /// Per-node alert rules. Nil inherits the global rules. Separate from
    /// `thresholdOverrides` so old overrides do not pin old sustain values.
    var customAlerts: AlertRules?
    /// Per-node long-running process rule. Nil inherits the global rule.
    var customLongProc: LongProcRule?
    /// Process names to ignore on this host, added to the rule's list.
    var ignoredProcs: [String]
    /// Signals muted on this host, added to the global mutes.
    var mutedSignals: MutedSignals
    /// If set to a future date, notifications for this node are suppressed
    /// until that time. Past dates are ignored (the notifier does a <=
    /// check), so we don't have to actively clear expired snoozes — they
    /// fall off naturally as time passes.
    var snoozedUntil: Date?
    /// User-pinned favorite. Favorites sort to the top of the popover list.
    var favorite: Bool
    /// Remote mode: the server runs disk scans on this node only when true.
    var allowDiskScan: Bool
    /// The sampler sends the working folder and repo of the top processes.
    /// Off keeps the folders on the host.
    var sendProcFolders: Bool
    /// Timestamp of the most recent successful sample. Persisted so a host
    /// that worked yesterday but is unreachable today still escalates the
    /// menu-bar icon to red on relaunch — without this, every restart
    /// would reset the "ever connected" memory and treat known-good hosts
    /// like brand-new ones.
    var lastSuccessfulConnect: Date?
    /// Set when the host reports to Cloud. Nil for a host that SSH polls.
    var cloud: CloudLink?

    init(
        id: UUID = UUID(),
        displayName: String,
        kind: NodeKind,
        sshUser: String? = nil,
        sshHost: String? = nil,
        sshPort: Int? = nil,
        authMethod: AuthMethod = .key,
        knownHostFingerprint: String? = nil,
        tags: [String] = [],
        enabled: Bool = true,
        iconOnWarn: Bool = true,
        iconOnCritical: Bool = true,
        notifyOnWarn: Bool = true,
        notifyOnCritical: Bool = true,
        thresholdOverrides: ThresholdOverrides? = nil,
        customAlerts: AlertRules? = nil,
        customLongProc: LongProcRule? = nil,
        ignoredProcs: [String] = [],
        mutedSignals: MutedSignals = .empty,
        snoozedUntil: Date? = nil,
        favorite: Bool = false,
        allowDiskScan: Bool = false,
        sendProcFolders: Bool = true,
        lastSuccessfulConnect: Date? = nil,
        cloud: CloudLink? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.sshUser = sshUser
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.authMethod = authMethod
        self.knownHostFingerprint = knownHostFingerprint
        self.tags = tags
        self.enabled = enabled
        self.iconOnWarn = iconOnWarn
        self.iconOnCritical = iconOnCritical
        self.notifyOnWarn = notifyOnWarn
        self.notifyOnCritical = notifyOnCritical
        self.thresholdOverrides = thresholdOverrides?.isEmpty == true ? nil : thresholdOverrides
        self.customAlerts = customAlerts
        self.customLongProc = customLongProc
        self.ignoredProcs = ignoredProcs
        self.mutedSignals = mutedSignals
        self.snoozedUntil = snoozedUntil
        self.favorite = favorite
        self.allowDiskScan = allowDiskScan
        self.sendProcFolders = sendProcFolders
        self.lastSuccessfulConnect = lastSuccessfulConnect
        self.cloud = cloud
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName, kind, sshUser, sshHost, sshPort, authMethod
        case knownHostFingerprint
        case tags, enabled
        case iconOnWarn, iconOnCritical, notifyOnWarn, notifyOnCritical
        case thresholdOverrides, customAlerts, snoozedUntil, favorite
        case customLongProc, ignoredProcs, mutedSignals
        case allowDiskScan, sendProcFolders
        case customThresholds
        case lastSuccessfulConnect
        case cloud
        // Legacy single-toggle flag from the first pass. If present it
        // seeds both iconOnWarn and iconOnCritical so users who already
        // disabled menu-bar icon for a noisy host keep that behavior after
        // the per-level split.
        case contributesToMenuBarIcon
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(sshUser, forKey: .sshUser)
        try c.encodeIfPresent(sshHost, forKey: .sshHost)
        try c.encodeIfPresent(sshPort, forKey: .sshPort)
        try c.encode(authMethod, forKey: .authMethod)
        try c.encodeIfPresent(knownHostFingerprint, forKey: .knownHostFingerprint)
        try c.encode(tags, forKey: .tags)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(iconOnWarn, forKey: .iconOnWarn)
        try c.encode(iconOnCritical, forKey: .iconOnCritical)
        try c.encode(notifyOnWarn, forKey: .notifyOnWarn)
        try c.encode(notifyOnCritical, forKey: .notifyOnCritical)
        try c.encodeIfPresent(thresholdOverrides, forKey: .thresholdOverrides)
        try c.encodeIfPresent(customAlerts, forKey: .customAlerts)
        try c.encodeIfPresent(customLongProc, forKey: .customLongProc)
        if !ignoredProcs.isEmpty { try c.encode(ignoredProcs, forKey: .ignoredProcs) }
        if !mutedSignals.isEmpty { try c.encode(mutedSignals, forKey: .mutedSignals) }
        try c.encodeIfPresent(snoozedUntil, forKey: .snoozedUntil)
        try c.encode(favorite, forKey: .favorite)
        try c.encode(allowDiskScan, forKey: .allowDiskScan)
        try c.encode(sendProcFolders, forKey: .sendProcFolders)
        try c.encodeIfPresent(lastSuccessfulConnect, forKey: .lastSuccessfulConnect)
        try c.encodeIfPresent(cloud, forKey: .cloud)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.kind = try c.decode(NodeKind.self, forKey: .kind)
        self.sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser)
        self.sshHost = try c.decodeIfPresent(String.self, forKey: .sshHost)
        self.sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort)
        // Default .key so old records (no authMethod on disk) keep their
        // existing key-only behavior and nobody suddenly gets prompted.
        self.authMethod = try c.decodeIfPresent(AuthMethod.self, forKey: .authMethod) ?? .key
        self.knownHostFingerprint = try c.decodeIfPresent(String.self, forKey: .knownHostFingerprint)
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true

        // Back-compat: prefer the new per-level fields; fall back to the
        // legacy single toggle; finally default to true so upgrades match
        // the pre-feature "everything lights up the icon" behavior.
        let legacy = try c.decodeIfPresent(Bool.self, forKey: .contributesToMenuBarIcon)
        self.iconOnWarn = try c.decodeIfPresent(Bool.self, forKey: .iconOnWarn) ?? legacy ?? true
        self.iconOnCritical = try c.decodeIfPresent(Bool.self, forKey: .iconOnCritical) ?? legacy ?? true
        self.notifyOnWarn = try c.decodeIfPresent(Bool.self, forKey: .notifyOnWarn) ?? true
        self.notifyOnCritical = try c.decodeIfPresent(Bool.self, forKey: .notifyOnCritical) ?? true
        if let o = try c.decodeIfPresent(ThresholdOverrides.self, forKey: .thresholdOverrides) {
            self.thresholdOverrides = o.isEmpty ? nil : o
        } else {
            self.thresholdOverrides = try c.decodeIfPresent(MetricThresholds.self, forKey: .customThresholds)
                .map(ThresholdOverrides.init(legacy:))
        }
        self.customAlerts = try c.decodeIfPresent(AlertRules.self, forKey: .customAlerts)
        self.customLongProc = try? c.decodeIfPresent(LongProcRule.self, forKey: .customLongProc)
        self.ignoredProcs = (try? c.decodeIfPresent([String].self, forKey: .ignoredProcs)) ?? []
        self.mutedSignals = (try? c.decodeIfPresent(MutedSignals.self, forKey: .mutedSignals)) ?? .empty
        self.snoozedUntil = try c.decodeIfPresent(Date.self, forKey: .snoozedUntil)
        self.favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        self.allowDiskScan = try c.decodeIfPresent(Bool.self, forKey: .allowDiskScan) ?? false
        self.sendProcFolders = try c.decodeIfPresent(Bool.self, forKey: .sendProcFolders) ?? true
        self.lastSuccessfulConnect = try c.decodeIfPresent(Date.self, forKey: .lastSuccessfulConnect)
        self.cloud = try c.decodeIfPresent(CloudLink.self, forKey: .cloud)
    }

    /// Equality deliberately ignores `lastSuccessfulConnect`. The collector
    /// supervisor uses `currentNode != entry.node` to decide whether to
    /// respawn a pacer (e.g. after the user changes the auth method);
    /// stamping `lastSuccessfulConnect` on every fresh install would
    /// otherwise cancel and restart the pacer the moment it succeeded
    /// for the first time. Field is also one we never want a user-driven
    /// "Reset" UI to surface as a diff — it's an internal liveness flag.
    static func == (lhs: Node, rhs: Node) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.kind == rhs.kind
            && lhs.sshUser == rhs.sshUser
            && lhs.sshHost == rhs.sshHost
            && lhs.sshPort == rhs.sshPort
            && lhs.authMethod == rhs.authMethod
            && lhs.knownHostFingerprint == rhs.knownHostFingerprint
            && lhs.tags == rhs.tags
            && lhs.enabled == rhs.enabled
            && lhs.iconOnWarn == rhs.iconOnWarn
            && lhs.iconOnCritical == rhs.iconOnCritical
            && lhs.notifyOnWarn == rhs.notifyOnWarn
            && lhs.notifyOnCritical == rhs.notifyOnCritical
            && lhs.thresholdOverrides == rhs.thresholdOverrides
            && lhs.customAlerts == rhs.customAlerts
            && lhs.customLongProc == rhs.customLongProc
            && lhs.ignoredProcs == rhs.ignoredProcs
            && lhs.mutedSignals == rhs.mutedSignals
            && lhs.snoozedUntil == rhs.snoozedUntil
            && lhs.favorite == rhs.favorite
            && lhs.allowDiskScan == rhs.allowDiskScan
            && lhs.sendProcFolders == rhs.sendProcFolders
            && lhs.cloud == rhs.cloud
    }

    /// True only when snoozedUntil is set and still in the future.
    var isSnoozed: Bool {
        guard let until = snoozedUntil else { return false }
        return until > Date()
    }

    /// True when the data of this host comes from Cloud, not from SSH.
    var isCloud: Bool { cloud != nil || kind == .cloud }

    /// The app reaches the host over SSH, so it can set the sampler switches.
    var hasSSH: Bool { kind == .ssh && sshUser?.isEmpty == false && sshHost?.isEmpty == false }

    /// The sampler switch of a Cloud host: true or false when known, else nil.
    func samplerAllows(_ s: SamplerSwitch) -> Bool? { cloud?.allows(s) }

    /// Effective port (sshPort ?? 22). Used by the SSH factory and for UI.
    var effectiveSshPort: Int { sshPort ?? 22 }

    static func localMac(displayName: String = "This Mac") -> Node {
        Node(displayName: displayName, kind: .local)
    }

    var userAtHost: String {
        switch kind {
        case .local:
            return "local"
        case .ssh:
            let user = sshUser?.isEmpty == false ? sshUser! : "?"
            let host = sshHost?.isEmpty == false ? sshHost! : "?"
            return "\(user)@\(host)"
        case .cloud:
            return "cloud"
        }
    }

    /// A command as the app runs it, for "Show details".
    func sshDetails(_ command: String) -> String {
        guard hasSSH else { return command }
        return "ssh \(sshPort.map { "-p \($0) " } ?? "")\(userAtHost)\n\(command)"
    }

    /// `ssh://[user@]host[:port]`. The port is set only when `sshPort` has a value.
    var sshURL: URL? {
        guard kind == .ssh, let host = sshHost, !host.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = "ssh"
        comps.user = sshUser?.isEmpty == false ? sshUser : nil
        comps.host = host
        comps.port = sshPort
        return comps.url
    }
}
