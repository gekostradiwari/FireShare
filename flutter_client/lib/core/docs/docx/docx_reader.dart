import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../xml_ext.dart';
import 'docx_model.dart';

/// Legge un file .docx (uno zip con dentro XML OOXML) e lo porta nel nostro
/// modello [DocxDocument]. Scritto da zero: usa `archive`/`xml` solo come
/// codec di basso livello (decomprimere lo zip, interpretare la sintassi
/// XML), tutta l'interpretazione del formato Word è nostra.
///
/// Semplificazioni note (finiscono in [DocxDocument.unsupportedElements]):
/// tabelle annidate dentro altre tabelle o nelle note a piè di pagina; forme
/// "vecchio stile" (VML, `<w:pict>`) invece del DrawingML moderno; geometrie
/// di forma diverse da rettangolo/rettangolo arrotondato/ellisse/linea; note
/// di chiusura (endnote, diverse dalle note a piè di pagina).
DocxDocument readDocx(Uint8List bytes) => _DocxReader().read(bytes);

class _DocxReader {
  final Set<String> _unsupported = <String>{};
  late Archive _archive;

  DocxDocument read(Uint8List bytes) {
    try {
      _archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw DocxFormatException('Il file non è uno zip valido: $e');
    }

    final docXml = _xmlAt('word/document.xml');
    if (docXml == null) {
      throw const DocxFormatException(
          'Manca «word/document.xml»: non sembra un file .docx valido (OOXML).');
    }

    final docRels = _parseRels('word/_rels/document.xml.rels');
    final numDefs = _parseNumbering();
    final footnotes = _parseFootnotes(numDefs);

    final body = docXml.rootElement.childNamed('body');
    if (body == null) {
      throw const DocxFormatException('Il documento non ha un elemento <w:body>.');
    }

    final blocks = <DocxBlock>[];
    List<DocxBlock>? header;
    List<DocxBlock>? footer;

    for (final child in body.childElements) {
      switch (child.name.local) {
        case 'p':
          blocks.add(_paragraph(child, numDefs, docRels));
        case 'tbl':
          blocks.add(_table(child, numDefs, docRels));
        case 'sectPr':
          header ??= _headerFooter(child, docRels, numDefs, 'header');
          footer ??= _headerFooter(child, docRels, numDefs, 'footer');
        default:
          _unsupported.add(child.name.local);
      }
    }
    if (blocks.isEmpty) {
      blocks.add(DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())]));
    }
    return DocxDocument(
      blocks: blocks,
      header: header,
      footer: footer,
      footnotes: footnotes,
      unsupportedElements: _unsupported,
    );
  }

  // --- relazioni (.rels) ---------------------------------------------------------

  /// rId -> percorso risolto nello zip (es. "word/media/image1.png").
  Map<String, String> _parseRels(String relsPath) {
    final xml = _xmlAt(relsPath);
    final out = <String, String>{};
    if (xml == null) return out;
    // "word/_rels/document.xml.rels" -> "word" (cartella della parte a cui
    // il file .rels appartiene, base per risolvere i target relativi)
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

  String _relsPathFor(String partPath) {
    final dir = p.posix.dirname(partPath);
    final name = p.posix.basename(partPath);
    return p.posix.join(dir, '_rels', '$name.rels');
  }

  List<DocxBlock>? _headerFooter(
    XmlElement sectPr,
    Map<String, String> docRels,
    Map<(int, int), DocxListKind> numDefs,
    String refTag,
  ) {
    // Si considera solo il riferimento "default" (non pagina pari/dispari/prima).
    final ref =
        sectPr.childrenNamed('${refTag}Reference').where((e) => e.attrVal('type') == 'default').firstOrNull;
    final rId = ref?.attrVal('id');
    if (rId == null) return null;
    final target = docRels[rId];
    if (target == null) return null;
    final root = _xmlAt(target)?.rootElement;
    if (root == null) return null;

    final partRels = _parseRels(_relsPathFor(target));
    final blocks = <DocxBlock>[];
    for (final child in root.childElements) {
      switch (child.name.local) {
        case 'p':
          blocks.add(_paragraph(child, numDefs, partRels));
        case 'tbl':
          blocks.add(_table(child, numDefs, partRels));
      }
    }
    return blocks.isEmpty ? null : blocks;
  }

  // --- numbering.xml ---------------------------------------------------------------

  /// (numId, livello) -> tipo di elenco (puntato o numerato).
  Map<(int, int), DocxListKind> _parseNumbering() {
    final out = <(int, int), DocxListKind>{};
    final xml = _xmlAt('word/numbering.xml');
    if (xml == null) return out;

    // abstractNumId -> (livello -> numFmt)
    final abstractFmts = <int, Map<int, String>>{};
    for (final abs in xml.rootElement.childrenNamed('abstractNum')) {
      final absId = int.tryParse(abs.attrVal('abstractNumId') ?? '');
      if (absId == null) continue;
      final levels = <int, String>{};
      for (final lvl in abs.childrenNamed('lvl')) {
        final ilvl = int.tryParse(lvl.attrVal('ilvl') ?? '');
        final fmt = lvl.childNamed('numFmt')?.attrVal('val') ?? 'decimal';
        if (ilvl != null) levels[ilvl] = fmt;
      }
      abstractFmts[absId] = levels;
    }
    // numId -> abstractNumId
    for (final num in xml.rootElement.childrenNamed('num')) {
      final numId = int.tryParse(num.attrVal('numId') ?? '');
      final absId = int.tryParse(num.childNamed('abstractNumId')?.attrVal('val') ?? '');
      if (numId == null || absId == null) continue;
      final levels = abstractFmts[absId];
      if (levels == null) continue;
      for (final entry in levels.entries) {
        out[(numId, entry.key)] = entry.value == 'bullet' ? DocxListKind.bullet : DocxListKind.numbered;
      }
    }
    return out;
  }

  // --- footnotes.xml -----------------------------------------------------------------

  /// Legge `word/footnotes.xml`: ignora le note "tecniche" (separatori che
  /// Word inserisce da solo) e tiene solo quelle scritte dall'autore, con
  /// l'id originale del file come chiave.
  Map<int, List<DocxParagraph>> _parseFootnotes(Map<(int, int), DocxListKind> numDefs) {
    final out = <int, List<DocxParagraph>>{};
    final xml = _xmlAt('word/footnotes.xml');
    if (xml == null) return out;
    final footnoteRels = _parseRels('word/_rels/footnotes.xml.rels');

    for (final fn in xml.rootElement.childrenNamed('footnote')) {
      final type = fn.attrVal('type');
      if (type == 'separator' || type == 'continuationSeparator') continue; // boilerplate di Word
      final id = int.tryParse(fn.attrVal('id') ?? '');
      if (id == null) continue;
      final pElements = fn.childrenNamed('p').toList();
      final paragraphs = <DocxParagraph>[];
      for (var i = 0; i < pElements.length; i++) {
        final para = _paragraph(pElements[i], numDefs, footnoteRels);
        // il primo paragrafo inizia col numerino della nota (gestito da Word
        // stesso, non genera un run) seguito da uno spazio separatore che
        // scriviamo noi stessi: lo rimuoviamo per ritrovare il testo originale.
        if (i == 0 &&
            para.runs.isNotEmpty &&
            para.runs.first.kind == DocxRunKind.text &&
            para.runs.first.text == ' ') {
          para.runs.removeAt(0);
        }
        paragraphs.add(para);
      }
      if (paragraphs.isNotEmpty) out[id] = paragraphs;
    }
    return out;
  }

  // --- tabelle -----------------------------------------------------------------------

  DocxTable _table(XmlElement tbl, Map<(int, int), DocxListKind> numDefs, Map<String, String> imageRels) {
    final columnWidthsPx = <double>[];
    final grid = tbl.childNamed('tblGrid');
    if (grid != null) {
      for (final col in grid.childrenNamed('gridCol')) {
        final dxa = int.tryParse(col.attrVal('w') ?? '');
        columnWidthsPx.add(dxa == null ? 0 : _dxaToPx(dxa));
      }
    }

    final rows = <DocxTableRow>[];
    // colonna (indice "effettivo", somma dei gridSpan) -> cella che sta
    // ancora crescendo verticalmente grazie a un <w:vMerge w:val="restart"/>.
    final verticalMerges = <int, DocxTableCell>{};

    for (final tr in tbl.childrenNamed('tr')) {
      final outCells = <DocxTableCell>[];
      var colIndex = 0;
      for (final tc in tr.childrenNamed('tc')) {
        final tcPr = tc.childNamed('tcPr');
        final gridSpan = int.tryParse(tcPr?.childNamed('gridSpan')?.attrVal('val') ?? '') ?? 1;
        final vMergeEl = tcPr?.childNamed('vMerge');
        final isContinuation = vMergeEl != null && vMergeEl.attrVal('val') != 'restart';

        if (isContinuation) {
          // questa cella è "coperta" da una fusione verticale iniziata in una
          // riga precedente: non diventa una cella separata nel modello.
          verticalMerges[colIndex]?.rowSpan += 1;
          colIndex += gridSpan;
          continue;
        }

        final paragraphs = <DocxParagraph>[];
        for (final child in tc.childElements) {
          switch (child.name.local) {
            case 'p':
              paragraphs.add(_paragraph(child, numDefs, imageRels));
            case 'tbl':
              _unsupported.add('tbl'); // tabella annidata: non supportata
            case 'tcPr':
              break;
          }
        }
        final cell = DocxTableCell(
          paragraphs: paragraphs.isEmpty ? null : paragraphs,
          colSpan: gridSpan,
        );
        outCells.add(cell);
        if (vMergeEl != null) {
          verticalMerges[colIndex] = cell; // "restart": potrà crescere nelle righe dopo
        } else {
          verticalMerges.remove(colIndex);
        }
        colIndex += gridSpan;
      }
      rows.add(DocxTableRow(cells: outCells));
    }

    return DocxTable(rows: rows, columnWidthsPx: columnWidthsPx);
  }

  double _dxaToPx(int dxa) => dxa / 20 * (96 / 72);

  // --- paragrafi e run -------------------------------------------------------------

  DocxParagraph _paragraph(
    XmlElement p,
    Map<(int, int), DocxListKind> numDefs,
    Map<String, String> imageRels,
  ) {
    var align = DocxAlign.left;
    DocxListInfo? list;
    final pPr = p.childNamed('pPr');
    if (pPr != null) {
      align = _parseAlign(pPr.childNamed('jc')?.attrVal('val'));
      final numPr = pPr.childNamed('numPr');
      if (numPr != null) {
        final numId = int.tryParse(numPr.childNamed('numId')?.attrVal('val') ?? '');
        final ilvl = int.tryParse(numPr.childNamed('ilvl')?.attrVal('val') ?? '') ?? 0;
        final kind = numId == null ? null : numDefs[(numId, ilvl)];
        list = DocxListInfo(kind: kind ?? DocxListKind.bullet, level: ilvl);
      }
    }

    final runs = <DocxRun>[];
    void collect(XmlElement container) {
      for (final child in container.childElements) {
        switch (child.name.local) {
          case 'r':
            runs.addAll(_run(child, numDefs, imageRels));
          case 'hyperlink':
            // appiattito: si mantiene il testo visibile, si perde il link
            // (limite noto, non segnalato come "unsupported": il testo resta
            // comunque leggibile e modificabile)
            collect(child);
          case 'bookmarkStart':
          case 'bookmarkEnd':
          case 'proofErr':
          case 'pPr':
            break; // innocui: nessuna perdita di contenuto visibile
          default:
            _unsupported.add(child.name.local);
        }
      }
    }

    collect(p);
    return DocxParagraph(runs: runs, align: align, list: list);
  }

  List<DocxRun> _run(
    XmlElement r,
    Map<(int, int), DocxListKind> numDefs,
    Map<String, String> imageRels,
  ) {
    final rPr = r.childNamed('rPr');
    final szRaw = rPr?.childNamed('sz')?.attrVal('val');
    final szInt = szRaw == null ? null : int.tryParse(szRaw);
    final colorRaw = rPr?.childNamed('color')?.attrVal('val');
    final underlineVal = rPr?.childNamed('u')?.attrVal('val');

    final style = DocxRunStyle(
      bold: rPr?.childNamed('b') != null,
      italic: rPr?.childNamed('i') != null,
      underline: rPr?.childNamed('u') != null && underlineVal != 'none',
      strike: rPr?.childNamed('strike') != null,
      sizePt: szInt == null ? null : szInt / 2,
      colorHex: (colorRaw == null || colorRaw.toLowerCase() == 'auto') ? null : colorRaw,
    );

    final out = <DocxRun>[];
    for (final child in r.childElements) {
      switch (child.name.local) {
        case 't':
          out.add(DocxRun.text(child.innerText, style));
        case 'br':
        case 'cr':
          out.add(DocxRun.lineBreak(style));
        case 'tab':
          out.add(DocxRun.text('\t', style));
        case 'drawing':
          final run = _graphicRun(child, imageRels, numDefs, style);
          if (run != null) {
            out.add(run);
          } else {
            _unsupported.add('drawing'); // es. grafico o oggetto non riconosciuto
          }
        case 'footnoteReference':
          final id = int.tryParse(child.attrVal('id') ?? '');
          if (id != null) {
            out.add(DocxRun.footnoteRef(id, style));
          }
        case 'footnoteRef':
          break; // il numerino dentro la nota stessa: lo ridisegna Word da solo
        case 'rPr':
          break;
        default:
          // es. "object" (OLE incorporato), "endnoteReference"…
          _unsupported.add(child.name.local);
      }
    }
    return out;
  }

  /// Un `<w:drawing>` può contenere, a seconda dei casi, un'immagine, una
  /// casella di testo o una forma: li distingue cercando prima il contenuto
  /// testuale della casella, poi l'immagine incorporata, poi la geometria
  /// della forma (in quest'ordine, perché anche un'immagine ha una sua
  /// `<a:prstGeom prst="rect">` di cornice, che va quindi controllata per
  /// ultima).
  DocxRun? _graphicRun(
    XmlElement drawing,
    Map<String, String> imageRels,
    Map<(int, int), DocxListKind> numDefs,
    DocxRunStyle style,
  ) {
    final extent = drawing.findDescendant('extent');
    final cx = int.tryParse(extent?.attrVal('cx') ?? '') ?? 0;
    final cy = int.tryParse(extent?.attrVal('cy') ?? '') ?? 0;
    const emuPerPx = 9525;
    final widthPx = cx > 0 ? cx / emuPerPx : 100.0;
    final heightPx = cy > 0 ? cy / emuPerPx : 100.0;

    final txbx = drawing.findDescendant('txbxContent');
    if (txbx != null) {
      final paragraphs = <DocxParagraph>[];
      for (final child in txbx.childElements) {
        if (child.name.local == 'p') paragraphs.add(_paragraph(child, numDefs, imageRels));
      }
      if (paragraphs.isEmpty) {
        paragraphs.add(DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())]));
      }
      return DocxRun.textBox(
        DocxTextBoxData(paragraphs: paragraphs, widthPx: widthPx, heightPx: heightPx),
        style,
      );
    }

    final blip = drawing.findDescendant('blip');
    if (blip != null) {
      final rId = blip.attrVal('embed');
      final target = rId == null ? null : imageRels[rId];
      final bytes = target == null ? null : _bytesAt(target);
      if (bytes == null) return null;
      final ext = p.extension(target!).replaceFirst('.', '').toLowerCase();
      return DocxRun.image(
        DocxImageData(
          bytes: Uint8List.fromList(bytes),
          widthPx: widthPx,
          heightPx: heightPx,
          extension: ext.isEmpty ? 'png' : ext,
        ),
        style,
      );
    }

    final prstGeom = drawing.findDescendant('prstGeom');
    if (prstGeom != null) {
      final preset = _shapePreset(prstGeom.attrVal('prst'));
      if (preset == null) return null; // geometria non fra le 4 supportate

      String? fillHex;
      String? lineHex;
      final spPr = drawing.findDescendant('spPr');
      if (spPr != null) {
        // riempimento: <a:solidFill> figlio diretto di spPr (non dentro <a:ln>,
        // che invece è il bordo).
        fillHex = spPr.childNamed('solidFill')?.childNamed('srgbClr')?.attrVal('val');
        lineHex = spPr.childNamed('ln')?.childNamed('solidFill')?.childNamed('srgbClr')?.attrVal('val');
      }
      return DocxRun.shape(
        DocxShapeData(preset: preset, widthPx: widthPx, heightPx: heightPx, fillHex: fillHex, lineHex: lineHex),
        style,
      );
    }

    return null; // es. grafico, diagramma SmartArt, oggetto incorporato…
  }

  DocxShapePreset? _shapePreset(String? prst) => switch (prst) {
        'rect' => DocxShapePreset.rectangle,
        'roundRect' => DocxShapePreset.roundedRectangle,
        'ellipse' => DocxShapePreset.ellipse,
        'line' || 'straightConnector1' => DocxShapePreset.line,
        _ => null,
      };

  DocxAlign _parseAlign(String? val) => switch (val) {
        'center' => DocxAlign.center,
        'right' || 'end' => DocxAlign.right,
        'both' || 'distribute' => DocxAlign.justify,
        _ => DocxAlign.left,
      };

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
