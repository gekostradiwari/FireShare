import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import 'pdf_model.dart';

/// Legge un file PDF e risolve le sue pagine.
///
/// Strategia scelta (diversa da un lettore PDF "da manuale"): invece di
/// seguire la tabella xref (che ha più varianti — classica, a stream,
/// ibrida, con /Prev per gli aggiornamenti incrementali — e un elenco di
/// oggetti liberi da gestire), scansioniamo l'intero file alla ricerca di
/// tutti i blocchi "N G obj ... endobj". Se un numero di oggetto compare
/// più volte (come succede in un aggiornamento incrementale, che aggiunge
/// in fondo al file una versione più recente degli oggetti cambiati),
/// vince l'ultima occorrenza nel file: esattamente il comportamento
/// corretto, ottenuto qui senza interpretare affatto la tabella xref.
/// Per trovare la radice (/Root) si usa, in ordine: l'ultimo "trailer"
/// classico; altrimenti un oggetto /Type /XRef (che ha anch'esso /Root);
/// altrimenti, come ultima spiaggia, un oggetto /Type /Catalog qualunque.
///
/// Limite noto e accettato: i filtri di uno stream vengono decodificati
/// solo se è /FlateDecode (il più comune in assoluto); altri filtri
/// (ASCII85Decode, LZWDecode, DCTDecode per le immagini, ecc.) lasciano i
/// byte grezzi così come sono.
PdfDocument readPdf(Uint8List bytes) => _PdfReader(bytes).read();

/// Decodifica i byte grezzi di uno stream PDF secondo il/i filtro/i
/// dichiarati in [s.dict]: solo /FlateDecode è supportato (il più comune
/// in assoluto), altri filtri lasciano i byte così come sono (limite
/// noto). Esposta a parte (non solo come dettaglio interno del lettore)
/// perché serve anche a pdf_content.dart per decodificare lo stream
/// /ToUnicode di un font quando deve capire a quali caratteri Unicode
/// corrispondono i codici usati nel content stream.
Uint8List decodePdfStream(PdfStream s) {
  var data = s.rawBytes;
  final filter = s.dict['Filter'];
  if (filter == null) return data;
  final filters = filter is List ? filter : [filter];
  for (final f in filters) {
    final name = f is PdfName ? f.value : null;
    if (name == 'FlateDecode' || name == 'Fl') {
      try {
        data = Uint8List.fromList(ZLibDecoder().decodeBytes(data));
      } catch (_) {
        // stream dichiarato compresso ma non decodificabile: lasciato grezzo.
      }
    }
    // Altri filtri (ASCIIHexDecode, ASCII85Decode, LZWDecode, RunLengthDecode,
    // DCTDecode/JPXDecode per le immagini) non sono supportati: limite noto.
  }
  return data;
}

class _PdfReader {
  _PdfReader(this.bytes) : text = latin1.decode(bytes, allowInvalid: true);

  final Uint8List bytes;

  /// Vista dell'intero file come stringa, un byte <-> un carattere
  /// (latin1 è un codec a byte singolo che va e torna esattamente per ogni
  /// valore 0-255): comoda per usare le espressioni regolari di Dart anche
  /// su un file che non è necessariamente UTF-8 valido.
  final String text;

  final Map<int, Object?> _objects = {};

  PdfDocument read() {
    if (!text.startsWith('%PDF-')) {
      throw const PdfFormatException("Non è un file PDF (manca l'intestazione %PDF-).");
    }
    _scanObjects();
    _expandObjectStreams();

    final rootResult = _findRoot();
    final root = rootResult.$1;
    final rootObjNum = rootResult.$2;
    final pages = <PdfPage>[];
    final seen = <int>{};
    _walkPages(root, pages, seen);

    if (pages.isEmpty) {
      throw const PdfFormatException('Nessuna pagina trovata nel documento.');
    }
    return PdfDocument(
      pages: pages,
      objects: _objects,
      sourceBytes: bytes,
      rootObjNum: rootObjNum ?? -1,
    );
  }

  // --- scansione sequenziale degli oggetti ---------------------------------------

  void _scanObjects() {
    final headerRe = RegExp(r'(\d+)[ \t\r\n]+(\d+)[ \t\r\n]+obj\b');
    // la parola "stream" preceduta dalla chiusura ">>" del dizionario: molto
    // più sicuro di cercare "stream" da sola, che potrebbe comparire per
    // caso dentro una stringa del dizionario (es. un /Title che la contiene).
    final streamKwRe = RegExp(r'>>\s*stream\b');
    final endobjRe = RegExp(r'\bendobj\b');
    final endstreamRe = RegExp('endstream');

    var pos = 0;
    while (pos < text.length) {
      final headerMatches = headerRe.allMatches(text, pos);
      if (headerMatches.isEmpty) break;
      final header = headerMatches.first;
      final objNum = int.tryParse(header.group(1)!) ?? -1;
      final bodyStart = header.end;

      final streamMatches = streamKwRe.allMatches(text, bodyStart);
      final endobjMatches = endobjRe.allMatches(text, bodyStart);
      final streamM = streamMatches.isEmpty ? null : streamMatches.first;
      final endobjM = endobjMatches.isEmpty ? null : endobjMatches.first;
      final hasStreamFirst = streamM != null && (endobjM == null || streamM.start < endobjM.start);

      if (hasStreamFirst) {
        try {
          final dictText = text.substring(bodyStart, streamM.start + 2);
          final dict = _asDict(_ValueParser(dictText).parseValue());

          var dataStart = streamM.end;
          if (dataStart + 1 < text.length && text[dataStart] == '\r' && text[dataStart + 1] == '\n') {
            dataStart += 2;
          } else if (dataStart < text.length && (text[dataStart] == '\n' || text[dataStart] == '\r')) {
            dataStart += 1;
          }

          final endstreamMatches = endstreamRe.allMatches(text, dataStart);
          final endstreamM = endstreamMatches.isEmpty ? null : endstreamMatches.first;
          var dataEnd = endstreamM != null ? endstreamM.start : text.length;
          if (dataEnd > dataStart && text[dataEnd - 1] == '\n') {
            dataEnd--;
            if (dataEnd > dataStart && text[dataEnd - 1] == '\r') dataEnd--;
          } else if (dataEnd > dataStart && text[dataEnd - 1] == '\r') {
            dataEnd--;
          }

          final rawBytes = Uint8List.fromList(latin1.encode(text.substring(dataStart, dataEnd)));
          if (objNum >= 0) _objects[objNum] = PdfStream(dict, rawBytes);

          final afterStream = endstreamM != null ? endstreamM.end : dataEnd;
          final endobjAfter = endobjRe.allMatches(text, afterStream);
          pos = endobjAfter.isEmpty ? afterStream : endobjAfter.first.end;
        } catch (_) {
          // oggetto-stream malformato: lo saltiamo e proseguiamo dal prossimo
          // "endobj", per non perdere il resto del file.
          final fallback = endobjRe.allMatches(text, bodyStart);
          pos = fallback.isEmpty ? text.length : fallback.first.end;
        }
      } else {
        try {
          final bodyEnd = endobjM != null ? endobjM.start : text.length;
          final value = _ValueParser(text.substring(bodyStart, bodyEnd)).parseValue();
          if (objNum >= 0) _objects[objNum] = value;
        } catch (_) {
          // oggetto malformato: ignorato, si prosegue comunque.
        }
        pos = endobjM != null ? endobjM.end : text.length;
      }
    }
  }

  /// Gli oggetti impacchettati in un /ObjStm (object stream, PDF 1.5+) non
  /// compaiono come "N G obj" nel file: vanno scompattati a parte. Un
  /// numero di oggetto già visto a livello "superiore" (fuori da un
  /// ObjStm) vince comunque, per restare coerenti con la stessa regola
  /// "ultima versione vince" usata sopra.
  void _expandObjectStreams() {
    final objStmNums = _objects.entries
        .where((e) => e.value is PdfStream && (e.value as PdfStream).dict['Type'] == const PdfName('ObjStm'))
        .map((e) => e.key)
        .toList();

    for (final stmObjNum in objStmNums) {
      try {
        final stm = _objects[stmObjNum] as PdfStream;
        final data = _decodeStreamBytes(stm);
        final n = (stm.dict['N'] is num) ? (stm.dict['N'] as num).toInt() : 0;
        final first = (stm.dict['First'] is num) ? (stm.dict['First'] as num).toInt() : 0;
        if (n <= 0 || first <= 0 || first > data.length) continue;

        final header = latin1.decode(data.sublist(0, first), allowInvalid: true);
        final headerParser = _ValueParser(header);
        final offsets = <int, int>{};
        for (var i = 0; i < n; i++) {
          final onum = headerParser.parseValue();
          final off = headerParser.parseValue();
          if (onum is num && off is num) {
            offsets[onum.toInt()] = off.toInt();
          }
        }

        final bodyText = latin1.decode(data.sublist(first), allowInvalid: true);
        for (final entry in offsets.entries) {
          if (_objects.containsKey(entry.key)) continue;
          if (entry.value < 0 || entry.value > bodyText.length) continue;
          final sub = _ValueParser(bodyText)..pos = entry.value;
          _objects[entry.key] = sub.parseValue();
        }
      } catch (_) {
        // un object stream malformato non deve bloccare la lettura del resto.
      }
    }
  }

  Uint8List _decodeStreamBytes(PdfStream s) => decodePdfStream(s);

  // --- risoluzione riferimenti e radice del documento ----------------------------

  Object? _resolve(Object? v) {
    var cur = v;
    var guard = 0;
    while (cur is PdfRef && guard < 32) {
      cur = _objects[cur.num];
      guard++;
    }
    return cur;
  }

  /// Trova la radice (/Root) e, quando possibile, anche il numero
  /// dell'oggetto Catalog da cui proviene (serve a chi deve scrivere un
  /// trailer di aggiornamento incrementale, es. il futuro scrittore di
  /// annotazioni).
  (Map<String, Object?>?, int?) _findRoot() {
    Map<String, Object?>? fromTrailer;
    for (final m in RegExp(r'\btrailer\b').allMatches(text)) {
      try {
        final v = _ValueParser(text.substring(m.end)).parseValue();
        if (v is Map<String, Object?> && v['Root'] != null) {
          fromTrailer = v; // tiene l'ultimo trovato: il più recente
        }
      } catch (_) {
        // corrispondenza spuria della parola "trailer": ignorata.
      }
    }
    if (fromTrailer != null) {
      final rootRef = fromTrailer['Root'];
      final root = _resolve(rootRef);
      if (root is Map<String, Object?>) {
        return (root, rootRef is PdfRef ? rootRef.num : null);
      }
    }

    for (final v in _objects.values) {
      if (v is PdfStream && v.dict['Type'] == const PdfName('XRef') && v.dict['Root'] != null) {
        final rootRef = v.dict['Root'];
        final root = _resolve(rootRef);
        if (root is Map<String, Object?>) {
          return (root, rootRef is PdfRef ? rootRef.num : null);
        }
      }
    }

    for (final entry in _objects.entries) {
      final v = entry.value;
      if (v is Map<String, Object?> && v['Type'] == const PdfName('Catalog')) {
        return (v, entry.key);
      }
    }
    return (null, null);
  }

  // --- albero delle pagine --------------------------------------------------------

  void _walkPages(Map<String, Object?>? root, List<PdfPage> out, Set<int> seen) {
    if (root == null) return;
    final pagesRef = root['Pages'];
    final pagesNode = _resolve(pagesRef);
    if (pagesNode is Map<String, Object?>) {
      _walkNode(pagesNode, pagesRef is PdfRef ? pagesRef.num : null, out, seen, null, null, 0);
    }
  }

  void _walkNode(
    Map<String, Object?> node,
    int? selfObjNum,
    List<PdfPage> out,
    Set<int> seen,
    Map<String, Object?>? inheritedResources,
    List<Object?>? inheritedMediaBox,
    int inheritedRotate,
  ) {
    final resources = _asDictOrNull(_resolve(node['Resources'])) ?? inheritedResources;
    final mediaBox = _asListOrNull(_resolve(node['MediaBox'])) ?? inheritedMediaBox;
    final rotateRaw = _resolve(node['Rotate']);
    final rotate = rotateRaw is num ? rotateRaw.toInt() : inheritedRotate;

    final kidsRaw = _resolve(node['Kids']);
    final isLeafPage = node['Type'] == const PdfName('Page') || (kidsRaw == null && node['Contents'] != null);

    if (isLeafPage) {
      _addPage(node, selfObjNum, out, resources, mediaBox, rotate);
      return;
    }
    if (kidsRaw is List) {
      for (final kidRef in kidsRaw) {
        if (kidRef is PdfRef) {
          if (seen.contains(kidRef.num)) continue; // evita cicli in un albero corrotto
          seen.add(kidRef.num);
        }
        final kid = _resolve(kidRef);
        if (kid is Map<String, Object?>) {
          _walkNode(kid, kidRef is PdfRef ? kidRef.num : null, out, seen, resources, mediaBox, rotate);
        }
      }
    }
  }

  void _addPage(
    Map<String, Object?> node,
    int? objNum,
    List<PdfPage> out,
    Map<String, Object?>? resources,
    List<Object?>? mediaBox,
    int rotate,
  ) {
    var x0 = 0.0, y0 = 0.0, x1 = 612.0, y1 = 792.0; // lettera US: default della specifica PDF
    if (mediaBox != null && mediaBox.length == 4) {
      x0 = _toD(mediaBox[0]);
      y0 = _toD(mediaBox[1]);
      x1 = _toD(mediaBox[2]);
      y1 = _toD(mediaBox[3]);
    }
    final width = (x1 - x0).abs();
    final height = (y1 - y0).abs();

    final contentsRaw = _resolve(node['Contents']);
    final buf = BytesBuilder();
    if (contentsRaw is PdfStream) {
      buf.add(_decodeStreamBytes(contentsRaw));
    } else if (contentsRaw is List) {
      for (final c in contentsRaw) {
        final s = _resolve(c);
        if (s is PdfStream) {
          buf.add(_decodeStreamBytes(s));
          buf.addByte(0x0A); // newline fra stream concatenati, per sicurezza
        }
      }
    }

    out.add(PdfPage(
      index: out.length,
      objNum: objNum ?? -1,
      originXPt: x0,
      originYPt: y0,
      widthPt: width > 0 ? width : 612.0,
      heightPt: height > 0 ? height : 792.0,
      rotate: ((rotate % 360) + 360) % 360,
      resources: resources ?? const {},
      contentBytes: buf.toBytes(),
    ));
  }

  double _toD(Object? v) => v is num ? v.toDouble() : 0.0;

  Map<String, Object?> _asDict(Object? v) => v is Map<String, Object?> ? v : <String, Object?>{};
  Map<String, Object?>? _asDictOrNull(Object? v) => v is Map<String, Object?> ? v : null;
  List<Object?>? _asListOrNull(Object? v) => v is List<Object?> ? v : null;
}

/// Analizza un unico valore PDF (numero, stringa, nome, array, dizionario,
/// riferimento indiretto, booleano, null) da una sezione di testo già
/// isolata (il corpo di un oggetto, o il dizionario di un trailer): non sa
/// nulla di "obj"/"endobj"/"stream", che sono già stati tolti da chi lo
/// chiama.
class _ValueParser {
  _ValueParser(this.src);

  final String src;
  int pos = 0;

  int get _len => src.length;

  void _skipWs() {
    while (pos < _len) {
      final c = src[pos];
      if (c == '%') {
        while (pos < _len && src[pos] != '\n' && src[pos] != '\r') {
          pos++;
        }
        continue;
      }
      if (_isWs(c)) {
        pos++;
        continue;
      }
      break;
    }
  }

  Object? parseValue() {
    _skipWs();
    if (pos >= _len) return null;
    final c = src[pos];
    if (c == '/') return _parseName();
    if (c == '(') return _parseLiteralString();
    if (c == '<') {
      if (pos + 1 < _len && src[pos + 1] == '<') return _parseDict();
      return _parseHexString();
    }
    if (c == '[') return _parseArray();
    final code = c.codeUnitAt(0);
    if (c == '-' || c == '+' || c == '.' || (code >= 48 && code <= 57)) {
      return _parseNumberOrRef();
    }
    return _parseKeyword();
  }

  PdfName _parseName() {
    pos++; // salta '/'
    final buf = StringBuffer();
    while (pos < _len) {
      final c = src[pos];
      if (_isDelimiterOrWs(c)) break;
      if (c == '#' && pos + 2 < _len) {
        final hex = src.substring(pos + 1, pos + 3);
        final v = int.tryParse(hex, radix: 16);
        if (v != null) {
          buf.writeCharCode(v);
          pos += 3;
          continue;
        }
      }
      buf.write(c);
      pos++;
    }
    return PdfName(buf.toString());
  }

  String _parseLiteralString() {
    pos++; // '('
    var depth = 1;
    final buf = StringBuffer();
    while (pos < _len && depth > 0) {
      final c = src[pos];
      if (c == '\\') {
        pos++;
        if (pos >= _len) break;
        final e = src[pos];
        if (e == 'n') {
          buf.write('\n');
          pos++;
        } else if (e == 'r') {
          buf.write('\r');
          pos++;
        } else if (e == 't') {
          buf.write('\t');
          pos++;
        } else if (e == 'b') {
          buf.write('\b');
          pos++;
        } else if (e == 'f') {
          buf.write('\f');
          pos++;
        } else if (e == '(' || e == ')' || e == '\\') {
          buf.write(e);
          pos++;
        } else if (e == '\r') {
          pos++;
          if (pos < _len && src[pos] == '\n') pos++;
        } else if (e == '\n') {
          pos++;
        } else if (e.codeUnitAt(0) >= 48 && e.codeUnitAt(0) <= 55) {
          var oct = '';
          var n = 0;
          while (n < 3 && pos < _len && src[pos].codeUnitAt(0) >= 48 && src[pos].codeUnitAt(0) <= 55) {
            oct += src[pos];
            pos++;
            n++;
          }
          buf.writeCharCode(int.parse(oct, radix: 8) & 0xFF);
        } else {
          buf.write(e);
          pos++;
        }
        continue;
      }
      if (c == '(') {
        depth++;
        buf.write(c);
        pos++;
        continue;
      }
      if (c == ')') {
        depth--;
        pos++;
        if (depth > 0) buf.write(c);
        continue;
      }
      buf.write(c);
      pos++;
    }
    return buf.toString();
  }

  String _parseHexString() {
    pos++; // '<'
    final hex = StringBuffer();
    while (pos < _len && src[pos] != '>') {
      final c = src[pos];
      if (!_isWs(c)) hex.write(c);
      pos++;
    }
    if (pos < _len) pos++; // '>'
    var h = hex.toString();
    if (h.length.isOdd) h += '0';
    final buf = StringBuffer();
    for (var i = 0; i < h.length; i += 2) {
      final v = int.tryParse(h.substring(i, i + 2), radix: 16) ?? 0;
      buf.writeCharCode(v);
    }
    return buf.toString();
  }

  List<Object?> _parseArray() {
    pos++; // '['
    final list = <Object?>[];
    while (true) {
      _skipWs();
      if (pos >= _len) break;
      if (src[pos] == ']') {
        pos++;
        break;
      }
      final before = pos;
      list.add(parseValue());
      if (pos == before) pos++; // difesa anti-ciclo su input malformato
    }
    return list;
  }

  Map<String, Object?> _parseDict() {
    pos += 2; // '<<'
    final map = <String, Object?>{};
    while (true) {
      _skipWs();
      if (pos >= _len) break;
      if (pos + 1 < _len && src[pos] == '>' && src[pos + 1] == '>') {
        pos += 2;
        break;
      }
      if (src[pos] != '/') {
        pos++; // chiave malformata: avanza per evitare un ciclo infinito
        continue;
      }
      final key = _parseName().value;
      final before = pos;
      final value = parseValue();
      if (pos == before) pos++;
      map[key] = value;
    }
    return map;
  }

  Object? _parseNumberOrRef() {
    final numStr = _consumeNumberText();
    final n = num.tryParse(numStr) ?? 0;
    final isPlainInt = !numStr.contains('.') && int.tryParse(numStr) != null;
    if (isPlainInt && n >= 0) {
      final save = pos;
      _skipWs();
      if (pos < _len && _isDigit(src[pos])) {
        final genStr = _consumeNumberText();
        if (!genStr.contains('.')) {
          _skipWs();
          if (pos < _len && src[pos] == 'R' && (pos + 1 >= _len || _isDelimiterOrWs(src[pos + 1]))) {
            pos++; // 'R'
            return PdfRef(n.toInt(), int.parse(genStr));
          }
        }
      }
      pos = save; // non era un riferimento: torna al punto subito dopo il numero
    }
    return n;
  }

  String _consumeNumberText() {
    final start = pos;
    if (pos < _len && (src[pos] == '+' || src[pos] == '-')) pos++;
    while (pos < _len && (_isDigit(src[pos]) || src[pos] == '.')) {
      pos++;
    }
    return src.substring(start, pos);
  }

  Object? _parseKeyword() {
    final start = pos;
    while (pos < _len && !_isDelimiterOrWs(src[pos])) {
      pos++;
    }
    if (pos == start) {
      pos++; // carattere singolo non riconosciuto: avanza comunque
      return null;
    }
    final word = src.substring(start, pos);
    if (word == 'true') return true;
    if (word == 'false') return false;
    return null; // "null" o parola chiave non gestita (xref/startxref, ecc.)
  }

  bool _isDigit(String c) {
    final code = c.codeUnitAt(0);
    return code >= 48 && code <= 57;
  }

  bool _isWs(String c) => c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\x00' || c == '\x0c';

  bool _isDelimiterOrWs(String c) =>
      _isWs(c) ||
      c == '(' ||
      c == ')' ||
      c == '<' ||
      c == '>' ||
      c == '[' ||
      c == ']' ||
      c == '{' ||
      c == '}' ||
      c == '/' ||
      c == '%';
}
