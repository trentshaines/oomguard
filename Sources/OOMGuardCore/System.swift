import Darwin
import Foundation

/// The kernel's memory pressure level: what turns Activity Monitor's graph yellow or red,
/// and what jetsam itself acts on. macOS's equivalent of Linux PSI for our purposes.
public enum PressureLevel: Int, Comparable, Sendable, CustomStringConvertible {
    case normal = 1, warn = 2, critical = 4

    public static func < (a: PressureLevel, b: PressureLevel) -> Bool { a.rawValue < b.rawValue }
    public var description: String {
        switch self {
        case .normal: "normal"
        case .warn: "warn"
        case .critical: "critical"
        }
    }

    public static func current() -> PressureLevel {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 else { return .normal }
        return PressureLevel(rawValue: Int(value)) ?? (value > 4 ? .critical : .normal)
    }
}

/// One process, read straight from the kernel (no `ps`).
public struct ProcessInfoRecord: Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let pgid: Int32
    public let uid: UInt32
    public let name: String
    /// Controlling terminal, e.g. "ttys012", if any.
    public let tty: String?
    /// phys_footprint: Activity Monitor's "Memory", including compressed and swapped pages.
    public let footprint: UInt64
    /// Start time in microseconds: with the pid and the name, identifies one program run.
    public var started: UInt64 = 0
}

/// What a process was started with, as far as agent jobs need it.
public struct Launch: Sendable {
    public var executable = ""
    /// What an agent may be recognised by: `AgentNames.programs(in:)` of its arguments.
    var programs: [String] = []
    /// Its environment has a variable that coding agents set for the commands they run.
    public var markedByAgent = false
    /// The agent's id for the tool call that ran the command, if the agent passes one on.
    public var toolCall: String?
}

public enum System {
    /// All processes owned by `uid`.
    public static func processes(uid: UInt32 = getuid()) -> [ProcessInfoRecord] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled)).compactMap { pid in
            guard pid > 0, let info = bsdInfo(pid), info.pbi_uid == uid else { return nil }
            return ProcessInfoRecord(
                pid: pid, ppid: Int32(info.pbi_ppid), pgid: Int32(info.pbi_pgid), uid: info.pbi_uid,
                name: name(info), tty: ttyName(info.e_tdev), footprint: footprint(pid),
                started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
        }
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    /// Whether `target`, a process or (negative) a process group, still runs. Zombies do not count:
    /// `kill` accepts them until their parent, perhaps the agent, collects them.
    static func alive(_ target: Int32) -> Bool {
        if target < 0 { return kill(target, 0) == 0 }
        return bsdInfo(target).map { $0.pbi_status != UInt32(SZOMB) } ?? false
    }

    static func name(_ info: proc_bsdinfo) -> String {
        var copy = info
        let long = withUnsafeBytes(of: &copy.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return long.isEmpty ? withUnsafeBytes(of: &copy.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : long
    }

    static func ttyName(_ dev: UInt32) -> String? {
        guard dev != 0, dev != UInt32.max, let name = devname(dev_t(bitPattern: dev), S_IFCHR) else { return nil }
        let tty = String(cString: name)
        return tty.hasPrefix("?") ? nil : tty
    }

    public static func footprint(_ pid: Int32) -> UInt64 {
        var info = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return ok == 0 ? info.ri_phys_footprint : 0
    }

    /// argv of `pid`, via KERN_PROCARGS2. Empty if unreadable.
    public static func arguments(_ pid: Int32) -> [String] { startStrings(pid).arguments }

    static func launch(_ pid: Int32) -> Launch {
        let start = startStrings(pid)
        func variable(_ entry: String) -> String { String(entry.prefix { $0 != "=" }) }
        return Launch(
            executable: start.arguments.first ?? "",
            programs: AgentNames.programs(in: start.arguments),
            markedByAgent: start.environment.contains { KnownAgent.marks.contains(variable($0)) },
            toolCall: start.environment.first { KnownAgent.toolCalls.contains(variable($0)) }.map { String($0.drop { $0 != "=" }.dropFirst()) })
    }

    static func startStrings(_ pid: Int32) -> (arguments: [String], environment: [String]) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return ([], []) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return ([], []) }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }  // executable path
        while index < size, buffer[index] == 0 { index += 1 }  // padding
        func next() -> String {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            defer { index += 1 }
            return String(decoding: buffer[start..<index], as: UTF8.self)
        }
        var args: [String] = []
        while args.count < argc, index < size { args.append(next()) }
        while index < size, buffer[index] == 0 { index += 1 }  // left by a program that shortened its own title
        var environment: [String] = []
        while index < size, buffer[index] != 0 { environment.append(next()) }
        return (args, environment)
    }

    /// Runs a program and, unless told not to `wait`, returns its output.
    @discardableResult
    static func run(_ path: String, _ args: [String], wait: Bool = true) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        guard wait else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// A file that a process has open, as the kernel names it.
    struct OpenFile: Equatable {
        var path: String
        var device: UInt32
        var inode: UInt64
    }

    /// The regular file that `pid` has open for writing as `descriptor`, if it is one. A process can
    /// have any file it can read as standard error, so only one it writes to counts.
    static func standardErrorFile(_ pid: Int32, descriptor: Int32 = STDERR_FILENO) -> OpenFile? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
              info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { return nil }
        let status = info.pvip.vip_vi.vi_stat
        guard status.vst_mode & S_IFMT == S_IFREG else { return nil }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return OpenFile(path: path, device: status.vst_dev, inode: status.vst_ino)
    }

    /// Appends `text` to `file`, unless its path now names another file than the one the process has open.
    /// The open does not wait: a pipe with no reader at that path would hold the guard.
    static func append(_ text: String, to file: OpenFile) {
        let fd = open(file.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              UInt32(bitPattern: status.st_dev) == file.device, status.st_ino == file.inode else { return }
        _ = text.withCString { write(fd, $0, strlen($0)) }
    }
}

/// One raw reading of what the kernel runs out of. See docs/RESEARCH.md for why these and
/// not the pressure level: the compressor limits count data in RAM and in swap, and the
/// kernel declares memory exhausted at 98% of either.
public struct Signals: Equatable, Sendable {
    public var time: Double
    /// Compressor segments in use / limit.
    public var segments: Double
    /// Compressed pages / limit.
    public var pages: Double
    public var swapUsed: UInt64
    /// Room left for swap: free disk on the VM volume plus unused swapfile space, capped by
    /// macOS's limit of 100 swapfiles of 1GB. Nil when a reading failed.
    public var headroom: UInt64?
    public var ram: UInt64
    /// Cumulative swap-ins; its rate is the closest thing macOS has to a thrashing gauge.
    public var swapins: UInt64
    public var pressure: PressureLevel
    /// kern.memorystatus_level, recorded for comparison only.
    public var level: Int

    /// False if this macOS offers none of the compressor counts, so an occupancy of 0 means nothing.
    public var compressorReadable = true

    public var occupancy: Double { max(segments, pages) }

    public init(time: Double, segments: Double, pages: Double, swapUsed: UInt64, headroom: UInt64?, ram: UInt64,
                swapins: UInt64 = 0, pressure: PressureLevel = .normal, level: Int = 0) {
        self.time = time; self.segments = segments; self.pages = pages; self.swapUsed = swapUsed
        self.headroom = headroom; self.ram = ram; self.swapins = swapins; self.pressure = pressure; self.level = level
    }
}

extension System {
    static let swapFileCap: UInt64 = 100 << 30

    /// The room left for swap, or nil when a reading failed: an unknown room is no full disk.
    static func swapRoom(diskFree: UInt64?, swap: xsw_usage?) -> UInt64? {
        guard let diskFree, let swap else { return nil }
        let fileRoom = swapFileCap > swap.xsu_used ? swapFileCap - swap.xsu_used : 0
        return min(diskFree + swap.xsu_avail, fileRoom)
    }

    static func sysctlNumber(_ name: String) -> UInt64 { sysctlValue(name) ?? 0 }

    /// Reads a 4- or 8-byte integer sysctl without allocating; nil if this macOS does not have it.
    static func sysctlValue(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return size == 4 ? value & 0xFFFF_FFFF : value
    }

    /// How full the compressor is, as fractions of its two limits; nil for what cannot be read.
    public struct Compressor: Equatable, Sendable {
        public var segments: Double?
        public var pages: Double?
        /// The kernel gives no count of segments in use, so `segments` was worked out from their size.
        public var segmentsEstimated = false
        public var readable: Bool { segments != nil || pages != nil }
    }

    /// macOS 26 renamed the compressor's sysctls and added a count of segments in use. Before that
    /// only the limit is there, so the count is estimated: compressed memory, in RAM and in swap,
    /// divided by what a segment holds. Partly filled segments make the real count a little higher.
    static func compressor(read: (String) -> UInt64?, inRAM: UInt64, swapUsed: UInt64) -> Compressor {
        func fraction(_ used: UInt64?, _ limit: UInt64?) -> Double? {
            guard let used, let limit, limit > 0 else { return nil }
            return Double(used) / Double(limit)
        }
        var c = Compressor()
        c.pages = fraction(read("vm.compressor.pages_compressed"), read("vm.compressor.pages_compressed_limit"))
            ?? fraction(read("vm.compressor_segment_pages_compressed"), read("vm.compressor_segment_pages_compressed_limit"))
        c.segments = fraction(read("vm.compressor.segment.total"), read("vm.compressor.segment.limit"))
        if c.segments == nil, let size = read("vm.compressor_segment_buffer_size"), size > 0 {
            c.segments = fraction((inRAM + swapUsed) / size, read("vm.compressor_segment_limit"))
            c.segmentsEstimated = c.segments != nil
        }
        return c
    }

    /// Bytes of RAM the compressor occupies, and swap-ins since boot.
    static func vmStatistics() -> (compressorBytes: UInt64, swapins: UInt64) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (UInt64(stats.compressor_page_count) * UInt64(getpagesize()), stats.swapins)
    }
    /// `mach_host_self` adds a reference to the port on every call, so it is asked for once.
    private static let host = mach_host_self()

    public static func compressor() -> Compressor {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return compressor(read: sysctlValue, inRAM: vmStatistics().compressorBytes, swapUsed: swap.xsu_used)
    }

    public static func signals() -> Signals {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapRead = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
        var fs = statfs()
        let diskFree = statfs("/System/Volumes/VM", &fs) == 0 ? UInt64(fs.f_bavail) * UInt64(fs.f_bsize) : nil
        let vm = vmStatistics()
        let compressor = compressor(read: sysctlValue, inRAM: vm.compressorBytes, swapUsed: swap.xsu_used)
        var signals = Signals(
            time: Date().timeIntervalSince1970,
            segments: compressor.segments ?? 0, pages: compressor.pages ?? 0,
            swapUsed: swap.xsu_used, headroom: swapRoom(diskFree: diskFree, swap: swapRead ? swap : nil),
            ram: sysctlNumber("hw.memsize"), swapins: sysctlValue("vm.compressor.swapper.swapins_total") ?? vm.swapins,
            pressure: PressureLevel.current(), level: Int(sysctlNumber("kern.memorystatus_level")))
        signals.compressorReadable = compressor.readable
        return signals
    }
}

// Private but exported by libsystem since macOS 10.11; the kernel applies it without a
// privilege check (bsd/kern/kern_exec.c). Used by launchd to place jobs in jetsam bands.
// Looked up at run time so that a macOS without it degrades instead of failing to launch.
private typealias SetJetsam = @convention(c) (
    UnsafeMutablePointer<posix_spawnattr_t?>, Int16, Int32, Int32, Int32) -> Int32
private let setJetsam: SetJetsam? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "posix_spawnattr_setjetsam_ext")
    .map { unsafeBitCast($0, to: SetJetsam.self) }

// memorystatus_control(MEMORYSTATUS_CMD_GET_PRIORITY_LIST): root only, even for oneself.
private typealias MemorystatusControl = @convention(c) (UInt32, Int32, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
private let memorystatusControl: MemorystatusControl? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "memorystatus_control")
    .map { unsafeBitCast($0, to: MemorystatusControl.self) }

public enum Spawn {
    static let useEffectivePriority: Int16 = 0x1
    static let memlimitActiveFatal: Int16 = 0x4
    static let memlimitInactiveFatal: Int16 = 0x8
    public static let defaultBand: Int32 = 180  // JETSAM_PRIORITY_DEFAULT

    /// Whether this macOS still exports the private call that bands and memory caps rely on.
    public static var available: Bool { setJetsam != nil }

    /// Replaces this process with `arguments` (argv[0] is looked up on PATH), placed in jetsam
    /// `band` and, if `limitMB` is given, under a kernel-enforced fatal memory limit: the kernel
    /// kills the process the moment its footprint passes the limit, with no help from userspace.
    /// The limit is per process and is not inherited by children. Returns only on failure.
    public static func exec(_ arguments: [String], band: Int32 = defaultBand, limitMB: Int32? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        guard let setJetsam else { return ENOTSUP }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETEXEC))
        var flags = useEffectivePriority
        if limitMB != nil { flags |= memlimitActiveFatal | memlimitInactiveFatal }
        let rc = setJetsam(&attr, flags, band, limitMB ?? -1, limitMB ?? -1)
        guard rc == 0 else { return rc }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        var pid: pid_t = 0
        return posix_spawnp(&pid, arguments[0], nil, &attr, &argv, &envp)
    }

    /// The jetsam band a process is in, or nil when it can't be read (that needs root).
    public static func band(of pid: pid_t) -> Int32? {
        // memorystatus_priority_entry_t: pid, priority, user_data, limit, state
        struct Entry { var pid: Int32 = 0; var priority: Int32 = 0; var userData: UInt64 = 0; var limit: Int32 = 0; var state: UInt32 = 0 }
        var entry = Entry()
        guard let memorystatusControl,
              memorystatusControl(1, pid, 0, &entry, MemoryLayout<Entry>.size) > 0, entry.pid == pid else { return nil }
        return entry.priority
    }
}
