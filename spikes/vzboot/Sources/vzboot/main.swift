// R2 spike: can a plain SwiftPM executable (no .app bundle, no launchd helper,
// no root, no entitlements) boot a Linux VM through Virtualization.framework?
// That is exactly what apple/containerization's macOS backend does
// (VZVirtualMachineManager "uses Apple's Virtualization framework directly;
// no extra binaries required"). Exit 0 only if the VM started AND the guest
// wrote to the virtio console.
import Foundation
import Virtualization

struct Opts {
    var kernel: String = ""
    var initrd: String = ""
    var cmd: String = "console=hvc0 rdinit=/init quiet loglevel=7"
    var seconds: Double = 20
    var cpus: Int = 2
    var memMB: Int = 512
}

func unameM() -> String {
    var u = utsname()
    uname(&u)
    return withUnsafeBytes(of: &u.machine) { r in
        String(cString: r.baseAddress!.assumingMemoryBound(to: CChar.self))
    }
}

func parseArgs() -> Opts {
    var o = Opts()
    let a = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < a.count {
        switch a[i] {
        case "--kernel": i += 1; o.kernel = a[i]
        case "--initrd": i += 1; o.initrd = a[i]
        case "--cmd": i += 1; o.cmd = a[i]
        case "--wait": i += 1; o.seconds = Double(a[i]) ?? o.seconds
        case "--mem": i += 1; o.memMB = Int(a[i]) ?? o.memMB
        default: FileHandle.standardError.write("unknown arg \(a[i])\n".data(using: .utf8)!)
        }
        i += 1
    }
    return o
}

func die(_ msg: String) -> Never {
    FileHandle.standardError.write("FAIL: \(msg)\n".data(using: .utf8)!)
    exit(1)
}

final class Flag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

let opts = parseArgs()
guard !opts.kernel.isEmpty, !opts.initrd.isEmpty else { die("need --kernel and --initrd") }
let fm = FileManager.default
guard fm.fileExists(atPath: opts.kernel) else { die("kernel not found: \(opts.kernel)") }
guard fm.fileExists(atPath: opts.initrd) else { die("initrd not found: \(opts.initrd)") }

print("spike: host=\(unameM()) pid=\(ProcessInfo.processInfo.processIdentifier) cpus=\(opts.cpus) memMB=\(opts.memMB)")
print("spike: VZVirtualMachine.isSupported=\(VZVirtualMachine.isSupported)")

let config = VZVirtualMachineConfiguration()
config.cpuCount = opts.cpus
config.memorySize = UInt64(opts.memMB) * 1024 * 1024

let loader = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: opts.kernel))
loader.commandLine = opts.cmd
loader.initialRamdiskURL = URL(fileURLWithPath: opts.initrd)
config.bootLoader = loader


// console needs TWO pipes: pIn carries host→guest keystrokes, pOut carries
// guest→host output. One pipe for both directions just loops back to us.
var pIn: [Int32] = [0, 0]
var pOut: [Int32] = [0, 0]
guard pipe(&pIn) == 0, pipe(&pOut) == 0 else { die("pipe() failed") }
let guestInputRead = FileHandle(fileDescriptor: pIn[0], closeOnDealloc: false)   // VZ reads keystrokes here
let guestOutputWrite = FileHandle(fileDescriptor: pOut[1], closeOnDealloc: false) // VZ writes guest output here
let consoleReadFD = pOut[0]                                                      // we read guest output here
let consoleWriteFH = FileHandle(fileDescriptor: pIn[1], closeOnDealloc: false)                                                      // we type into the guest here
let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: guestInputRead, fileHandleForWriting: guestOutputWrite)
config.serialPorts = [serial]
config.platform = VZGenericPlatformConfiguration()
if ProcessInfo.processInfo.environment["VZBOOT_NET"] != nil {
    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    config.networkDevices = [net]
    print("spike: NAT network device enabled")
}

do {
    try config.validate()
} catch {
    let e = error as NSError
    die("validate \(e.domain) code=\(e.code) \(e.localizedDescription)")
}
print("spike: configuration validated")

let queue = DispatchQueue(label: "vz")
nonisolated(unsafe) let vm = VZVirtualMachine(configuration: config, queue: queue)

let sawOutput = Flag()
let started = Flag()
let outFH: FileHandle? = try? FileHandle(forWritingTo: { () -> URL in
    let u = URL(fileURLWithPath: "guest-console.log")
    FileManager.default.createFile(atPath: u.path, contents: nil)
    return u
}())
DispatchQueue.global().async {
    let fd = consoleReadFD
    var buf = [UInt8](repeating: 0, count: 8192)
    var idle = 0
    while idle < 200 {  // stop after ~10s of silence
        let n = read(fd, &buf, buf.count)
        if n > 0 {
            let data = Data(buf[0..<n])
            FileHandle.standardOutput.write(data)
            outFH?.write(data)
            sawOutput.set()
            idle = 0
        } else if n == 0 {
            break
        } else {
            if errno != EAGAIN && errno != EINTR { break }
            idle += 1
            usleep(50_000)
        }
    }
}

let sem = DispatchSemaphore(value: 0)
if let send = ProcessInfo.processInfo.environment["VZBOOT_SEND"], !send.isEmpty {
    DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
        consoleWriteFH.write((send + "\n").data(using: .utf8)!)
    }
}
queue.async {
    vm.__start { error in
        if let error {
            let e = error as NSError
            print("\nspike: start() FAILED domain=\(e.domain) code=\(e.code)")
            print("spike: \(e.localizedDescription)")
            if let u = e.userInfo[NSUnderlyingErrorKey] { print("spike: underlying=\(u)") }
            sem.signal()
            return
        }
        started.set()
        print("\nspike: VM STARTED state=\(vm.state.rawValue)")
        DispatchQueue.global().asyncAfter(deadline: .now() + opts.seconds) {
            if vm.state == .running { vm.stop { _ in } }
            sem.signal()
        }
    }
}
sem.wait()

print("spike: done started=\(started.get()) sawConsole=\(sawOutput.get()) state=\(vm.state.rawValue)")
exit(started.get() && sawOutput.get() ? 0 : 2)
