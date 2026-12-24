/// The parts of the ZIP format the reader and the writer share: signatures,
/// CRC-32 and DOS timestamps.
library;

import 'dart:typed_data';

// ---------------------------------------------------------------------------
// IEEE 802.3 CRC-32
// ---------------------------------------------------------------------------

final Uint32List _crc32Table = _buildCrc32Table();

Uint32List _buildCrc32Table() {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      if ((c & 1) != 0) {
        c = 0xedb88320 ^ (c >>> 1);
      } else {
        c = c >>> 1;
      }
    }
    table[n] = c & 0xffffffff;
  }
  return table;
}

int crc32Update(int crc, List<int> bytes, [int? length]) {
  final end = length ?? bytes.length;
  var c = crc;
  for (var i = 0; i < end; i++) {
    c = _crc32Table[(c ^ (bytes[i] & 0xff)) & 0xff] ^ (c >>> 8);
  }
  return c;
}

/// Computes the unsigned 32-bit IEEE 802.3 CRC-32 checksum of [bytes].
int crc32(List<int> bytes) =>
    (crc32Update(0xffffffff, bytes) ^ 0xffffffff) & 0xffffffff;

// ---------------------------------------------------------------------------
// DOS Timestamps
// ---------------------------------------------------------------------------

(int, int) encodeDosDateTime(DateTime dateTime) {
  final utc = dateTime.toUtc();
  final clampedYear = utc.year < 1980
      ? 1980
      : (utc.year > 2107 ? 2107 : utc.year);
  final dosTime =
      ((utc.hour & 0x1f) << 11) |
      ((utc.minute & 0x3f) << 5) |
      ((utc.second ~/ 2) & 0x1f);
  final dosDate =
      (((clampedYear - 1980) & 0x7f) << 9) |
      ((utc.month & 0x0f) << 5) |
      (utc.day & 0x1f);
  return (dosTime, dosDate);
}

DateTime decodeDosDateTime(int dosTime, int dosDate) {
  final year = ((dosDate >>> 9) & 0x7f) + 1980;
  final month = ((dosDate >>> 5) & 0x0f).clamp(1, 12);
  final day = (dosDate & 0x1f).clamp(1, 31);
  final hour = ((dosTime >>> 11) & 0x1f).clamp(0, 23);
  final minute = ((dosTime >>> 5) & 0x3f).clamp(0, 59);
  final second = ((dosTime & 0x1f) * 2).clamp(0, 58);
  return DateTime.utc(year, month, day, hour, minute, second);
}

// ---------------------------------------------------------------------------
// Binary Helpers (Little-Endian)
// ---------------------------------------------------------------------------

const sigLocalFileHeader = 0x04034b50;
const sigCentralDirHeader = 0x02014b50;
const sigEocd = 0x06054b50;

const flagUtf8 = 0x0800;
