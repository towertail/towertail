import Foundation
@testable import Towertail

/// JSON of cloud alerts as the server sends them (snake_case, RFC 3339 with milliseconds).
enum CloudAlertFixtures {
    static func stamp(_ d: Date) -> String { SampleCodec.formatRFC3339UTC(d) }

    /// One `wire.Alert` as a JSON object.
    static func alert(
        id: UUID = UUID(), node: UUID, kind: String = "threshold_crossed", metric: String, tint: String,
        value: Double, start: Date, end: Date? = nil, peak: Double? = nil, ackedAt: Date? = nil,
        snoozedUntil: Date? = nil, state: String? = nil, proc: [String: Any]? = nil
    ) -> [String: Any] {
        var a: [String: Any] = [
            "id": id.uuidString.lowercased(), "node_id": node.uuidString.lowercased(),
            "kind": kind, "metric": metric, "tint": tint, "ts": stamp(start), "value": value,
            "start": stamp(start), "severity": tint,
        ]
        if let end { a["end"] = stamp(end) }
        if let peak { a["peak"] = peak }
        if let ackedAt {
            a["acked_at"] = stamp(ackedAt)
            a["acked_by"] = UUID().uuidString.lowercased()
        }
        if let snoozedUntil { a["snoozed_until"] = stamp(snoozedUntil) }
        if let state { a["state"] = state }
        if let proc { a["proc"] = proc }
        return a
    }

    static func data(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func decode(_ objects: [[String: Any]]) throws -> [CloudAlert] {
        try SampleCodec.decoder().decode([CloudAlert].self, from: data(objects))
    }

    /// The five alerts of the design: three open, one acked, one snoozed, and one resolved.
    static func sample(node: UUID, now: Date) -> [[String: Any]] {
        let m: TimeInterval = 60
        return [
            alert(node: node, metric: "disk", tint: "critical", value: 0.94, start: now - 42 * m, peak: 0.95, state: "open"),
            alert(node: node, metric: "cpu", tint: "warn", value: 0.88, start: now - 18 * m, peak: 0.97, state: "open"),
            alert(node: node, kind: "long_process", metric: "proc/postgres", tint: "warn", value: 112, start: now - 372 * m,
                  state: "open", proc: ["key": "0000000000000001.cG9zdGdyZXM", "pid": 412, "name": "postgres",
                                        "cmd": "postgres: autovacuum worker", "cpu_pct": 112]),
            alert(node: node, metric: "mem", tint: "warn", value: 0.87, start: now - 95 * m, peak: 0.89,
                  ackedAt: now - 12 * m, state: "acked"),
            alert(node: node, metric: "zombies", tint: "critical", value: 12, start: now - 150 * m,
                  snoozedUntil: now + 70 * m, state: "snoozed"),
            alert(node: node, metric: "cpu", tint: "warn", value: 0.3, start: now - 26 * 3600, end: now - 25 * 3600,
                  peak: 0.93, state: "resolved"),
        ]
    }

    /// The body of the alerts page.
    static func page(_ alerts: [[String: Any]]) -> Data {
        data(["alerts": alerts, "total": alerts.count, "counts": ["open": 0, "action": 0, "resolved": 0, "all": 0],
              "from": stamp(Date() - 30 * 86_400), "to": stamp(Date())])
    }

    static func remoteAlert(id: UUID, node: UUID, acked: Bool, snoozedUntil: Date? = nil) throws -> RemoteAlert {
        var a: [String: Any] = ["id": id.uuidString, "node_id": node.uuidString, "metric": "cpu", "tint": "critical"]
        if acked { a["acked_by"] = UUID().uuidString }
        if let snoozedUntil { a["snoozed_until"] = stamp(snoozedUntil) }
        return try JSONDecoder().decode(RemoteAlert.self, from: data(a))
    }
}

/// A scripted alert server for views and models that need no HTTP.
@MainActor
final class FakeCloudAlertAPI: CloudAlertAPI {
    var alerts: [CloudAlert]
    var series: [MetricPoint] = []
    private(set) var marks: [(ids: [UUID], mark: CloudAlertMark)] = []

    init(alerts: [CloudAlert]) { self.alerts = alerts }

    func hostAlerts(nodeID: UUID, from: Date, to: Date) async throws -> CloudAlertPage {
        CloudAlertPage(alerts: alerts, total: alerts.count)
    }

    func alertDetail(id: UUID) async throws -> CloudAlertDetail {
        guard let a = alerts.first(where: { $0.id == id }) else { throw CloudAlertError.gone }
        return CloudAlertDetail(alert: a, timeline: nil)
    }

    func markAlert(id: UUID, _ mark: CloudAlertMark) async throws -> CloudAlert {
        marks.append(([id], mark))
        guard let a = alerts.first(where: { $0.id == id }) else { throw CloudAlertError.gone }
        return a
    }

    func markAlerts(ids: [UUID], _ mark: CloudAlertMark) async throws -> [CloudAlertBulkResult] {
        marks.append((ids, mark))
        return ids.map { CloudAlertBulkResult(id: $0) }
    }

    func alertSeries(_ alert: CloudAlert, from: Date, to: Date) async throws -> [MetricPoint] { series }
}
