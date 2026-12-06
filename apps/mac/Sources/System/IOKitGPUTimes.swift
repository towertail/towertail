import Foundation
import IOKit

protocol GPUTimeReading: Sendable {
    func read() -> GPUReading
}

/// Reads the GPU time of each client from the IORegistry. It needs no permission.
struct IOKitGPUTimes: GPUTimeReading {
    func read() -> GPUReading {
        var clients: [GPUClientRecord] = []
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS
        else { return GPUReading(at: Date(), clients: []) }
        defer { IOObjectRelease(accelerators) }

        while case let accel = IOIteratorNext(accelerators), accel != 0 {
            defer { IOObjectRelease(accel) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accel, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                var entryID: UInt64 = 0
                var props: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryGetRegistryEntryID(child, &entryID) == KERN_SUCCESS,
                      IORegistryEntryCreateCFProperties(child, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let dict = props?.takeRetainedValue() as? [String: Any],
                      let record = GPUClientRecord(properties: dict, entryID: entryID)
                else { continue }
                clients.append(record)
            }
        }
        return GPUReading(at: Date(), clients: clients)
    }
}
