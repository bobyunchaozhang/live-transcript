#if INTERVIEW_APP
import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct InterviewRecorderApp: App {
    @NSApplicationDelegateAdaptor(InterviewRecorderDelegate.self) private var delegate
    var body: some Scene {
        Window("会听面试录音", id: "desk") {
            InterviewWindow(desk: delegate.desk)
                .onOpenURL { url in delegate.openSlot(url) }
        }
        .defaultSize(width: 590, height: 550)
    }
}

@MainActor
final class InterviewRecorderDelegate: NSObject, NSApplicationDelegate {
    let desk = InterviewDesk(appointments: InterviewAppointments())
    private var bridge: LoopbackBridge?
    private var clock: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        desk.bringForward = {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeKey })?.makeKeyAndOrderFront(nil)
        }
        do {
            let bridge = try LoopbackBridge(dispatch: desk.handle)
            self.bridge = bridge
            bridge.start { [weak self] message in
                Task { @MainActor in self?.desk.bridgeIssue = "本机连接不可用（\(message)），请用本窗口控制。" }
            }
        } catch { desk.bridgeIssue = error.localizedDescription }
        desk.restoreAppointments()
        desk.checkClock()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.desk.checkClock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wokeUp),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func wokeUp() { desk.checkClock() }

    func openSlot(_ url: URL) {
        guard url.scheme == "huiting-interview", url.host == "select", url.pathComponents.count == 2 else { return }
        do { try desk.selectTicket(url.lastPathComponent); desk.bringForward() }
        catch { desk.notice = error.localizedDescription }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        clock?.invalidate()
        bridge?.stop()
        guard let model = desk.model, model.phase != .idle else { return .terminateNow }
        Task { await model.stopAndWait(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct InterviewWindow: View {
    @Bindable var desk: InterviewDesk
    private struct Removal: Identifiable {
        let id: UUID
        let date: String
        let slot: InterviewSlot
    }
    @State private var removal: Removal?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("面试录音").font(.title2.bold())
                Spacer()
                Button("设备试录") { attempt { try desk.selectDeviceCheck() } }
                    .disabled((desk.model?.phase ?? .idle) != .idle)
                Button("选择工作台 HTML…", action: choosePage)
                    .disabled((desk.model?.phase ?? .idle) != .idle)
            }
            if let pair = desk.pending {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pair.slot.label).bold()
                        Text("同意配对码 \(pair.client.suffix(6).uppercased()) 的本地页面控制这一场？")
                        HStack { Button("允许此页控制") { desk.approve() }; Button("拒绝") { desk.decline() } }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let slot = desk.selected {
                Menu(slot.label) {
                    ForEach(desk.known, id: \.self) { other in
                        Button(other.label) { attempt { try desk.select(other) } }
                    }
                }.disabled((desk.model?.phase ?? .idle) != .idle)
                Text("候选人 ID　\(slot.id)").font(.caption).foregroundStyle(.secondary)
                HStack {
                    let phase = desk.model?.phase ?? .idle
                    Button("开始录音") { attempt { try desk.act("start") } }.disabled(phase != .idle)
                    Button(phase == .paused ? "继续" : "暂停") { attempt { try desk.act(phase == .paused ? "resume" : "pause") } }
                        .disabled(!phase.canPauseOrResume)
                    Button("停止并保存") { attempt { try desk.act("stop") } }.disabled(phase == .idle || phase == .stopping)
                    if let model = desk.model { MicrophoneMenu(model: model) }
                }
                Text(desk.snapshot().message).textSelection(.enabled)
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    if let booking = desk.appointmentState() {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                if booking.armed || booking.canArm {
                                    Button(booking.armed ? "取消预约" : "预约自动录音") {
                                        attempt { try desk.act(booking.armed ? "disarm" : "arm") }
                                    }
                                }
                                Text(booking.message).font(.caption)
                            }
                            if booking.canArm || booking.armed {
                                Text("请先取得双方同意并授予录音权限。Mac 需登录且唤醒，工作台和会听可关闭。自动录音到排期结束或满一小时保存。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let url = desk.model?.permissionSettings { Button("打开系统设置") { NSWorkspace.shared.open(url) } }
                if let model = desk.model, !model.lines.isEmpty {
                    TranscriptView(lines: model.lines).frame(maxHeight: 220)
                }
                Divider()
                Text("本场录音").bold()
                if desk.results.isEmpty { Text("本场还没有录音。").foregroundStyle(.secondary) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(desk.results, id: \.folder) { record in
                            HStack {
                                Button("\(record.state) · \(record.name.prefix(19)) · \(record.waves.count) 段 WAV　打开文件夹") {
                                    if let url = URL(string: record.folder) { NSWorkspace.shared.open(url) }
                                }
                                if record.canDelete, let id = record.takeID {
                                    Button("删除…", role: .destructive) {
                                        removal = Removal(id: id, date: String(record.name.prefix(19)), slot: slot)
                                    }.accessibilityLabel("删除 \(record.name.prefix(19)) 的录音")
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("断开网页控制") { desk.revoke() }.controlSize(.small)
            } else {
                Text("打开本地工作台，点击候选人卡片的「连接会听」，或在这里选择面试安排.html。")
                if !desk.notice.isEmpty { Text(desk.notice) }
                Spacer()
            }
            if !desk.bridgeIssue.isEmpty { Text(desk.bridgeIssue).foregroundStyle(.orange) }
        }
        .padding(20).frame(minWidth: 410, minHeight: 340)
        .alert(item: $removal) { item in
            Alert(title: Text("将这一轮移到废纸篓？"),
                  message: Text("\(item.slot.name) · \(item.date)\n包括这一轮的所有 WAV 和 Markdown 文字稿。"),
                  primaryButton: .destructive(Text("移到废纸篓")) { attempt { try desk.deleteTake(item.id, for: item.slot) } },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { desk.notice = error.localizedDescription }
    }
    private func choosePage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        if panel.runModal() == .OK, let url = panel.url { attempt { try desk.importPage(url) } }
    }
}
#endif
