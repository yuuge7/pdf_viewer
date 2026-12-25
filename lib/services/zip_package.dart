import 'dart:convert';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Reads parts out of zip packages that came from somewhere else.
///
/// A few kilobytes of zip can unpack to gigabytes, and what a part says
/// about its own size is only a claim. So parts are unpacked piece by piece
/// and given up on once they pass a limit, instead of filling the memory of
/// the phone and taking the app down.
abstract final class ZipPackage {
  /// More than any page of text or picture this app could show.
  static const int maxPartBytes = 96 * 1024 * 1024;

  /// The parts of a zip package, none of them unpacked yet.
  ///
  /// Throws a [FormatException] for one no office program would write. Links
  /// are unpacked in full just by listing them, and the other ways to pack
  /// a part cannot be unpacked piece by piece.
  static Archive open(Uint8List bytes) {
    final ZipDirectory directory = ZipDirectory()
      ..read(InputMemoryStream(bytes));
    for (final ZipFileHeader header in directory.fileHeaders) {
      final bool link = (header.externalFileAttributes >> 16) & 0xF000 == 0xA000;
      final CompressionType? packed = header.file?.compressionMethod;
      if (link ||
          (packed != CompressionType.none &&
              packed != CompressionType.deflate)) {
        throw const FormatException('This file is damaged.');
      }
    }
    return ZipDecoder().decodeBytes(bytes);
  }

  /// What the part called [name] holds, or null when there is no such part.
  ///
  /// Throws a [FormatException], with a message fit to show, when it is too
  /// large or cannot be unpacked.
  static Uint8List? bytes(
    Archive archive,
    String name, {
    int limit = maxPartBytes,
  }) {
    final ArchiveFile? file = archive.findFile(name);
    return file == null || !file.isFile ? null : unpack(file, limit: limit);
  }

  static Uint8List unpack(ArchiveFile file, {int limit = maxPartBytes}) {
    if (file.size > limit) throw const FormatException(_tooLarge);
    final FileContent? raw = file.rawContent;
    if (raw == null || !raw.isCompressed) {
      return file.readBytes() ?? Uint8List(0);
    }
    if (file.compression != CompressionType.deflate) {
      throw const FormatException('This file is damaged.');
    }
    final _Capped sink = _Capped(limit);
    try {
      final Uint8List packed = raw.getStream(decompress: false).toUint8List();
      final ByteConversionSink inflate = io.ZLibDecoder(
        raw: true,
      ).startChunkedConversion(sink);
      for (int at = 0; at < packed.length; at += _chunk) {
        inflate.add(
          Uint8List.sublistView(
            packed,
            at,
            math.min(at + _chunk, packed.length),
          ),
        );
      }
      inflate.close();
    } on _TooLarge {
      throw const FormatException(_tooLarge);
    } catch (_) {
      throw const FormatException('This file is damaged.');
    }
    return sink.taken.takeBytes();
  }

  static const int _chunk = 16 * 1024;
  static const String _tooLarge = 'This file is too large to open here.';
}

class _TooLarge implements Exception {
  const _TooLarge();
}

class _Capped extends ByteConversionSink {
  final int limit;
  final BytesBuilder taken = BytesBuilder();

  _Capped(this.limit);

  @override
  void add(List<int> chunk) {
    if (taken.length + chunk.length > limit) throw const _TooLarge();
    taken.add(chunk);
  }

  @override
  void close() {}
}
