import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/docx/docx_model.dart';
import 'package:flutter_client/core/docs/docx/docx_writer.dart';
import 'package:flutter_client/features/docs/docx_editor_page.dart';

void main() {
  testWidgets('apre un documento con tabella, forma e nota, e passa in modifica senza errori', (tester) async {
    final doc = DocxDocument(
      blocks: [
        DocxParagraph(runs: [DocxRun.text('Ciao mondo', const DocxRunStyle(bold: true))]),
        DocxTable(rows: [
          DocxTableRow(cells: [DocxTableCell(), DocxTableCell()]),
        ]),
        DocxParagraph(runs: [
          DocxRun.footnoteRef(1, const DocxRunStyle()),
          DocxRun.shape(
            const DocxShapeData(preset: DocxShapePreset.ellipse, widthPx: 40, heightPx: 40),
            const DocxRunStyle(),
          ),
        ]),
      ],
      footnotes: {
        1: [DocxParagraph(runs: [DocxRun.text('una nota', const DocxRunStyle())])],
      },
    );
    final bytes = writeDocx(doc);

    await tester.pumpWidget(MaterialApp(
      home: DocxEditorPage(initialBytes: bytes, fileName: 'prova.docx'),
    ));
    await tester.pumpAndSettle();

    // visualizzazione: il testo del primo paragrafo deve essere leggibile
    expect(find.text('Ciao mondo'), findsOneWidget);

    // tocca la nota per vederne il contenuto
    await tester.tap(find.text('1'));
    await tester.pumpAndSettle();
    expect(find.text('una nota'), findsOneWidget);
    await tester.tap(find.text('Chiudi'));
    await tester.pumpAndSettle();

    // passa in modifica: deve comparire almeno un campo di testo (la cella della tabella)
    await tester.tap(find.byIcon(Icons.edit));
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsWidgets);

    // elenco: aggiunge un paragrafo dal pulsante della barra inserimenti
    // (la barra puo' essere fuori dalla viewport iniziale in modifica: la lista di
    // widget e' lunga, quindi scorriamo finche' non e' costruita e visibile)
    await tester.dragUntilVisible(
      find.text('Aggiungi paragrafo'),
      find.byType(ListView),
      const Offset(0, -300),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Aggiungi paragrafo'));
    await tester.pumpAndSettle();
  });

  testWidgets('un documento non apribile mostra un messaggio invece di andare in errore', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SizedBox.shrink()),
    ));
    final bad = Uint8List.fromList([1, 2, 3]);
    await tester.pumpWidget(MaterialApp(
      home: DocxEditorPage(initialBytes: bad, fileName: 'rotto.docx'),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('Non è stato possibile aprire'), findsOneWidget);
  });
}
