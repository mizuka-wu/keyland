// R2 second gate: does apple/containerization 0.59.0 actually build and link on
// this toolchain/SDK (Swift 6.4 / macOS 27 SDK), where VZ symbols were renamed?
// Nothing here boots a VM; this only answers "can we depend on it".
import Foundation
import Containerization

print("r2lib: Containerization linked")

let kernel = Kernel(path: URL(fileURLWithPath: "/dev/null"), platform: .linuxArm)
print("r2lib: Kernel(...)=\(kernel)")
