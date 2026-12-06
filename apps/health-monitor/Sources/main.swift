import AppKit
import SwiftUI
import IOKit
import Darwin

// =============================================================================
// MARK: - Sensors: temperature (private IOHID API, Apple Silicon, no root)
// =============================================================================
// 센서 이름은 기종마다 다르다(M1~M3: "PMU tdie*", "GPU MTR Temp Sensor*" 등,
// M4: "PMU tdie*/tdev*"만 노출). 분류 규칙은 classify() 한 곳에 둔다.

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

enum SensorKind: String { case cpu = "CPU", gpu = "GPU", other = "기타" }

struct Sensor: Identifiable {
    var id: String { name }
    let name: String
    let celsius: Double
    let kind: SensorKind
}

struct TempSnapshot {
    var sensors: [Sensor] = []
    var cpuAvg: Double? { avg(sensors.filter { $0.kind == .cpu }) }
    var gpuAvg: Double? { avg(sensors.filter { $0.kind == .gpu }) }
    /// tcal 은 보정 기준값이라 최고 온도 계산에서 뺀다.
    var hottest: Sensor? { sensors.filter { !$0.name.lowercased().contains("tcal") }.max { $0.celsius < $1.celsius } }
    private func avg(_ s: [Sensor]) -> Double? { s.isEmpty ? nil : s.map(\.celsius).reduce(0, +) / Double(s.count) }
}

final class TempReader {
    private let client: IOHIDEventSystemClientRef?
    init() {
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)
        if let c = client {
            _ = IOHIDEventSystemClientSetMatching(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        }
    }

    static func classify(_ name: String) -> SensorKind {
        let l = name.lowercased()
        if l.contains("gpu") { return .gpu }
        if l.contains("tdie") || l.contains("pacc") || l.contains("eacc") || l.contains("cpu") || l.contains("soc") { return .cpu }
        return .other
    }

    func read() -> TempSnapshot {
        guard let c = client, let arr = IOHIDEventSystemClientCopyServices(c) else { return TempSnapshot() }
        // 같은 이름 센서가 여러 개면 최댓값으로 합친다.
        var byName: [String: Double] = [:]
        for i in 0..<CFArrayGetCount(arr) {
            let svc = OpaquePointer(CFArrayGetValueAtIndex(arr, i)!)
            guard let name = IOHIDServiceClientCopyProperty(svc, "Product" as CFString) as? String,
                  let ev = IOHIDServiceClientCopyEvent(svc, 15, 0, 0) else { continue }
            let t = IOHIDEventGetFloatValue(ev, 15 << 16)
            guard t > 5, t < 130 else { continue }   // 미보정/비정상 값 제외
            byName[name] = max(byName[name] ?? -1, t)
        }
        return TempSnapshot(sensors: byName.map { Sensor(name: $0.key, celsius: $0.value, kind: Self.classify($0.key)) }
            .sorted { $0.celsius > $1.celsius })
    }
}

// =============================================================================
// MARK: - Sensors: CPU / GPU / memory
// =============================================================================

final class CPUReader {
    private var prev: [UInt32] = []
    func read() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return 0 }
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

enum Pressure { case normal, warning, critical, unknown }

struct MemSnapshot {
    var used: Double = 0
    var total: Double = 1
    var pressure: Pressure = .unknown
    var swapUsed: Double = 0
    var swapTotal: Double = 0
    /// GPU wired 한도(바이트). iogpu.wired_limit_mb 가 0 이면 macOS 기본값(추정).
    var gpuLimit: Double = 0
    var gpuLimitIsDefault = true
}

func sysctlInt(_ name: String) -> Int? {
    var v: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
    // 4바이트 값이 들어올 수 있으므로 크기에 맞춰 해석
    return size == 4 ? Int(Int32(truncatingIfNeeded: v)) : Int(v)
}

func readMemory() -> MemSnapshot {
    var s = MemSnapshot()
    s.total = Double(ProcessInfo.processInfo.physicalMemory)
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let r = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
    }
    if r == KERN_SUCCESS {
        let page = Double(vm_kernel_page_size)
        s.used = (Double(stats.internal_page_count) - Double(stats.purgeable_count) + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
    }
    // 1 = normal, 2 = warning, 4 = critical
    switch sysctlInt("kern.memorystatus_vm_pressure_level") {
    case 1: s.pressure = .normal
    case 2: s.pressure = .warning
    case 4: s.pressure = .critical
    default: s.pressure = .unknown
    }
    var swap = xsw_usage()
    var size = MemoryLayout<xsw_usage>.size
    if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
        s.swapUsed = Double(swap.xsu_used); s.swapTotal = Double(swap.xsu_total)
    }
    let limitMB = sysctlInt("iogpu.wired_limit_mb") ?? 0
    if limitMB > 0 {
        s.gpuLimit = Double(limitMB) * 1_048_576; s.gpuLimitIsDefault = false
    } else {
        // macOS 기본: 36GB 이하 ≈ 2/3, 초과 ≈ 3/4
        s.gpuLimit = s.total * (s.total > 36 * 1_073_741_824 ? 0.75 : 2.0 / 3.0)
    }
    return s
}

// =============================================================================
// MARK: - Sensors: SSD (용량·SMART·I/O) + 프로젝트 용량
// =============================================================================

struct DiskSnapshot {
    var total: Double = 0
    var free: Double = 0
    var readRate: Double?     // bytes/s
    var writeRate: Double?
    var used: Double { max(total - free, 0) }
}

struct DiskInfo {
    var model: String?
    var smart: String?        // "Verified" / "Failing" / "Not Supported"
}

func readDiskCapacity() -> (total: Double, free: Double) {
    let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
    return (Double(v?.volumeTotalCapacity ?? 0), Double(v?.volumeAvailableCapacityForImportantUsage ?? 0))
}

/// 모든 블록 스토리지 드라이버의 누적 읽기/쓰기 바이트
func readDiskIOCounters() -> (read: UInt64, write: UInt64) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS else { return (0, 0) }
    defer { IOObjectRelease(iter) }
    var r: UInt64 = 0, w: UInt64 = 0
    var e = IOIteratorNext(iter)
    while e != 0 {
        if let st = IORegistryEntryCreateCFProperty(e, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
            r += (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            w += (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        IOObjectRelease(e)
        e = IOIteratorNext(iter)
    }
    return (r, w)
}

func runCommand(_ path: String, _ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8)
}

func readDiskInfo() -> DiskInfo {
    var d = DiskInfo()
    guard let out = runCommand("/usr/sbin/diskutil", ["info", "disk0"]) else { return d }
    for line in out.split(separator: "\n") {
        let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard kv.count == 2 else { continue }
        if kv[0] == "SMART Status" { d.smart = kv[1] }
        if kv[0] == "Device / Media Name" { d.model = kv[1] }
    }
    return d
}

struct ProjectSize: Identifiable {
    var id: String { name }
    let name: String
    let bytes: Double
}

let projectsDir = ProcessInfo.processInfo.environment["HEALTH_PROJECTS_DIR"] ?? NSHomeDirectory() + "/Projects"

/// projectsDir 바로 아래 폴더별 용량(du -sk), 큰 순
func scanProjects() -> (items: [ProjectSize], total: Double) {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: projectsDir) else { return ([], 0) }
    let dirs = names.filter { n in
        var isDir: ObjCBool = false
        return !n.hasPrefix(".") && fm.fileExists(atPath: projectsDir + "/" + n, isDirectory: &isDir) && isDir.boolValue
    }
    guard !dirs.isEmpty, let out = runCommand("/usr/bin/du", ["-sk"] + dirs.map { projectsDir + "/" + $0 }) else { return ([], 0) }
    var items: [ProjectSize] = []
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "\t", maxSplits: 1)
        guard parts.count == 2, let kb = Double(parts[0]) else { continue }
        items.append(ProjectSize(name: (String(parts[1]) as NSString).lastPathComponent, bytes: kb * 1024))
    }
    items.sort { $0.bytes > $1.bytes }
    return (items, items.map(\.bytes).reduce(0, +))
}

// =============================================================================
// MARK: - Processes
// =============================================================================

struct AppProc: Identifiable {
    var id: String { label }
    let label: String
    let cpu: Double
    let rssBytes: Double
    let count: Int
    let isLLM: Bool
}

/// (표시 이름, 명령줄 매칭, LLM 런타임 여부)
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
    guard let out = runCommand("/bin/ps", ["-axo", "pcpu=,rss=,args="]) else { return [] }
    var agg: [String: (cpu: Double, rss: Double, n: Int, llm: Bool)] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let cpu = Double(parts[0]), let rss = Double(parts[1]) else { continue }
        let cmd = String(parts[2]).lowercased()
        if cmd.contains("healthmonitor") { continue }
        for (label, match, llm) in watched where match(cmd) {
            let cur = agg[label] ?? (0, 0, 0, llm)
            agg[label] = (cur.cpu + cpu, cur.rss + rss * 1024, cur.n + 1, llm)
            break
        }
    }
    return agg.map { AppProc(label: $0.key, cpu: $0.value.cpu, rssBytes: $0.value.rss, count: $0.value.n, isLLM: $0.value.llm) }
        .sorted { ($0.isLLM ? 0 : 1, -$0.cpu) < ($1.isLLM ? 0 : 1, -$1.cpu) }
}

// =============================================================================
// MARK: - LLM servers: HTTP probes (인증 없는 엔드포인트만)
// =============================================================================

enum ProbeResult {
    case ok(Any)
    case unreachable          // 연결 거부: 서버 꺼짐
    case failed(String)       // 타임아웃·HTTP 오류·파싱 실패: 일시적 조회 실패
}

func probe(_ url: String, timeout: TimeInterval = 1.5) async -> ProbeResult {
    guard let u = URL(string: url) else { return .failed("bad url") }
    var req = URLRequest(url: u)
    req.timeoutInterval = timeout
    do {
        let (d, r) = try await URLSession.shared.data(for: req)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { return .failed("HTTP \(code)") }
        guard let j = try? JSONSerialization.jsonObject(with: d) else { return .failed("JSON 파싱 실패") }
        return .ok(j)
    } catch let e as URLError {
        switch e.code {
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost: return .unreachable
        case .timedOut: return .failed("응답 시간 초과")
        default: return .failed(e.localizedDescription)
        }
    } catch {
        return .failed(error.localizedDescription)
    }
}

enum Conn: Equatable { case unknown, ok, unreachable, failed(String) }

struct LoadedModel: Identifiable {
    var id: String { name }
    let name: String
    let memBytes: Double?
}

struct ServerState: Identifiable {
    let id: String              // "oMLX", "Ollama", "LM Studio"
    let endpoint: String
    var conn: Conn = .unknown
    var lastOK: Date?
    var models: [LoadedModel] = []   // 마지막으로 성공한 조회 결과(실패해도 유지)
    var memCeiling: Double?
    var everSeen = false
}

// =============================================================================
// MARK: - oMLX log tailer (요청 상태·진행·오류·메모리 가드)
// =============================================================================
// /api/status 와 /admin/api/* 는 인증이 필요하다. 키를 읽지 않기 위해
// ~/.omlx/logs/server.log 를 읽기 전용으로 tail 한다. 로그 형식이 바뀌면
// 해당 항목만 비고 나머지는 그대로 동작한다.

enum ReqPhase: String {
    case cacheLoad = "캐시 로드"
    case prefill = "프리필"
    case waitingMemory = "메모리 대기"
    case generating = "생성 중"
}

struct ReqState: Identifiable {
    let id: String
    let start: Date
    var lastEvent: Date
    var phase: ReqPhase = .prefill
    var phaseIsEstimated = false
    var prefillTotal: Int?
    var prefillDone: Int?
    var cached: Int?
    var throttled = false
}

struct Completion {
    let at: Date
    let tokens: Int
    let seconds: Double
    let tps: Double
}

struct OMLXLogSnapshot {
    var available = false
    var path = ""
    var active: [ReqState] = []
    var lastCompletion: Completion?
    var lastError: (at: Date, msg: String)?
    var lastCancel: Date?
    var guardLevel: String?          // ok / soft / hard
    var guardCurrent: Double?        // GB
    var guardSoft: Double?
    var guardHard: Double?
    var guardCeiling: Double?
    var lastLogLine: Date?
}

final class OMLXLogTailer {
    let path: String
    private var offset: UInt64 = 0
    private var inode: UInt64 = 0
    private var partial = ""
    private var snap = OMLXLogSnapshot()
    private var reqs: [String: ReqState] = [:]
    private var finished: [String: Date] = [:]
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        return f
    }()

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private let reUUID = re(#"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)
    private let reRestore = re(#"cached=(\d+) suffix=(\d+)"#)
    private let reReprefill = re(#"re-prefills (\d+) of (\d+) tokens"#)
    private let reAbove = re(#"Prefill above max_bytes at (\d+) tokens"#)
    private let reDone = re(#"(\d+) tokens in ([\d.]+)s \(([\d.]+) tok/s\)"#)
    private let rePressure = re(#"Memory pressure (?:level|post-eviction): \w+ -> (\w+) \(current=([\d.]+)GB(?:, soft=([\d.]+)GB, hard=([\d.]+)GB, ceiling=([\d.]+)GB)?"#)
    private let reHTTP5xx = re(#"→ (5\d\d)"#)

    init(path: String) { self.path = path; snap.path = path }

    private func groups(_ r: NSRegularExpression, _ s: String) -> [String]? {
        guard let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
        }
    }

    func poll() -> OMLXLogSnapshot {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let ino = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else {
            snap.available = false
            return snap
        }
        snap.available = true
        // 로그 교체(로테이션) 또는 잘림 → 처음부터 다시
        if ino != inode || size < offset {
            inode = ino
            reqs = [:]; finished = [:]; partial = ""
            snap = OMLXLogSnapshot(available: true, path: path)
            offset = size > 512 * 1024 ? size - 512 * 1024 : 0   // 처음엔 마지막 512KB만
            if offset > 0 { partial = "\u{0}" }                  // 첫 줄은 잘렸으니 버린다
        }
        if size > offset, let fh = FileHandle(forReadingAtPath: path) {
            defer { try? fh.close() }
            try? fh.seek(toOffset: offset)
            let data = fh.readData(ofLength: Int(min(size - offset, 4 * 1024 * 1024)))
            offset += UInt64(data.count)
            let text = partial + (String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
            var lines = text.components(separatedBy: "\n")
            partial = lines.removeLast()
            if lines.first?.hasPrefix("\u{0}") == true { lines.removeFirst() }
            for l in lines { handle(l) }
        }
        // 오래 소식 없는 요청 정리(서버 재시작 등으로 끝 로그가 없는 경우)
        let now = Date()
        reqs = reqs.filter { now.timeIntervalSince($0.value.lastEvent) < 15 * 60 }
        finished = finished.filter { now.timeIntervalSince($0.value) < 30 * 60 }
        snap.active = reqs.values.sorted { $0.start < $1.start }
        return snap
    }

    private func handle(_ line: String) {
        guard line.count > 24, let ts = fmt.date(from: String(line.prefix(23))) else { return }
        if line.contains("401: API key required") { return }   // 외부 폴링 소음
        snap.lastLogLine = ts

        // 메모리 가드
        if line.contains("Memory pressure"), let g = groups(rePressure, line) {
            snap.guardLevel = g[0]
            snap.guardCurrent = Double(g[1])
            if !g[2].isEmpty { snap.guardSoft = Double(g[2]); snap.guardHard = Double(g[3]); snap.guardCeiling = Double(g[4]) }
            return
        }
        // 오류
        if line.contains(" - ERROR - ") || line.contains(" - CRITICAL - ") {
            let msg = line.components(separatedBy: " - ").dropFirst(4).joined(separator: " - ")
            snap.lastError = (ts, String(msg.prefix(160)))
        } else if let g = groups(reHTTP5xx, line) {
            snap.lastError = (ts, "HTTP \(g[0]) 응답")
        }
        // 완료(요청 id 없음): "N tokens in Ts (R tok/s)"
        if let g = groups(reDone, line), let n = Int(g[0]), let s = Double(g[1]), let r = Double(g[2]) {
            snap.lastCompletion = Completion(at: ts, tokens: n, seconds: s, tps: r)
            return
        }
        // 프리필 진행(요청 id 없음) → 가장 최근 프리필 요청에 귀속
        if let g = groups(reAbove, line), let n = Int(g[0]) {
            if let k = reqs.values.filter({ $0.phase != .generating }).max(by: { $0.lastEvent < $1.lastEvent })?.id {
                var q = reqs[k]!
                q.prefillDone = max(q.prefillDone ?? 0, n)
                q.lastEvent = ts
                if q.phase == .waitingMemory { q.phase = .prefill }
                reqs[k] = q
                updateGenerating(k)
            }
            return
        }
        // 이하 요청 id 가 있는 줄
        guard let m = reUUID.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let r = Range(m.range, in: line) else { return }
        let id = String(line[r])

        if line.contains("GeneratorExit") || line.contains("cancelled, aborting") {
            if line.contains("cancelled") { snap.lastCancel = ts }
            reqs[id] = nil; finished[id] = ts
            return
        }
        if finished[id] != nil { return }   // 완료 후 뒤늦은 캐시 로그는 무시

        var q = reqs[id] ?? ReqState(id: id, start: ts, lastEvent: ts)
        q.lastEvent = ts
        if line.contains("SSD prefetch") && line.contains("started") {
            q.phase = .cacheLoad
        } else if line.contains("Prefix cache restore"), let g = groups(reRestore, line) {
            q.cached = Int(g[0]); q.prefillTotal = Int(g[1]); q.phase = .prefill
        } else if let g = groups(reReprefill, line) {
            q.prefillTotal = Int(g[0]); q.phase = .prefill
        } else if line.contains("Paused request") {
            q.phase = .waitingMemory
        } else if line.contains("Prefill LRU eviction completed") {
            q.phase = .prefill
        } else if line.contains("Prefill throttled") {
            q.throttled = true
            if q.phase == .cacheLoad { q.phase = .prefill }
        } else if line.contains("Prefill interrupted") {
            reqs[id] = nil; finished[id] = ts; return
        }
        reqs[id] = q
        updateGenerating(id)
    }

    /// 프리필 종료를 알리는 로그가 없어 진행 토큰 수로 추정한다.
    private func updateGenerating(_ id: String) {
        guard var q = reqs[id], let t = q.prefillTotal, let d = q.prefillDone, t > 0 else { return }
        if d >= t - 1 { q.phase = .generating; q.phaseIsEstimated = true }
        reqs[id] = q
    }
}

// =============================================================================
// MARK: - Monitor (state)
// =============================================================================

@MainActor
final class Monitor: ObservableObject {
    @Published var cpu: Double = 0
    @Published var gpu: Double?
    @Published var gpuMem: Double?
    @Published var temp = TempSnapshot()
    @Published var mem = MemSnapshot()
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    @Published var apps: [AppProc] = []
    @Published var cpuHist: [Double] = []
    @Published var gpuHist: [Double] = []
    @Published var servers: [ServerState] = [
        ServerState(id: "oMLX", endpoint: ":8000"),
        ServerState(id: "Ollama", endpoint: ":11434"),
        ServerState(id: "LM Studio", endpoint: ":1234"),
    ]
    @Published var omlxLog = OMLXLogSnapshot()
    @Published var disk = DiskSnapshot()
    @Published var diskInfo = DiskInfo()
    @Published var projects: [ProjectSize] = []
    @Published var projectsTotal: Double = 0
    @Published var projectsScannedAt: Date?
    @Published var projectsScanning = false
    @Published var now = Date()
    var onUpdate: (() -> Void)?

    private let cpuR = CPUReader()
    private let tempR = TempReader()
    private let tailer = OMLXLogTailer(path: ProcessInfo.processInfo.environment["OMLX_LOG"]
                                       ?? NSHomeDirectory() + "/.omlx/logs/server.log")
    private let bg = DispatchQueue(label: "health.bg", qos: .utility)
    private var timer: Timer?
    private var tick = 0
    private var ioPrev: (read: UInt64, write: UInt64, at: Date)?

    init() {
        _ = cpuR.read()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        now = Date()
        cpu = cpuR.read()
        let g = readGPU(); gpu = g.util; gpuMem = g.memBytes
        temp = tempR.read()
        mem = readMemory()
        thermal = ProcessInfo.processInfo.thermalState
        cpuHist = Array((cpuHist + [cpu]).suffix(60))
        gpuHist = Array((gpuHist + [gpu ?? 0]).suffix(60))
        bg.async { [tailer] in
            let a = readProcesses()
            let l = tailer.poll()
            DispatchQueue.main.async { self.apps = a; self.omlxLog = l }
        }
        if tick % 2 == 0 { Task { await probeServers() } }
        refreshDisk()
        if tick % 300 == 0 { bg.async { let d = readDiskInfo(); DispatchQueue.main.async { self.diskInfo = d } } }  // 10분
        if tick % 300 == 0 { rescanProjects() }
        tick += 1
        onUpdate?()
    }

    private func refreshDisk() {
        let cap = readDiskCapacity()
        disk.total = cap.total; disk.free = cap.free
        let io = readDiskIOCounters(), t = Date()
        if let p = ioPrev, io.read >= p.read, io.write >= p.write {
            let dt = max(t.timeIntervalSince(p.at), 0.1)
            disk.readRate = Double(io.read - p.read) / dt
            disk.writeRate = Double(io.write - p.write) / dt
        }
        ioPrev = (io.read, io.write, t)
    }

    func rescanProjects() {
        guard !projectsScanning else { return }
        projectsScanning = true
        bg.async {
            let r = scanProjects()
            DispatchQueue.main.async {
                self.projects = r.items; self.projectsTotal = r.total
                self.projectsScannedAt = Date(); self.projectsScanning = false
            }
        }
    }

    private func probeServers() async {
        async let o = probe("http://127.0.0.1:8000/health")
        async let ol = probe("http://127.0.0.1:11434/api/ps")
        async let lm = probe("http://127.0.0.1:1234/api/v0/models")
        let (r0, r1, r2) = await (o, ol, lm)
        apply(0, r0) { j in
            guard let d = j as? [String: Any], let pool = d["engine_pool"] as? [String: Any] else { return nil }
            let loaded = (pool["loaded_count"] as? Int) ?? 0
            let models = loaded > 0 ? [LoadedModel(name: (d["default_model"] as? String) ?? "?",
                                                   memBytes: (pool["current_model_memory"] as? NSNumber)?.doubleValue)] : []
            return (models, (pool["final_ceiling"] as? NSNumber)?.doubleValue)
        }
        apply(1, r1) { j in
            guard let d = j as? [String: Any] else { return nil }
            return ((d["models"] as? [[String: Any]] ?? []).map {
                LoadedModel(name: ($0["name"] as? String) ?? "?", memBytes: ($0["size"] as? NSNumber)?.doubleValue)
            }, nil)
        }
        apply(2, r2) { j in
            guard let d = j as? [String: Any] else { return nil }
            return ((d["data"] as? [[String: Any]] ?? []).filter { ($0["state"] as? String) == "loaded" }.map {
                LoadedModel(name: ($0["id"] as? String) ?? "?", memBytes: nil)
            }, nil)
        }
    }

    private func apply(_ i: Int, _ r: ProbeResult, _ parse: (Any) -> ([LoadedModel], Double?)?) {
        switch r {
        case .ok(let j):
            if let (models, ceiling) = parse(j) {
                servers[i].conn = .ok; servers[i].lastOK = Date(); servers[i].everSeen = true
                servers[i].models = models; servers[i].memCeiling = ceiling
            } else {
                servers[i].conn = .failed("응답 형식이 다름")
            }
        case .unreachable:
            servers[i].conn = .unreachable
        case .failed(let why):
            servers[i].conn = .failed(why)
        }
    }

    /// oMLX 는 항상, 나머지는 한 번이라도 응답했거나 프로세스가 떠 있을 때만 보인다.
    var visibleServers: [ServerState] {
        servers.filter { s in
            s.id == "oMLX" || s.everSeen || apps.contains { $0.label == s.id }
        }
    }
}

// =============================================================================
// MARK: - Theme
// =============================================================================

func fmtBytes(_ b: Double) -> String {
    let gb = b / 1_073_741_824
    if gb >= 1000 { return String(format: "%.2f TB", gb / 1024) }
    return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", b / 1_048_576)
}

func ago(_ d: Date?, now: Date) -> String {
    guard let d else { return "—" }
    let s = Int(now.timeIntervalSince(d))
    if s < 5 { return "방금" }
    if s < 60 { return "\(s)초 전" }
    if s < 3600 { return "\(s / 60)분 전" }
    if s < 86400 { return "\(s / 3600)시간 전" }
    return "\(s / 86400)일 전"
}

func dur(_ s: Double) -> String {
    let i = Int(s)
    return i < 60 ? "\(i)초" : "\(i / 60)분 \(i % 60)초"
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
    static let clay  = Color(hex: 0xD97757)          // Claude coral
    static let sage  = Color(hex: 0x7FA37A)
    static let sky   = Color(hex: 0x6A9BCC)
    static let honey = Color(hex: 0xE3A857)
    static let rose  = Color(hex: 0xD9625A)
    static let lilac = Color(hex: 0xA48BC9)
    static let bg    = Color.dyn(0xFAF9F5, 0x262624)
    static let card  = Color.dyn(0xFFFFFF, 0x30302E)
    static let ink   = Color.dyn(0x1F1E1D, 0xF5F4EE)
    static let muted = Color.dyn(0x87867F, 0x9C9A92)
    static let line  = Color.dyn(0xECE9E0, 0x3A3936)
    static let track = Color.dyn(0xF0EDE6, 0x3A3936)
}

func levelColor(_ v: Double, warn: Double, crit: Double) -> Color {
    v >= crit ? Theme.rose : v >= warn ? Theme.honey : Theme.sage
}

extension Font {
    static func r(_ size: CGFloat, _ w: Font.Weight = .regular) -> Font { .system(size: size, weight: w, design: .rounded) }
}

// =============================================================================
// MARK: - Components
// =============================================================================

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

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.r(9, .semibold)).lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.15))).foregroundStyle(color)
    }
}

struct Card<C: View>: View {
    let title: String
    let icon: String
    var trailing: AnyView? = nil
    @ViewBuilder let content: () -> C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.r(10.5, .semibold)).foregroundStyle(Theme.muted)
                Spacer()
                trailing
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
    }
}

struct KV: View {
    let k: String
    let v: String
    var color: Color = Theme.ink
    var body: some View {
        HStack {
            Text(k).font(.r(10)).foregroundStyle(Theme.muted)
            Spacer()
            Text(v).font(.r(10, .medium)).monospacedDigit().foregroundStyle(color).lineLimit(1)
        }
    }
}

/// 접고 펴는 드롭다운. 접힌 상태에서도 요약 한 줄을 보여준다.
struct Disclosure<C: View>: View {
    let title: String
    var summary: String? = nil
    var summaryColor: Color = Theme.muted
    @Binding var open: Bool
    @ViewBuilder let content: () -> C
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(Theme.muted)
                    Text(title).font(.r(10, .medium)).foregroundStyle(Theme.muted)
                    Spacer()
                    if !open, let summary {
                        Text(summary).font(.r(9.5)).monospacedDigit().foregroundStyle(summaryColor).lineLimit(1)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 5) { content() }
                    .padding(.leading, 13)
                    .transition(.opacity)
            }
        }
    }
}

struct MetricTile: View {
    let emoji: String
    let title: String
    let value: Double?
    let unit: String
    let fraction: Double
    let sub: String?
    let hist: [Double]
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack {
                    Ring(fraction: fraction, color: color).frame(width: 32, height: 32)
                    Text(emoji).font(.system(size: 12))
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.r(10, .medium)).foregroundStyle(Theme.muted)
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(value.map { String(format: "%.0f", $0) } ?? "—")
                            .font(.r(19, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
                        Text(unit).font(.r(10, .medium)).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
            }
            Sparkline(values: hist, color: color).frame(height: 16)
            if let sub { Text(sub).font(.r(9.5)).foregroundStyle(Theme.muted).lineLimit(1) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
    }
}

/// 통합 메모리 분해 막대: GPU / 앱·시스템 / 여유
struct MemoryBar: View {
    let gpu: Double
    let used: Double
    let total: Double
    var body: some View {
        let g = min(gpu, used), other = max(used - g, 0), free = max(total - used, 0)
        GeometryReader { geo in
            HStack(spacing: 2) {
                seg(Theme.sky, g, geo.size.width)
                seg(Theme.clay, other, geo.size.width)
                seg(Theme.track, free, geo.size.width)
            }
        }
        .frame(height: 10)
        .clipShape(Capsule())
    }
    private func seg(_ c: Color, _ v: Double, _ w: CGFloat) -> some View {
        Rectangle().fill(c).frame(width: max(0, (w - 4) * CGFloat(v / max(total, 1))))
    }
}

struct Legend: View {
    let color: Color
    let label: String
    let value: String
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.r(9.5)).foregroundStyle(Theme.muted)
            Text(value).font(.r(9.5, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
        }
    }
}

struct ProgressLine: View {
    let fraction: Double
    let color: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(color).frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)))
            }
        }.frame(height: 5)
    }
}

// =============================================================================
// MARK: - Dashboard
// =============================================================================

struct DashboardView: View {
    @ObservedObject var m: Monitor
    @State private var spin = false
    @State private var showSensors = false
    @State private var showMemDetail = false
    @State private var showProjects = false

    var mood: (String, String) {
        let busy = max(m.cpu, m.gpu ?? 0)
        let t = m.temp.hottest?.celsius ?? 0
        if m.mem.pressure == .critical || m.thermal == .critical || t >= 95 { return ("🥵", "힘들어해요") }
        if m.mem.pressure == .warning || m.thermal == .serious || busy >= 60 || t >= 80 { return ("😤", "바빠요") }
        if !m.omlxLog.active.isEmpty { return ("✍️", "답변 만드는 중") }
        return ("😌", "쾌적해요")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            computeSection
            memorySection
            diskSection
            thermalSection
            llmSection
            appsSection
            footer
        }
        .padding(14)
        .frame(width: 320)
        .background(Theme.bg)
    }

    // ---------------------------------------------------------------- header
    var header: some View {
        HStack(spacing: 8) {
            Text("✳︎").font(.system(size: 20, weight: .bold)).foregroundStyle(Theme.clay)
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: 12).repeatForever(autoreverses: false), value: spin)
                .onAppear { spin = true }
            VStack(alignment: .leading, spacing: 0) {
                Text("Health").font(.system(size: 15, weight: .bold, design: .serif)).foregroundStyle(Theme.ink)
                Text("\(mood.0) \(mood.1)").font(.r(10)).foregroundStyle(Theme.muted)
            }
            Spacer()
        }
    }

    // --------------------------------------------------------------- compute
    var computeSection: some View {
        HStack(spacing: 8) {
            MetricTile(emoji: "🧠", title: "CPU", value: m.cpu, unit: "%", fraction: m.cpu / 100,
                       sub: m.temp.cpuAvg.map { String(format: "SoC 평균 %.0f°C", $0) },
                       hist: m.cpuHist, color: Theme.clay)
            MetricTile(emoji: "🎨", title: "GPU 연산", value: m.gpu, unit: "%", fraction: (m.gpu ?? 0) / 100,
                       sub: m.temp.gpuAvg.map { String(format: "GPU %.0f°C", $0) } ?? "GPU 온도 센서 없음",
                       hist: m.gpuHist, color: Theme.sky)
        }
    }

    // ---------------------------------------------------------------- memory
    var memorySection: some View {
        let mem = m.mem
        let gpuUsed = m.gpuMem ?? 0
        let limit = m.servers.first?.memCeiling ?? mem.gpuLimit
        let (pText, pColor): (String, Color) = {
            switch mem.pressure {
            case .normal: return ("압력 정상", Theme.sage)
            case .warning: return ("압력 주의", Theme.honey)
            case .critical: return ("압력 위험", Theme.rose)
            case .unknown: return ("압력 ?", Theme.muted)
            }
        }()
        return Card(title: "통합 메모리", icon: "memorychip", trailing: AnyView(Pill(text: pText, color: pColor))) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(fmtBytes(mem.used)).font(.r(17, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
                Text("/ \(fmtBytes(mem.total))").font(.r(10)).foregroundStyle(Theme.muted)
                Spacer()
                Text(String(format: "%.0f%%", mem.used / mem.total * 100)).font(.r(10, .medium)).foregroundStyle(Theme.muted)
            }
            MemoryBar(gpu: gpuUsed, used: mem.used, total: mem.total)
            HStack(spacing: 10) {
                Legend(color: Theme.sky, label: "GPU", value: fmtBytes(min(gpuUsed, mem.used)))
                Legend(color: Theme.clay, label: "앱·시스템", value: fmtBytes(max(mem.used - gpuUsed, 0)))
                Legend(color: Theme.track, label: "여유", value: fmtBytes(max(mem.total - mem.used, 0)))
            }
            Divider().overlay(Theme.line)
            let gpuPct = gpuUsed / max(limit, 1) * 100
            let guardLvl = m.omlxLog.guardLevel
            let warns: [String] = [
                gpuPct >= 90 ? String(format: "GPU 한도 %.0f%%", gpuPct) : nil,
                mem.swapUsed > 2 * 1_073_741_824 ? "스왑 \(fmtBytes(mem.swapUsed))" : nil,
                (guardLvl != nil && guardLvl != "ok") ? "가드 \(guardLvl!)" : nil,
            ].compactMap { $0 }
            let warnDetail = !warns.isEmpty
            Disclosure(title: "세부 정보",
                       summary: warnDetail ? "⚠︎ " + warns.joined(separator: " · ") : String(format: "GPU 한도 %.0f%% · 스왑 %@", gpuPct, fmtBytes(mem.swapUsed)),
                       summaryColor: warnDetail ? Theme.honey : Theme.muted,
                       open: $showMemDetail) {
                KV(k: "GPU 한도" + (m.servers.first?.memCeiling != nil ? " (oMLX)" : mem.gpuLimitIsDefault ? " (기본값 추정)" : ""),
                   v: "\(fmtBytes(gpuUsed)) / \(fmtBytes(limit))",
                   color: levelColor(gpuPct, warn: 90, crit: 100))
                KV(k: "스왑", v: mem.swapTotal > 0 ? "\(fmtBytes(mem.swapUsed)) / \(fmtBytes(mem.swapTotal))" : "사용 안 함",
                   color: mem.swapUsed > 2 * 1_073_741_824 ? Theme.honey : Theme.ink)
                if let lvl = guardLvl {
                    KV(k: "oMLX 메모리 가드",
                       v: guardText(lvl),
                       color: lvl == "ok" ? Theme.sage : lvl == "soft" ? Theme.honey : Theme.rose)
                }
            }
        }
    }

    // ------------------------------------------------------------------ disk
    var diskSection: some View {
        let d = m.disk
        let pct = d.total > 0 ? d.used / d.total * 100 : 0
        let smart = m.diskInfo.smart
        let (sText, sColor): (String, Color) = {
            switch smart {
            case "Verified": return ("SMART 정상", Theme.sage)
            case nil: return ("SMART 확인 중", Theme.muted)
            case let s? where s.lowercased().contains("fail"): return ("SMART 경고", Theme.rose)
            case let s?: return ("SMART \(s)", Theme.muted)
            }
        }()
        return Card(title: "SSD", icon: "internaldrive", trailing: AnyView(Pill(text: sText, color: sColor))) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(fmtBytes(d.free)).font(.r(17, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
                Text("여유 / \(fmtBytes(d.total))").font(.r(10)).foregroundStyle(Theme.muted)
                Spacer()
                Text(String(format: "%.0f%% 사용", pct)).font(.r(10, .medium)).foregroundStyle(Theme.muted)
            }
            ProgressLine(fraction: pct / 100, color: levelColor(pct, warn: 80, crit: 92))
            HStack(spacing: 12) {
                Legend(color: Theme.sky, label: "읽기", value: d.readRate.map { fmtBytes($0) + "/s" } ?? "—")
                Legend(color: Theme.clay, label: "쓰기", value: d.writeRate.map { fmtBytes($0) + "/s" } ?? "—")
                Spacer()
                if let model = m.diskInfo.model {
                    Text(model).font(.r(9)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                }
            }
            Divider().overlay(Theme.line)
            Disclosure(title: "프로젝트 용량 Top 3",
                       summary: m.projects.first.map { "\($0.name) \(fmtBytes($0.bytes))" } ?? (m.projectsScanning ? "계산 중…" : "—"),
                       open: $showProjects) {
                if m.projects.isEmpty {
                    Text(m.projectsScanning ? "계산 중…" : "폴더 없음: \(projectsDir)").font(.r(9.5)).foregroundStyle(Theme.muted)
                }
                ForEach(Array(m.projects.prefix(3).enumerated()), id: \.element.id) { i, p in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(["🥇", "🥈", "🥉"][i]).font(.system(size: 10))
                            Text(p.name).font(.r(10.5)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(fmtBytes(p.bytes)).font(.r(10, .medium)).monospacedDigit().foregroundStyle(Theme.ink)
                        }
                        ProgressLine(fraction: p.bytes / max(m.projects.first?.bytes ?? 1, 1),
                                     color: [Theme.clay, Theme.honey, Theme.sage][i])
                    }
                }
                HStack {
                    Text("\((projectsDir as NSString).abbreviatingWithTildeInPath) · \(m.projects.count)개 · 합계 \(fmtBytes(m.projectsTotal)) · \(ago(m.projectsScannedAt, now: m.now))")
                        .font(.r(8.5)).foregroundStyle(Theme.muted).lineLimit(1)
                    Spacer()
                    Button { m.rescanProjects() } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.clay)
                            .rotationEffect(.degrees(m.projectsScanning ? 180 : 0))
                    }.buttonStyle(.plain).help("다시 계산")
                }
            }
        }
    }

    func guardText(_ lvl: String) -> String {
        let l = m.omlxLog
        let name = lvl == "ok" ? "정상" : lvl == "soft" ? "소프트 제한" : lvl == "hard" ? "하드 제한" : lvl
        if let c = l.guardCurrent, let s = l.guardSoft {
            return String(format: "%@ · %.1f / %.1f GB", name, c, s)
        }
        return name
    }

    // --------------------------------------------------------------- thermal
    var thermalSection: some View {
        let (tText, tColor): (String, Color) = {
            switch m.thermal {
            case .nominal: return ("열 상태 정상", Theme.sage)
            case .fair: return ("열 상태 약간 높음", Theme.honey)
            case .serious: return ("열 상태 높음 · 성능 제한", Theme.clay)
            case .critical: return ("열 상태 위험", Theme.rose)
            @unknown default: return ("열 상태 ?", Theme.muted)
            }
        }()
        let hot = m.temp.hottest
        return Card(title: "온도", icon: "thermometer.medium", trailing: AnyView(Pill(text: tText, color: tColor))) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(hot.map { String(format: "%.0f", $0.celsius) } ?? "—")
                    .font(.r(17, .semibold)).monospacedDigit()
                    .foregroundStyle(levelColor(hot?.celsius ?? 0, warn: 80, crit: 95))
                Text("°C 최고").font(.r(10)).foregroundStyle(Theme.muted)
                Spacer()
                if let hot {
                    Text("\(hot.name) · \(hot.kind.rawValue)").font(.r(9.5)).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Disclosure(title: "센서 \(m.temp.sensors.count)개",
                       summary: "CPU \(m.temp.sensors.filter { $0.kind == .cpu }.count) · GPU \(m.temp.sensors.filter { $0.kind == .gpu }.count) · 기타 \(m.temp.sensors.filter { $0.kind == .other }.count)",
                       open: $showSensors) {
                VStack(spacing: 3) {
                    ForEach(m.temp.sensors) { s in
                        HStack(spacing: 6) {
                            Text(s.kind.rawValue).font(.r(8.5, .semibold)).frame(width: 26)
                                .foregroundStyle(s.kind == .cpu ? Theme.clay : s.kind == .gpu ? Theme.sky : Theme.muted)
                            Text(s.name).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Theme.ink).lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1f°", s.celsius)).font(.r(9.5)).monospacedDigit()
                                .foregroundStyle(levelColor(s.celsius, warn: 80, crit: 95))
                        }
                    }
                    Text("분류는 센서 이름 규칙(tdie·pacc·eacc → CPU, gpu → GPU)으로 추정. 기종마다 다를 수 있음.")
                        .font(.r(8.5)).foregroundStyle(Theme.muted).padding(.top, 2)
                }
            }
        }
    }

    // ------------------------------------------------------------------- LLM
    var llmSection: some View {
        Card(title: "로컬 LLM", icon: "sparkles") {
            ForEach(m.visibleServers) { s in
                serverRow(s)
                if s.id == "oMLX" { omlxDetail(s) }
                if s.id != m.visibleServers.last?.id { Divider().overlay(Theme.line) }
            }
        }
    }

    func serverStatus(_ s: ServerState) -> (String, Color, String) {
        switch s.conn {
        case .unknown: return ("확인 중", Theme.muted, "⏳")
        case .unreachable: return ("연결 안 됨", Theme.muted, "🔌")
        case .failed: return ("조회 실패", Theme.honey, "⚠️")
        case .ok:
            if s.id == "oMLX", !m.omlxLog.active.isEmpty { return ("요청 처리 중", Theme.clay, "✍️") }
            return s.models.isEmpty ? ("모델 없음", Theme.muted, "💤") : ("유휴", Theme.sage, "🤖")
        }
    }

    func serverRow(_ s: ServerState) -> some View {
        let (label, color, emoji) = serverStatus(s)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(color.opacity(0.15)).frame(width: 26, height: 26)
                    Text(emoji).font(.system(size: 12))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.models.first?.name ?? s.id).font(.r(11.5, .semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(1).truncationMode(.middle)
                        .opacity(s.conn == .ok ? 1 : 0.55)
                    Text("\(s.id) \(s.endpoint) · 마지막 확인 \(ago(s.lastOK, now: m.now))")
                        .font(.r(9)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    Pill(text: label, color: color)
                    if let b = s.models.first?.memBytes {
                        Text(fmtBytes(b)).font(.r(9.5)).monospacedDigit().foregroundStyle(Theme.muted)
                    }
                }
            }
            if case .failed(let why) = s.conn {
                Text("⚠︎ \(why) — 마지막 정상 값 표시 중").font(.r(9)).foregroundStyle(Theme.honey)
            }
            ForEach(s.models.dropFirst()) { mm in
                HStack {
                    Text("· \(mm.name)").font(.r(10)).foregroundStyle(Theme.ink).lineLimit(1)
                    Spacer()
                    if let b = mm.memBytes { Text(fmtBytes(b)).font(.r(9.5)).foregroundStyle(Theme.muted) }
                }.padding(.leading, 34)
            }
        }
    }

    @ViewBuilder
    func omlxDetail(_ s: ServerState) -> some View {
        let l = m.omlxLog
        VStack(alignment: .leading, spacing: 6) {
            if !l.available {
                Text("로그 없음: \(l.path)").font(.r(9)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
            }
            ForEach(l.active) { q in requestRow(q) }
            if l.active.isEmpty, l.available, s.conn == .ok {
                Text("대기·처리 중인 요청 없음").font(.r(9.5)).foregroundStyle(Theme.muted)
            }
            if let c = l.lastCompletion {
                KV(k: "최근 응답 (\(ago(c.at, now: m.now)))",
                   v: String(format: "%d tok · %@ · %.1f tok/s", c.tokens, dur(c.seconds), c.tps),
                   color: c.tps < 5 ? Theme.honey : Theme.ink)
            }
            if let e = l.lastError {
                VStack(alignment: .leading, spacing: 1) {
                    Text("마지막 오류 · \(ago(e.at, now: m.now))").font(.r(9.5, .semibold)).foregroundStyle(Theme.rose)
                    Text(e.msg).font(.system(size: 9, design: .monospaced)).foregroundStyle(Theme.muted).lineLimit(2)
                }
            } else if l.available {
                KV(k: "마지막 오류", v: "없음", color: Theme.sage)
            }
        }
        .padding(.leading, 34)
    }

    func requestRow(_ q: ReqState) -> some View {
        let color: Color = q.phase == .waitingMemory ? Theme.honey : q.phase == .generating ? Theme.sage : Theme.clay
        let frac: Double? = {
            guard let t = q.prefillTotal, t > 0 else { return nil }
            return Double(q.prefillDone ?? 0) / Double(t)
        }()
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Pill(text: q.phase.rawValue + (q.phaseIsEstimated ? "(추정)" : ""), color: color)
                if q.throttled && q.phase != .generating { Pill(text: "메모리로 감속", color: Theme.honey) }
                Spacer()
                Text("경과 \(dur(m.now.timeIntervalSince(q.start)))").font(.r(9.5)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            if let frac, q.phase != .generating {
                ProgressLine(fraction: frac, color: color)
                Text("프리필 \(q.prefillDone ?? 0) / \(q.prefillTotal ?? 0) 토큰" + (q.cached.map { " · 캐시 재사용 \($0)" } ?? ""))
                    .font(.r(9)).monospacedDigit().foregroundStyle(Theme.muted)
            } else if q.phase == .generating {
                Text("프리필 완료 · 마지막 로그 \(ago(q.lastEvent, now: m.now))").font(.r(9)).foregroundStyle(Theme.muted)
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(color.opacity(0.07)))
    }

    // ------------------------------------------------------------------ apps
    var appsSection: some View {
        Card(title: "사용 중인 앱", icon: "square.grid.2x2") {
            if m.apps.isEmpty { Text("감시 중인 앱이 없어요").font(.r(10.5)).foregroundStyle(Theme.muted) }
            ForEach(m.apps) { a in
                HStack(spacing: 8) {
                    Text(a.isLLM ? "🧪" : "💻").font(.system(size: 11)).frame(width: 16)
                    Text(a.label).font(.r(11)).foregroundStyle(Theme.ink).lineLimit(1)
                    if a.count > 1 { Text("×\(a.count)").font(.r(9)).foregroundStyle(Theme.muted) }
                    Spacer()
                    Text(String(format: "%.0f%%", a.cpu)).font(.r(10, .medium)).monospacedDigit()
                        .foregroundStyle(levelColor(a.cpu, warn: 50, crit: 150)).frame(width: 38, alignment: .trailing)
                    Text(fmtBytes(a.rssBytes)).font(.r(10)).monospacedDigit()
                        .foregroundStyle(Theme.muted).frame(width: 54, alignment: .trailing)
                }
            }
            Text("메모리는 프로세스 RSS — GPU에 올린 모델 가중치는 대부분 빠져 있어요")
                .font(.r(8.5)).foregroundStyle(Theme.muted)
        }
    }

    var footer: some View {
        HStack {
            Text("2초마다 갱신").font(.r(9)).foregroundStyle(Theme.muted.opacity(0.8))
            Spacer()
            Button { NSApp.terminate(nil) } label: {
                Text("종료").font(.r(10, .medium))
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(Capsule().fill(Theme.clay.opacity(0.12))).foregroundStyle(Theme.clay)
            }.buttonStyle(.plain)
        }
    }
}

// =============================================================================
// MARK: - App (menu bar + floating panel)
// =============================================================================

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
            panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 600),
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
        let t = monitor.temp.hottest.map { String(format: "%.0f°", $0.celsius) } ?? ""
        let busy = monitor.omlxLog.active.isEmpty ? "" : " ✍︎"
        item.button?.title = "✳︎ \(c) · \(g)  \(t)\(busy)"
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
