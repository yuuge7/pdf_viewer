import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pdf_viewer/services/flow_renderer.dart';
import 'package:pdf_viewer/services/pdf_service.dart';
import 'package:pdf_viewer/services/pdf_tools.dart';
import 'package:pdf_viewer/services/scan_service.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

Future<Uint8List> documentOf(List<String> pages) async {
  final PdfDocument document = PdfDocument();
  // Uncompressed, so that what is in the file can be looked for.
  document.compressionLevel = PdfCompressionLevel.none;
  for (final String text in pages) {
    document.pages.add().graphics.drawString(
      text,
      PdfStandardFont(PdfFontFamily.helvetica, 20),
      bounds: const Rect.fromLTWH(40, 40, 400, 0),
    );
  }
  final Uint8List bytes = Uint8List.fromList(await document.save());
  document.dispose();
  return bytes;
}

String textOf(Uint8List bytes) {
  final PdfDocument document = PdfDocument(inputBytes: bytes);
  final String text = PdfTextExtractor(document).extractText();
  document.dispose();
  return text;
}

FlowFonts fonts() {
  Uint8List cut(String name) =>
      File('assets/fonts/Roboto-$name.ttf').readAsBytesSync();
  return FlowFonts(
    regular: cut('Regular'),
    bold: cut('Bold'),
    italic: cut('Italic'),
    boldItalic: cut('BoldItalic'),
  );
}

void main() {
  test('text the standard fonts lack is written with an embedded one', () async {
    final Uint8List source = await documentOf(['page']);
    for (final String text in ['Știință și țară', 'Привет', 'it’s €5 – “ok”']) {
      expect(PdfService.fitsStandardFonts(text), isFalse);
      expect(
        textOf(
          await PdfService.renderTextAnnotation(
            source,
            0,
            text,
            const Offset(40, 300),
            Colors.black,
            14,
            fonts: fonts(),
          ),
        ),
        contains(text),
      );
      expect(
        textOf(
          await PdfService.renderReplaceText(
            source,
            0,
            const Rect.fromLTWH(40, 40, 100, 20),
            text,
            14,
            bold: true,
            fonts: fonts(),
          ),
        ),
        contains(text),
      );
    }
    expect(PdfService.fitsStandardFonts('Déjà vu,\nnaïve'), isTrue);
  });

  test('text added to a page shown on its side reads the way it is shown', () async {
    final Uint8List source = await PdfService.renderRotatePages(
      await documentOf(['page']),
      const [0],
      1,
    );
    final Uint8List out = await PdfService.renderTextAnnotation(
      source,
      0,
      'SIDEWAYS',
      const Offset(300, 300),
      Colors.black,
      20,
    );
    final PdfDocument document = PdfDocument(inputBytes: out);
    final Rect line = PdfTextExtractor(document)
        .extractTextLines()
        .firstWhere((l) => l.text.contains('SIDEWAYS'))
        .bounds;
    document.dispose();
    expect(line.height, greaterThan(line.width));
    // Up the page from where it was put. Of turned text the extractor only
    // measures the last letter.
    expect(line.center.dx, closeTo(300, 20));
    expect(line.top, closeTo(192, 5));
  });

  test('a deleted page is not left in the file', () async {
    final Uint8List source = await documentOf(['KEEPME', 'SECRETPAGE']);
    expect(latin1.decode(source), contains('SECRETPAGE'));
    final Uint8List out = await PdfService.renderDeletePages(source, [1]);
    expect(textOf(out), contains('KEEPME'));
    expect(out.length, lessThan(source.length));
    expect(latin1.decode(out), isNot(contains('SECRETPAGE')));
  });

  test('file names fit the file system', () {
    final String long = 'ș' * 400;
    final String safe = PdfTools.safeFileName('$long.xlsx');
    expect(utf8.encode(safe).length, lessThanOrEqualTo(200));
    expect(safe, endsWith('ș.xlsx'));
    expect(utf8.encode(PdfTools.safeFileName('😀' * 300)).length % 4, 0);
    expect(PdfTools.safeFileName('..'), 'document');
    expect(PdfTools.safeFileName('a/b.pdf'), 'a_b.pdf');
  });

  test('a page number too long to be one is refused in words', () {
    expect(
      () => PdfTools.parseRanges('99999999999999999999999', 5),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('outside this document'),
        ),
      ),
    );
  });

  group('photos', () {
    test('a grey picture with a clear background keeps it', () async {
      final img.Image grey = img.Image(width: 8, height: 8, numChannels: 2);
      final Uint8List out = await PdfService.normalizePhoto(img.encodePng(grey));
      final img.Image back = img.decodeImage(out)!;
      expect(back.numChannels, 4);
      expect(back.getPixel(4, 4).a, 0);
    });

    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('scan'));
    tearDown(() => folder.deleteSync(recursive: true));

    Future<img.Image> scanned(img.Image picture) async {
      final File file = File('${folder.path}/a.png')
        ..writeAsBytesSync(img.encodePng(picture));
      final Uint8List? out = await ScanService.render(
        ScanPage(sourcePath: file.path, filter: ScanFilter.original),
      );
      return img.decodeImage(out!)!;
    }

    test('a scan has no white line down its far edges', () async {
      final img.Image dark = img.Image(width: 64, height: 48);
      img.fill(dark, color: img.ColorRgb8(20, 20, 20));
      final img.Image out = await scanned(dark);
      expect(out.width, 64);
      for (final (int x, int y) in [(0, 0), (63, 20), (30, 47), (63, 47)]) {
        expect(out.getPixel(x, y).r, lessThan(40), reason: '$x,$y');
      }
    });

    test('what is clear in a scanned picture is paper, not ink', () async {
      final img.Image clear = img.Image(width: 32, height: 32, numChannels: 4);
      expect((await scanned(clear)).getPixel(16, 16).r, greaterThan(240));
    });
  });
}
