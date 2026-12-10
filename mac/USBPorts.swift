import Foundation
import IOKit
import IOKit.serial

enum USBPorts {
    struct Device: Equatable {
        let path: String
        let location: UInt32?
        let registryID: UInt64

        func sameConnection(as other: Device) -> Bool {
            if let location, let second = other.location { return location == second }
            return path == other.path
        }
    }

    static func discover() -> [Device] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports = [Device]()
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            func property(_ name: String) -> AnyObject? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, name as CFString,
                    kCFAllocatorDefault, UInt32(kIORegistryIterateRecursively | kIORegistryIterateParents)) as AnyObject?
            }
            let vendor = (property("idVendor") as? NSNumber)?.intValue
            let product = (property("idProduct") as? NSNumber)?.intValue
            if ((vendor == 0x303a && product == 0x1001) ||
                (vendor == 0x2886 && (product == 0x0056 || product == 0x8056))),
               let path = property(kIOCalloutDeviceKey) as? String {
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { continue }
                ports.append(Device(path: path, location: (property("locationID") as? NSNumber)?.uint32Value, registryID: id))
            }
        }
        return ports.sorted { $0.path < $1.path }
    }
}
