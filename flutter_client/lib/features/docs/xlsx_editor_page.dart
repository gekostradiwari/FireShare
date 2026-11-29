import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/docs/xlsx/xlsx_formula.dart';
import '../../core/docs/xlsx/xlsx_model.dart';
import '../../core/docs/xlsx/xlsx_reader.dart';
import '../../core/docs/xlsx/xlsx_writer.dart';

/// Schermata per aprire, visualizzare e modificare un file .xlsx usando il
/// nostro motore artigianale (core/docs/xlsx): una griglia con schede per i
/// fogli, una "barra della formula" per la cella selezionata e una barra
/// degli strumenti di base (grassetto/corsivo/sottolineato, colore di
/// sfondo, formato numero, aggiungi riga/colonna/foglio).
///
/// Semplificazioni scelte per restare un progetto gestibile:
/// - "Aggiungi riga"/"Aggiungi colonna" aggiungono solo in fondo alla
///   griglia visibile: non c'è un modo per inserire o eliminare una riga o
///   una colonna specifica (lo spostamento di tutte le celle successive
///   sarebbe complesso da fare a mano in modo affidabile).
/// - Le celle unite di un file importato restano salvate (il motore le
///   legge/scrive), ma qui si vedono e si modificano come celle separate:
///   non c'è un modo per crearle o visualizzarle unite nell'editor.
/// - Il formato numero scelto (es. "0.00%") viene salvato nel file (Excel lo
///   rispetterà aprendolo), ma qui in editor i numeri si vedono sempre in
///   formato semplice, senza applicare quel formato al testo mostrato.
class XlsxEditorPage extends StatefulWidget {
  const XlsxEditorPage({
    super.key,
    required this.initialBytes,
    required this.fileName,
    this.onSave,
  });

  final Uint8List initialBytes;
  final String fileName;
  final Future<void> Function(Uint8List bytes)? onSave;

  @override
  State<XlsxEditorPage> createState() => _XlsxEditorPageState();
}

class _XlsxEditorPageState extends State<XlsxEditorPage> {
  XlsxWorkbook? _workbook;
  String? _loadError;
  int _activeSheet = 0;
  int? _selRow;
  int? _selCol;
  int _gridRows = 20;
  int _gridCols = 12;
  bool _dirty = false;
  bool _saving = false;
  final _formulaController = TextEditingController();

  @override
  void initState() {
    super.initState();
    try {
      final wb = readXlsx(widget.initialBytes);
      for (final sheet in wb.sheets) {
        recalculateXlsxSheet(sheet);
      }
      _workbook = wb;
      _resizeGridToContent();
    } catch (e) {
      _loadError = 'Non è stato possibile aprire il file: $e';
    }
  }

  @override
  void dispose() {
    _formulaController.dispose();
    super.dispose();
  }

  XlsxSheet get _sheet => _workbook!.sheets[_activeSheet];

  void _resizeGridToContent() {
    final sheet = _sheet;
    final contentRows = sheet.maxRowIndex + 1;
    final contentCols = sheet.maxColIndex + 1;
    _gridRows = _clampInt(contentRows + 10, 20, 200);
    _gridCols = _clampInt(contentCols + 5, 10, 50);
  }

  // --- selezione e barra della formula ------------------------------------------------

  void _selectCell(int row, int col) {
    _commitIfChanged();
    setState(() {
      _selRow = row;
      _selCol = col;
      _formulaController.text = _sheet.cellAt(row, col).editableText;
    });
  }

  void _commitIfChanged() {
    if (_selRow == null || _selCol == null) return;
    final current = _sheet.cellAt(_selRow!, _selCol!).editableText;
    if (_formulaController.text != current) {
      _applyFormulaBarEdit();
    }
  }

  void _applyFormulaBarEdit() {
    if (_selRow == null || _selCol == null) return;
    final row = _selRow!;
    final col = _selCol!;
    final style = _sheet.cellAt(row, col).style;
    final newCell = _cellFromInput(_formulaController.text, style);
    _sheet.setCell(row, col, newCell);
    recalculateXlsxSheet(_sheet);
    _dirty = true;
    _resizeGridToContent();
  }

  // --- stile della cella selezionata ---------------------------------------------------

  void _mutateSelectedStyle(XlsxCellStyle Function(XlsxCellStyle) f) {
    if (_selRow == null || _selCol == null) return;
    final row = _selRow!;
    final col = _selCol!;
    final cell = _sheet.cellAt(row, col);
    cell.style = f(cell.style);
    setState(() {
      // riscrive la cella esplicitamente: se era vuota e non ancora salvata
      // nel foglio sparso, altrimenti la mutazione andrebbe persa.
      _sheet.setCell(row, col, cell);
      _dirty = true;
    });
  }

  void _toggleBold() => _mutateSelectedStyle((s) => s.copyWith(bold: !s.bold));
  void _toggleItalic() => _mutateSelectedStyle((s) => s.copyWith(italic: !s.italic));
  void _toggleUnderline() => _mutateSelectedStyle((s) => s.copyWith(underline: !s.underline));

  void _applyFillColor(String hex) {
    _mutateSelectedStyle(
      (s) => hex.isEmpty ? s.copyWith(clearFillColor: true) : s.copyWith(fillColorHex: hex),
    );
  }

  void _applyNumberFormat(String? format) {
    _mutateSelectedStyle(
      (s) => format == null ? s.copyWith(clearNumberFormat: true) : s.copyWith(numberFormat: format),
    );
  }

  // --- righe/colonne/fogli --------------------------------------------------------------

  void _addRow() => setState(() => _gridRows++);
  void _addColumn() => setState(() => _gridCols++);

  void _switchSheet(int i) {
    _commitIfChanged();
    setState(() {
      _activeSheet = i;
      _selRow = null;
      _selCol = null;
      _formulaController.text = '';
      _resizeGridToContent();
    });
  }

  void _addSheet() {
    setState(() {
      final n = _workbook!.sheets.length + 1;
      _workbook!.sheets.add(XlsxSheet('Foglio$n'));
      _activeSheet = _workbook!.sheets.length - 1;
      _selRow = null;
      _selCol = null;
      _formulaController.text = '';
      _dirty = true;
      _resizeGridToContent();
    });
  }

  void _deleteCurrentSheet() {
    if (_workbook!.sheets.length <= 1) return;
    setState(() {
      _workbook!.sheets.removeAt(_activeSheet);
      if (_activeSheet >= _workbook!.sheets.length) {
        _activeSheet = _workbook!.sheets.length - 1;
      }
      _selRow = null;
      _selCol = null;
      _formulaController.text = '';
      _dirty = true;
      _resizeGridToContent();
    });
  }

  // --- salvataggio -------------------------------------------------------------------

  Future<void> _save() async {
    if (widget.onSave == null || _workbook == null) return;
    _commitIfChanged();
    setState(() => _saving = true);
    try {
      final bytes = writeXlsx(_workbook!);
      await widget.onSave!(bytes);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Salvato.')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Errore nel salvataggio: $e')));
    }
  }

  // --- interfaccia ---------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (_loadError != null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.fileName)),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_loadError!, textAlign: TextAlign.center),
          ),
        ),
      );
    }
    if (_workbook == null) {
      return Scaffold(appBar: AppBar(title: Text(widget.fileName)));
    }

    final selLabel =
        (_selRow != null && _selCol != null) ? XlsxRef.cellRef(_selRow!, _selCol!) : '';

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.fileName),
        actions: [
          if (widget.onSave != null)
            IconButton(
              tooltip: 'Salva',
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save),
              onPressed: (_dirty && !_saving) ? _save : null,
            ),
        ],
      ),
      body: Column(
        children: [
          _buildSheetTabs(),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                SizedBox(
                  width: 48,
                  child: Text(selLabel, style: const TextStyle(fontWeight: FontWeight.bold)),
                ),
                Expanded(
                  child: TextField(
                    controller: _formulaController,
                    enabled: _selRow != null,
                    decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                    onSubmitted: (_) => setState(_applyFormulaBarEdit),
                  ),
                ),
                IconButton(
                  tooltip: 'Conferma',
                  icon: const Icon(Icons.check),
                  onPressed: _selRow == null ? null : () => setState(_applyFormulaBarEdit),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: _buildToolbar(),
          ),
          const Divider(height: 1),
          Expanded(child: _buildGrid()),
        ],
      ),
    );
  }

  Widget _buildSheetTabs() {
    final wb = _workbook!;
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (var i = 0; i < wb.sheets.length; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                    child: ChoiceChip(
                      label: Text(wb.sheets[i].name),
                      selected: i == _activeSheet,
                      onSelected: (_) => _switchSheet(i),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Aggiungi foglio',
            icon: const Icon(Icons.add),
            onPressed: _addSheet,
          ),
          if (wb.sheets.length > 1)
            IconButton(
              tooltip: 'Elimina foglio corrente',
              icon: const Icon(Icons.delete_outline),
              onPressed: _deleteCurrentSheet,
            ),
        ],
      ),
    );
  }

  Widget _buildToolbar() {
    final hasSelection = _selRow != null && _selCol != null;
    final cell = hasSelection ? _sheet.cellAt(_selRow!, _selCol!) : null;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      children: [
        IconButton(
          tooltip: 'Grassetto',
          icon: const Icon(Icons.format_bold),
          color: cell != null && cell.style.bold ? Colors.blue : null,
          onPressed: hasSelection ? _toggleBold : null,
        ),
        IconButton(
          tooltip: 'Corsivo',
          icon: const Icon(Icons.format_italic),
          color: cell != null && cell.style.italic ? Colors.blue : null,
          onPressed: hasSelection ? _toggleItalic : null,
        ),
        IconButton(
          tooltip: 'Sottolineato',
          icon: const Icon(Icons.format_underline),
          color: cell != null && cell.style.underline ? Colors.blue : null,
          onPressed: hasSelection ? _toggleUnderline : null,
        ),
        PopupMenuButton<String>(
          tooltip: 'Colore sfondo',
          icon: const Icon(Icons.format_color_fill),
          enabled: hasSelection,
          onSelected: _applyFillColor,
          itemBuilder: (context) => const [
            PopupMenuItem(value: '', child: Text('Nessuno')),
            PopupMenuItem(value: 'FFFF00', child: Text('Giallo')),
            PopupMenuItem(value: '90EE90', child: Text('Verde')),
            PopupMenuItem(value: 'ADD8E6', child: Text('Azzurro')),
            PopupMenuItem(value: 'FFB6C1', child: Text('Rosa')),
          ],
        ),
        PopupMenuButton<String?>(
          tooltip: 'Formato numero',
          icon: const Icon(Icons.numbers),
          enabled: hasSelection,
          onSelected: _applyNumberFormat,
          itemBuilder: (context) => const [
            PopupMenuItem(value: null, child: Text('Generale')),
            PopupMenuItem(value: '0.00', child: Text('Numero (0.00)')),
            PopupMenuItem(value: '0%', child: Text('Percentuale (0%)')),
          ],
        ),
        TextButton.icon(
          onPressed: _addRow,
          icon: const Icon(Icons.add),
          label: const Text('Riga'),
        ),
        TextButton.icon(
          onPressed: _addColumn,
          icon: const Icon(Icons.add),
          label: const Text('Colonna'),
        ),
      ],
    );
  }

  Widget _buildGrid() {
    final sheet = _sheet;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SingleChildScrollView(
        scrollDirection: Axis.vertical,
        child: Table(
          defaultColumnWidth: const FixedColumnWidth(90),
          columnWidths: {
            0: const FixedColumnWidth(40),
            for (var c = 0; c < _gridCols; c++) c + 1: FixedColumnWidth(_colWidthPx(sheet, c)),
          },
          border: TableBorder.all(color: Colors.grey.shade300, width: 0.5),
          children: [
            TableRow(children: [
              _headerCell(''),
              for (var c = 0; c < _gridCols; c++) _headerCell(XlsxRef.colLetters(c)),
            ]),
            for (var r = 0; r < _gridRows; r++)
              TableRow(children: [
                _headerCell('${r + 1}'),
                for (var c = 0; c < _gridCols; c++) _dataCell(r, c),
              ]),
          ],
        ),
      ),
    );
  }

  double _colWidthPx(XlsxSheet sheet, int col) {
    final w = sheet.columnWidths[col];
    if (w == null) return 90;
    return _clampD(w * 7 + 5, 40, 400);
  }

  Widget _headerCell(String label) => Container(
        height: 28,
        alignment: Alignment.center,
        color: Colors.grey.shade200,
        child: Text(label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
      );

  Widget _dataCell(int row, int col) {
    final cell = _sheet.cellAt(row, col);
    final selected = _selRow == row && _selCol == col;
    final isErrorLike = cell.type == XlsxCellType.error ||
        (cell.type == XlsxCellType.formula &&
            cell.cachedValue is String &&
            (cell.cachedValue as String).startsWith('#'));
    final fill = _colorFromHex(cell.style.fillColorHex);
    return GestureDetector(
      onTap: () => _selectCell(row, col),
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        alignment: _alignmentFor(cell),
        decoration: BoxDecoration(
          color: fill ?? (selected ? Colors.blue.withOpacity(0.08) : null),
          border: selected ? Border.all(color: Colors.blue, width: 2) : null,
        ),
        child: Text(
          cell.type == XlsxCellType.formula ? _formulaDisplayText(cell) : cell.editableText,
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: TextStyle(
            fontWeight: cell.style.bold ? FontWeight.bold : FontWeight.normal,
            fontStyle: cell.style.italic ? FontStyle.italic : FontStyle.normal,
            decoration: cell.style.underline ? TextDecoration.underline : TextDecoration.none,
            color: isErrorLike ? Colors.red : _colorFromHex(cell.style.fontColorHex),
            fontSize: 13,
          ),
        ),
      ),
    );
  }

  Alignment _alignmentFor(XlsxCell cell) {
    final h = cell.style.hAlign;
    if (h == XlsxHAlign.center) return Alignment.center;
    if (h == XlsxHAlign.right) return Alignment.centerRight;
    if (h == XlsxHAlign.left) return Alignment.centerLeft;
    final isNumeric = cell.type == XlsxCellType.number ||
        cell.type == XlsxCellType.boolean ||
        (cell.type == XlsxCellType.formula &&
            (cell.cachedValue is double || cell.cachedValue is bool));
    return isNumeric ? Alignment.centerRight : Alignment.centerLeft;
  }
}

// --- funzioni di supporto, senza stato -------------------------------------------------

int _clampInt(int v, int lo, int hi) => v < lo ? lo : (v > hi ? hi : v);
double _clampD(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);

Color? _colorFromHex(String? hex) {
  if (hex == null || hex.length != 6) return null;
  final value = int.tryParse(hex, radix: 16);
  if (value == null) return null;
  return Color(0xFF000000 | value);
}

String _formulaDisplayText(XlsxCell cell) {
  final cached = cell.cachedValue;
  if (cached is double) return formatXlsxNumber(cached);
  if (cached is bool) return cached ? 'VERO' : 'FALSO';
  if (cached is String) return cached;
  return '';
}

/// Converte il testo digitato dall'utente (nella barra della formula) in una
/// cella: "=..." è una formula, VERO/FALSO (o TRUE/FALSE) un booleano, un
/// numero valido un numero (la virgola è accettata come separatore
/// decimale, comune in Italia, ma questo significa che non c'è modo di
/// digitare un separatore delle migliaia), altrimenti resta testo.
XlsxCell _cellFromInput(String text, XlsxCellStyle style) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return XlsxCell.empty(style: style);
  if (trimmed.startsWith('=') && trimmed.length > 1) {
    return XlsxCell.formulaCell(trimmed.substring(1), style: style);
  }
  final upper = trimmed.toUpperCase();
  if (upper == 'VERO' || upper == 'TRUE') return XlsxCell.boolean(true, style: style);
  if (upper == 'FALSO' || upper == 'FALSE') return XlsxCell.boolean(false, style: style);
  final n = double.tryParse(trimmed.replaceAll(',', '.'));
  if (n != null) return XlsxCell.number(n, style: style);
  return XlsxCell.text(text, style: style);
}
