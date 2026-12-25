import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pdf_viewer/services/pictures.dart';

void main() {
  List<num> at(img.Image i, int x, int y) {
    final img.Pixel p = i.getPixel(x, y);
    return [p.r, p.g, p.b, if (i.numChannels == 4) p.a];
  }

  test('grey with alpha keeps both', () {
    final img.Image grey = img.Image(width: 2, height: 1, numChannels: 2);
    grey.getPixel(0, 0).setRgba(200, 0, 0, 0);
    grey.data!.setPixelRgba(0, 0, 200, 128, 0, 0);
    final img.Image out = decodePicture(img.encodePng(grey))!;
    expect(out.numChannels, 4);
    expect(at(out, 0, 0), [200, 200, 200, 128]);
    expect(at(onWhite(out), 0, 0), [227, 227, 227]);

    final img.Image deep = img.Image(
      width: 1,
      height: 1,
      numChannels: 2,
      format: img.Format.uint16,
    );
    deep.data!.setPixelRgba(0, 0, 65535, 0, 0, 0);
    expect(at(plainPicture(deep), 0, 0), [255, 255, 255, 0]);
  });

  test('one grey channel, sixteen bits and palettes become plain colour', () {
    final img.Image one = img.Image(width: 3, height: 1, numChannels: 1);
    one.data!.setPixelR(1, 0, 90);
    expect(at(decodePicture(img.encodePng(one))!, 1, 0), [90, 90, 90]);

    final img.Image deep = img.Image(
      width: 1,
      height: 1,
      format: img.Format.uint16,
    );
    deep.setPixelRgb(0, 0, 65535, 0, 32896);
    expect(at(decodePicture(img.encodePng(deep))!, 0, 0), [255, 0, 128]);

    final img.Image palette = img.Image(
      width: 2,
      height: 1,
      withPalette: true,
      format: img.Format.uint8,
    );
    palette.palette!.setRgb(7, 10, 20, 30);
    palette.data!.setPixelR(1, 0, 7);
    final img.Image out = decodePicture(img.encodePng(palette))!;
    expect(out.hasPalette, isFalse);
    expect(at(out, 1, 0), [10, 20, 30]);
  });

  test('a picture that claims to be enormous is refused', () {
    final Uint8List png = img.encodePng(img.Image(width: 1, height: 1));
    final ByteData data = ByteData.sublistView(png);
    data.setUint32(16, 60000);
    data.setUint32(20, 60000);
    expect(decodePicture(png), isNull);
    expect(decodePicture(Uint8List.fromList([1, 2, 3])), isNull);
  });
}
