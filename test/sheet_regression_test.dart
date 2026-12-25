import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_viewer/services/sheet/formula.dart';
import 'package:pdf_viewer/services/sheet/number_format.dart';
import 'package:pdf_viewer/services/sheet/sheet_styles.dart';
import 'package:pdf_viewer/services/sheet/workbook.dart';
import 'package:pdf_viewer/services/sheet/xlsx_file.dart';
import 'package:pdf_viewer/services/zip_package.dart';

const String _main =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _rel =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _pkg = 'http://schemas.openxmlformats.org/package/2006';

/// A workbook of one or two sheets around the given XML, plus [parts].
Uint8List workbook(
  String sheet, {
  String? second,
  String names = '',
  String styles = '',
  Map<String, String> parts = const {},
}) {
  final Archive archive = Archive();
  void add(String name, String content) =>
      archive.addFile(ArchiveFile.bytes(name, utf8.encode(content)));
  add(
    '[Content_Types].xml',
    '<Types xmlns="$_pkg/content-types">'
        '<Override PartName="/xl/tables/table1.xml" ContentType="table"/></Types>',
  );
  add(
    'xl/workbook.xml',
    '<workbook xmlns="$_main" xmlns:r="$_rel"><sheets>'
        '<sheet name="Data" sheetId="1" r:id="rId1"/>'
        '${second == null ? '' : '<sheet name="Q1" sheetId="2" r:id="rId2"/>'}'
        '</sheets>$names</workbook>',
  );
  add(
    'xl/_rels/workbook.xml.rels',
    '<Relationships xmlns="$_pkg/relationships">'
        '<Relationship Id="rId1" Type="$_rel/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="$_rel/worksheet" Target="/xl/worksheets/sheet2.xml"/>'
        '</Relationships>',
  );
  if (styles.isNotEmpty) add('xl/styles.xml', styles);
  add('xl/worksheets/sheet1.xml', sheet);
  if (second != null) add('xl/worksheets/sheet2.xml', second);
  parts.forEach(add);
  return ZipEncoder().encodeBytes(archive);
}

/// A sheet holding [rows], each a list of cell texts: `=` for formulas,
/// numbers as numbers, the rest as text.
String sheetOf(List<List<Object?>> rows, {String before = '', String after = ''}) {
  final StringBuffer out = StringBuffer(
    '<worksheet xmlns="$_main" xmlns:r="$_rel">$before<sheetData>',
  );
  for (int r = 0; r < rows.length; r++) {
    out.write('<row r="${r + 1}">');
    for (int c = 0; c < rows[r].length; c++) {
      final Object? value = rows[r][c];
      final String at = cellName(r, c);
      if (value is num) {
        out.write('<c r="$at"><v>$value</v></c>');
      } else if (value is String && value.startsWith('=')) {
        out.write('<c r="$at"><f>${value.substring(1)}</f></c>');
      } else if (value != null) {
        out.write('<c r="$at" t="inlineStr"><is><t>$value</t></is></c>');
      }
    }
    out.write('</row>');
  }
  out.write('</sheetData>$after</worksheet>');
  return out.toString();
}

String partOf(Uint8List bytes, String name) => utf8.decode(
  ZipDecoder().decodeBytes(bytes).findFile(name)!.readBytes()!,
);

const String _sheet1 = 'xl/worksheets/sheet1.xml';

/// A value worked out in a book of its own, [cells] being typed in first.
Object? calc(String formula, [Map<String, String> cells = const {}]) {
  final Workbook book = XlsxFile.blank();
  cells.forEach((at, text) {
    final (int row, int col) = parseCellName(at)!;
    book.setInput(0, row, col, text);
  });
  book.setInput(0, 50, 9, '=$formula');
  return book.valueAt(0, 50, 9);
}

void main() {
  group('formulas', () {
    test('a sheet whose name reads as a cell keeps its quotes', () {
      String down(String f) => Formula.offset(f, 1, 0);
      expect(down("'Q1'!A1"), "'Q1'!A2");
      expect(down("'R1C1'!A1"), "'R1C1'!A2");
      expect(down("'TRUE'!A1"), "'TRUE'!A2");
      expect(down('Data!A1'), 'Data!A2');
    });

    test('references move inside formulas that cannot be worked out', () {
      String down(String f) => Formula.offset(f, 1, 0);
      expect(down('XLOOKUP(A1,B:B,C:C)+{1,2}'), 'XLOOKUP(A2,B:B,C:C)+{1,2}');
      expect(down('SUM(Sales[Q1])+A1'), 'SUM(Sales[Q1])+A2');
      expect(down('[1]Sheet1!A1+A1'), '[1]Sheet1!A1+A2');
      expect(down('SUM(Jan:Mar!B2)+A1'), 'SUM(Jan:Mar!B2)+A2');
      expect(down('Übersicht!A1'), "'Übersicht'!A2");
    });

    test('a result too large to hold is an error, not infinity', () {
      expect(calc('10^400'), SheetError.num);
      expect(calc('ROUND(5,400)'), 5);
      expect(calc('ROUND(5,-400)'), 0);
      expect(calc('A1+1', {'A1': 'NaN'}), SheetError.value);
      expect(calc('YEAR(1E300)'), SheetError.num);
    });

    test('text in cells is passed over, and errors only where they count', () {
      expect(calc('SUM(A1,B1)', {'A1': 'x', 'B1': '3'}), 3);
      expect(calc('COUNT(A1,B1,C1)', {'A1': 'x', 'B1': '3', 'C1': '=1/0'}), 1);
      expect(calc('+A1', {'A1': 'word'}), 'word');
    });

    test('COUNTIF patterns match text, and only text', () {
      const Map<String, String> cells = {
        'A1': 'apple',
        'A2': 'ample',
        'A3': '12',
        'A4': 'a*e',
      };
      expect(calc('COUNTIF(A1:A5,"*")', cells), 3);
      expect(calc('COUNTIF(A1:A5,"a?p*")', cells), 2);
      expect(calc('COUNTIF(A1:A5,"a~*e")', cells), 1);
    });

    test('blanks in a range far past the end of the sheet are counted', () {
      expect(calc('COUNTBLANK(A1:A1000)', {'A1': '5'}), 999);
      expect(
        calc('SUMIF(A1:A1000,">1",B1:B1000)', {'A2': '5', 'B2': '7'}),
        7,
      );
    });

    test('approximate VLOOKUP looks past a text heading', () {
      expect(
        calc('VLOOKUP(15,A1:B4,2)', {
          'A1': 'From',
          'B1': 'Rate',
          'A2': '10',
          'B2': '1',
          'A3': '20',
          'B3': '2',
        }),
        1,
      );
    });

    test('ten thousand formulas in a chain do not exhaust the stack', () {
      final Workbook book = XlsxFile.blank();
      book.setInput(0, 0, 0, '1');
      for (int row = 1; row < 10000; row++) {
        book.setInput(0, row, 0, '=A$row+1');
      }
      expect(book.valueAt(0, 9999, 0), 10000);
    });

    test('a range where one value is wanted is left to the file', () {
      expect(Formula.isSupported('A1:A3*2'), isTrue);
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetData><row r="1">'
          '<c r="A1"><v>1</v></c>'
          '<c r="B1"><f t="array" ref="B1">SUM(A1:A3*2)</f><v>12</v></c>'
          '<c r="C1"><f>SUM(A1:A3*2)</f><v>12</v></c>'
          '</row></sheetData></worksheet>',
        ),
      );
      expect(book.valueAt(0, 0, 1), 12);
      expect(book.valueAt(0, 0, 2), 12);
    });
  });

  group('formulas, again', () {
    test('a formula reading an empty cell is 0', () {
      expect(calc('+A1'), 0);
      expect(calc('A1'), 0);
      expect(calc('IF(TRUE,A1)'), 0);
      expect(calc('IF(TRUE,"")'), '');
    });

    test('SUMIF of blanks counts those past the end of the sheet', () {
      final Workbook book = XlsxFile.read(
        workbook(
          sheetOf([
            for (int r = 0; r < 20; r++) [for (int c = 0; c < 26; c++) 1],
          ]),
          second: sheetOf([
            ['x'],
          ]),
        ),
      );
      book.setInput(0, 30, 0, "=SUMIF('Q1'!A1:Z20,\"\",A1:Z20)");
      book.setInput(0, 31, 0, "=COUNTIF('Q1'!A1:Z20,\"\")");
      expect(book.valueAt(0, 30, 0), 519);
      expect(book.valueAt(0, 31, 0), 519);
    });

    test('SUMIF adds up as many cells as it tests', () {
      expect(
        calc('SUMIF(A1:A3,">1",B1)', {
          'A1': '1', 'A2': '2', 'A3': '3', //
          'B1': '10', 'B2': '20', 'B3': '30',
        }),
        50,
      );
    });

    test('long columns that lean on all of what is above, or below', () {
      final Workbook book = XlsxFile.blank();
      book.setInput(0, 0, 0, '1');
      for (int r = 1; r < 1500; r++) {
        book.setInput(0, r, 0, '=MAX(A\$1:A$r)+1');
        book.setInput(0, r - 1, 1, '=MAX(B${r + 1}:B\$1500)+1');
      }
      expect(book.valueAt(0, 1499, 0), 1500);
      expect(book.valueAt(0, 0, 1), 1499);
    });

    test('SUMIF looks ahead into the cells it widens to', () {
      final Workbook book = XlsxFile.blank();
      const int rows = 600;
      for (int r = 0; r < rows; r++) {
        book.setInput(0, r, 0, '1');
        book.setInput(0, r, 1, r == rows - 1 ? '=A$rows' : '=B${r + 2}+A${r + 1}');
      }
      book.setInput(0, 0, 2, '=SUMIF(A1:A$rows,">0",B1)');
      expect(book.valueAt(0, 0, 2), rows * (rows + 1) / 2);
      expect(book.valueAt(0, 0, 1), rows);
    });

    test('a circle is an error wherever it is entered', () {
      final Workbook book = XlsxFile.blank();
      book.setInput(0, 0, 0, '=B1+1');
      book.setInput(0, 0, 1, '=C1+1');
      book.setInput(0, 0, 2, '=A1+1');
      expect(book.valueAt(0, 0, 1), isA<SheetError>());
      expect(book.valueAt(0, 0, 0), isA<SheetError>());
    });
  });

  group('number formats', () {
    test('many decimals on a large number', () {
      expect(
        NumberFormat.format(1234567890, '0.0000000000'),
        '1234567890.0000000000',
      );
      expect(
        NumberFormat.format(-123456789012345, '0.${'0' * 14}'),
        '-123456789012345.${'0' * 14}',
      );
    });

    test('only American formats are month first', () {
      for (final String code in ['mm/dd/yyyy', 'm/d/yy', 'dddd, mmmm d, yyyy']) {
        expect(NumberFormat.isMonthFirst(code), isTrue, reason: code);
      }
      for (final String code in [
        'dd/mm/yyyy', 'yyyy-mm-dd', 'yyyy/mm/dd', 'mmm-yy', 'mmmm yyyy', //
        'd-mmm-yy', 'hh:mm',
      ]) {
        expect(NumberFormat.isMonthFirst(code), isFalse, reason: code);
      }
    });

    test('the parts that used to be dropped', () {
      expect(NumberFormat.format(5, '@'), '5');
      expect(NumberFormat.format(5, 'General "kg"'), '5 kg');
      expect(NumberFormat.format(1.5, '[h]:mm'), '36:00');
      expect(NumberFormat.format(1 / 24, '[mm]:ss'), '60:00');
      expect(NumberFormat.format(59.6 / 86400, '[mm]:ss'), '01:00');
      expect(NumberFormat.format(3599.7 / 86400, '[h]:mm:ss'), '1:00:00');
      expect(NumberFormat.format(867530012345678, '0'), '867530012345678');
      expect(NumberFormat.format(5000000000000, '0.00'), '5000000000000.00');
      expect(NumberFormat.format(123456789012, '0.0000'), '123456789012.0000');
      expect(NumberFormat.format(1.005, '0.00'), '1.01');
      expect(NumberFormat.format(-0.285, '0.00'), '-0.29');
      expect(NumberFormat.format(0.00000012, '0.00'), '0.00');
      expect(NumberFormat.format(999.996, '0.00'), '1000.00');
      expect(NumberFormat.format(-5, '0;-0.0'), '-5.0');
    });

    test('nothing in a file can make painting a cell throw', () {
      for (final double value in [1e300, -1e300, -5, 3e6, 1e21]) {
        for (final String code in [
          'yyyy-mm-dd',
          '0.${'0' * 40}',
          '#,##0.00',
          '0.00E+00',
          '[ss]',
        ]) {
          expect(
            () => NumberFormat.format(value, code),
            returnsNormally,
            reason: '$value as $code',
          );
        }
      }
    });
  });

  group('typing', () {
    late Workbook book;
    setUp(() => book = XlsxFile.blank());
    Object? typed(String text, {String? format}) {
      if (format != null) {
        book.applyStyle(
          0,
          const CellRange(0, 0, 0, 0),
          StyleChange(numFmt: format),
        );
      }
      book.setInput(0, 0, 0, text);
      return book.sheets[0].cell(0, 0)!.value;
    }

    test('a comma is a decimal unless it can only group thousands', () {
      expect(typed('3,14'), 3.14);
      expect(typed('1,234'), 1234);
      expect(typed('1,234.5'), 1234.5);
      expect(typed('1.234,56'), 1234.56);
      expect(typed('0,125'), 0.125);
      expect(typed('-0,500'), -0.5);
      expect(typed('1,2,3'), '1,2,3');
      expect(typed('12,5%'), 0.125);
    });

    test('an account number keeps every digit', () {
      expect(typed('4111111111111111'), '4111111111111111');
    });

    test('dates follow the order the cell shows them in', () {
      final double october = NumberFormat.serialOf(DateTime(2026, 10, 3));
      expect(typed('10/3/2026', format: 'mm/dd/yyyy'), october);
      expect(typed('3/10/2026', format: 'dd/mm/yyyy'), october);
      expect(typed('3 Oct 2026'), october);
      expect(typed('2026-10-03 12:00'), october + 0.5);
      expect(typed('31/02/2026'), '31/02/2026');
    });

    test('opening a cell and leaving it changes nothing', () {
      void same(String text, {String? format}) {
        final Object? before = typed(text, format: format);
        final String shown = book.inputOf(0, 0, 0);
        book.setInput(0, 0, 0, shown);
        expect(
          book.sheets[0].cell(0, 0)!.value,
          before,
          reason: '$text shown as $shown',
        );
      }

      same('123456789012');
      same('0.1234567890123');
      same("'007");
      same("'=not a formula");
      same("''quoted'");
      same('4111111111111111');
      same('14/10/2026', format: 'mmm-yy');
      same('14/10/2026 13:45');
      same('007', format: '@');
    });
  });

  group('undo', () {
    test('takes back what an insertion did to the other sheets', () {
      final Workbook book = XlsxFile.read(
        workbook(
          sheetOf([
            [1],
            [2],
          ]),
          second: sheetOf([
            ['=Data!A2'],
          ]),
        ),
      );
      final List<SheetSnapshot> before = book.snapshot();
      book.shift(0, 0, 1, columns: false);
      expect(book.sheets[1].cell(0, 0)!.formula, 'Data!A3');
      book.restore(before);
      expect(book.sheets[1].cell(0, 0)!.formula, 'Data!A2');
      expect(book.valueAt(1, 0, 0), 2);
      expect(book.sheets[0].shifts, isEmpty);
    });

    test('a snapshot is not touched by what comes after it', () {
      final Workbook book = XlsxFile.blank();
      book.setInput(0, 0, 0, '1');
      final List<SheetSnapshot> before = book.snapshot();
      book.setInput(0, 0, 0, '2');
      book.applyStyle(
        0,
        const CellRange(0, 0, 0, 0),
        const StyleChange(bold: true),
      );
      book.restore(before);
      expect(book.sheets[0].cell(0, 0)!.value, 1);
      expect(book.sheets[0].cell(0, 0)!.style, 0);
      book.setInput(0, 0, 0, '3');
      book.restore(before);
      expect(book.sheets[0].cell(0, 0)!.value, 1);
    });
  });

  group('saving', () {
    test('twice gives the same file as once', () {
      final Workbook book = XlsxFile.read(
        workbook(
          sheetOf(
            [
              [1],
              ['=A1'],
            ],
            before: '<cols><col min="1" max="1" width="20" style="3"/></cols>',
            after:
                '<conditionalFormatting sqref="A1:A2"><cfRule type="expression" priority="1"><formula>A1&gt;1</formula></cfRule></conditionalFormatting>',
          ),
        ),
      );
      book.shift(0, 0, 1, columns: false);
      book.shift(0, 0, 1, columns: true);
      final Uint8List once = XlsxFile.write(book);
      final Uint8List twice = XlsxFile.write(book);
      expect(partOf(twice, _sheet1), partOf(once, _sheet1));
      expect(partOf(once, _sheet1), contains('sqref="B2:B3"'));
      expect(partOf(once, _sheet1), contains('<formula>B2>1</formula>'));
      expect(
        partOf(once, _sheet1),
        contains('<col min="2" max="2" width="20" style="3"/>'),
      );
    });

    test('names, filters, links, charts and comments follow the cells', () {
      final Uint8List file = workbook(
        sheetOf(
          [
            ['Item', 'Price'],
            ['Pen', 1],
            ['Cup', 2],
          ],
          after:
              '<autoFilter ref="A1:B3"><filterColumn colId="1"/></autoFilter>'
              '<hyperlinks><hyperlink ref="A2" location="Data!A3"/><hyperlink ref="A3" location="x"/></hyperlinks>'
              '<drawing r:id="rId1"/><legacyDrawing r:id="rId2"/>',
        ),
        names:
            '<definedNames><definedName name="Prices">Data!\$B\$2:\$B\$3</definedName></definedNames>',
        parts: {
          'xl/worksheets/_rels/sheet1.xml.rels':
              '<Relationships xmlns="$_pkg/relationships">'
              '<Relationship Id="rId1" Type="$_rel/drawing" Target="../drawings/drawing1.xml"/>'
              '<Relationship Id="rId2" Type="$_rel/vmlDrawing" Target="../drawings/vml1.vml"/>'
              '<Relationship Id="rId3" Type="$_rel/comments" Target="../comments1.xml"/>'
              '</Relationships>',
          'xl/drawings/drawing1.xml':
              '<d:wsDr xmlns:d="d"><d:twoCellAnchor><d:from><d:col>3</d:col><d:colOff>5</d:colOff><d:row>2</d:row><d:rowOff>5</d:rowOff></d:from></d:twoCellAnchor></d:wsDr>',
          'xl/drawings/vml1.vml':
              '<xml xmlns:v="v" xmlns:x="x"><v:shape><x:ClientData ObjectType="Note"><x:Anchor>1, 15, 1, 2, 3, 15, 5, 4</x:Anchor><x:Row>2</x:Row><x:Column>0</x:Column></x:ClientData></v:shape></xml>',
          'xl/comments1.xml':
              '<comments xmlns="$_main"><commentList><comment ref="A3"/></commentList></comments>',
          'xl/charts/chart1.xml':
              '<c:chart xmlns:c="c"><c:f>Data!\$B\$2:\$B\$3</c:f></c:chart>',
        },
      );
      final Workbook book = XlsxFile.read(file);
      book.shift(0, 1, 1, columns: false);
      book.shift(0, 0, 1, columns: true);
      final Uint8List out = XlsxFile.write(book);
      final String sheet = partOf(out, _sheet1);
      expect(sheet, contains('<autoFilter ref="B1:C4">'));
      expect(sheet, contains('colId="1"'));
      expect(sheet, contains('ref="B3" location="Data!B4"'));
      expect(
        partOf(out, 'xl/workbook.xml'),
        contains(r'Data!$C$3:$C$4</definedName>'),
      );
      expect(partOf(out, 'xl/charts/chart1.xml'), contains(r'$C$3:$C$4'));
      expect(partOf(out, 'xl/comments1.xml'), contains('ref="B4"'));
      final String vml = partOf(out, 'xl/drawings/vml1.vml');
      expect(vml, contains('<x:Row>3</x:Row><x:Column>1</x:Column>'));
      expect(vml, contains('2, 15, 2, 2, 4, 15, 6, 4'));
      expect(
        partOf(out, 'xl/drawings/drawing1.xml'),
        contains('<d:col>4</d:col><d:colOff>5</d:colOff><d:row>3</d:row>'),
      );
    });

    test('a dynamic array stays one when it is moved and made bold', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetData><row r="1">'
          '<c r="A1"><v>1</v></c>'
          '<c r="B1" cm="1"><f t="array" ref="B1:B2">UNIQUE(A1:A2)</f><v>1</v></c>'
          '</row></sheetData></worksheet>',
        ),
      );
      book.shift(0, 0, 1, columns: false);
      book.applyStyle(
        0,
        const CellRange(1, 1, 1, 1),
        const StyleChange(bold: true),
      );
      final String sheet = partOf(XlsxFile.write(book), _sheet1);
      expect(sheet, contains('cm="1"'));
      expect(sheet, contains('<f t="array" ref="B2:B3">UNIQUE(A2:A3)</f>'));
      expect(sheet, isNot(contains('s="0"')));
    });

    test('a rule keeps its meaning when its first row goes', () {
      final Workbook book = XlsxFile.read(
        workbook(
          sheetOf(
            [
              ['h'],
              [1, 2],
              [2, 3],
              [3, 4],
            ],
            after:
                '<conditionalFormatting sqref="A2:B4"><cfRule type="expression" priority="1"><formula>\$A2&gt;2</formula></cfRule>'
                '<cfRule type="colorScale" priority="2"><colorScale><cfvo type="num" val="\$A\$4"/><cfvo type="max"/></colorScale></cfRule></conditionalFormatting>'
                '<dataValidations count="1"><dataValidation type="custom" sqref="B2:B4"><formula1>A2&gt;0</formula1></dataValidation></dataValidations>',
          ),
        ),
      );
      book.shift(0, 1, -1, columns: false);
      final String sheet = partOf(XlsxFile.write(book), _sheet1);
      expect(sheet, contains('sqref="A2:B3"'));
      expect(sheet, contains(RegExp(r'<formula>\$A2(>|&gt;)2</formula>')));
      expect(sheet, contains(RegExp(r'<formula1>A2(>|&gt;)0</formula1>')));
      expect(sheet, contains(r'val="$A$3"'));
      expect(sheet, isNot(contains('#REF!')));
    });

    test('a what-if table moves with its cells, or leaves its numbers', () {
      Workbook read() => XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetData>'
          '<row r="1"><c r="B1"><v>7</v></c></row>'
          '<row r="3"><c r="B3"><f t="dataTable" ref="B3:B9" dt2D="0" dtr="0" r1="B1"/><v>4</v></c></row>'
          '</sheetData></worksheet>',
        ),
      );
      final Workbook moved = read()..shift(0, 0, 1, columns: false);
      final String sheet = partOf(XlsxFile.write(moved), _sheet1);
      expect(sheet, contains('ref="B4:B10"'));
      expect(sheet, contains('r1="B2"'));

      final Workbook cut = read()..shift(0, 0, -1, columns: false);
      final String left = partOf(XlsxFile.write(cut), _sheet1);
      expect(left, isNot(contains('dataTable')));
      expect(left, contains('<v>4</v>'));
    });

    group('a table', () {
      test('array formulas follow a heading that is retyped', () {
        final Workbook book = XlsxFile.read(
          workbook(
            sheetOf([
              ['Item', 'Price'],
              ['Pen', 1],
            ], after: '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>'),
            second:
                '<worksheet xmlns="$_main"><sheetData><row r="1">'
                '<c r="A1" cm="1"><f t="array" ref="A1">UNIQUE(Sales[Item])</f><v>1</v></c>'
                '</row></sheetData></worksheet>',
            parts: {
              'xl/worksheets/_rels/sheet1.xml.rels':
                  '<Relationships xmlns="$_pkg/relationships">'
                  '<Relationship Id="rId1" Type="$_rel/table" Target="../tables/table1.xml"/></Relationships>',
              'xl/tables/table1.xml':
                  '<table xmlns="$_main" id="1" name="Sales" displayName="Sales" ref="A1:B2">'
                  '<tableColumns count="2"><tableColumn id="1" name="Item"/><tableColumn id="2" name="Price"/></tableColumns></table>',
            },
          ),
        );
        book.setInput(0, 0, 0, 'Area');
        expect(
          partOf(XlsxFile.write(book), 'xl/worksheets/sheet2.xml'),
          contains('UNIQUE(Sales[Area])'),
        );
      });

      Uint8List file() => workbook(
        sheetOf([
          ['Item', 'Price', '=SUM(Sales[Price])'],
          ['Pen', 1],
          ['Cup', 2],
        ], after: '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>'),
        parts: {
          'xl/worksheets/_rels/sheet1.xml.rels':
              '<Relationships xmlns="$_pkg/relationships">'
              '<Relationship Id="rId1" Type="$_rel/table" Target="../tables/table1.xml"/></Relationships>',
          'xl/tables/table1.xml':
              '<table xmlns="$_main" id="1" name="Sales" displayName="Sales" ref="A1:B3"><autoFilter ref="A1:B3"/>'
              '<tableColumns count="2"><tableColumn id="1" name="Item"/><tableColumn id="2" name="Price"/></tableColumns></table>',
        },
      );
      const String table = 'xl/tables/table1.xml';

      test('grows with a row inserted in it', () {
        final Workbook book = XlsxFile.read(file());
        book.shift(0, 2, 1, columns: false);
        final Uint8List out = XlsxFile.write(book);
        expect(partOf(out, table), contains('ref="A1:B4"><autoFilter ref="A1:B4"'));
      });

      test('takes the name of a heading that is retyped', () {
        final Workbook book = XlsxFile.read(file());
        book.setInput(0, 0, 1, 'Cost [EUR]');
        final Uint8List out = XlsxFile.write(book);
        expect(partOf(out, table), contains('name="Cost [EUR]"'));
        expect(partOf(out, _sheet1), contains("SUM(Sales[Cost '[EUR']])"));
      });

      test('names a column inserted in it, in the sheet too', () {
        final Workbook book = XlsxFile.read(file());
        book.shift(0, 1, 1, columns: true);
        final Uint8List out = XlsxFile.write(book);
        expect(partOf(out, table), contains('<tableColumns count="3">'));
        expect(partOf(out, table), contains('id="3" name="Column2"'));
        expect(XlsxFile.read(out).sheets[0].cell(0, 1)!.value, 'Column2');
      });

      test('keeps its own headings when a new column would take one', () {
        final Map<String, String> parts = {
          'xl/worksheets/_rels/sheet1.xml.rels':
              '<Relationships xmlns="$_pkg/relationships">'
              '<Relationship Id="rId1" Type="$_rel/table" Target="../tables/table1.xml"/></Relationships>',
          table:
              '<table xmlns="$_main" id="1" name="T" displayName="T" ref="A1:C2">'
              '<tableColumns count="3"><tableColumn id="1" name="Column1"/>'
              '<tableColumn id="2" name="Column2"/><tableColumn id="3" name="Column3"/></tableColumns></table>',
        };
        final Workbook book = XlsxFile.read(
          workbook(
            sheetOf([
              ['Column1', 'Column2', 'Column3'],
              [1, 2, 3],
            ], after: '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>'),
            parts: parts,
          ),
        );
        book.shift(0, 1, 1, columns: true);
        final Workbook saved = XlsxFile.read(XlsxFile.write(book));
        expect(
          [for (int c = 0; c < 4; c++) saved.sheets[0].cell(0, c)!.value],
          ['Column1', 'Column4', 'Column2', 'Column3'],
        );
      });

      test('goes when its heading does, and leaves nothing pointing at it', () {
        final Workbook book = XlsxFile.read(file());
        book.setInput(0, 4, 0, '=SUM(Sales[Price])');
        book.shift(0, 0, -1, columns: false);
        final Uint8List out = XlsxFile.write(book);
        expect(ZipDecoder().decodeBytes(out).findFile(table), isNull);
        expect(partOf(out, _sheet1), isNot(contains('tablePart')));
        expect(partOf(out, _sheet1), contains('SUM(#REF!)'));
        expect(partOf(out, '[Content_Types].xml'), isNot(contains('table1')));
      });
    });

    test('array formulas stay array formulas when they move', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetData><row r="1">'
          '<c r="A1"><v>1</v></c>'
          '<c r="B1"><f t="array" ref="B1:B2">A1:A2*2</f><v>2</v></c>'
          '</row></sheetData></worksheet>',
        ),
      );
      book.shift(0, 0, 1, columns: false);
      expect(
        partOf(XlsxFile.write(book), _sheet1),
        contains('<f t="array" ref="B2:B3">A2:A3*2</f>'),
      );
    });

    test('a result this app cannot work out is not saved as if it had', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetData><row r="1">'
          '<c r="A1"><v>1</v></c>'
          '<c r="B1"><f>SUM(A1:A3*2)</f><v>12</v></c>'
          '<c r="C1"><f>B1+1</f><v>13</v></c>'
          '<c r="D1"><f>A1+1</f><v>2</v></c>'
          '</row></sheetData></worksheet>',
        ),
      );
      expect(book.valueAt(0, 0, 2), 13);
      book.setInput(0, 0, 0, '100');
      final String sheet = partOf(XlsxFile.write(book), _sheet1);
      expect(sheet, isNot(contains('<v>12</v>')));
      expect(sheet, isNot(contains('<v>13</v>')));
      expect(sheet, contains('<f>A1+1</f><v>101</v>'));
    });

    test('what is said about whole rows and far columns is kept', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><cols><col min="1" max="16384" width="9" style="1"/></cols>'
          '<sheetData><row r="1" ht="20"/><row r="5" s="2" customFormat="1"/></sheetData></worksheet>',
        ),
      );
      book.setInput(0, 0, 0, 'x');
      book.sheets[0].colWidths[2] = 30;
      book.sheets[0].colsChanged = true;
      final String sheet = partOf(XlsxFile.write(book), _sheet1);
      expect(sheet, contains('<row r="5" s="2" customFormat="1"'));
      // The height was the text's, not one somebody chose.
      expect(sheet, isNot(contains('customHeight')));
      expect(sheet, contains('<col min="1" max="2" width="9" style="1"/>'));
      expect(sheet, contains('<col min="2001" max="16384" width="9" style="1"/>'));
    });

    test('a file with prefixed elements stays one namespace', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<x:worksheet xmlns:x="$_main"><x:sheetData><x:row r="1"><x:c r="A1"><x:v>1</x:v></x:c></x:row></x:sheetData></x:worksheet>',
        ),
      );
      book.setInput(0, 0, 1, '2');
      expect(partOf(XlsxFile.write(book), _sheet1), contains('xmlns="$_main"'));
    });

    test('escaped characters are read, and written back', () {
      final Workbook book = XlsxFile.read(
        workbook(
          sheetOf([
            ['a_x0041_b'],
          ]),
        ),
      );
      expect(book.sheets[0].cell(0, 0)!.value, 'aAb');
      book.setInput(0, 0, 1, 'x_x0041_y');
      expect(
        XlsxFile.read(XlsxFile.write(book)).sheets[0].cell(0, 1)!.value,
        'x_x0041_y',
      );
    });
  });

  group('files that are not what they should be', () {
    test('a part packed in a way that cannot be limited is refused', () {
      // The central directory entry of the first part: how it is packed at
      // 10, who made it at 4, and what kind of file it is at 38.
      Uint8List changed(void Function(ByteData entry) change) {
        final Uint8List bytes = workbook(sheetOf([['x']]));
        final ByteData data = ByteData.sublistView(bytes);
        int at = 0;
        while (data.getUint32(at, Endian.little) != 0x02014b50) {
          at++;
        }
        final int local = data.getUint32(at + 42, Endian.little);
        change(ByteData.sublistView(bytes, at));
        data.setUint16(
          local + 8,
          data.getUint16(at + 10, Endian.little),
          Endian.little,
        );
        return bytes;
      }

      expect(() => ZipPackage.open(changed((_) {})), returnsNormally);
      expect(
        () => ZipPackage.open(
          changed((e) => e.setUint16(10, 12, Endian.little)),
        ),
        throwsFormatException,
      );
      expect(
        () => ZipPackage.open(
          changed((e) {
            e.setUint16(4, 3 << 8, Endian.little);
            e.setUint32(38, 0xA1FF << 16, Endian.little);
          }),
        ),
        throwsFormatException,
      );
    });

    test('cells, merges and panes off the sheet are ignored', () {
      final Workbook book = XlsxFile.read(
        workbook(
          '<worksheet xmlns="$_main"><sheetViews><sheetView><pane xSplit="NaN" ySplit="1E300" state="frozen"/></sheetView></sheetViews>'
          '<cols><col min="0" max="99999999" width="-3"/></cols><sheetData>'
          '<row r="0"><c r="A0"><v>1</v></c></row>'
          '<row r="1" ht="Infinity"><c r="A1"><v>1</v></c><c r="ZZZZ1"><v>1</v></c><c r="B1"><v>NaN</v></c></row>'
          '<row r="99999999"><c r="A99999999"><v>1</v></c></row>'
          '</sheetData><mergeCells><mergeCell ref="A1:A99999999"/></mergeCells></worksheet>',
        ),
      );
      final Sheet sheet = book.sheets[0];
      expect(sheet.usedRows, 1);
      expect(sheet.merges, isEmpty);
      expect(sheet.frozenCols, 0);
      expect(sheet.rowHeights, isEmpty);
      expect(sheet.colWidths, isEmpty);
      expect(() => XlsxFile.write(book), returnsNormally);
    });

    test('a part that unpacks past the limit is refused, whatever it says', () {
      final Uint8List zip = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes('big', Uint8List(4 << 20))),
      );
      final Archive archive = ZipDecoder().decodeBytes(zip);
      expect(
        () => ZipPackage.bytes(archive, 'big', limit: 1 << 20),
        throwsFormatException,
      );
      archive.findFile('big')!.size = 10; // The lie.
      expect(
        () => ZipPackage.bytes(archive, 'big', limit: 1 << 20),
        throwsFormatException,
      );
      expect(ZipPackage.bytes(archive, 'big')!.length, 4 << 20);
    });
  });

  group('CSV', () {
    Object? at(String text, int row, int col) =>
        XlsxFile.fromCsv(text).sheets[0].cell(row, col)?.value;

    test('text is taken as it stands', () {
      expect(at("'tis\n", 0, 0), "'tis");
      expect(at('id\n007', 1, 0), '007');
      expect(at('4111111111111111', 0, 0), '4111111111111111');
      expect(at('a, b', 0, 1), ' b');
    });

    test('semicolons mean the comma is a decimal', () {
      expect(at('a;b\n1,234;2', 1, 0), 1.234);
      expect(at('sep=;\na,b;c', 0, 0), 'a,b');
    });

    test('what a dot means is taken from the file as a whole', () {
      const String european = '1.234;1.234,50;3,14';
      expect([for (int c = 0; c < 3; c++) at(european, 0, c)], [
        1234, 1234.5, 3.14, //
      ]);
      expect(at('1.234;12.5', 0, 0), 1.234);
      expect(at('1,234;12.50', 0, 0), 1234);
      expect(at('1.234;x', 0, 0), 1.234);
      expect(at('1,5;2,5;3,5', 0, 2), 3.5);
      expect(at('1,2,3', 0, 2), 3);
    });

    test('an inch mark is not the start of a quote', () {
      expect(at('Size 5";Price;Qty\n1;2;3', 0, 2), 'Qty');
      expect(at('"5"" x";b;c\n', 0, 0), '5" x');
    });

    test('old Mac line ends, and separators inside quotes', () {
      expect(at('a,b\rc,d', 1, 1), 'd');
      expect(at('"x;y;z",b\n1,2', 1, 1), 2);
    });
  });
}
