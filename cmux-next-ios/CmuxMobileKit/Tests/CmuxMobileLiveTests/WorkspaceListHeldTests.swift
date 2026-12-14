import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// After the Mac's daemon restarted, the phone says which rows it holds and is sent the ones that
/// differ, not the list (`list-workspaces {have}`, `list-workspaces-have-v1`).
///
/// 2026-12-14, a pair on a 1.5 Mbit/s link, 1,004 workspaces: the daemon answered the phone's
/// place `since_stale` (its changes are kept in memory, and a restart numbers every screen, pane
/// and tab again), and the phone read all 1,004 rows, 651 to 656 KB in 13 pages. Each test of a
/// restart below fails without the change: it counts the pages the Mac was asked for.
@MainActor
@Suite(.serialized) struct WorkspaceListHeldTests {
    /// A restart that changed three rows, closed one and made one, and numbered every slot again:
    /// one `have`, no page, and the list is the Mac's. Then another restart: the rows whose
    /// numbers were set are said with the digests the Mac has for them now.
    @Test func aMacThatRestartedSendsOnlyWhatDiffersFromTheRowsHeld() async throws {
        let mac = CatchUpMac(workspaces: 300, digests: true)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "held-restart", owner: link)
        _ = try await sync.listNow()
        first.finish()
        let wholeReads = mac.snapshotsMade
        let pages = mac.pageRequests
        let pageBytes = mac.pageBytes

        mac.restart(renumbering: true)
        mac.rename(5, "after the restart")
        mac.rename(150, "one-fifty after it")
        mac.close(42)
        let made = mac.add("made after the restart")
        let second = CatchUpChannel(mac)
        await sync.bind(second, macID: "held-restart", owner: link)
        let tree = try await sync.listNow()

        #expect(second.setupAskedSince)
        #expect(mac.staleReplies == 1, "the place of another run was answered")
        #expect(mac.haveRequests == 1)
        #expect(mac.snapshotsMade == wholeReads, "the list was read whole after the restart")
        #expect(mac.pageRequests == pages, "the list was read as pages after the restart")
        #expect(mac.lastHave.changed == 3)
        #expect(mac.lastHave.removed == 1)
        #expect(mac.lastHave.renumbered == 297)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(5) }?.title == "after the restart")
        #expect(!tree.workspaces.contains { $0.id == CatchUpMac.key(42) })
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(made) })
        #expect(mac.haveBytes * 4 < pageBytes, "the have took \(mac.haveBytes) bytes against \(pageBytes) for the pages")
        print("HELD-RESTART workspaces=300 pages_bytes=\(pageBytes) have_reply_bytes=\(mac.haveBytes)")

        // The place the have gave is this run's: the next list is a catch-up from it.
        mac.rename(6, "later")
        let asks = mac.sinceRequests
        let later = try await sync.listNow()
        #expect(mac.sinceRequests >= asks + 1)
        #expect(mac.haveRequests == 1)
        #expect(mac.pageRequests == pages)
        #expect(later.workspaces.first { $0.id == CatchUpMac.key(6) }?.title == "later")
        second.finish()

        // Once more: every row is held as the Mac has it now, numbers and digest.
        mac.restart(renumbering: true)
        let third = CatchUpChannel(mac)
        defer { third.finish() }
        await sync.bind(third, macID: "held-restart", owner: link)
        let again = try await sync.listNow()
        #expect(mac.haveRequests == 2)
        #expect(mac.pageRequests == pages)
        #expect(mac.lastHave.changed == 0, "a row whose numbers were set was not said with its digest")
        #expect(mac.lastHave.renumbered == 300)
        #expect(again.workspaces.map(\.id) == mac.keysInOrder)
        await sync.unbind()
    }

    /// A Mac whose daemon answers no `have` (an older build) is read whole after a restart, once.
    @Test func aMacThatAnswersNoHaveIsReadWhole() async throws {
        let mac = CatchUpMac(workspaces: 120)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "held-older", owner: link)
        _ = try await sync.listNow()
        first.finish()
        let before = mac.snapshotsMade
        mac.restart(renumbering: true)
        let second = CatchUpChannel(mac)
        defer { second.finish() }
        await sync.bind(second, macID: "held-older", owner: link)
        let tree = try await sync.listNow()
        #expect(mac.haveRequests == 0)
        #expect(mac.snapshotsMade == before + 1)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        await sync.unbind()
    }

    /// The phone asks for digests with the second slim row, unless a developer switch is off.
    @Test func digestsAreAskedWithTheSecondSlimRow() throws {
        let name = "held-capabilities-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
        defaults.set("off", forKey: "devswitch.workspaces.have")
        #expect(!WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
        defaults.removeObject(forKey: "devswitch.workspaces.have")
        defaults.set("v1", forKey: "devswitch.workspaces.slim")
        #expect(!WorkspaceSync.listCapabilities(defaults).contains("list-workspaces-row-digest-v1"))
    }

    // MARK: The rows after a have

    private func listed(_ mac: CatchUpMac) throws -> (reply: Data, rows: [[String: Any]]) {
        let data = mac.list(["snapshot": true, "limit": CatchUpMac.perPage])
        let rows = try #require(data["workspaces"] as? [[String: Any]])
        return (try JSONSerialization.data(withJSONObject: ["ok": true, "data": data]), rows)
    }

    private func answer(_ mac: CatchUpMac, _ have: WorkspaceProjection.Held) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "data": mac.list(["have": have.params, "limit": 80])])
    }

    private func rows(_ caught: WorkspaceProjection.CaughtUp) throws -> [[String: Any]] {
        guard case .whole(let data, _) = caught else {
            Issue.record("not merged: \(caught)")
            return []
        }
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let fields = try #require(object["data"] as? [String: Any])
        return try #require(fields["workspaces"] as? [[String: Any]])
    }

    /// After a have, each row held is the row a fresh read gives, digest and all: nothing wrong,
    /// nothing missing, and the phone can say what it holds again.
    @Test func theRowsAfterAHaveAreTheRowsAFreshReadGives() async throws {
        let mac = CatchUpMac(workspaces: 40, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-rows")
        let have = try #require(await projection.have())
        #expect(have.ids == Array(0..<40))

        mac.restart(renumbering: true)
        mac.rename(3, "three")
        mac.close(8)
        let made = mac.add("made")
        mac.move(20, to: 0)
        let caught = await projection.caughtUp(holding: try answer(mac, have), asked: have)
        let now = try rows(caught)
        let fresh = try listed(mac).rows
        #expect(now.count == 40)
        #expect(now.map { $0["id"] as? Int } == fresh.map { $0["id"] as? Int })
        for (held, row) in zip(now, fresh) {
            #expect(NSDictionary(dictionary: held).isEqual(to: row), "row \(row["id"] ?? "?") is not the Mac's")
        }
        #expect(now.contains { $0["id"] as? Int == made })
        #expect((now.first { $0["id"] as? Int == 0 }?["screens"] as? [[String: Any]])?.first?["id"] as? Int == 10_000)
    }

    /// A row this phone changed itself (an event's title) is not the row the Mac's digest is of:
    /// it is not said, and comes whole. A have that names it from before is not merged.
    @Test func aRowThisPhoneChangedIsNotSaid() async throws {
        let mac = CatchUpMac(workspaces: 12, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-edited")
        let before = try #require(await projection.have())
        _ = try await projection.apply(.titleChanged(surface: 7, title: "typed here"), agents: AgentStates(), activity: [:])
        let have = try #require(await projection.have())
        #expect(have.ids == Array(0..<12).filter { $0 != 7 })

        mac.restart(renumbering: true)
        let caught = await projection.caughtUp(holding: try answer(mac, have), asked: have)
        let now = try rows(caught)
        #expect(mac.lastHave.changed == 1)
        #expect(NSDictionary(dictionary: try #require(now.first { $0["id"] as? Int == 7 })).isEqual(to: mac.rowNow(7)))

        // Said before the event changed the row: the Mac left it out as held, and it is not.
        guard case .stale = await projection.caughtUp(holding: try answer(mac, before), asked: before) else {
            Issue.record("a have that names a row changed since was merged")
            return
        }
    }

    /// A reply that does not add up is not merged: the list is read as pages.
    @Test func aReplyThatDoesNotAddUpIsNotMerged() async throws {
        let mac = CatchUpMac(workspaces: 12, digests: true)
        let projection = WorkspaceProjection()
        try await projection.reset(snapshot: try listed(mac).reply, macID: "held-refused")
        let have = try #require(await projection.have())
        mac.restart(renumbering: true)
        let good = mac.list(["have": have.params, "limit": 80])
        func merged(_ change: (inout [String: Any]) -> Void) async throws -> Bool {
            var data = good
            change(&data)
            let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": data])
            if case .stale = await projection.caughtUp(holding: reply, asked: have) { return false }
            return true
        }
        #expect(try await merged { _ in })
        func entries(_ data: inout [String: Any], _ change: (inout [[Int]]) -> Void) {
            var entries: [[Int]] = data["renumbered"] as? [[Int]] ?? []
            change(&entries)
            data["renumbered"] = entries
        }
        let wrong: [(what: String, change: (inout [String: Any]) -> Void)] = [
            ("a catch-up of another kind", { $0["held"] = nil }),
            ("no order", { $0["order"] = nil }),
            ("no place", { $0["epoch"] = nil }),
            ("digests that do not pair with the rows", { $0["renumbered_h"] = "abcd" }),
            ("a number short", { data in entries(&data) { $0[0].removeLast() } }),
            ("a number too many", { data in entries(&data) { $0[0].append(9) } }),
            ("a row this phone does not hold", { data in entries(&data) { $0[0][0] = 9_999 } }),
            ("numbers that are not numbers", { $0["renumbered"] = "all" }),
        ]
        for (what, change) in wrong {
            let took: Bool = try await merged(change)
            #expect(!took, "merged: \(what)")
        }
        let other = WorkspaceProjection.Held(ids: Array(have.ids.dropFirst()), digests: Array(have.digests.dropFirst()))
        let reply = try JSONSerialization.data(withJSONObject: ["ok": true, "data": good])
        guard case .stale = await projection.caughtUp(holding: reply, asked: other) else {
            Issue.record("numbers for a row the have did not name were set")
            return
        }
    }

    /// The slot places and their order are the daemon's (`visit_slots`, cmux-tui
    /// `tree_wire/row_digest.rs`): its test `the_slot_places_are_the_ones_a_client_sets` reads the
    /// same two rows. A number anywhere else (`unread_count`, `focused_at`, `active_tab`, the
    /// row's own `id`) stays.
    @Test func theSlotPlacesAreTheDaemons() throws {
        let before = try #require(try JSONSerialization.jsonObject(with: Data(Self.slotsBefore.utf8)) as? [String: Any])
        let after = try #require(try JSONSerialization.jsonObject(with: Data(Self.slotsAfter.utf8)) as? [String: Any])
        let set = try #require(WorkspaceProjection.renumbered(before, to: Array(101...120)[...]))
        #expect(NSDictionary(dictionary: set).isEqual(to: after))
        #expect(WorkspaceProjection.renumbered(before, to: Array(101...119)[...]) == nil, "a number short")
        #expect(WorkspaceProjection.renumbered(before, to: Array(101...121)[...]) == nil, "a number too many")
    }

    static let slotsBefore = #"""
    {"id":9,"h":"x","unread_count":3,"screens":[{"id":1,"active":true,"active_pane":2,"zoomed_pane":3,"layout":{"type":"split","split":4,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":5},"b":{"type":"stack","panes":[6,7],"expanded":8}},"columns":[{"id":9,"layout":{"type":"leaf","pane":10},"rows":[{"id":11,"layout":{"type":"leaf","pane":12}}]}],"panes":[{"id":13,"active_tab":0,"focused_at":13,"tabs":[{"surface":14,"kind":"pty","title":"a"},{"surface":15,"kind":"pty"}]},{"id":16,"tabs":[]}]},{"id":17,"active_pane":18,"zoomed_pane":null,"layout":null,"panes":[{"id":19,"tabs":[{"surface":20}]}]}]}
    """#
    static let slotsAfter = #"""
    {"id":9,"h":"x","unread_count":3,"screens":[{"id":101,"active":true,"active_pane":102,"zoomed_pane":103,"layout":{"type":"split","split":104,"dir":"h","ratio":0.5,"a":{"type":"leaf","pane":105},"b":{"type":"stack","panes":[106,107],"expanded":108}},"columns":[{"id":109,"layout":{"type":"leaf","pane":110},"rows":[{"id":111,"layout":{"type":"leaf","pane":112}}]}],"panes":[{"id":113,"active_tab":0,"focused_at":13,"tabs":[{"surface":114,"kind":"pty","title":"a"},{"surface":115,"kind":"pty"}]},{"id":116,"tabs":[]}]},{"id":117,"active_pane":118,"zoomed_pane":null,"layout":null,"panes":[{"id":119,"tabs":[{"surface":120}]}]}]}
    """#
}
