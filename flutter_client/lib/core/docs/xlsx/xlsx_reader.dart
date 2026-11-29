import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../xml_ext.dart';
import 'xlsx_model.dart';

/// Legge un file .xlsx (uno zip con dentro XML OOXML) nel nostro modello
/// [XlsxWorkbook]. Scritto da zero: `archive`/`xml` sono solo codec di
/// basso livello (decomprimere lo zip, interpretare la sintassi XML), tutta
/// l'interpretazione del formato Excel è nostra.
///
/// Semplificazioni note: le formule con riferimento a un altro foglio (es.
/// "Foglio2!A1") vengono lette per intero (testo + ultimo valore calcolato)
/// ma il nostro motore non le ricalcola (vedi xlsx_formula.dart); i formati
/// numero non built-in/non elencati in `<numFmts>` vengono ignorati (nessun
/// formato particolare, il valore resta comunque leggibile); niente
/// convalida dati, formattazione condizionale, grafici, immagini, commenti
/// o tabelle strutturate (Excel "Table"/ListObject); colori "theme" (invece
/// che RGB letterali) non vengono letti.
XlsxWorkbook readXlsx(Uint8List bytes) => _XlsxReader().read(bytes);

class _FontInfo {
  const _FontInfo({
    required this.bold,
    required this.italic,
    required this.underline,
    this.colorHex,
  });
  final bool bold;
  final bool italic;
  final bool underline;
  final String? colorHex;
}

class _XlsxReader {
  late Archive _archive;

  XlsxWorkbook read(Uint8List bytes) {
    try {
      _archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw XlsxFormatException('Il file non è uno zip valido: $e');
    }

    final workbookXml = _xmlAt('xl/workbook.xml');
    if (workbookXml == null) {
      throw const XlsxFormatException(
          'Manca «xl/workbook.xml»: non sembra un file .xlsx valido (OOXML).');
    }

    final workbookRels = _parseRels('xl/_rels/workbook.xml.rels');
    final sharedStrings = _parseSharedStrings();
    final styles = _parseStyles();

    final sheetsEl = workbookXml.rootElement.childNamed('sheets');
    final sheets = <XlsxSheet>[];
    if (sheetsEl != null) {
      for (final sheetEl in sheetsEl.childrenNamed('sheet')) {
        final name = sheetEl.attrVal('name') ?? 'Foglio${sheets.length + 1}';
        final rId = sheetEl.attrVal('id'); // "r:id"
        final target = rId == null ? null : workbookRels[rId];
        final sheet = XlsxSheet(name);
        if (target != null) {
          _readWorksheetInto(sheet, target, sharedStrings, styles);
        }
        sheets.add(sheet);
      }
    }
    if (sheets.isEmpty) {
      sheets.add(XlsxSheet('Foglio1'));
    }

    return XlsxWorkbook(sheets: sheets);
  }

  // --- xl/worksheets/sheetN.xml ----------------------------------------------------

  void _readWorksheetInto(
    XlsxSheet sheet,
    String target,
    List<String> sharedStrings,
    List<XlsxCellStyle> styles,
  ) {
    final xml = _xmlAt(target);
    if (xml == null) return;
    final root = xml.rootElement;

    final colsEl = root.childNamed('cols');
    if (colsEl != null) {
      for (final col in colsEl.childrenNamed('col')) {
        final min = int.tryParse(col.attrVal('min') ?? '');
        final max = int.tryParse(col.attrVal('max') ?? '');
        final width = double.tryParse(col.attrVal('width') ?? '');
        if (min == null || max == null || width == null) continue;
        for (var c = min; c <= max; c++) {
          sheet.columnWidths[c - 1] = width;
        }
      }
    }

    final sheetData = root.childNamed('sheetData');
    if (sheetData != null) {
      for (final rowEl in sheetData.childrenNamed('row')) {
        final rIdx = int.tryParse(rowEl.attrVal('r') ?? '');
        final ht = double.tryParse(rowEl.attrVal('ht') ?? '');
        if (rIdx != null && ht != null) {
          sheet.rowHeights[rIdx - 1] = ht;
        }
        for (final cEl in rowEl.childrenNamed('c')) {
          final ref = cEl.attrVal('r');
          final pos = ref == null ? null : XlsxRef.parseCellRef(ref);
          // Se manca/non si capisce il riferimento si salta la cella: meglio
          // perdere una cella isolata che disallineare l'intera riga.
          if (pos == null) continue;
          sheet.setCell(pos.$1, pos.$2, _parseCell(cEl, sharedStrings, styles));
        }
      }
    }

    final mergesEl = root.childNamed('mergeCells');
    if (mergesEl != null) {
      for (final m in mergesEl.childrenNamed('mergeCell')) {
        final ref = m.attrVal('ref');
        final range = ref == null ? null : XlsxRef.parseRange(ref);
        if (range != null) {
          sheet.merges.add(XlsxMergedRange(
            startRow: range.$1,
            startCol: range.$2,
            endRow: range.$3,
            endCol: range.$4,
          ));
        }
      }
    }
  }

  XlsxCell _parseCell(XmlElement cEl, List<String> sharedStrings, List<XlsxCellStyle> styles) {
    final t = cEl.attrVal('t');
    final sIdx = int.tryParse(cEl.attrVal('s') ?? '');
    final style =
        (sIdx != null && sIdx >= 0 && sIdx < styles.length) ? styles[sIdx] : const XlsxCellStyle();

    final fEl = cEl.childNamed('f');
    final vEl = cEl.childNamed('v');
    final vText = vEl?.innerText;

    if (fEl != null) {
      final formulaText = fEl.innerText;
      Object? cached;
      if (vText != null && vText.isNotEmpty) {
        if (t == 'str') {
          cached = vText;
        } else if (t == 'b') {
          cached = vText == '1' || vText.toLowerCase() == 'true';
        } else if (t == 'e') {
          cached = vText;
        } else {
          cached = double.tryParse(vText);
        }
      }
      return XlsxCell.formulaCell(formulaText, cachedValue: cached, style: style);
    }

    if (t == 'inlineStr') {
      final isEl = cEl.childNamed('is');
      return XlsxCell.text(isEl == null ? '' : _richTextOf(isEl), style: style);
    }

    if (t == 's') {
      final idx = vText == null ? null : int.tryParse(vText);
      final text = (idx != null && idx >= 0 && idx < sharedStrings.length) ? sharedStrings[idx] : '';
      return XlsxCell.text(text, style: style);
    }

    if (t == 'str') {
      return XlsxCell.text(vText ?? '', style: style);
    }

    if (t == 'b') {
      return XlsxCell.boolean(vText == '1' || vText?.toLowerCase() == 'true', style: style);
    }

    if (t == 'e') {
      return XlsxCell.error(vText ?? '#ERRORE!', style: style);
    }

    if (vText == null || vText.isEmpty) {
      return XlsxCell.empty(style: style);
    }
    final n = double.tryParse(vText);
    if (n == null) {
      // valore non numerico inatteso: meglio tenerlo come testo che perderlo
      return XlsxCell.text(vText, style: style);
    }
    return XlsxCell.number(n, style: style);
  }

  // --- xl/sharedStrings.xml ---------------------------------------------------------

  List<String> _parseSharedStrings() {
    final xml = _xmlAt('xl/sharedStrings.xml');
    if (xml == null) return [];
    return [for (final si in xml.rootElement.childrenNamed('si')) _richTextOf(si)];
  }

  /// Testo di un `<si>` (stringa condivisa) o `<is>` (stringa inline): può
  /// essere un `<t>` diretto oppure più "run" `<r><t>...</t></r>` (testo
  /// condiviso con formattazione mista, di cui qui teniamo solo il testo).
  String _richTextOf(XmlElement si) {
    final direct = si.childNamed('t');
    if (direct != null) return direct.innerText;
    final buf = StringBuffer();
    for (final r in si.childrenNamed('r')) {
      final t = r.childNamed('t');
      if (t != null) buf.write(t.innerText);
    }
    return buf.toString();
  }

  // --- xl/styles.xml ------------------------------------------------------------------

  List<XlsxCellStyle> _parseStyles() {
    final xml = _xmlAt('xl/styles.xml');
    if (xml == null) return [const XlsxCellStyle()];
    final root = xml.rootElement;

    final customFormats = <int, String>{};
    final numFmtsEl = root.childNamed('numFmts');
    if (numFmtsEl != null) {
      for (final nf in numFmtsEl.childrenNamed('numFmt')) {
        final id = int.tryParse(nf.attrVal('numFmtId') ?? '');
        final code = nf.attrVal('formatCode');
        if (id != null && code != null) customFormats[id] = code;
      }
    }

    final fonts = <_FontInfo>[];
    final fontsEl = root.childNamed('fonts');
    if (fontsEl != null) {
      for (final f in fontsEl.childrenNamed('font')) {
        fonts.add(_FontInfo(
          bold: f.childNamed('b') != null,
          italic: f.childNamed('i') != null,
          underline: f.childNamed('u') != null,
          colorHex: _hexFromColorEl(f.childNamed('color')),
        ));
      }
    }
    if (fonts.isEmpty) {
      fonts.add(const _FontInfo(bold: false, italic: false, underline: false));
    }

    final fills = <String?>[];
    final fillsEl = root.childNamed('fills');
    if (fillsEl != null) {
      for (final fill in fillsEl.childrenNamed('fill')) {
        final pattern = fill.childNamed('patternFill');
        if (pattern?.attrVal('patternType') == 'solid') {
          fills.add(_hexFromColorEl(pattern!.childNamed('fgColor')));
        } else {
          fills.add(null);
        }
      }
    }
    if (fills.isEmpty) {
      fills.addAll(const [null, null]);
    }

    final styles = <XlsxCellStyle>[];
    final cellXfsEl = root.childNamed('cellXfs');
    if (cellXfsEl != null) {
      for (final xf in cellXfsEl.childrenNamed('xf')) {
        final fontId = int.tryParse(xf.attrVal('fontId') ?? '') ?? 0;
        final fillId = int.tryParse(xf.attrVal('fillId') ?? '') ?? 0;
        final numFmtId = int.tryParse(xf.attrVal('numFmtId') ?? '');
        final font = (fontId >= 0 && fontId < fonts.length) ? fonts[fontId] : fonts[0];
        final fillColor = (fillId >= 0 && fillId < fills.length) ? fills[fillId] : null;
        final alignEl = xf.childNamed('alignment');
        styles.add(XlsxCellStyle(
          bold: font.bold,
          italic: font.italic,
          underline: font.underline,
          fontColorHex: font.colorHex,
          fillColorHex: fillColor,
          hAlign: _parseHAlign(alignEl?.attrVal('horizontal')),
          vAlign: _parseVAlign(alignEl?.attrVal('vertical')),
          numberFormat: _resolveNumFmt(numFmtId, customFormats),
        ));
      }
    }
    if (styles.isEmpty) styles.add(const XlsxCellStyle());
    return styles;
  }

  String? _resolveNumFmt(int? id, Map<int, String> customFormats) {
    if (id == null || id == 0) return null; // General
    switch (id) {
      case 1:
        return '0';
      case 2:
        return '0.00';
      case 3:
        return '#,##0';
      case 4:
        return '#,##0.00';
      case 9:
        return '0%';
      case 10:
        return '0.00%';
    }
    return customFormats[id];
  }

  String? _hexFromColorEl(XmlElement? colorEl) {
    if (colorEl == null) return null;
    final rgb = colorEl.attrVal('rgb');
    if (rgb == null) return null; // "theme"/"indexed": non gestiti
    if (rgb.length == 8) return rgb.substring(2).toUpperCase();
    if (rgb.length == 6) return rgb.toUpperCase();
    return null;
  }

  XlsxHAlign? _parseHAlign(String? v) => switch (v) {
        'left' => XlsxHAlign.left,
        'center' => XlsxHAlign.center,
        'right' => XlsxHAlign.right,
        _ => null,
      };

  XlsxVAlign? _parseVAlign(String? v) => switch (v) {
        'top' => XlsxVAlign.top,
        'center' => XlsxVAlign.middle,
        'bottom' => XlsxVAlign.bottom,
        _ => null,
      };

  // --- relazioni (.rels) ---------------------------------------------------------

  /// rId -> percorso risolto nello zip (es. "xl/worksheets/sheet1.xml").
  Map<String, String> _parseRels(String relsPath) {
    final xml = _xmlAt(relsPath);
    final out = <String, String>{};
    if (xml == null) return out;
    final partPath = relsPath.replaceFirst('_rels/', '').replaceFirst(RegExp(r'\.rels$'), '');
    final baseDir = p.posix.dirname(partPath);
    for (final rel in xml.rootElement.childrenNamed('Relationship')) {
      final id = rel.attrVal('Id');
      final target = rel.attrVal('Target');
      if (id == null || target == null) continue;
      out[id] = target.startsWith('/')
          ? target.substring(1)
          : p.posix.normalize(p.posix.join(baseDir, target));
    }
    return out;
  }

  // --- utilità sullo zip -----------------------------------------------------------

  XmlDocument? _xmlAt(String path) {
    final bytes = _bytesAt(path);
    if (bytes == null) return null;
    try {
      return XmlDocument.parse(utf8.decode(bytes, allowMalformed: true));
    } catch (_) {
      return null;
    }
  }

  List<int>? _bytesAt(String path) {
    final file = _archive.files.where((f) => f.name == path).firstOrNull;
    final content = file?.content;
    return content is List<int> ? content : null;
  }
}
