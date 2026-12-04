import Foundation
import IOKit
import IOKit.serial

enum USBPorts {
    static func discover() -> [String] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports = [String]()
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
               let path = property(kIOCalloutDeviceKey) as? String { ports.append(path) }
        }
        return ports.sorted()
    }
}
