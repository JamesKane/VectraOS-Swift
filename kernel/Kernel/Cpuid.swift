import CKernel

#if arch(x86_64)
/// CPUID's EAX, EBX, ECX and EDX.
func cpuid(_ leaf: UInt32, _ subleaf: UInt32 = 0) -> InlineArray<4, UInt32> {
    var regs = InlineArray<4, UInt32>(repeating: 0)
    var span = regs.mutableSpan
    span.withUnsafeMutableBufferPointer { unsafe arch_cpuid(leaf, subleaf, $0.baseAddress!) }
    return regs
}

/// KVM's feature word (leaf 0x40000001 EAX); nil under anything else.
var kvmFeatures: UInt32? {
    guard underHypervisor else { return nil }
    let signature = cpuid(0x4000_0000)
    // "KVMKVMKVM\0\0\0" in EBX ECX EDX.
    guard signature[1] == 0x4B4D_564B, signature[2] == 0x564B_4D56, signature[3] == 0x0000_004D,
          signature[0] >= 0x4000_0001 else { return nil }
    return cpuid(0x4000_0001)[0]
}
#endif

/// CPUID.1:ECX[31] on amd64; unknown, so false, elsewhere.
var underHypervisor: Bool {
    #if arch(x86_64)
    cpuid(1)[2] & (1 << 31) != 0
    #else
    false
    #endif
}
