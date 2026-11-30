import Foundation
import IOKit
import IOKit.serial

/// A USB serial port and the USB device it belongs to.
struct UsbPort: Hashable {
    let path: String        // /dev/cu.usbmodem…
    let serial: String      // USB serial number (stable per board), "" if the device has none
    let vendorID: Int       // 0x303A = Espressif native USB
}

enum UsbPorts {
    static let espressifVID = 0x303A

    /// Every serial port that could be an ESP32 (native USB or a USB-UART bridge).
    static func list() -> [UsbPort] {
        var out: [UsbPort] = []
        guard let match = IOServiceMatching(kIOSerialBSDServiceValue) else { return out }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            guard let path = IORegistryEntryCreateCFProperty(s, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String else { continue }
            let name = (path as NSString).lastPathComponent
            guard name.hasPrefix("cu.usbmodem") || name.hasPrefix("cu.wchusbserial") || name.hasPrefix("cu.usbserial") else { continue }
            func up(_ key: String) -> Any? {
                IORegistryEntrySearchCFProperty(s, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            out.append(UsbPort(path: path, serial: up("USB Serial Number") as? String ?? "",
                               vendorID: (up("idVendor") as? NSNumber)?.intValue ?? 0))
        }
        return out.sorted { $0.path < $1.path }
    }

    static func port(_ path: String) -> UsbPort? { list().first { $0.path == path } }
}
