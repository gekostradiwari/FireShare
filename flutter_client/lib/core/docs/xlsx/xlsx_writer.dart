import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'xlsx_model.dart';

/// Scrive un [XlsxWorkbook] come file .xlsx (zip + XML OOXML), generato da
/// zero da noi: un pacchetto nuovo e minimale che Excel/LibreOffice/Google
/// Sheets possono aprire, non una "patch" del file originale.
///
/// Semplificazioni note: nessun bordo cella (tutte le celle hanno lo stesso
/// bordo vuoto), nessun grafico/immagine/commento/convalida
/// dati/formattazione condizionale, un solo font (Calibri 11, con
/// grassetto/corsivo/sottolineato/colore quando impostati), colori sempre
/// come RGB letterale (mai "theme"). I nomi foglio vengono adattati se
/// contengono caratteri che Excel non ammette (":" "\\" "/" "?" "*" "[" "]")
/// o superano 31 caratteri, solo nel file scritto (il nome nell'editor resta
/// quello scelto dall'utente).
Uint8List writeXlsx(XlsxWorkbook workbook) => _XlsxWriter().write(workbook);

class _XlsxWriter {
  Uint8List write(XlsxWorkbook workbook) {
    final archive = Archive();
    void addFile(String name, List<int> bytes) {
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    void addXml(String name, String content) => addFile(name, utf8.encode(content));

    final strings = _StringRegistry();
    final styleReg = _StyleRegistry();

    // Le celle vengono scritte PRIMA di styles.xml/sharedStrings.xml perché è
    // scrivendole che [strings]/[styleReg] vengono popolati (stessa logica
    // del registro immagini nello scrittore DOCX).
    final sheetXmls = <String>[
      for (final sheet in workbook.sheets) _worksheetXml(sheet, strings, styleReg),
    ];

    addXml(
      'xl/workbook.xml',
      _workbookXml([for (final s in workbook.sheets) _sanitizeSheetName(s.name)]),
    );
    addXml('xl/_rels/workbook.xml.rels', _workbookRelsXml(workbook.sheets.length));
    for (var i = 0; i < sheetXmls.length; i++) {
      addXml('xl/worksheets/sheet${i + 1}.xml', sheetXmls[i]);
    }
    addXml('xl/styles.xml', styleReg.buildStylesXml());
    addXml('xl/sharedStrings.xml', strings.buildSharedStringsXml());

    final now = DateTime.now().toUtc().toIso8601String();
    addXml('docProps/core.xml', _coreXml(now));
    addXml('docProps/app.xml', _appXml);

    addXml('[Content_Types].xml', _contentTypesXml(workbook.sheets.length));
    addXml('_rels/.rels', _rootRelsXml);

    final zipped = ZipEncoder().encode(archive);
    if (zipped == null) {
      throw const XlsxFormatException('Impossibile creare lo zip della cartella di lavoro.');
    }
    return Uint8List.fromList(zipped);
  }
}

String _sanitizeSheetName(String name) {
  var n = name.replaceAll(RegExp(r'[:\\/?*\[\]]'), '_');
  if (n.length > 31) n = n.substring(0, 31);
  if (n.isEmpty) n = 'Foglio';
  return n;
}

// --- xl/worksheets/sheetN.xml --------------------------------------------------------

String _worksheetXml(XlsxSheet sheet, _StringRegistry strings, _StyleRegistry styleReg) {
  final buf = StringBuffer();
  buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
  buf.writeln('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">');

  if (sheet.columnWidths.isNotEmpty) {
    buf.writeln('<cols>');
    final cols = sheet.columnWidths.keys.toList()..sort();
    for (final c in cols) {
      final oneBased = c + 1;
      buf.writeln(
          '<col min="$oneBased" max="$oneBased" width="${sheet.columnWidths[c]}" customWidth="1"/>');
    }
    buf.writeln('</cols>');
  }

  buf.writeln('<sheetData>');
  for (final rowEntry in sheet.sortedRows) {
    final rowIndex0 = rowEntry.key;
    final ht = sheet.rowHeights[rowIndex0];
    buf.write('<row r="${rowIndex0 + 1}"');
    if (ht != null) buf.write(' ht="$ht" customHeight="1"');
    buf.writeln('>');
    for (final colEntry in rowEntry.value) {
      final xml = _cellXml(rowIndex0, colEntry.key, colEntry.value, strings, styleReg);
      if (xml.isNotEmpty) buf.writeln(xml);
    }
    buf.writeln('</row>');
  }
  buf.writeln('</sheetData>');

  if (sheet.merges.isNotEmpty) {
    buf.writeln('<mergeCells count="${sheet.merges.length}">');
    for (final m in sheet.merges) {
      final ref =
          '${XlsxRef.cellRef(m.startRow, m.startCol)}:${XlsxRef.cellRef(m.endRow, m.endCol)}';
      buf.writeln('<mergeCell ref="$ref"/>');
    }
    buf.writeln('</mergeCells>');
  }

  buf.writeln('</worksheet>');
  return buf.toString();
}

String _cellXml(
  int row,
  int col,
  XlsxCell cell,
  _StringRegistry strings,
  _StyleRegistry styleReg,
) {
  final ref = XlsxRef.cellRef(row, col);
  final sAttr = cell.style.isDefault ? '' : ' s="${styleReg.xfIndex(cell.style)}"';

  switch (cell.type) {
    case XlsxCellType.empty:
      if (cell.style.isDefault) return '';
      return '<c r="$ref"$sAttr/>';
    case XlsxCellType.number:
      return '<c r="$ref"$sAttr><v>${formatXlsxNumber(cell.value as double)}</v></c>';
    case XlsxCellType.text:
      final idx = strings.indexOf(cell.value as String? ?? '');
      return '<c r="$ref"$sAttr t="s"><v>$idx</v></c>';
    case XlsxCellType.boolean:
      return '<c r="$ref"$sAttr t="b"><v>${(cell.value as bool) ? 1 : 0}</v></c>';
    case XlsxCellType.error:
      final code = cell.value as String? ?? '#N/A';
      return '<c r="$ref"$sAttr t="e"><v>${_escapeText(code)}</v></c>';
    case XlsxCellType.formula:
      final f = _escapeText(cell.formula ?? '');
      final cached = cell.cachedValue;
      var tAttr = '';
      var vInner = '';
      if (cached is String) {
        if (cached.startsWith('#')) {
          tAttr = ' t="e"';
        } else {
          tAttr = ' t="str"';
        }
        vInner = '<v>${_escapeText(cached)}</v>';
      } else if (cached is bool) {
        tAttr = ' t="b"';
        vInner = '<v>${cached ? 1 : 0}</v>';
      } else if (cached is double) {
        vInner = '<v>${formatXlsxNumber(cached)}</v>';
      }
      return '<c r="$ref"$sAttr$tAttr><f>$f</f>$vInner</c>';
  }
}

// --- xl/workbook.xml + relazioni -----------------------------------------------------

String _workbookXml(List<String> sheetNames) {
  final buf = StringBuffer();
  buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
  buf.writeln('<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">');
  buf.writeln('<sheets>');
  for (var i = 0; i < sheetNames.length; i++) {
    final id = i + 1;
    buf.writeln('<sheet name="${_escapeAttr(sheetNames[i])}" sheetId="$id" r:id="rId$id"/>');
  }
  buf.writeln('</sheets>');
  buf.writeln('</workbook>');
  return buf.toString();
}

String _workbookRelsXml(int sheetCount) {
  final buf = StringBuffer();
  buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
  buf.writeln(
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">');
  for (var i = 0; i < sheetCount; i++) {
    final id = i + 1;
    buf.writeln('<Relationship Id="rId$id" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
        'Target="worksheets/sheet$id.xml"/>');
  }
  buf.writeln('<Relationship Id="rIdStyles" '
      'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" '
      'Target="styles.xml"/>');
  buf.writeln('<Relationship Id="rIdStrings" '
      'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" '
      'Target="sharedStrings.xml"/>');
  buf.writeln('</Relationships>');
  return buf.toString();
}

String _contentTypesXml(int sheetCount) {
  final buf = StringBuffer();
  buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
  buf.writeln('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">');
  buf.writeln(
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>');
  buf.writeln('<Default Extension="xml" ContentType="application/xml"/>');
  buf.writeln('<Override PartName="/xl/workbook.xml" '
      'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>');
  for (var i = 1; i <= sheetCount; i++) {
    buf.writeln('<Override PartName="/xl/worksheets/sheet$i.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>');
  }
  buf.writeln('<Override PartName="/xl/styles.xml" '
      'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>');
  buf.writeln('<Override PartName="/xl/sharedStrings.xml" '
      'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>');
  buf.writeln('<Override PartName="/docProps/core.xml" '
      'ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>');
  buf.writeln('<Override PartName="/docProps/app.xml" '
      'ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>');
  buf.writeln('</Types>');
  return buf.toString();
}

const _rootRelsXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
</Relationships>
''';

String _coreXml(String nowIso) => '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
<dcterms:created xsi:type="dcterms:W3CDTF">$nowIso</dcterms:created>
<dcterms:modified xsi:type="dcterms:W3CDTF">$nowIso</dcterms:modified>
</cp:coreProperties>
''';

const _appXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
<Application>FireShare</Application>
</Properties>
''';

String _escapeText(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

String _escapeAttr(String s) => _escapeText(s).replaceAll('"', '&quot;');

// --- xl/sharedStrings.xml -------------------------------------------------------------

class _StringRegistry {
  final List<String> items = [];
  final Map<String, int> _ids = {};

  int indexOf(String text) {
    final existing = _ids[text];
    if (existing != null) return existing;
    final id = items.length;
    items.add(text);
    _ids[text] = id;
    return id;
  }

  String buildSharedStringsXml() {
    final buf = StringBuffer();
    buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
    buf.writeln('<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'count="${items.length}" uniqueCount="${items.length}">');
    for (final s in items) {
      buf.writeln('<si><t xml:space="preserve">${_escapeText(s)}</t></si>');
    }
    buf.writeln('</sst>');
    return buf.toString();
  }
}

// --- xl/styles.xml ----------------------------------------------------------------

class _FontKey {
  const _FontKey(this.bold, this.italic, this.underline, this.colorHex);
  final bool bold, italic, underline;
  final String? colorHex;

  @override
  bool operator ==(Object other) =>
      other is _FontKey &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.colorHex == colorHex;

  @override
  int get hashCode => Object.hash(bold, italic, underline, colorHex);
}

/// Raccoglie, scrivendo le celle, gli stili distinti incontrati e assegna a
/// ciascuno un indice in `cellXfs` (deduplicati tramite `==`/`hashCode` di
/// [XlsxCellStyle]); font/riempimenti/formati numero personalizzati vengono
/// a loro volta dedotti/deduplicati quando si genera `styles.xml`.
class _ResolvedXf {
  const _ResolvedXf(this.fontId, this.fillId, this.numFmtId);
  final int fontId;
  final int fillId;
  final int? numFmtId;
}

class _StyleRegistry {
  _StyleRegistry() {
    _fontId(const _FontKey(false, false, false, null)); // font 0 = default
    _fills.add(null); // fill 0 = "none" (riservato)
    _fills.add(null); // fill 1 = "gray125" (riservato per convenzione Excel)
    xfIndex(const XlsxCellStyle()); // cellXfs 0 = stile di default
  }

  final List<_FontKey> _fonts = [];
  final Map<_FontKey, int> _fontIds = {};

  final List<String?> _fills = []; // indice -> colore "RRGGBB", o null per le 2 voci riservate
  final Map<String, int> _solidFillIds = {};

  final Map<int, String> _customNumFmts = {};
  final Map<String, int> _numFmtIds = {};
  int _nextCustomNumFmtId = 164;

  final List<XlsxCellStyle> _xfs = [];
  final Map<XlsxCellStyle, int> _xfIds = {};

  int xfIndex(XlsxCellStyle style) {
    final existing = _xfIds[style];
    if (existing != null) return existing;
    final id = _xfs.length;
    _xfs.add(style);
    _xfIds[style] = id;
    return id;
  }

  int _fontId(_FontKey key) {
    final existing = _fontIds[key];
    if (existing != null) return existing;
    final id = _fonts.length;
    _fonts.add(key);
    _fontIds[key] = id;
    return id;
  }

  int _fillId(String? colorHex) {
    if (colorHex == null) return 0; // riusa il fill "none" riservato
    final existing = _solidFillIds[colorHex];
    if (existing != null) return existing;
    _fills.add(colorHex);
    final id = _fills.length - 1;
    _solidFillIds[colorHex] = id;
    return id;
  }

  int? _numFmtId(String? format) {
    if (format == null) return null; // General
    switch (format) {
      case '0':
        return 1;
      case '0.00':
        return 2;
      case '#,##0':
        return 3;
      case '#,##0.00':
        return 4;
      case '0%':
        return 9;
      case '0.00%':
        return 10;
    }
    final existing = _numFmtIds[format];
    if (existing != null) return existing;
    final id = _nextCustomNumFmtId++;
    _numFmtIds[format] = id;
    _customNumFmts[id] = format;
    return id;
  }

  String buildStylesXml() {
    final buf = StringBuffer();
    buf.writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>');
    buf.writeln(
        '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">');

    // Si risolvono prima tutti gli xf (popolano font/riempimenti/numFmt), poi
    // si emette in ordine numFmts/fonts/fills/cellXfs: l'OOXML vuole
    // <numFmts> prima di <fonts>, ma gli id dei formati personalizzati si
    // scoprono proprio elaborando gli xf più sotto, quindi li calcoliamo
    // prima di scrivere qualunque sezione.
    final resolved = <_ResolvedXf>[];
    for (final style in _xfs) {
      resolved.add(_ResolvedXf(
        _fontId(_FontKey(style.bold, style.italic, style.underline, style.fontColorHex)),
        _fillId(style.fillColorHex),
        _numFmtId(style.numberFormat),
      ));
    }

    if (_customNumFmts.isNotEmpty) {
      buf.writeln('<numFmts count="${_customNumFmts.length}">');
      for (final entry in _customNumFmts.entries) {
        buf.writeln('<numFmt numFmtId="${entry.key}" formatCode="${_escapeAttr(entry.value)}"/>');
      }
      buf.writeln('</numFmts>');
    }

    buf.writeln('<fonts count="${_fonts.length}">');
    for (final f in _fonts) {
      buf.writeln('<font>');
      if (f.bold) buf.writeln('<b/>');
      if (f.italic) buf.writeln('<i/>');
      if (f.underline) buf.writeln('<u/>');
      buf.writeln('<sz val="11"/>');
      if (f.colorHex != null) buf.writeln('<color rgb="FF${f.colorHex}"/>');
      buf.writeln('<name val="Calibri"/>');
      buf.writeln('</font>');
    }
    buf.writeln('</fonts>');

    buf.writeln('<fills count="${_fills.length}">');
    for (var i = 0; i < _fills.length; i++) {
      if (i == 0) {
        buf.writeln('<fill><patternFill patternType="none"/></fill>');
      } else if (i == 1) {
        buf.writeln('<fill><patternFill patternType="gray125"/></fill>');
      } else {
        buf.writeln('<fill><patternFill patternType="solid">'
            '<fgColor rgb="FF${_fills[i]}"/><bgColor indexed="64"/>'
            '</patternFill></fill>');
      }
    }
    buf.writeln('</fills>');

    buf.writeln('<borders count="1">');
    buf.writeln('<border><left/><right/><top/><bottom/><diagonal/></border>');
    buf.writeln('</borders>');

    buf.writeln('<cellStyleXfs count="1">');
    buf.writeln('<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>');
    buf.writeln('</cellStyleXfs>');

    buf.writeln('<cellXfs count="${_xfs.length}">');
    for (var i = 0; i < _xfs.length; i++) {
      final style = _xfs[i];
      final r = resolved[i];
      final alignH = style.hAlign;
      final alignV = style.vAlign;
      final hasAlign = alignH != null || alignV != null;
      buf.write('<xf numFmtId="${r.numFmtId ?? 0}" fontId="${r.fontId}" fillId="${r.fillId}" '
          'borderId="0" xfId="0"');
      if (r.fontId != 0) buf.write(' applyFont="1"');
      if (r.fillId != 0) buf.write(' applyFill="1"');
      if (r.numFmtId != null) buf.write(' applyNumberFormat="1"');
      if (hasAlign) {
        buf.write(' applyAlignment="1"><alignment');
        if (alignH != null) buf.write(' horizontal="${_hAlignCode(alignH)}"');
        if (alignV != null) buf.write(' vertical="${_vAlignCode(alignV)}"');
        buf.writeln('/></xf>');
      } else {
        buf.writeln('/>');
      }
    }
    buf.writeln('</cellXfs>');

    buf.writeln('</styleSheet>');
    return buf.toString();
  }
}

String _hAlignCode(XlsxHAlign a) => switch (a) {
      XlsxHAlign.left => 'left',
      XlsxHAlign.center => 'center',
      XlsxHAlign.right => 'right',
    };

String _vAlignCode(XlsxVAlign a) => switch (a) {
      XlsxVAlign.top => 'top',
      XlsxVAlign.middle => 'center',
      XlsxVAlign.bottom => 'bottom',
    };
