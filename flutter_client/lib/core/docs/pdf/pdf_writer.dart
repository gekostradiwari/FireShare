import 'dart:convert';
import 'dart:typed_data';

import 'pdf_annotation.dart';
import 'pdf_content.dart' show PdfColor;
import 'pdf_model.dart';

/// Scrive [annotations] dentro una copia del PDF di [document], con un
/// aggiornamento incrementale: i byte originali restano byte-per-byte
/// identici, si aggiungono solo in fondo i nuovi oggetti (le annotazioni e,
/// per ogni pagina toccata, una nuova versione del suo oggetto con
/// /Annots aggiornato), una nuova sezione xref che elenca solo gli oggetti
/// nuovi/cambiati, e un nuovo trailer con /Prev che punta alla xref
/// originale — così un lettore può ancora risalire a tutti gli altri
/// oggetti del file seguendo la catena, esattamente come fa Acrobat
/// quando si aggiunge un'annotazione a un PDF esistente.
///
/// Limiti noti e accettati (coerenti con lo scopo "vista + annotazioni",
/// non un editor PDF completo):
/// - funziona solo se ogni pagina con almeno un'annotazione ha un numero
///   di oggetto determinabile (praticamente sempre il caso: lo stabilisce
///   pdf_reader.dart percorrendo l'albero delle pagine); altrimenti lancia
///   [PdfFormatException];
/// - il testo delle annotazioni è codificato come stringa PDF letterale in
///   Latin-1/PDFDocEncoding (copre bene l'italiano con gli accenti; un
///   carattere fuori da quell'insieme, es. un'emoji, diventa un '?' invece
///   di generare un file corrotto);
/// - se il file originale non ha affatto uno "startxref" (rarissimo per un
///   PDF reale) si omette /Prev: un lettore molto rigido potrebbe non
///   vedere gli oggetti originali finché non li ricostruisce scansionando
///   il file da sé — esattamente quello che fa sempre il NOSTRO lettore.
Uint8List writePdfAnnotations(PdfDocument document, List<PdfAnnotation> annotations) {
  if (annotations.isEmpty) return document.sourceBytes;

  final byPage = <int, List<PdfAnnotation>>{};
  for (final a in annotations) {
    byPage.putIfAbsent(a.pageIndex, () => []).add(a);
  }

  var nextObjNum = 1;
  for (final n in document.objects.keys) {
    if (n >= nextObjNum) nextObjNum = n + 1;
  }

  final out = BytesBuilder();
  out.add(document.sourceBytes);
  var offset = document.sourceBytes.length;
  final newOffsets = <int, int>{}; // numero oggetto -> offset nel file completo

  void appendObject(int objNum, Object? value) {
    final bytes = latin1.encode(_serializeObject(objNum, value));
    newOffsets[objNum] = offset;
    out.add(bytes);
    offset += bytes.length;
  }

  final pageIndexes = byPage.keys.toList()..sort();
  for (final pageIndex in pageIndexes) {
    final pageAnnotations = byPage[pageIndex]!;
    if (pageIndex < 0 || pageIndex >= document.pages.length) continue;
    final page = document.pages[pageIndex];
    if (page.objNum < 0) {
      throw const PdfFormatException(
        "Impossibile salvare le annotazioni: il numero dell'oggetto di una pagina non è determinabile.",
      );
    }
    final pageDictRaw = document.objects[page.objNum];
    if (pageDictRaw is! Map<String, Object?>) {
      throw const PdfFormatException(
        "Impossibile salvare le annotazioni: l'oggetto della pagina non è un dizionario valido.",
      );
    }
    final updatedPageDict = Map<String, Object?>.from(pageDictRaw);
    final existingAnnots = updatedPageDict['Annots'];
    final annotRefs = <Object?>[
      if (existingAnnots is List) ...existingAnnots,
    ];

    for (final a in pageAnnotations) {
      final annotObjNum = nextObjNum++;
      annotRefs.add(PdfRef(annotObjNum, 0));
      appendObject(annotObjNum, _annotationDict(a));
    }

    updatedPageDict['Annots'] = annotRefs;
    appendObject(page.objNum, updatedPageDict);
  }

  // --- nuova sezione xref: solo gli oggetti nuovi/cambiati, raggruppati
  // in sottosezioni di numeri consecutivi come ammette il formato xref
  // classico -----------------------------------------------------------
  final sortedNums = newOffsets.keys.toList()..sort();
  final xrefStart = offset;
  final xrefBuffer = StringBuffer('xref\n');
  var i = 0;
  while (i < sortedNums.length) {
    var j = i;
    while (j + 1 < sortedNums.length && sortedNums[j + 1] == sortedNums[j] + 1) {
      j++;
    }
    final start = sortedNums[i];
    final count = j - i + 1;
    xrefBuffer.write('$start $count\n');
    for (var k = i; k <= j; k++) {
      final off = newOffsets[sortedNums[k]]!;
      // riga di 20 byte esatti, come richiede il formato: 10 cifre di
      // offset, 5 di generazione, 'n', ciascuno separato da uno spazio.
      xrefBuffer.write('${off.toString().padLeft(10, '0')} 00000 n \n');
    }
    i = j + 1;
  }

  final prevOffset = _findLastStartXref(document.sourceBytes);
  final rootPart = document.rootObjNum >= 0 ? ' /Root ${document.rootObjNum} 0 R' : '';
  final prevPart = prevOffset != null ? ' /Prev $prevOffset' : '';
  xrefBuffer.write('trailer\n<< /Size $nextObjNum$rootPart$prevPart >>\n');
  xrefBuffer.write('startxref\n$xrefStart\n%%EOF\n');

  out.add(latin1.encode(xrefBuffer.toString()));
  return out.toBytes();
}

int? _findLastStartXref(Uint8List bytes) {
  final text = latin1.decode(bytes, allowInvalid: true);
  final matches = RegExp(r'startxref\s+(\d+)').allMatches(text).toList();
  if (matches.isEmpty) return null;
  return int.tryParse(matches.last.group(1)!);
}

Map<String, Object?> _annotationDict(PdfAnnotation a) {
  final color = <Object?>[a.color.r, a.color.g, a.color.b];
  if (a.type == PdfAnnotationType.highlight) {
    final xMin = a.rectXMin;
    final xMax = a.rectXMax;
    final yMin = a.rectYMin;
    final yMax = a.rectYMax;
    return {
      'Type': const PdfName('Annot'),
      'Subtype': const PdfName('Highlight'),
      'Rect': <Object?>[xMin, yMin, xMax, yMax],
      // ordine dei quattro vertici convenzionale per /QuadPoints: in alto
      // a sinistra, in alto a destra, in basso a sinistra, in basso a
      // destra (non un giro orario/antiorario semplice intorno al
      // rettangolo).
      'QuadPoints': <Object?>[xMin, yMax, xMax, yMax, xMin, yMin, xMax, yMin],
      'C': color,
      if (a.text.isNotEmpty) 'Contents': a.text,
    };
  } else if (a.type == PdfAnnotationType.freeText) {
    final xMin = a.rectXMin;
    final xMax = a.rectXMax;
    final yMin = a.rectYMin;
    final yMax = a.rectYMax;
    // /DA (default appearance) è una stringa PDF che contiene operatori di
    // un content stream in miniatura (colore + font + dimensione), non un
    // content stream vero e proprio: è così che un lettore che genera da
    // sé l'aspetto di un /FreeText senza /AP sa con che colore e che font
    // scrivere il testo di /Contents.
    final r = a.color.r.toStringAsFixed(3);
    final g = a.color.g.toStringAsFixed(3);
    final b = a.color.b.toStringAsFixed(3);
    return {
      'Type': const PdfName('Annot'),
      'Subtype': const PdfName('FreeText'),
      'Rect': <Object?>[xMin, yMin, xMax, yMax],
      'Contents': a.text,
      'DA': '$r $g $b rg /Helv 12 Tf',
      // bordo a larghezza zero: niente riquadro visibile, solo il testo
      // (coerente con come lo disegniamo noi stessi nel painter).
      'Border': const <Object?>[0, 0, 0],
    };
  }
  return {
    'Type': const PdfName('Annot'),
    'Subtype': const PdfName('Text'),
    'Rect': <Object?>[a.x - 9, a.y - 9, a.x + 9, a.y + 9],
    'C': color,
    'Contents': a.text,
    'Open': false,
  };
}

// --- serializzazione di un oggetto PDF: l'inversa di _ValueParser in
// pdf_reader.dart, limitata ai tipi che possono comparire in un dizionario
// di pagina o di annotazione (mai uno PdfStream: qui non si riscrive mai
// il corpo di un content stream, solo dizionari che lo referenziano) -----

String _serializeObject(int objNum, Object? value) {
  return '$objNum 0 obj\n${_encodeValue(value)}\nendobj\n';
}

String _encodeValue(Object? v) {
  if (v == null) return 'null';
  if (v is bool) return v ? 'true' : 'false';
  if (v is PdfName) return '/${_escapeName(v.value)}';
  if (v is PdfRef) return '${v.num} ${v.gen} R';
  if (v is num) return _encodeNum(v);
  if (v is String) return _encodeLiteralString(v);
  if (v is List) return '[${v.map(_encodeValue).join(' ')}]';
  if (v is Map<String, Object?>) {
    final sb = StringBuffer('<<');
    v.forEach((k, val) {
      sb.write(' /${_escapeName(k)} ${_encodeValue(val)}');
    });
    sb.write(' >>');
    return sb.toString();
  }
  // non dovrebbe succedere con i dati che questo scrittore genera o copia
  // (dizionari di pagina letti da pdf_reader.dart e dizionari di
  // annotazione costruiti qui sopra): se capita è un segnale di un bug,
  // meglio fermarsi che scrivere un file silenziosamente corrotto.
  throw PdfFormatException('Valore PDF non serializzabile: ${v.runtimeType}');
}

String _encodeNum(num v) {
  if (v is int) return v.toString();
  if (v == v.roundToDouble() && v.abs() < 1e15) return v.toInt().toString();
  return v.toString();
}

const _kNameSpecialChars = ' ()<>[]{}/%#\t\n\r';

String _escapeName(String name) {
  final sb = StringBuffer();
  for (final codeUnit in name.codeUnits) {
    if (codeUnit < 0x21 || codeUnit > 0x7e || _kNameSpecialChars.contains(String.fromCharCode(codeUnit))) {
      sb.write('#${codeUnit.toRadixString(16).padLeft(2, '0')}');
    } else {
      sb.write(String.fromCharCode(codeUnit));
    }
  }
  return sb.toString();
}

String _encodeLiteralString(String s) {
  final sb = StringBuffer('(');
  for (final codeUnit in s.codeUnits) {
    if (codeUnit == 0x28 || codeUnit == 0x29 || codeUnit == 0x5c) {
      sb.write('\\${String.fromCharCode(codeUnit)}');
    } else if (codeUnit == 0x0a) {
      sb.write('\\n');
    } else if (codeUnit == 0x0d) {
      sb.write('\\r');
    } else if (codeUnit > 0xff) {
      // fuori da Latin-1/PDFDocEncoding: non rappresentabile con questo
      // schema semplice, meglio un '?' che un file corrotto.
      sb.write('?');
    } else {
      sb.write(String.fromCharCode(codeUnit));
    }
  }
  sb.write(')');
  return sb.toString();
}
