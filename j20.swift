// Live viewer for the J20 ring (Bluetooth LE, 248A:8251).
// Listens to the J20 only, never to other keyboards or mice. The "Block" switch takes the ring
// exclusively, so it stops driving the Mac; macOS gives it back when the switch goes off or the app quits.
// Sends no output or feature reports, and writes nothing to the vendor characteristics
// (AE01/AE03/AE10/AE41): on Jieli chips those may be firmware update. Subscribing to notifications is all it does.
import AppKit
import CoreBluetooth
import IOKit.hid
import SwiftUI

let vendorID = 0x248A, productID = 0x8251

// MARK: - Naming

func usageName(_ page: Int, _ usage: Int) -> String {
    switch (page, usage) {
    case (9, 1): return "Left button"
    case (9, 2): return "Right button"
    case (9, 3): return "Middle button"
    case (9, _): return "Button \(usage)"
    case (1, 0x30): return "X"
    case (1, 0x31): return "Y"
    case (1, 0x38): return "Wheel"
    case (7, 0xE0...0xE7):
        return ["L-Ctrl", "L-Shift", "L-Option", "L-Cmd", "R-Ctrl", "R-Shift", "R-Option", "R-Cmd"][usage - 0xE0]
    case (7, 0x04...0x1D): return "Key " + String(UnicodeScalar(UInt8(65 + usage - 4)))
    case (7, 0x28): return "Key Return"
    case (7, 0x29): return "Key Escape"
    case (7, 0x2A): return "Key Backspace"
    case (7, 0x2B): return "Key Tab"
    case (7, 0x2C): return "Key Space"
    case (7, 0x4B): return "Key PageUp"
    case (7, 0x4E): return "Key PageDown"
    case (7, 0x4F): return "Key Right"
    case (7, 0x50): return "Key Left"
    case (7, 0x51): return "Key Down"
    case (7, 0x52): return "Key Up"
    case (12, 0x32): return "Sleep"
    case (12, 0x40): return "Menu"
    case (12, 0x6F): return "Brightness up"
    case (12, 0x70): return "Brightness down"
    case (12, 0xB5): return "Next track"
    case (12, 0xB6): return "Previous track"
    case (12, 0xCD): return "Play/Pause"
    case (12, 0xE9): return "Volume up"
    case (12, 0xEA): return "Volume down"
    case (12, 0x223): return "Home"
    case (12, 0x224): return "Back"
    case (12, 0x22D): return "Zoom in"
    case (12, 0x22E): return "Zoom out"
    case (12, 0x22F): return "Zoom axis"
    case (12, 0x238): return "Pan"
    default: return String(format: "page 0x%02X usage 0x%02X", page, usage)
    }
}

// MARK: - Model

/// When a HID event happened. Callbacks can arrive in a batch, so the time they run is not good enough.
func date(ofStamp stamp: UInt64) -> Date {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
    let ago = Double(Int64(mach_absolute_time()) - Int64(stamp)) * Double(tb.numer) / Double(tb.denom) / 1e9
    return Date().addingTimeInterval(-ago)
}

struct Gesture: Identifiable {
    let id: Int
    let start: Date
    var last: Date
    var steps: [String] = []
    var points: [CGPoint] = [.zero]
    var wheel = 0, pan = 0, zoom = 0
    var vendor = false
    var label = ""

    var summary: String {
        var parts = steps
        let end = points.last!
        if points.count > 1 { parts.append("move (\(Int(end.x)), \(Int(end.y))) in \(points.count - 1) reports") }
        if wheel != 0 { parts.append("wheel \(wheel)") }
        if pan != 0 { parts.append("pan \(pan)") }
        if zoom != 0 { parts.append("zoom \(zoom)") }
        return parts.joined(separator: ", ")
    }
    var ms: Int { Int((last.timeIntervalSince(start) * 1000).rounded()) }
}

final class Model: ObservableObject {
    @Published var gestures: [Gesture] = []
    @Published var held: Set<String> = []
    @Published var raw: [String] = []
    @Published var hidStatus = "starting"
    @Published var bleStatus = "starting"
    @Published var blocked = false
    var setBlocked: (Bool) -> Void = { _ in }
    let headless: Bool
    private var log: FileHandle?
    private(set) var logPath = ""
    private var nextID = 1
    private var downAt: [String: Date] = [:]
    /// Quiet time that ends a gesture. Long enough to keep a double-tap together.
    private let gap = 0.45

    init(headless: Bool, logging: Bool) {
        self.headless = headless
        guard logging else { return }
        // Launched as an app the working directory is /, so log beside J20.app instead.
        let bundle = Bundle.main.bundleURL
        let dir = (bundle.pathExtension == "app" ? bundle.deletingLastPathComponent().path
                                                 : FileManager.default.currentDirectoryPath) + "/logs"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"
        logPath = "\(dir)/\(f.string(from: Date())).jsonl"
        if FileManager.default.createFile(atPath: logPath, contents: nil) { log = FileHandle(forWritingAtPath: logPath) }
        if log == nil { FileHandle.standardError.write(Data("cannot write \(logPath)\n".utf8)) }
    }

    func record(_ kind: String, _ fields: [String: Any]) {
        var o = fields
        o["t"] = Date().timeIntervalSince1970; o["kind"] = kind
        guard var d = try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys) else { return }
        d.append(10)
        log?.write(d)
        if headless { FileHandle.standardOutput.write(d) }
    }

    func setHID(_ s: String) { hidStatus = s; record("hid-status", ["text": s]) }
    func setBLE(_ s: String) { bleStatus = s; record("ble-status", ["text": s]) }

    func report(_ bytes: [UInt8], source: String) {
        let hex = bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
        record("report", ["source": source, "hex": hex])
        raw.insert("\(source)  \(hex)", at: 0)
        if raw.count > 200 { raw.removeLast() }
    }

    private func touch(_ now: Date = Date(), _ change: (inout Gesture) -> Void) {
        // A held button keeps its gesture open however long the hold lasts.
        if let g = gestures.first, now.timeIntervalSince(g.last) < gap || !held.isEmpty {
            gestures[0].last = now
        } else {
            gestures.insert(Gesture(id: nextID, start: now, last: now), at: 0); nextID += 1
            if gestures.count > 200 { gestures.removeLast() }
        }
        change(&gestures[0])
    }

    private var lastMove: UInt64 = 0
    /// X and Y from one report share a timestamp, so they become one point.
    private func move(_ g: inout Gesture, dx: Int, dy: Int, at stamp: UInt64) {
        let p = g.points.last!, q = CGPoint(x: p.x + CGFloat(dx), y: p.y + CGFloat(dy))
        if stamp == lastMove, g.points.count > 1 { g.points[g.points.count - 1] = q } else { g.points.append(q) }
        lastMove = stamp
    }

    func value(page: Int, usage: Int, value v: Int, stamp: UInt64 = mach_absolute_time()) {
        let when = date(ofStamp: stamp)
        // Array slots and padding carry no usable meaning; the raw report still shows them.
        guard usage > 0, usage != 0xFFFF_FFFF, !(page == 7 && usage < 4) else { return }
        let name = usageName(page, usage)
        let relative = (page == 1 && [0x30, 0x31, 0x38].contains(usage)) || (page == 12 && [0x22F, 0x238].contains(usage))
        if relative {
            guard v != 0 else { return }
            record("value", ["name": name, "value": v])
            touch(when) { g in
                switch name {
                case "X": move(&g, dx: v, dy: 0, at: stamp)
                case "Y": move(&g, dx: 0, dy: v, at: stamp)
                case "Wheel": g.wheel += v
                case "Pan": g.pan += v
                default: g.zoom += v
                }
            }
            return
        }
        if v != 0 {
            guard !held.contains(name) else { return }
            record("value", ["name": name, "value": v])
            touch(when) { $0.steps.append("\(name) down") }
            held.insert(name); downAt[name] = when
        } else {
            guard held.contains(name) else { return }
            record("value", ["name": name, "value": 0])
            let ms = Int((when.timeIntervalSince(downAt[name] ?? when) * 1000).rounded())
            touch(when) { g in
                if let i = g.steps.lastIndex(of: "\(name) down") { g.steps[i] = "\(name) \(ms) ms" }
            }
            held.remove(name)
        }
    }

    func vendor(_ bytes: [UInt8], from uuid: String) {
        report(bytes, source: "BLE \(uuid)")
        touch { $0.vendor = true; $0.steps.append("BLE \(uuid) message") }
    }

    func disconnected() { held.removeAll(); downAt.removeAll(); setHID("J20 disconnected; waiting for it") }

    func label(_ id: Int, _ text: String) {
        guard let i = gestures.firstIndex(where: { $0.id == id }) else { return }
        gestures[i].label = text
    }
    func saveLabel(_ g: Gesture) {
        record("label", ["gesture": g.id, "label": g.label, "summary": g.summary, "start": g.start.timeIntervalSince1970])
    }
}

// MARK: - HID

final class HID {
    let model: Model
    private var mgr: IOHIDManager!
    private var buffers: [UnsafeMutablePointer<UInt8>] = []
    private var asked = false
    init(_ m: Model) { model = m }

    /// Reopen the ring, exclusively or shared. Falls back to shared if macOS refuses.
    func setBlocked(_ on: Bool) {
        if let mgr {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            self.mgr = nil
        }
        model.held.removeAll()
        model.blocked = on
        start()
    }

    func start() {
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            if !asked {
                asked = true
                model.setHID("needs Input Monitoring permission")
                IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)  // system prompt, first time only
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.start() }
            return
        }
        guard mgr == nil else { return }
        let options = IOOptionBits(model.blocked ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, options)
        self.mgr = mgr
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, d in
            Unmanaged<HID>.fromOpaque(ctx!).takeUnretainedValue().attach(d)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { ctx, _, _, _ in
            Unmanaged<HID>.fromOpaque(ctx!).takeUnretainedValue().model.disconnected()
        }, ctx)
        IOHIDManagerRegisterInputValueCallback(mgr, { ctx, _, _, v in
            let e = IOHIDValueGetElement(v)
            guard IOHIDValueGetLength(v) <= 8 else { return }
            Unmanaged<HID>.fromOpaque(ctx!).takeUnretainedValue().model.value(
                page: Int(IOHIDElementGetUsagePage(e)), usage: Int(IOHIDElementGetUsage(e)), value: IOHIDValueGetIntegerValue(v),
                stamp: IOHIDValueGetTimeStamp(v))
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        model.setHID("waiting for the J20")
        let r = IOHIDManagerOpen(mgr, options)
        model.record("open", ["blocked": model.blocked, "result": "0x" + String(UInt32(bitPattern: r), radix: 16)])
        if r != kIOReturnSuccess, model.blocked {
            setBlocked(false)
            model.setHID("macOS refused to block the ring (0x" + String(UInt32(bitPattern: r), radix: 16) + ")")
        } else if r != kIOReturnSuccess { model.setHID("open failed: 0x" + String(UInt32(bitPattern: r), radix: 16)) }
    }

    private func attach(_ d: IOHIDDevice) {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64); buffers.append(buf)
        IOHIDDeviceRegisterInputReportCallback(d, buf, 64, { ctx, _, _, _, _, p, n in
            Unmanaged<HID>.fromOpaque(ctx!).takeUnretainedValue().model.report(
                Array(UnsafeBufferPointer(start: p, count: n)), source: "HID")
        }, ctx)
        model.setHID(model.blocked ? "listening, ring blocked from the Mac" : "listening")
        // Feature report 0x0A is the only HID-level setting the descriptor declares. Read it, never set it.
        var out = [UInt8](repeating: 0, count: 8); var n = out.count
        let r = IOHIDDeviceGetReport(d, kIOHIDReportTypeFeature, 0x0A, &out, &n)
        model.record("feature-0a", r == kIOReturnSuccess
            ? ["hex": out.prefix(n).map { String(format: "%02x", $0) }.joined(separator: " ")]
            : ["error": "0x" + String(UInt32(bitPattern: r), radix: 16)])
    }
}

// MARK: - Vendor Bluetooth notifications

final class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let model: Model
    private var central: CBCentralManager!, ring: CBPeripheral?
    init(_ m: Model) { model = m; super.init() }
    func start() { central = CBCentralManager(delegate: self, queue: .main) }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { model.setBLE("Bluetooth unavailable (state \(c.state.rawValue))"); return }
        find()
    }
    private func find() {
        guard central.state == .poweredOn else { return }
        ring = central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "180F")]).first { $0.name == "J20" }
        guard let ring else {
            if bleIdle { model.setBLE("J20 not connected"); bleIdle = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.find() }
            return
        }
        bleIdle = true
        ring.delegate = self
        central.connect(ring)
    }
    private var bleIdle = true

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        subscribed = 0
        p.discoverServices(["AE30", "AE40"].map { CBUUID(string: $0) })
    }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        model.setBLE("connect failed: \(error?.localizedDescription ?? "?")")
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { find() }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { model.setBLE(error.localizedDescription) }
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] where !ch.properties.isDisjoint(with: [.notify, .indicate]) {
            p.setNotifyValue(true, for: ch)
        }
    }
    private var subscribed = 0
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        if let error { model.setBLE("\(ch.uuid): \(error.localizedDescription)"); return }
        subscribed += 1
        model.setBLE("listening on \(subscribed) vendor channels")
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let v = ch.value { model.vendor([UInt8](v), from: ch.uuid.uuidString) }
    }
}

// MARK: - Window

struct Trail: View {
    let points: [CGPoint]
    var body: some View {
        Canvas { ctx, size in
            let xs = points.map(\.x), ys = points.map(\.y)
            let span = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!, 40)
            let k = (min(size.width, size.height) - 24) / span
            let mid = CGPoint(x: (xs.max()! + xs.min()!) / 2, y: (ys.max()! + ys.min()!) / 2)
            func at(_ p: CGPoint) -> CGPoint {
                CGPoint(x: size.width / 2 + (p.x - mid.x) * k, y: size.height / 2 + (p.y - mid.y) * k)
            }
            var path = Path(); path.addLines(points.map(at))
            ctx.stroke(path, with: .color(.accentColor), lineWidth: 2)
            func dot(_ p: CGPoint, _ c: Color) {
                let q = at(p); ctx.fill(Path(ellipseIn: CGRect(x: q.x - 4, y: q.y - 4, width: 8, height: 8)), with: .color(c))
            }
            dot(points.first!, .green); dot(points.last!, .red)
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Text("J20 ring").font(.title2.bold())
                Text("Input: \(model.hidStatus)")
                Text("Vendor Bluetooth: \(model.bleStatus)")
            }.foregroundStyle(.secondary)
            Toggle("Block the ring from controlling this Mac (still shown here)",
                   isOn: Binding(get: { model.blocked }, set: { model.setBlocked($0) }))
                .toggleStyle(.switch)
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Held now").font(.headline)
                    Text(model.held.isEmpty ? "nothing" : model.held.sorted().joined(separator: " + "))
                        .font(.title3).foregroundStyle(model.held.isEmpty ? .secondary : .primary)
                    Text("Last movement (green start, red end)").font(.headline)
                    Trail(points: model.gestures.first?.points ?? [.zero]).frame(width: 260, height: 260)
                    Text("Raw reports").font(.headline)
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(Array(model.raw.prefix(60).enumerated()), id: \.offset) { Text($0.element) }
                        }.font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }.frame(width: 300)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Gestures, newest first. Type what you pressed, then Return.").font(.headline)
                    List(model.gestures) { g in
                        HStack(alignment: .firstTextBaseline) {
                            Text("#\(g.id)").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                            VStack(alignment: .leading) {
                                Text(g.summary).lineLimit(4).textSelection(.enabled)
                                Text("\(g.ms) ms").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            TextField("what you pressed", text: Binding(get: { g.label }, set: { model.label(g.id, $0) }))
                                .textFieldStyle(.roundedBorder).frame(width: 180)
                                .onSubmit { model.saveLabel(g) }
                        }
                    }
                }
            }
            Text(model.logPath.isEmpty ? "Demo: nothing is logged" : "Log: \(model.logPath)")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }.padding(16).frame(minWidth: 900, minHeight: 640).background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Start

func demo(_ m: Model) {
    m.setHID("demo"); m.setBLE("demo")
    var t = 0.2
    func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
    at(0) { m.value(page: 12, usage: 0xE9, value: 1) }          // a tap
    at(0.08) { m.value(page: 12, usage: 0xE9, value: 0) }
    at(0.8) { m.value(page: 9, usage: 1, value: 1) }             // a long hold must stay one gesture
    at(1.0) { m.value(page: 9, usage: 1, value: 0) }
    at(0.8) { m.value(page: 9, usage: 1, value: 1) }             // a swipe sent as button + moves
    let base = mach_absolute_time()
    for i in 0..<20 {
        at(0.01) { m.report([3, 1, 0, 0xF8, 0x0F, UInt8(i), 0, 0], source: "HID"); m.value(page: 1, usage: 0x31, value: -8, stamp: base + UInt64(i)); m.value(page: 1, usage: 0x30, value: i % 3 - 1, stamp: base + UInt64(i)) }
    }
    at(0.01) { m.value(page: 9, usage: 1, value: 0) }
    at(0.2) { for g in m.gestures.reversed() { print("#\(g.id) \(g.summary) [\(g.ms) ms]") }; fflush(stdout) }
}

@main
struct Main {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let headless = args.first == "--headless", isDemo = args.first == "--demo"
        let model = Model(headless: headless, logging: !isDemo)
        let hid = HID(model), ble = BLE(model)
        model.setBlocked = { [unowned hid] in hid.setBlocked($0) }
        if args.contains("--block") { model.blocked = true }
        if isDemo { model.setBlocked = { model.blocked = $0 }; demo(model) } else { hid.start(); ble.start() }
        if args.contains("--block-test") {  // flips the switch: on at 3 s, off at 6 s, on at 9 s
            for (t, on) in [(3.0, true), (6.0, false), (9.0, true)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { model.setBlocked(on) }
            }
        }
        if headless {
            RunLoop.main.run(until: Date().addingTimeInterval(args.count > 1 ? Double(args[1]) ?? 60 : 60))
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "J20 ring"
        w.contentView = NSHostingView(rootView: ContentView(model: model))
        w.center(); w.makeKeyAndOrderFront(nil)
        if isDemo, args.count > 1 {  // --demo shot.png: save a picture of the window and quit
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                let v = w.contentView!, rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                v.cacheDisplay(in: v.bounds, to: rep)
                try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[1]))
                exit(0)
            }
        }
        let delegate = Quit(); app.delegate = delegate
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime((hid, ble, delegate)) { app.run() }
    }
}
final class Quit: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}
