import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/pdf/pdf_model.dart';
import 'package:flutter_client/core/docs/pdf/pdf_reader.dart';

Uint8List _ascii(String s) => Uint8List.fromList(latin1.encode(s));

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder();
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

void main() {
  test('legge un PDF minimo con una pagina e un content stream compresso', () {
    final content = _ascii('BT /F1 12 Tf 72 700 Td (Ciao) Tj ET');
    final compressed = ZLibEncoder().encode(content);

    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'),
      _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 595 842] '
          '/Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n'),
      _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Rotate 90 >>\nendobj\n'),
      _ascii('4 0 obj\n<< /Length ${compressed.length} /Filter /FlateDecode >>\nstream\n'),
      compressed,
      _ascii('\nendstream\nendobj\n'),
      _ascii('5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n'),
      _ascii('trailer\n<< /Root 1 0 R /Size 6 >>\n'),
      _ascii('%%EOF\n'),
    ]);

    final doc = readPdf(pdf);
    expect(doc.pages.length, 1);
    final page = doc.pages.first;
    expect(page.widthPt, 595);
    expect(page.heightPt, 842);
    expect(page.rotate, 90);
    expect(page.objNum, 3);
    expect(page.contentBytes, content);
    final font = page.resources['Font'];
    expect(font, isA<Map>());
    expect((font as Map)['F1'], isA<PdfRef>());
  });

  test('un numero di oggetto ripetuto (come in un aggiornamento incrementale) usa l\'ultima versione', () {
    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'),
      _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 300] >>\nendobj\n'),
      _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n'),
      _ascii('4 0 obj\n<< /Length 6 >>\nstream\nvecchio\nendstream\nendobj\n'),
      // aggiornamento incrementale: lo stesso oggetto 4 ridefinito più avanti nel file
      _ascii('4 0 obj\n<< /Length 6 >>\nstream\nnuovo1\nendstream\nendobj\n'),
      _ascii('trailer\n<< /Root 1 0 R /Size 5 >>\n'),
    ]);
    final doc = readPdf(pdf);
    expect(doc.pages.first.contentBytes, _ascii('nuovo1'));
  });

  test('pagine multiple ereditano MediaBox e Rotate dal nodo padre, salvo quando lo ridefiniscono', () {
    final c1 = _ascii('q Q');
    final c2 = _ascii('Q q');
    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'),
      _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 100 200] >>\nendobj\n'),
      _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>\nendobj\n'),
      _ascii('4 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Rotate 180 >>\nendobj\n'),
      _ascii('5 0 obj\n<< /Length 3 >>\nstream\n'),
      c1,
      _ascii('\nendstream\nendobj\n'),
      _ascii('6 0 obj\n<< /Length 3 >>\nstream\n'),
      c2,
      _ascii('\nendstream\nendobj\n'),
      _ascii('trailer\n<< /Root 1 0 R /Size 7 >>\n'),
    ]);
    final doc = readPdf(pdf);
    expect(doc.pages.length, 2);
    expect(doc.pages[0].widthPt, 100);
    expect(doc.pages[0].heightPt, 200);
    expect(doc.pages[0].rotate, 0);
    expect(doc.pages[1].widthPt, 100);
    expect(doc.pages[1].rotate, 180);
  });

  test('gli oggetti dentro un object stream (ObjStm) vengono trovati', () {
    // l'oggetto 10 (il catalogo) è messo SOLO dentro un object stream, mai
    // come "10 0 obj" di livello superiore: deve comunque essere trovato.
    const header = '10 0 ';
    const body = '<< /Type /Catalog /Pages 2 0 R >>';
    final objStmContent = _ascii(header + body);
    final compressed = ZLibEncoder().encode(objStmContent);

    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('9 0 obj\n<< /Type /ObjStm /N 1 /First ${header.length} '
          '/Length ${compressed.length} /Filter /FlateDecode >>\nstream\n'),
      compressed,
      _ascii('\nendstream\nendobj\n'),
      _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 50 50] >>\nendobj\n'),
      _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n'),
      _ascii('4 0 obj\n<< /Length 0 >>\nstream\n\nendstream\nendobj\n'),
      _ascii('trailer\n<< /Root 10 0 R /Size 11 >>\n'),
    ]);
    final doc = readPdf(pdf);
    expect(doc.pages.length, 1);
    expect(doc.objects[10], isA<Map>());
  });

  test('un file che non inizia con %PDF- viene segnalato come non valido', () {
    expect(() => readPdf(Uint8List.fromList([1, 2, 3])), throwsA(isA<PdfFormatException>()));
  });

  test('un documento senza pagine viene segnalato come tale', () {
    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('1 0 obj\n<< /Type /Catalog >>\nendobj\n'),
      _ascii('trailer\n<< /Root 1 0 R /Size 2 >>\n'),
    ]);
    expect(() => readPdf(pdf), throwsA(isA<PdfFormatException>()));
  });

  test('registra il numero oggetto della radice (/Root), utile a un futuro scrittore', () {
    final content = _ascii('BT /F1 12 Tf 72 700 Td (Ciao) Tj ET');
    final pdf = _concat([
      _ascii('%PDF-1.4\n'),
      _ascii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'),
      _ascii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 595 842] >>\nendobj\n'),
      _ascii('3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n'),
      _ascii('4 0 obj\n<< /Length ${content.length} >>\nstream\n'),
      content,
      _ascii('\nendstream\nendobj\n'),
      _ascii('trailer\n<< /Root 1 0 R /Size 5 >>\n'),
    ]);
    final doc = readPdf(pdf);
    expect(doc.rootObjNum, 1);
  });
}
