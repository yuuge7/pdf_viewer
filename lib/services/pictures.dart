import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// More pixels than any camera takes, and as many as fit in memory.
const int _maxPixels = 120 * 1000 * 1000;

/// How many pixels the header of a PNG claims.
int pngPixels(Uint8List bytes) {
  if (bytes.length < 24) return 0;
  final ByteData header = ByteData.sublistView(bytes);
  return header.getUint32(16) * header.getUint32(20);
}

/// Decodes [bytes] into plain eight-bit pixels: red, green and blue, and a
/// fourth channel only where there is transparency to keep.
///
/// Pictures come as palettes, one-bit fax pages, sixteen-bit scans and grey
/// with alpha, and code that reads three bytes a pixel sees noise in all of
/// those. Null when it is no picture this can read, or one so large that
/// unpacking it would take the app down: a few hundred bytes can claim to be
/// fifty thousand pixels square.
img.Image? decodePicture(Uint8List bytes, {img.Decoder? decoder}) {
  try {
    final img.Decoder? reader = decoder ?? img.findDecoderForData(bytes);
    final img.DecodeInfo? info = reader?.startDecode(bytes);
    if (reader == null || info == null) return null;
    if (info.width <= 0 ||
        info.height <= 0 ||
        info.width * info.height > _maxPixels) {
      return null;
    }
    final img.Image? decoded = reader.decode(bytes, frame: 0);
    return decoded == null ? null : plainPicture(decoded);
  } catch (_) {
    // Truncated or unrecognised data trips range errors in the decoders
    // rather than returning null.
    return null;
  }
}

/// [image] in the form [decodePicture] promises.
img.Image plainPicture(img.Image image) {
  final int channels = image.hasAlpha ? 4 : 3;
  if (image.format == img.Format.uint8 &&
      image.numChannels == channels &&
      !image.hasPalette) {
    return image;
  }
  final img.Image out = img.Image(
    width: image.width,
    height: image.height,
    numChannels: channels,
    exif: image.exif,
  );
  final bool grey = image.numChannels < 3;
  // Of two channels the second is the alpha, which only the eight-bit form
  // answers to by that name.
  final bool second =
      image.numChannels == 2 && image.format != img.Format.uint8;
  final img.Pixel to = out.getPixel(0, 0);
  for (final img.Pixel from in image) {
    final int r = _byte(from.rNormalized);
    // With one channel, red is the grey.
    to
      ..setPosition(from.x, from.y)
      ..r = r
      ..g = grey ? r : _byte(from.gNormalized)
      ..b = grey ? r : _byte(from.bNormalized);
    if (channels == 4) {
      to.a = _byte(second ? from.gNormalized : from.aNormalized);
    }
  }
  return out;
}

int _byte(num share) => (share * 255).round().clamp(0, 255);

/// [image] laid over white, for uses that have no transparency. Dropping the
/// alpha channel instead shows whatever colour was under it, which for most
/// pictures with a clear background is black.
img.Image onWhite(img.Image image) {
  final img.Image plain = plainPicture(image);
  if (!plain.hasAlpha) return plain;
  final img.Image out = img.Image(
    width: plain.width,
    height: plain.height,
    exif: plain.exif,
  );
  final img.Pixel to = out.getPixel(0, 0);
  for (final img.Pixel from in plain) {
    final num a = from.a;
    int over(num c) => ((c * a + 255 * (255 - a)) / 255).round();
    to
      ..setPosition(from.x, from.y)
      ..r = over(from.r)
      ..g = over(from.g)
      ..b = over(from.b);
  }
  return out;
}
