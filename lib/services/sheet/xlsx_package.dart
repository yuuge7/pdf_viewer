import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import '../zip_package.dart';

const String mainNamespace =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';

Iterable<XmlElement> kids(XmlElement? parent, String local) => parent == null
    ? const []
    : parent.childElements.where((e) => e.name.local == local);

XmlElement? kid(XmlElement? parent, String local) =>
    kids(parent, local).firstOrNull;

/// Every element below [root] called [local], collected first so that the
/// tree can be changed while going through them.
List<XmlElement> allBelow(XmlNode root, String local) => [
  for (final XmlElement e in root.descendantElements)
    if (e.name.local == local) e,
];

XmlElement el(
  String name, [
  Map<String, String> attributes = const {},
  Iterable<XmlNode> children = const [],
]) => XmlElement(
  XmlName.parts(name),
  [
    for (final MapEntry<String, String> a in attributes.entries)
      XmlAttribute(XmlName.parse(a.key), a.value),
  ],
  children,
);

void setText(XmlElement e, String text) => e.children
  ..clear()
  ..add(XmlText(text));

/// Makes elements without a prefix mean what they should.
///
/// Some programs write `<x:worksheet xmlns:x="…">`. The elements this app
/// adds have no prefix, and in such a file would belong to nothing.
void useMainNamespace(XmlElement root) {
  if (root.name.prefix != null && root.getAttribute('xmlns') == null) {
    root.setAttribute('xmlns', mainNamespace);
  }
}

/// One line of a part's relationships.
class Relation {
  final String id;
  final String type;

  /// The part it leads to, as a path from the top of the package.
  final String path;

  const Relation(this.id, this.type, this.path);
}

/// The parts of a workbook file while it is being written: what was read,
/// with the changed ones laid over it.
class XlsxPackage {
  final Archive archive;
  final Map<String, XmlDocument> _changed = {};
  final Set<String> _removed = {};

  XlsxPackage(this.archive);

  /// The part called [name], or null when it is missing or not XML.
  XmlDocument? read(String name) {
    if (_removed.contains(name)) return null;
    if (_changed[name] case final XmlDocument document) return document;
    try {
      final Uint8List? bytes = ZipPackage.bytes(archive, name);
      return bytes == null ? null : XmlDocument.parse(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  void put(String name, XmlDocument document) => _changed[name] = document;

  /// Takes a part out, along with the line that says what type it is.
  void remove(String name) {
    _changed.remove(name);
    _removed.add(name);
    const String types = '[Content_Types].xml';
    final XmlDocument? document = read(types);
    if (document == null) return;
    document.rootElement.children.removeWhere(
      (n) => n is XmlElement && n.getAttribute('PartName') == '/$name',
    );
    put(types, document);
  }

  static String _relationsOf(String part) {
    final int slash = part.lastIndexOf('/');
    return '${part.substring(0, slash + 1)}_rels/'
        '${part.substring(slash + 1)}.rels';
  }

  /// [target] as written in the relationships of [part], from the top.
  static String resolve(String part, String target) {
    if (target.startsWith('/')) return target.substring(1);
    final List<String> path = part.split('/')..removeLast();
    for (final String step in target.split('/')) {
      if (step == '..') {
        if (path.isNotEmpty) path.removeLast();
      } else if (step != '.' && step.isNotEmpty) {
        path.add(step);
      }
    }
    return path.join('/');
  }

  /// What [part] leads to inside the package.
  List<Relation> relations(String part) => [
    for (final XmlElement e in kids(
      read(_relationsOf(part))?.rootElement,
      'Relationship',
    ))
      if (e.getAttribute('TargetMode') != 'External')
        if ((e.getAttribute('Id'), e.getAttribute('Target')) case (
          final String id,
          final String target,
        ))
          Relation(id, e.getAttribute('Type') ?? '', resolve(part, target)),
  ];

  void removeRelation(String part, String id) {
    final String name = _relationsOf(part);
    final XmlDocument? document = read(name);
    if (document == null) return;
    document.rootElement.children.removeWhere(
      (n) => n is XmlElement && n.getAttribute('Id') == id,
    );
    put(name, document);
  }

  Iterable<String> get names => archive.files
      .where((f) => f.isFile && !_removed.contains(f.name))
      .map((f) => f.name);

  Uint8List encode() {
    final Map<String, XmlDocument> fresh = {..._changed};
    final Archive out = Archive();
    for (final ArchiveFile file in archive.files) {
      if (!file.isFile || _removed.contains(file.name)) continue;
      final XmlDocument? document = fresh.remove(file.name);
      out.addFile(
        ArchiveFile.bytes(
          file.name,
          document == null
              ? file.readBytes() ?? Uint8List(0)
              : utf8.encode(document.toXmlString()),
        ),
      );
    }
    fresh.forEach((name, document) {
      out.addFile(ArchiveFile.bytes(name, utf8.encode(document.toXmlString())));
    });
    return ZipEncoder().encodeBytes(out);
  }
}

final RegExp _escaped = RegExp('_x([0-9A-Fa-f]{4})_');

/// [text] with the file's `_x000D_` way of writing awkward characters
/// undone.
String decodeText(String text) => text.contains('_x')
    ? text.replaceAllMapped(
        _escaped,
        (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)),
      )
    : text;

/// [text] as the file has to hold it: without the control characters XML
/// cannot, and with anything that looks like an escape made not to be one.
String encodeText(String text) => text
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]'), '')
    .replaceAllMapped(_escaped, (m) => '_x005F${m.group(0)}');
