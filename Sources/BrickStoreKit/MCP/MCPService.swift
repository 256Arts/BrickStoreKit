#if os(macOS)
import Foundation
import Network

/// The Mac app's MCP server: lets AI assistants search the catalog and read and edit inventories
/// through `WorkspaceActions`. Off until the app starts it; listens on the loopback interface only.
@MainActor @Observable
public final class MCPService {
    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    /// BrickStore's default, so existing client configurations (`http://localhost:45111/`) keep working.
    public static let defaultPort: UInt16 = 45111

    public private(set) var state = State.stopped
    @ObservationIgnored let server: MCPServer
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init(workspace: Workspace) {
        server = MCPServer(workspace: workspace, permissions: [])
    }

    /// The URL clients connect to (Streamable HTTP), while running.
    public var url: URL? {
        guard case let .running(port) = state else { return nil }
        return URL(string: "http://localhost:\(port)/")
    }

    public var permissions: MCPPermissions { server.permissions }

    /// Starts listening, or restarts on a new port. Permission changes apply without a restart.
    public func start(port: UInt16 = defaultPort, permissions: MCPPermissions) {
        server.permissions = permissions
        if task != nil, state == .running(port: port) || (state == .starting && requestedPort == port) { return }
        restart(port: port)
    }

    public func stop() {
        generation += 1
        task?.cancel()
        task = nil
        state = .stopped
    }

    @ObservationIgnored private var requestedPort: UInt16?

    private func restart(port: UInt16) {
        let previous = task
        previous?.cancel()
        generation += 1
        let generation = generation
        requestedPort = port
        state = .starting
        let http = MCPHTTPServer { [server] body in await server.handle(body) }
        task = Task { [weak self] in
            await previous?.value // let the old listener release its port
            do {
                try await http.run(port: port) { bound in
                    Task { @MainActor in self?.update(.running(port: bound), generation: generation) }
                }
                self?.update(.stopped, generation: generation)
            } catch {
                guard !Task.isCancelled else { return }
                self?.update(.failed(Self.describe(error, port: port)), generation: generation)
            }
        }
    }

    private func update(_ state: State, generation: Int) {
        guard generation == self.generation else { return }
        self.state = state
    }

    nonisolated static func describe(_ error: any Error, port: UInt16) -> String {
        if case let .posix(code) = error as? NWError, code == .EADDRINUSE {
            return String(localized: "Port \(String(port)) is used by another app.")
        }
        return error.localizedDescription
    }
}
#endif
