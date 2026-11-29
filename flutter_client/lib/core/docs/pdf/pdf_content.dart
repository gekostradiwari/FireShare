import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'pdf_model.dart';
import 'pdf_reader.dart';

/// Interpreta lo stream di contenuto di una pagina PDF (gli operatori che
/// disegnano testo e grafica vettoriale) e produce una lista di istruzioni
/// di disegno ([PdfDrawOp]) già in coordinate di pagina (lo spazio
/// "utente" di default del PDF: punti, asse y verso l'alto). Chi disegna
/// davvero (un CustomPainter Flutter, in un file successivo) si occupa
/// solo di capovolgere l'asse y, ruotare secondo /Rotate e scalare per i
/// pixel dello schermo — non c'entra nulla con l'interpretazione del
/// contenuto, che resta così testabile senza Flutter.
///
/// Scelte di scopo (concordate: "vedere" un PDF, non editarne il
/// contenuto):
/// - niente immagini né Form XObject (operatore /Do): non decodifichiamo
///   JPEG/PNG né reinterpretiamo ricorsivamente un altro stream di
///   contenuto con le sue risorse. Un limite enorme di un motore PDF
///   "da manuale", ma ragionevole per uno scopo di sola visualizzazione.
/// - la posizione del testo usa le larghezze di avanzamento reali del
///   font quando il PDF le dichiara (/Widths per i font semplici, /W del
///   CIDFont discendente per i font compositi /Type0): sono numeri già
///   presenti nel file, non richiedono di decodificare il programma del
///   font incorporato. Senza quell'informazione (font standard-14 senza
///   /Widths) si ricade su una larghezza fissa stimata. La resa dei
///   contorni dei glyph usa comunque sempre un font di sistema
///   sostitutivo in base al nome /BaseFont (serif/monospace/grassetto/
///   corsivo): decodificare il programma del font incorporato per
///   disegnarne i contorni reali resta fuori scopo. Il risultato ha quindi
///   la spaziatura corretta ma non è identico pixel per pixel ai glyph
///   originali.
/// - il ritaglio (/W, /W*) è ignorato: il contenuto viene sempre disegnato
///   per intero.
List<PdfDrawOp> interpretContentStream(
  Uint8List contentBytes,
  Map<String, Object?> resources, {
  Object? Function(Object? value)? resolve,
}) {
  return _ContentInterpreter(contentBytes, resources, resolve).run();
}

/// Matrice di trasformazione 2D in convenzione PDF: per un punto (x,y),
/// x' = a*x + c*y + e, y' = b*x + d*y + f.
class PdfMatrix {
  const PdfMatrix(this.a, this.b, this.c, this.d, this.e, this.f);

  final double a, b, c, d, e, f;

  static const identity = PdfMatrix(1, 0, 0, 1, 0, 0);

  /// Prodotto matriciale "this × other" (nella stessa convenzione PDF: se
  /// `this` è la matrice appena letta da un operatore come "cm" o "Td" e
  /// `other` è la matrice/CTM già in vigore, il risultato è la nuova
  /// CTM/matrice di testo — esattamente come definito dalla specifica PDF
  /// per la concatenazione delle matrici).
  PdfMatrix multiply(PdfMatrix o) => PdfMatrix(
        a * o.a + b * o.c,
        a * o.b + b * o.d,
        c * o.a + d * o.c,
        c * o.b + d * o.d,
        e * o.a + f * o.c + o.e,
        e * o.b + f * o.d + o.f,
      );

  (double, double) apply(double x, double y) => (a * x + c * y + e, b * x + d * y + f);
}

class PdfColor {
  const PdfColor(this.r, this.g, this.b);
  final double r, g, b; // 0.0-1.0
  static const black = PdfColor(0, 0, 0);
}

class PdfFontHint {
  const PdfFontHint({this.serif = false, this.monospace = false, this.bold = false, this.italic = false});
  final bool serif;
  final bool monospace;
  final bool bold;
  final bool italic;
}

/// Informazioni risolte su un font usato nel content stream: oltre
/// all'aspetto visivo ([hint], pubblico, usato dal painter), tiene le
/// informazioni "di decodifica" necessarie a interpretare correttamente i
/// codici carattere grezzi del content stream -- informazioni che NON devono
/// trapelare in [PdfFontHint] (che resta solo estetico):
/// - [twoByte]: true per i font compositi (/Type0), i cui codici carattere
///   nelle stringhe Tj/TJ sono quasi sempre su 2 byte (codifica Identity-H,
///   la stragrande maggioranza dei font subsettati/embedded prodotti da
///   LibreOffice/Word/motori di stampa);
/// - [toUnicode]: la mappa codice->testo Unicode letta dalla CMap
///   /ToUnicode del font, se presente. Senza questa mappa un font con
///   encoding personalizzato o subsettato produce codici che non
///   corrispondono a nessun carattere Latin-1 sensato (da cui il testo
///   "storto"/illeggibile segnalato su PDF reali).
class _FontInfo {
  const _FontInfo({
    required this.hint,
    required this.twoByte,
    this.toUnicode,
    this.widths,
    this.defaultWidth = 500.0,
  });
  final PdfFontHint hint;
  final bool twoByte;
  final Map<int, String>? toUnicode;

  /// Larghezza di avanzamento REALE per codice/CID, in millesimi di em
  /// (stesse unità di /Widths e /W del PDF), letta direttamente dal font.
  /// Quando disponibile sostituisce la vecchia stima grezza fissa, ed è
  /// quello che risolve il sovrapporsi dei caratteri su documenti con un
  /// font proporzionale/stretto.
  final Map<int, double>? widths;

  /// Larghezza di riserva (millesimi di em) per i codici non presenti in
  /// [widths] o quando [widths] non è disponibile affatto: /MissingWidth
  /// per i font semplici, /DW per i font compositi, altrimenti la stima
  /// grezza storica (500 = metà di un "em" quadrato, l'euristica usata
  /// prima di questa modifica).
  final double defaultWidth;
}

abstract class PdfPathCmd {
  const PdfPathCmd();
}

class PdfMoveTo extends PdfPathCmd {
  const PdfMoveTo(this.x, this.y);
  final double x, y;
}

class PdfLineTo extends PdfPathCmd {
  const PdfLineTo(this.x, this.y);
  final double x, y;
}

class PdfCurveTo extends PdfPathCmd {
  const PdfCurveTo(this.x1, this.y1, this.x2, this.y2, this.x3, this.y3);
  final double x1, y1, x2, y2, x3, y3;
}

class PdfClosePath extends PdfPathCmd {
  const PdfClosePath();
}

abstract class PdfDrawOp {
  const PdfDrawOp();
}

/// Un percorso vettoriale già in coordinate di pagina, con lo stile con cui
/// va dipinto (gli stessi comandi possono essere riempiti, tracciati, o
/// entrambi, secondo l'operatore di pittura usato nel content stream).
class PdfPathOp extends PdfDrawOp {
  const PdfPathOp({
    required this.commands,
    required this.fill,
    required this.stroke,
    required this.fillColor,
    required this.strokeColor,
    required this.strokeWidth,
    required this.evenOdd,
  });

  final List<PdfPathCmd> commands;
  final bool fill;
  final bool stroke;
  final PdfColor fillColor;
  final PdfColor strokeColor;
  final double strokeWidth;
  final bool evenOdd;
}

/// Un frammento di testo da disegnare. [x]/[y] sono l'origine del testo in
/// coordinate di pagina; [angle] è l'angolo (in radianti, antiorario,
/// misurato dall'asse x positivo) di cui il testo è ruotato, nello stesso
/// spazio di coordinate di pagina (y verso l'alto) — chi disegna dovrà
/// comporlo con il proprio capovolgimento dell'asse y. [fontSize] è già la
/// dimensione approssimativa "nello spazio di pagina" (non quella grezza
/// dell'operatore Tf: tiene già conto di scala/Tz/rotazione correnti).
class PdfTextOp extends PdfDrawOp {
  const PdfTextOp({
    required this.x,
    required this.y,
    required this.angle,
    required this.fontSize,
    required this.text,
    required this.color,
    required this.fontHint,
  });

  final double x, y, angle, fontSize;
  final String text;
  final PdfColor color;
  final PdfFontHint fontHint;
}

class _GState {
  _GState({
    required this.ctm,
    required this.fillColor,
    required this.strokeColor,
    required this.lineWidth,
    required this.charSpace,
    required this.wordSpace,
    required this.hScale,
    required this.leading,
    required this.fontSize,
    required this.fontName,
    required this.textRise,
    required this.renderMode,
  });

  PdfMatrix ctm;
  PdfColor fillColor;
  PdfColor strokeColor;
  double lineWidth;
  double charSpace;
  double wordSpace;
  double hScale; // Tz/100
  double leading;
  double fontSize;
  String? fontName;
  double textRise;
  int renderMode;

  _GState copy() => _GState(
        ctm: ctm,
        fillColor: fillColor,
        strokeColor: strokeColor,
        lineWidth: lineWidth,
        charSpace: charSpace,
        wordSpace: wordSpace,
        hScale: hScale,
        leading: leading,
        fontSize: fontSize,
        fontName: fontName,
        textRise: textRise,
        renderMode: renderMode,
      );
}

class _ContentInterpreter {
  _ContentInterpreter(Uint8List bytes, this.resources, this.resolve)
      : text = latin1.decode(bytes, allowInvalid: true);

  final String text;
  final Map<String, Object?> resources;
  final Object? Function(Object? value)? resolve;

  final List<PdfDrawOp> ops = [];
  final List<Object?> operandStack = [];
  final List<_GState> gstack = [];
  final Map<String, _FontInfo> _fontInfoCache = {};

  _GState gs = _GState(
    ctm: PdfMatrix.identity,
    fillColor: PdfColor.black,
    strokeColor: PdfColor.black,
    lineWidth: 1.0,
    charSpace: 0,
    wordSpace: 0,
    hScale: 1.0,
    leading: 0,
    fontSize: 0,
    fontName: null,
    textRise: 0,
    renderMode: 0,
  );

  PdfMatrix tm = PdfMatrix.identity;
  PdfMatrix tlm = PdfMatrix.identity;

  final List<PdfPathCmd> currentPath = [];
  double curX = 0, curY = 0;
  double startX = 0, startY = 0;

  List<PdfDrawOp> run() {
    var pos = 0;
    while (true) {
      pos = _skipWs(pos);
      if (pos >= text.length) break;
      final c = text[pos];

      if (c == '/') {
        final r = _parseName(pos);
        operandStack.add(r.$1);
        pos = r.$2;
        continue;
      }
      if (c == '(') {
        final r = _parseLiteralString(pos);
        operandStack.add(r.$1);
        pos = r.$2;
        continue;
      }
      if (c == '<') {
        if (pos + 1 < text.length && text[pos + 1] == '<') {
          final r = _parseDict(pos);
          pos = r.$2; // un dizionario come operando (raro): letto e scartato
          continue;
        }
        final r = _parseHexString(pos);
        operandStack.add(r.$1);
        pos = r.$2;
        continue;
      }
      if (c == '[') {
        final r = _parseArray(pos);
        operandStack.add(r.$1);
        pos = r.$2;
        continue;
      }
      final code = c.codeUnitAt(0);
      if (c == '-' || c == '+' || c == '.' || (code >= 48 && code <= 57)) {
        final r = _parseNumber(pos);
        operandStack.add(r.$1);
        pos = r.$2;
        continue;
      }

      final kw = _parseKeyword(pos);
      pos = kw.$2;
      final word = kw.$1;
      if (word.isEmpty) continue;
      if (word == 'BI') {
        pos = _skipInlineImage(pos);
        operandStack.clear();
        continue;
      }
      try {
        _execute(word);
      } catch (_) {
        // un operatore con operandi inattesi non deve bloccare il resto del disegno.
      }
      operandStack.clear();
    }
    return ops;
  }

  // --- lettura di basso livello (stessa grammatica usata per gli oggetti PDF,
  // ma senza "obj"/"stream"/"R": qui non ci sono riferimenti indiretti) ----

  int _skipWs(int pos) {
    while (pos < text.length) {
      final c = text[pos];
      if (c == '%') {
        while (pos < text.length && text[pos] != '\n' && text[pos] != '\r') {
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
    return pos;
  }

  bool _isWs(String c) => c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\x00' || c == '\x0c';

  bool _isDelim(String c) =>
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

  bool _isDigit(String c) {
    final code = c.codeUnitAt(0);
    return code >= 48 && code <= 57;
  }

  (PdfName, int) _parseName(int pos) {
    pos++; // '/'
    final buf = StringBuffer();
    while (pos < text.length && !_isDelim(text[pos])) {
      final c = text[pos];
      if (c == '#' && pos + 2 < text.length) {
        final v = int.tryParse(text.substring(pos + 1, pos + 3), radix: 16);
        if (v != null) {
          buf.writeCharCode(v);
          pos += 3;
          continue;
        }
      }
      buf.write(c);
      pos++;
    }
    return (PdfName(buf.toString()), pos);
  }

  (String, int) _parseLiteralString(int pos) {
    pos++; // '('
    var depth = 1;
    final buf = StringBuffer();
    while (pos < text.length && depth > 0) {
      final c = text[pos];
      if (c == '\\') {
        pos++;
        if (pos >= text.length) break;
        final e = text[pos];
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
          if (pos < text.length && text[pos] == '\n') pos++;
        } else if (e == '\n') {
          pos++;
        } else if (e.codeUnitAt(0) >= 48 && e.codeUnitAt(0) <= 55) {
          var oct = '';
          var n = 0;
          while (n < 3 && pos < text.length && text[pos].codeUnitAt(0) >= 48 && text[pos].codeUnitAt(0) <= 55) {
            oct += text[pos];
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
    return (buf.toString(), pos);
  }

  (String, int) _parseHexString(int pos) {
    pos++; // '<'
    final hex = StringBuffer();
    while (pos < text.length && text[pos] != '>') {
      if (!_isWs(text[pos])) hex.write(text[pos]);
      pos++;
    }
    if (pos < text.length) pos++;
    var h = hex.toString();
    if (h.length.isOdd) h += '0';
    final buf = StringBuffer();
    for (var i = 0; i < h.length; i += 2) {
      final v = int.tryParse(h.substring(i, i + 2), radix: 16) ?? 0;
      buf.writeCharCode(v);
    }
    return (buf.toString(), pos);
  }

  (List<Object?>, int) _parseArray(int pos) {
    pos++; // '['
    final list = <Object?>[];
    while (true) {
      pos = _skipWs(pos);
      if (pos >= text.length) break;
      if (text[pos] == ']') {
        pos++;
        break;
      }
      final before = pos;
      final r = _parseOperand(pos);
      list.add(r.$1);
      pos = r.$2;
      if (pos == before) pos++;
    }
    return (list, pos);
  }

  (Map<String, Object?>, int) _parseDict(int pos) {
    pos += 2; // '<<'
    final map = <String, Object?>{};
    while (true) {
      pos = _skipWs(pos);
      if (pos >= text.length) break;
      if (pos + 1 < text.length && text[pos] == '>' && text[pos + 1] == '>') {
        pos += 2;
        break;
      }
      if (text[pos] != '/') {
        pos++;
        continue;
      }
      final k = _parseName(pos);
      pos = k.$2;
      final before = pos;
      final v = _parseOperand(pos);
      pos = v.$2;
      if (pos == before) pos++;
      map[k.$1.value] = v.$1;
    }
    return (map, pos);
  }

  (double, int) _parseNumber(int pos) {
    final start = pos;
    if (pos < text.length && (text[pos] == '+' || text[pos] == '-')) pos++;
    while (pos < text.length && (_isDigit(text[pos]) || text[pos] == '.')) {
      pos++;
    }
    return (double.tryParse(text.substring(start, pos)) ?? 0.0, pos);
  }

  (String, int) _parseKeyword(int pos) {
    final start = pos;
    while (pos < text.length && !_isDelim(text[pos])) {
      pos++;
    }
    if (pos == start) return ('', pos + 1);
    return (text.substring(start, pos), pos);
  }

  (Object?, int) _parseOperand(int pos) {
    pos = _skipWs(pos);
    if (pos >= text.length) return (null, pos);
    final c = text[pos];
    if (c == '/') return _parseName(pos);
    if (c == '(') return _parseLiteralString(pos);
    if (c == '<') {
      if (pos + 1 < text.length && text[pos + 1] == '<') return _parseDict(pos);
      return _parseHexString(pos);
    }
    if (c == '[') return _parseArray(pos);
    final code = c.codeUnitAt(0);
    if (c == '-' || c == '+' || c == '.' || (code >= 48 && code <= 57)) return _parseNumber(pos);
    final kw = _parseKeyword(pos);
    return (null, kw.$2);
  }

  int _skipInlineImage(int pos) {
    final idMatches = RegExp(r'\bID\b').allMatches(text, pos);
    if (idMatches.isEmpty) return text.length;
    var dataStart = idMatches.first.end;
    if (dataStart < text.length && _isWs(text[dataStart])) dataStart++;
    final eiMatches = RegExp(r'\bEI\b').allMatches(text, dataStart);
    return eiMatches.isEmpty ? text.length : eiMatches.first.end;
  }

  // --- esecuzione degli operatori --------------------------------------------------

  void _execute(String op) {
    final n = operandStack.length;
    double at(int i) => (i >= 0 && i < n && operandStack[i] is num) ? (operandStack[i] as num).toDouble() : 0.0;
    double last(int fromEnd) => at(n - fromEnd);

    if (op == 'q') {
      gstack.add(gs.copy());
      return;
    }
    if (op == 'Q') {
      if (gstack.isNotEmpty) gs = gstack.removeLast();
      return;
    }
    if (op == 'cm') {
      if (n >= 6) {
        final m = PdfMatrix(last(6), last(5), last(4), last(3), last(2), last(1));
        gs.ctm = m.multiply(gs.ctm);
      }
      return;
    }
    if (op == 'w') {
      if (n >= 1) gs.lineWidth = last(1);
      return;
    }
    if (op == 'm') {
      if (n >= 2) {
        final p = gs.ctm.apply(last(2), last(1));
        currentPath.add(PdfMoveTo(p.$1, p.$2));
        curX = p.$1;
        curY = p.$2;
        startX = curX;
        startY = curY;
      }
      return;
    }
    if (op == 'l') {
      if (n >= 2) {
        final p = gs.ctm.apply(last(2), last(1));
        currentPath.add(PdfLineTo(p.$1, p.$2));
        curX = p.$1;
        curY = p.$2;
      }
      return;
    }
    if (op == 'c') {
      if (n >= 6) {
        final p1 = gs.ctm.apply(last(6), last(5));
        final p2 = gs.ctm.apply(last(4), last(3));
        final p3 = gs.ctm.apply(last(2), last(1));
        currentPath.add(PdfCurveTo(p1.$1, p1.$2, p2.$1, p2.$2, p3.$1, p3.$2));
        curX = p3.$1;
        curY = p3.$2;
      }
      return;
    }
    if (op == 'v') {
      if (n >= 4) {
        final p2 = gs.ctm.apply(last(4), last(3));
        final p3 = gs.ctm.apply(last(2), last(1));
        currentPath.add(PdfCurveTo(curX, curY, p2.$1, p2.$2, p3.$1, p3.$2));
        curX = p3.$1;
        curY = p3.$2;
      }
      return;
    }
    if (op == 'y') {
      if (n >= 4) {
        final p1 = gs.ctm.apply(last(4), last(3));
        final p3 = gs.ctm.apply(last(2), last(1));
        currentPath.add(PdfCurveTo(p1.$1, p1.$2, p3.$1, p3.$2, p3.$1, p3.$2));
        curX = p3.$1;
        curY = p3.$2;
      }
      return;
    }
    if (op == 'h') {
      currentPath.add(const PdfClosePath());
      curX = startX;
      curY = startY;
      return;
    }
    if (op == 're') {
      if (n >= 4) {
        final rx = last(4), ry = last(3), rw = last(2), rh = last(1);
        final p1 = gs.ctm.apply(rx, ry);
        final p2 = gs.ctm.apply(rx + rw, ry);
        final p3 = gs.ctm.apply(rx + rw, ry + rh);
        final p4 = gs.ctm.apply(rx, ry + rh);
        currentPath.add(PdfMoveTo(p1.$1, p1.$2));
        currentPath.add(PdfLineTo(p2.$1, p2.$2));
        currentPath.add(PdfLineTo(p3.$1, p3.$2));
        currentPath.add(PdfLineTo(p4.$1, p4.$2));
        currentPath.add(const PdfClosePath());
        curX = p1.$1;
        curY = p1.$2;
        startX = curX;
        startY = curY;
      }
      return;
    }
    if (op == 'S') {
      _paint(fill: false, stroke: true, evenOdd: false, close: false);
      return;
    }
    if (op == 's') {
      _paint(fill: false, stroke: true, evenOdd: false, close: true);
      return;
    }
    if (op == 'f' || op == 'F') {
      _paint(fill: true, stroke: false, evenOdd: false, close: false);
      return;
    }
    if (op == 'f*') {
      _paint(fill: true, stroke: false, evenOdd: true, close: false);
      return;
    }
    if (op == 'B') {
      _paint(fill: true, stroke: true, evenOdd: false, close: false);
      return;
    }
    if (op == 'B*') {
      _paint(fill: true, stroke: true, evenOdd: true, close: false);
      return;
    }
    if (op == 'b') {
      _paint(fill: true, stroke: true, evenOdd: false, close: true);
      return;
    }
    if (op == 'b*') {
      _paint(fill: true, stroke: true, evenOdd: true, close: true);
      return;
    }
    if (op == 'n') {
      currentPath.clear();
      return;
    }
    if (op == 'W' || op == 'W*') {
      return; // ritaglio: ignorato (limite noto)
    }
    if (op == 'g') {
      if (n >= 1) gs.fillColor = PdfColor(last(1), last(1), last(1));
      return;
    }
    if (op == 'G') {
      if (n >= 1) gs.strokeColor = PdfColor(last(1), last(1), last(1));
      return;
    }
    if (op == 'rg') {
      if (n >= 3) gs.fillColor = PdfColor(last(3), last(2), last(1));
      return;
    }
    if (op == 'RG') {
      if (n >= 3) gs.strokeColor = PdfColor(last(3), last(2), last(1));
      return;
    }
    if (op == 'k') {
      if (n >= 4) gs.fillColor = _cmyk(last(4), last(3), last(2), last(1));
      return;
    }
    if (op == 'K') {
      if (n >= 4) gs.strokeColor = _cmyk(last(4), last(3), last(2), last(1));
      return;
    }
    if (op == 'cs' || op == 'CS' || op == 'gs') {
      return; // spazio colore con nome, o ExtGState: ignorati (limite noto)
    }
    if (op == 'sc' || op == 'scn') {
      _setColorByCount(forFill: true);
      return;
    }
    if (op == 'SC' || op == 'SCN') {
      _setColorByCount(forFill: false);
      return;
    }
    if (op == 'BT') {
      tm = PdfMatrix.identity;
      tlm = PdfMatrix.identity;
      return;
    }
    if (op == 'ET') {
      return;
    }
    if (op == 'Tf') {
      if (n >= 2 && operandStack[n - 2] is PdfName) {
        gs.fontName = (operandStack[n - 2] as PdfName).value;
        gs.fontSize = last(1);
      }
      return;
    }
    if (op == 'Td') {
      if (n >= 2) _textMove(last(2), last(1));
      return;
    }
    if (op == 'TD') {
      if (n >= 2) {
        gs.leading = -last(1);
        _textMove(last(2), last(1));
      }
      return;
    }
    if (op == 'Tm') {
      if (n >= 6) {
        tlm = PdfMatrix(last(6), last(5), last(4), last(3), last(2), last(1));
        tm = tlm;
      }
      return;
    }
    if (op == 'T*') {
      _textMove(0, -gs.leading);
      return;
    }
    if (op == 'Tc') {
      if (n >= 1) gs.charSpace = last(1);
      return;
    }
    if (op == 'Tw') {
      if (n >= 1) gs.wordSpace = last(1);
      return;
    }
    if (op == 'Tz') {
      if (n >= 1) gs.hScale = last(1) / 100.0;
      return;
    }
    if (op == 'TL') {
      if (n >= 1) gs.leading = last(1);
      return;
    }
    if (op == 'Ts') {
      if (n >= 1) gs.textRise = last(1);
      return;
    }
    if (op == 'Tr') {
      if (n >= 1) gs.renderMode = last(1).toInt();
      return;
    }
    if (op == 'Tj') {
      if (n >= 1 && operandStack[n - 1] is String) _showText(operandStack[n - 1] as String);
      return;
    }
    if (op == 'TJ') {
      if (n >= 1 && operandStack[n - 1] is List) _showTextArray(operandStack[n - 1] as List<Object?>);
      return;
    }
    if (op == "'") {
      _textMove(0, -gs.leading);
      if (n >= 1 && operandStack[n - 1] is String) _showText(operandStack[n - 1] as String);
      return;
    }
    if (op == '"') {
      if (n >= 3) {
        gs.wordSpace = last(3);
        gs.charSpace = last(2);
        _textMove(0, -gs.leading);
        if (operandStack[n - 1] is String) _showText(operandStack[n - 1] as String);
      }
      return;
    }
    if (op == 'Do') {
      return; // XObject (immagini/form): non disegnato, limite noto
    }
    // qualunque altro operatore (tratteggio, stile delle giunzioni,
    // rendering intent, marcatori di contenuto, ecc.): ignorato.
  }

  void _paint({required bool fill, required bool stroke, required bool evenOdd, required bool close}) {
    if (currentPath.isNotEmpty) {
      final cmds = close ? [...currentPath, const PdfClosePath()] : List<PdfPathCmd>.from(currentPath);
      ops.add(PdfPathOp(
        commands: cmds,
        fill: fill,
        stroke: stroke,
        fillColor: gs.fillColor,
        strokeColor: gs.strokeColor,
        strokeWidth: gs.lineWidth,
        evenOdd: evenOdd,
      ));
    }
    currentPath.clear();
  }

  PdfColor _cmyk(double c, double m, double y, double k) =>
      PdfColor((1 - c) * (1 - k), (1 - m) * (1 - k), (1 - y) * (1 - k));

  void _setColorByCount({required bool forFill}) {
    final nums = operandStack.whereType<num>().map((v) => v.toDouble()).toList();
    PdfColor? color;
    if (nums.length >= 4) {
      final k = nums[nums.length - 1];
      final y = nums[nums.length - 2];
      final m = nums[nums.length - 3];
      final c = nums[nums.length - 4];
      color = _cmyk(c, m, y, k);
    } else if (nums.length == 3) {
      color = PdfColor(nums[nums.length - 3], nums[nums.length - 2], nums[nums.length - 1]);
    } else if (nums.length == 1) {
      final gVal = nums[nums.length - 1];
      color = PdfColor(gVal, gVal, gVal);
    }
    if (color != null) {
      if (forFill) {
        gs.fillColor = color;
      } else {
        gs.strokeColor = color;
      }
    }
  }

  void _textMove(double tx, double ty) {
    final translate = PdfMatrix(1, 0, 0, 1, tx, ty);
    tlm = translate.multiply(tlm);
    tm = tlm;
  }

  void _advanceTm(double txTextSpace) {
    final translate = PdfMatrix(1, 0, 0, 1, txTextSpace, 0);
    tm = translate.multiply(tm);
  }

  double _estimateAdvance(List<int> codes, _FontInfo info) {
    var total = 0.0;
    for (final code in codes) {
      // lo word-spacing si applica solo al codice singolo 0x20 di un font
      // semplice (1 byte); per i font compositi (2 byte) la specifica PDF lo
      // esclude comunque, e qui non puo' mai capitare per costruzione dato
      // che un codice a 2 byte non vale mai esattamente 0x20.
      final isSpace = code == 0x20;
      // larghezza reale del glyph (da /Widths o /W, in millesimi di em) se
      // nota, altrimenti la larghezza di riserva del font (MissingWidth/DW
      // o, in ultima istanza, la vecchia stima grezza fissa).
      final widthEm = (info.widths?[code] ?? info.defaultWidth) / 1000.0;
      total += widthEm * gs.fontSize + gs.charSpace + (isSpace ? gs.wordSpace : 0.0);
    }
    return total * gs.hScale;
  }

  void _showText(String s) {
    final info = _infoFor(gs.fontName);
    final codes = _decodeCodes(s, info.twoByte);
    _emitTextRun(_mapToUnicode(codes, info), info.hint);
    _advanceTm(_estimateAdvance(codes, info));
  }

  void _showTextArray(List<Object?> arr) {
    final info = _infoFor(gs.fontName);
    for (final item in arr) {
      if (item is String) {
        final codes = _decodeCodes(item, info.twoByte);
        _emitTextRun(_mapToUnicode(codes, info), info.hint);
        _advanceTm(_estimateAdvance(codes, info));
      } else if (item is num) {
        final shift = -(item.toDouble() / 1000.0) * gs.fontSize * gs.hScale;
        _advanceTm(shift);
      }
    }
  }

  /// Spezza i byte grezzi di una stringa Tj/TJ (ogni "carattere" Dart qui
  /// rappresenta gia' un singolo byte 0-255, vedi il commento su [text] in
  /// cima al file) in codici carattere PDF: un byte alla volta per i font
  /// semplici, due byte (big-endian) alla volta per i font compositi
  /// (/Type0), che nella stragrande maggioranza dei PDF reali usano la
  /// codifica Identity-H a 2 byte per codice.
  List<int> _decodeCodes(String s, bool twoByte) {
    final bytes = s.codeUnits;
    if (!twoByte) return bytes;
    final codes = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      codes.add((bytes[i] << 8) | bytes[i + 1]);
    }
    if (bytes.length.isOdd) codes.add(bytes.last); // byte spaiato: caso raro, meglio non perderlo
    return codes;
  }

  /// Rimappa i codici carattere grezzi nel testo Unicode effettivo secondo
  /// la CMap /ToUnicode del font, quando disponibile. Senza una mappa, un
  /// font a 2 byte non ha un modo sensato di essere mostrato come testo (i
  /// codici sono indici in un font subsettato, non caratteri Latin-1): viene
  /// quindi omesso invece di produrre caratteri a caso. Un font a 1 byte
  /// senza mappa mantiene il comportamento storico (byte grezzo come
  /// carattere Latin-1), ragionevole per l'encoding standard piu' comune.
  String _mapToUnicode(List<int> codes, _FontInfo info) {
    final buf = StringBuffer();
    for (final code in codes) {
      final mapped = info.toUnicode?[code];
      if (mapped != null) {
        buf.write(mapped);
      } else if (!info.twoByte) {
        buf.write(String.fromCharCode(code));
      }
    }
    return buf.toString();
  }

  void _emitTextRun(String s, PdfFontHint fontHint) {
    if (s.isEmpty) return;
    if (gs.renderMode == 3 || gs.renderMode == 7) return; // modalità di resa "invisibile"

    // matrice efficace "spazio del glyph -> spazio di pagina": prima la
    // scala di Tfs/Th/Trise, poi la matrice di testo corrente, poi la CTM.
    final fontScaleMatrix = PdfMatrix(gs.fontSize * gs.hScale, 0, 0, gs.fontSize, 0, gs.textRise);
    final effective = fontScaleMatrix.multiply(tm).multiply(gs.ctm);
    final origin = effective.apply(0, 0);
    // angolo del testo nello spazio di pagina (y verso l'alto), misurato
    // dall'asse x positivo in senso antiorario: chi disegna dovrà comporlo
    // con il proprio capovolgimento dell'asse y per il canvas.
    final angle = atan2(effective.b, effective.a);
    final deviceFontSize = sqrt(effective.c * effective.c + effective.d * effective.d);

    ops.add(PdfTextOp(
      x: origin.$1,
      y: origin.$2,
      angle: angle,
      fontSize: deviceFontSize > 0 ? deviceFontSize : gs.fontSize,
      text: s,
      color: gs.fillColor,
      fontHint: fontHint,
    ));
  }

  _FontInfo _infoFor(String? fontName) {
    if (fontName == null) return const _FontInfo(hint: PdfFontHint(), twoByte: false);
    final cached = _fontInfoCache[fontName];
    if (cached != null) return cached;

    var hint = const PdfFontHint();
    var twoByte = false;
    Map<int, String>? toUnicode;
    Map<int, double>? widths;
    var defaultWidth = 500.0;
    try {
      final fontsRaw = resources['Font'];
      final fontsDict = resolve != null ? resolve!(fontsRaw) : fontsRaw;
      if (fontsDict is Map) {
        final fontRaw = fontsDict[fontName];
        final fontDict = resolve != null ? resolve!(fontRaw) : fontRaw;
        if (fontDict is Map) {
          final subtypeRaw = fontDict['Subtype'];
          final subtype = resolve != null ? resolve!(subtypeRaw) : subtypeRaw;
          twoByte = subtype is PdfName && subtype.value == 'Type0';

          final baseFontRaw = fontDict['BaseFont'];
          final baseFont = resolve != null ? resolve!(baseFontRaw) : baseFontRaw;
          final name = baseFont is PdfName ? baseFont.value : '';
          final lower = name.toLowerCase();
          hint = PdfFontHint(
            serif: lower.contains('times') || lower.contains('serif') || lower.contains('georgia'),
            monospace: lower.contains('courier') || lower.contains('mono') || lower.contains('consolas'),
            bold: lower.contains('bold'),
            italic: lower.contains('italic') || lower.contains('oblique'),
          );

          final toUnicodeRaw = fontDict['ToUnicode'];
          final toUnicodeObj = resolve != null ? resolve!(toUnicodeRaw) : toUnicodeRaw;
          if (toUnicodeObj is PdfStream) {
            final cmapBytes = decodePdfStream(toUnicodeObj);
            final cmapText = latin1.decode(cmapBytes, allowInvalid: true);
            toUnicode = _parseToUnicodeCMap(cmapText);
          }

          if (twoByte) {
            // font composito: le larghezze vivono nel CIDFont discendente
            // (/DescendantFonts, un array con un solo elemento), come /DW
            // (larghezza di default, 1000 se assente) e /W (larghezze per
            // singolo CID o per range di CID).
            defaultWidth = 1000.0;
            final descendantsRaw = fontDict['DescendantFonts'];
            final descendants = resolve != null ? resolve!(descendantsRaw) : descendantsRaw;
            if (descendants is List && descendants.isNotEmpty) {
              final cidFontRaw = descendants[0];
              final cidFont = resolve != null ? resolve!(cidFontRaw) : cidFontRaw;
              if (cidFont is Map) {
                final dwRaw = cidFont['DW'];
                final dw = resolve != null ? resolve!(dwRaw) : dwRaw;
                if (dw is num) defaultWidth = dw.toDouble();

                final wRaw = cidFont['W'];
                final wArr = resolve != null ? resolve!(wRaw) : wRaw;
                if (wArr is List) widths = _parseCidWidths(wArr);
              }
            }
          } else {
            // font semplice: /Widths copre i codici da /FirstChar a
            // /LastChar; /MissingWidth (in /FontDescriptor) copre il resto.
            final firstCharRaw = fontDict['FirstChar'];
            final firstChar = resolve != null ? resolve!(firstCharRaw) : firstCharRaw;
            final widthsRaw = fontDict['Widths'];
            final widthsArr = resolve != null ? resolve!(widthsRaw) : widthsRaw;
            if (firstChar is num && widthsArr is List) {
              final start = firstChar.toInt();
              final map = <int, double>{};
              for (var i = 0; i < widthsArr.length; i++) {
                final wRaw = widthsArr[i];
                final w = resolve != null ? resolve!(wRaw) : wRaw;
                if (w is num) map[start + i] = w.toDouble();
              }
              widths = map;
            }

            final descriptorRaw = fontDict['FontDescriptor'];
            final descriptor = resolve != null ? resolve!(descriptorRaw) : descriptorRaw;
            if (descriptor is Map) {
              final missingRaw = descriptor['MissingWidth'];
              final missing = resolve != null ? resolve!(missingRaw) : missingRaw;
              if (missing is num) defaultWidth = missing.toDouble();
            }
          }
        }
      }
    } catch (_) {
      // risoluzione del font fallita: restano i valori di default.
    }
    final info = _FontInfo(
      hint: hint,
      twoByte: twoByte,
      toUnicode: toUnicode,
      widths: widths,
      defaultWidth: defaultWidth,
    );
    _fontInfoCache[fontName] = info;
    return info;
  }

  /// Interpreta il formato compatto dell'array /W di un CIDFont (PDF
  /// 32000-1, §9.7.4.3): una sequenza piatta di voci, ciascuna in una delle
  /// due forme
  /// - `c [w1 w2 ... wn]`: larghezze individuali per i CID consecutivi
  ///   c, c+1, c+2, ...
  /// - `cPrimo cUltimo w`: la stessa larghezza w per tutti i CID
  ///   nell'intervallo [cPrimo, cUltimo].
  Map<int, double> _parseCidWidths(List<Object?> arr) {
    final map = <int, double>{};
    var i = 0;
    while (i < arr.length) {
      final firstRaw = arr[i];
      final first = resolve != null ? resolve!(firstRaw) : firstRaw;
      if (first is! num) {
        i++;
        continue;
      }
      final cStart = first.toInt();
      if (i + 1 >= arr.length) break;
      final secondRaw = arr[i + 1];
      final second = resolve != null ? resolve!(secondRaw) : secondRaw;
      if (second is List) {
        for (var k = 0; k < second.length; k++) {
          final wRaw = second[k];
          final w = resolve != null ? resolve!(wRaw) : wRaw;
          if (w is num) map[cStart + k] = w.toDouble();
        }
        i += 2;
      } else if (second is num && i + 2 < arr.length) {
        final cEnd = second.toInt();
        final thirdRaw = arr[i + 2];
        final third = resolve != null ? resolve!(thirdRaw) : thirdRaw;
        if (third is num) {
          final w = third.toDouble();
          for (var c = cStart; c <= cEnd; c++) {
            map[c] = w;
          }
        }
        i += 3;
      } else {
        i++;
      }
    }
    return map;
  }

  /// Interpreta il piccolo linguaggio delle CMap /ToUnicode (PDF 32000-1,
  /// §9.10.3): blocchi `beginbfchar`/`endbfchar` con coppie
  /// `<codiceSorgente> <testoDestinazione>`, e blocchi
  /// `beginbfrange`/`endbfrange` con terne `<codLo> <codHi> <destBase>` (il
  /// codice di destinazione finale viene incrementato di `codice-codLo`)
  /// oppure `<codLo> <codHi> [<dest0> <dest1> ...]` (una destinazione
  /// esplicita per ciascun codice del range). Tutti i valori sono stringhe
  /// esadecimali; il testo di destinazione è UTF-16BE, come previsto dalla
  /// specifica.
  Map<int, String> _parseToUnicodeCMap(String cmapText) {
    final map = <int, String>{};

    final charBlockRe = RegExp(r'beginbfchar(.*?)endbfchar', dotAll: true);
    final charPairRe = RegExp(r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>');
    for (final block in charBlockRe.allMatches(cmapText)) {
      for (final m in charPairRe.allMatches(block.group(1)!)) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        if (code == null) continue;
        map[code] = _hexToUnicodeString(m.group(2)!);
      }
    }

    final rangeBlockRe = RegExp(r'beginbfrange(.*?)endbfrange', dotAll: true);
    final rangeEntryRe = RegExp(
      r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*(?:<([0-9A-Fa-f]+)>|\[(.*?)\])',
      dotAll: true,
    );
    final arrayItemRe = RegExp(r'<([0-9A-Fa-f]+)>');
    for (final block in rangeBlockRe.allMatches(cmapText)) {
      for (final m in rangeEntryRe.allMatches(block.group(1)!)) {
        final lo = int.tryParse(m.group(1)!, radix: 16);
        final hi = int.tryParse(m.group(2)!, radix: 16);
        if (lo == null || hi == null) continue;
        final singleDst = m.group(3);
        if (singleDst != null) {
          final dstUnits = _hexToUtf16Units(singleDst);
          if (dstUnits.isEmpty) continue;
          final baseUnit = dstUnits.last;
          for (var code = lo; code <= hi; code++) {
            final units = List<int>.from(dstUnits);
            units[units.length - 1] = baseUnit + (code - lo);
            map[code] = String.fromCharCodes(units);
          }
        } else {
          final arrayBody = m.group(4);
          if (arrayBody == null) continue;
          final items = arrayItemRe.allMatches(arrayBody).map((e) => e.group(1)!).toList();
          for (var i = 0; i < items.length && lo + i <= hi; i++) {
            map[lo + i] = _hexToUnicodeString(items[i]);
          }
        }
      }
    }

    return map;
  }

  List<int> _hexToUtf16Units(String hex) {
    // completa a un multiplo di 4 cifre esadecimali (2 byte = 1 unità
    // UTF-16BE): un input malformato/troncato viene riempito con '0' invece
    // di lanciare un'eccezione o perdere l'ultima unità parziale.
    final remainder = hex.length % 4;
    final h = remainder == 0 ? hex : hex.padRight(hex.length + (4 - remainder), '0');
    final units = <int>[];
    for (var i = 0; i + 4 <= h.length; i += 4) {
      final unit = int.tryParse(h.substring(i, i + 4), radix: 16);
      if (unit != null) units.add(unit);
    }
    return units;
  }

  String _hexToUnicodeString(String hex) => String.fromCharCodes(_hexToUtf16Units(hex));
}
