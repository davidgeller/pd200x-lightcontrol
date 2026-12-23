// RingLight: a menu bar control for the Maono PD200X's LED ring.
//
// Talks to the mic directly over USB HID. No Maono software, no dependencies.
// It only ever writes the four lighting registers listed in `Reg`.
//
// Protocol credit: github.com/letopg/pd200x-linux (PROTOCOL.md) and
// github.com/advnpzn/pd200x (MIT).

import Foundation
import IOKit
import IOKit.hid
import ServiceManagement
import SwiftUI

// MARK: - Protocol

enum Reg {
    static let light: UInt16 = 0x2036       // 0 or 1
    static let brightness: UInt16 = 0x2037  // 0 to 100
    static let color: UInt16 = 0x2038       // index into ringColors
    static let muteLink: UInt16 = 0x2039    // 0 or 1; can be written but not read back
}

enum PacketType {
    static let ack: UInt8 = 2
    static let write: UInt8 = 3
    static let read: UInt8 = 4
    static let readRange: UInt8 = 6
}

enum Packet {
    static let reportID: UInt8 = 0x4B
    static let size = 64

    /// 4B C4 len 00 00 type [words, little endian] [checksum, little endian], zero padded.
    static func build(type: UInt8, words: [UInt16]) -> [UInt8] {
        var body: [UInt8] = [0xC4, UInt8(7 + words.count * 2), 0, 0, type]
        for word in words {
            body.append(UInt8(word & 0xFF))
            body.append(UInt8(word >> 8))
        }
        let sum = checksum(body)
        var packet: [UInt8] = [reportID]
        packet += body
        packet.append(UInt8(sum & 0xFF))
        packet.append(UInt8(sum >> 8))
        packet += [UInt8](repeating: 0, count: size - packet.count)
        return packet
    }

    static func parse(_ raw: [UInt8]) -> (type: UInt8, words: [UInt16])? {
        // Tolerate the report ID being present or already stripped.
        let bytes: [UInt8] = raw.first == reportID ? Array(raw.dropFirst()) : raw
        guard bytes.count >= 7, bytes[0] == 0xC4 else { return nil }
        let length = Int(bytes[1])
        guard length >= 7, length <= bytes.count else { return nil }
        let body = Array(bytes[0..<(length - 2)])
        let expected = UInt16(bytes[length - 2]) | (UInt16(bytes[length - 1]) << 8)
        guard checksum(body) == expected else { return nil }

        var words: [UInt16] = []
        var i = 5
        while i + 1 < body.count {
            words.append(UInt16(body[i]) | (UInt16(body[i + 1]) << 8))
            i += 2
        }
        return (type: body[4], words: words)
    }

    private static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt16 = 0
        for byte in bytes { sum = sum &+ UInt16(byte) }
        return 0 &- sum
    }
}

struct RingColor: Identifiable {
    let id: Int
    let name: String
    let color: Color
}

let ringColors: [RingColor] = [
    RingColor(id: 0, name: "White", color: .white),
    RingColor(id: 1, name: "Red", color: .red),
    RingColor(id: 2, name: "Orange", color: .orange),
    RingColor(id: 3, name: "Yellow", color: .yellow),
    RingColor(id: 4, name: "Green", color: .green),
    RingColor(id: 5, name: "Cyan", color: .cyan),
    RingColor(id: 6, name: "Blue", color: .blue),
    RingColor(id: 7, name: "Pink", color: .pink),
    RingColor(id: 8, name: "Wave", color: .clear),
    RingColor(id: 9, name: "Rainbow", color: .clear),
]

// MARK: - Mic connection

final class Ring: ObservableObject {
    static let vendorID = 0x352F
    static let productID = 0x0104

    @Published private(set) var connected = false
    @Published private(set) var isOn = false
    @Published private(set) var brightness = 0
    @Published private(set) var color = 0
    @Published private(set) var offWhenMuted = UserDefaults.standard.bool(forKey: "offWhenMuted")
    @Published private(set) var onAir = false
    @Published private(set) var problem: String?

    /// True once the mic has reported its actual state at least once.
    private(set) var synced = false

    private let manager: IOHIDManager
    private var device: IOHIDDevice?
    private let usbQueue = DispatchQueue(label: "ringlight.usb")

    private var pending: [UInt16: UInt16] = [:]
    private var flushScheduled = false
    private var lastChange = Date.distantPast
    private var beforeOnAir: (isOn: Bool, brightness: Int, color: Int)?

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDVendorIDKey: Ring.vendorID,
            kIOHIDProductIDKey: Ring.productID,
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<Ring>.fromOpaque(context).takeUnretainedValue().attached(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<Ring>.fromOpaque(context).takeUnretainedValue().detached(device)
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, _, _, _, _, report, length in
            guard let context = context else { return }
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            Unmanaged<Ring>.fromOpaque(context).takeUnretainedValue().received(bytes)
        }, context)

        // Common modes keep replies flowing while the slider is being dragged.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    // MARK: Changes from the user

    func setOn(_ on: Bool) {
        onAir = false
        isOn = on
        queue(Reg.light, on ? 1 : 0)
    }

    func setBrightness(_ value: Int) {
        let clamped = min(max(value, 0), 100)
        guard clamped != brightness else { return }
        onAir = false
        brightness = clamped
        queue(Reg.brightness, UInt16(clamped))
    }

    func setColor(_ index: Int) {
        guard ringColors.indices.contains(index) else { return }
        onAir = false
        color = index
        queue(Reg.color, UInt16(index))
        if !isOn {
            isOn = true
            queue(Reg.light, 1)
        }
    }

    func setOffWhenMuted(_ enabled: Bool) {
        offWhenMuted = enabled
        UserDefaults.standard.set(enabled, forKey: "offWhenMuted")
        queue(Reg.muteLink, enabled ? 1 : 0)
    }

    /// Full-brightness red; turning it off restores whatever was showing before.
    func setOnAir(_ enabled: Bool) {
        if enabled {
            beforeOnAir = (isOn: isOn, brightness: brightness, color: color)
            show(isOn: true, brightness: 100, color: 1)
        } else if let previous = beforeOnAir {
            show(isOn: previous.isOn, brightness: previous.brightness, color: previous.color)
        }
        onAir = enabled
    }

    private func show(isOn: Bool, brightness: Int, color: Int) {
        self.isOn = isOn
        self.brightness = brightness
        self.color = color
        queue(Reg.color, UInt16(color))
        queue(Reg.brightness, UInt16(brightness))
        queue(Reg.light, isOn ? 1 : 0)
    }

    // MARK: USB

    /// Collects changes for 50 ms so dragging the slider doesn't flood the mic.
    private func queue(_ register: UInt16, _ value: UInt16) {
        problem = nil
        pending[register] = value
        lastChange = Date()
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        var words: [UInt16] = []
        for (register, value) in pending.sorted(by: { $0.key < $1.key }) {
            words.append(register)
            words.append(value)
        }
        pending.removeAll()
        send(PacketType.write, words)
        // Read back, so the menu shows what the mic really did.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refresh()
        }
    }

    func refresh() {
        send(PacketType.readRange, [Reg.light, 3])
    }

    private func send(_ type: UInt8, _ words: [UInt16]) {
        guard let device = device else { return }
        let packet = Packet.build(type: type, words: words)
        usbQueue.async { [weak self] in
            let result = packet.withUnsafeBufferPointer { buffer in
                IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(Packet.reportID),
                                     buffer.baseAddress!, buffer.count)
            }
            guard result != kIOReturnSuccess else { return }
            DispatchQueue.main.async {
                self?.problem = "Couldn't send to the mic (\(Ring.hex(result)))."
            }
        }
    }

    private func attached(_ candidate: IOHIDDevice) {
        // Skip any interface that can't carry the 64-byte control report.
        let size = IOHIDDeviceGetProperty(candidate, kIOHIDMaxOutputReportSizeKey as CFString) as? Int ?? 0
        guard device == nil, size >= Packet.size - 1 else { return }

        let result = IOHIDDeviceOpen(candidate, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            let notPermitted = IOReturn(bitPattern: 0xE00002E2)
            problem = result == notPermitted
                ? "macOS blocked access. Allow RingLight in System Settings > Privacy & Security > Input Monitoring, then reopen it."
                : "Found the mic but couldn't open it (\(Ring.hex(result)))."
            return
        }
        device = candidate
        connected = true
        problem = nil
        refresh()
        // Ask again in case the mic was still starting up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.refresh()
        }
    }

    private func detached(_ removed: IOHIDDevice) {
        guard let current = device, CFEqual(current, removed) else { return }
        device = nil
        connected = false
        synced = false
        onAir = false
        problem = nil
    }

    private func received(_ bytes: [UInt8]) {
        guard let packet = Packet.parse(bytes) else { return }
        let words = packet.words
        switch packet.type {
        case PacketType.ack:
            if let status = words.first, status != 0 {
                problem = "The mic rejected that change (status \(status))."
            }
        case PacketType.readRange:
            guard words.count > 2 else { return }
            for (offset, value) in words.dropFirst(2).enumerated() {
                apply(words[0] &+ UInt16(offset), value)
            }
        case PacketType.write, PacketType.read:
            var i = 0
            while i + 1 < words.count {
                apply(words[i], words[i + 1])
                i += 2
            }
        default:
            break
        }
    }

    private func apply(_ register: UInt16, _ value: UInt16) {
        // Ignore replies that may predate a change still on its way out.
        guard Date().timeIntervalSince(lastChange) > 0.25 else { return }
        switch register {
        case Reg.light:
            synced = true
            if isOn != (value != 0) { isOn = value != 0 }
        case Reg.brightness:
            if brightness != Int(value) { brightness = min(Int(value), 100) }
        case Reg.color:
            if color != Int(value) { color = Int(value) }
        default:
            break
        }
    }

    private static func hex(_ code: IOReturn) -> String {
        "0x" + String(UInt32(bitPattern: code), radix: 16)
    }
}

// MARK: - Menu

struct Swatch: View {
    let item: RingColor
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(fill)
                .frame(width: 24, height: 24)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(item.name)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var fill: AnyShapeStyle {
        let rainbow: [Color] = [.red, .yellow, .green, .cyan, .blue, .pink, .red]
        switch item.id {
        case 8:
            return AnyShapeStyle(LinearGradient(colors: rainbow, startPoint: .leading, endPoint: .trailing))
        case 9:
            return AnyShapeStyle(AngularGradient(colors: rainbow, center: .center))
        default:
            return AnyShapeStyle(item.color)
        }
    }
}

struct MenuView: View {
    @ObservedObject var ring: Ring
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(get: { ring.isOn }, set: { ring.setOn($0) })) {
                Text("Ring light").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .disabled(!ring.connected)

            if !ring.connected && ring.problem == nil {
                Text("PD200X not found. Check the USB-C cable.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            if let problem = ring.problem ?? loginProblem {
                Text(problem)
                    .font(.callout)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            controls.disabled(!ring.connected)

            Divider()

            HStack {
                Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 250)
        .onAppear { ring.refresh() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 6) {
                swatchRow(0..<5)
                swatchRow(5..<10)
            }
            HStack {
                Image(systemName: "sun.min")
                Slider(value: Binding(get: { Double(ring.brightness) },
                                      set: { ring.setBrightness(Int($0.rounded())) }),
                       in: 0...100)
                    .accessibilityLabel("Brightness")
                Text("\(ring.brightness)%")
                    .monospacedDigit()
                    .frame(width: 42, alignment: .trailing)
            }
            Button(action: { ring.setOnAir(!ring.onAir) }) {
                Label(ring.onAir ? "End On Air" : "On Air", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)

            Toggle("Turn off while muted",
                   isOn: Binding(get: { ring.offWhenMuted }, set: { ring.setOffWhenMuted($0) }))
                .toggleStyle(.checkbox)
        }
        .opacity(ring.connected ? 1 : 0.5)
    }

    private func swatchRow(_ range: Range<Int>) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(ringColors[range])) { item in
                Swatch(item: item, selected: ring.color == item.id) { ring.setColor(item.id) }
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        loginProblem = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginProblem = "Couldn't change the login setting: \(error.localizedDescription)"
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct RingLightApp: App {
    @StateObject private var ring = Ring()

    var body: some Scene {
        MenuBarExtra {
            MenuView(ring: ring)
        } label: {
            Image(systemName: ring.onAir ? "record.circle.fill" : (ring.isOn ? "mic.circle.fill" : "mic.circle"))
                .accessibilityLabel("Ring light")
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Command line

enum CommandLineTool {
    static let usage = "usage: RingLight [status | on | off | 0-100 | \(names)]"
    static var names: String { ringColors.map { $0.name.lowercased() }.joined(separator: " | ") }

    static func run(_ command: String) -> Int32 {
        let color = ringColors.first { $0.name.lowercased() == command }
        let level = Int(command)
        let validLevel = level.map { (0...100).contains($0) } ?? false
        guard ["status", "on", "off"].contains(command) || color != nil || validLevel else {
            print(usage)
            return 2
        }

        let ring = Ring()
        wait(upTo: 3) { ring.synced || (ring.problem != nil) }
        guard ring.synced else {
            print(ring.problem ?? (ring.connected ? "The mic is connected but didn't answer." : "PD200X not found."))
            return 1
        }

        if let color = color {
            ring.setColor(color.id)
        } else if let level = level {
            ring.setBrightness(level)
        } else if command != "status" {
            ring.setOn(command == "on")
        }
        if command != "status" { wait(upTo: 0.8) { false } }

        if let problem = ring.problem {
            print(problem)
            return 1
        }
        let name = ringColors.indices.contains(ring.color) ? ringColors[ring.color].name : "color \(ring.color)"
        print("\(ring.isOn ? "on" : "off"), \(name.lowercased()), \(ring.brightness)%")
        return 0
    }

    private static func wait(upTo seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && !done() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}

@main
enum Main {
    @MainActor static func main() {
        // Finder and login items may pass their own "-" arguments; ignore those.
        if let command = CommandLine.arguments.dropFirst().first, !command.hasPrefix("-") {
            exit(CommandLineTool.run(command.lowercased()))
        }
        RingLightApp.main()
    }
}
