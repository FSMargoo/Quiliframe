import Foundation

/// At most one compile plus one coalesced request. Finishing stale work releases
/// the slot, but must never replace the current preview or diagnostics.
public struct CompileScheduler: Sendable {
    public struct Ticket: Equatable, Sendable {
        public let id: UUID
        public let revision: UInt64
    }

    public private(set) var revision: UInt64 = 0
    public private(set) var running: Ticket?
    public private(set) var requested = false

    public init() {}

    @discardableResult
    public mutating func invalidate() -> UInt64 {
        revision &+= 1
        requested = false
        return revision
    }

    public mutating func request() {
        if running?.revision != revision { requested = true }
    }

    public mutating func cancelRequest() { requested = false }

    public mutating func begin() -> Ticket? {
        guard running == nil, requested else { return nil }
        requested = false
        let ticket = Ticket(id: UUID(), revision: revision)
        running = ticket
        return ticket
    }

    @discardableResult
    public mutating func finish(_ ticket: Ticket) -> Bool {
        guard running == ticket else { return false }
        running = nil
        return ticket.revision == revision
    }
}
