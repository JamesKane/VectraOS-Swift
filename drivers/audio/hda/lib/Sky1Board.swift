// SPDX-License-Identifier: BSD-3-Clause

// What the Orange Pi 6 Plus's codec is told before its graph is read: the
// verbs AbyssBSD's hdac_sky1.c sends the ALC269VC (model "CIX SKY1 ORAPI 6P
// HDA"), BSD-2-Clause, from the vendor's settings. Each is a whole command
// word for codec 0: the subsystem id 0x10ec129e, four function resets that
// make the codec take its pin defaults (the headphone jack on node 0x15,
// the fixed speaker on 0x14, the mics on 0x18 and 0x19), the processing
// coefficients of vendor widget 0x20, and the mixers 0x0c and 0x0d's input 0
// muted with the DACs' streams set. Applied only to the codec that answers
// as an ALC269 (`0x10EC0269`) on the Sky1's controller.

public enum Sky1Board {
  public static let alc269Vendor: UInt32 = 0x10EC_0269

  public static let orangePi6Plus: [UInt32] = [
    // Subsystem id 0x10ec129e, then the resets that commit it.
    0x0017_209E, 0x0017_2112, 0x0017_22EC, 0x0017_2310,
    0x0017_FF00, 0x0017_FF00, 0x0017_FF00, 0x0017_FF00,
    // Pin configuration defaults of nodes 0x12, 0x14, 0x15, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1d, 0x1e.
    0x0127_1C00, 0x0127_1D00, 0x0127_1E00, 0x0127_1F40,
    0x0147_1C10, 0x0147_1D01, 0x0147_1E17, 0x0147_1F90,
    0x0157_1C1F, 0x0157_1D10, 0x0157_1E21, 0x0157_1F04,
    0x0177_1CF0, 0x0177_1D11, 0x0177_1E11, 0x0177_1F41,
    0x0187_1C20, 0x0187_1D10, 0x0187_1EA1, 0x0187_1F04,
    0x0197_1C2F, 0x0197_1D01, 0x0197_1EA7, 0x0197_1F90,
    0x01A7_1CF0, 0x01A7_1D11, 0x01A7_1E11, 0x01A7_1F41,
    0x01B7_1CF0, 0x01B7_1D11, 0x01B7_1E11, 0x01B7_1F41,
    0x01D7_1C05, 0x01D7_1D82, 0x01D7_1E53, 0x01D7_1F40,
    0x01E7_1CF0, 0x01E7_1D11, 0x01E7_1E11, 0x01E7_1F41,
    // Widget 0x20's coefficients: an index word, then its value.
    0x0205_0018, 0x0204_0184, 0x0205_001C, 0x0204_0800,
    0x0205_0024, 0x0204_0000, 0x0205_0004, 0x0204_0080,
    0x0205_0008, 0x0204_0300, 0x0205_000C, 0x0204_3F00,
    0x0205_0015, 0x0204_8002, 0x0205_0015, 0x0204_8002,
    // Mixers 0x0c and 0x0d's input 0 muted; DACs 0x02 and 0x03 on stream 1.
    0x00C3_7080, 0x0027_0610, 0x00D3_7080, 0x0037_0610,
  ]
}
