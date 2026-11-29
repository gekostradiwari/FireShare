import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/pdf/pdf_content.dart';
import 'package:flutter_client/core/docs/pdf/pdf_model.dart';

Uint8List _ascii(String s) => Uint8List.fromList(latin1.encode(s));

void main() {
  test('PdfMatrix.multiply compone le trasformazioni nell\'ordine giusto (traslazione poi scala)', () {
    const translate = PdfMatrix(1, 0, 0, 1, 10, 20);
    const scale = PdfMatrix(2, 0, 0, 2, 0, 0);
    // "applica prima translate, poi scale": un punto (0,0) -> (10,20) -> (20,40)
    final combined = translate.multiply(scale);
    final p = combined.apply(0, 0);
    expect(p.$1, 20);
    expect(p.$2, 40);
    // moltiplicare per l'identità a destra non deve cambiare nulla
    final same = translate.multiply(PdfMatrix.identity);
    expect(same.a, translate.a);
    expect(same.e, translate.e);
    expect(same.f, translate.f);
  });

  test('re + f produce un rettangolo correttamente trasformato da cm', () {
    final content = _ascii('q 2 0 0 2 10 20 cm 0 0 100 50 re f Q');
    final ops = interpretContentStream(content, const {});
    expect(ops.length, 1);
    final path = ops.first as PdfPathOp;
    expect(path.fill, true);
    expect(path.stroke, false);
    final pts = path.commands.whereType<PdfMoveTo>().map((c) => (c.x, c.y)).toList() +
        path.commands.whereType<PdfLineTo>().map((c) => (c.x, c.y)).toList();
    expect(pts, containsAll(<(double, double)>[(10, 20), (210, 20), (210, 120), (10, 120)]));
  });

  test('gli operatori di colore g/rg/k impostano il colore di riempimento atteso', () {
    final content = _ascii('1 0 0 rg 0 0 1 1 re f '
        '0 g 0 0 1 1 re f '
        '0 0 0 1 k 0 0 1 1 re f');
    final ops = interpretContentStream(content, const {}).whereType<PdfPathOp>().toList();
    expect(ops.length, 3);
    expect(ops[0].fillColor.r, 1);
    expect(ops[0].fillColor.g, 0);
    expect(ops[1].fillColor.r, 0);
    expect(ops[1].fillColor.g, 0);
    expect(ops[1].fillColor.b, 0);
    // k 0 0 0 1 (solo nero=1, resto 0) -> nero puro (0,0,0)
    expect(ops[2].fillColor.r, 0);
    expect(ops[2].fillColor.g, 0);
    expect(ops[2].fillColor.b, 0);
  });

  test('il testo avanza a destra fra una Tj e la successiva', () {
    final content = _ascii('BT /F1 10 Tf 100 200 Td (Hi) Tj (Yo) Tj ET');
    final ops = interpretContentStream(content, const {}).whereType<PdfTextOp>().toList();
    expect(ops.length, 2);
    expect(ops[0].text, 'Hi');
    expect(ops[0].x, 100);
    expect(ops[0].y, 200);
    expect(ops[0].fontSize, 10);
    expect(ops[1].text, 'Yo');
    expect(ops[1].x, greaterThan(ops[0].x));
    expect(ops[1].x, closeTo(110, 0.001));
  });

  test('un numero di aggiustamento TJ negativo aggiunge spazio extra fra due stringhe', () {
    final content = _ascii('BT /F1 10 Tf 0 0 Td [(Ab) -500 (Cd)] TJ ET');
    final ops = interpretContentStream(content, const {}).whereType<PdfTextOp>().toList();
    expect(ops.length, 2);
    expect(ops[0].text, 'Ab');
    expect(ops[0].x, 0);
    expect(ops[1].text, 'Cd');
    // avanzamento di "Ab" (10) + spazio extra dal -500 (5) = 15
    expect(ops[1].x, closeTo(15, 0.001));
  });

  test('q/Q salva e ripristina il colore di riempimento', () {
    final content = _ascii('1 0 0 rg q 0 1 0 rg 0 0 10 10 re f Q 0 0 10 10 re f');
    final ops = interpretContentStream(content, const {}).whereType<PdfPathOp>().toList();
    expect(ops.length, 2);
    expect(ops[0].fillColor.g, 1); // verde, dentro il q/Q
    expect(ops[1].fillColor.r, 1); // rosso, ripristinato dopo Q
    expect(ops[1].fillColor.g, 0);
  });

  test('il testo in modalità di resa invisibile (3 Tr) non produce un\'istruzione di disegno', () {
    final content = _ascii('BT /F1 10 Tf 3 Tr 0 0 Td (Nascosto) Tj ET');
    final ops = interpretContentStream(content, const {});
    expect(ops, isEmpty);
  });

  test('una immagine inline (BI...ID...EI) viene saltata senza interrompere il resto', () {
    final content = _ascii('q BI /W 1 /H 1 /BPC 8 /CS /G ID X EI Q 0 0 1 rg 0 0 5 5 re f');
    final ops = interpretContentStream(content, const {}).whereType<PdfPathOp>().toList();
    expect(ops.length, 1);
    expect(ops.first.fillColor.b, 1);
    expect(ops.first.fillColor.r, 0);
  });

  test('un font semplice con CMap /ToUnicode (beginbfchar) rimappa il codice al carattere giusto', () {
    // codice 0x41 ('A' in Latin-1) rimappato a 'à' (U+00E0): se la rimappatura
    // non venisse applicata il testo risulterebbe 'A' invece di 'à'.
    final cmap = _ascii('/CIDInit /ProcSet findresource begin\n'
        '12 dict begin\n'
        'begincmap\n'
        '1 begincodespacerange\n'
        '<00> <FF>\n'
        'endcodespacerange\n'
        '1 beginbfchar\n'
        '<41> <00E0>\n'
        'endbfchar\n'
        'endcmap\n');
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type1'),
          'BaseFont': const PdfName('Helvetica'),
          'ToUnicode': PdfStream(const {}, cmap),
        },
      },
    };
    final content = _ascii('BT /F1 10 Tf 0 0 Td (A) Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops.length, 1);
    expect(ops.first.text, '\u00E0');
  });

  test('un font composito (/Type0) legge i codici a 2 byte e li rimappa con bfrange (destinazione base)', () {
    // bfrange a destinazione singola: <lo> <hi> <destBase> incrementa la
    // destinazione di (codice - lo) per ciascun codice del range.
    final cmap = _ascii('begincmap\n'
        '1 beginbfrange\n'
        '<0000> <0002> <0048>\n'
        'endbfrange\n'
        'endcmap\n');
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type0'),
          'BaseFont': const PdfName('ABCDEF+Subset'),
          'ToUnicode': PdfStream(const {}, cmap),
        },
      },
    };
    // <000000010002> sono 3 codici a 2 byte: 0x0000, 0x0001, 0x0002.
    final content = _ascii('BT /F1 10 Tf 0 0 Td <000000010002> Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops.length, 1);
    expect(ops.first.text, 'HIJ');
  });

  test('un font composito (/Type0) rimappa i codici a 2 byte con bfrange a destinazioni esplicite', () {
    // bfrange ad array: <lo> <hi> [<d0> <d1> ...] dà una destinazione
    // esplicita per ciascun codice, senza incremento automatico.
    final cmap = _ascii('begincmap\n'
        '1 beginbfrange\n'
        '<0000> <0001> [<0058> <0059>]\n'
        'endbfrange\n'
        'endcmap\n');
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type0'),
          'BaseFont': const PdfName('ABCDEF+Subset'),
          'ToUnicode': PdfStream(const {}, cmap),
        },
      },
    };
    final content = _ascii('BT /F1 10 Tf 0 0 Td <00000001> Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops.length, 1);
    expect(ops.first.text, 'XY');
  });

  test('un font composito (/Type0) senza CMap /ToUnicode omette il testo invece di mostrare caratteri a caso', () {
    // senza una mappa, un codice a 2 byte è un indice in un font subsettato,
    // non un carattere Latin-1: va omesso (niente op) invece di produrre
    // il testo "storto"/illeggibile segnalato su PDF reali.
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type0'),
          'BaseFont': const PdfName('ABCDEF+Subset'),
        },
      },
    };
    final content = _ascii('BT /F1 10 Tf 0 0 Td <00410042> Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops, isEmpty);
  });

  test('un font semplice con /Widths usa la larghezza reale del glyph invece della stima fissa', () {
    // codice 65 ('A') largo un intero em (1000/1000), codice 66 ('B')
    // stretto (200/1000): con la vecchia stima fissa (0.5 em per carattere)
    // il secondo Tj sarebbe avanzato di 5, non di 10.
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type1'),
          'BaseFont': const PdfName('Arial'),
          'FirstChar': 65,
          'Widths': <Object?>[1000, 200],
        },
      },
    };
    final content = _ascii('BT /F1 10 Tf 0 0 Td (A) Tj (B) Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops.length, 2);
    expect(ops[0].x, 0);
    expect(ops[1].x, closeTo(10, 0.001));
  });

  test('un font composito (/Type0) usa le larghezze /W del CIDFont discendente invece della stima fissa', () {
    // CID 0 largo il doppio di un em (2000/1000): con la stima fissa
    // (0.5 em) o perfino con il default /DW (1 em) il secondo Tj sarebbe
    // avanzato rispettivamente di 5 o di 10, non di 20. Serve anche un
    // /ToUnicode minimo: senza una mappa un codice a 2 byte non produce
    // testo (vedi il test sull'omissione sopra), e senza testo non c'è
    // nessun PdfTextOp di cui controllare la posizione.
    final cmap = _ascii('begincmap\n1 beginbfchar\n<0000> <0058>\nendbfchar\nendcmap\n');
    final resources = <String, Object?>{
      'Font': <String, Object?>{
        'F1': <String, Object?>{
          'Subtype': const PdfName('Type0'),
          'BaseFont': const PdfName('ABCDEF+Subset'),
          'ToUnicode': PdfStream(const {}, cmap),
          'DescendantFonts': <Object?>[
            <String, Object?>{
              'DW': 1000,
              'W': <Object?>[0, <Object?>[2000]],
            },
          ],
        },
      },
    };
    final content = _ascii('BT /F1 10 Tf 0 0 Td <0000> Tj <0000> Tj ET');
    final ops = interpretContentStream(content, resources).whereType<PdfTextOp>().toList();
    expect(ops.length, 2);
    expect(ops[0].x, 0);
    expect(ops[1].x, closeTo(20, 0.001));
  });
}
