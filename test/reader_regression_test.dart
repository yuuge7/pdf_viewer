import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_viewer/services/document_import.dart';
import 'package:pdf_viewer/services/flow_document.dart';
import 'package:pdf_viewer/services/html_reader.dart';
import 'package:pdf_viewer/services/odt_reader.dart';
import 'package:pdf_viewer/services/pptx_reader.dart';
import 'package:pdf_viewer/services/rtf_reader.dart';

Uint8List zip(Map<String, String> parts) {
  final Archive archive = Archive();
  parts.forEach((name, text) {
    archive.addFile(ArchiveFile.bytes(name, utf8.encode(text)));
  });
  return ZipEncoder().encodeBytes(archive);
}

List<String> textsOf(FlowDocument doc) => [
  for (final FlowBlock b in doc.blocks)
    if (b is FlowParagraph) b.text,
];

/// Each row of the first table, cell by cell, with `*n` for a span.
List<List<String>> tableOf(FlowDocument doc) => [
  for (final FlowRow row in doc.blocks.whereType<FlowTable>().first.rows)
    [
      for (final FlowCell cell in row.cells)
        '${cell.blocks.whereType<FlowParagraph>().map((p) => p.text).join('/')}'
            '${cell.span > 1 ? '*${cell.span}' : ''}',
    ],
];

void main() {
  group('HTML', () {
    test('the parameters of an address are not symbols', () {
      const String url = 'https://example.com/?id=1&lang=en&part=2&copy=3';
      expect(textsOf(HtmlReader.read('<p>$url</p>')), [url]);
      expect(
        textsOf(HtmlReader.read('<p>&lang;x&rang; &copy 2024 &amp &sum;</p>')),
        ['\u2329x\u232A \u00A9 2024 & \u2211'],
      );
    });

    test('rows and cells left open are closed by the next ones', () {
      expect(
        tableOf(
          HtmlReader.read('<table><tr><td>a<td>b<tr><td>c<td>d</table>'),
        ),
        [
          ['a', 'b'],
          ['c', 'd'],
        ],
      );
    });

    test('a cell over two rows holds its column in the second', () {
      expect(
        tableOf(
          HtmlReader.read(
            '<table><tr><td rowspan="2">a</td><td>b</td></tr>'
            '<tr><td>c</td></tr><tr><td>d</td><td>e</td></tr></table>',
          ),
        ),
        [
          ['a', 'b'],
          ['', 'c'],
          ['d', 'e'],
        ],
      );
    });

    test('a short row uses up the tall cell beyond its end', () {
      expect(
        tableOf(
          HtmlReader.read(
            '<table><tr><td>a<td>b<td>c<td rowspan=2>d'
            '<tr><td>e<tr><td>f<td>g<td>h<td>i</table>',
          ),
        ),
        [
          ['a', 'b', 'c', 'd'],
          ['e', '', '', ''],
          ['f', 'g', 'h', 'i'],
        ],
      );
    });

    test('a stray end tag in a cell does not end what the table is in', () {
      final FlowDocument doc = HtmlReader.read(
        '<div style="color:#ff0000"><table><tr><td>x</div></td></tr></table>after</div>',
      );
      expect(
        doc.blocks.whereType<FlowParagraph>().last.runs.single.color,
        0xFF0000,
      );
    });

    test('scripts end at their own tag even after letters that change '
        'length in lower case', () {
      expect(
        textsOf(HtmlReader.read('İİİİ<script>x</SCRIPT>after')),
        ['İİİİafter'],
      );
    });

    test('named, Windows and impossible character references', () {
      expect(textsOf(HtmlReader.read('&Agrave;&alpha;&hearts;')), ['Àα♥']);
      expect(textsOf(HtmlReader.read('it&#146;s')), ['it\u2019s']);
      expect(textsOf(HtmlReader.read('a&#xD800;b')), ['a\uFFFDb']);
    });

    test('colours no number can hold do not stop the page', () {
      final FlowDocument doc = HtmlReader.read(
        '<p style="color:rgb(99999999999999999999, 0%, 50%)">x</p>',
      );
      expect(
        (doc.blocks.single as FlowParagraph).runs.single.color,
        0xFF0080,
      );
    });

    test('nesting without end is flattened, not followed', () {
      expect(
        textsOf(HtmlReader.read('${'<div>' * 100000}deep')),
        ['deep'],
      );
    });
  });

  group('Rich Text', () {
    String read(String body) => textsOf(
      RtfReader.read(Uint8List.fromList(latin1.encode(body))),
    ).join('|');

    test('bytes are read in the code page the document or font is in', () {
      expect(read(r"{\rtf1\ansicpg1250 \'e3\'ba\'fe\par}"), 'ăşţ');
      expect(
        read(
          r"{\rtf1\ansi\ansicpg1252{\fonttbl{\f0\fcharset0 A;}{\f1\fcharset204 B;}}"
          r"\f0 \'e3\f1 \'cf\'f0\par}",
        ),
        'ãПр',
      );
      expect(
        read(
          r"{\rtf1\ansi\ansicpg1252\deff0{\fonttbl{\f0\fcharset0 A;}{\f1\fcharset204 B;}}"
          r"{\f1 \'cf\plain caf\'e9\par}}",
        ),
        'Пcafé',
      );
    });

    test('a fallback ends with its group, and codes are sixteen bits', () {
      expect(read(r'{\rtf1 {\u259}abc\par}'), 'ăabc');
      expect(read(r'{\rtf1 \u-3913?x\par}'), '\uF0B7x');
      expect(() => read(r'{\rtf1 \u99999999?x\par}'), returnsNormally);
    });

    test('a picture is its data, not the id beside it', () {
      final String hex = [
        for (final int b in [0xFF, 0xD8, 0xFF, 1, 2, 3, 4, 5, 6])
          b.toRadixString(16).padLeft(2, '0'),
      ].join();
      final FlowDocument doc = RtfReader.read(
        Uint8List.fromList(
          latin1.encode(
            r'{\rtf1{\pict{\*\blipuid 0123456789abcdef}\jpegblip ' '$hex}}',
          ),
        ),
      );
      expect(
        doc.blocks.whereType<FlowImage>().single.bytes,
        [0xFF, 0xD8, 0xFF, 1, 2, 3, 4, 5, 6],
      );
    });

    test('raw picture data may hold braces', () {
      final FlowDocument doc = RtfReader.read(
        Uint8List.fromList(
          latin1.encode(r'{\rtf1{\pict\jpegblip\bin9 }}{{\\}}}}after\par}'),
        ),
      );
      expect(
        String.fromCharCodes(doc.blocks.whereType<FlowImage>().single.bytes),
        r'}}{{\\}}}',
      );
      expect(textsOf(doc).last, 'after');
    });
  });

  group('OpenDocument', () {
    FlowDocument read(String styles, String body) => OdtReader.read(
      zip({
        'content.xml':
            '<o:document-content xmlns:o="o" xmlns:t="t" xmlns:s="s" xmlns:b="b">'
            '<o:automatic-styles>$styles</o:automatic-styles>'
            '<o:body><o:text>$body</o:text></o:body></o:document-content>',
      }),
    );

    test('white space in the file is layout, not text', () {
      expect(
        textsOf(read('', '<t:p>\n   one\n   two <t:span> three</t:span></t:p>')),
        ['one two three'],
      );
    });

    test('a nested list goes by the style of the one around it', () {
      const String style =
          '<t:list-style s:name="L"><t:list-level-style-bullet t:level="1"/>'
          '<t:list-level-style-number t:level="2"/></t:list-style>';
      expect(
        textsOf(
          read(
            style,
            '<t:list t:style-name="L"><t:list-item><t:p>a</t:p>'
            '<t:list><t:list-item><t:p>b</t:p></t:list-item></t:list>'
            '</t:list-item></t:list>',
          ),
        ),
        ['\u2022\ta', '1.\tb'],
      );
    });

    test('a list that carries on does not start again at one', () {
      const String style =
          '<t:list-style s:name="L"><t:list-level-style-number t:level="1"/></t:list-style>';
      expect(
        textsOf(
          read(
            style,
            '<t:list t:style-name="L"><t:list-item><t:p>a</t:p></t:list-item></t:list>'
            '<t:p>between</t:p>'
            '<t:list t:style-name="L" t:continue-numbering="true"><t:list-item><t:p>b</t:p></t:list-item></t:list>',
          ),
        ),
        ['1.\ta', 'between', '2.\tb'],
      );
    });

    test('cells under a tall one keep the row in its columns', () {
      expect(
        tableOf(
          read(
            '',
            '<b:table><b:table-row>'
            '<b:table-cell b:number-rows-spanned="2" b:number-columns-spanned="2"><t:p>a</t:p></b:table-cell>'
            '<b:covered-table-cell/><b:table-cell b:number-columns-repeated="2"><t:p>b</t:p></b:table-cell>'
            '</b:table-row><b:table-row><b:covered-table-cell b:number-columns-repeated="2"/>'
            '<b:table-cell><t:p>c</t:p></b:table-cell></b:table-row></b:table>',
          ),
        ),
        [
          ['a*2', 'b', 'b'],
          ['', '', 'c'],
        ],
      );
    });
  });

  group('PowerPoint', () {
    test('a cell merged downwards keeps its column, and either form of '
        'alternate content is read once', () {
      String cell(String text, [String attributes = '']) =>
          '<tc $attributes><txBody><p><r><t>$text</t></r></p></txBody></tc>';
      final FlowDocument doc = PptxReader.read(
        zip({
          'ppt/presentation.xml':
              '<presentation xmlns:r="r"><sldId r:id="a"/></presentation>',
          'ppt/_rels/presentation.xml.rels':
              '<Relationships><Relationship Id="a" Target="s.xml"/></Relationships>',
          'ppt/s.xml':
              '<sld><spTree><AlternateContent><Choice/><Fallback>'
              '<sp><txBody><p><r><t>note</t></r></p></txBody></sp></Fallback></AlternateContent>'
              '<graphicFrame><tbl>'
              '<tr>${cell('a', 'rowSpan="2" gridSpan="2"')}${cell('', 'hMerge="1"')}${cell('b')}</tr>'
              '<tr>${cell('', 'vMerge="1" gridSpan="2"')}${cell('', 'hMerge="1" vMerge="1"')}${cell('c')}</tr>'
              '</tbl></graphicFrame></spTree></sld>',
        }),
      );
      expect(textsOf(doc), ['note']);
      expect(tableOf(doc), [
        ['a*2', 'b'],
        ['*2', 'c'],
      ]);
    });
  });

  test('a CSV in UTF-16 is still a spreadsheet', () {
    final Uint8List head = Uint8List.fromList([
      0xFF, 0xFE, //
      for (final int c in 'a\tb\n'.codeUnits) ...[c, 0],
    ]);
    expect(DocumentImport.sniff(head, name: 'x.csv'), ImportKind.sheet);
    expect(DocumentImport.sniff(head, name: 'x.txt'), ImportKind.text);
    expect(
      DocumentImport.sniff(Uint8List.fromList([1, 0, 2]), name: 'x.txt'),
      ImportKind.unsupported,
    );
  });
}
