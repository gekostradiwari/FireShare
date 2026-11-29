import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'docx_model.dart';

/// Scrive un [DocxDocument] come file .docx (zip + XML OOXML), generato da
/// zero da noi: non è un "patch" del file originale, ma un pacchetto nuovo e
/// minimale che Word/LibreOffice/Google Docs possono aprire. Per questo, il
/// contenuto non coperto dal nostro modello (vedi
/// [DocxDocument.unsupportedElements]) non torna nel file risalvato: l'editor
/// deve avvisare prima di sovrascrivere un documento con
/// [DocxDocument.hasUnsupportedContent] a true.
///
/// Elenchi: per restare semplice, ogni elenco puntato usa un'unica
/// definizione di numerazione condivisa (numId 1) e ogni elenco numerato
/// un'altra (numId 2); Word calcola da solo la numerazione progressiva dei
/// paragrafi consecutivi con lo stesso numId+livello. Limite noto: due
/// elenchi numerati separati nello stesso documento continueranno a
/// contare l'uno di seguito all'altro invece di ripartire da 1.
///
/// Note a piè di pagina: gli id vengono sempre riassegnati in sequenza (1,
/// 2, 3…) scrivendo il file, indipendentemente da come erano numerate in
/// origine. Caselle di testo e forme: inserite in linea col testo, non come
/// oggetti fluttuanti (si perde l'eventuale posizionamento libero/testo che
/// scorre attorno, se il documento di partenza lo usava).
Uint8List writeDocx(DocxDocument doc) => _DocxWriter().write(doc);

const _wNs = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"';
const _rNs = 'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"';
const _wpNs = 'xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"';
const _aNs = 'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"';
const _picNs = 'xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"';
const _wpsNs = 'xmlns:wps="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingShape"';
const _allNs = '$_wNs $_rNs $_wpNs $_aNs $_picNs $_wpsNs';

class _ImageReg {
  _ImageReg({required this.id, required this.rId, required this.fileName, required this.data});
  final int id;
  final String rId;
  final String fileName;
  final DocxImageData data;
}

/// Raccoglie le immagini incontrate scrivendo una parte (corpo, intestazione,
/// piè di pagina o note) e assegna id univoci (anche a forme/caselle di
/// testo, che non vanno in `word/media/` ma condividono comunque lo stesso
/// contatore per restare univoci all'interno della parte): i nomi dei file
/// vanno tenuti unici in tutto `word/media/` tramite [_counter], condiviso
/// fra tutte le parti.
class _ImageRegistry {
  _ImageRegistry(this._counter);
  final List<int> _counter; // condiviso fra le parti: _counter[0] è il contatore
  final List<_ImageReg> items = [];

  String register(DocxImageData data) {
    final n = nextObjectId();
    final rId = 'rIdImg$n';
    final fileName = 'image$n.${data.extension}';
    items.add(_ImageReg(id: n, rId: rId, fileName: fileName, data: data));
    return rId;
  }

  /// Un id univoco nella parte corrente per `wp:docPr`, senza registrare
  /// un'immagine (usato da forme e caselle di testo).
  int nextObjectId() {
    _counter[0]++;
    return _counter[0];
  }
}

/// Riassegna gli id delle note a piè di pagina in sequenza (1, 2, 3…),
/// indipendentemente da come erano numerate nel file di provenienza: così
/// un documento riaperto e modificato più volte non accumula id "bucati" o
/// duplicati.
class _FootnoteIds {
  _FootnoteIds(Map<int, List<DocxParagraph>> footnotes) {
    var next = 1;
    for (final oldId in footnotes.keys) {
      _map[oldId] = next++;
    }
  }
  final Map<int, int> _map = {};
  int resolve(int oldId) => _map[oldId] ?? oldId;
}

/// Tiene traccia, colonna per colonna, di una fusione verticale di celle
/// (`vMerge`) ancora da "continuare" nelle righe successive di una tabella.
class _MergeTracker {
  _MergeTracker(this.remaining, this.colSpan);
  int remaining;
  final int colSpan;
}

class _DocxWriter {
  Uint8List write(DocxDocument doc) {
    final archive = Archive();
    void addFile(String name, List<int> bytes) {
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    void addXml(String name, String content) => addFile(name, utf8.encode(content));

    final sharedCounter = [0];
    final bodyImages = _ImageRegistry(sharedCounter);
    final headerImages = _ImageRegistry(sharedCounter);
    final footerImages = _ImageRegistry(sharedCounter);
    final footnoteImages = _ImageRegistry(sharedCounter);
    final footnoteIds = _FootnoteIds(doc.footnotes);

    final bodyXml = _blocksXml(doc.blocks, bodyImages, footnoteIds);
    final headerBlocks = doc.header;
    final footerBlocks = doc.footer;
    final headerXml = headerBlocks == null ? null : _blocksXml(headerBlocks, headerImages, footnoteIds);
    final footerXml = footerBlocks == null ? null : _blocksXml(footerBlocks, footerImages, footnoteIds);
    final hasFootnotes = doc.footnotes.isNotEmpty;
    final footnotesXml = hasFootnotes ? _footnotesXml(doc.footnotes, footnoteIds, footnoteImages) : null;

    // --- relazioni di word/document.xml.rels (sempre: stili + numerazione) ---
    final docRels = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..writeln('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">')
      ..writeln('<Relationship Id="rId1" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" '
          'Target="styles.xml"/>')
      ..writeln('<Relationship Id="rIdNum" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" '
          'Target="numbering.xml"/>');
    for (final img in bodyImages.items) {
      docRels.writeln('<Relationship Id="${img.rId}" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" '
          'Target="media/${img.fileName}"/>');
    }
    String? headerRId;
    if (headerXml != null) {
      headerRId = 'rIdHeader';
      docRels.writeln('<Relationship Id="$headerRId" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/header" '
          'Target="header1.xml"/>');
    }
    String? footerRId;
    if (footerXml != null) {
      footerRId = 'rIdFooter';
      docRels.writeln('<Relationship Id="$footerRId" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" '
          'Target="footer1.xml"/>');
    }
    if (hasFootnotes) {
      docRels.writeln('<Relationship Id="rIdFootnotes" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footnotes" '
          'Target="footnotes.xml"/>');
    }
    docRels.writeln('</Relationships>');

    // --- documento principale ---
    addXml('word/document.xml', _documentXml(bodyXml, headerRId, footerRId));
    addXml('word/_rels/document.xml.rels', docRels.toString());
    addXml('word/styles.xml', _stylesXml);
    addXml('word/numbering.xml', _numberingXml);
    for (final img in bodyImages.items) {
      addFile('word/media/${img.fileName}', img.data.bytes);
    }

    if (headerXml != null) {
      addXml('word/header1.xml', _partXml('hdr', headerXml));
      if (headerImages.items.isNotEmpty) {
        addXml('word/_rels/header1.xml.rels', _imageOnlyRels(headerImages.items));
        for (final img in headerImages.items) {
          addFile('word/media/${img.fileName}', img.data.bytes);
        }
      }
    }
    if (footerXml != null) {
      addXml('word/footer1.xml', _partXml('ftr', footerXml));
      if (footerImages.items.isNotEmpty) {
        addXml('word/_rels/footer1.xml.rels', _imageOnlyRels(footerImages.items));
        for (final img in footerImages.items) {
          addFile('word/media/${img.fileName}', img.data.bytes);
        }
      }
    }
    if (footnotesXml != null) {
      addXml('word/footnotes.xml', footnotesXml);
      if (footnoteImages.items.isNotEmpty) {
        addXml('word/_rels/footnotes.xml.rels', _imageOnlyRels(footnoteImages.items));
        for (final img in footnoteImages.items) {
          addFile('word/media/${img.fileName}', img.data.bytes);
        }
      }
    }

    final now = DateTime.now().toUtc().toIso8601String();
    addXml('docProps/core.xml', _coreXml(now));
    addXml('docProps/app.xml', _appXml);

    final allExtensions = <String>{
      ...bodyImages.items.map((e) => e.data.extension),
      ...headerImages.items.map((e) => e.data.extension),
      ...footerImages.items.map((e) => e.data.extension),
      ...footnoteImages.items.map((e) => e.data.extension),
    };
    addXml('[Content_Types].xml', _contentTypesXml(
      hasHeader: headerXml != null,
      hasFooter: footerXml != null,
      hasFootnotes: hasFootnotes,
      imageExtensions: allExtensions,
    ));
    addXml('_rels/.rels', _rootRelsXml);

    final zipped = ZipEncoder().encode(archive);
    if (zipped == null) {
      throw const DocxFormatException('Impossibile creare lo zip del documento.');
    }
    return Uint8List.fromList(zipped);
  }

  String _imageOnlyRels(List<_ImageReg> images) {
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..writeln('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">');
    for (final img in images) {
      buf.writeln('<Relationship Id="${img.rId}" '
          'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" '
          'Target="media/${img.fileName}"/>');
    }
    buf.writeln('</Relationships>');
    return buf.toString();
  }

  String _documentXml(String bodyXml, String? headerRId, String? footerRId) {
    final refs = StringBuffer();
    if (headerRId != null) refs.write('<w:headerReference w:type="default" r:id="$headerRId"/>');
    if (footerRId != null) refs.write('<w:footerReference w:type="default" r:id="$footerRId"/>');
    return '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document $_allNs>'
        '<w:body>'
        '$bodyXml'
        '<w:sectPr>'
        '$refs'
        '<w:pgSz w:w="11906" w:h="16838"/>'
        '<w:pgMar w:top="1417" w:right="1417" w:bottom="1417" w:left="1417" '
        'w:header="708" w:footer="708" w:gutter="0"/>'
        '</w:sectPr>'
        '</w:body>'
        '</w:document>';
  }

  String _partXml(String rootTag, String blocksXml) =>
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<w:$rootTag $_allNs>$blocksXml</w:$rootTag>';

  // --- blocchi: paragrafi e tabelle --------------------------------------------------

  String _blocksXml(List<DocxBlock> blocks, _ImageRegistry images, _FootnoteIds ids) {
    final buf = StringBuffer();
    for (final b in blocks) {
      if (b is DocxTable) {
        buf.write(_tableXml(b, images, ids));
      } else if (b is DocxParagraph) {
        buf.write(_paragraphXml(b, images, ids));
      }
    }
    return buf.toString();
  }

  static const _tblPr = '<w:tblPr>'
      '<w:tblBorders>'
      '<w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '<w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '<w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '<w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '<w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '<w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/>'
      '</w:tblBorders>'
      '</w:tblPr>';

  String _tableXml(DocxTable table, _ImageRegistry images, _FootnoteIds ids) {
    final buf = StringBuffer('<w:tbl>')..write(_tblPr);
    if (table.columnWidthsPx.isNotEmpty) {
      buf.write('<w:tblGrid>');
      for (final w in table.columnWidthsPx) {
        buf.write('<w:gridCol w:w="${_pxToDxa(w)}"/>');
      }
      buf.write('</w:tblGrid>');
    }

    // colonna -> fusione verticale ancora da "continuare" nelle righe dopo.
    final active = <int, _MergeTracker>{};
    for (final row in table.rows) {
      buf.write('<w:tr>');
      var colIndex = 0;
      var cellIdx = 0;
      while (cellIdx < row.cells.length || active.containsKey(colIndex)) {
        final tracker = active[colIndex];
        if (tracker != null) {
          buf.write('<w:tc><w:tcPr>'
              '${tracker.colSpan > 1 ? '<w:gridSpan w:val="${tracker.colSpan}"/>' : ''}'
              '<w:vMerge/></w:tcPr><w:p/></w:tc>');
          tracker.remaining--;
          if (tracker.remaining <= 0) active.remove(colIndex);
          colIndex += tracker.colSpan;
          continue;
        }
        if (cellIdx >= row.cells.length) break;
        final cell = row.cells[cellIdx++];
        final needsPr = cell.colSpan > 1 || cell.rowSpan > 1;
        buf.write('<w:tc>');
        if (needsPr) {
          buf.write('<w:tcPr>');
          if (cell.colSpan > 1) buf.write('<w:gridSpan w:val="${cell.colSpan}"/>');
          if (cell.rowSpan > 1) buf.write('<w:vMerge w:val="restart"/>');
          buf.write('</w:tcPr>');
        }
        for (final para in cell.paragraphs) {
          buf.write(_paragraphXml(para, images, ids));
        }
        buf.write('</w:tc>');
        if (cell.rowSpan > 1) {
          active[colIndex] = _MergeTracker(cell.rowSpan - 1, cell.colSpan);
        }
        colIndex += cell.colSpan;
      }
      buf.write('</w:tr>');
    }
    buf.write('</w:tbl>');
    return buf.toString();
  }

  // --- note a piè di pagina -----------------------------------------------------------

  static const _footnoteSeparator = '<w:footnote w:type="separator" w:id="-1">'
      '<w:p><w:r><w:separator/></w:r></w:p></w:footnote>';
  static const _footnoteContinuationSeparator = '<w:footnote w:type="continuationSeparator" w:id="0">'
      '<w:p><w:r><w:continuationSeparator/></w:r></w:p></w:footnote>';

  String _footnotesXml(Map<int, List<DocxParagraph>> footnotes, _FootnoteIds ids, _ImageRegistry images) {
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..writeln('<w:footnotes $_allNs>')
      ..writeln(_footnoteSeparator)
      ..writeln(_footnoteContinuationSeparator);
    for (final entry in footnotes.entries) {
      final newId = ids.resolve(entry.key);
      buf.write('<w:footnote w:id="$newId">');
      final paras = entry.value;
      for (var i = 0; i < paras.length; i++) {
        final leading = i == 0
            ? '<w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr><w:footnoteRef/></w:r>'
                '<w:r><w:t xml:space="preserve"> </w:t></w:r>'
            : null;
        buf.write(_paragraphXml(paras[i], images, ids, leadingRunXml: leading));
      }
      buf.writeln('</w:footnote>');
    }
    buf.writeln('</w:footnotes>');
    return buf.toString();
  }

  // --- paragrafi e run -----------------------------------------------------------------

  String _paragraphXml(DocxParagraph p, _ImageRegistry images, _FootnoteIds ids, {String? leadingRunXml}) {
    final buf = StringBuffer('<w:p>');
    final list = p.list;
    final hasAlign = p.align != DocxAlign.left;
    if (list != null || hasAlign) {
      buf.write('<w:pPr>');
      if (list != null) {
        final numId = list.kind == DocxListKind.bullet ? 1 : 2;
        buf.write('<w:numPr><w:ilvl w:val="${list.level}"/><w:numId w:val="$numId"/></w:numPr>');
      }
      if (hasAlign) buf.write('<w:jc w:val="${_alignVal(p.align)}"/>');
      buf.write('</w:pPr>');
    }
    if (leadingRunXml != null) buf.write(leadingRunXml);
    if (p.runs.isEmpty && leadingRunXml == null) {
      buf.write('<w:r><w:t xml:space="preserve"></w:t></w:r>');
    }
    for (final r in p.runs) {
      buf.write(_runXml(r, images, ids));
    }
    buf.write('</w:p>');
    return buf.toString();
  }

  String _runXml(DocxRun r, _ImageRegistry images, _FootnoteIds ids) {
    switch (r.kind) {
      case DocxRunKind.image:
        return _imageRunXml(r.image!, images);
      case DocxRunKind.shape:
        return _shapeRunXml(r.shape!, images);
      case DocxRunKind.textBox:
        return _textBoxRunXml(r.textBox!, images, ids);
      case DocxRunKind.footnoteRef:
        final newId = ids.resolve(r.footnoteId!);
        return '<w:r><w:rPr><w:vertAlign w:val="superscript"/></w:rPr>'
            '<w:footnoteReference w:id="$newId"/></w:r>';
      case DocxRunKind.text:
      case DocxRunKind.lineBreak:
        final props = StringBuffer();
        final s = r.style;
        if (s.bold) props.write('<w:b/>');
        if (s.italic) props.write('<w:i/>');
        if (s.underline) props.write('<w:u w:val="single"/>');
        if (s.strike) props.write('<w:strike/>');
        if (s.sizePt != null) props.write('<w:sz w:val="${(s.sizePt! * 2).round()}"/>');
        if (s.colorHex != null) props.write('<w:color w:val="${s.colorHex}"/>');
        final rPr = props.isEmpty ? '' : '<w:rPr>$props</w:rPr>';
        if (r.isLineBreak) return '<w:r>$rPr<w:br/></w:r>';
        return '<w:r>$rPr<w:t xml:space="preserve">${_escape(r.text)}</w:t></w:r>';
    }
  }

  String _imageRunXml(DocxImageData img, _ImageRegistry images) {
    final rId = images.register(img);
    final n = images.items.last.id;
    final cx = (img.widthPx * 9525).round();
    final cy = (img.heightPx * 9525).round();
    return '<w:r><w:drawing>'
        '<wp:inline distT="0" distB="0" distL="0" distR="0">'
        '<wp:extent cx="$cx" cy="$cy"/>'
        '<wp:docPr id="$n" name="Picture $n"/>'
        '<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">'
        '<pic:pic>'
        '<pic:nvPicPr><pic:cNvPr id="$n" name="Picture $n"/><pic:cNvPicPr/></pic:nvPicPr>'
        '<pic:blipFill><a:blip r:embed="$rId"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>'
        '<pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm>'
        '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>'
        '</pic:pic>'
        '</a:graphicData></a:graphic>'
        '</wp:inline>'
        '</w:drawing></w:r>';
  }

  String _shapeRunXml(DocxShapeData shape, _ImageRegistry images) {
    final n = images.nextObjectId();
    final cx = (shape.widthPx * 9525).round();
    final cy = (shape.heightPx * 9525).round();
    final prst = switch (shape.preset) {
      DocxShapePreset.rectangle => 'rect',
      DocxShapePreset.roundedRectangle => 'roundRect',
      DocxShapePreset.ellipse => 'ellipse',
      DocxShapePreset.line => 'line',
    };
    final fill =
        shape.fillHex != null ? '<a:solidFill><a:srgbClr val="${shape.fillHex}"/></a:solidFill>' : '<a:noFill/>';
    final line = shape.lineHex != null
        ? '<a:ln><a:solidFill><a:srgbClr val="${shape.lineHex}"/></a:solidFill></a:ln>'
        : '';
    return '<w:r><w:drawing>'
        '<wp:inline distT="0" distB="0" distL="0" distR="0">'
        '<wp:extent cx="$cx" cy="$cy"/>'
        '<wp:docPr id="$n" name="Shape $n"/>'
        '<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingShape">'
        '<wps:wsp>'
        '<wps:cNvPr id="$n" name="Shape $n"/>'
        '<wps:cNvSpPr/>'
        '<wps:spPr>'
        '<a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm>'
        '<a:prstGeom prst="$prst"><a:avLst/></a:prstGeom>'
        '$fill$line'
        '</wps:spPr>'
        '<wps:bodyPr/>'
        '</wps:wsp>'
        '</a:graphicData></a:graphic>'
        '</wp:inline>'
        '</w:drawing></w:r>';
  }

  String _textBoxRunXml(DocxTextBoxData box, _ImageRegistry images, _FootnoteIds ids) {
    final n = images.nextObjectId();
    final cx = (box.widthPx * 9525).round();
    final cy = (box.heightPx * 9525).round();
    final inner = StringBuffer();
    for (final para in box.paragraphs) {
      inner.write(_paragraphXml(para, images, ids));
    }
    return '<w:r><w:drawing>'
        '<wp:inline distT="0" distB="0" distL="0" distR="0">'
        '<wp:extent cx="$cx" cy="$cy"/>'
        '<wp:docPr id="$n" name="TextBox $n"/>'
        '<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingShape">'
        '<wps:wsp>'
        '<wps:cNvPr id="$n" name="TextBox $n"/>'
        '<wps:cNvSpPr txBox="1"/>'
        '<wps:spPr>'
        '<a:xfrm><a:off x="0" y="0"/><a:ext cx="$cx" cy="$cy"/></a:xfrm>'
        '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>'
        '<a:noFill/>'
        '</wps:spPr>'
        '<wps:txbx><w:txbxContent>$inner</w:txbxContent></wps:txbx>'
        '<wps:bodyPr wrap="square" lIns="91440" tIns="45720" rIns="91440" bIns="45720"/>'
        '</wps:wsp>'
        '</a:graphicData></a:graphic>'
        '</wp:inline>'
        '</w:drawing></w:r>';
  }

  String _escape(String s) =>
      s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

  String _alignVal(DocxAlign a) => switch (a) {
        DocxAlign.left => 'left',
        DocxAlign.center => 'center',
        DocxAlign.right => 'right',
        DocxAlign.justify => 'both',
      };

  /// px (96 dpi) -> ventesimi di punto (dxa), l'unità usata da `<w:tblGrid>`.
  int _pxToDxa(double px) => (px * 15).round();

  static const _rootRelsXml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '<Relationship Id="rId1" '
      'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
      'Target="word/document.xml"/>'
      '<Relationship Id="rId2" '
      'Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" '
      'Target="docProps/core.xml"/>'
      '<Relationship Id="rId3" '
      'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" '
      'Target="docProps/app.xml"/>'
      '</Relationships>';

  static const _stylesXml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
      '<w:docDefaults><w:rPrDefault><w:rPr><w:sz w:val="24"/></w:rPr></w:rPrDefault></w:docDefaults>'
      '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>'
      '</w:styles>';

  /// Due definizioni di elenco condivise da tutto il documento: numId=1
  /// puntato, numId=2 numerato, con 9 livelli di indentazione ciascuna.
  static String get _numberingXml {
    String levels(bool bullet) {
      final buf = StringBuffer();
      for (var lvl = 0; lvl < 9; lvl++) {
        final indent = 720 * (lvl + 1);
        final fmt = bullet ? 'bullet' : 'decimal';
        final text = bullet ? '•' : '%${lvl + 1}.';
        buf.write('<w:lvl w:ilvl="$lvl">'
            '<w:start w:val="1"/>'
            '<w:numFmt w:val="$fmt"/>'
            '<w:lvlText w:val="$text"/>'
            '<w:pPr><w:ind w:left="$indent" w:hanging="360"/></w:pPr>'
            '</w:lvl>');
      }
      return buf.toString();
    }

    return '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        '<w:abstractNum w:abstractNumId="0">${levels(true)}</w:abstractNum>'
        '<w:abstractNum w:abstractNumId="1">${levels(false)}</w:abstractNum>'
        '<w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>'
        '<w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>'
        '</w:numbering>';
  }

  static String _coreXml(String isoNow) => '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<cp:coreProperties '
      'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:dcterms="http://purl.org/dc/terms/" '
      'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
      '<dc:creator>FireShare</dc:creator>'
      '<cp:lastModifiedBy>FireShare</cp:lastModifiedBy>'
      '<dcterms:created xsi:type="dcterms:W3CDTF">$isoNow</dcterms:created>'
      '<dcterms:modified xsi:type="dcterms:W3CDTF">$isoNow</dcterms:modified>'
      '</cp:coreProperties>';

  static const _appXml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
      '<Application>FireShare</Application>'
      '</Properties>';

  static const _imageMimeTypes = {
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'gif': 'image/gif',
    'bmp': 'image/bmp',
  };

  String _contentTypesXml({
    required bool hasHeader,
    required bool hasFooter,
    required bool hasFootnotes,
    required Set<String> imageExtensions,
  }) {
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
      ..writeln('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">')
      ..writeln('<Default Extension="rels" '
          'ContentType="application/vnd.openxmlformats-package.relationships+xml"/>')
      ..writeln('<Default Extension="xml" ContentType="application/xml"/>');
    for (final ext in imageExtensions) {
      final mime = _imageMimeTypes[ext] ?? 'application/octet-stream';
      buf.writeln('<Default Extension="$ext" ContentType="$mime"/>');
    }
    buf
      ..writeln('<Override PartName="/word/document.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>')
      ..writeln('<Override PartName="/word/styles.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>')
      ..writeln('<Override PartName="/word/numbering.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>');
    if (hasHeader) {
      buf.writeln('<Override PartName="/word/header1.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"/>');
    }
    if (hasFooter) {
      buf.writeln('<Override PartName="/word/footer1.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>');
    }
    if (hasFootnotes) {
      buf.writeln('<Override PartName="/word/footnotes.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footnotes+xml"/>');
    }
    buf
      ..writeln('<Override PartName="/docProps/core.xml" '
          'ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>')
      ..writeln('<Override PartName="/docProps/app.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>')
      ..writeln('</Types>');
    return buf.toString();
  }
}
