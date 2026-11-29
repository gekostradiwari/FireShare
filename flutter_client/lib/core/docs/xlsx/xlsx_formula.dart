import 'dart:math' as math;

import 'xlsx_model.dart';

/// Motore di calcolo "artigianale" per un sottoinsieme delle formule Excel,
/// limitato allo stesso foglio (niente riferimenti ad altri fogli, niente
/// funzioni di data/ora). Operatori supportati: + - * / ^ (potenza),
/// & (concatenazione testo), confronti = <> < <= > >=. Funzioni: SUM,
/// AVERAGE, MIN, MAX, COUNT, IF, AND, OR, NOT, CONCATENATE, ROUND, ABS, LEN,
/// UPPER, LOWER.
///
/// Una formula che usa sintassi non capita (funzione sconosciuta, nome non
/// riconosciuto, riferimento a un altro foglio con "Foglio2!A1", errori di
/// sintassi) non manda mai in crash il ricalcolo: diventa l'errore
/// "#NAME?", come farebbe Excel per una formula che non riconosce.

/// Valuta il testo di una formula (SENZA il segno «=» iniziale) usando
/// [resolveCell] per il valore corrente di una cella dello stesso foglio
/// (riga/colonna 0-based). Non lancia mai eccezioni.
XlsxValue evaluateXlsxFormula(
  String formulaText,
  XlsxValue Function(int row, int col) resolveCell,
) {
  try {
    final tokens = _Lexer(formulaText).tokenize();
    final parser = _Parser(tokens, resolveCell);
    return parser.parseTopLevel();
  } catch (_) {
    return const XlsxValue.error('#NAME?');
  }
}

/// Ricalcola tutte le celle-formula di [sheet], aggiornando
/// [XlsxCell.cachedValue] sul posto. I riferimenti circolari (diretti o
/// indiretti) vengono rilevati e segnalati con l'errore "#CIRC!": un
/// marcatore nostro (Excel, in questo caso, mostrerebbe un avviso invece di
/// un codice d'errore in cella), usato solo per evitare un ciclo infinito e
/// rendere visibile il problema.
void recalculateXlsxSheet(XlsxSheet sheet) {
  final inProgress = <(int, int)>{};
  final done = <(int, int), XlsxValue>{};

  XlsxValue resolve(int row, int col) {
    final key = (row, col);
    final cached = done[key];
    if (cached != null) return cached;
    final cell = sheet.cellAt(row, col);
    if (cell.type != XlsxCellType.formula) {
      final v = _cellToValue(cell);
      done[key] = v;
      return v;
    }
    if (inProgress.contains(key)) {
      return const XlsxValue.error('#CIRC!');
    }
    inProgress.add(key);
    final v = evaluateXlsxFormula(cell.formula ?? '', resolve);
    inProgress.remove(key);
    done[key] = v;
    return v;
  }

  for (final rowEntry in sheet.sortedRows) {
    for (final colEntry in rowEntry.value) {
      final cell = colEntry.value;
      if (cell.type == XlsxCellType.formula) {
        cell.cachedValue = resolve(rowEntry.key, colEntry.key).asCachedValue;
      }
    }
  }
}

enum _VKind { number, text, boolean, error, range }

/// Un valore calcolato dal motore formule: numero, testo, booleano, errore
/// (codice come "#DIV/0!", sempre in inglese: è così che Excel li salva nel
/// file, a prescindere dalla lingua dell'interfaccia) oppure, solo
/// internamente durante la valutazione di una funzione, un intervallo di
/// valori.
class XlsxValue {
  const XlsxValue.number(double v)
      : _kind = _VKind.number,
        _number = v,
        _text = null,
        _bool = null,
        _errorCode = null,
        _range = null;

  const XlsxValue.text(String v)
      : _kind = _VKind.text,
        _number = null,
        _text = v,
        _bool = null,
        _errorCode = null,
        _range = null;

  const XlsxValue.boolean(bool v)
      : _kind = _VKind.boolean,
        _number = null,
        _text = null,
        _bool = v,
        _errorCode = null,
        _range = null;

  const XlsxValue.error(String code)
      : _kind = _VKind.error,
        _number = null,
        _text = null,
        _bool = null,
        _errorCode = code,
        _range = null;

  XlsxValue.range(List<XlsxValue> values)
      : _kind = _VKind.range,
        _number = null,
        _text = null,
        _bool = null,
        _errorCode = null,
        _range = values;

  final _VKind _kind;
  final double? _number;
  final String? _text;
  final bool? _bool;
  final String? _errorCode;
  final List<XlsxValue>? _range;

  bool get isError => _kind == _VKind.error;
  bool get isRange => _kind == _VKind.range;
  String? get errorCode => _errorCode;

  /// Riduce un intervallo a un solo valore (la prima cella), come fa Excel
  /// quando un contesto scalare riceve un intervallo.
  XlsxValue get asScalar {
    if (_kind != _VKind.range) return this;
    final r = _range!;
    if (r.isEmpty) return const XlsxValue.error('#VALUE!');
    return r.first.asScalar;
  }

  /// Testo da mostrare all'utente.
  String get displayText {
    final s = asScalar;
    switch (s._kind) {
      case _VKind.number:
        return formatXlsxNumber(s._number!);
      case _VKind.text:
        return s._text!;
      case _VKind.boolean:
        return s._bool! ? 'VERO' : 'FALSO';
      case _VKind.error:
        return s._errorCode!;
      case _VKind.range:
        return ''; // non raggiungibile: asScalar l'ha già risolto
    }
  }

  /// Valore da salvare in [XlsxCell.cachedValue] (double/String/bool, o il
  /// codice d'errore come String).
  Object? get asCachedValue {
    final s = asScalar;
    switch (s._kind) {
      case _VKind.number:
        return s._number;
      case _VKind.text:
        return s._text;
      case _VKind.boolean:
        return s._bool;
      case _VKind.error:
        return s._errorCode;
      case _VKind.range:
        return null; // non raggiungibile: asScalar l'ha già risolto
    }
  }
}

XlsxValue _cellToValue(XlsxCell cell) {
  switch (cell.type) {
    case XlsxCellType.empty:
      return const XlsxValue.number(0); // cella vuota = 0 nei calcoli, come in Excel
    case XlsxCellType.number:
      return XlsxValue.number(cell.value as double);
    case XlsxCellType.text:
      return XlsxValue.text(cell.value as String);
    case XlsxCellType.boolean:
      return XlsxValue.boolean(cell.value as bool);
    case XlsxCellType.error:
      return XlsxValue.error(cell.value as String? ?? '#ERRORE!');
    case XlsxCellType.formula:
      final cached = cell.cachedValue;
      if (cached is double) return XlsxValue.number(cached);
      if (cached is bool) return XlsxValue.boolean(cached);
      if (cached is String) return XlsxValue.text(cached);
      return const XlsxValue.number(0);
  }
}

double? _asNumber(XlsxValue v) {
  final s = v.asScalar;
  if (s.isError) return null;
  if (s._kind == _VKind.number) return s._number;
  if (s._kind == _VKind.boolean) return s._bool! ? 1.0 : 0.0;
  if (s._kind == _VKind.text) return double.tryParse(s._text!.trim());
  return null;
}

bool? _asBool(XlsxValue v) {
  final s = v.asScalar;
  if (s.isError) return null;
  if (s._kind == _VKind.boolean) return s._bool;
  if (s._kind == _VKind.number) return s._number != 0;
  if (s._kind == _VKind.text) {
    final up = s._text!.trim().toUpperCase();
    if (up == 'TRUE' || up == 'VERO') return true;
    if (up == 'FALSE' || up == 'FALSO') return false;
    return null;
  }
  return null;
}

Iterable<XlsxValue> _flatten(XlsxValue v) => v._kind == _VKind.range ? v._range! : [v];

XlsxValue _arith(String op, XlsxValue aRaw, XlsxValue bRaw) {
  final a = aRaw.asScalar;
  final b = bRaw.asScalar;
  if (a.isError) return a;
  if (b.isError) return b;
  final x = _asNumber(a);
  final y = _asNumber(b);
  if (x == null || y == null) return const XlsxValue.error('#VALUE!');
  switch (op) {
    case '+':
      return XlsxValue.number(x + y);
    case '-':
      return XlsxValue.number(x - y);
    case '*':
      return XlsxValue.number(x * y);
    case '/':
      if (y == 0) return const XlsxValue.error('#DIV/0!');
      return XlsxValue.number(x / y);
    case '^':
      return XlsxValue.number(math.pow(x, y).toDouble());
    default:
      return const XlsxValue.error('#VALUE!');
  }
}

XlsxValue _applyComparison(_TokType op, XlsxValue aRaw, XlsxValue bRaw) {
  final a = aRaw.asScalar;
  final b = bRaw.asScalar;
  if (a.isError) return a;
  if (b.isError) return b;
  final an = _asNumber(a);
  final bn = _asNumber(b);
  final int cmp;
  if (an != null && bn != null) {
    cmp = an.compareTo(bn);
  } else {
    cmp = a.displayText.toUpperCase().compareTo(b.displayText.toUpperCase());
  }
  switch (op) {
    case _TokType.eq:
      return XlsxValue.boolean(cmp == 0);
    case _TokType.ne:
      return XlsxValue.boolean(cmp != 0);
    case _TokType.lt:
      return XlsxValue.boolean(cmp < 0);
    case _TokType.le:
      return XlsxValue.boolean(cmp <= 0);
    case _TokType.gt:
      return XlsxValue.boolean(cmp > 0);
    case _TokType.ge:
      return XlsxValue.boolean(cmp >= 0);
    default:
      return const XlsxValue.error('#VALUE!');
  }
}

class _FormulaError implements Exception {
  _FormulaError(this.message);
  final String message;
  @override
  String toString() => message;
}

enum _TokType {
  number,
  string,
  ident,
  ref,
  plus,
  minus,
  star,
  slash,
  caret,
  amp,
  lparen,
  rparen,
  comma,
  colon,
  eq,
  ne,
  lt,
  le,
  gt,
  ge,
  eof,
}

class _Token {
  _Token(this.type, this.text, [this.numberValue]);
  final _TokType type;
  final String text;
  final double? numberValue;
}

class _Lexer {
  _Lexer(this.src);
  final String src;
  int pos = 0;

  List<_Token> tokenize() {
    final tokens = <_Token>[];
    while (true) {
      _skipSpaces();
      if (pos >= src.length) {
        tokens.add(_Token(_TokType.eof, ''));
        break;
      }
      final c = src[pos];
      if (c == '"') {
        tokens.add(_readString());
        continue;
      }
      if (_isDigit(c) || (c == '.' && pos + 1 < src.length && _isDigit(src[pos + 1]))) {
        tokens.add(_readNumber());
        continue;
      }
      if (_isAlpha(c) || c == r'$') {
        tokens.add(_readIdentOrRef());
        continue;
      }
      switch (c) {
        case '+':
          pos++;
          tokens.add(_Token(_TokType.plus, '+'));
          break;
        case '-':
          pos++;
          tokens.add(_Token(_TokType.minus, '-'));
          break;
        case '*':
          pos++;
          tokens.add(_Token(_TokType.star, '*'));
          break;
        case '/':
          pos++;
          tokens.add(_Token(_TokType.slash, '/'));
          break;
        case '^':
          pos++;
          tokens.add(_Token(_TokType.caret, '^'));
          break;
        case '&':
          pos++;
          tokens.add(_Token(_TokType.amp, '&'));
          break;
        case '(':
          pos++;
          tokens.add(_Token(_TokType.lparen, '('));
          break;
        case ')':
          pos++;
          tokens.add(_Token(_TokType.rparen, ')'));
          break;
        case ',':
          pos++;
          tokens.add(_Token(_TokType.comma, ','));
          break;
        case ':':
          pos++;
          tokens.add(_Token(_TokType.colon, ':'));
          break;
        case '=':
          pos++;
          tokens.add(_Token(_TokType.eq, '='));
          break;
        case '<':
          pos++;
          if (pos < src.length && src[pos] == '>') {
            pos++;
            tokens.add(_Token(_TokType.ne, '<>'));
          } else if (pos < src.length && src[pos] == '=') {
            pos++;
            tokens.add(_Token(_TokType.le, '<='));
          } else {
            tokens.add(_Token(_TokType.lt, '<'));
          }
          break;
        case '>':
          pos++;
          if (pos < src.length && src[pos] == '=') {
            pos++;
            tokens.add(_Token(_TokType.ge, '>='));
          } else {
            tokens.add(_Token(_TokType.gt, '>'));
          }
          break;
        default:
          throw _FormulaError('Carattere non valido: "$c"');
      }
    }
    return tokens;
  }

  void _skipSpaces() {
    while (pos < src.length &&
        (src[pos] == ' ' || src[pos] == '\t' || src[pos] == '\n' || src[pos] == '\r')) {
      pos++;
    }
  }

  static bool _isDigit(String c) {
    final u = c.codeUnitAt(0);
    return u >= 48 && u <= 57;
  }

  static bool _isAlpha(String c) {
    final u = c.codeUnitAt(0);
    return (u >= 65 && u <= 90) || (u >= 97 && u <= 122);
  }

  _Token _readNumber() {
    final start = pos;
    while (pos < src.length && _isDigit(src[pos])) {
      pos++;
    }
    if (pos < src.length && src[pos] == '.') {
      pos++;
      while (pos < src.length && _isDigit(src[pos])) {
        pos++;
      }
    }
    final text = src.substring(start, pos);
    final value = double.tryParse(text);
    if (value == null) throw _FormulaError('Numero non valido: $text');
    return _Token(_TokType.number, text, value);
  }

  _Token _readString() {
    pos++; // salta la virgoletta iniziale
    final buf = StringBuffer();
    while (true) {
      if (pos >= src.length) throw _FormulaError('Stringa non terminata');
      final c = src[pos];
      if (c == '"') {
        if (pos + 1 < src.length && src[pos + 1] == '"') {
          buf.write('"');
          pos += 2;
          continue;
        }
        pos++;
        break;
      }
      buf.write(c);
      pos++;
    }
    return _Token(_TokType.string, buf.toString());
  }

  String _readIdentOrRefRaw() {
    final start = pos;
    if (pos < src.length && src[pos] == r'$') pos++;
    while (pos < src.length && _isAlpha(src[pos])) {
      pos++;
    }
    if (pos < src.length && src[pos] == r'$') pos++;
    while (pos < src.length && _isDigit(src[pos])) {
      pos++;
    }
    return src.substring(start, pos);
  }

  _Token _readIdentOrRef() {
    final raw = _readIdentOrRefRaw();
    if (raw.isEmpty) throw _FormulaError('Simbolo "\$" inatteso');
    final hasDigit = raw.codeUnits.any((u) => u >= 48 && u <= 57);
    final hasAlpha = raw.codeUnits.any((u) => (u >= 65 && u <= 90) || (u >= 97 && u <= 122));
    if (hasDigit && hasAlpha) {
      return _Token(_TokType.ref, raw);
    }
    return _Token(_TokType.ident, raw);
  }
}

class _Parser {
  _Parser(this._tokens, this._resolver);
  final List<_Token> _tokens;
  final XlsxValue Function(int row, int col) _resolver;
  int _pos = 0;

  _Token get _cur => _tokens[_pos];
  void _advance() => _pos++;
  bool _check(_TokType t) => _cur.type == t;
  void _expect(_TokType t, String what) {
    if (!_check(t)) throw _FormulaError('Atteso $what');
    _advance();
  }

  XlsxValue parseTopLevel() {
    final v = _comparison();
    if (!_check(_TokType.eof)) {
      throw _FormulaError('Testo in eccesso dopo la formula');
    }
    return v.asScalar;
  }

  XlsxValue _comparison() {
    var left = _concat();
    while (true) {
      final t = _cur.type;
      final isCompare = t == _TokType.eq ||
          t == _TokType.ne ||
          t == _TokType.lt ||
          t == _TokType.le ||
          t == _TokType.gt ||
          t == _TokType.ge;
      if (!isCompare) break;
      _advance();
      final right = _concat();
      left = _applyComparison(t, left, right);
    }
    return left;
  }

  XlsxValue _concat() {
    var left = _additive();
    while (_check(_TokType.amp)) {
      _advance();
      final right = _additive();
      left = XlsxValue.text(left.displayText + right.displayText);
    }
    return left;
  }

  XlsxValue _additive() {
    var left = _multiplicative();
    while (_check(_TokType.plus) || _check(_TokType.minus)) {
      final isPlus = _check(_TokType.plus);
      _advance();
      final right = _multiplicative();
      left = _arith(isPlus ? '+' : '-', left, right);
    }
    return left;
  }

  XlsxValue _multiplicative() {
    var left = _power();
    while (_check(_TokType.star) || _check(_TokType.slash)) {
      final isMul = _check(_TokType.star);
      _advance();
      final right = _power();
      left = _arith(isMul ? '*' : '/', left, right);
    }
    return left;
  }

  XlsxValue _power() {
    final base = _unary();
    if (_check(_TokType.caret)) {
      _advance();
      final exp = _power(); // associa a destra
      return _arith('^', base, exp);
    }
    return base;
  }

  XlsxValue _unary() {
    if (_check(_TokType.minus)) {
      _advance();
      final v = _unary().asScalar;
      if (v.isError) return v;
      final n = _asNumber(v);
      if (n == null) return const XlsxValue.error('#VALUE!');
      return XlsxValue.number(-n);
    }
    if (_check(_TokType.plus)) {
      _advance();
      return _unary();
    }
    return _atom();
  }

  XlsxValue _atom() {
    if (_check(_TokType.number)) {
      final v = _cur.numberValue!;
      _advance();
      return XlsxValue.number(v);
    }
    if (_check(_TokType.string)) {
      final v = _cur.text;
      _advance();
      return XlsxValue.text(v);
    }
    if (_check(_TokType.ref)) {
      final raw1 = _cur.text;
      _advance();
      if (_check(_TokType.colon)) {
        _advance();
        if (!_check(_TokType.ref)) {
          throw _FormulaError('Atteso un riferimento dopo ":"');
        }
        final raw2 = _cur.text;
        _advance();
        final range = XlsxRef.parseRange('$raw1:$raw2');
        if (range == null) {
          throw _FormulaError('Intervallo non valido: $raw1:$raw2');
        }
        return _resolveRange(range.$1, range.$2, range.$3, range.$4);
      }
      final cell = XlsxRef.parseCellRef(raw1);
      if (cell == null) {
        throw _FormulaError('Riferimento non valido: $raw1');
      }
      return _resolver(cell.$1, cell.$2);
    }
    if (_check(_TokType.ident)) {
      final name = _cur.text.toUpperCase();
      _advance();
      if (name == 'TRUE') return const XlsxValue.boolean(true);
      if (name == 'FALSE') return const XlsxValue.boolean(false);
      if (_check(_TokType.lparen)) {
        return _callFunction(name);
      }
      throw _FormulaError('Nome non riconosciuto: $name');
    }
    if (_check(_TokType.lparen)) {
      _advance();
      final v = _comparison();
      _expect(_TokType.rparen, '")"');
      return v;
    }
    throw _FormulaError('Espressione attesa');
  }

  XlsxValue _resolveRange(int r0, int c0, int r1, int c1) {
    final values = <XlsxValue>[];
    for (var r = r0; r <= r1; r++) {
      for (var c = c0; c <= c1; c++) {
        values.add(_resolver(r, c));
      }
    }
    return XlsxValue.range(values);
  }

  XlsxValue _callFunction(String name) {
    _expect(_TokType.lparen, '"("');
    final args = <XlsxValue>[];
    if (!_check(_TokType.rparen)) {
      args.add(_comparison());
      while (_check(_TokType.comma)) {
        _advance();
        args.add(_comparison());
      }
    }
    _expect(_TokType.rparen, '")"');
    return _evalFunction(name, args);
  }

  XlsxValue _evalFunction(String name, List<XlsxValue> args) {
    switch (name) {
      case 'SUM':
        {
          var total = 0.0;
          for (final a in args) {
            for (final v in _flatten(a)) {
              if (v.isError) return v;
              total += _asNumber(v) ?? 0;
            }
          }
          return XlsxValue.number(total);
        }
      case 'AVERAGE':
        {
          var total = 0.0;
          var count = 0;
          for (final a in args) {
            for (final v in _flatten(a)) {
              if (v.isError) return v;
              final n = _asNumber(v);
              if (n != null) {
                total += n;
                count++;
              }
            }
          }
          if (count == 0) return const XlsxValue.error('#DIV/0!');
          return XlsxValue.number(total / count);
        }
      case 'MIN':
        {
          double? best;
          for (final a in args) {
            for (final v in _flatten(a)) {
              if (v.isError) return v;
              final n = _asNumber(v);
              if (n != null && (best == null || n < best)) best = n;
            }
          }
          return XlsxValue.number(best ?? 0);
        }
      case 'MAX':
        {
          double? best;
          for (final a in args) {
            for (final v in _flatten(a)) {
              if (v.isError) return v;
              final n = _asNumber(v);
              if (n != null && (best == null || n > best)) best = n;
            }
          }
          return XlsxValue.number(best ?? 0);
        }
      case 'COUNT':
        {
          var count = 0;
          for (final a in args) {
            for (final v in _flatten(a)) {
              if (_asNumber(v) != null) count++;
            }
          }
          return XlsxValue.number(count.toDouble());
        }
      case 'IF':
        {
          if (args.isEmpty) return const XlsxValue.error('#VALUE!');
          final cond = _asBool(args[0]);
          if (cond == null) return const XlsxValue.error('#VALUE!');
          if (cond) {
            return args.length > 1 ? args[1] : const XlsxValue.boolean(true);
          }
          return args.length > 2 ? args[2] : const XlsxValue.boolean(false);
        }
      case 'AND':
        {
          var result = true;
          for (final a in args) {
            for (final v in _flatten(a)) {
              final b = _asBool(v);
              if (b == null) return const XlsxValue.error('#VALUE!');
              result = result && b;
            }
          }
          return XlsxValue.boolean(result);
        }
      case 'OR':
        {
          var result = false;
          for (final a in args) {
            for (final v in _flatten(a)) {
              final b = _asBool(v);
              if (b == null) return const XlsxValue.error('#VALUE!');
              result = result || b;
            }
          }
          return XlsxValue.boolean(result);
        }
      case 'NOT':
        {
          if (args.length != 1) return const XlsxValue.error('#VALUE!');
          final b = _asBool(args[0]);
          if (b == null) return const XlsxValue.error('#VALUE!');
          return XlsxValue.boolean(!b);
        }
      case 'CONCATENATE':
        {
          final buf = StringBuffer();
          for (final a in args) {
            for (final v in _flatten(a)) {
              buf.write(v.displayText);
            }
          }
          return XlsxValue.text(buf.toString());
        }
      case 'ROUND':
        {
          if (args.length != 2) return const XlsxValue.error('#VALUE!');
          final n = _asNumber(args[0]);
          final d = _asNumber(args[1]);
          if (n == null || d == null) return const XlsxValue.error('#VALUE!');
          final factor = math.pow(10, d.round()).toDouble();
          return XlsxValue.number((n * factor).round() / factor);
        }
      case 'ABS':
        {
          if (args.length != 1) return const XlsxValue.error('#VALUE!');
          final n = _asNumber(args[0]);
          if (n == null) return const XlsxValue.error('#VALUE!');
          return XlsxValue.number(n.abs());
        }
      case 'LEN':
        {
          if (args.length != 1) return const XlsxValue.error('#VALUE!');
          return XlsxValue.number(args[0].displayText.length.toDouble());
        }
      case 'UPPER':
        {
          if (args.length != 1) return const XlsxValue.error('#VALUE!');
          return XlsxValue.text(args[0].displayText.toUpperCase());
        }
      case 'LOWER':
        {
          if (args.length != 1) return const XlsxValue.error('#VALUE!');
          return XlsxValue.text(args[0].displayText.toLowerCase());
        }
      default:
        return const XlsxValue.error('#NAME?');
    }
  }
}
