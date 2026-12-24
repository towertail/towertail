import Foundation

/// The Docker data that one approval removes.
struct DockerCleanup: Equatable, Sendable {
    /// In the order of the prune: removed containers free images and volumes.
    enum Group: CaseIterable, Sendable {
        case containers, images, volumes, buildCache

        var command: String {
            switch self {
            case .containers: return "container prune -f"
            case .images: return "image prune -a -f"
            case .volumes: return "volume prune -a -f"
            case .buildCache: return "builder prune -f"
            }
        }

        var title: String {
            switch self {
            case .containers: return "Stopped containers"
            case .images: return "Unused images"
            case .volumes: return "Unused volumes"
            case .buildCache: return "Build cache"
            }
        }

        var note: String {
            switch self {
            case .containers: return "The data in the containers is lost."
            case .images: return "Docker downloads them again when it needs them."
            case .volumes: return "Can hold databases. You cannot undo this."
            case .buildCache: return "Docker makes it again when it needs it."
            }
        }

        func bytes(in b: DockerBytes) -> Int64 {
            switch self {
            case .containers: return b.containers
            case .images: return b.images
            case .volumes: return b.volumes
            case .buildCache: return b.buildCache
            }
        }
    }

    private static let docker = [
        "\"$HOME/.orbstack/bin/docker\"", "/opt/homebrew/bin/docker", "/usr/local/bin/docker", "/usr/bin/docker",
        "/snap/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker",
    ]

    let reclaimable: DockerBytes
    var groups: Set<Group> = [.buildCache, .images]

    var bytes: Int64 { groups.reduce(0) { $0 + $1.bytes(in: reclaimable) } }

    var commands: [String] { Group.allCases.filter(groups.contains).map(\.command) }

    func run(on shell: HostShell) async throws {
        for command in commands {
            do {
                try await prune(command, on: shell)
            } catch let e as RemoteCommandFailed
                where command == Group.volumes.command && e.stderr.contains("unknown shorthand flag") {
                // An old Docker has no `-a` for volumes. It removes all unused volumes without it.
                try await prune("volume prune -f", on: shell)
            }
        }
    }

    private func prune(_ command: String, on shell: HostShell) async throws {
        try await shell.run(firstOf: Self.docker, command, missing: "Docker is not installed.")
    }

    @MainActor
    func action(for node: Node) -> HostActionModel {
        let host = node.displayName
        let copy = HostActionCopy(
            title: "Free up Docker space on \(host)?",
            text: "",
            approve: "Free \(ByteFormat.gigabytes(bytes))",
            cancel: "Cancel",
            details: """
            docker builder prune · docker image prune -a
            docker container prune · docker volume prune -a
            """,
            running: "Freeing space on \(host)",
            runningText: "This can take a few minutes.",
            done: "Docker space is free on \(host)",
            doneText: "The card shows the new sizes after the next sample.",
            failed: "Towertail could not free up the space")
        return HostActionModel(node: node, copy: copy, needsSSH: node.kind != .local) { action in
            try await run(on: .on(action.node))
        }
    }
}
