// Lists every multitouch device the framework enumerates, next to what the
// I/O registry says about it — the check that `MTDeviceGetDeviceID` returns
// the registry's "Multitouch ID", which is how the app tells a Magic Mouse
// apart from a trackpad by product name.
//
//   swiftc -O spike/mtids.swift -o spike/mtids && spike/mtids

import Foundation
import IOKit

typealias FnCreateList = @convention(c) () -> UnmanagedPointer?
typealias UnmanagedPointer = UnsafeMutableRawPointer
typealias FnDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias FnFamilyID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>) -> Int32
typealias FnBool = @convention(c) (UnsafeMutableRawPointer) -> Bool

let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
guard let h = dlopen(path, RTLD_LAZY) else { fatalError("no framework") }
func sym<T>(_ name: String, _: T.Type) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: T.self) } }

let createList = sym("MTDeviceCreateList", FnCreateList.self)!
let deviceID = sym("MTDeviceGetDeviceID", FnDeviceID.self)
let familyID = sym("MTDeviceGetFamilyID", FnFamilyID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", FnBool.self)

print("registry:")
var iterator: io_iterator_t = 0
if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &iterator) == KERN_SUCCESS {
    while case let service = IOIteratorNext(iterator), service != 0 {
        let id = IORegistryEntryCreateCFProperty(service, "Multitouch ID" as CFString, nil, 0)?.takeRetainedValue()
        let product = IORegistryEntryCreateCFProperty(service, "Product" as CFString, nil, 0)?.takeRetainedValue()
        let family = IORegistryEntryCreateCFProperty(service, "Family ID" as CFString, nil, 0)?.takeRetainedValue()
        print("  id \(id ?? "?" as CFString)  family \(family ?? "?" as CFString)  \(product ?? "?" as CFString)")
        IOObjectRelease(service)
    }
    IOObjectRelease(iterator)
}

print("framework:")
let list = unsafeBitCast(createList()!, to: CFArray.self)
for i in 0..<CFArrayGetCount(list) {
    let device = UnsafeMutableRawPointer(mutating: CFArrayGetValueAtIndex(list, i)!)
    var id: UInt64 = 0
    var family: Int32 = 0
    let idOK = deviceID?(device, &id) ?? -1
    let famOK = familyID?(device, &family) ?? -1
    print("  id \(idOK == 0 ? String(id) : "?")  family \(famOK == 0 ? String(family) : "?")  builtIn \(isBuiltIn?(device) ?? false)")
}
