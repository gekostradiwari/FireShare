import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_model.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_writer.dart';
import 'package:flutter_client/features/docs/xlsx_editor_page.dart';

void main() {
  testWidgets('apre un foglio, seleziona una cella, la modifica e cambia stile e foglio',
      (tester) async {
    final sheet = XlsxSheet('Dati');
    sheet.setCell(0, 0, XlsxCell.text('Ciao'));
    sheet.setCell(0, 1, XlsxCell.number(10.5));
    final bytes = writeXlsx(XlsxWorkbook(sheets: [sheet]));

    await tester.pumpWidget(MaterialApp(
      home: XlsxEditorPage(initialBytes: bytes, fileName: 'prova.xlsx'),
    ));
    await tester.pumpAndSettle();

    // visualizzazione iniziale: le celle si vedono con il loro valore
    // (10.5 invece di un intero, cosi' non si confonde con una delle
    // etichette di riga, che sono numeri interi)
    expect(find.text('Ciao'), findsOneWidget);
    expect(find.text('10.5'), findsOneWidget);

    // selezione: tocca la cella A1, la barra della formula si aggiorna
    await tester.tap(find.text('Ciao'));
    await tester.pumpAndSettle();
    expect(find.text('A1'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'Ciao');

    // modifica dalla barra della formula, confermata con il pulsante
    // (il testo scritto resta visibile anche nella barra della formula
    // stessa: cerchiamo solo dentro la griglia per non trovare due widget)
    final gridCellNuovo = find.descendant(of: find.byType(Table), matching: find.text('Nuovo'));
    await tester.enterText(find.byType(TextField), 'Nuovo');
    await tester.tap(find.byTooltip('Conferma'));
    await tester.pumpAndSettle();
    expect(gridCellNuovo, findsOneWidget);
    expect(find.text('Ciao'), findsNothing);

    // stile: grassetto sulla cella selezionata
    await tester.tap(find.byTooltip('Grassetto'));
    await tester.pumpAndSettle();
    final style = tester.widget<Text>(gridCellNuovo).style;
    expect(style?.fontWeight, FontWeight.bold);

    // fogli: si può aggiungerne uno nuovo e vederne la scheda
    await tester.tap(find.byTooltip('Aggiungi foglio'));
    await tester.pumpAndSettle();
    expect(find.text('Foglio2'), findsOneWidget);

    // righe/colonne: i pulsanti non devono causare errori
    await tester.tap(find.text('Riga'));
    await tester.tap(find.text('Colonna'));
    await tester.pumpAndSettle();
  });

  testWidgets('un file non apribile mostra un messaggio invece di andare in errore',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: XlsxEditorPage(
        initialBytes: Uint8List.fromList([1, 2, 3, 4]),
        fileName: 'rotto.xlsx',
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('Non è stato possibile aprire'), findsOneWidget);
  });
}
