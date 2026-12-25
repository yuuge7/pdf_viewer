import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import '../zip_package.dart';
import 'formula.dart';
import 'sheet_styles.dart';
import 'workbook.dart';
import 'xlsx_follower.dart';
import 'xlsx_package.dart';

/// Reads and writes `.xlsx` packages.
///
/// Writing patches the package that was read rather than building a new
/// one: the cells, sizes and formats this editor changes are rewritten, and
/// every other part — charts, pictures, defined names, print settings —
/// goes back exactly as it came.
class XlsxFile {
  static const String mimeType =
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  static const String macroMimeType =
      'application/vnd.ms-excel.sheet.macroEnabled.12';

  static const String _relNs =
      'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

  // --- Reading ----------------------------------------------------------------

  /// Throws a [FormatException], with a message fit to show, when [bytes]
  /// is not a workbook.
  static Workbook read(Uint8List bytes) {
    final Archive archive;
    try {
      archive = ZipPackage.open(bytes);
    } catch (_) {
      throw const FormatException('This is not an Excel workbook.');
    }
    XmlDocument? part(String name) {
      // One that is too large is reported, not skipped: a workbook opened
      // without one of its sheets would be saved without it.
      final Uint8List? bytes = ZipPackage.bytes(archive, name);
      if (bytes == null) return null;
      try {
        return XmlDocument.parse(utf8.decode(bytes, allowMalformed: true));
      } catch (_) {
        return null;
      }
    }

    final XmlDocument? workbook = part('xl/workbook.xml');
    if (workbook == null) {
      throw const FormatException('This is not an Excel workbook.');
    }

    final Map<String, Relation> targets = {
      for (final Relation to in XlsxPackage(
        archive,
      ).relations('xl/workbook.xml'))
        to.id: to,
    };

    final List<String> strings = [];
    final XmlDocument? shared = part('xl/sharedStrings.xml');
    if (shared != null) {
      for (final XmlElement si in kids(shared.rootElement, 'si')) {
        strings.add(_richText(si));
      }
    }

    final XmlDocument? stylesXml = part('xl/styles.xml');
    final StyleBook styles = stylesXml == null
        ? StyleBook.blank()
        : StyleBook(stylesXml, theme: _themeColors(part('xl/theme/theme1.xml')));

    final bool date1904 = const {
      '1',
      'true',
    }.contains(kid(workbook.rootElement, 'workbookPr')?.getAttribute('date1904'));

    final List<Sheet> sheets = [];
    final XmlElement? list = kid(workbook.rootElement, 'sheets');
    for (final XmlElement entry
        in list == null ? const <XmlElement>[] : kids(list, 'sheet')) {
      String? id;
      for (final XmlAttribute a in entry.attributes) {
        if (a.name.local == 'id' && a.name.prefix != null) id = a.value;
      }
      final Relation? to = targets[id];
      if (to == null || !to.type.endsWith('/worksheet')) continue; // A chart sheet.
      final String path = to.path;
      final XmlDocument? xml = part(path);
      if (xml == null) continue;
      final Sheet sheet = Sheet(
        name: entry.getAttribute('name') ?? 'Sheet${sheets.length + 1}',
        path: path,
        xml: xml,
      );
      _readSheet(sheet, strings);
      sheets.add(sheet);
    }
    if (sheets.isEmpty) {
      throw const FormatException('This workbook has no sheets to show.');
    }
    return Workbook(
      sheets: sheets,
      styles: styles,
      archive: archive,
      date1904: date1904,
    );
  }

  /// The text of a string item, runs joined, phonetic guides left out.
  static String _richText(XmlElement item) {
    final StringBuffer out = StringBuffer();
    void walk(XmlElement e) {
      for (final XmlElement child in e.childElements) {
        switch (child.name.local) {
          case 't':
            out.write(child.innerText);
          case 'rPh' || 'phoneticPr':
            break;
          default:
            walk(child);
        }
      }
    }

    walk(item);
    return decodeText(out.toString());
  }

  static List<int> _themeColors(XmlDocument? theme) {
    if (theme == null) return StyleBook.defaultTheme;
    XmlElement? scheme;
    for (final XmlElement e in theme.rootElement.descendantElements) {
      if (e.name.local == 'clrScheme') {
        scheme = e;
        break;
      }
    }
    if (scheme == null) return StyleBook.defaultTheme;
    int? color(String name) {
      final XmlElement? slot = kid(scheme, name);
      final XmlElement? value = slot?.childElements.firstOrNull;
      if (value == null) return null;
      final String? hex =
          value.getAttribute('val') ?? value.getAttribute('lastClr');
      // A system colour names the colour and remembers what it last was.
      final String? last = value.getAttribute('lastClr');
      final int? parsed = int.tryParse(
        value.name.local == 'sysClr' ? (last ?? '') : (hex ?? ''),
        radix: 16,
      );
      return parsed == null ? null : 0xFF000000 | parsed;
    }

    // Formats count them light-dark-light-dark; the theme lists them
    // dark-light-dark-light.
    const List<String> order = [
      'lt1', 'dk1', 'lt2', 'dk2', 'accent1', 'accent2', 'accent3', //
      'accent4', 'accent5', 'accent6', 'hlink', 'folHlink',
    ];
    return [
      for (int i = 0; i < order.length; i++)
        color(order[i]) ?? StyleBook.defaultTheme[i],
    ];
  }

  static void _readSheet(Sheet sheet, List<String> strings) {
    final XmlElement root = sheet.xml.rootElement;

    final XmlElement? format = kid(root, 'sheetFormatPr');
    sheet.defaultRowHeight = _size(format?.getAttribute('defaultRowHeight')) ?? 15;
    sheet.defaultColWidth =
        _size(format?.getAttribute('defaultColWidth')) ??
        ((_size(format?.getAttribute('baseColWidth')) ?? 8) + 0.43);

    final (int stillRows, int stillCols) = _frozen(root);
    sheet.frozenRows = stillRows;
    sheet.frozenCols = stillCols;

    for (final XmlElement col in kids(kid(root, 'cols'), 'col')) {
      final double? width = _width(col);
      if (width == null) continue;
      final (int first, int last) = _span(col);
      // A format applied to "the rest of the sheet" runs to column 16384;
      // only the columns a person could reach are worth an entry.
      for (int c = first; c <= last && c < _nearCols; c++) {
        sheet.colWidths[c] = width;
      }
    }

    final Map<String, (int, int, String)> sharedFormulas = {};
    final XmlElement? data = kid(root, 'sheetData');
    int nextRow = 0;
    for (final XmlElement row
        in data == null ? const <XmlElement>[] : kids(data, 'row')) {
      final int r = (int.tryParse(row.getAttribute('r') ?? '') ?? nextRow + 1) - 1;
      if (r < 0 || r >= CellRange.maxRows) continue;
      nextRow = r + 1;
      final double? height = _height(row);
      if (height != null) sheet.rowHeights[r] = height;
      int nextCol = 0;
      for (final XmlElement c in kids(row, 'c')) {
        final (int, int)? at = parseCellName(c.getAttribute('r') ?? '');
        final int col = at?.$2 ?? nextCol;
        if (col >= CellRange.maxCols) continue;
        nextCol = col + 1;
        final SheetCell cell = SheetCell(
          style: int.tryParse(c.getAttribute('s') ?? '') ?? 0,
          source: c,
        );
        final String type = c.getAttribute('t') ?? 'n';
        final String? raw = kid(c, 'v')?.innerText;
        switch (type) {
          case 's':
            final int? index = int.tryParse(raw ?? '');
            if (index != null && index >= 0 && index < strings.length) {
              cell.value = strings[index];
            }
          case 'b':
            if (raw != null) cell.value = raw == '1' || raw == 'true';
          case 'e':
            if (raw != null) cell.value = SheetError(raw);
          case 'str' || 'd':
            cell.value = raw == null ? null : decodeText(raw);
          case 'inlineStr':
            final XmlElement? inline = kid(c, 'is');
            if (inline != null) cell.value = _richText(inline);
          default:
            final double? number = double.tryParse(raw ?? '');
            // "NaN" parses, but is nothing a cell can add up.
            if (number != null) {
              cell.value = number.isFinite ? number : SheetError.num;
            }
        }

        final XmlElement? f = kid(c, 'f');
        if (f != null) {
          final String text = f.innerText;
          final String? group = f.getAttribute('si');
          if (f.getAttribute('t') == 'shared' && group != null) {
            if (text.isNotEmpty) {
              sharedFormulas[group] = (r, col, text);
              cell.formula = text;
            } else if (sharedFormulas[group] case (
              final int fromRow,
              final int fromCol,
              final String master,
            )) {
              // Written once and stretched over a range: every other cell
              // in it means "the same, from where I stand".
              cell.formula = Formula.offset(master, r - fromRow, col - fromCol);
            }
          } else if (text.isNotEmpty) {
            cell.formula = text;
          }
          switch (f.getAttribute('t')) {
            case 'array':
              cell.array =
                  CellRange.parse(f.getAttribute('ref') ?? '') ??
                  CellRange(r, col, r, col);
            case 'dataTable':
              break; // A what-if table: only its own element knows how.
            default:
              cell.source = null; // Rebuilt on save.
          }
        }
        if (cell.isBlank && cell.style == 0) continue;
        sheet.rows.putIfAbsent(r, () => {})[col] = cell;
      }
    }

    final XmlElement? merges = kid(root, 'mergeCells');
    if (merges != null) {
      for (final XmlElement merge in kids(merges, 'mergeCell')) {
        final CellRange? range = CellRange.parse(merge.getAttribute('ref') ?? '');
        if (range != null && !range.isSingle && range.fits) {
          sheet.merges.add(range);
        }
      }
    }

    final XmlElement? validations = kid(root, 'dataValidations');
    if (validations != null) {
      for (final XmlElement v in kids(validations, 'dataValidation')) {
        if (v.getAttribute('type') != 'list') continue;
        final List<CellRange> ranges = [
          for (final String ref in (v.getAttribute('sqref') ?? '').split(' '))
            if (CellRange.parse(ref) case final CellRange range
                when range.fits)
              range,
        ];
        final String formula = kid(v, 'formula1')?.innerText.trim() ?? '';
        if (ranges.isEmpty || formula.isEmpty) continue;
        if (formula.startsWith('"') && formula.endsWith('"')) {
          sheet.validations.add(
            ListValidation(
              ranges,
              options: formula
                  .substring(1, formula.length - 1)
                  .split(',')
                  .map((o) => o.trim())
                  .where((o) => o.isNotEmpty)
                  .toList(),
            ),
          );
        } else {
          sheet.validations.add(ListValidation(ranges, source: formula));
        }
      }
    }
  }

  // What the elements say, read the same way when a sheet is opened and when
  // it is written back, so that one can be compared with the other.

  /// Columns from here on share one element between them, however many.
  static const int _nearCols = 2000;

  static bool _yes(String? value) => value == '1' || value == 'true';

  static double? _size(String? value) {
    final double? size = double.tryParse(value ?? '');
    return size != null && size.isFinite && size >= 0 ? size : null;
  }

  static double? _width(XmlElement col) =>
      _yes(col.getAttribute('hidden')) ? 0 : _size(col.getAttribute('width'));

  static double? _height(XmlElement row) =>
      _yes(row.getAttribute('hidden')) ? 0 : _size(row.getAttribute('ht'));

  /// The columns a `<col>` is for, first and last, from 0.
  static (int, int) _span(XmlElement col) {
    final int min = int.tryParse(col.getAttribute('min') ?? '') ?? 1;
    final int max = int.tryParse(col.getAttribute('max') ?? '') ?? min;
    return (math.max(min, 1) - 1, math.min(max, CellRange.maxCols) - 1);
  }

  /// How many rows and columns stay in place while the rest scrolls.
  static (int, int) _frozen(XmlElement root) {
    final XmlElement? pane = kid(kid(kid(root, 'sheetViews'), 'sheetView'), 'pane');
    if (!const {'frozen', 'frozenSplit'}.contains(pane?.getAttribute('state'))) {
      return (0, 0);
    }
    int split(String name) => (_size(pane!.getAttribute(name)) ?? 0)
        .clamp(0, 1000)
        .round();
    return (split('ySplit'), split('xSplit'));
  }

  // --- Writing ----------------------------------------------------------------

  /// The workbook as an `.xlsx` file.
  static Uint8List write(Workbook book) {
    final XlsxPackage package = XlsxPackage(book.archive);
    final XlsxFollower follower = XlsxFollower(book, package);
    for (final Sheet sheet in book.sheets) {
      package.put(sheet.path, _sheetPart(book, sheet, follower));
    }
    if (book.styles.changed || book.archive.findFile('xl/styles.xml') == null) {
      package.put('xl/styles.xml', book.styles.xml);
    }
    follower.otherParts();

    const String main = 'xl/workbook.xml';
    final XmlDocument? workbook = book.edited ? package.read(main) : null;
    if (workbook != null) {
      // Results this engine could not recompute were left out; have the
      // next spreadsheet work everything out when it opens the file.
      final XmlElement root = workbook.rootElement;
      useMainNamespace(root);
      XmlElement? calc = kid(root, 'calcPr');
      if (calc == null) {
        calc = el('calcPr');
        _insertBefore(root, calc, const [
          'oleSize', 'customWorkbookViews', 'pivotCaches', 'smartTagPr', //
          'smartTagTypes', 'webPublishing', 'fileRecoveryPr',
          'webPublishObjects', 'extLst',
        ]);
      }
      calc.setAttribute('fullCalcOnLoad', '1');
      package.put(main, workbook);
    }
    if (book.edited) {
      // The calculation chain lists every formula cell in order. It is only
      // a cache, and one that names a cell which no longer has a formula
      // makes Excel declare the file damaged, so it goes.
      for (final Relation to in package.relations(main)) {
        if (!to.type.endsWith('/calcChain')) continue;
        package.removeRelation(main, to.id);
        package.remove(to.path);
      }
    }
    return package.encode();
  }

  /// Puts [created] where the schema wants it: before the first of [after]
  /// that is there, or at the end.
  static void _insertBefore(
    XmlElement root,
    XmlElement created,
    List<String> after,
  ) {
    final int at = root.children.indexWhere(
      (n) => n is XmlElement && after.contains(n.name.local),
    );
    root.children.insert(at < 0 ? root.children.length : at, created);
  }

  /// The part for [sheet] as it is now.
  ///
  /// Built beside the one that was read, which stays as it was: what moved
  /// is worked out from there, and a workbook can be saved more than once.
  static XmlDocument _sheetPart(
    Workbook book,
    Sheet sheet,
    XlsxFollower follower,
  ) {
    final XmlElement was = sheet.xml.rootElement;
    final XmlElement? read = kid(was, 'sheetData');
    final XmlElement data = el('sheetData');
    final XmlElement root = XmlElement(
      was.name,
      [for (final XmlAttribute a in was.attributes) a.copy()],
      [
        for (final XmlNode n in was.children)
          identical(n, read) ? data : n.copy(),
      ],
    );
    useMainNamespace(root);
    if (read == null) {
      _insertBefore(root, data, const [
        'sheetCalcPr', 'sheetProtection', 'protectedRanges', 'scenarios', //
        'autoFilter', 'sortState', 'dataConsolidate', 'customSheetViews',
        'mergeCells', 'phoneticPr', 'conditionalFormatting',
        'dataValidations', 'hyperlinks', 'printOptions', 'pageMargins',
        'pageSetup', 'headerFooter', 'rowBreaks', 'colBreaks',
        'customProperties', 'cellWatches', 'ignoredErrors', 'smartTags',
        'drawing', 'legacyDrawing', 'legacyDrawingHF', 'picture',
        'oleObjects', 'controls', 'webPublishItems', 'tableParts', 'extLst',
      ]);
    }
    final int usedRows = sheet.usedRows, usedCols = sheet.usedCols;
    kid(root, 'dimension')?.setAttribute(
      'ref',
      usedRows == 0 || usedCols == 0
          ? 'A1'
          : CellRange(0, 0, usedRows - 1, usedCols - 1).name,
    );

    final XmlElement? merges = kid(root, 'mergeCells');
    if (merges != null) {
      if (sheet.merges.isEmpty) {
        merges.remove();
      } else {
        merges.children
          ..clear()
          ..addAll([
            for (final CellRange merge in sheet.merges)
              el('mergeCell', {'ref': merge.name}),
          ]);
        merges.setAttribute('count', '${sheet.merges.length}');
      }
    }

    if (sheet.colsChanged) _writeCols(sheet, root);
    if (_frozen(root) != (sheet.frozenRows, sheet.frozenCols)) {
      _writePane(sheet, root);
    }
    follower.sheetPart(sheet, root);
    // Last: the formulas in the cells have moved already.
    data.children.addAll(_rows(book, sheet, read, follower));
    return XmlDocument([
      for (final XmlNode n in sheet.xml.children)
        identical(n, was) ? root : n.copy(),
    ]);
  }

  static List<XmlElement> _rows(
    Workbook book,
    Sheet sheet,
    XmlElement? read,
    XlsxFollower follower,
  ) {
    // What each row said about itself, to say again wherever it is now.
    final Map<int, XmlElement> was = {};
    int next = 0;
    for (final XmlElement row in kids(read, 'row')) {
      final int r = (int.tryParse(row.getAttribute('r') ?? '') ?? next + 1) - 1;
      next = r + 1;
      if (r < 0 || row.attributes.isEmpty) continue;
      final int? now = XlsxFollower.move(sheet, r, columns: false);
      if (now != null && now < CellRange.maxRows) was[now] = row;
    }
    final Map<int, Map<int, String>> named = {};
    follower.headings(sheet).forEach((at, text) {
      (named[at.$1] ??= {})[at.$2] = text;
    });

    final int index = book.sheets.indexOf(sheet);
    final Set<int> all = {
      ...sheet.rows.keys,
      ...sheet.rowHeights.keys,
      ...was.keys,
      ...named.keys,
    };
    final List<XmlElement> rows = [];
    for (final int r in all.toList()..sort()) {
      final Map<int, SheetCell> cells = {...?sheet.rows[r]};
      named[r]?.forEach((col, text) {
        cells[col] = SheetCell(value: text, style: cells[col]?.style ?? 0);
      });
      final List<XmlElement> written = [];
      for (final int c in cells.keys.toList()..sort()) {
        final XmlElement? cell = _writeCell(book, follower, index, r, c, cells[c]!);
        if (cell != null) written.add(cell);
      }
      final XmlElement? before = was[r];
      final double? height = sheet.rowHeights[r];
      final bool sized = before != null && _height(before) == height;
      final XmlElement row = el('row', {'r': '${r + 1}'}, written);
      for (final XmlAttribute a in before?.attributes ?? const <XmlAttribute>[]) {
        if (const {'r', 'spans'}.contains(a.name.local)) continue;
        if (!sized &&
            const {'ht', 'customHeight', 'hidden'}.contains(a.name.local)) {
          continue;
        }
        row.attributes.add(a.copy());
      }
      if (!sized && height != null) {
        if (height == 0) {
          row.setAttribute('hidden', '1');
        } else {
          row.setAttribute('ht', _number(height));
          row.setAttribute('customHeight', '1');
        }
      }
      if (written.isNotEmpty || row.attributes.length > 1) rows.add(row);
    }
    return rows;
  }

  /// Rewrites the frozen rows and columns after some of them were removed
  /// or more were put in between.
  static void _writePane(Sheet sheet, XmlElement root) {
    final XmlElement? view = kid(kid(root, 'sheetViews'), 'sheetView');
    final XmlElement? pane = kid(view, 'pane');
    if (view == null || pane == null) return;
    final int rows = sheet.frozenRows, cols = sheet.frozenCols;
    // Each remembers which corner it was made in, and that corner may be
    // gone; without them the sheet opens on its first cell.
    for (final XmlElement selection in kids(view, 'selection').toList()) {
      selection.remove();
    }
    if (rows == 0 && cols == 0) {
      pane.remove();
      return;
    }
    pane
      ..setAttribute('xSplit', cols == 0 ? null : '$cols')
      ..setAttribute('ySplit', rows == 0 ? null : '$rows')
      ..setAttribute('topLeftCell', cellName(rows, cols))
      ..setAttribute(
        'activePane',
        cols == 0
            ? 'bottomLeft'
            : rows == 0
            ? 'topRight'
            : 'bottomRight',
      );
  }

  static String _number(double value) {
    if (value == value.roundToDouble() && value.abs() < 1e15) {
      return value.toInt().toString();
    }
    return value.toString();
  }

  /// Brings the formula in [c], an element kept as it was read, up to date
  /// with what was inserted, removed and renamed since. Only array formulas
  /// and what-if tables are kept that way.
  static void _followFormula(
    Sheet sheet,
    XlsxFollower follower,
    SheetCell cell,
    XmlElement c,
  ) {
    final XmlElement? f = kid(c, 'f');
    if (f == null) return;
    if (cell.array case final CellRange block) {
      f.setAttribute('ref', block.name);
      final String formula = follower.structured(cell.formula ?? f.innerText);
      if (formula != f.innerText) setText(f, formula);
      return;
    }
    if (f.getAttribute('t') != 'dataTable' || sheet.shifts.isEmpty) return;
    // The block it fills, and the cells it tries values in.
    for (final String name in const ['ref', 'r1', 'r2']) {
      final CellRange? was = CellRange.parse(f.getAttribute(name) ?? '');
      if (was == null) continue;
      final CellRange? now = XlsxFollower.moveRange(sheet, was);
      if (now == null ||
          now.bottom - now.top != was.bottom - was.top ||
          now.right - now.left != was.right - was.left) {
        // It cannot be worked out any more; its numbers stay.
        f.remove();
        return;
      }
      f.setAttribute(name, now.name);
    }
  }

  static XmlElement? _writeCell(
    Workbook book,
    XlsxFollower follower,
    int sheetIndex,
    int row,
    int col,
    SheetCell cell,
  ) {
    final String ref = cellName(row, col);
    final XmlElement? source = cell.source;
    if (source != null) {
      final XmlElement copy = source.copy();
      copy.setAttribute('r', ref);
      _followFormula(book.sheets[sheetIndex], follower, cell, copy);
      return copy;
    }
    if (cell.isBlank && cell.style == 0) return null;

    final Map<String, String> attributes = {
      'r': ref,
      if (cell.style != 0) 's': '${cell.style}',
    };
    final List<XmlNode> children = [];
    Object? value = cell.value;
    final String? formula = cell.formula;
    if (formula != null) {
      children.add(
        el(
          'f',
          {
            if (cell.array case final CellRange block) ...{
              't': 'array',
              'ref': block.name,
            },
          },
          [XmlText(follower.structured(formula))],
        ),
      );
      if (book.recomputes(sheetIndex, row, col)) {
        value = book.valueAt(sheetIndex, row, col);
      } else if (book.edited) {
        // Stale by now; left for the next spreadsheet to compute.
        value = null;
      }
    }
    if (value is double) {
      children.add(el('v', const {}, [XmlText(_number(value))]));
    } else if (value is bool) {
      attributes['t'] = 'b';
      children.add(el('v', const {}, [XmlText(value ? '1' : '0')]));
    } else if (value is SheetError) {
      attributes['t'] = 'e';
      children.add(el('v', const {}, [XmlText(value.code)]));
    } else if (value is String) {
      if (formula != null) {
        attributes['t'] = 'str';
        children.add(el('v', const {}, [XmlText(encodeText(value))]));
      } else {
        // Inline, so the shared string table can stay exactly as it was.
        attributes['t'] = 'inlineStr';
        children.add(
          el('is', const {}, [
            el('t', const {'xml:space': 'preserve'}, [XmlText(encodeText(value))]),
          ]),
        );
      }
    }
    return el('c', attributes, children);
  }

  static void _writeCols(Sheet sheet, XmlElement root) {
    XmlElement? cols = kid(root, 'cols');
    final Map<int, XmlElement> was = {};
    // First, last, and what is said about them.
    final List<(int, int, List<XmlAttribute>)> spans = [];
    final List<(int, int, List<XmlAttribute>)> far = [];

    /// What [col] says, other than which columns it says it about.
    List<XmlAttribute> about(XmlElement? col, {bool sized = true}) => [
      for (final XmlAttribute a in col?.attributes ?? const <XmlAttribute>[])
        if (!const {'min', 'max'}.contains(a.name.local) &&
            (sized ||
                !const {
                  'width', 'customWidth', 'hidden', 'bestFit', //
                }.contains(a.name.local)))
          a.copy(),
    ];

    for (final XmlElement col in kids(cols, 'col')) {
      final (int first, int last) = _span(col);
      for (int c = first; c <= last && c < _nearCols; c++) {
        final int? now = XlsxFollower.move(sheet, c, columns: true);
        if (now != null && now < CellRange.maxCols) was[now] = col;
      }
      if (last < _nearCols) continue;
      final CellRange? rest = XlsxFollower.moveRange(
        sheet,
        CellRange(0, math.max(first, _nearCols), 0, last),
      );
      if (rest != null) far.add((rest.left, rest.right, about(col)));
    }

    final Set<int> columns = {...sheet.colWidths.keys, ...was.keys};
    for (final int c in columns.toList()..sort()) {
      final double? width = sheet.colWidths[c];
      final XmlElement? before = was[c];
      final List<XmlAttribute> said;
      if (before != null && _width(before) == width) {
        said = about(before);
      } else {
        final double shown = width == null || width == 0
            ? _size(before?.getAttribute('width')) ?? sheet.defaultColWidth
            : width;
        said = [
          XmlAttribute(XmlName.parts('width'), _number(shown)),
          if (width != null) XmlAttribute(XmlName.parts('customWidth'), '1'),
          if (width == 0) XmlAttribute(XmlName.parts('hidden'), '1'),
          ...about(before, sized: false),
        ];
      }
      if (spans.lastOrNull case (final int first, final int last, final List<XmlAttribute> same)
          when last + 1 == c && same.join(' ') == said.join(' ')) {
        spans.last = (first, c, same);
      } else {
        spans.add((c, c, said));
      }
    }
    for (final (int first, int last, List<XmlAttribute> said) in far) {
      // Two elements for one column make Excel call the file damaged.
      int from = first;
      for (final int c in columns.toList()..sort()) {
        if (c < from || c > last) continue;
        if (c > from) spans.add((from, c - 1, said));
        from = c + 1;
      }
      if (from <= last) spans.add((from, last, said));
    }
    spans.sort((a, b) => a.$1.compareTo(b.$1));

    if (spans.isEmpty) {
      cols?.remove();
      return;
    }
    if (cols == null) {
      cols = el('cols');
      _insertBefore(root, cols, const ['sheetData']);
    }
    cols.children
      ..clear()
      ..addAll([
        for (final (int first, int last, List<XmlAttribute> said) in spans)
          el('col', {'min': '${first + 1}', 'max': '${last + 1}'})
            ..attributes.addAll(said.map((a) => a.copy())),
      ]);
  }

  // --- New workbooks ----------------------------------------------------------

  /// An empty workbook with one sheet.
  static Workbook blank({String sheetName = 'Sheet1'}) {
    final Archive archive = Archive();
    void add(String name, String content) =>
        archive.addFile(ArchiveFile.bytes(name, utf8.encode(content)));
    const String header =
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
    const String pkg =
        'http://schemas.openxmlformats.org/package/2006';
    add(
      '[Content_Types].xml',
      '$header<Types xmlns="$pkg/content-types">'
          '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
          '<Default Extension="xml" ContentType="application/xml"/>'
          '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
          '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
          '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
          '</Types>',
    );
    add(
      '_rels/.rels',
      '$header<Relationships xmlns="$pkg/relationships">'
          '<Relationship Id="rId1" Type="$_relNs/officeDocument" Target="xl/workbook.xml"/>'
          '</Relationships>',
    );
    final String name = const HtmlEscape(
      HtmlEscapeMode.attribute,
    ).convert(sheetName);
    add(
      'xl/workbook.xml',
      '$header<workbook xmlns="$mainNamespace" xmlns:r="$_relNs">'
          '<sheets><sheet name="$name" sheetId="1" r:id="rId1"/></sheets>'
          '</workbook>',
    );
    add(
      'xl/_rels/workbook.xml.rels',
      '$header<Relationships xmlns="$pkg/relationships">'
          '<Relationship Id="rId1" Type="$_relNs/worksheet" Target="worksheets/sheet1.xml"/>'
          '<Relationship Id="rId2" Type="$_relNs/styles" Target="styles.xml"/>'
          '</Relationships>',
    );
    add('xl/styles.xml', StyleBook.blankXml);
    add(
      'xl/worksheets/sheet1.xml',
      '$header<worksheet xmlns="$mainNamespace"><dimension ref="A1"/>'
          '<sheetData/></worksheet>',
    );
    return read(ZipEncoder().encodeBytes(archive));
  }

  /// A workbook holding the rows of a comma-separated file.
  ///
  /// The separator is whichever of comma, semicolon and tab the first line
  /// uses most, since "CSV" from a European spreadsheet is semicolons —
  /// unless the file opens with `sep=;`, which is how it says so itself.
  ///
  /// Throws a [FormatException] when there is more than a sheet can hold.
  static Workbook fromCsv(String text, {String sheetName = 'Sheet1'}) {
    final Workbook book = blank(sheetName: sheetName);
    int start = 0;
    String separator = ',';
    final Match? stated = RegExp(
      r'sep=(.)(?:\r\n|\r|\n|$)',
      caseSensitive: false,
    ).matchAsPrefix(text);
    if (stated != null) {
      separator = stated.group(1)!;
      start = stated.end;
    } else {
      final Map<String, int> seen = {',': 0, ';': 0, '\t': 0};
      bool quoted = false;
      int decimals = 0;
      bool digit(int i) =>
          i >= 0 && i < text.length && '0123456789'.contains(text[i]);
      for (int i = 0; i < text.length; i++) {
        final String ch = text[i];
        if (quoted) {
          if (ch != '"') continue;
          if (i + 1 < text.length && text[i + 1] == '"') {
            i++;
          } else {
            quoted = false;
          }
          continue;
        }
        // Only at the start of a field: further in it is an inch mark.
        if (ch == '"' && (i == 0 || seen.containsKey(text[i - 1]))) {
          quoted = true;
          continue;
        }
        if (ch == '\n' || ch == '\r') break;
        if (seen[ch] case final int count) seen[ch] = count + 1;
        if (ch == ',' && digit(i - 1) && digit(i + 1)) decimals++;
      }
      // In `1,5;2,5;3,5` the commas are more, and yet part of the numbers.
      if (seen[';']! + seen['\t']! > 0) seen[','] = seen[',']! - decimals;
      seen.forEach((candidate, count) {
        if (count > seen[separator]!) separator = candidate;
      });
    }
    int row = 0, col = 0;
    final List<(int, int, String)> fields = [];
    final StringBuffer field = StringBuffer();
    bool quoted = false;
    void endField() {
      final String value = field.toString();
      field.clear();
      if (value.isNotEmpty) {
        if (row >= CellRange.maxRows || col >= CellRange.maxCols) {
          throw const FormatException(
            'This file has more rows or columns than a spreadsheet can hold.',
          );
        }
        fields.add((row, col, value));
      }
      col++;
    }

    for (int i = start; i < text.length; i++) {
      final String ch = text[i];
      if (quoted) {
        if (ch == '"') {
          if (i + 1 < text.length && text[i + 1] == '"') {
            field.write('"');
            i++;
          } else {
            quoted = false;
          }
        } else {
          field.write(ch);
        }
      } else if (ch == '"' && field.isEmpty) {
        quoted = true;
      } else if (ch == separator) {
        endField();
      } else if (ch == '\n' || ch == '\r') {
        if (ch == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
        endField();
        row++;
        col = 0;
      } else {
        field.write(ch);
      }
    }
    if (field.isNotEmpty) endField();
    // Semicolons are used where the comma is taken: 3,14 is a number.
    final ({bool decimalComma, bool groupingDot}) numbers = separator == ';'
        ? Workbook.numbersOf(fields.map((f) => f.$3))
        : (decimalComma: false, groupingDot: false);
    for (final (int r, int c, String value) in fields) {
      book.setInput(
        0,
        r,
        c,
        value,
        fromFile: true,
        decimalComma: numbers.decimalComma,
        groupingDot: numbers.groupingDot,
      );
    }
    book.edited = false;
    return book;
  }
}
