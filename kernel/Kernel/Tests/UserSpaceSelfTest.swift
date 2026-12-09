// SPDX-License-Identifier: MIT

/// What the self-tests that run a user program share: where its code and
/// stack go, and the address space holding them.
protocol UserSpaceSelfTest {}

extension UserSpaceSelfTest {
    static var codeAt: UInt64 { 0x100_0000 }
    static var stackAt: UInt64 { 0x200_0000 }
    static var stackSize: UInt64 { 16 * 1024 }

    /// A new address space with the `count` bytes of code at `program`
    /// mapped read/execute at `codeAt`.
    static func userSpace(_ program: UInt64, count: UInt64) throws(VmError) -> UserAspace {
        let space = try UserAspace()
        let size = (count + KernelLayout.pageSize - 1) & ~(KernelLayout.pageSize - 1)
        let code = try Vmo(anonymous: size)  // the mapping keeps it
        code.writeBytes(at: 0, from: program, count: count)
        try code.syncInstructions(offset: 0, size: count)  // fresh pages may hold another program's code
        _ = try space.map(code, size: size, at: codeAt, rights: .read | .execute)
        return space
    }

    /// A stack of `stackSize` bytes mapped at `base`.
    @discardableResult
    static func mapStack(_ space: borrowing UserAspace, at base: UInt64 = stackAt) throws(VmError) -> Vmo {
        let stack = try Vmo(anonymous: stackSize)
        _ = try space.map(stack, size: stackSize, at: base, rights: .read | .write)
        return stack
    }
}
