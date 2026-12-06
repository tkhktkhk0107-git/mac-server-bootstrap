import AppKit
import SwiftUI
import IOKit
import Darwin

// MARK: - Private IOHID temperature API (Apple Silicon, no root needed)

typealias IOHIDEventSystemClientRef = OpaquePointer
typealias IOHIDServiceClientRef = OpaquePointer
typealias IOHIDEventRef = OpaquePointer

@_silgen_name("IOHIDEventSystemClientCreate")
func IOHIDEventSystemClientCreate(_ allocator: CFAllocator?) -> IOHIDEventSystemClientRef?
@_silgen_name("IOHIDEventSystemClientSetMatching")
func IOHIDEventSystemClientSetMatching(_ client: IOHIDEventSystemClientRef, _ match: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
func IOHIDEventSystemClientCopyServices(_ client: IOHIDEventSystemClientRef) -> CFArray?
@_silgen_name("IOHIDServiceClientCopyProperty")
func IOHIDServiceClientCopyProperty(_ service: IOHIDServiceClientRef, _ key: CFString) -> CFTypeRef?
@_silgen_name("IOHIDServiceClientCopyEvent")
func IOHIDServiceClientCopyEvent(_ service: IOHIDServiceClientRef, _ type: Int64, _ a: Int32, _ b: Int64) -> IOHIDEventRef?
@_silgen_name("IOHIDEventGetFloatValue")
func IOHIDEventGetFloatValue(_ event: IOHIDEventRef, _ field: Int32) -> Double

final class TempReader {
    private let client: IOHIDEventSystemClientRef?
    init() {
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)
        if let c = client {
            let match = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary
            _ = IOHIDEventSystemClientSetMatching(c, match)
        }
    }
    /// Returns (cpuAvg, gpuAvg, max) in °C
    func read() -> (cpu: Double?, gpu: Double?, max: Double?) {
        guard let c = client, let arr = IOHIDEventSystemClientCopyServices(c) else { return (nil, nil, nil) }
        var cpu: [Double] = [], gpu: [Double] = [], all: [Double] = []
        let n = CFArrayGetCount(arr)
        for i in 0..<n {
            let svc = OpaquePointer(CFArrayGetValueAtIndex(arr, i)!)
            guard let nameRef = IOHIDServiceClientCopyProperty(svc, "Product" as CFString),
                  let name = nameRef as? String,
                  let ev = IOHIDServiceClientCopyEvent(svc, 15, 0, 0) else { continue }
            let t = IOHIDEventGetFloatValue(ev, 15 << 16)
            guard t > 5, t < 130 else { continue }
            all.append(t)
            let l = name.lowercased()
            if l.contains("gpu") { gpu.append(t) }
            else if l.contains("tdie") || l.contains("pacc") || l.contains("eacc") || l.contains("cpu") || l.contains("soc") { cpu.append(t) }
        }
        func avg(_ a: [Double]) -> Double? { a.isEmpty ? nil : a.reduce(0, +) / Double(a.count) }
        return (avg(cpu) ?? avg(all), avg(gpu), all.max())
    }
}

// MARK: - CPU

final class CPUReader {
    private var prev: [UInt32] = []
    func read() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info = info else { return 0 }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        let cur = (0..<Int(infoCount)).map { UInt32(bitPattern: info[$0]) }
        defer { prev = cur }
        guard prev.count == cur.count else { return 0 }
        var used: UInt64 = 0, total: UInt64 = 0
        for c in 0..<Int(count) {
            let b = c * Int(CPU_STATE_MAX)
            let d = (0..<Int(CPU_STATE_MAX)).map { UInt64(cur[b + $0] &- prev[b + $0]) }
            used += d[Int(CPU_STATE_USER)] + d[Int(CPU_STATE_SYSTEM)] + d[Int(CPU_STATE_NICE)]
            total += d.reduce(0, +)
        }
        return total == 0 ? 0 : Double(used) / Double(total) * 100
    }
}

// MARK: - GPU (IOAccelerator PerformanceStatistics)

func readGPU() -> (util: Double?, memBytes: Double?) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return (nil, nil) }
    defer { IOObjectRelease(iter) }
    var util: Double?, mem: Double?
    var e = IOIteratorNext(iter)
    while e != 0 {
        if let p = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
            if let u = p["Device Utilization %"] as? NSNumber { util = u.doubleValue }
            if let m = p["In use system memory"] as? NSNumber { mem = m.doubleValue }
        }
        IOObjectRelease(e)
        e = IOIteratorNext(iter)
    }
    return (util, mem)
}

// MARK: - Memory

func readMemory() -> (used: Double, total: Double) {
    let total = Double(ProcessInfo.processInfo.physicalMemory)
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let r = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
    }
    guard r == KERN_SUCCESS else { return (0, total) }
    let page = Double(vm_kernel_page_size)
    let used = (Double(stats.internal_page_count) - Double(stats.purgeable_count) + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
    return (used, total)
}

// MARK: - Processes

struct AppProc: Identifiable {
    let id: String
    let label: String
    let cpu: Double
    let rssBytes: Double
    let count: Int
    let isLLM: Bool
}

/// Apps we care about: (label, match on command, is LLM runtime)
let watched: [(String, (String) -> Bool, Bool)] = [
    ("oMLX server", { $0.contains("omlx") }, true),
    ("Ollama", { $0.contains("ollama") }, true),
    ("LM Studio", { $0.contains("lm studio") || $0.contains("lmstudio") || $0.contains("lms ") }, true),
    ("llama.cpp", { $0.contains("llama-server") || $0.contains("llama-cli") }, true),
    ("MLX (python)", { $0.contains("mlx_lm") || $0.contains("mlx-lm") }, true),
    ("vLLM", { $0.contains("vllm") }, true),
    ("Claude Code", { $0.hasSuffix("/claude") || $0 == "claude" || $0.hasPrefix("claude ") }, false),
    ("Claude", { $0.contains("/claude.app/") }, false),
    ("Codex", { $0.contains("codex") }, false),
    ("OpenCode", { $0.contains("opencode") }, false),
    ("Streamlit", { $0.contains("streamlit") }, false),
]

func readProcesses() -> [AppProc] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-axo", "pcpu=,rss=,args="]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let out = String(data: data, encoding: .utf8) else { return [] }
    var agg: [String: (Double, Double, Int, Bool)] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let cpu = Double(parts[0]), let rss = Double(parts[1]) else { continue }
        let cmd = String(parts[2]).lowercased()
        if cmd.contains("healthmonitor") { continue }
        for (label, match, llm) in watched where match(cmd) {
            let cur = agg[label] ?? (0, 0, 0, llm)
            agg[label] = (cur.0 + cpu, cur.1 + rss * 1024, cur.2 + 1, llm)
            break
        }
    }
    return agg.map { AppProc(id: $0.key, label: $0.key, cpu: $0.value.0, rssBytes: $0.value.1, count: $0.value.2, isLLM: $0.value.3) }
        .sorted { ($0.isLLM ? 0 : 1, -$0.cpu) < ($1.isLLM ? 0 : 1, -$1.cpu) }
}

// MARK: - LLM servers (unauthenticated endpoints only)

struct LLMModel: Identifiable {
    let id = UUID()
    let server: String
    let name: String
    let memBytes: Double?
    let status: String
}

func fetchJSON(_ url: String, timeout: TimeInterval = 1.0) async -> Any? {
    guard let u = URL(string: url) else { return nil }
    var req = URLRequest(url: u)
    req.timeoutInterval = timeout
    guard let (d, r) = try? await URLSession.shared.data(for: req),
          (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? JSONSerialization.jsonObject(with: d)
}

func readLLMs() async -> [LLMModel] {
    var out: [LLMModel] = []
    // oMLX (default :8000) — /health is public
    if let j = await fetchJSON("http://127.0.0.1:8000/health") as? [String: Any], j["engine_pool"] != nil {
        let pool = j["engine_pool"] as? [String: Any] ?? [:]
        let loaded = (pool["loaded_count"] as? Int) ?? 0
        out.append(LLMModel(server: "oMLX :8000",
                            name: (j["default_model"] as? String) ?? "—",
                            memBytes: (pool["current_model_memory"] as? NSNumber)?.doubleValue,
                            status: loaded > 0 ? "loaded (\(loaded))" : ((j["status"] as? String) ?? "idle")))
    }
    // Ollama :11434 — running models
    if let j = await fetchJSON("http://127.0.0.1:11434/api/ps") as? [String: Any] {
        let models = j["models"] as? [[String: Any]] ?? []
        if models.isEmpty { out.append(LLMModel(server: "Ollama", name: "no model loaded", memBytes: nil, status: "idle")) }
        for m in models {
            out.append(LLMModel(server: "Ollama", name: (m["name"] as? String) ?? "?",
                                memBytes: (m["size"] as? NSNumber)?.doubleValue, status: "loaded"))
        }
    }
    // LM Studio :1234
    if let j = await fetchJSON("http://127.0.0.1:1234/api/v0/models") as? [String: Any] {
        for m in (j["data"] as? [[String: Any]] ?? []) where (m["state"] as? String) == "loaded" {
            out.append(LLMModel(server: "LM Studio", name: (m["id"] as? String) ?? "?", memBytes: nil, status: "loaded"))
        }
    }
    return out
}

// MARK: - Model

@MainActor
final class Monitor: ObservableObject {
    @Published var cpu: Double = 0
    @Published var gpu: Double?
    @Published var gpuMem: Double?
    @Published var cpuTemp: Double?
    @Published var gpuTemp: Double?
    @Published var maxTemp: Double?
    @Published var memUsed: Double = 0
    @Published var memTotal: Double = 1
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    @Published var apps: [AppProc] = []
    @Published var llms: [LLMModel] = []
    @Published var cpuHist: [Double] = []
    @Published var gpuHist: [Double] = []
    var onUpdate: (() -> Void)?

    private let cpuR = CPUReader()
    private let tempR = TempReader()
    private var timer: Timer?
    private var tick = 0

    init() {
        _ = cpuR.read()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        cpu = cpuR.read()
        let g = readGPU(); gpu = g.util; gpuMem = g.memBytes
        let t = tempR.read(); cpuTemp = t.cpu; gpuTemp = t.gpu; maxTemp = t.max
        let m = readMemory(); memUsed = m.used; memTotal = m.total
        thermal = ProcessInfo.processInfo.thermalState
        cpuHist = Array((cpuHist + [cpu]).suffix(60))
        gpuHist = Array((gpuHist + [gpu ?? 0]).suffix(60))
        DispatchQueue.global(qos: .utility).async {
            let a = readProcesses()
            DispatchQueue.main.async { self.apps = a }
        }
        if tick % 2 == 0 { Task { self.llms = await readLLMs() } }
        tick += 1
        onUpdate?()
    }
}

// MARK: - UI (Claude-flavored, Apple-clean)

func fmtBytes(_ b: Double) -> String {
    let gb = b / 1_073_741_824
    return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", b / 1_048_576)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { ap in
            let h = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(red: CGFloat((h >> 16) & 0xff) / 255, green: CGFloat((h >> 8) & 0xff) / 255, blue: CGFloat(h & 0xff) / 255, alpha: 1)
        })
    }
}

enum Theme {
    static let clay   = Color(hex: 0xD97757)          // Claude coral
    static let sage   = Color(hex: 0x7FA37A)
    static let sky    = Color(hex: 0x6A9BCC)
    static let honey  = Color(hex: 0xE3A857)
    static let rose   = Color(hex: 0xD9625A)
    static let bg     = Color.dyn(0xFAF9F5, 0x262624)  // cream / warm charcoal
    static let card   = Color.dyn(0xFFFFFF, 0x30302E)
    static let ink    = Color.dyn(0x1F1E1D, 0xF5F4EE)
    static let muted  = Color.dyn(0x87867F, 0x9C9A92)
    static let line   = Color.dyn(0xECE9E0, 0x3A3936)
}

/// calm → warm → hot
func levelColor(_ v: Double, warn: Double, crit: Double) -> Color {
    v >= crit ? Theme.rose : v >= warn ? Theme.honey : Theme.sage
}

struct Sparkline: View {
    let values: [Double]
    let color: Color
    var body: some View {
        GeometryReader { geo in
            let pts = values.enumerated().map { i, v in
                CGPoint(x: geo.size.width * CGFloat(i) / 59,
                        y: geo.size.height * (1 - CGFloat(min(max(v, 0), 100)) / 100))
            }
            ZStack {
                Path { p in
                    guard let f = pts.first, let l = pts.last else { return }
                    p.move(to: CGPoint(x: f.x, y: geo.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: l.x, y: geo.size.height))
                }.fill(LinearGradient(colors: [color.opacity(0.25), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: f); pts.dropFirst().forEach { p.addLine(to: $0) }
                }.stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

struct Ring: View {
    let fraction: Double
    let color: Color
    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.15), lineWidth: 6)
            Circle().trim(from: 0, to: min(max(fraction, 0.001), 1))
                .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.spring(response: 0.6, dampingFraction: 0.8), value: fraction)
        }
    }
}

struct MetricCard: View {
    let emoji: String
    let title: String
    let value: Double?
    let unit: String
    let fraction: Double
    let sub: String?
    let hist: [Double]?
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    Ring(fraction: fraction, color: color).frame(width: 34, height: 34)
                    Text(emoji).font(.system(size: 13))
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(Theme.muted)
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(value.map { String(format: "%.0f", $0) } ?? "—")
                            .font(.system(size: 19, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(Theme.ink)
                            .contentTransition(.numericText())
                        Text(unit).font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
            }
            if let hist {
                Sparkline(values: hist, color: color).frame(height: 18)
            }
            if let sub {
                Text(sub).font(.system(size: 9.5, design: .rounded)).foregroundStyle(Theme.muted).lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
    }
}

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.system(size: 9, weight: .semibold, design: .rounded))
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.15))).foregroundStyle(color)
    }
}

struct DashboardView: View {
    @ObservedObject var m: Monitor
    @State private var spin = false

    var mood: (String, String) {
        let hot = max(m.cpu, m.gpu ?? 0)
        let temp = m.maxTemp ?? 0
        if temp >= 95 || hot >= 90 { return ("🥵", "열일 중이에요") }
        if temp >= 80 || hot >= 60 { return ("😤", "조금 바빠요") }
        return ("😌", "쾌적해요")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Text("✳︎").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.clay)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(.linear(duration: 12).repeatForever(autoreverses: false), value: spin)
                    .onAppear { spin = true }
                VStack(alignment: .leading, spacing: 0) {
                    Text("Health").font(.system(size: 15, weight: .bold, design: .serif)).foregroundStyle(Theme.ink)
                    Text("\(mood.0) \(mood.1)").font(.system(size: 10, design: .rounded)).foregroundStyle(Theme.muted)
                }
                Spacer()
                thermalPill
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                MetricCard(emoji: "🧠", title: "CPU", value: m.cpu, unit: "%", fraction: m.cpu / 100,
                           sub: m.cpuTemp.map { String(format: "🌡 SoC %.0f°C", $0) },
                           hist: m.cpuHist, color: Theme.clay)
                MetricCard(emoji: "🎨", title: "GPU", value: m.gpu, unit: "%", fraction: (m.gpu ?? 0) / 100,
                           sub: m.gpuTemp.map { String(format: "🌡 %.0f°C", $0) } ?? m.gpuMem.map { "VRAM " + fmtBytes($0) },
                           hist: m.gpuHist, color: Theme.sky)
                MetricCard(emoji: "🫧", title: "Memory", value: m.memUsed / m.memTotal * 100, unit: "%",
                           fraction: m.memUsed / m.memTotal,
                           sub: "\(fmtBytes(m.memUsed)) / \(fmtBytes(m.memTotal))", hist: nil,
                           color: levelColor(m.memUsed / m.memTotal * 100, warn: 75, crit: 90))
                MetricCard(emoji: "🔥", title: "Temp", value: m.maxTemp, unit: "°C",
                           fraction: (m.maxTemp ?? 0) / 110, sub: "최고 센서 온도", hist: nil,
                           color: levelColor(m.maxTemp ?? 0, warn: 80, crit: 95))
            }

            section("모델", icon: "sparkles") {
                if m.llms.isEmpty {
                    empty("실행 중인 로컬 LLM이 없어요")
                }
                ForEach(m.llms) { l in
                    let on = l.status.hasPrefix("loaded")
                    HStack(spacing: 8) {
                        ZStack {
                            Circle().fill((on ? Theme.clay : Theme.muted).opacity(0.15)).frame(width: 26, height: 26)
                            Text(on ? "🤖" : "💤").font(.system(size: 13))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(l.name).font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                            Text(l.server).font(.system(size: 9.5, design: .rounded)).foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 2) {
                            Pill(text: on ? "Loaded" : "Idle", color: on ? Theme.sage : Theme.muted)
                            if let b = l.memBytes {
                                Text(fmtBytes(b)).font(.system(size: 9.5, design: .rounded)).monospacedDigit().foregroundStyle(Theme.muted)
                            }
                        }
                    }
                }
            }

            section("사용 중인 앱", icon: "square.grid.2x2") {
                if m.apps.isEmpty { empty("감시 중인 앱이 없어요") }
                ForEach(m.apps) { a in
                    HStack(spacing: 8) {
                        Text(a.isLLM ? "🧪" : "💻").font(.system(size: 11)).frame(width: 16)
                        Text(a.label).font(.system(size: 11, design: .rounded)).foregroundStyle(Theme.ink).lineLimit(1)
                        if a.count > 1 {
                            Text("×\(a.count)").font(.system(size: 9, design: .rounded)).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Text(String(format: "%.0f%%", a.cpu)).font(.system(size: 10, weight: .medium, design: .rounded)).monospacedDigit()
                            .foregroundStyle(levelColor(a.cpu, warn: 50, crit: 150)).frame(width: 38, alignment: .trailing)
                        Text(fmtBytes(a.rssBytes)).font(.system(size: 10, design: .rounded)).monospacedDigit()
                            .foregroundStyle(Theme.muted).frame(width: 54, alignment: .trailing)
                    }
                }
            }

            HStack {
                Text("2초마다 갱신").font(.system(size: 9, design: .rounded)).foregroundStyle(Theme.muted.opacity(0.8))
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Text("종료").font(.system(size: 10, weight: .medium, design: .rounded))
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Capsule().fill(Theme.clay.opacity(0.12))).foregroundStyle(Theme.clay)
                }.buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 310)
        .background(Theme.bg)
    }

    @ViewBuilder
    func section<C: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon).font(.system(size: 10.5, weight: .semibold, design: .rounded)).foregroundStyle(Theme.muted)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
    }

    func empty(_ s: String) -> some View {
        Text(s).font(.system(size: 10.5, design: .rounded)).foregroundStyle(Theme.muted)
    }

    var thermalPill: some View {
        switch m.thermal {
        case .nominal: return Pill(text: "Cool", color: Theme.sage)
        case .fair: return Pill(text: "Warm", color: Theme.honey)
        case .serious: return Pill(text: "Hot", color: Theme.clay)
        case .critical: return Pill(text: "Critical", color: Theme.rose)
        @unknown default: return Pill(text: "?", color: Theme.muted)
        }
    }
}

// MARK: - App (menu bar)

final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    var panel: NSPanel!
    var monitor: Monitor!

    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated {
            monitor = Monitor()
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.target = self
            item.button?.action = #selector(toggle)
            item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)

            let host = NSHostingView(rootView: DashboardView(m: monitor))
            panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 310, height: 520),
                            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            panel.setFrameAutosaveName("HealthPanel")
            if !panel.setFrameUsingName("HealthPanel"), let scr = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(NSPoint(x: scr.maxX - panel.frame.width - 16, y: scr.maxY - 16))
            }
            panel.orderFrontRegardless()

            monitor.onUpdate = { [weak self] in self?.updateTitle() }
            updateTitle()
        }
    }

    @MainActor func updateTitle() {
        let c = String(format: "%.0f%%", monitor.cpu)
        let g = monitor.gpu.map { String(format: "%.0f%%", $0) } ?? "—"
        let t = monitor.maxTemp.map { String(format: "%.0f°", $0) } ?? ""
        item.button?.title = "✳︎ \(c) · \(g)  \(t)"
        if let host = panel?.contentView, panel.isVisible {
            let want = host.fittingSize
            if abs(want.height - panel.contentLayoutRect.height) > 1 {
                let top = panel.frame.maxY
                panel.setContentSize(want)
                panel.setFrameTopLeftPoint(NSPoint(x: panel.frame.minX, y: top))
            }
        }
    }

    @objc func toggle() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel.orderFrontRegardless(); return true
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
