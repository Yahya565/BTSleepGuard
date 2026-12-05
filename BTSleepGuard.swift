// BTSleepGuard — keeps specific Bluetooth devices (e.g. headphones) off the Mac while it sleeps.
//
// Fully event-driven: no polling, no timers, no child processes. Between events the process
// is blocked in its run loop (0% CPU). It only runs code when:
//   • the system is about to sleep   → drop the target if it's connected
//   • any Bluetooth device connects  → if the Mac isn't fully awake and it's a target, drop it
//
// "Fully awake" is read live from the kernel at the moment of each connection, never remembered:
// the power manager's "System Capabilities" include Graphics only in a full, user-visible wake.
// Dark wakes / Power Nap lack it (pmset shows them as [CDNP] vs [CDNVA]), so they count as asleep.
// Idle display sleep is still a full wake, so listening with the screen off is unaffected.
//
// Usage: BTSleepGuard <address> [address ...]   e.g. BTSleepGuard AA:BB:CC:DD:EE:FF
// Logs:  log stream --predicate 'subsystem == "local.btsleepguard"'

import AppKit
import CoreBluetooth
import IOBluetooth
import IOKit
import os

private let log = Logger(subsystem: "local.btsleepguard", category: "guard")

/// "AA:BB:CC:DD:EE:FF" / "aa-bb-cc-dd-ee-ff" → IOBluetooth's "aa-bb-cc-dd-ee-ff".
private func normalize(_ s: String) -> String {
    s.lowercased().replacingOccurrences(of: ":", with: "-")
}

/// Reads the power manager's current system capabilities (kIOPMSystemCapability* bits).
private struct PowerState {
    private static let graphics = 0x02   // kIOPMSystemCapabilityGraphics
    private let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IOPMrootDomain"))

    /// Current capability bits, or nil if they can't be read.
    var capabilities: Int? {
        guard rootDomain != IO_OBJECT_NULL,
              let value = IORegistryEntryCreateCFProperty(rootDomain, "System Capabilities" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue()
        else { return nil }
        return (value as? NSNumber)?.intValue
    }

    /// True in a full wake. If the state can't be read, assume awake so nothing is cut by mistake.
    var fullyAwake: Bool {
        guard let caps = capabilities else { return true }
        return caps & Self.graphics != 0
    }
}

final class SleepGuard: NSObject {
    private let targets: Set<String>
    private let power = PowerState()
    private var connectToken: IOBluetoothUserNotification?

    init(targets: Set<String>) {
        self.targets = targets
        super.init()
    }

    func start() {
        // Read-only check (doesn't prompt). The installer reads this line to confirm setup.
        let access: String
        switch CBManager.authorization {
        case .allowedAlways: access = "granted"
        case .notDetermined: access = "pending"   // macOS shows the Allow prompt during registration below
        default:             access = "denied"
        }
        log.notice("bluetooth access: \(access, privacy: .public)")

        if power.capabilities == nil {
            log.error("can't read system power state; only disconnecting at sleep")
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)

        // One system-wide callback per connection. It also fires for already-connected
        // devices at registration; those are ignored because the Mac is awake then.
        connectToken = IOBluetoothDevice.register(forConnectNotifications: self,
                                                  selector: #selector(deviceConnected(_:device:)))
        log.notice("started, guarding \(self.targets.sorted().joined(separator: ", "), privacy: .public)")
    }

    @objc private func willSleep(_: Notification) {
        // Headphones can stay linked through a lid close; cut them before the system sleeps.
        for addr in targets {
            if let device = IOBluetoothDevice(addressString: addr), device.isConnected() {
                disconnect(device, why: "system going to sleep")
            }
        }
    }

    @objc private func deviceConnected(_: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let addr = device.addressString, targets.contains(normalize(addr)) else { return }
        let caps = power.capabilities ?? -1
        if power.fullyAwake {
            log.info("\(device.nameOrAddress ?? addr, privacy: .public) connected while awake (caps \(caps, privacy: .public)), leaving it")
            return
        }
        disconnect(device, why: "connected while asleep (caps \(caps))")
    }

    private func disconnect(_ device: IOBluetoothDevice, why: String) {
        let rc = device.closeConnection()
        let name = device.nameOrAddress ?? "device"
        if rc == kIOReturnSuccess {
            log.notice("disconnected \(name, privacy: .public): \(why, privacy: .public)")
        } else {
            log.error("could not disconnect \(name, privacy: .public) (IOReturn \(rc, privacy: .public))")
        }
    }
}

let targets = Set(CommandLine.arguments.dropFirst().map(normalize))
guard !targets.isEmpty else {
    FileHandle.standardError.write(Data("usage: BTSleepGuard <bluetooth-address> [...]\n".utf8))
    exit(64)
}

let sleepGuard = SleepGuard(targets: targets)
sleepGuard.start()
RunLoop.main.run()
