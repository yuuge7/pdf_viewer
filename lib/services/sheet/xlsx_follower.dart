import 'dart:math' as math;

import 'package:xml/xml.dart';

import 'formula.dart';
import 'workbook.dart';
import 'xlsx_package.dart';

/// Makes the parts of a file this editor does not show keep up with the
/// cells it does.
///
/// Conditional formats, filters, links, tables, charts, named ranges and
/// comments all say which cells they mean by position. When rows are
/// inserted, or the heading of a table is retyped, each of those has to be
/// told, or it would point at the wrong cells — or, for tables, have Excel
/// call the whole file damaged.
class XlsxFollower {
  final Workbook book;
  final XlsxPackage package;
  final Map<String, _Table> _tables = {};
  final Map<Sheet, Map<(int, int), String>> _headings = {};
  final Map<Sheet, Set<String>> _gone = {};

  XlsxFollower(this.book, this.package) {
    if (!book.edited) return;
    for (final Sheet sheet in book.sheets) {
      for (final Relation to in package.relations(sheet.path)) {
        if (to.type.endsWith('/table')) _followTable(sheet, to);
      }
    }
    for (final _Table table in _tables.values) {
      if (!table.dropped) _followTableFormulas(table);
    }
  }

  bool get _moved => book.sheets.any((s) => s.shifts.isNotEmpty);

  /// Cells of [sheet] that have to hold a text of their own, because they
  /// are the headings of a table: `Column3` over a column just inserted.
  Map<(int, int), String> headings(Sheet sheet) => _headings[sheet] ?? const {};

  // --- Positions ---------------------------------------------------------------

  static int? move(Sheet sheet, int at, {required bool columns}) {
    int? now = at;
    for (final SheetShift shift in sheet.shifts) {
      if (shift.columns == columns && now != null) now = shift.move(now);
    }
    return now;
  }

  static CellRange? moveRange(Sheet sheet, CellRange range) {
    CellRange? now = range;
    for (final SheetShift shift in sheet.shifts) {
      now = now?.shifted(shift.index, shift.count, columns: shift.columns);
    }
    return now;
  }

  /// Like [move], but something that stood on a removed row is left
  /// standing where the row was. The flag says whether it was removed.
  static (int, bool) _slide(Sheet sheet, int at, {required bool columns}) {
    int now = at;
    bool cut = false;
    for (final SheetShift shift in sheet.shifts) {
      if (shift.columns != columns) continue;
      final int? to = shift.move(now);
      cut = cut || to == null;
      now = to ?? shift.index;
    }
    return (now, cut);
  }

  /// One or more ranges separated by spaces; null when none of them is left.
  static String? _moveRefs(Sheet sheet, String refs) {
    if (sheet.shifts.isEmpty) return refs;
    final List<String> kept = [];
    for (final String ref in refs.split(RegExp(r'\s+'))) {
      if (ref.isEmpty) continue;
      final String moved = _shifted(sheet, ref, own: sheet.name);
      if (!moved.contains(SheetError.ref.code)) kept.add(moved);
    }
    return kept.isEmpty ? null : kept.join(' ');
  }

  static String _shifted(Sheet sheet, String formula, {required String own}) {
    String now = formula;
    for (final SheetShift shift in sheet.shifts) {
      now = Formula.shift(
        now,
        sheet: sheet.name,
        ownSheet: own,
        index: shift.index,
        count: shift.count,
        columns: shift.columns,
      );
    }
    return now;
  }

  /// [text], a formula from outside the cells, after everything that moved.
  /// [own] is the sheet it is on.
  String formula(String text, {String own = ''}) {
    String now = text;
    for (final Sheet sheet in book.sheets) {
      now = _shifted(sheet, now, own: own);
    }
    return structured(now);
  }

  // --- The sheet's own part ----------------------------------------------------

  /// Everything in the part of [sheet] that means cells by position, other
  /// than what [Workbook] holds itself.
  void sheetPart(Sheet sheet, XmlElement root) {
    final XmlElement? parts = kid(root, 'tableParts');
    final Set<String> gone = _gone[sheet] ?? const {};
    if (parts != null && gone.isNotEmpty) {
      parts.children.removeWhere(
        (n) =>
            n is XmlElement &&
            n.attributes.any(
              (a) => a.name.local == 'id' && gone.contains(a.value),
            ),
      );
      final int left = parts.childElements.length;
      if (left == 0) {
        parts.remove();
      } else {
        parts.setAttribute('count', '$left');
      }
    }
    if (!_moved) return;

    for (final XmlElement e in root.descendantElements.toList()) {
      if (e.parent == null) continue; // Went with something it was in.
      switch (e.name.local) {
        case 'formula' || 'formula1' || 'formula2' || 'f':
          if (e.childElements.isEmpty) {
            setText(e, formula(e.innerText, own: sheet.name));
          }
        case 'conditionalFormatting' || 'dataValidation':
          _rebase(sheet, e);
          _moveAttribute(sheet, e, 'sqref');
        case 'protectedRange' || 'ignoredError':
          _moveAttribute(sheet, e, 'sqref');
        case 'cfvo':
          // Where a colour scale starts and ends, which may be a cell's to
          // say.
          final String? val = e.getAttribute('val');
          if (val != null && double.tryParse(val) == null) {
            final String moved = formula(val, own: sheet.name);
            if (!moved.contains(SheetError.ref.code)) {
              e.setAttribute('val', moved);
            }
          }
        case 'sqref':
          final String? refs = _moveRefs(sheet, e.innerText);
          if (refs == null) {
            if (e.parentElement case final XmlElement owner) _drop(owner);
          } else {
            setText(e, refs);
          }
        case 'autoFilter':
          _moveFilter(sheet, e);
        case 'sortState' || 'sortCondition' || 'hyperlink':
          _moveAttribute(sheet, e, 'ref');
          final String? place = e.getAttribute('location');
          if (place != null) {
            final String moved = formula(place, own: sheet.name);
            if (!moved.contains(SheetError.ref.code)) {
              e.setAttribute('location', moved);
            }
          }
        case 'rowBreaks' || 'colBreaks':
          _moveBreaks(sheet, e, columns: e.name.local == 'colBreaks');
      }
    }
    _moveAnchors(sheet, root);
    for (final XmlElement list in [
      ...allBelow(root, 'dataValidations'),
      ...allBelow(root, 'hyperlinks'),
    ]) {
      if (list.getAttribute('count') != null) {
        list.setAttribute('count', '${list.childElements.length}');
      }
    }
  }

  /// The formulas of a [rule] are written for the first cell it covers. When
  /// that one was removed they are to say the same for the first that is
  /// left, or they would lead to a cell that is gone.
  static void _rebase(Sheet sheet, XmlElement rule) {
    final String refs =
        rule.getAttribute('sqref') ?? kid(rule, 'sqref')?.innerText ?? '';
    final List<CellRange> ranges = [
      for (final String ref in refs.trim().split(RegExp(r'\s+')))
        if (CellRange.parse(ref) case final CellRange range) range,
    ];
    if (ranges.isEmpty) return;
    int? first(int from, int to, {required bool columns}) {
      for (int at = from; at <= to; at++) {
        if (move(sheet, at, columns: columns) != null) return at;
      }
      return null;
    }

    int? row, col;
    for (final CellRange range in ranges) {
      final int? r = first(range.top, range.bottom, columns: false);
      final int? c = first(range.left, range.right, columns: true);
      if (r == null || c == null) continue; // None of it is left.
      row = math.min(row ?? r, r);
      col = math.min(col ?? c, c);
    }
    if (row == null || col == null) return;
    final int down = row - ranges.map((r) => r.top).reduce(math.min);
    final int across = col - ranges.map((r) => r.left).reduce(math.min);
    if (down == 0 && across == 0) return;
    for (final XmlElement e in rule.descendantElements.toList()) {
      if (const {'formula', 'formula1', 'formula2', 'f'}.contains(
            e.name.local,
          ) &&
          e.childElements.isEmpty) {
        setText(e, Formula.offset(e.innerText, down, across));
      }
    }
  }

  /// Removes [e], and what it was in if that is now empty: a list with
  /// nothing in it is an error.
  static void _drop(XmlElement e) {
    XmlElement? at = e;
    while (at != null) {
      final XmlElement? parent = at.parentElement;
      if (parent == null) return;
      at.remove();
      if (at.name.local == 'sparklines') {
        at = parent; // A group of sparklines is nothing without them.
        continue;
      }
      if (parent.childElements.isNotEmpty) return;
      at = parent;
    }
  }

  void _moveAttribute(Sheet sheet, XmlElement e, String name) {
    final String? refs = e.getAttribute(name);
    if (refs == null) return;
    final String? moved = _moveRefs(sheet, refs);
    if (moved == null) {
      _drop(e);
    } else {
      e.setAttribute(name, moved);
    }
  }

  /// A filter names its columns by counting from its own left edge.
  void _moveFilter(Sheet sheet, XmlElement filter) {
    final CellRange? was = CellRange.parse(filter.getAttribute('ref') ?? '');
    _moveAttribute(sheet, filter, 'ref');
    final CellRange? now = CellRange.parse(filter.getAttribute('ref') ?? '');
    if (was == null || now == null || filter.parent == null) return;
    for (final XmlElement column in kids(filter, 'filterColumn').toList()) {
      final int? id = int.tryParse(column.getAttribute('colId') ?? '');
      if (id == null) continue;
      final int? col = move(sheet, was.left + id, columns: true);
      if (col == null) {
        column.remove();
      } else {
        column.setAttribute('colId', '${col - now.left}');
      }
    }
  }

  /// Page breaks come before a row, counted from one at the row above it.
  void _moveBreaks(Sheet sheet, XmlElement list, {required bool columns}) {
    for (final XmlElement brk in kids(list, 'brk').toList()) {
      final int? id = int.tryParse(brk.getAttribute('id') ?? '');
      if (id == null) continue;
      final int? to = move(sheet, id, columns: columns);
      if (to == null || to == 0) {
        brk.remove();
      } else {
        brk.setAttribute('id', '$to');
      }
    }
    final List<XmlElement> left = kids(list, 'brk').toList();
    if (left.isEmpty) {
      list.remove();
      return;
    }
    list.setAttribute('count', '${left.length}');
    if (list.getAttribute('manualBreakCount') != null) {
      list.setAttribute(
        'manualBreakCount',
        '${left.where((b) => b.getAttribute('man') == '1').length}',
      );
    }
  }

  /// Pictures, charts and controls hang on the cells their corners are in.
  static bool _moveAnchors(Sheet sheet, XmlNode root) {
    bool any = false;
    for (final XmlElement corner in [
      ...allBelow(root, 'from'),
      ...allBelow(root, 'to'),
    ]) {
      // One that is to stay put wherever the cells go.
      if (corner.parentElement?.getAttribute('editAs') == 'absolute') continue;
      for (final bool columns in const [false, true]) {
        final XmlElement? at = kid(corner, columns ? 'col' : 'row');
        final int? value = int.tryParse(at?.innerText.trim() ?? '');
        if (at == null || value == null) continue;
        final (int now, bool cut) = _slide(sheet, value, columns: columns);
        setText(at, '$now');
        final XmlElement? inside = kid(corner, columns ? 'colOff' : 'rowOff');
        if (cut && inside != null) setText(inside, '0');
        any = true;
      }
    }
    return any;
  }

  // --- The other parts ---------------------------------------------------------

  /// Named ranges, charts, pictures, comments and pivot tables.
  void otherParts() {
    if (!book.edited) return;
    const String main = 'xl/workbook.xml';
    final XmlDocument? workbook = package.read(main);
    if (workbook != null) {
      for (final XmlElement name in kids(
        kid(workbook.rootElement, 'definedNames'),
        'definedName',
      )) {
        final String was = name.innerText;
        final String now = formula(was);
        if (now != was) setText(name, now);
      }
      package.put(main, workbook);
    }
    if (!_moved) return;

    for (final String part in package.names.toList()) {
      if (part.startsWith('xl/charts/') && part.endsWith('.xml')) {
        final XmlDocument? chart = package.read(part);
        if (chart == null) continue;
        for (final XmlElement f in allBelow(chart, 'f')) {
          if (f.childElements.isEmpty) setText(f, formula(f.innerText));
        }
        package.put(part, chart);
      } else if (part.contains('pivotCacheDefinition') &&
          part.endsWith('.xml')) {
        final XmlDocument? cache = package.read(part);
        if (cache == null) continue;
        for (final XmlElement source in allBelow(cache, 'worksheetSource')) {
          final int on = book.sheetIndex(source.getAttribute('sheet') ?? '');
          final String? ref = source.getAttribute('ref');
          if (on < 0 || ref == null) continue;
          final String? now = _moveRefs(book.sheets[on], ref);
          if (now != null) source.setAttribute('ref', now);
        }
        package.put(part, cache);
      }
    }
    for (final Sheet sheet in book.sheets) {
      if (sheet.shifts.isEmpty) continue;
      final List<Relation> to = package.relations(sheet.path);
      for (final Relation relation in to) {
        if (relation.type.endsWith('/drawing')) {
          final XmlDocument? drawing = package.read(relation.path);
          if (drawing != null && _moveAnchors(sheet, drawing)) {
            package.put(relation.path, drawing);
          }
        } else if (relation.type.endsWith('/pivotTable')) {
          final XmlDocument? pivot = package.read(relation.path);
          final XmlElement? place = kid(pivot?.rootElement, 'location');
          final String? ref = place?.getAttribute('ref');
          if (pivot == null || place == null || ref == null) continue;
          final String? now = _moveRefs(sheet, ref);
          if (now != null) place.setAttribute('ref', now);
          package.put(relation.path, pivot);
        }
      }
      _moveComments(sheet, to);
    }
  }

  /// Comments are kept in two places, the text in one and the box it is
  /// shown in in another, and the two have to agree. If either cannot be
  /// read, both are left alone.
  void _moveComments(Sheet sheet, List<Relation> relations) {
    final Map<String, XmlDocument> texts = {};
    final Map<String, XmlDocument> boxes = {};
    for (final Relation to in relations) {
      final bool text =
          to.type.endsWith('/comments') || to.type.endsWith('/threadedComment');
      if (!text && !to.type.endsWith('/vmlDrawing')) continue;
      final XmlDocument? document = package.read(to.path);
      if (document == null) return;
      (text ? texts : boxes)[to.path] = document;
    }

    texts.forEach((path, document) {
      for (final XmlElement e in [
        ...allBelow(document, 'comment'),
        ...allBelow(document, 'threadedComment'),
      ]) {
        final String? now = _moveRefs(sheet, e.getAttribute('ref') ?? '');
        if (now == null) {
          e.remove();
        } else {
          e.setAttribute('ref', now);
        }
      }
      package.put(path, document);
    });
    boxes.forEach((path, document) {
      for (final XmlElement data in allBelow(document, 'ClientData')) {
        final XmlElement? row = kid(data, 'Row'), col = kid(data, 'Column');
        final int? r = int.tryParse(row?.innerText.trim() ?? '');
        final int? c = int.tryParse(col?.innerText.trim() ?? '');
        if (row != null && col != null && r != null && c != null) {
          final int? toRow = move(sheet, r, columns: false);
          final int? toCol = move(sheet, c, columns: true);
          if (toRow == null || toCol == null) {
            data.parentElement?.remove();
            continue;
          }
          setText(row, '$toRow');
          setText(col, '$toCol');
        }
        // Left, inset, top, inset, right, inset, bottom, inset.
        final XmlElement? anchor = kid(data, 'Anchor');
        final List<int?> at = [
          for (final String n in (anchor?.innerText ?? '').split(','))
            int.tryParse(n.trim()),
        ];
        if (anchor != null && at.length == 8 && !at.contains(null)) {
          for (final int i in const [0, 2, 4, 6]) {
            final (int now, bool cut) = _slide(
              sheet,
              at[i]!,
              columns: i % 4 == 0,
            );
            at[i] = now;
            if (cut) at[i + 1] = 0;
          }
          setText(anchor, at.join(', '));
        }
        for (final String name in const ['FmlaLink', 'FmlaRange']) {
          final XmlElement? f = kid(data, name);
          if (f != null) setText(f, formula(f.innerText, own: sheet.name));
        }
      }
      package.put(path, document);
    });
  }

  // --- Tables ------------------------------------------------------------------

  void _followTable(Sheet sheet, Relation to) {
    final XmlDocument? document = package.read(to.path);
    final XmlElement? root = document?.rootElement;
    final CellRange? was = CellRange.parse(root?.getAttribute('ref') ?? '');
    if (document == null || root == null || was == null) return;
    useMainNamespace(root);
    int count(String name, int fallback) =>
        int.tryParse(root.getAttribute(name) ?? '') ?? fallback;
    final int headers = count('headerRowCount', 1);
    final int totals = count('totalsRowCount', 0);
    final XmlElement? list = kid(root, 'tableColumns');
    final List<XmlElement> columns = kids(list, 'tableColumn').toList();

    final _Table table = _Table(
      root.getAttribute('displayName') ?? root.getAttribute('name') ?? '',
      sheet,
      to.path,
      document,
    );
    _tables[table.name.toLowerCase()] = table;

    final CellRange? now = moveRange(sheet, was);
    final bool totalsKept =
        totals > 0 && move(sheet, was.bottom, columns: false) != null;
    if (list == null ||
        now == null ||
        columns.length != was.right - was.left + 1 ||
        (headers > 0 && move(sheet, was.top, columns: false) == null) ||
        // A table is its heading and at least one row under it.
        now.bottom - now.top + 1 <= headers + (totalsKept ? totals : 0)) {
      table.dropped = true;
      (_gone[sheet] ??= {}).add(to.id);
      package.removeRelation(sheet.path, to.id);
      package.remove(to.path);
      return;
    }

    final Map<int, XmlElement> placed = {};
    for (int i = 0; i < columns.length; i++) {
      final int? col = move(sheet, was.left + i, columns: true);
      if (col == null) {
        table.renamed[_columnName(columns[i]).toLowerCase()] = null;
      } else {
        placed[col] = columns[i];
      }
    }

    int nextId = columns
        .map((c) => int.tryParse(c.getAttribute('id') ?? '') ?? 0)
        .fold(0, math.max);
    final int on = book.sheets.indexOf(sheet);
    final List<({String? old, String shown, bool isText})> headings = [
      for (int col = now.left; col <= now.right; col++)
        () {
          final XmlElement? column = placed[col];
          final String? old = column == null ? null : _columnName(column);
          final Object? held = headers > 0
              ? book.valueAt(on, now.top, col)
              : old ?? '';
          return (
            old: old,
            shown: held is String ? held : book.display(on, now.top, col),
            isText: held is String,
          );
        }(),
    ];
    // No two columns may share a name. Who gives way: a heading that stayed
    // as it was goes first, then one typed over, then the new columns, and
    // last those nobody has named.
    int rank(int i) {
      final bool blank = headings[i].shown.trim().isEmpty;
      final String? old = headings[i].old;
      if (old != null) return blank || headings[i].shown == old ? 0 : 1;
      return blank ? 3 : 2;
    }

    final Set<String> taken = {};
    final List<String> names = List<String>.filled(headings.length, '');
    for (int turn = 0; turn < 4; turn++) {
      for (int i = 0; i < headings.length; i++) {
        if (rank(i) != turn) continue;
        final String wanted = turn == 3
            ? 'Column'
            : headings[i].shown.trim().isEmpty
            ? headings[i].old!
            : headings[i].shown;
        int n = turn == 3 ? i + 1 : 2;
        String name = turn == 3 ? '$wanted${n++}' : wanted;
        while (!taken.add(name.toLowerCase())) {
          name = '$wanted${n++}';
        }
        names[i] = name;
      }
    }

    final List<XmlElement> written = [];
    for (int col = now.left; col <= now.right; col++) {
      final XmlElement? column = placed[col];
      final (:String? old, :String shown, :bool isText) =
          headings[col - now.left];
      final String name = names[col - now.left];
      if (headers > 0 && (name != shown || (name != old && !isText))) {
        (_headings[sheet] ??= {})[(now.top, col)] = name;
      }
      if (old != null && old != name) table.renamed[old.toLowerCase()] = name;
      final XmlElement entry =
          column ?? el('tableColumn', {'id': '${++nextId}'});
      if (old != name) {
        entry.setAttribute(
          'name',
          encodeText(name).replaceAll('\n', '_x000a_'),
        );
      }
      if (totals > 0 && !totalsKept) {
        entry
          ..removeAttribute('totalsRowFunction')
          ..removeAttribute('totalsRowLabel')
          ..children.removeWhere(
            (n) => n is XmlElement && n.name.local == 'totalsRowFormula',
          );
      }
      written.add(entry);
    }
    list.children
      ..clear()
      ..addAll(written);
    list.setAttribute('count', '${written.length}');
    if (totals > 0 && !totalsKept) {
      root
        ..removeAttribute('totalsRowCount')
        ..setAttribute('totalsRowShown', '0');
    }
    root.setAttribute('ref', now.name);
    for (final XmlElement e in [
      ...allBelow(root, 'sortState'),
      ...allBelow(root, 'sortCondition'),
    ]) {
      _moveAttribute(sheet, e, 'ref');
    }
    if (kid(root, 'autoFilter') case final XmlElement filter) {
      _moveFilter(sheet, filter);
    }
    package.put(to.path, document);
  }

  static String _columnName(XmlElement column) =>
      decodeText(column.getAttribute('name') ?? '');

  void _followTableFormulas(_Table table) {
    for (final XmlElement f in [
      ...allBelow(table.document, 'calculatedColumnFormula'),
      ...allBelow(table.document, 'totalsRowFormula'),
    ]) {
      setText(f, formula(f.innerText, own: table.sheet.name));
    }
  }

  static final RegExp _word = RegExp(
    r'[\p{L}_\\][\p{L}\p{N}_.\\]*',
    unicode: true,
  );

  /// [formula] with references into tables — `Sales[Amount]` — brought up
  /// to date with the headings those tables have now.
  String structured(String formula) {
    if (!formula.contains('[') ||
        _tables.values.every((t) => !t.dropped && t.renamed.isEmpty)) {
      return formula;
    }
    final StringBuffer out = StringBuffer();
    int i = 0;
    while (i < formula.length) {
      final String ch = formula[i];
      if (ch == '"' || ch == "'") {
        final int close = formula.indexOf(ch, i + 1);
        final int end = close < 0 ? formula.length : close + 1;
        out.write(formula.substring(i, end));
        i = end;
        continue;
      }
      final Match? word = _word.matchAsPrefix(formula, i);
      if (word == null) {
        out.write(ch);
        i++;
        continue;
      }
      i = word.end;
      final _Table? table = _tables[word.group(0)!.toLowerCase()];
      if (table == null || i >= formula.length || formula[i] != '[') {
        out.write(word.group(0));
        continue;
      }
      int depth = 0, end = i;
      while (end < formula.length) {
        final String c = formula[end++];
        if (c == "'") {
          end++;
        } else if (c == '[') {
          depth++;
        } else if (c == ']' && --depth == 0) {
          break;
        }
      }
      end = math.min(end, formula.length);
      final String? inside = table.dropped
          ? null
          : _columnsIn(formula.substring(i, end), table);
      out.write(
        inside == null ? SheetError.ref.code : '${word.group(0)}$inside',
      );
      i = end;
    }
    return out.toString();
  }

  static final RegExp _innermost = RegExp(r"\[(@?)((?:[^\[\]']|'.)*)\]");

  /// The bracketed part of a table reference with its columns renamed, or
  /// null when one of them is gone.
  static String? _columnsIn(String brackets, _Table table) {
    bool lost = false;
    final String now = brackets.replaceAllMapped(_innermost, (m) {
      final String written = m.group(2)!;
      final String plain = written
          .replaceAllMapped(RegExp("'(.)"), (e) => e.group(1)!)
          .toLowerCase();
      if (written.startsWith('#') || !table.renamed.containsKey(plain)) {
        return m.group(0)!;
      }
      final String? name = table.renamed[plain];
      if (name == null) {
        lost = true;
        return '';
      }
      final String safe = name.replaceAllMapped(
        RegExp(r"[\[\]#'@]"),
        (e) => "'${e.group(0)}",
      );
      return '[${m.group(1)}$safe]';
    });
    return lost ? null : now;
  }
}

class _Table {
  final String name;
  final Sheet sheet;
  final String path;
  final XmlDocument document;

  /// Old heading, in lower case, to the new one; null for a removed column.
  final Map<String, String?> renamed = {};
  bool dropped = false;

  _Table(this.name, this.sheet, this.path, this.document);
}
