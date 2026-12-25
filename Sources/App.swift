import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let controller = TunnelController()
    private var statusItem: NSStatusItem?
    var openMainWindow: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Start closer to the clock on crowded displays, respecting later user placement.
        let name = "SSHTunnelMenu"
        UserDefaults.standard.register(defaults: ["NSStatusItem Preferred Position " + name: 240.0])
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = name
        statusItem = item
        if let button = item.button {
            button.image = TunnelIcon.menuImage()
            button.imagePosition = .imageOnly
            button.toolTip = "SSHTunnel"
            button.setAccessibilityLabel("SSHTunnel")
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        item.isVisible = true
        if ProcessInfo.processInfo.arguments.contains("--check-status-item") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let window = item.button?.window else { return }
                let visible = window.isVisible && window.occlusionState.contains(.visible)
                let message = "SSH menu visible=\(visible) frame=\(window.frame) screen=\(String(describing: window.screen?.frame)) right=\(String(describing: window.screen?.auxiliaryTopRightArea)) shown=\(window.isVisible) item=\(item.isVisible)\n"
                FileHandle.standardOutput.write(Data(message.utf8))
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let servers = NSMenu(title: "Tunnel")
        let root = menu.addItem(withTitle: servers.title, action: nil, keyEquivalent: "")
        root.submenu = servers
        let tunnels = controller.tunnels
        let hostCounts = Dictionary(grouping: tunnels, by: \.host)
        for tunnel in tunnels {
            let title = hostCounts[tunnel.host]?.count == 1 ? tunnel.host : "\(tunnel.host) · \(tunnel.name)"
            let ports = NSMenu(title: title)
            ports.autoenablesItems = false
            servers.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = ports
            for rule in tunnel.rules {
                let item = NSMenuItem()
                item.view = PortMenuRow(model: controller, tunnelID: tunnel.id, rule: rule)
                ports.addItem(item)
            }
        }
        if tunnels.isEmpty {
            servers.addItem(withTitle: "暂无已保存的连接", action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "显示 SSHTunnel", action: #selector(showMain), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 SSHTunnel", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q").target = NSApp
    }

    @objc private func showMain() {
        NSApp.activate(ignoringOtherApps: true)
        openMainWindow?()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }
}

// A menu item's own view handles clicks without ending AppKit's menu tracking.
private final class PortMenuRow: NSView {
    private let model: TunnelController
    private let tunnelID: UUID
    private let ruleID: UUID
    private let toggle = NSSwitch()
    private var observation: AnyCancellable?

    init(model: TunnelController, tunnelID: UUID, rule: ForwardRule) {
        self.model = model
        self.tunnelID = tunnelID
        self.ruleID = rule.id
        let title = "\(rule.listenPort) → \(rule.targetPort)" + (rule.note.map { "  ·  " + $0 } ?? "")
        let label = NSTextField(labelWithString: title)
        let width = min(380, max(220, label.intrinsicContentSize.width + 84))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 32))
        autoresizingMask = [.width]
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 14, y: 7, width: width - 76, height: 18)
        label.autoresizingMask = [.width]
        addSubview(label)
        toggle.controlSize = .small
        toggle.sizeToFit()
        toggle.setFrameOrigin(NSPoint(x: width - toggle.frame.width - 14, y: (32 - toggle.frame.height) / 2))
        toggle.autoresizingMask = [.minXMargin]
        toggle.target = self
        toggle.action = #selector(changePort)
        toggle.setAccessibilityLabel(title)
        addSubview(toggle)
        toolTip = title
        refresh()
        observation = model.objectWillChange.sink { [weak self] _ in
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    private func refresh() {
        toggle.state = model.activeRules(for: tunnelID).contains(ruleID) ? .on : .off
        toggle.isEnabled = model.canChangePorts(tunnelID)
    }

    @objc private func changePort() {
        model.setPort(ruleID, in: tunnelID, enabled: toggle.state == .on)
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        if toggle.isEnabled && bounds.contains(convert(event.locationInWindow, from: nil)) {
            toggle.performClick(nil)
        }
    }
}

@main
struct TunnelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SSHTunnel", id: "main") {
            Dashboard(model: delegate.controller)
                .onAppear {
                    delegate.openMainWindow = { openWindow(id: "main") }
                }
        }
        .defaultSize(width: 880, height: 650)
    }
}

extension ConnectionState {
    var color: Color {
        switch self {
        case .idle: return .secondary
        case .connecting, .stopping: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }
}

struct Dashboard: View {
    @ObservedObject var model: TunnelController
    @State private var selection: UUID?
    @State private var editor: Tunnel?
    @State private var viewing: Tunnel?
    @State private var deleting = false

    var body: some View {
        NavigationSplitView {
            List(model.tunnels, selection: $selection) { tunnel in
                let state = model.status(tunnel.id).state
                HStack {
                    Image(systemName: "network").frame(width: 22)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tunnel.name).fontWeight(.medium)
                        Text("\(tunnel.rules.count) 个端口 · " + tunnel.ports)
                            .font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer()
                    Circle().fill(state.color).frame(width: 8, height: 8).help(state.title)
                }.padding(.vertical, 5)
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let tunnel = model.tunnels.first(where: { ids.contains($0.id) }) {
                    Button("查看配置") { viewing = tunnel }
                }
            } primaryAction: { ids in
                viewing = model.tunnels.first { ids.contains($0.id) }
            }
            .safeAreaInset(edge: .bottom) {
                Button { editor = Tunnel() } label: {
                    Label("新建隧道", systemImage: "plus").frame(maxWidth: .infinity)
                }.controlSize(.large).keyboardShortcut("n").padding(12)
            }
            .navigationSplitViewColumnWidth(min: 195, ideal: 230)
            .navigationTitle("我的隧道")
        } detail: {
            if let tunnel = model.tunnels.first(where: { $0.id == selection }) {
                detail(tunnel)
            } else {
                ContentUnavailableView {
                    Label("SSH 隧道", systemImage: "lock.shield.fill").foregroundStyle(.blue)
                } description: {
                    Text(model.tunnels.isEmpty ? "将本地端口转发到 SSH 服务器" : "从左侧选择一条隧道")
                } actions: {
                    Button("新建隧道") { editor = Tunnel() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 510)
        .onAppear { selection = model.tunnels.first?.id }
        .sheet(item: $viewing) { tunnel in
            ConfigurationView(tunnel: tunnel)
        }
        .sheet(item: $editor) { original in
            Editor(model: model, draft: original, existing: model.tunnels.contains { $0.id == original.id }) { tunnel, password in
                try model.save(tunnel, password: password)
                selection = tunnel.id
                editor = nil
            }
        }
        .alert("配置错误", isPresented: Binding(get: { model.storageError != nil },
                                            set: { _ in model.storageError = nil })) {
            Button("好") {}
        } message: { Text(model.storageError ?? "") }
    }

    func detail(_ tunnel: Tunnel) -> some View {
        let status = model.status(tunnel.id)
        let state = status.state
        return VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tunnel.name).font(.title.bold()).lineLimit(1)
                    HStack {
                        Circle().fill(state.color).frame(width: 9, height: 9)
                        Text(state.title).foregroundStyle(.secondary)
                        if state == .connected && tunnel.rules.count > 1 {
                            Text("\(model.activeRules(for: tunnel.id).count)/\(tunnel.rules.count) 个端口")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if state.active {
                    Button("查看配置") { viewing = tunnel }
                } else {
                    Button("编辑") { editor = tunnel }
                }
                Button(state.active ? "断开" : "连接") {
                    if state.active { model.stop(tunnel.id) } else { model.start(tunnel) }
                }.buttonStyle(.borderedProminent).disabled(state == .stopping)
            }.controlSize(.large)
            GroupBox {
                VStack(spacing: 12) {
                    LabeledContent("SSH 服务器", value: tunnel.serverLabel).textSelection(.enabled)
                    Divider()
                    ScrollView {
                        PortList(rules: tunnel.rules, controls: { rule in
                            Toggle("本地端口 " + rule.listenPort, isOn: Binding(
                                get: { model.activeRules(for: tunnel.id).contains(rule.id) },
                                set: { model.setPort(rule.id, in: tunnel.id, enabled: $0) }
                            ))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(!model.canChangePorts(tunnel.id))
                        })
                    }.frame(height: min(160, 32 + CGFloat(tunnel.rules.count) * 36))
                }.padding(12)
            }
            VStack(alignment: .leading) {
                Text("连接日志").font(.headline)
                ScrollView {
                    Text(status.log.isEmpty ? "等待连接…" : status.log)
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.background(.background, in: RoundedRectangle(cornerRadius: 8))
            }
            Button("删除隧道", role: .destructive) { deleting = true }
                .disabled(state.active)
                .alert("删除“\(tunnel.name)”？", isPresented: $deleting) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) {
                        if model.delete(tunnel.id) { selection = model.tunnels.first?.id }
                    }
                }
        }.padding(26)
    }
}

private struct ConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    let tunnel: Tunnel

    var body: some View {
        VStack(spacing: 0) {
            Text("查看配置").font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            Form {
                Section("SSH 服务器") {
                    LabeledContent("名称", value: tunnel.name)
                    LabeledContent("主机", value: tunnel.host)
                    LabeledContent("用户名", value: tunnel.user.isEmpty ? "SSH 配置或本机用户名" : tunnel.user)
                    LabeledContent("SSH 端口", value: tunnel.sshPort.isEmpty ? "SSH 配置或默认 22" : tunnel.sshPort)
                    LabeledContent("认证方式", value: "密码")
                }.textSelection(.enabled)
                Section("端口转发") {
                    PortList(rules: tunnel.rules)
                }
            }.formStyle(.grouped)
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing).padding(18)
        }
        .frame(width: 600, height: min(560, (NSScreen.main?.visibleFrame.height ?? 760) - 90))
    }
}

private struct PortList<Control: View>: View {
    let rules: [ForwardRule]
    let controls: ((ForwardRule) -> Control)?

    init(rules: [ForwardRule], controls: @escaping (ForwardRule) -> Control) {
        self.rules = rules
        self.controls = controls
    }

    init(rules: [ForwardRule]) where Control == EmptyView {
        self.rules = rules
        controls = nil
    }

    var body: some View {
        Grid(alignment: .center, horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                Text("本地端口")
                Text("目标端口")
                Text("备注")
                if controls != nil { Text("启停") }
            }.font(.caption).foregroundStyle(.secondary)
            ForEach(rules) { rule in
                GridRow {
                    Text(rule.listenPort).frame(maxWidth: .infinity)
                    Text(rule.targetPort).frame(maxWidth: .infinity)
                    Text(rule.note ?? "—").frame(maxWidth: .infinity)
                    if let controls { controls(rule) }
                }
            }
        }.multilineTextAlignment(.center).monospacedDigit().textSelection(.enabled).padding(.vertical, 4)
    }
}

struct Editor: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var model: TunnelController
    @State var draft: Tunnel
    @State private var password = ""
    @State private var testID = UUID()
    let existing: Bool
    let save: (Tunnel, String) throws -> Void
    @State private var error = ""

    var body: some View {
        VStack(spacing: 0) {
            Text(existing ? "编辑隧道" : "新建隧道").font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            Form {
                Section {
                    TextField("名称", text: $draft.name, prompt: Text("例如 开发数据库"))
                }
                Section("SSH 服务器") {
                    TextField("主机", text: $draft.host, prompt: Text("IP、域名或 SSH 别名"))
                    TextField("用户名", text: $draft.user, prompt: Text("默认使用 SSH 配置或本机用户名"))
                    TextField("SSH 端口", text: $draft.sshPort, prompt: Text("默认 22 或使用 SSH 配置"))
                    SecureField("SSH 密码", text: $password, prompt: Text("输入登录密码"))
                }
                Section("端口转发") {
                    if !draft.rules.isEmpty { portTable }
                    Button {
                        draft.rules.append(ForwardRule())
                    } label: { Label("添加端口", systemImage: "plus.circle") }
                }
            }.formStyle(.grouped)
                .onChange(of: draft.host) { password = "" }
                .onChange(of: draft.user) { password = "" }
                .onChange(of: draft.sshPort) { password = "" }
                .disabled(model.status(testID).state.active)
            HStack {
                TestButton(model: model, tunnel: draft, id: testID, password: password) { error = "" }
                Text(error).foregroundStyle(.red).font(.callout)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    let value = draft.normalized()
                    if let issue = value.validationIssue { error = issue }
                    else if !existing && password.isEmpty { error = "请输入 SSH 密码。" }
                    else {
                        do { try save(value, password) }
                        catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(model.status(testID).state.active)
            }.padding(18)
        }
        .onAppear {
            guard existing else { return }
            password = model.password(for: draft.id)
        }
        .onDisappear {
            model.discardTest(testID)
        }
        .frame(width: 600, height: min(720, (NSScreen.main?.visibleFrame.height ?? 760) - 90))
    }

    private var portTable: some View {
        let buttonWidth: CGFloat = 32
        let spacing: CGFloat = 12
        return VStack(spacing: 8) {
            HStack(spacing: spacing) {
                Text("本地端口").frame(maxWidth: .infinity)
                Text("目标端口").frame(maxWidth: .infinity)
                Text("备注").frame(maxWidth: .infinity)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.trailing, buttonWidth + spacing)

            ForEach($draft.rules) { $rule in
                HStack(spacing: spacing) {
                    TextField("本地端口", text: $rule.listenPort, prompt: Text("15432"))
                        .frame(maxWidth: .infinity)
                    TextField("目标端口", text: $rule.targetPort, prompt: Text("5432"))
                        .frame(maxWidth: .infinity)
                    TextField("备注", text: $rule.noteText, prompt: Text("可选"))
                        .frame(maxWidth: .infinity)
                    Button(role: .destructive) {
                        draft.rules.removeAll { $0.id == rule.id }
                    } label: { Image(systemName: "minus.circle") }
                        .frame(width: buttonWidth, alignment: .trailing)
                        .help("移除此端口")
                }
            }
        }
        .labelsHidden()
        .multilineTextAlignment(.center)
        .textFieldStyle(.roundedBorder)
        .padding(.vertical, 4)
    }
}

struct TestButton: View {
    @ObservedObject var model: TunnelController
    let tunnel: Tunnel
    let id: UUID
    let password: String
    var onStart: () -> Void = {}
    @State private var testing = false
    @State private var showResult = false


    var body: some View {
        let status = model.status(id)
        Button(testing ? "停止测试" : "测试连接") {
            if testing {
                model.stop(id)
                return
            }
            onStart()
            var value = tunnel.normalized()
            value.id = id
            if value.name.isEmpty { value.name = "连接测试" }
            model.start(value, testing: true, password: password)
            testing = model.status(id).state.active
            showResult = !testing
        }
        .help("验证 SSH 登录和转发监听，完成后自动断开。目标服务需另行验证。")
        .disabled(status.state == .stopping)
        .onChange(of: status.state) { _, state in
            guard testing, !state.active else { return }
            testing = false
            showResult = state == .failed || model.status(id).testPassed
        }
        .alert(status.testPassed ? "测试成功" : "测试失败", isPresented: $showResult) {
            Button("好") {}
        } message: {
            Text(status.testPassed
                ? "SSH 登录成功，已验证监听端口 \(tunnel.ports) 并自动断开。未检测目标服务。"
                : String(status.log.suffix(1200)))
        }
    }
}
