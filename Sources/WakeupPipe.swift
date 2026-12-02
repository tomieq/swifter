//
//  WakeupPipe.swift
//  Swifter
//

import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A self-pipe used to wake the accept loop out of `poll(2)`.
///
/// The loop waits on both the listening descriptor and this pipe. Writing a byte via
/// `signal()` interrupts the wait deterministically, which avoids relying on
/// `close(2)` to unblock a blocked syscall (behavior that is not guaranteed to wake
/// a waiting thread on all platforms).
struct WakeupPipe {
    private let readDescriptor: Int32
    private let writeDescriptor: Int32

    init() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        let result = descriptors.withUnsafeMutableBufferPointer { buffer in
            pipe(buffer.baseAddress!)
        }
        guard result == 0 else {
            throw SocketError.socketCreationFailed("wakeup pipe: \(Errno.description())")
        }
        _ = fcntl(descriptors[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(descriptors[1], F_SETFL, O_NONBLOCK)
        self.readDescriptor = descriptors[0]
        self.writeDescriptor = descriptors[1]
    }

    /// Descriptor suitable for waiting on with `poll(2)`.
    var wakeDescriptor: Int32 {
        self.readDescriptor
    }

    /// Wakes a thread blocked in `poll(2)`.
    func signal() {
        var byte: UInt8 = 1
        _ = withUnsafePointer(to: &byte) { pointer in
            write(self.writeDescriptor, pointer, 1)
        }
    }

    /// Drains pending wake-up bytes so the next wait does not wake spuriously.
    func drain() {
        var buffer = [UInt8](repeating: 0, count: 64)
        _ = buffer.withUnsafeMutableBytes { bytes in
            read(self.readDescriptor, bytes.baseAddress, bytes.count)
        }
    }

    func closeDescriptors() {
        _ = close(self.readDescriptor)
        _ = close(self.writeDescriptor)
    }
}
