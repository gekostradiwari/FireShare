import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_model.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_reader.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_writer.dart';

void main() {
  test('scrive e rilegge valori di tutti i tipi su più fogli', () {
    final sheet1 = XlsxSheet('Dati');
    sheet1.setCell(0, 0, XlsxCell.text('Nome'));
    sheet1.setCell(0, 1, XlsxCell.number(42));
    sheet1.setCell(0, 2, XlsxCell.boolean(true));
    sheet1.setCell(1, 0, XlsxCell.text('Riga due'));
    sheet1.setCell(1, 1, XlsxCell.number(3.14));
    sheet1.setCell(1, 2, XlsxCell.boolean(false));
    sheet1.setCell(2, 0, XlsxCell.error('#N/A'));

    final sheet2 = XlsxSheet('Secondo foglio');
    sheet2.setCell(0, 0, XlsxCell.text('Un altro foglio'));

    final workbook = XlsxWorkbook(sheets: [sheet1, sheet2]);
    final bytes = writeXlsx(workbook);
    final reread = readXlsx(bytes);

    expect(reread.sheets.length, 2);
    expect(reread.sheets[0].name, 'Dati');
    expect(reread.sheets[1].name, 'Secondo foglio');

    final s1 = reread.sheets[0];
    expect(s1.cellAt(0, 0).type, XlsxCellType.text);
    expect(s1.cellAt(0, 0).value, 'Nome');
    expect(s1.cellAt(0, 1).type, XlsxCellType.number);
    expect(s1.cellAt(0, 1).value, 42.0);
    expect(s1.cellAt(0, 2).type, XlsxCellType.boolean);
    expect(s1.cellAt(0, 2).value, true);
    expect(s1.cellAt(1, 0).value, 'Riga due');
    expect(s1.cellAt(1, 1).value, 3.14);
    expect(s1.cellAt(1, 2).value, false);
    expect(s1.cellAt(2, 0).type, XlsxCellType.error);
    expect(s1.cellAt(2, 0).value, '#N/A');

    expect(reread.sheets[1].cellAt(0, 0).value, 'Un altro foglio');
  });

  test('una cella vuota non occupa posto: non torna nel file risalvato', () {
    final sheet = XlsxSheet('Foglio1');
    sheet.setCell(0, 0, XlsxCell.text('A'));
    sheet.setCell(5, 5, XlsxCell.text('lontana'));

    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));
    final reread = readXlsx(bytes);
    final s = reread.sheets.first;

    expect(s.cellAt(0, 0).value, 'A');
    expect(s.cellAt(5, 5).value, 'lontana');
    expect(s.cellAt(2, 2).isEmpty, isTrue);
    expect(s.maxRowIndex, 5);
    expect(s.maxColIndex, 5);
  });

  test('stile di una cella (grassetto, corsivo, colori, allineamento, formato numero)', () {
    final sheet = XlsxSheet('Foglio1');
    sheet.setCell(
      0,
      0,
      XlsxCell.number(
        1234.5,
        style: const XlsxCellStyle(
          bold: true,
          italic: true,
          underline: true,
          fontColorHex: 'FF0000',
          fillColorHex: '00FF00',
          hAlign: XlsxHAlign.center,
          vAlign: XlsxVAlign.middle,
          numberFormat: '0.00',
        ),
      ),
    );
    // una seconda cella con lo STESSO stile: deve riusare la stessa voce di
    // stile invece di duplicarla (dedup tramite ==/hashCode di XlsxCellStyle)
    sheet.setCell(
      0,
      1,
      XlsxCell.number(
        1,
        style: const XlsxCellStyle(bold: true, italic: true, underline: true, fontColorHex: 'FF0000',
            fillColorHex: '00FF00', hAlign: XlsxHAlign.center, vAlign: XlsxVAlign.middle, numberFormat: '0.00'),
      ),
    );
    // un formato numero "personalizzato", non fra quelli predefiniti che
    // riconosciamo per nome
    sheet.setCell(1, 0, XlsxCell.number(5, style: const XlsxCellStyle(numberFormat: '0.0" kg"')));

    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));
    final reread = readXlsx(bytes).sheets.first;

    final style = reread.cellAt(0, 0).style;
    expect(style.bold, isTrue);
    expect(style.italic, isTrue);
    expect(style.underline, isTrue);
    expect(style.fontColorHex, 'FF0000');
    expect(style.fillColorHex, '00FF00');
    expect(style.hAlign, XlsxHAlign.center);
    expect(style.vAlign, XlsxVAlign.middle);
    expect(style.numberFormat, '0.00');

    expect(reread.cellAt(0, 1).style, style);
    expect(reread.cellAt(1, 0).style.numberFormat, '0.0" kg"');
  });

  test('celle unite (merge)', () {
    final sheet = XlsxSheet('Foglio1');
    sheet.setCell(0, 0, XlsxCell.text('Titolo'));
    sheet.merges.add(const XlsxMergedRange(startRow: 0, startCol: 0, endRow: 0, endCol: 2));

    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));
    final reread = readXlsx(bytes).sheets.first;

    expect(reread.merges.length, 1);
    final m = reread.merges.first;
    expect(m.startRow, 0);
    expect(m.startCol, 0);
    expect(m.endRow, 0);
    expect(m.endCol, 2);
    expect(m.contains(0, 1), isTrue);
    expect(m.contains(1, 0), isFalse);
  });

  test('larghezza colonne e altezza righe personalizzate', () {
    final sheet = XlsxSheet('Foglio1');
    sheet.setCell(0, 0, XlsxCell.text('x'));
    sheet.columnWidths[0] = 25.5;
    sheet.columnWidths[2] = 10.0;
    sheet.rowHeights[0] = 30.0;

    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));
    final reread = readXlsx(bytes).sheets.first;

    expect(reread.columnWidths[0], 25.5);
    expect(reread.columnWidths[2], 10.0);
    expect(reread.rowHeights[0], 30.0);
  });

  test('cella-formula: testo della formula e ultimo valore calcolato', () {
    final sheet = XlsxSheet('Foglio1');
    sheet.setCell(0, 0, XlsxCell.number(2));
    sheet.setCell(0, 1, XlsxCell.number(3));
    sheet.setCell(0, 2, XlsxCell.formulaCell('A1+B1', cachedValue: 5.0));
    sheet.setCell(1, 0, XlsxCell.formulaCell('CONCATENATE("a","b")', cachedValue: 'ab'));
    sheet.setCell(2, 0, XlsxCell.formulaCell('1/0', cachedValue: '#DIV/0!'));

    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));
    final reread = readXlsx(bytes).sheets.first;

    expect(reread.cellAt(0, 2).type, XlsxCellType.formula);
    expect(reread.cellAt(0, 2).formula, 'A1+B1');
    expect(reread.cellAt(0, 2).cachedValue, 5.0);

    expect(reread.cellAt(1, 0).formula, 'CONCATENATE("a","b")');
    expect(reread.cellAt(1, 0).cachedValue, 'ab');

    expect(reread.cellAt(2, 0).formula, '1/0');
    expect(reread.cellAt(2, 0).cachedValue, '#DIV/0!');
  });

  test('un file che non è uno zip valido dà un errore leggibile, non un crash', () {
    expect(
      () => readXlsx(Uint8List.fromList([1, 2, 3])),
      throwsA(isA<XlsxFormatException>()),
    );
  });
}
