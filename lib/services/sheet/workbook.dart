import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import 'formula.dart';
import 'number_format.dart';
import 'sheet_styles.dart';

/// A rectangle of cells, corners included. Rows and columns are 0-based.
class CellRange {
  /// How far a sheet can go: what the file format allows, and no further.
  static const int maxRows = 1048576;
  static const int maxCols = 16384;

  final int top;
  final int left;
  final int bottom;
  final int right;

  const CellRange(this.top, this.left, this.bottom, this.right);

  bool contains(int row, int col) =>
      row >= top && row <= bottom && col >= left && col <= right;

  bool get isSingle => top == bottom && left == right;

  /// Whether all of it lies on a sheet.
  bool get fits =>
      top >= 0 && left >= 0 && bottom < maxRows && right < maxCols;

  /// "B2:D5", or "B2" for one cell.
  String get name => isSingle
      ? cellName(top, left)
      : '${cellName(top, left)}:${cellName(bottom, right)}';

  static CellRange? parse(String text) {
    final List<String> ends = text.replaceAll(r'$', '').split(':');
    final (int, int)? a = parseCellName(ends.first);
    final (int, int)? b = ends.length > 1 ? parseCellName(ends[1]) : a;
    if (a == null || b == null) return null;
    return CellRange(
      math.min(a.$1, b.$1),
      math.min(a.$2, b.$2),
      math.max(a.$1, b.$1),
      math.max(a.$2, b.$2),
    );
  }

  /// This range after [count] rows (or columns) were inserted before
  /// [index], or removed from it when [count] is negative. Null when all of
  /// it was removed.
  CellRange? shifted(int index, int count, {required bool columns}) {
    int first = columns ? left : top;
    int last = columns ? right : bottom;
    if (count > 0) {
      if (first >= index) first += count;
      if (last >= index) last += count;
      // What is pushed off the end of the sheet is gone.
      final int limit = columns ? maxCols : maxRows;
      if (first >= limit) return null;
      if (last >= limit) last = limit - 1;
    } else {
      final int removed = -count;
      final int end = index + removed;
      if (first >= index && last < end) return null;
      if (first >= end) {
        first -= removed;
      } else if (first >= index) {
        first = index;
      }
      if (last >= end) {
        last -= removed;
      } else if (last >= index) {
        last = index - 1;
      }
      if (last < first) return null;
    }
    return columns
        ? CellRange(top, first, bottom, last)
        : CellRange(first, left, last, right);
  }

  @override
  bool operator ==(Object other) =>
      other is CellRange &&
      other.top == top &&
      other.left == left &&
      other.bottom == bottom &&
      other.right == right;

  @override
  int get hashCode => Object.hash(top, left, bottom, right);
}

/// One cell: what it holds, how it is styled, and where it came from.
class SheetCell {
  /// A `double`, `String`, `bool` or [SheetError]; null when blank. For a
  /// formula this is the result the file was saved with.
  Object? value;

  /// Without the leading `=`.
  String? formula;

  /// Index into the workbook's cell formats.
  int style;

  /// The element this cell was read from, for as long as it is untouched.
  /// Writing it back as it was keeps what the model does not hold: shared
  /// strings, rich text within a cell.
  XmlElement? source;

  /// The block an array formula fills, when [formula] is one. This engine
  /// does not work those out, but has to write them back as what they are.
  CellRange? array;

  SheetCell({this.value, this.formula, this.style = 0, this.source, this.array});

  SheetCell copy() => SheetCell(
    value: value,
    formula: formula,
    style: style,
    source: source,
    array: array,
  );

  bool get isBlank => value == null && formula == null;
}

/// Cells that take their value from a fixed list.
class ListValidation {
  List<CellRange> ranges;

  /// The choices, when the file spells them out.
  final List<String>? options;

  /// Otherwise the range they are read from, as written ("Lists!$A$1:$A$9").
  String? source;

  ListValidation(this.ranges, {this.options, this.source});

  ListValidation copy() =>
      ListValidation([...ranges], options: options, source: source);
}

/// Rows or columns put in (a positive [count]) or taken out at [index].
class SheetShift {
  final int index;
  final int count;
  final bool columns;
  const SheetShift(this.index, this.count, {required this.columns});

  /// Where row (or column) [at] ended up, or null if it was taken out.
  int? move(int at) {
    if (at < index) return at;
    if (count < 0 && at < index - count) return null;
    return at + count;
  }
}

/// Everything about one sheet that the editor shows or changes.
class Sheet {
  String name;

  /// Its part inside the package, e.g. `xl/worksheets/sheet1.xml`.
  final String path;

  /// The sheet as it was read, kept so that saving only rewrites the parts
  /// this model understands.
  final XmlDocument xml;

  /// Sparse: row, then column. Change it through [put] and [shift]: a row
  /// here may be shared with a snapshot.
  final Map<int, Map<int, SheetCell>> rows = {};

  /// The rows no snapshot holds on to, which can be changed in place.
  final Set<int> _owned = {};

  /// In characters of the default font, as the file stores them.
  final Map<int, double> colWidths = {};

  /// In points.
  final Map<int, double> rowHeights = {};
  double defaultColWidth = 8.43;
  double defaultRowHeight = 15;

  final List<CellRange> merges = [];
  int frozenRows = 0;
  int frozenCols = 0;
  final List<ListValidation> validations = [];

  /// Set when widths were changed, or columns moved, so `<cols>` is rebuilt.
  bool colsChanged = false;

  /// Every insertion and deletion since the sheet was read, in order. What
  /// the file says about rows, columns and ranges this model does not hold
  /// is carried through them on the way back out.
  final List<SheetShift> shifts = [];

  Sheet({required this.name, required this.path, required this.xml});

  SheetCell? cell(int row, int col) => rows[row]?[col];

  /// Row [row], made safe to change.
  Map<int, SheetCell> _own(int row) {
    if (_owned.add(row)) return rows[row] = {...?rows[row]};
    return rows.putIfAbsent(row, () => {});
  }

  void put(int row, int col, SheetCell? cell) {
    if (cell == null || (cell.isBlank && cell.style == 0)) {
      if (rows[row]?.containsKey(col) ?? false) {
        final Map<int, SheetCell> cells = _own(row)..remove(col);
        if (cells.isEmpty) rows.remove(row);
      }
      return;
    }
    _own(row)[col] = cell;
  }

  /// One past the last row that holds anything.
  int get usedRows =>
      rows.isEmpty ? 0 : rows.keys.reduce(math.max) + 1;

  /// One past the last column that holds anything.
  int get usedCols {
    int last = -1;
    for (final Map<int, SheetCell> cells in rows.values) {
      for (final int col in cells.keys) {
        if (col > last) last = col;
      }
    }
    return last + 1;
  }

  /// The merged block [row], [col] belongs to, if any.
  CellRange? mergeAt(int row, int col) {
    for (final CellRange merge in merges) {
      if (merge.contains(row, col)) return merge;
    }
    return null;
  }

  ListValidation? validationAt(int row, int col) {
    for (final ListValidation validation in validations) {
      if (validation.ranges.any((r) => r.contains(row, col))) {
        return validation;
      }
    }
    return null;
  }

  /// A deep copy of everything an edit can change, for undo.
  SheetSnapshot snapshot() => SheetSnapshot._(this);

  void restore(SheetSnapshot snapshot) => snapshot._applyTo(this);

  /// Moves everything from [index] on by [count] rows or columns: positive
  /// makes room, negative removes. Formulas are the workbook's to fix.
  void shift(int index, int count, {required bool columns}) {
    if (count == 0) return;
    final SheetShift change = SheetShift(index, count, columns: columns);
    final int limit = columns ? CellRange.maxCols : CellRange.maxRows;
    int? move(int at) {
      final int? to = change.move(at);
      return to == null || to >= limit ? null : to;
    }

    if (columns) {
      final Map<int, Map<int, SheetCell>> moved = {};
      rows.forEach((row, cells) {
        final Map<int, SheetCell> kept = {};
        cells.forEach((col, cell) {
          final int? to = move(col);
          if (to != null) kept[to] = cell;
        });
        if (kept.isNotEmpty) moved[row] = kept;
      });
      rows
        ..clear()
        ..addAll(moved);
      _shiftSizes(colWidths, move);
      colsChanged = true;
      if (frozenCols > index) {
        frozenCols = math.max(index, frozenCols + count);
      }
    } else {
      final Map<int, Map<int, SheetCell>> moved = {};
      rows.forEach((row, cells) {
        final int? to = move(row);
        if (to != null) moved[to] = cells;
      });
      rows
        ..clear()
        ..addAll(moved);
      // The rows are where they were not; none is known to be ours alone.
      _owned.clear();
      _shiftSizes(rowHeights, move);
      if (frozenRows > index) {
        frozenRows = math.max(index, frozenRows + count);
      }
    }

    final List<CellRange> kept = [
      for (final CellRange merge in merges)
        if (merge.shifted(index, count, columns: columns) case final CellRange m)
          // A merge squeezed down to one cell is no longer a merge.
          if (!m.isSingle) m,
    ];
    merges
      ..clear()
      ..addAll(kept);
    for (final ListValidation validation in validations) {
      validation.ranges = [
        for (final CellRange range in validation.ranges)
          if (range.shifted(index, count, columns: columns) case final CellRange r)
            r,
      ];
    }
    validations.removeWhere((v) => v.ranges.isEmpty);
    for (final int row in rows.keys.toList()) {
      for (final MapEntry<int, SheetCell> at in rows[row]!.entries.toList()) {
        final CellRange? array = at.value.array;
        if (array == null) continue;
        final CellRange? moved = array.shifted(index, count, columns: columns);
        if (moved == array) continue;
        put(
          row,
          at.key,
          at.value.copy()
            ..array = moved ?? CellRange(row, at.key, row, at.key),
        );
      }
    }
    shifts.add(change);
  }

  static void _shiftSizes(Map<int, double> sizes, int? Function(int) move) {
    final Map<int, double> moved = {};
    sizes.forEach((at, size) {
      final int? to = move(at);
      if (to != null) moved[to] = size;
    });
    sizes
      ..clear()
      ..addAll(moved);
  }
}

/// A sheet as it was at one moment.
///
/// Shares its rows with the sheet, which copies one before changing it, so
/// that remembering sixty steps does not take sixty sheets of memory. For
/// that to hold, a cell is replaced when it changes, never altered.
class SheetSnapshot {
  final Map<int, Map<int, SheetCell>> _rows;
  final Map<int, double> _colWidths;
  final Map<int, double> _rowHeights;
  final List<CellRange> _merges;
  final List<ListValidation> _validations;
  final List<SheetShift> _shifts;
  final int _frozenRows;
  final int _frozenCols;
  final bool _colsChanged;

  SheetSnapshot._(Sheet sheet)
    : _rows = {...sheet.rows},
      _colWidths = {...sheet.colWidths},
      _rowHeights = {...sheet.rowHeights},
      _merges = [...sheet.merges],
      _validations = [
        for (final ListValidation v in sheet.validations) v.copy(),
      ],
      _shifts = [...sheet.shifts],
      _frozenRows = sheet.frozenRows,
      _frozenCols = sheet.frozenCols,
      _colsChanged = sheet.colsChanged {
    sheet._owned.clear();
  }

  void _applyTo(Sheet sheet) {
    sheet._owned.clear();
    sheet.rows
      ..clear()
      ..addAll(_rows);
    sheet.colWidths
      ..clear()
      ..addAll(_colWidths);
    sheet.rowHeights
      ..clear()
      ..addAll(_rowHeights);
    sheet.merges
      ..clear()
      ..addAll(_merges);
    sheet.validations
      ..clear()
      ..addAll([for (final ListValidation v in _validations) v.copy()]);
    sheet.shifts
      ..clear()
      ..addAll(_shifts);
    sheet.frozenRows = _frozenRows;
    sheet.frozenCols = _frozenCols;
    sheet.colsChanged = _colsChanged;
  }
}

/// A spreadsheet file: its sheets, its formats, and the package they came
/// in.
class Workbook {
  final List<Sheet> sheets;
  final StyleBook styles;

  /// The file as opened. Saving rewrites the sheets and styles inside it
  /// and carries everything else — charts, pictures, names — across as is.
  final Archive archive;

  /// Whether day 0 is 1 January 1904 rather than 30 December 1899.
  final bool date1904;

  /// True once anything was changed, which is when a result this engine
  /// could not recompute has to be left for the next spreadsheet to do.
  bool edited = false;

  final Map<int, Object?> _memo = {};
  final Set<int> _visiting = {};
  final Map<int, (int, int)> _extents = {};
  final Map<String, List<RefToken>> _references = {};

  Workbook({
    required this.sheets,
    required this.styles,
    required this.archive,
    this.date1904 = false,
  });

  static int _key(int sheet, int row, int col) =>
      (sheet << 44) | (row << 20) | col;

  int sheetIndex(String name) {
    final String wanted = name.toLowerCase();
    return sheets.indexWhere((s) => s.name.toLowerCase() == wanted);
  }

  /// Forgets every worked-out result. Call after any change.
  void invalidate() {
    _memo.clear();
    _fromFile.clear();
    _extents.clear();
  }

  /// Every sheet as it is now, for undo. All of them, because inserting a
  /// row in one rewrites the formulas of the others.
  List<SheetSnapshot> snapshot() => [
    for (final Sheet sheet in sheets) sheet.snapshot(),
  ];

  void restore(List<SheetSnapshot> snapshot) {
    for (int i = 0; i < sheets.length; i++) {
      sheets[i].restore(snapshot[i]);
    }
    edited = true;
    invalidate();
  }

  (int, int) _extent(int sheet) => _extents.putIfAbsent(
    sheet,
    () => (sheets[sheet].usedRows, sheets[sheet].usedCols),
  );

  /// How deep formulas may lead into one another while being worked out.
  /// [_prime] keeps real chains far below it; only a circle gets there.
  static const int _maxDepth = 200;

  /// What the cell holds once formulas are worked out.
  Object? valueAt(int sheet, int row, int col) {
    final SheetCell? cell = sheets[sheet].cell(row, col);
    if (cell == null) return null;
    if (cell.formula == null) return cell.value;
    final int key = _key(sheet, row, col);
    if (!_memo.containsKey(key) && _visiting.isEmpty) _prime(sheet, row, col);
    final Object? value = _work(sheet, row, col);
    if (_fromFile.contains(key)) _leanedOnFile = true;
    return value;
  }

  /// Works out everything the formula in a cell leans on, furthest first.
  ///
  /// A running total down ten thousand rows is ten thousand formulas each
  /// reading the one above; following that by recursion runs out of stack.
  ///
  /// Each step looks for the next thing it needs only once the last is done,
  /// so what is kept is the way down and not everything along it.
  void _prime(int sheet, int row, int col) {
    final Set<int> entered = {_key(sheet, row, col)};
    final List<((int, int, int), Iterator<(int, int, int)>)> way = [
      ((sheet, row, col), _needs(sheet, row, col).iterator),
    ];
    while (way.isNotEmpty) {
      final ((int s, int r, int c), Iterator<(int, int, int)> needs) = way.last;
      bool deeper = false;
      while (!deeper && needs.moveNext()) {
        final (int ns, int nr, int nc) = needs.current;
        final int key = _key(ns, nr, nc);
        if (_memo.containsKey(key) || !entered.add(key)) continue;
        way.add(((ns, nr, nc), _needs(ns, nr, nc).iterator));
        deeper = true;
      }
      if (deeper) continue;
      way.removeLast();
      _work(s, r, c);
    }
  }

  /// The cells with a formula that the formula in a cell reads.
  Iterable<(int, int, int)> _needs(int sheet, int row, int col) sync* {
    final SheetCell? cell = sheets[sheet].cell(row, col);
    final String? formula = cell?.formula;
    if (formula == null || cell!.array != null) return;
    final List<RefToken> refs = _references.putIfAbsent(
      formula,
      () => Formula.references(formula),
    );
    for (final RefToken ref in refs) {
      final int on = ref.sheet == null ? sheet : sheetIndex(ref.sheet!);
      if (on < 0) continue;
      for (final (int r, int c) in _formulasIn(sheets[on], ref)) {
        yield (on, r, c);
      }
    }
  }

  /// Every cell in [ref] that holds a formula.
  static Iterable<(int, int)> _formulasIn(Sheet sheet, RefToken ref) sync* {
    final int top = math.min(ref.row1, ref.row2);
    final int bottom = math.max(ref.row1, ref.row2);
    final int left = math.min(ref.col1, ref.col2);
    final int right = math.max(ref.col1, ref.col2);
    // Whichever is shorter: the rows asked for, or the rows there are.
    final Iterable<int> rows = ref.wholeColumns
        ? sheet.rows.keys
        : bottom - top > sheet.rows.length
        ? sheet.rows.keys.where((row) => row >= top && row <= bottom)
        : Iterable<int>.generate(bottom - top + 1, (i) => top + i);
    for (final int row in rows) {
      final Map<int, SheetCell>? cells = sheet.rows[row];
      if (cells == null) continue;
      if (ref.wholeRows || right - left > cells.length) {
        for (final MapEntry<int, SheetCell>(key: col, value: cell)
            in cells.entries) {
          if (cell.formula == null) continue;
          if (ref.wholeRows || (col >= left && col <= right)) yield (row, col);
        }
        continue;
      }
      for (int col = left; col <= right; col++) {
        if (cells[col]?.formula != null) yield (row, col);
      }
    }
  }

  Object? _work(int sheet, int row, int col) {
    final SheetCell? cell = sheets[sheet].cell(row, col);
    final String? formula = cell?.formula;
    if (cell == null || formula == null) return cell?.value;
    final int key = _key(sheet, row, col);
    if (_memo.containsKey(key)) return _memo[key];
    if (_visiting.length >= _maxDepth || !_visiting.add(key)) {
      return SheetError.cycle;
    }
    final bool outer = _leanedOnFile;
    _leanedOnFile = false;
    Object? result;
    try {
      // An array formula's result is the file's to say.
      if (cell.array != null) throw const UnsupportedFormula('array formula');
      // A formula always comes to something: `=A1` of an empty cell is 0.
      result = Formula.evaluate(formula, _Context(this, sheet)) ?? 0.0;
    } on UnsupportedFormula {
      // Not one this engine reads: show what the file was saved with.
      result = cell.value;
      _leanedOnFile = true;
    } catch (_) {
      result = SheetError.value;
    } finally {
      _visiting.remove(key);
    }
    if (_leanedOnFile) _fromFile.add(key);
    _leanedOnFile = outer;
    _memo[key] = result;
    return result;
  }

  /// Formulas whose result is the one the file came with, or was worked out
  /// from such a one, and so may be out of date after an edit.
  final Set<int> _fromFile = {};

  /// Raised when the formula being worked out reads one of [_fromFile].
  bool _leanedOnFile = false;

  /// Whether the formula in a cell is one this engine recomputes, all the
  /// way down, as opposed to going by a result the file came with.
  bool recomputes(int sheet, int row, int col) {
    if (sheets[sheet].cell(row, col)?.formula == null) return false;
    valueAt(sheet, row, col);
    return !_fromFile.contains(_key(sheet, row, col));
  }

  /// The cell as the grid shows it.
  String display(int sheet, int row, int col) {
    final SheetCell? cell = sheets[sheet].cell(row, col);
    if (cell == null) return '';
    final Object? value = valueAt(sheet, row, col);
    if (value == null) return '';
    if (value is bool) return value ? 'TRUE' : 'FALSE';
    if (value is double) {
      return NumberFormat.format(
        value,
        styles.at(cell.style).numFmt,
        date1904: date1904,
      );
    }
    return value.toString();
  }

  /// The cell as the formula bar shows it: what would be typed to get it.
  String inputOf(int sheet, int row, int col) {
    final SheetCell? cell = sheets[sheet].cell(row, col);
    if (cell == null) return '';
    final String? formula = cell.formula;
    if (formula != null) return '=$formula';
    final Object? value = cell.value;
    if (value == null) return '';
    if (value is bool) return value ? 'TRUE' : 'FALSE';
    if (value is double) {
      final String code = styles.at(cell.style).numFmt;
      if (NumberFormat.isDate(code)) return _dateInput(value, cell.style);
      return _exact(value);
    }
    final String text = value.toString();
    // Text that would be read as something else — "007", "=x" — carries the
    // apostrophe that says so, or touching the cell would change it.
    if (value is String &&
        !NumberFormat.isText(styles.at(cell.style).numFmt) &&
        (text.startsWith("'") ||
            text.startsWith('=') ||
            _parseTyped(text, cell.style) is! String)) {
      return "'$text";
    }
    return text;
  }

  /// Every digit of [value]. What the bar shows is what gets typed back in,
  /// so a rounded number here would be a changed one there.
  static String _exact(double value) {
    if (value == value.roundToDouble() && value.abs() < 1e15) {
      return value.toInt().toString();
    }
    return value.toString();
  }

  /// A date or time as it would be typed: the way the cell shows it if that
  /// says everything, spelled out in full if it does not. `mmm-yy` would
  /// lose the day.
  String _dateInput(double value, int style) {
    final String code = styles.at(style).numFmt;
    final String shown = NumberFormat.format(value, code, date1904: date1904);
    bool same(String text) {
      final Object read = _parseTyped(text, style);
      // To the second, which is as fine as anything here is shown.
      return read is double && (read - value).abs() < 0.5 / 86400;
    }

    if (same(shown)) return shown;
    final String day = NumberFormat.isMonthFirst(code)
        ? 'mm/dd/yyyy'
        : 'dd/mm/yyyy';
    for (final String full in [day, '$day hh:mm:ss', 'hh:mm:ss']) {
      final String text = NumberFormat.format(value, full, date1904: date1904);
      if (same(text)) return text;
    }
    return _exact(value);
  }

  /// Puts what was typed into a cell, read the way a spreadsheet reads it:
  /// `=` starts a formula, a number is a number, the rest is text.
  ///
  /// [fromFile] is for the fields of a CSV: nobody typed those, so an
  /// apostrophe is just an apostrophe, and [decimalComma] says the numbers
  /// are written the European way, with [groupingDot] down to `1.234`
  /// meaning a thousand and more.
  void setInput(
    int sheet,
    int row,
    int col,
    String input, {
    bool fromFile = false,
    bool decimalComma = false,
    bool groupingDot = false,
  }) {
    final Sheet target = sheets[sheet];
    final SheetCell? existing = target.cell(row, col);
    final int style = existing?.style ?? 0;
    final String text = input;
    SheetCell? next;
    if (text.trim().isEmpty) {
      next = style == 0 ? null : SheetCell(style: style);
    } else if (NumberFormat.isText(styles.at(style).numFmt)) {
      next = SheetCell(value: text, style: style);
    } else if (fromFile && !(text.startsWith('=') && text.length > 1)) {
      final Object value = _parseTyped(
        text.trim(),
        style,
        decimalComma: decimalComma,
        groupingDot: groupingDot,
        // An id or a phone number, not a sum.
        keepZeros: true,
      );
      next = SheetCell(value: value is String ? text : value, style: style);
    } else if (text.startsWith('=') && text.length > 1) {
      next = SheetCell(formula: text.substring(1), style: style);
    } else if (text.startsWith("'")) {
      // A leading apostrophe says "this is text", as everywhere.
      next = SheetCell(value: text.substring(1), style: style);
    } else {
      next = SheetCell(value: _parseTyped(text.trim(), style), style: style);
    }
    target.put(row, col, next);
    edited = true;
    invalidate();
  }

  Object _parseTyped(
    String text,
    int style, {
    bool decimalComma = false,
    bool groupingDot = false,
    bool keepZeros = false,
  }) {
    final String upper = text.toUpperCase();
    if (upper == 'TRUE') return true;
    if (upper == 'FALSE') return false;
    final bool percent = text.endsWith('%');
    final double? number = _number(
      percent ? text.substring(0, text.length - 1).trim() : text,
      decimalComma: decimalComma,
      groupingDot: groupingDot,
      keepZeros: keepZeros,
    );
    if (number != null) return percent ? number / 100 : number;
    // A date typed into a cell that shows dates goes back in as one.
    final String code = styles.at(style).numFmt;
    if (NumberFormat.isDate(code)) {
      final double? moment = _moment(
        text,
        monthFirst: NumberFormat.isMonthFirst(code),
      );
      if (moment != null) return moment;
    }
    return text;
  }

  static final RegExp _plainNumber = RegExp(
    r'^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$',
    caseSensitive: false,
  );
  static final RegExp _thousands = RegExp(
    r'^[+-]?[1-9]\d{0,2}(?:,\d{3})+(?:\.\d+)?$',
  );
  static final RegExp _dotThousands = RegExp(
    r'^[+-]?[1-9]\d{0,2}(?:\.\d{3})+$',
  );
  static final RegExp _european = RegExp(
    r'^[+-]?(?:\d+|\d{1,3}(?:\.\d{3})+)?,\d+$',
  );

  /// The number [text] spells, or null.
  ///
  /// `1,234.5` groups in thousands; `1,5` and `1.234,5` can only be a
  /// decimal comma. `1,234` could be either, and is thousands unless
  /// [decimalComma]; `1.234` is a decimal unless [groupingDot].
  static double? _number(
    String text, {
    bool decimalComma = false,
    bool groupingDot = false,
    bool keepZeros = false,
  }) {
    String plain;
    if (groupingDot && _dotThousands.hasMatch(text)) {
      plain = text.replaceAll('.', '');
    } else if (_plainNumber.hasMatch(text)) {
      plain = text;
    } else if (!decimalComma && _thousands.hasMatch(text)) {
      plain = text.replaceAll(',', '');
    } else if (_european.hasMatch(text)) {
      plain = text.replaceAll('.', '').replaceAll(',', '.');
    } else {
      return null;
    }
    if (keepZeros && RegExp(r'^[+-]?0\d').hasMatch(plain)) return null;
    // A card or account number: more digits than a number can hold exactly.
    if (RegExp(r'^\d{16,}$').hasMatch(plain)) return null;
    final double? number = double.tryParse(plain);
    return number != null && number.isFinite ? number : null;
  }

  static const List<String> _months = [
    'jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', //
    'nov', 'dec',
  ];
  static final RegExp _time = RegExp(
    r'(?:^|\s)(\d{1,4}):(\d{2})(?::(\d{2}))?\s*(am|pm)?$',
    caseSensitive: false,
  );
  static final RegExp _numericDate = RegExp(
    r'^(\d{1,2})[/.\-](\d{1,2})[/.\-](\d{4}|\d{2})$',
  );
  static final RegExp _isoDate = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$');
  static final RegExp _namedDate = RegExp(
    r'^(\d{1,2})[ \-]([a-z]{3,9})[ \-,]+(\d{4}|\d{2})$',
    caseSensitive: false,
  );

  /// The day number for a date, a time, or both, as typed; null for what is
  /// none of those, 31 February included.
  double? _moment(String text, {required bool monthFirst}) {
    String rest = text;
    double clock = 0;
    final RegExpMatch? time = _time.firstMatch(text);
    if (time != null) {
      int hours = int.parse(time.group(1)!);
      final int minutes = int.parse(time.group(2)!);
      final int seconds = int.parse(time.group(3) ?? '0');
      if (minutes > 59 || seconds > 59) return null;
      final String? half = time.group(4)?.toLowerCase();
      if (half != null) {
        if (hours < 1 || hours > 12) return null;
        hours = hours % 12 + (half == 'pm' ? 12 : 0);
      }
      clock = (hours * 3600 + minutes * 60 + seconds) / 86400;
      rest = text.substring(0, time.start).trim();
      if (rest.isEmpty) return clock;
      if (hours > 23) return null;
    }

    int year, month, day;
    if (_isoDate.firstMatch(rest) case final RegExpMatch m) {
      year = int.parse(m.group(1)!);
      month = int.parse(m.group(2)!);
      day = int.parse(m.group(3)!);
    } else if (_numericDate.firstMatch(rest) case final RegExpMatch m) {
      year = int.parse(m.group(3)!);
      month = int.parse(m.group(monthFirst ? 1 : 2)!);
      day = int.parse(m.group(monthFirst ? 2 : 1)!);
    } else if (_namedDate.firstMatch(rest) case final RegExpMatch m) {
      year = int.parse(m.group(3)!);
      month = _months.indexOf(m.group(2)!.substring(0, 3).toLowerCase()) + 1;
      day = int.parse(m.group(1)!);
    } else {
      return null;
    }
    if (year < 100) year += year < 30 ? 2000 : 1900;
    final DateTime date = DateTime.utc(year, month, day);
    // The calendar rolls 31/02 over into March; that is not what was typed.
    if (date.month != month || date.day != day) return null;
    final double serial = NumberFormat.serialOf(date, date1904: date1904);
    return serial < 0 ? null : serial + clock;
  }

  /// How the numbers among [fields] are written: whether the comma is the
  /// decimal point, and whether the dot then groups thousands.
  ///
  /// One field on its own may not tell — `1.234` is either — but the others
  /// of the same file do: `12.5` settles it one way, `1.234,50` the other.
  static ({bool decimalComma, bool groupingDot}) numbersOf(
    Iterable<String> fields,
  ) {
    bool commas = false, commaDecimals = false, dotDecimals = false;
    for (final String field in fields) {
      final String text = field.trim();
      if (_european.hasMatch(text)) {
        commas = true;
        commaDecimals = commaDecimals || !_thousands.hasMatch(text);
      } else if (text.contains('.') &&
          _plainNumber.hasMatch(text) &&
          !_dotThousands.hasMatch(text)) {
        dotDecimals = true;
      }
    }
    return (
      decimalComma: commaDecimals || !dotDecimals,
      groupingDot: commas && !dotDecimals,
    );
  }

  /// Gives every cell in [range] the format [change] makes of its own.
  void applyStyle(int sheet, CellRange range, StyleChange change) {
    final Sheet target = sheets[sheet];
    for (int row = range.top; row <= range.bottom; row++) {
      for (int col = range.left; col <= range.right; col++) {
        final SheetCell cell = target.cell(row, col)?.copy() ?? SheetCell();
        cell.style = styles.restyle(cell.style, change);
        // The element it was read from carries the old format, and may be
        // shared with an undo step. All else it says still holds.
        cell.source = cell.source?.copy()
          ?..setAttribute('s', '${cell.style}');
        target.put(row, col, cell);
      }
    }
    edited = true;
    invalidate();
  }

  /// Inserts ([count] > 0) or deletes ([count] < 0) rows or columns of
  /// [sheet] at [index], and rewrites every formula that pointed past them.
  void shift(int sheet, int index, int count, {required bool columns}) {
    final Sheet target = sheets[sheet];
    target.shift(index, count, columns: columns);
    for (final Sheet other in sheets) {
      String follow(String formula) => Formula.shift(
        formula,
        sheet: target.name,
        ownSheet: other.name,
        index: index,
        count: count,
        columns: columns,
      );
      for (final int row in other.rows.keys.toList()) {
        for (final MapEntry<int, SheetCell> at
            in other.rows[row]!.entries.toList()) {
          final String? formula = at.value.formula;
          if (formula == null) continue;
          final String moved = follow(formula);
          if (moved == formula) continue;
          other.put(
            row,
            at.key,
            at.value.copy()
              ..formula = moved
              // An array formula's element is brought up to date on saving:
              // it says more than this app reads.
              ..source = at.value.array == null ? null : at.value.source,
          );
        }
      }
      for (final ListValidation validation in other.validations) {
        final String? source = validation.source;
        if (source != null) validation.source = follow(source);
      }
    }
    edited = true;
    invalidate();
  }

  /// The choices a list-validated cell offers.
  List<String> optionsFor(int sheet, ListValidation validation) {
    final List<String>? fixed = validation.options;
    if (fixed != null) return fixed;
    final String? source = validation.source;
    if (source == null) return const [];
    final RefToken? ref = Formula.asReference(source);
    if (ref == null) return const [];
    final int from = ref.sheet == null ? sheet : sheetIndex(ref.sheet!);
    if (from < 0) return const [];
    final Sheet sheetRead = sheets[from];
    final (int usedRows, int usedCols) = _extent(from);
    // `A:A` is a common way to say "this list, however long it gets".
    final int top = ref.wholeColumns ? 0 : math.min(ref.row1, ref.row2);
    final int bottom = ref.wholeColumns
        ? usedRows - 1
        : math.min(usedRows - 1, math.max(ref.row1, ref.row2));
    final int left = ref.wholeRows ? 0 : math.min(ref.col1, ref.col2);
    final int right = ref.wholeRows
        ? usedCols - 1
        : math.min(usedCols - 1, math.max(ref.col1, ref.col2));
    final List<String> options = [];
    for (int row = top; row <= bottom; row++) {
      if (sheetRead.rows[row] == null) continue;
      for (int col = left; col <= right; col++) {
        final String shown = display(from, row, col);
        if (shown.isNotEmpty) options.add(shown);
      }
    }
    return options;
  }
}

class _Context implements FormulaContext {
  final Workbook book;
  final int own;
  _Context(this.book, this.own);

  int _resolve(String? sheet) => sheet == null ? own : book.sheetIndex(sheet);

  @override
  Object? cellValue(String? sheet, int row, int col) {
    final int index = _resolve(sheet);
    if (index < 0) return SheetError.ref;
    return book.valueAt(index, row, col);
  }

  @override
  (int, int) extent(String? sheet) {
    final int index = _resolve(sheet);
    if (index < 0) return (0, 0);
    return book._extent(index);
  }
}
