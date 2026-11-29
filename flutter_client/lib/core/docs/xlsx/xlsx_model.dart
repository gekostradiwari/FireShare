/// Modello "artigianale" di un foglio di calcolo Excel (.xlsx), scritto da
/// zero per FireShare. Copre: più fogli, celle di testo/numero/booleano,
/// formule (lette/scritte come testo grezzo + ultimo valore calcolato, e
/// ricalcolabili nello stesso foglio dal nostro motore in
/// `xlsx_formula.dart`), stili di base (grassetto/corsivo/sottolineato,
/// colore testo/sfondo, allineamento, formato numero), larghezza colonne,
/// altezza righe, celle unite.
///
/// Semplificazioni deliberate:
/// - Nessun tipo data/ora nativo: Excel salva le date come numeri seriali
///   (giorni dal 1899-12-30, con la nota "bug" dell'anno bisestile 1900); qui
///   restano numeri, non li convertiamo in [DateTime] né li formattiamo come
///   data nell'editor.
/// - Le formule del nostro motore non vedono altri fogli e non includono
///   funzioni di data/ora: una formula con riferimento a un altro foglio
///   viene comunque letta/scritta per intero (compatibile con Excel), ma il
///   nostro ricalcolo la segnala come errore finché non viene aperta altrove.

enum XlsxCellType { empty, number, text, boolean, formula, error }

enum XlsxHAlign { left, center, right }

enum XlsxVAlign { top, middle, bottom }

/// Stile di una cella. Immutabile; `==`/`hashCode` servono a deduplicare gli
/// stili quando si scrive `xl/styles.xml` (celle con lo stesso stile
/// condividono lo stesso indice).
class XlsxCellStyle {
  const XlsxCellStyle({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.fontColorHex,
    this.fillColorHex,
    this.hAlign,
    this.vAlign,
    this.numberFormat,
  });

  final bool bold;
  final bool italic;
  final bool underline;
  final String? fontColorHex; // "RRGGBB", null = colore di default
  final String? fillColorHex; // "RRGGBB", null = nessun riempimento
  final XlsxHAlign? hAlign;
  final XlsxVAlign? vAlign;
  final String? numberFormat; // codice formato OOXML grezzo (es. "0.00", "0%")

  bool get isDefault =>
      !bold &&
      !italic &&
      !underline &&
      fontColorHex == null &&
      fillColorHex == null &&
      hAlign == null &&
      vAlign == null &&
      numberFormat == null;

  XlsxCellStyle copyWith({
    bool? bold,
    bool? italic,
    bool? underline,
    String? fontColorHex,
    bool clearFontColor = false,
    String? fillColorHex,
    bool clearFillColor = false,
    XlsxHAlign? hAlign,
    bool clearHAlign = false,
    XlsxVAlign? vAlign,
    bool clearVAlign = false,
    String? numberFormat,
    bool clearNumberFormat = false,
  }) {
    return XlsxCellStyle(
      bold: bold ?? this.bold,
      italic: italic ?? this.italic,
      underline: underline ?? this.underline,
      fontColorHex: clearFontColor ? null : (fontColorHex ?? this.fontColorHex),
      fillColorHex: clearFillColor ? null : (fillColorHex ?? this.fillColorHex),
      hAlign: clearHAlign ? null : (hAlign ?? this.hAlign),
      vAlign: clearVAlign ? null : (vAlign ?? this.vAlign),
      numberFormat: clearNumberFormat ? null : (numberFormat ?? this.numberFormat),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is XlsxCellStyle &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.fontColorHex == fontColorHex &&
      other.fillColorHex == fillColorHex &&
      other.hAlign == hAlign &&
      other.vAlign == vAlign &&
      other.numberFormat == numberFormat;

  @override
  int get hashCode => Object.hash(
        bold,
        italic,
        underline,
        fontColorHex,
        fillColorHex,
        hAlign,
        vAlign,
        numberFormat,
      );
}

/// Una cella. `type`/`value`/`formula`/`cachedValue`/`style` sono mutabili:
/// l'editor modifica la cella sul posto.
class XlsxCell {
  XlsxCell.empty({this.style = const XlsxCellStyle()})
      : type = XlsxCellType.empty,
        value = null,
        formula = null,
        cachedValue = null;

  XlsxCell.text(String v, {this.style = const XlsxCellStyle()})
      : type = XlsxCellType.text,
        value = v,
        formula = null,
        cachedValue = null;

  XlsxCell.number(double v, {this.style = const XlsxCellStyle()})
      : type = XlsxCellType.number,
        value = v,
        formula = null,
        cachedValue = null;

  XlsxCell.boolean(bool v, {this.style = const XlsxCellStyle()})
      : type = XlsxCellType.boolean,
        value = v,
        formula = null,
        cachedValue = null;

  /// [formula] è il testo SENZA il segno «=» iniziale. [cachedValue] è
  /// l'ultimo valore noto (double/String/bool), mostrato finché la cella non
  /// viene ricalcolata.
  XlsxCell.formulaCell(String formula, {Object? cachedValue, this.style = const XlsxCellStyle()})
      : type = XlsxCellType.formula,
        value = null,
        formula = formula,
        cachedValue = cachedValue;

  /// Valore d'errore (es. "#DIV/0!", "#VALUE!"), come nel file di origine o
  /// prodotto dal nostro motore formule nel ricalcolo.
  XlsxCell.error(String code, {this.style = const XlsxCellStyle()})
      : type = XlsxCellType.error,
        value = code,
        formula = null,
        cachedValue = null;

  XlsxCellType type;
  Object? value; // String | double | bool, secondo [type]
  String? formula;
  Object? cachedValue;
  XlsxCellStyle style;

  bool get isEmpty => type == XlsxCellType.empty;

  /// Valore "attuale" per calcoli/visualizzazione: per le formule è l'ultimo
  /// valore calcolato noto.
  Object? get effectiveValue => type == XlsxCellType.formula ? cachedValue : value;

  /// Testo modificabile (quello che si vedrebbe in una barra della formula):
  /// per le formule è "=testo", altrimenti il valore come stringa.
  String get editableText {
    switch (type) {
      case XlsxCellType.empty:
        return '';
      case XlsxCellType.text:
        return value as String? ?? '';
      case XlsxCellType.number:
        return formatXlsxNumber(value as double);
      case XlsxCellType.boolean:
        return (value as bool) ? 'VERO' : 'FALSO';
      case XlsxCellType.formula:
        return '=${formula ?? ''}';
      case XlsxCellType.error:
        return value as String? ?? '#ERRORE!';
    }
  }
}

/// Converte un numero in testo senza decimali inutili (es. 3.0 -> "3"),
/// usata sia per mostrare celle numeriche sia per i risultati del motore
/// formule.
String formatXlsxNumber(double v) {
  if (v.isFinite && v == v.roundToDouble() && v.abs() < 1e15) {
    return v.toInt().toString();
  }
  return v.toString();
}

class XlsxMergedRange {
  const XlsxMergedRange({
    required this.startRow,
    required this.startCol,
    required this.endRow,
    required this.endCol,
  });

  final int startRow, startCol, endRow, endCol; // 0-based, inclusivi

  bool contains(int row, int col) =>
      row >= startRow && row <= endRow && col >= startCol && col <= endCol;

  bool get isSingleCell => startRow == endRow && startCol == endCol;
}

/// Un foglio. Le celle sono sparse: [cellAt] restituisce una cella vuota al
/// volo per le posizioni non presenti, senza occupare memoria per loro.
class XlsxSheet {
  XlsxSheet(this.name);

  String name;
  final Map<int, Map<int, XlsxCell>> _cells = {};

  /// Larghezza colonna nell'unità "Excel" originale (circa: numero di
  /// caratteri del font di default): tenuta così com'è per non perdere
  /// precisione nelle colonne non toccate dal nostro editor.
  /// colIndex -> larghezza.
  final Map<int, double> columnWidths = {};

  /// Altezza riga in punti. rowIndex -> altezza.
  final Map<int, double> rowHeights = {};

  final List<XlsxMergedRange> merges = [];

  XlsxCell cellAt(int row, int col) => _cells[row]?[col] ?? XlsxCell.empty();

  void setCell(int row, int col, XlsxCell cell) {
    if (cell.isEmpty && cell.style.isDefault) {
      _cells[row]?.remove(col);
      return;
    }
    (_cells[row] ??= {})[col] = cell;
  }

  /// Toglie del tutto una cella dal modello sparso (non la svuota soltanto:
  /// non rimane nemmeno uno stile salvato per quella posizione).
  void clearCell(int row, int col) => _cells[row]?.remove(col);

  /// Indice di riga più alto con almeno una cella non vuota, o -1 se il
  /// foglio è del tutto vuoto.
  int get maxRowIndex {
    var max = -1;
    for (final entry in _cells.entries) {
      if (entry.value.isEmpty) continue;
      if (entry.key > max) max = entry.key;
    }
    return max;
  }

  int get maxColIndex {
    var max = -1;
    for (final row in _cells.values) {
      for (final col in row.keys) {
        if (col > max) max = col;
      }
    }
    return max;
  }

  /// Righe non vuote, in ordine, con le loro celle (anch'esse in ordine di
  /// colonna): usato dallo scrittore per emettere solo righe/celle reali.
  List<MapEntry<int, List<MapEntry<int, XlsxCell>>>> get sortedRows {
    final rowKeys = _cells.keys.toList()..sort();
    return [
      for (final r in rowKeys)
        if (_cells[r]!.isNotEmpty)
          MapEntry(r, (_cells[r]!.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))),
    ];
  }
}

class XlsxWorkbook {
  XlsxWorkbook({required this.sheets}) : assert(sheets.isNotEmpty);

  final List<XlsxSheet> sheets;

  factory XlsxWorkbook.empty() => XlsxWorkbook(sheets: [XlsxSheet('Foglio1')]);
}

class XlsxFormatException implements Exception {
  const XlsxFormatException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Utilità per indirizzi di cella in stile "A1", condivise da lettore,
/// scrittore e motore formule.
class XlsxRef {
  const XlsxRef._();

  /// Indice colonna 0-based -> lettere ("A", "B", … "Z", "AA", …).
  static String colLetters(int col0) {
    var n = col0 + 1;
    var s = '';
    while (n > 0) {
      final rem = (n - 1) % 26;
      s = String.fromCharCode(65 + rem) + s;
      n = (n - 1) ~/ 26;
    }
    return s;
  }

  /// Lettere colonna -> indice 0-based, o -1 se non sono solo lettere A-Z.
  static int colIndex(String letters) {
    var n = 0;
    for (final code in letters.codeUnits) {
      int c;
      if (code >= 65 && code <= 90) {
        c = code - 65 + 1;
      } else if (code >= 97 && code <= 122) {
        c = code - 97 + 1;
      } else {
        return -1;
      }
      n = n * 26 + c;
    }
    return n - 1;
  }

  static String cellRef(int row0, int col0) => '${colLetters(col0)}${row0 + 1}';

  static final RegExp _cellRefPattern = RegExp(r'^\$?([A-Za-z]+)\$?(\d+)$');

  /// "B3" (o "$B$3") -> (row0, col0), o null se non è un riferimento valido.
  static (int, int)? parseCellRef(String ref) {
    final m = _cellRefPattern.firstMatch(ref.trim());
    if (m == null) return null;
    final col = colIndex(m.group(1)!);
    if (col < 0) return null;
    final row = int.tryParse(m.group(2)!);
    if (row == null || row < 1) return null;
    return (row - 1, col);
  }

  /// "A1:B2" -> (startRow0, startCol0, endRow0, endCol0), normalizzato così
  /// che start <= end; null se non è un intervallo di due celle valide.
  static (int, int, int, int)? parseRange(String ref) {
    final parts = ref.split(':');
    if (parts.length != 2) return null;
    final a = parseCellRef(parts[0]);
    final b = parseCellRef(parts[1]);
    if (a == null || b == null) return null;
    final r0 = a.$1 <= b.$1 ? a.$1 : b.$1;
    final r1 = a.$1 <= b.$1 ? b.$1 : a.$1;
    final c0 = a.$2 <= b.$2 ? a.$2 : b.$2;
    final c1 = a.$2 <= b.$2 ? b.$2 : a.$2;
    return (r0, c0, r1, c1);
  }
}
