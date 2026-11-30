import SwiftUI

// MARK: - "iPhone 控制" pane: which boards, which phones (numbered), and what the agent is doing right now.
struct PhonesPane: View {
    @ObservedObject var hub = AppModel.shared.phones
    var body: some View {
        Text("iPhone 控制").font(.largeTitle.bold())
        AgentCard(hub: hub)
        if hub.boards.isEmpty {
            Card(title: "还没有遥控板", icon: "cpu") {
                Text("插上一块刷了「遥控」固件的 ESP32-S3，这里会自动出现。").foregroundStyle(.secondary)
                Text("刷固件：./flash-remote.sh <板子的 USB 序列号>").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        ForEach(hub.boards) { b in BoardCard(hub: hub, board: b) }
        if !hub.orphanPhones.isEmpty {
            Card(title: "板子没插上的手机", icon: "questionmark.circle") {
                ForEach(hub.orphanPhones) { r in PhoneRow(hub: hub, r: r) }
            }
        }
        Card(title: "给每台新 iPhone 做一次", icon: "checklist") {
            Text("1. 设置 → 蓝牙 → 点「ESP32 Remote」配对。配好后这里会多出一台，自动编号。")
            Text("2. 设置 → 辅助功能 → 触控 → 打开「辅助触控」，屏幕上才会出现鼠标光标。")
            Text("连着遥控板时 iPhone 会藏起屏幕键盘；自己要打字时点「暂停键盘」，用完再「恢复」。")
                .foregroundStyle(.secondary)
        }.font(.callout)
    }
}

private struct AgentCard: View {
    @ObservedObject var hub: PhoneHub
    var body: some View {
        Card(title: "Agent 现在在做什么", icon: "sparkles") {
            if hub.activity.isEmpty {
                HStack(spacing: 8) {
                    Circle().fill(Color.gray).frame(width: 9, height: 9)
                    Text("空闲，没有在操作手机").foregroundStyle(.secondary)
                }
            }
            ForEach(hub.activity.keys.sorted(), id: \.self) { no in
                if let a = hub.activity[no] {
                    HStack(spacing: 10) {
                        NumberBadge(no: no, active: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在操作 手机 \(no)「\(hub.phone(no)?.title ?? "")」").font(.headline)
                            Text("\(a.label)　·　第 \(a.step)/\(a.total) 步").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        ProgressView(value: Double(a.step), total: Double(max(a.total, 1))).frame(width: 120)
                    }
                }
            }
            if !hub.recent.isEmpty {
                Divider()
                Text("最近的操作").font(.subheadline.bold())
                ForEach(hub.recent.prefix(6)) { l in
                    HStack(spacing: 8) {
                        Image(systemName: l.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(l.ok ? .green : .red)
                        Text(l.at, format: .dateTime.hour().minute().second()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text("手机 \(l.phoneNo)「\(l.phoneTitle)」").font(.callout)
                        Text(l.label).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        if !l.ok { Text(errorText(l.detail)).font(.caption).foregroundStyle(.red) }
                    }
                }
            }
        }
    }
}

private struct BoardCard: View {
    @ObservedObject var hub: PhoneHub
    let board: BoardStatus
    var body: some View {
        let list = hub.phones(on: board.serial)
        let on = list.filter(hub.isOnline).count
        Card(title: "遥控板 #\(board.no)　·　已连 \(on)/\(board.max) 台", icon: "cpu") {
            Text("序列号 \(board.serial)　·　\((board.port as NSString).lastPathComponent)　·　固件 v\(board.fw)")
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if list.isEmpty { Text("还没有 iPhone 配对这块板子").foregroundStyle(.secondary) }
            ForEach(list) { r in
                PhoneRow(hub: hub, r: r)
                if r.id != list.last?.id { Divider() }
            }
        }
    }
}

private struct PhoneRow: View {
    @ObservedObject var hub: PhoneHub
    let r: PhoneRecord
    @State private var editing = false
    @State private var draft = ""
    @State private var confirmForget = false
    var body: some View {
        let online = hub.isOnline(r)
        let busy = hub.activity[r.no]
        HStack(spacing: 12) {
            NumberBadge(no: r.no, active: busy != nil)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("手机 \(r.no)").font(.headline)
                    Text("「\(r.title)」").font(.headline)
                    if !r.alias.isEmpty && !r.name.isEmpty { Text(r.name).font(.caption).foregroundStyle(.secondary) }
                }
                HStack(spacing: 6) {
                    Circle().fill(online ? Color.green : (r.parked ? Color.orange : Color.gray)).frame(width: 8, height: 8)
                    Text(busy.map { "Agent 正在操作：\($0.label)" } ?? (online ? "在线，可以控制" : r.parked ? "键盘已暂停（屏幕键盘可用）" : "不在附近 / 未连接"))
                        .font(.caption).foregroundStyle(busy != nil ? Color.accentColor : .secondary)
                }
            }
            Spacer()
            Button("回主屏幕") { hub.run(no: r.no, label: "测试：回主屏幕", cmds: ["CONS 223"]) { _, _ in } }
                .disabled(!online || busy != nil)
            Button(r.parked ? "恢复键盘" : "暂停键盘") { hub.setParked(r.no, !r.parked) }
            Menu {
                Button("改名字…") { draft = r.alias; editing = true }
                Button("忘记这台手机", role: .destructive) { confirmForget = true }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).frame(width: 30)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, busy != nil ? 8 : 0)
        .background(RoundedRectangle(cornerRadius: 10).fill(busy != nil ? Color.accentColor.opacity(0.12) : .clear))
        .animation(.easeInOut(duration: 0.25), value: busy != nil)
        .popover(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("给手机 \(r.no) 起个名字").font(.headline)
                TextField(r.name.isEmpty ? "比如：工作机" : r.name, text: $draft).frame(width: 220).onSubmit { save() }
                HStack { Spacer(); Button("取消") { editing = false }; Button("保存") { save() }.keyboardShortcut(.defaultAction) }
            }.padding(16)
        }
        .confirmationDialog("忘记手机 \(r.no)「\(r.title)」？之后要在那台 iPhone 的蓝牙里「忽略此设备」再重新配对。", isPresented: $confirmForget) {
            Button("忘记", role: .destructive) { hub.forget(r.no) }
        }
    }
    private func save() { hub.rename(r.no, draft); editing = false }
}

struct NumberBadge: View {
    let no: Int
    var active = false
    @State private var pulse = false
    var body: some View {
        Text("\(no)")
            .font(.system(size: 17, weight: .bold, design: .rounded)).foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(Circle().fill(active ? Color.accentColor : Color.secondary.opacity(0.55)))
            .overlay(Circle().stroke(Color.accentColor.opacity(active ? 0.5 : 0), lineWidth: 3).scaleEffect(pulse ? 1.35 : 1).opacity(pulse ? 0 : 1))
            .onAppear { pulse = false }
            .onChange(of: active) { a in
                pulse = false
                if a { withAnimation(.easeOut(duration: 1).repeatForever(autoreverses: false)) { pulse = true } }
            }
    }
}

private func errorText(_ e: String) -> String {
    switch e {
    case "phone_offline": return "手机没连上"
    case "phone_parked": return "键盘已暂停"
    case "board_offline", "board_gone": return "板子没插"
    case "timeout": return "超时"
    case "non_ascii": return "只能打英文和数字"
    default: return e
    }
}
