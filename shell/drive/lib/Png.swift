// SPDX-License-Identifier: BSD-3-Clause

// A PNG of 8-bit RGB for drive(1)'s `shot` (D210). The pixels are stored, not compressed: deflate's stored blocks
// (RFC 1951 §3.2.4) inside the zlib stream (RFC 1950), so a frame is its rows and a few bytes. There is no
// compressor on the device and none may be put there (D4); the host recompresses a frame for the site. Written
// here, not borrowed: no other code on the device needs a CRC-32 in pieces (GPT's takes a whole array).

public enum Png {
  /// The CRC-32 (IEEE 802.3, as PNG's chunks have it) of `bytes`, continuing from `crc` (0 to start).
  public static func crc32(_ crc: UInt32, _ bytes: [UInt8]) -> UInt32 {
    let table: [UInt32] = [
      0x0000_0000, 0x1DB7_1064, 0x3B6E_20C8, 0x26D9_30AC, 0x76DC_4190, 0x6B6B_51F4, 0x4DB2_6158, 0x5005_713C,
      0xEDB8_8320, 0xF00F_9344, 0xD6D6_A3E8, 0xCB61_B38C, 0x9B64_C2B0, 0x86D3_D2D4, 0xA00A_E278, 0xBDBD_F21C,
    ]
    var c = ~crc
    for b in bytes {
      c ^= UInt32(b)
      c = table[Int(c & 0xF)] ^ (c >> 4)
      c = table[Int(c & 0xF)] ^ (c >> 4)
    }
    return ~c
  }

  /// The Adler-32 of `bytes` (zlib's check).
  static func adler32(_ bytes: [UInt8]) -> UInt32 {
    var a: UInt32 = 1, b: UInt32 = 0
    var n = 0
    for x in bytes {
      a += UInt32(x)
      b += a
      n += 1
      if n == 5000 {
        a %= 65521
        b %= 65521
        n = 0
      }
    }
    return (b % 65521) << 16 | (a % 65521)
  }

  static func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

  static func chunk(_ type: [UInt8], _ data: [UInt8], into out: inout [UInt8]) {
    out += be(UInt32(data.count))
    out += type
    out += data
    out += be(crc32(crc32(0, type), data))
  }

  /// A `width` by `height` PNG: `row(y, &line)` fills `line`, 3 * `width` bytes, R, G, B, for row `y`.
  public static func encode(width: Int, height: Int, row: (Int, inout [UInt8]) -> Void) -> [UInt8] {
    // The scanlines, each led by filter type 0.
    var raw: [UInt8] = []
    raw.reserveCapacity((1 + 3 * width) * height)
    var line = [UInt8](repeating: 0, count: 3 * width)
    for y in 0..<height {
      row(y, &line)
      raw.append(0)
      raw += line
    }
    // The zlib stream: a header, stored blocks of at most 65535 bytes, the Adler-32.
    var z: [UInt8] = [0x78, 0x01]
    z.reserveCapacity(raw.count + raw.count / 65535 * 5 + 16)
    var at = 0
    repeat {
      let n = min(65535, raw.count - at)
      let last: UInt8 = at + n >= raw.count ? 1 : 0
      z += [last, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8((~n >> 8) & 0xFF)]
      z += raw[at..<at + n]
      at += n
    } while at < raw.count
    z += be(adler32(raw))
    raw = []
    var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    chunk([0x49, 0x48, 0x44, 0x52], be(UInt32(width)) + be(UInt32(height)) + [8, 2, 0, 0, 0], into: &out)
    chunk([0x49, 0x44, 0x41, 0x54], z, into: &out)
    chunk([0x49, 0x45, 0x4E, 0x44], [], into: &out)
    return out
  }
}
