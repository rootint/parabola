import AppKit
import IOKit

/// Quietly notes what the browser costs, so a problem can be looked up later. Everything stays on this Mac for a week.
/// Only site names are kept, and nothing at all about private windows.
final class Health: ObservableObject {
    static let shared = Health(), on = "recordHealth", days = 7

    /// Something out of the ordinary, or worth knowing when reading about it.
    struct Event: Codable, Identifiable {
        var id = UUID(), at = Date(), seconds = 0.0, who = "", what = "", detail: [String] = [], problem = true
    }
    /// One minute: average percent of a CPU core, and megabytes, by name.
    struct Minute: Codable {
        var cpu: [String: Double] = [:], memory: [String: Int] = [:], top = "", topCPU = 0.0
        var gpu = 0.0, screen = 0.0, milliwatts = 0.0, heat = 0
    }
    private struct Line: Codable { var at = Date(), minute: Minute?, event: Event? }
    struct Now { var cpu = 0.0, gpu = 0.0, memory = 0 }

    @Published private(set) var problems: [Event] = []
    @Published private(set) var now: Now?

    var browsers: () -> [Browser] = { [] }
    var interval = 10.0, folder = Files.folder.appending(path: "Health")
    private let queue = DispatchQueue(label: "health", qos: .utility)
    private var timer: DispatchSourceTimer?

    // MARK: On and off

    func start() {
        UserDefaults.standard.register(defaults: [Health.on: true])
        queue.async { [self] in tidy(); let p = read().compactMap(\.event).filter(\.problem); DispatchQueue.main.async { self.problems += p.reversed() } }
        if UserDefaults.standard.bool(forKey: "healthOpen"), isOn { add(Event(who: "Parabola", what: "didn’t close normally last time")) }
        apply()
    }
    var isOn: Bool { UserDefaults.standard.bool(forKey: Health.on) }
    func apply() {
        guard isOn != (timer != nil) else { return }
        UserDefaults.standard.set(isOn, forKey: "healthOpen")
        if isOn {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: interval, leeway: .milliseconds(Int(interval * 200)))
            t.setEventHandler { [weak self] in self?.tick() }
            t.activate(); timer = t; watchFreezes()
        } else {
            timer?.cancel(); timer = nil; now = nil
            if let o = observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), o, .commonModes); observer = nil }
            queue.async { [self] in closeAll(); flush(); last = [:]; lastTime = 0 }
        }
    }
    func stop() { UserDefaults.standard.set(false, forKey: "healthOpen"); guard timer != nil else { return }; queue.sync { closeAll(); endMinute(); flush() } }
    func clear() { problems = []; queue.async { [self] in waiting = []; try? FileManager.default.removeItem(at: folder) } }

    // MARK: Things that happen

    func add(_ e: Event) {
        guard isOn else { return }
        if e.problem { DispatchQueue.main.async { self.problems.insert(e, at: 0); if self.problems.count > 500 { self.problems.removeLast() } } }
        queue.async { [self] in waiting.append(Line(event: e)); flush() }
    }
    func note(_ t: Tab, _ what: String, problem: Bool = true) {
        guard let b = t.browser, b.kind != .secret else { return }
        add(Event(who: Health.site(t.url), what: what, problem: problem))
    }
    static func site(_ u: URL) -> String { u.kind == "web" ? u.host() == nil ? "A local file" : u.shortHost : u.kind == "parabola" ? "History" : "An extension’s page" }

    /// How long opening the browser took, from the click in the Dock.
    func opened() {
        var i = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride, name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &i, &n, nil, 0) == 0 else { return }
        let t = i.kp_proc.p_starttime, s = Date().timeIntervalSince1970 - Double(t.tv_sec) - Double(t.tv_usec) / 1e6
        add(Event(who: "Parabola", what: String(format: "opened in %.1f s", s), problem: s > 4))
    }

    // Times each turn of the main run loop. That needs no timer of its own, and costs well under a microsecond.
    private var observer: CFRunLoopObserver?, turn: UInt64 = 0, freezes: [(at: Date, seconds: Double, site: String?)] = []
    private func watchFreezes() {
        turn = 0
        let o = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { [weak self] _, a in
            guard let self else { return }
            let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if turn > 0, t - turn > 250_000_000 { let s = Double(t - turn) / 1e9; freezes.append((Date().addingTimeInterval(-s), s, front())) }
            turn = a == .beforeWaiting ? 0 : t
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes); observer = o
    }

    /// What was in front, for a freeze.
    private func front() -> String? {
        guard NSApp.isActive else { return "while another app was in front" }
        guard let b = NSApp.orderedWindows.lazy.compactMap({ w in self.browsers().first { $0.window === w } }).first, b.kind != .secret, let t = b.selected else { return nil }
        return "with \(Health.site(t.url)) open"
    }

    // MARK: Measuring

    private struct Page { let pid: pid_t, site: String, seen: Bool, secret: Bool }
    private struct Use { var cpu: Double, energy: Double }
    private var last: [pid_t: Use] = [:], lastGPU: [pid_t: Double] = [:], lastTime = 0.0
    private var ours: [pid_t: String] = [:], others = Set<pid_t>(), hidden = Set<pid_t>(), screenPID: pid_t = 0
    private var minute = Minute(), ticks = 0, minuteStart = Date()

    private func tick() {
        DispatchQueue.main.async { [self] in
            let pages = browsers().flatMap { b in (b.everywhere + b.loose).compactMap { t -> Page? in
                let p = t.process; guard p > 0 else { return nil }
                let w = t.webView?.window
                return Page(pid: p, site: Health.site(t.url), seen: b.isOnScreen(t) && w?.occlusionState.contains(.visible) == true, secret: b.kind == .secret)
            } }
            let f = freezes; freezes = []
            if let long = f.max(by: { $0.seconds < $1.seconds }) {
                add(Event(at: long.at, seconds: long.seconds, who: "Parabola", what: "froze for \(String(format: "%.1f", long.seconds)) s" + (f.count > 1 ? ", \(f.count) times in a row" : "") + (long.site.map { " " + $0 } ?? "")))
            }
            let heat = ProcessInfo.processInfo.thermalState.rawValue
            queue.async { self.measure(pages, heat) }
        }
    }

    private func measure(_ pages: [Page], _ heat: Int) {
        let time = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9, passed = time - lastTime
        hidden.formUnion(pages.filter(\.secret).map(\.pid)); findProcesses()
        for p in pages where !p.secret && ours[p.pid] == nil { ours[p.pid] = "Extensions and spare pages" }
        var use: [pid_t: Use] = [:], memory: [pid_t: Int] = [:]
        for p in ours.keys where !hidden.contains(p) { if let r = Health.usage(p) { use[p] = Use(cpu: r.cpu, energy: r.energy); memory[p] = r.memory } }
        let gpu = gpuTime(); defer { last = use; lastGPU = gpu; lastTime = time }
        guard lastTime > 0, passed > interval / 2, passed < interval * 4 else { return }      // the first look, or after a pause

        let sites = Dictionary(grouping: pages.filter { !$0.secret }, by: \.pid)
        func name(_ p: pid_t) -> String { sites[p].map { Array(Set($0.map(\.site))).sorted().prefix(3).joined(separator: " + ") } ?? ours[p] ?? "" }
        var total = Now(memory: memory.values.reduce(0, +)), energy = 0.0
        for (p, u) in use {
            guard let before = last[p] else { continue }
            let cpu = max(0, u.cpu - before.cpu) / passed * 100, n = name(p), mb = (memory[p] ?? 0) >> 20
            total.cpu += cpu; energy += max(0, u.energy - before.energy)
            minute.cpu[n, default: 0] += cpu
            if cpu > minute.topCPU { minute.topCPU = cpu; minute.top = n }
            let page = sites[p] != nil, seen = sites[p]?.contains(where: \.seen) ?? false
            let limit = p == getpid() ? 60.0 : page && !seen ? 50 : page ? 180 : 100
            judge("cpu\(p)", over: cpu > limit, for: 3, n, cpu, "\(Int(cpu))% CPU, \(mb) MB") { "used \(Int($0))% CPU" + (page && !seen ? " in the background" : "") }
            judge("memory\(p)", over: mb > (p == getpid() ? 800 : 2500), for: 3, n, Double(mb), "\(mb) MB") { "took \(Memory.text(Int($0) << 20)) of memory" }
        }
        for (p, m) in memory { let n = name(p); minute.memory[n] = max(minute.memory[n] ?? 0, m >> 20) }
        func busy(_ p: pid_t) -> Double { guard let a = lastGPU[p], let b = gpu[p] else { return 0 }; return max(0, b - a) / passed * 100 }
        total.gpu = ours.keys.filter { !hidden.contains($0) }.map(busy).reduce(0, +)
        let screen = busy(screenPID)
        judge("gpu", over: total.gpu > 60, for: 3, "Web pages", total.gpu, "\(Int(total.gpu))% GPU") { "kept the GPU \(Int($0))% busy" }
        judge("screen", over: screen > 50, for: 3, "Drawing the screen", screen, "\(Int(screen))% GPU") { "kept the GPU \(Int($0))% busy, other apps included" }
        judge("heat", over: heat >= 2, for: 1, "This Mac", Double(heat), "heat level \(heat)") { _ in "got hot and slowed down" }
        minute.gpu += total.gpu; minute.screen += screen; minute.milliwatts += energy / passed * 1000; minute.heat = max(minute.heat, heat); ticks += 1
        if ticks >= 6 { endMinute() }
        let gone = open.keys.filter { k in (k.hasPrefix("cpu") || k.hasPrefix("memory")) && use[pid_t(k.drop { !$0.isNumber }) ?? 0] == nil }; gone.forEach(close)
        DispatchQueue.main.async { if self.timer != nil { self.now = total } }
    }

    private func endMinute() {
        guard ticks > 0 else { return }
        let n = Double(ticks); func round(_ v: Double) -> Double { (v / n * 10).rounded() / 10 }
        minute.cpu = minute.cpu.mapValues(round).filter { $0.value >= 0.5 }; minute.memory = minute.memory.filter { $0.value >= 50 }
        minute.gpu = round(minute.gpu); minute.screen = round(minute.screen); minute.milliwatts = round(minute.milliwatts); minute.topCPU = minute.topCPU.rounded()
        waiting.append(Line(at: minuteStart, minute: minute)); minute = Minute(); ticks = 0; minuteStart = Date()
        if waiting.count >= 5 { flush() }       // the disk can sleep in between
    }

    static let graphics = "Web graphics"
    /// WebKit's helpers belong to the app that started them. Without that private lookup, only the open pages count.
    private static let owner: ((pid_t) -> pid_t)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
    private func findProcesses() {
        var list = [pid_t](repeating: 0, count: 4096); let n = Int(proc_listallpids(&list, Int32(list.count * 4)))
        let alive = Set(list.prefix(max(0, n))); ours = ours.filter { alive.contains($0.key) }; others.formIntersection(alive); hidden.formIntersection(alive)
        ours[getpid()] = "Parabola"
        guard let owner = Health.owner else { return }
        let me = owner(getpid())
        for p in alive where p > 0 && ours[p] == nil && !others.contains(p) {
            var b = [CChar](repeating: 0, count: 4096); let path = proc_pidpath(p, &b, 4096) > 0 ? String(cString: b) : ""
            if path.hasSuffix("/WindowServer") { screenPID = p }
            guard path.contains("com.apple.WebKit."), owner(p) == me else { others.insert(p); continue }
            ours[p] = path.contains("WebKit.GPU") ? Health.graphics : path.contains("Networking") ? "Network" : "Extensions and spare pages"
        }
    }

    private static let ticks: Double = { var t = mach_timebase_info(); mach_timebase_info(&t); return Double(t.numer) / Double(t.denom) / 1e9 }()
    static func usage(_ p: pid_t) -> (cpu: Double, energy: Double, memory: Int)? {
        var i = rusage_info_v6()
        let r = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V6, $0) } }
        return r == 0 ? (Double(i.ri_user_time + i.ri_system_time) * ticks, Double(i.ri_energy_nj) / 1e9, Int(i.ri_phys_footprint)) : nil
    }
    /// Seconds of GPU time so far, for the browser's processes and the one that draws the screen.
    private func gpuTime() -> [pid_t: Double] {
        var out: [pid_t: Double] = [:], cards: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &cards) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(cards) }
        while case let card = IOIteratorNext(cards), card != 0 {
            defer { IOObjectRelease(card) }
            var users: io_iterator_t = 0; guard IORegistryEntryGetChildIterator(card, kIOServicePlane, &users) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(users) }
            while case let u = IOIteratorNext(users), u != 0 {
                defer { IOObjectRelease(u) }
                func get(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(u, k as CFString, nil, 0)?.takeRetainedValue() }
                // "pid 415, WindowServer"
                guard let who = get("IOUserClientCreator") as? String, let p = pid_t(who.dropFirst(4).prefix { $0.isNumber }), ours[p] != nil || p == screenPID, let list = get("AppUsage") as? [[String: Any]] else { continue }
                out[p, default: 0] += list.reduce(0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0) } / 1e9
            }
        }
        return out
    }

    // MARK: Judging

    private struct Watch { var event: Event, peak: Double, over = 0, calm = 0, need: Int, text: (Double) -> String }
    private var open: [String: Watch] = [:], before: [String: [String]] = [:]
    /// A problem starts after `need` readings over the limit in a row, and ends after two under it.
    private func judge(_ key: String, over: Bool, for need: Int, _ who: String, _ value: Double, _ reading: String, _ text: @escaping (Double) -> String) {
        let line = Health.clock.string(from: Date()) + "  " + reading
        if var w = open[key] {
            if over { w.over += 1; w.calm = 0; w.peak = max(w.peak, value); w.text = text } else { w.calm += 1 }
            if w.event.detail.count < 40 { w.event.detail.append(line) }
            open[key] = w
            if w.calm >= 2 || w.calm > 0 && w.over < w.need { close(key) }
        } else if over {
            open[key] = Watch(event: Event(who: who, detail: (before[key] ?? []) + [line]), peak: value, over: 1, need: need, text: text)
            before[key] = nil
        } else { before[key] = Array(((before[key] ?? []) + [line]).suffix(3)) }
    }
    private func close(_ key: String) {
        guard let w = open.removeValue(forKey: key), w.over >= w.need else { return }
        var e = w.event; e.seconds = Double(w.over) * interval; e.what = w.text(w.peak); add(e)
    }
    private func closeAll() { open.keys.forEach(close); before = [:] }
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    // MARK: Keeping

    private var waiting: [Line] = []
    private static let day: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f }()
    private func flush() {
        guard !waiting.isEmpty else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970
        let data = waiting.compactMap { try? e.encode($0) }.reduce(into: Data()) { $0 += $1; $0.append(10) }; waiting = []
        let u = folder.appending(path: Health.day.string(from: Date()) + ".jsonl")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: data); try? h.close() } else { tidy(); try? data.write(to: u) }
    }
    private var files: [URL] { ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "jsonl" }.sorted { $0.path < $1.path } }
    private func tidy() {
        let oldest = Health.day.string(from: Date().addingTimeInterval(-Double(Health.days) * 86400))
        for f in files where f.deletingPathExtension().lastPathComponent < oldest { try? FileManager.default.removeItem(at: f) }
    }
    private func read() -> [Line] {
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        return files.flatMap { f in ((try? Data(contentsOf: f)) ?? Data()).split(separator: 10).compactMap { try? d.decode(Line.self, from: Data($0)) } }
    }

    // MARK: Report

    func report(_ done: @escaping (String) -> Void) { queue.async { [self] in 
            let going = open.values.filter { $0.over >= $0.need }.map { w in var e = w.event; e.seconds = Double(w.over) * interval; e.what = w.text(w.peak) + ", and still does"; return Line(event: e) }
            let t = write(read() + waiting + going); DispatchQueue.main.async { done(t) } } }
    private func write(_ lines: [Line]) -> String {
        let f = DateFormatter(); f.dateFormat = "d MMM HH:mm:ss"
        let minutes = lines.compactMap(\.minute), v = ProcessInfo.processInfo.operatingSystemVersionString
        var out = ["Parabola health report, \(f.string(from: Date())), macOS \(v)", "\(minutes.count) minutes recorded"]
        if let a = lines.first?.at { out[1] += " since " + f.string(from: a) }
        guard !minutes.isEmpty else { return (out + events(lines, f)).joined(separator: "\n") }
        func mean(_ k: (Minute) -> Double) -> String { String(format: "%.1f", minutes.map(k).reduce(0, +) / Double(minutes.count)) }
        out.append("Average: \(mean { $0.cpu.values.reduce(0, +) })% CPU, \(mean(\.gpu))% GPU, screen \(mean(\.screen))% GPU, \(mean(\.milliwatts)) mW, \(mean { Double($0.memory.values.reduce(0, +)) }) MB")
        var by: [String: (seconds: Double, most: Double, memory: Int, count: Int)] = [:]
        for m in minutes { for n in Set(m.cpu.keys).union(m.memory.keys) { var b = by[n] ?? (0, 0, 0, 0); let c = m.cpu[n] ?? 0; b.seconds += c * 0.6; b.most = max(b.most, c); b.memory = max(b.memory, m.memory[n] ?? 0); b.count += 1; by[n] = b } }
        out += ["", "Most CPU time (total, busiest minute, most memory, minutes loaded)"]
        out += by.sorted { $0.value.seconds > $1.value.seconds }.prefix(25).map { "\($0.key): \(Int($0.value.seconds)) s, \(Int($0.value.most))%, \($0.value.memory) MB, \($0.value.count) min" }
        return (out + events(lines, f)).joined(separator: "\n")
    }
    private func events(_ lines: [Line], _ f: DateFormatter) -> [String] {
        ["", "What happened"] + lines.compactMap(\.event).suffix(200).flatMap { e in
            ["\(f.string(from: e.at))  \(e.problem ? "!" : " ") \(e.who) \(e.what)" + (e.seconds >= 1 ? " (\(Int(e.seconds)) s)" : "")] + e.detail.map { "      " + $0 } }
    }
}
