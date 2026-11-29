import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/features/docs/pdf_viewer_page.dart';

Uint8List _ascii(String s) => Uint8List.fromList(latin1.encode(s));

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder();
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

/// Costruisce un PDF minimo con [n] pagine (senza compressione, per
/// semplicità): ogni pagina ha un piccolo rettangolo colorato e una riga di
/// testo, così il painter ha qualcosa da disegnare oltre al solo sfondo.
Uint8List _buildPdf(int n) {
  final parts = <List<int>>[_ascii('%PDF-1.4\n')];
  final kids = List.generate(n, (i) => '${3 + i} 0 R').join(' ');
  parts.add(_ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'));
  parts.add(_ascii(
    '2 0 obj\n<< /Type /Pages /Kids [$kids] /Count $n /MediaBox [0 0 300 400] '
    '/Resources << /Font << /F1 ${3 + n} 0 R >> >> >>\nendobj\n',
  ));
  for (var i = 0; i < n; i++) {
    final objNum = 3 + i;
    final contentObjNum = 3 + n + 1 + i;
    parts.add(_ascii(
      '$objNum 0 obj\n<< /Type /Page /Parent 2 0 R /Contents $contentObjNum 0 R >>\nendobj\n',
    ));
  }
  parts.add(_ascii('${3 + n} 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n'));
  for (var i = 0; i < n; i++) {
    final contentObjNum = 3 + n + 1 + i;
    final content = _ascii(
      '1 0 0 RG 1 0 0 rg 20 20 50 50 re f '
      'BT /F1 18 Tf 40 300 Td (Pagina ${i + 1}) Tj ET',
    );
    parts.add(_ascii('$contentObjNum 0 obj\n<< /Length ${content.length} >>\nstream\n'));
    parts.add(content);
    parts.add(_ascii('\nendstream\nendobj\n'));
  }
  parts.add(_ascii('trailer\n<< /Root 1 0 R /Size ${3 + n + 1 + n} >>\n'));
  parts.add(_ascii('%%EOF\n'));
  return _concat(parts);
}

/// Trova il CustomPaint che disegna davvero la pagina PDF (non, ad
/// esempio, quelli usati internamente da Material per gli effetti
/// ripple), individuandolo dal tipo del suo painter.
Finder _pagePaintFinder() {
  return find.byWidgetPredicate((w) => w is CustomPaint && w.painter is PdfPagePainter);
}

void main() {
  testWidgets('apre un PDF di due pagine, disegna senza errori e permette di sfogliarle', (tester) async {
    final bytes = _buildPdf(2);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    expect(find.text('1 / 2'), findsOneWidget);
    expect(_pagePaintFinder(), findsOneWidget);

    expect(
      tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_left)).onPressed,
      isNull, // pagina precedente, disabilitato sulla prima pagina
    );
    expect(
      tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_right)).onPressed,
      isNotNull, // pagina successiva, abilitato
    );

    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.pumpAndSettle();

    expect(find.text('2 / 2'), findsOneWidget);
    expect(
      tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_left)).onPressed,
      isNotNull, // ora si può tornare indietro
    );
    expect(
      tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_right)).onPressed,
      isNull, // ultima pagina, niente "successiva"
    );

    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('un file non valido mostra un messaggio di errore invece di andare in crash', (tester) async {
    final bytes = _ascii('non è affatto un pdf');

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'rotto.pdf'),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('Non è stato possibile aprire il file'), findsOneWidget);
  });

  testWidgets('aggiunge una nota toccando la pagina e la ritrova nel pannello annotazioni', (tester) async {
    final bytes = _buildPdf(1);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    // attiva la modalità nota
    await tester.tap(find.byIcon(Icons.push_pin));
    await tester.pumpAndSettle();
    expect(find.textContaining('Modalità nota'), findsOneWidget);

    // tocca la pagina: deve aprirsi la finestra per scrivere il commento
    await tester.tapAt(tester.getCenter(_pagePaintFinder()));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'una nota di prova');
    await tester.tap(find.text('Salva'));
    await tester.pumpAndSettle();

    // apre il pannello delle annotazioni e verifica che la nota ci sia
    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pumpAndSettle();
    expect(find.text('una nota di prova'), findsOneWidget);
  });

  testWidgets('aggiunge un evidenziatore trascinando e lo elimina dal pannello', (tester) async {
    final bytes = _buildPdf(1);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    // attiva la modalità evidenziatore e trascina sulla pagina
    await tester.tap(find.byIcon(Icons.border_color));
    await tester.pumpAndSettle();
    expect(find.textContaining('Modalità evidenziatore'), findsOneWidget);

    await tester.drag(_pagePaintFinder(), const Offset(40, 40));
    await tester.pumpAndSettle();

    // apre il pannello: deve esserci un evidenziatore
    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pumpAndSettle();
    expect(find.text('Evidenziatore'), findsOneWidget);

    // lo elimina
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pumpAndSettle();
    expect(find.text('Nessuna annotazione in questa pagina.'), findsOneWidget);
  });

  testWidgets('aggiunge un testo libero trascinando e scrivendo il testo, lo ritrova nel pannello annotazioni', (tester) async {
    final bytes = _buildPdf(1);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    // attiva la modalità testo libero e trascina sulla pagina per disegnare
    // il riquadro
    await tester.tap(find.byIcon(Icons.text_fields));
    await tester.pumpAndSettle();
    expect(find.textContaining('Modalità testo libero'), findsOneWidget);

    await tester.drag(_pagePaintFinder(), const Offset(40, 40));
    await tester.pumpAndSettle();

    // dopo il trascinamento si apre subito il dialogo per scrivere il testo
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'un testo scritto sulla pagina');
    await tester.tap(find.text('Salva'));
    await tester.pumpAndSettle();

    // apre il pannello delle annotazioni e verifica che il testo libero ci sia
    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pumpAndSettle();
    expect(find.text('un testo scritto sulla pagina'), findsOneWidget);
    expect(find.text('Testo libero'), findsOneWidget);
  });

  testWidgets('annullando il dialogo del testo libero non crea alcuna annotazione', (tester) async {
    final bytes = _buildPdf(1);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.text_fields));
    await tester.pumpAndSettle();

    await tester.drag(_pagePaintFinder(), const Offset(40, 40));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget);
    await tester.tap(find.text('Annulla'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.list_alt));
    await tester.pumpAndSettle();
    expect(find.text('Nessuna annotazione in questa pagina.'), findsOneWidget);
  });

  testWidgets('il pulsante Salva compare solo se onSave è passato, resta disabilitato finché non ci sono modifiche, e passa i byte scritti', (tester) async {
    final bytes = _buildPdf(1);
    Uint8List? savedBytes;

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(
        initialBytes: bytes,
        fileName: 'prova.pdf',
        onSave: (b) async {
          savedBytes = b;
        },
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.save), findsOneWidget);
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.save)).onPressed, isNull);

    // aggiunge una nota: ora ci sono modifiche da salvare
    await tester.tap(find.byIcon(Icons.push_pin));
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(_pagePaintFinder()));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'nota da salvare');
    await tester.tap(find.text('Salva'));
    await tester.pumpAndSettle();

    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.save)).onPressed, isNotNull);

    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle();

    expect(savedBytes, isNotNull);
    expect(find.text('Annotazioni salvate'), findsOneWidget);
    // dopo il salvataggio il pulsante torna disabilitato, finché non si
    // tocca di nuovo qualcosa
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.save)).onPressed, isNull);
  });

  testWidgets('senza onSave non compare alcun pulsante Salva', (tester) async {
    final bytes = _buildPdf(1);

    await tester.pumpWidget(MaterialApp(
      home: PdfViewerPage(initialBytes: bytes, fileName: 'prova.pdf'),
    ));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.save), findsNothing);
  });
}
