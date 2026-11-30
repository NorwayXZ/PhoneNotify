import Foundation
import SwiftUI

// MARK: - iPhone control
// "Remote" ESP32 boards (firmware in remote/) act as a Bluetooth keyboard + mouse for up to 5 iPhones each.
// PhoneHub finds those boards by USB serial, gives every board and every phone a stable number,
// runs commands for the agent (HTTP on 127.0.0.1:47800/phones) and shows what is happening in the dashboard.

struct PhoneRecord: Codable, Identifiable, Hashable {
    var addr: String            // phone's Bluetooth identity address (stable after pairing)
    var no: Int                 // 手机 1, 手机 2 …
    var name: String = ""       // name the iPhone reports
    var alias: String = ""      // name the user gave it in PhoneNotify
    var board: String = ""      // USB serial of the board it pairs with
    var parked = false          // kept disconnected so its on-screen keyboard works
    var id: String { addr }
    var title: String { !alias.isEmpty ? alias : (!name.isEmpty ? name : "iPhone") }
}

struct BoardStatus: Identifiable, Hashable {
    var serial: String
    var no: Int
    var port: String
    var fw: Int
    var max: Int
    var id: String { serial }
}

struct PhoneActivity: Hashable {
    var label: String
    var step: Int
    var total: Int
    var started: Date
}

struct PhoneActionLog: Identifiable, Hashable {
    let id = UUID()
    var at: Date
    var phoneNo: Int
    var phoneTitle: String
    var label: String
    var ok: Bool
    var detail: String
}

private final class RemoteBoard {
    let serial: String
    let path: String
    let bridge = SerialBridge()
    var helloed = false
    var fw = 0, max = 5
    var nextId = 1
    var pending: [Int: (_ ok: Bool, _ err: String) -> Void] = [:]
    var jobs: [() -> Void] = []
    var busy = false
    init(serial: String, path: String) { self.serial = serial; self.path = path }

    func send(_ line: String, timeout: Double, _ done: @escaping (Bool, String) -> Void) {
        let id = nextId; nextId += 1
        pending[id] = { ok, err in done(ok, err) }
        bridge.send("#\(id) \(line)")
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            if let cb = self?.pending.removeValue(forKey: id) { cb(false, "timeout") }
        }
    }
    func enqueue(_ job: @escaping () -> Void) { jobs.append(job); runNext() }
    func finishJob() { busy = false; runNext() }
    private func runNext() { guard !busy, !jobs.isEmpty else { return }; busy = true; jobs.removeFirst()() }
}

final class PhoneHub: ObservableObject {
    @Published private(set) var records: [PhoneRecord] = PhoneHub.loadRecords()
    @Published private(set) var online = Set<String>()                 // addresses connected right now
    @Published private(set) var boards: [BoardStatus] = []
    @Published private(set) var activity: [Int: PhoneActivity] = [:]   // phone no -> what the agent is doing
    @Published private(set) var recent: [PhoneActionLog] = []

    private var live: [String: RemoteBoard] = [:]                      // serial -> open board
    private var rejected = Set<String>()                               // serials that are not remotes (until unplugged)
    private var boardNumbers: [String: Int] = (UserDefaults.standard.dictionary(forKey: "remoteBoardNumbers") as? [String: Int]) ?? [:]

    // MARK: lifecycle
    func start() {
        // give the main bridge the first pick of ports at launch
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.scan()
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.scan() }
        }
    }

    private func scan() {
        let ports = UsbPorts.list()
        let present = Set(ports.map(\.serial))
        rejected = rejected.filter { present.contains($0) }
        let main = AppModel.shared.bridge
        let mainPath = main.fd >= 0 ? main.port : nil
        for p in ports where p.vendorID == UsbPorts.espressifVID && !p.serial.isEmpty {
            if p.path == mainPath || live[p.serial] != nil || rejected.contains(p.serial) { continue }
            if p.serial == BoardRoles.mainSerial { continue }
            open(p, probing: !BoardRoles.isRemote(p.serial))
        }
    }

    private func open(_ p: UsbPort, probing: Bool) {
        let b = RemoteBoard(serial: p.serial, path: p.path)
        live[p.serial] = b
        BoardRoles.heldByHub.insert(p.path)
        b.bridge.picker = { [weak b] in
            guard let b, UsbPorts.list().contains(where: { $0.path == b.path && $0.serial == b.serial }) else { return nil }
            return b.path
        }
        b.bridge.pingOnOpen = false
        b.bridge.onLine = { [weak self, weak b] l in if let b { self?.handle(l, from: b) } }
        b.bridge.onClose = { [weak self, weak b] in if let b { self?.closed(b) } }
        b.bridge.ensureOpen()
        guard b.bridge.fd >= 0 else { drop(b); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { b.bridge.send("HELLO") }
        if probing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak b] in
                guard let self, let b, !b.helloed else { return }
                log("phones: \(b.serial) is not a remote board")
                self.rejected.insert(b.serial); b.bridge.onClose = nil; b.bridge.closePort(); self.drop(b)
            }
        }
    }

    private func drop(_ b: RemoteBoard) {
        BoardRoles.heldByHub.remove(b.path)
        if live[b.serial] === b { live.removeValue(forKey: b.serial) }
        boards.removeAll { $0.serial == b.serial }
    }

    private func closed(_ b: RemoteBoard) {
        log("phones: board \(b.serial) gone")
        for (_, cb) in b.pending { cb(false, "board_gone") }
        b.pending.removeAll()
        for r in records where r.board == b.serial { online.remove(r.addr) }
        drop(b)
    }

    // MARK: board messages
    private func handle(_ line: String, from b: RemoteBoard) {
        guard let d = line.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = j["t"] as? String else { return }
        func str(_ k: String) -> String { j[k] as? String ?? "" }
        if t == "auth" || t == "hello" || t == "s" { log("phones: board#\(boardNumbers[b.serial] ?? 0) \(line.prefix(300))") }
        switch t {
        case "hello":
            guard str("role") == "remote" else { return }
            let first = !b.helloed
            b.helloed = true
            b.fw = (j["fw"] as? NSNumber)?.intValue ?? 0
            b.max = (j["max"] as? NSNumber)?.intValue ?? 5
            BoardRoles.markRemote(b.serial)
            let no = boardNumber(b.serial)
            let st = BoardStatus(serial: b.serial, no: no, port: b.path, fw: b.fw, max: b.max)
            if let i = boards.firstIndex(where: { $0.serial == b.serial }) { boards[i] = st } else { boards.append(st); boards.sort { $0.no < $1.no } }
            if first {
                log("phones: remote board #\(no) \(b.serial) fw\(b.fw) on \(b.path)")
                for r in records where r.parked { b.bridge.send("PARK \(r.addr)") }
                b.bridge.send("LIST")
            }
        case "phone":
            let addr = str("addr").uppercased()
            guard !addr.isEmpty else { return }
            let on = (j["on"] as? Bool) ?? false
            var r = records.first { $0.addr == addr } ?? PhoneRecord(addr: addr, no: nextPhoneNumber())
            let isNew = !records.contains { $0.addr == addr }
            if on || r.board.isEmpty || isNew { r.board = b.serial }
            if on, !str("name").isEmpty { r.name = str("name") }
            upsert(r)
            if isNew { log("phones: new phone #\(r.no) \(r.title) \(addr)") }
            if on { online.insert(addr) } else if r.board == b.serial { online.remove(addr) }
        case "ack":
            guard let id = (j["id"] as? NSNumber)?.intValue, let cb = b.pending.removeValue(forKey: id) else { return }
            cb((j["ok"] as? Bool) ?? false, str("err"))
        default: break
        }
    }

    private func boardNumber(_ serial: String) -> Int {
        if let n = boardNumbers[serial] { return n }
        let n = (boardNumbers.values.max() ?? 0) + 1
        boardNumbers[serial] = n
        UserDefaults.standard.set(boardNumbers, forKey: "remoteBoardNumbers")
        return n
    }
    private func nextPhoneNumber() -> Int { (records.map(\.no).max() ?? 0) + 1 }

    private func upsert(_ r: PhoneRecord) {
        if let i = records.firstIndex(where: { $0.addr == r.addr }) { if records[i] != r { records[i] = r } }
        else { records.append(r); records.sort { $0.no < $1.no } }
        save()
    }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(records), forKey: "phoneRecords") }
    private static func loadRecords() -> [PhoneRecord] {
        (try? JSONDecoder().decode([PhoneRecord].self, from: UserDefaults.standard.data(forKey: "phoneRecords") ?? Data())) ?? []
    }

    // MARK: queries
    func phone(_ no: Int) -> PhoneRecord? { records.first { $0.no == no } }
    func isOnline(_ r: PhoneRecord) -> Bool { online.contains(r.addr) }
    func boardNo(_ serial: String) -> Int? { boardNumbers[serial] }
    func boardOnline(_ serial: String) -> Bool { live[serial]?.helloed == true }
    func phones(on serial: String) -> [PhoneRecord] { records.filter { $0.board == serial } }
    /// phones whose board is not plugged in right now
    var orphanPhones: [PhoneRecord] { records.filter { r in !boards.contains { $0.serial == r.board } } }

    // MARK: actions
    /// Run commands on one phone, in order; stops at the first failure. Calls done on the main queue.
    func run(no: Int, label: String, cmds: [String], done: @escaping (_ ok: Bool, _ results: [[String: Any]]) -> Void) {
        guard let r = phone(no) else { return done(false, [["err": "no_such_phone"]]) }
        guard let b = live[r.board], b.helloed else { return done(false, [["err": "board_offline"]]) }
        guard isOnline(r) else { return done(false, [["err": r.parked ? "phone_parked" : "phone_offline"]]) }
        let cmds = cmds.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let label = label.isEmpty ? (cmds.first ?? "操作") : label
        b.enqueue { [weak self, weak b] in
            guard let self, let b else { return }
            var results: [[String: Any]] = []
            self.activity[no] = PhoneActivity(label: label, step: 0, total: cmds.count, started: Date())
            func finish(_ ok: Bool) {
                self.activity.removeValue(forKey: no)
                let detail = ok ? "\(cmds.count) 步" : (results.last?["err"] as? String ?? "失败")
                self.recent.insert(PhoneActionLog(at: Date(), phoneNo: no, phoneTitle: r.title, label: label, ok: ok, detail: detail), at: 0)
                if self.recent.count > 30 { self.recent.removeLast(self.recent.count - 30) }
                log("phones: #\(no) \(label) -> \(ok ? "ok" : detail)")
                b.finishJob()
                done(ok, results)
            }
            func step(_ i: Int) {
                guard i < cmds.count else { return finish(true) }
                self.activity[no]?.step = i + 1
                let c = cmds[i]
                var timeout = 10.0 + Double(c.count) * 0.05
                if c.uppercased().hasPrefix("WAIT "), let ms = Double(c.dropFirst(5).trimmingCharacters(in: .whitespaces)) { timeout += ms / 1000 }
                if c.uppercased().hasPrefix("MOVE ") || c.uppercased().hasPrefix("CORNER") { timeout += 15 }
                b.send("@\(r.addr) \(c)", timeout: timeout) { ok, err in
                    results.append(ok ? ["cmd": c, "ok": true] : ["cmd": c, "ok": false, "err": err])
                    ok ? step(i + 1) : finish(false)
                }
            }
            step(0)
        }
    }

    func setParked(_ no: Int, _ parked: Bool) {
        guard var r = phone(no) else { return }
        r.parked = parked; upsert(r)
        live[r.board]?.bridge.send(parked ? "PARK \(r.addr)" : "UNPARK \(r.addr)")
        log("phones: #\(no) \(parked ? "parked" : "unparked")")
    }
    func rename(_ no: Int, _ alias: String) {
        guard var r = phone(no) else { return }
        r.alias = alias.trimmingCharacters(in: .whitespaces); upsert(r)
    }
    func forget(_ no: Int) {
        guard let r = phone(no) else { return }
        live[r.board]?.bridge.send("FORGET \(r.addr)")
        records.removeAll { $0.addr == r.addr }; online.remove(r.addr); save()
        log("phones: forgot #\(no) \(r.addr)")
    }

    // MARK: HTTP (127.0.0.1:47800)
    //   GET  /phones                      boards + phones with numbers
    //   POST /phones/<no>/run             {"label":"打开 Gmail","cmds":["CONS 223","KEY 08 2C","TYPE gmail","ENTER"]}
    //   POST /phones/<no>/park | unpark | forget
    func http(_ method: String, _ path: String, _ body: Data, _ respond: @escaping (Int, Data) -> Void) -> Bool {
        guard path == "/phones" || path.hasPrefix("/phones/") else { return false }
        func reply(_ code: Int, _ obj: Any) {
            respond(code, (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data())
        }
        if path == "/phones" { reply(200, snapshot()); return true }
        let parts = path.split(separator: "/").map(String.init)           // ["phones", "<no>", "<verb>"]
        guard parts.count == 3, let no = Int(parts[1]), phone(no) != nil else { reply(404, ["ok": false, "err": "no_such_phone"]); return true }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch parts[2] {
        case "run":
            let cmds = json["cmds"] as? [String] ?? []
            guard !cmds.isEmpty else { reply(400, ["ok": false, "err": "no_cmds"]); return true }
            run(no: no, label: json["label"] as? String ?? "", cmds: cmds) { ok, results in
                reply(ok ? 200 : 409, ["ok": ok, "phone": no, "results": results])
            }
        case "park": setParked(no, true); reply(200, ["ok": true])
        case "unpark": setParked(no, false); reply(200, ["ok": true])
        case "forget": forget(no); reply(200, ["ok": true])
        default: reply(404, ["ok": false, "err": "unknown_action"])
        }
        return true
    }

    private func snapshot() -> [String: Any] {
        [
            "boards": boards.map { ["no": $0.no, "serial": $0.serial, "port": $0.port, "fw": $0.fw, "max": $0.max,
                                    "phones_online": phones(on: $0.serial).filter(isOnline).count] },
            "phones": records.map { r -> [String: Any] in
                var o: [String: Any] = ["no": r.no, "title": r.title, "name": r.name, "alias": r.alias, "addr": r.addr,
                                        "online": isOnline(r), "parked": r.parked, "busy": activity[r.no] != nil]
                if let bn = boardNo(r.board) { o["board"] = bn }
                return o
            },
        ]
    }
}
