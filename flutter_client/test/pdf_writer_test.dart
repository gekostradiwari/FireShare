import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/pdf/pdf_annotation.dart';
import 'package:flutter_client/core/docs/pdf/pdf_content.dart' show PdfColor;
import 'package:flutter_client/core/docs/pdf/pdf_model.dart';
import 'package:flutter_client/core/docs/pdf/pdf_reader.dart';
import 'package:flutter_client/core/docs/pdf/pdf_writer.dart';

Uint8List _ascii(String s) => Uint8List.fromList(latin1.encode(s));

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder();
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

/// Un PDF minimo ma "realistico": include anche una finta sezione xref e
/// uno startxref con un numero riconoscibile (999999), usato solo per
/// verificare che lo scrittore lo ritrovi e lo riprenda come /Prev. Il
/// nostro lettore non la usa affatto (scansiona gli oggetti), quindi non
/// deve nemmeno essere corretta perché la lettura funzioni.
Uint8List _buildPdf() {
  return _concat([
    _ascii('%PDF-1.4\n'),
    _ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'),
    _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 300 400] >>\nendobj\n'),
    _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n'),
    _ascii('4 0 obj\n<< /Length 4 >>\nstream\n'),
    _ascii('1 0 0 rg'),
    _ascii('\nendstream\nendobj\n'),
    _ascii('xref\n0 1\n0000000000 65535 f \n'),
    _ascii('trailer\n<< /Root 1 0 R /Size 5 >>\n'),
    _ascii('startxref\n999999\n%%EOF\n'),
  ]);
}

void main() {
  test('senza annotazioni restituisce i byte originali invariati', () {
    final original = _buildPdf();
    final doc = readPdf(original);
    final out = writePdfAnnotations(doc, []);
    expect(out, same(original));
  });

  test('aggiunge una nota e un evidenziatore con un aggiornamento incrementale valido', () {
    final original = _buildPdf();
    final doc = readPdf(original);
    final page = doc.pages.first;

    final annotations = [
      PdfAnnotation(
        id: 1,
        pageIndex: 0,
        type: PdfAnnotationType.note,
        x: 50,
        y: 60,
        color: const PdfColor(1, 1, 0),
        text: 'una nota con àccénti',
      ),
      PdfAnnotation(
        id: 2,
        pageIndex: 0,
        type: PdfAnnotationType.highlight,
        x: 10,
        y: 20,
        x2: 100,
        y2: 40,
        color: const PdfColor(0, 1, 0),
      ),
    ];

    final out = writePdfAnnotations(doc, annotations);

    // i byte originali restano un prefisso esatto del nuovo file: un vero
    // aggiornamento incrementale non tocca mai ciò che c'era prima.
    expect(out.sublist(0, original.length), equals(original));
    expect(out.length, greaterThan(original.length));

    // il nuovo file si deve ancora aprire correttamente (con lo stesso
    // lettore, che non guarda affatto la xref: trova la versione più
    // recente della pagina grazie alla scansione sequenziale)
    final doc2 = readPdf(out);
    expect(doc2.pages.length, 1);

    final updatedPageDict = doc2.objects[page.objNum];
    expect(updatedPageDict, isA<Map<String, Object?>>());
    final annots = (updatedPageDict as Map<String, Object?>)['Annots'];
    expect(annots, isA<List>());
    expect((annots as List).length, 2);

    final noteDict = doc2.objects[(annots[0] as PdfRef).num] as Map<String, Object?>;
    expect(noteDict['Subtype'], const PdfName('Text'));
    expect(noteDict['Contents'], 'una nota con àccénti');
    expect(noteDict['Rect'], [41.0, 51.0, 59.0, 69.0]);

    final highlightDict = doc2.objects[(annots[1] as PdfRef).num] as Map<String, Object?>;
    expect(highlightDict['Subtype'], const PdfName('Highlight'));
    expect(highlightDict['Rect'], [10.0, 20.0, 100.0, 40.0]);
    expect(highlightDict['QuadPoints'], [10.0, 40.0, 100.0, 40.0, 10.0, 20.0, 100.0, 20.0]);

    // il trailer del nostro aggiornamento deve incatenarsi a quello
    // originale tramite /Prev, riprendendo il numero dopo "startxref" del
    // file di partenza.
    final text = latin1.decode(out, allowInvalid: true);
    expect(text.contains('/Prev 999999'), isTrue);
  });

  test('aggiunge un testo libero (/FreeText) con /Rect, /Contents e /DA corretti', () {
    final original = _buildPdf();
    final doc = readPdf(original);

    final annotations = [
      PdfAnnotation(
        id: 1,
        pageIndex: 0,
        type: PdfAnnotationType.freeText,
        x: 10,
        y: 80,
        x2: 90,
        y2: 50,
        color: const PdfColor(0, 0, 1),
        text: 'un testo scritto con àccénti',
      ),
    ];

    final out = writePdfAnnotations(doc, annotations);
    final doc2 = readPdf(out);

    final updatedPageDict = doc2.objects[doc.pages.first.objNum] as Map<String, Object?>;
    final annots = updatedPageDict['Annots'] as List;
    expect(annots.length, 1);

    final freeTextDict = doc2.objects[(annots[0] as PdfRef).num] as Map<String, Object?>;
    expect(freeTextDict['Subtype'], const PdfName('FreeText'));
    // /Rect normalizzato (min poi max), indipendentemente dall'ordine con
    // cui sono stati passati i due angoli opposti.
    expect(freeTextDict['Rect'], [10.0, 50.0, 90.0, 80.0]);
    expect(freeTextDict['Contents'], 'un testo scritto con àccénti');
    expect(freeTextDict['DA'], '0.000 0.000 1.000 rg /Helv 12 Tf');
  });

  test('segnala un errore se il numero di oggetto della pagina non è determinabile', () {
    // costruiamo un PdfDocument "a mano", senza passare da readPdf, con
    // objNum = -1 per simulare il caso non determinabile
    final page = PdfPage(
      index: 0,
      objNum: -1,
      originXPt: 0,
      originYPt: 0,
      widthPt: 300,
      heightPt: 400,
      rotate: 0,
      resources: const {},
      contentBytes: Uint8List(0),
    );
    final doc = PdfDocument(
      pages: [page],
      objects: const {},
      sourceBytes: Uint8List(0),
      rootObjNum: -1,
    );
    final annotations = [
      PdfAnnotation(
        id: 1,
        pageIndex: 0,
        type: PdfAnnotationType.note,
        x: 0,
        y: 0,
        color: const PdfColor(1, 0, 0),
      ),
    ];
    expect(() => writePdfAnnotations(doc, annotations), throwsA(isA<PdfFormatException>()));
  });
}
