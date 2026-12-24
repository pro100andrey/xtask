/// The ZIP format as this package reads and writes it: signatures, CRC-32, DOS
/// timestamps, and the three records an archive is written from.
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

// ---------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------

/// What an archive states about one entry, ahead of its data and again in the
/// central directory.
typedef ZipRecord = ({
  Uint8List nameBytes,
  int methodCode,
  int dosTime,
  int dosDate,
  int crc32,
  int compressedSize,
  int uncompressedSize,
  int localHeaderOffset,
  bool isDirectory,
});

const _versionNeeded = 20; // 2.0, which has Deflate and nothing of ZIP64
const int _versionMadeBy = 0x0300 | _versionNeeded; // Unix
const int _fileAttributes = 0x81a4 << 16; // -rw-r--r--
const int _directoryAttributes = (0x41ed << 16) | 0x10; // drwxr-xr-x + DOS dir

/// The local file header of [record], which the entry's data follows.
Uint8List localFileHeader(ZipRecord record) {
  final out = BytesBuilder(copy: false);
  _u32(out, sigLocalFileHeader);
  _sharedFields(out, record);
  out.add(record.nameBytes);
  return out.takeBytes();
}

/// The central directory header of [record].
Uint8List centralDirectoryHeader(ZipRecord record) {
  final out = BytesBuilder(copy: false);
  _u32(out, sigCentralDirHeader);
  _u16(out, _versionMadeBy);
  _sharedFields(out, record);
  _u16(out, 0); // comment length
  _u16(out, 0); // disk number start
  _u16(out, 0); // internal attributes
  _u32(out, record.isDirectory ? _directoryAttributes : _fileAttributes);
  _u32(out, record.localHeaderOffset);
  out.add(record.nameBytes);
  return out.takeBytes();
}

/// The record that closes a single-disk archive of [entries] entries whose
/// central directory is [size] bytes at [offset].
Uint8List endOfCentralDirectory({
  required int entries,
  required int size,
  required int offset,
}) {
  final out = BytesBuilder(copy: false);
  _u32(out, sigEocd);
  _u16(out, 0); // disk number
  _u16(out, 0); // central directory start disk
  _u16(out, entries);
  _u16(out, entries);
  _u32(out, size);
  _u32(out, offset);
  _u16(out, 0); // comment length
  return out.takeBytes();
}

/// The run of fields both headers of an entry carry, from "version needed to
/// extract" to "extra field length". The sizes are known when a header is
/// written for good, so there is no data descriptor and no extra field.
void _sharedFields(BytesBuilder out, ZipRecord record) {
  _u16(out, _versionNeeded);
  _u16(out, flagUtf8);
  _u16(out, record.methodCode);
  _u16(out, record.dosTime);
  _u16(out, record.dosDate);
  _u32(out, record.crc32);
  _u32(out, record.compressedSize);
  _u32(out, record.uncompressedSize);
  _u16(out, record.nameBytes.length);
  _u16(out, 0); // extra field length
}

void _u16(BytesBuilder out, int v) {
  out.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
}

void _u32(BytesBuilder out, int v) {
  out.add(<int>[
    v & 0xff,
    (v >>> 8) & 0xff,
    (v >>> 16) & 0xff,
    (v >>> 24) & 0xff,
  ]);
}
