import Cocoa
import Darwin
import IOKit

// MARK: - 常用配置（修改后重新编译）
private enum Config {
    static let appName = "MacStats"
    static let aboutText = """
    \(appName) v1.0
    Lighter · Faster · Simpler
    A native macOS menu bar system monitor.

    https://github.com/rimebirch/macstats
    """
    static let aboutWidth: CGFloat = 360
    static let aboutFontSize: CGFloat = 14

    static let showOnLaunch = true  // 每次启动自动展示
    static let statusSymbol = "gauge.with.dots.needle.33percent"
    static let statusIconSize: CGFloat = 17
    static let panelFontSize: CGFloat = 13.5
    static let panelGap: CGFloat = 6  // 面板与菜单栏图标的距离

    static let sampleInterval: Duration = .seconds(1)
    static let networkPrefixes = ["en"]  // 统计所有匹配前缀的接口
}

// MARK: - 数据模型与速率计算


struct SystemMetrics: Sendable {
    var cpuTotal: Double?
    var cpuUser: Double?
    var cpuSystem: Double?

    var memPercent: Double?
    var memUsedGiB: Double?
    var memTotalGiB: Double?

    var diskReadBytesPerSec: Double?
    var diskWriteBytesPerSec: Double?

    var netUploadBytesPerSec: Double?
    var netDownloadBytesPerSec: Double?
}

private struct ByteCounts: Sendable {
    let input: UInt64   // 读取或下载
    let output: UInt64  // 写入或上传
}

private struct RateTracker<Key: Hashable & Sendable>: Sendable {
    private var previous: (counts: [Key: ByteCounts], time: TimeInterval)?

    mutating func update(_ current: [Key: ByteCounts]?,
                         at now: TimeInterval) -> (input: Double, output: Double)? {
        guard let current else {
            previous = nil
            return nil
        }
        // 每次成功读取都替换基准，包括首次采集、设备变化或计数器回退。
        defer { previous = (current, now) }
        guard let old = previous, now > old.time else { return nil }
        var input = 0.0
        var output = 0.0
        var matched = false
        for (key, value) in current {
            guard let prior = old.counts[key],
                  value.input >= prior.input, value.output >= prior.output else { continue }
            input += Double(value.input - prior.input)
            output += Double(value.output - prior.output)
            matched = true
        }
        guard matched else { return nil }
        let elapsed = now - old.time
        return (input / elapsed, output / elapsed)
    }
}

// MARK: - 系统指标采集

actor MetricsCollector {
    private struct CoreTicks {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32
    }

    private var prevCPUTicks: [CoreTicks]?
    private var diskRates = RateTracker<UInt64>()
    private var networkRates = RateTracker<String>()

    // 任务端口在进程内共享。每个采集器持有一个 host 发送权，析构时释放。
    private static let taskPort = task_self_trap()
    private let hostPort = mach_host_self()

    deinit {
        _ = mach_port_deallocate(Self.taskPort, hostPort)
    }

    func sample() -> SystemMetrics {
        var m = SystemMetrics()

        // 1. CPU：按核心做 UInt32 环绕减法；采集失败直接清空基准
        if let currCPU = readCPUTicks() {
            if let prevCPU = prevCPUTicks, prevCPU.count == currCPU.count {
                var dUser: UInt64 = 0
                var dSys: UInt64 = 0
                var dIdle: UInt64 = 0
                for i in 0..<currCPU.count {
                    dUser += UInt64(currCPU[i].user &- prevCPU[i].user)
                    dUser += UInt64(currCPU[i].nice &- prevCPU[i].nice)
                    dSys  += UInt64(currCPU[i].system &- prevCPU[i].system)
                    dIdle += UInt64(currCPU[i].idle &- prevCPU[i].idle)
                }
                let dTotal = Double(dUser + dSys + dIdle)
                if dTotal > 0 {
                    let userPct = (Double(dUser) / dTotal) * 100.0
                    let sysPct = (Double(dSys) / dTotal) * 100.0
                    m.cpuUser = userPct
                    m.cpuSystem = sysPct
                    m.cpuTotal = userPct + sysPct
                }
            }
            prevCPUTicks = currCPU
        } else {
            prevCPUTicks = nil
        }

        // 2. Memory：瞬时值 (App + Wired + Compressed)
        if let mem = readMemory() {
            m.memUsedGiB = mem.usedGiB
            m.memTotalGiB = mem.totalGiB
            m.memPercent = mem.totalGiB > 0 ? (mem.usedGiB / mem.totalGiB) * 100.0 : 0
        }

        let disk = readDiskBytesByDevice()
        let io = diskRates.update(disk, at: ProcessInfo.processInfo.systemUptime)
        m.diskReadBytesPerSec = io?.input
        m.diskWriteBytesPerSec = io?.output

        let network = readNetworkBytes64()
        let traffic = networkRates.update(network, at: ProcessInfo.processInfo.systemUptime)
        m.netUploadBytesPerSec = traffic?.output
        m.netDownloadBytesPerSec = traffic?.input

        return m
    }

    private func readCPUTicks() -> [CoreTicks]? {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCpuInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer {
            let size = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(Self.taskPort, vm_address_t(bitPattern: info), size)

        }

        guard numCPUs > 0, Int(numCpuInfo) >= Int(numCPUs) * Int(CPU_STATE_MAX) else { return nil }
        var result: [CoreTicks] = []
        result.reserveCapacity(Int(numCPUs))
        for i in 0..<Int(numCPUs) {
            let base = i * Int(CPU_STATE_MAX)
            result.append(CoreTicks(
                user:   UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                idle:   UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                nice:   UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
            ))
        }
        return result
    }

    private func readMemory() -> (usedGiB: Double, totalGiB: Double)? {
        let totalBytes = ProcessInfo.processInfo.physicalMemory
        let host = hostPort

        // 使用 host_page_size 替代全局 var vm_kernel_page_size
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }

        var vmStat = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStat) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let appPages = vmStat.internal_page_count > vmStat.purgeable_count
            ? (vmStat.internal_page_count - vmStat.purgeable_count)
            : 0
        let usedPages = UInt64(appPages) + UInt64(vmStat.wire_count) + UInt64(vmStat.compressor_page_count)
        let usedBytes = usedPages * UInt64(pageSize)

        let gib = 1_073_741_824.0
        return (Double(usedBytes) / gib, Double(totalBytes) / gib)
    }

    /// 仅读取每个 IOBlockStorageDriver 的 Statistics 属性，按 EntryID 建表
    private func readDiskBytesByDevice() -> [UInt64: ByteCounts]? {
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IOBlockStorageDriver")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var result: [UInt64: ByteCounts] = [:]
        let statsKey = "Statistics" as CFString

        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }

            var entryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS else { continue }

            guard let propRef = IORegistryEntryCreateCFProperty(entry, statsKey, nil, 0),
                  let stats = propRef.takeRetainedValue() as? [String: Any] else {
                continue
            }

            // 缺字段时跳过该设备，避免把零写入基准，导致恢复后出现速率尖峰。
            guard let read = stats["Bytes (Read)"] as? NSNumber,
                  let write = stats["Bytes (Write)"] as? NSNumber else { continue }
            result[entryID] = ByteCounts(input: read.uint64Value, output: write.uint64Value)
        }
        return result
    }

    /// 通过 sysctl NET_RT_IFLIST2 读取 64 位网卡计数器 (if_data64)
    private func readNetworkBytes64() -> [String: ByteCounts]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0) == 0, len > 0 else {
            return nil
        }

        len += 1024
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, UInt32(mib.count), &buf, &len, nil, 0) == 0 else {
            return nil
        }

        var result: [String: ByteCounts] = [:]
        return buf.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) -> [String: ByteCounts]? in
            guard let base = rawBuf.baseAddress, len <= rawBuf.count else { return nil }
            var offset = 0
            let hdr2Size = MemoryLayout<if_msghdr2>.size
            // 路由消息共用长度、版本和类型这 4 字节，其余布局因消息类型而异。
            while offset < len {
                guard len - offset >= 4 else { return nil }
                let message = base.advanced(by: offset)
                let msgLen = Int(message.loadUnaligned(as: UInt16.self))
                guard msgLen >= 4, msgLen <= len - offset else { return nil }

                if Int32(rawBuf[offset + 3]) == RTM_IFINFO2 {
                    guard msgLen >= hdr2Size else { return nil }
                    var hdr2 = if_msghdr2()
                    memcpy(&hdr2, message, hdr2Size)
                    var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(hdr2.ifm_index), &nameBuf) != nil {
                        let name = String(decoding: nameBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if Config.networkPrefixes.contains(where: { name.hasPrefix($0) }) {
                            result[name] = ByteCounts(input: hdr2.ifm_data.ifi_ibytes,
                                                      output: hdr2.ifm_data.ifi_obytes)
                        }
                    }
                }
                offset += msgLen
            }
            return result
        }

    }
}

// MARK: - 展示文案与列宽样本

private enum MetricsFormatter {
    typealias Row = (title: String, primary: String, detail: String)

    static func rows(_ m: SystemMetrics) -> [Row] {
        func number(_ value: Double?) -> String {
            value.map { String(format: "%.1f", $0) } ?? "--.-"
        }
        func rate(_ value: Double?) -> String {
            value.map { formatRateIEC($0) } ?? "--"
        }
        return [
            ("CPU：", "\(number(m.cpuTotal))%",
             "user \(number(m.cpuUser))%, system \(number(m.cpuSystem))%"),
            ("Memory：", "\(number(m.memPercent))%",
             "used \(number(m.memUsedGiB))GiB, total \(number(m.memTotalGiB))GiB"),
            ("Disk：", "\(rate(m.diskReadBytesPerSec)) read",
             "\(rate(m.diskWriteBytesPerSec)) written"),
            ("Network：", "\(rate(m.netUploadBytesPerSec)) upload",
             "\(rate(m.netDownloadBytesPerSec)) download")
        ]
    }

    static var widthSamples: [Row] {
        let speed = 1023.9 * 1_048_576
        let memory = max(1024.0, Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
        return rows(SystemMetrics(cpuTotal: 100, cpuUser: 100, cpuSystem: 100,
                                  memPercent: 100, memUsedGiB: memory, memTotalGiB: memory,
                                  diskReadBytesPerSec: speed, diskWriteBytesPerSec: speed,
                                  netUploadBytesPerSec: speed, netDownloadBytesPerSec: speed))
            + rows(SystemMetrics())
    }

    /// 统一使用 1024 进制 IEC 单位
    private static func formatRateIEC(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_073_741_824 {
            return String(format: "%.1fGiB/s", bytesPerSec / 1_073_741_824)
        } else if bytesPerSec >= 1_048_576 {
            return String(format: "%.1fMiB/s", bytesPerSec / 1_048_576)
        } else if bytesPerSec >= 1_024 {
            return String(format: "%.1fKiB/s", bytesPerSec / 1_024)
        } else {
            return String(format: "%.0fB/s", bytesPerSec)
        }
    }
}

// MARK: - 悬浮监控窗口 (@MainActor 隔离)

@MainActor
private final class MonitorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class PanelView: NSView {
    var startDrag: ((NSEvent) -> Void)?

    // 让文字、网格和留白都能拖动，按钮单独处理点击。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is NSButton { return hit }
            view = current.superview
        }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { startDrag?(event) }
}

@MainActor
private final class PanelButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class MonitorWindowController: NSWindowController, NSWindowDelegate {

    private var pollingTask: Task<Void, Never>?
    private var sessionToken: UInt64 = 0
    private var isPinned = false

    private let glassView = NSGlassEffectView()
    private var dragTask: Task<Void, Never>?
    private let bgView = PanelView()
    private let pinButton = PanelButton()
    private var fields: [(primary: NSTextField, detail: NSTextField)] = []

    init() {
        let win = MonitorWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 146),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.title = Config.appName
        win.isReleasedWhenClosed = false
        win.level = .normal
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        super.init(window: win)
        win.delegate = self
        setupUI(in: win)
        observeSystemEvents()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI(in window: NSWindow) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovable = true
        window.isMovableByWindowBackground = false
        glassView.style = .regular
        glassView.cornerRadius = 14
        window.contentView = glassView
        bgView.startDrag = { [weak self] event in self?.beginDrag(event) }

        let monoFont = NSFont.monospacedDigitSystemFont(ofSize: Config.panelFontSize, weight: .regular)
        let labelFont = NSFont.systemFont(ofSize: Config.panelFontSize, weight: .medium)

        func measureMaxWidth(_ samples: [String], font: NSFont) -> CGFloat {
            let maxW = samples.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            return ceil(maxW) + 4
        }

        // 按最大预期文案一次性测量列宽，固定窗口尺寸，杜绝运行期抖动
        let samples = MetricsFormatter.widthSamples
        let col0Width = measureMaxWidth(samples.map { $0.title }, font: labelFont)
        let col1Width = measureMaxWidth(samples.map { $0.primary }, font: monoFont)
        let col2Width = measureMaxWidth(samples.map { $0.detail }, font: monoFont)

        func makeLabel(_ text: String, align: NSTextAlignment = .left, font: NSFont) -> NSTextField {
            let tf = NSTextField(labelWithString: text)
            tf.font = font
            tf.alignment = align
            tf.textColor = .labelColor
            return tf
        }

        var rows: [[NSView]] = []
        for row in MetricsFormatter.rows(SystemMetrics()) {
            let title = makeLabel(row.title, align: .right, font: labelFont)
            let primary = makeLabel(row.primary, font: monoFont)
            let detail = makeLabel(row.detail, font: monoFont)
            primary.lineBreakMode = .byClipping
            detail.lineBreakMode = .byClipping
            fields.append((primary, detail))
            rows.append([title, primary, detail])
        }

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 6
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = col0Width
        grid.column(at: 1).width = col1Width
        grid.column(at: 2).width = col2Width

        let closeButton = PanelButton()
        let activityButton = PanelButton()
        func configure(_ button: NSButton, _ symbol: String, _ label: String, _ action: Selector) {
            button.title = ""
            button.isBordered = false
            button.imagePosition = .imageOnly
            let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.image = image?.withSymbolConfiguration(config) ?? image
            button.contentTintColor = .labelColor
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.target = self
            button.action = action
            button.translatesAutoresizingMaskIntoConstraints = false
            bgView.addSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28),
                button.heightAnchor.constraint(equalToConstant: 28),
                button.trailingAnchor.constraint(equalTo: bgView.trailingAnchor, constant: -8)
            ])
        }
        bgView.addSubview(grid)
        configure(closeButton, "xmark", "关闭监控窗口", #selector(closePanel))
        configure(pinButton, "pin.slash", "固定并置顶窗口", #selector(togglePin))
        configure(activityButton, "waveform.path.ecg", "打开活动监视器", #selector(openActivityMonitor))
        updatePinButton()

        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: bgView.topAnchor, constant: 10),
            grid.bottomAnchor.constraint(equalTo: bgView.bottomAnchor, constant: -10),
            grid.leadingAnchor.constraint(equalTo: bgView.leadingAnchor, constant: 12),
            grid.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -8),
            closeButton.topAnchor.constraint(equalTo: bgView.topAnchor, constant: 6),
            pinButton.centerYAnchor.constraint(equalTo: bgView.centerYAnchor),
            activityButton.bottomAnchor.constraint(equalTo: bgView.bottomAnchor, constant: -6),
            closeButton.bottomAnchor.constraint(lessThanOrEqualTo: pinButton.topAnchor),
            pinButton.bottomAnchor.constraint(lessThanOrEqualTo: activityButton.topAnchor)
        ])
        window.setContentSize(bgView.fittingSize)
        bgView.frame = glassView.bounds
        bgView.autoresizingMask = [.width, .height]
        glassView.contentView = bgView
        glassView.layoutSubtreeIfNeeded()
    }

    @objc private func closePanel() {
        window?.close()
    }

    // AppKit 的原生拖动会立即返回，且不保证发送 mouseUp。
    // 仅拖动期间检查主键，松开后一次性收回目标屏幕，避免阻挡跨屏。
    private func beginDrag(_ event: NSEvent) {
        guard !isPinned, let win = window else { return }
        stopDragging()
        win.performDrag(with: event)
        dragTask = Task { [weak self] in
            while (NSEvent.pressedMouseButtons & 1) != 0 {
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return }
            }
            guard !Task.isCancelled, let self, let win = self.window, win.isVisible else { return }
            let location = NSEvent.mouseLocation
            let target = NSScreen.screens.first { $0.frame.contains(location) }
            self.keepVisible(win, on: target)
            self.dragTask = nil
        }
    }

    private func keepVisible(_ win: NSWindow, on target: NSScreen? = nil, origin: NSPoint? = nil) {
        guard let screen = target ?? win.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let frame = win.frame
        let pos = origin ?? frame.origin
        let x = max(area.minX, min(pos.x, area.maxX - frame.width))
        // visibleFrame 会整条扣除底部 Dock。允许使用两侧空位，顶部仍避开菜单栏。
        let y = min(area.maxY - frame.height, max(pos.y, screen.frame.minY))
        let adjusted = NSPoint(x: x, y: y)
        if adjusted != frame.origin { win.setFrameOrigin(adjusted) }
    }

    @objc private func screensChanged(_ notification: Notification) {
        guard dragTask == nil, let win = window, win.isVisible else { return }
        keepVisible(win)
    }

    private func observeSystemEvents() {
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(handleWillSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleDidWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func handleWillSleep(_ notification: Notification) {
        stopDragging()
        stopSampling()
    }

    @objc private func handleDidWake(_ notification: Notification) {
        guard let win = window, win.isVisible else { return }
        keepVisible(win)
        resetPlaceholders()
        startSampling()
    }

    func toggleWindow(relativeTo statusButton: NSStatusBarButton?) {
        guard let win = window else { return }
        if win.isVisible {
            win.close()
        } else {
            resetPlaceholders()
            if !isPinned, let btn = statusButton, let btnWin = btn.window {
                positionWindow(win, below: btn, in: btnWin)
            } else if !isPinned, let screen = NSScreen.main {
                let area = screen.visibleFrame
                let origin = NSPoint(x: area.maxX - win.frame.width - 12,
                                     y: area.maxY - win.frame.height - Config.panelGap)
                keepVisible(win, on: screen, origin: origin)
            } else {
                keepVisible(win)
            }
            NSApp.activate()
            win.makeKeyAndOrderFront(nil)
            // 首次展示时让窗口接收焦点，仍允许用 Tab 进入按钮。
            win.makeFirstResponder(nil)
            startSampling()
        }
    }

    /// 定位到菜单栏图标下方，并按屏幕可见区域钳制边界
    private func positionWindow(_ win: NSWindow, below btn: NSStatusBarButton, in btnWin: NSWindow) {
        let btnRect = btnWin.convertToScreen(btn.convert(btn.bounds, to: nil))
        let pos = NSPoint(x: btnRect.midX - win.frame.width / 2, y: btnRect.minY - win.frame.height - Config.panelGap)
        keepVisible(win, on: btnWin.screen, origin: pos)
    }

    private func updatePinButton() {
        let action = isPinned ? "取消置顶并允许拖动" : "固定并置顶窗口"
        let symbol = isPinned ? "pin.fill" : "pin.slash"
        let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)
        pinButton.image = image?.withSymbolConfiguration(config) ?? image
        pinButton.contentTintColor = isPinned ? .controlAccentColor : .labelColor
        pinButton.toolTip = action
        pinButton.setAccessibilityLabel(action)
    }

    @objc private func togglePin() {
        guard let win = window else { return }
        isPinned.toggle()

        // 切换时不改变窗口尺寸、样式或屏幕内的坐标。
        keepVisible(win)
        win.level = isPinned ? .floating : .normal
        win.isMovable = !isPinned
        updatePinButton()
    }

    @objc private func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func startSampling() {
        stopSampling()
        let currentToken = sessionToken

        // 每轮独享采集基准，关闭后仍在执行的旧采样不会污染新窗口。
        pollingTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let collector = MetricsCollector()
            while !Task.isCancelled {
                let metrics = await collector.sample()
                guard !Task.isCancelled, self?.sessionToken == currentToken else { return }
                self?.applyMetrics(metrics)

                do {
                    try await Task.sleep(for: max(Config.sampleInterval, .milliseconds(100)))
                } catch {
                    return
                }
            }
        }
    }

    private func stopDragging() {
        dragTask?.cancel()
        dragTask = nil
    }

    private func stopSampling() {
        sessionToken &+= 1
        pollingTask?.cancel()
        pollingTask = nil
    }

    func windowWillClose(_ notification: Notification) {
        stopDragging()
        stopSampling()
    }

    private func resetPlaceholders() {
        applyMetrics(SystemMetrics())
    }

    private func applyMetrics(_ m: SystemMetrics) {
        for (pair, row) in zip(fields, MetricsFormatter.rows(m)) {
            pair.primary.stringValue = row.primary
            pair.detail.stringValue = row.detail
        }
    }
}

// MARK: - 关于窗口

@MainActor
private enum AboutWindow {
    static func make() -> NSWindow {
        let area = NSScreen.main?.visibleFrame.size ?? NSSize(width: 800, height: 600)
        let width = min(max(Config.aboutWidth, 240), area.width * 0.9)
        let textWidth = width - 48
        let label = NSTextField(wrappingLabelWithString: Config.aboutText)
        label.font = .systemFont(ofSize: Config.aboutFontSize)
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = textWidth
        let textHeight = ceil(label.intrinsicContentSize.height) + 4
        let height = min(max(128, textHeight + 48), floor(area.height * 0.8))
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let about = NSWindow(contentRect: rect, styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
        about.title = "About " + Config.appName
        let scroll = NSScrollView(frame: rect)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = textHeight + 48 > height
        scroll.autohidesScrollers = true
        // 用翻转坐标让长文从第一行开始显示。
        let document = AboutDocument(frame: NSRect(x: 0, y: 0, width: scroll.contentSize.width,
                                                   height: max(height, textHeight + 48)))
        label.frame = NSRect(x: (document.bounds.width - textWidth) / 2,
                             y: (document.bounds.height - textHeight) / 2,
                             width: textWidth, height: textHeight)
        document.addSubview(label)
        scroll.documentView = document
        about.isReleasedWhenClosed = false
        about.contentView = scroll
        about.level = .floating
        about.center()
        return about
    }

    private final class AboutDocument: NSView {
        override var isFlipped: Bool { true }
    }
}

// MARK: - 菜单栏入口与 AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var windowController: MonitorWindowController!
    private var statusMenu: NSMenu!
    private lazy var aboutWindow = AboutWindow.make()
    private var launchTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        windowController = MonitorWindowController()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: Config.statusSymbol, accessibilityDescription: Config.appName)
                ?? NSImage(systemSymbolName: "gauge", accessibilityDescription: Config.appName) {
                let config = NSImage.SymbolConfiguration(
                    pointSize: Config.statusIconSize,
                    weight: .medium
                )
                let icon = img.withSymbolConfiguration(config) ?? img
                icon.isTemplate = true
                button.image = icon
            } else {
                button.title = "MS"
                button.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
            }
            button.target = self
            button.action = #selector(handleStatusClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        statusMenu = NSMenu()
        statusMenu.addItem(withTitle: "About", action: #selector(showAbout), keyEquivalent: "").target = self
        statusMenu.addItem(NSMenuItem.separator())
        statusMenu.addItem(withTitle: "Exit", action: #selector(quitApp), keyEquivalent: "q").target = self

        guard Config.showOnLaunch else { return }
        launchTask = Task { [weak self] in
            // 等待状态栏窗口有可信的屏幕坐标。手动点击优先。
            for _ in 0..<40 {
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
                guard let self, !Task.isCancelled,
                      self.windowController.window?.isVisible != true else { return }
                if let button = self.statusItem.button, let host = button.window,
                   let screen = host.screen, !button.bounds.isEmpty {
                    let rect = host.convertToScreen(button.convert(button.bounds, to: nil))
                    if rect.intersects(screen.frame), rect.midY > screen.frame.midY {
                        self.windowController.toggleWindow(relativeTo: button)
                        return
                    }
                }
            }
            guard let self, !Task.isCancelled,
                  self.windowController.window?.isVisible != true else { return }
            self.windowController.toggleWindow(relativeTo: nil)
        }
    }

    @objc private func showAbout() {
        NSApp.activate()
        aboutWindow.makeKeyAndOrderFront(nil)
        aboutWindow.makeFirstResponder(nil)
    }

    @objc private func handleStatusClick() {
        launchTask?.cancel()
        launchTask = nil
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            windowController.toggleWindow(relativeTo: statusItem.button)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
