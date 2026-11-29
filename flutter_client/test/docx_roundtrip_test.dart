import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/docx/docx_model.dart';
import 'package:flutter_client/core/docs/docx/docx_reader.dart';
import 'package:flutter_client/core/docs/docx/docx_writer.dart';

void main() {
  test('scrive e rilegge un documento con formattazione mista', () {
    final doc = DocxDocument(blocks: [
      DocxParagraph(
        align: DocxAlign.center,
        runs: [
          DocxRun.text('Ciao ', const DocxRunStyle(bold: true)),
          DocxRun.text('mondo', const DocxRunStyle(italic: true, colorHex: 'FF0000', sizePt: 16)),
        ],
      ),
      DocxParagraph(
        align: DocxAlign.justify,
        runs: [
          DocxRun.text('Seconda riga', const DocxRunStyle(strike: true)),
          DocxRun.lineBreak(const DocxRunStyle()),
          DocxRun.text('dopo un a capo', const DocxRunStyle(underline: true)),
          DocxRun.text('\tcon un tab', const DocxRunStyle()),
        ],
      ),
    ]);

    final bytes = writeDocx(doc);
    final reread = readDocx(bytes);

    expect(reread.hasUnsupportedContent, isFalse);
    expect(reread.blocks.length, 2);

    final p0 = reread.blocks[0] as DocxParagraph;
    final p1 = reread.blocks[1] as DocxParagraph;

    expect(p0.align, DocxAlign.center);
    expect(p0.plainText, 'Ciao mondo');
    expect(p0.runs[0].style.bold, isTrue);
    expect(p0.runs[1].style.italic, isTrue);
    expect(p0.runs[1].style.colorHex, 'FF0000');
    expect(p0.runs[1].style.sizePt, 16.0);

    expect(p1.align, DocxAlign.justify);
    expect(p1.plainText, 'Seconda riga\ndopo un a capo\tcon un tab');
    expect(p1.runs[0].style.strike, isTrue);
    expect(p1.runs[2].style.underline, isTrue);
  });

  test('un documento vuoto si scrive e rilegge senza errori', () {
    final doc = DocxDocument.empty();
    final reread = readDocx(writeDocx(doc));
    expect(reread.blocks, hasLength(1));
    expect(reread.hasUnsupportedContent, isFalse);
  });

  test('scrive e rilegge elenchi, immagine e intestazione/piè di pagina', () {
    // il più piccolo PNG valido possibile: 1x1 trasparente
    final pngBytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    final doc = DocxDocument(
      blocks: [
        DocxParagraph(
          runs: [DocxRun.text('Prima voce', const DocxRunStyle())],
          list: const DocxListInfo(kind: DocxListKind.bullet),
        ),
        DocxParagraph(
          runs: [DocxRun.text('Seconda voce', const DocxRunStyle())],
          list: const DocxListInfo(kind: DocxListKind.bullet),
        ),
        DocxParagraph(
          runs: [DocxRun.text('Passo uno', const DocxRunStyle())],
          list: const DocxListInfo(kind: DocxListKind.numbered, level: 1),
        ),
        DocxParagraph(runs: [
          DocxRun.image(
            DocxImageData(bytes: pngBytes, widthPx: 50, heightPx: 50, extension: 'png'),
            const DocxRunStyle(),
          ),
        ]),
      ],
      header: [DocxParagraph(runs: [DocxRun.text('Intestazione di prova', const DocxRunStyle())])],
      footer: [DocxParagraph(runs: [DocxRun.text('Pagina 1', const DocxRunStyle())])],
    );

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);

    final blocks = reread.blocks.cast<DocxParagraph>();
    expect(blocks[0].list?.kind, DocxListKind.bullet);
    expect(blocks[0].list?.level, 0);
    expect(blocks[1].list?.kind, DocxListKind.bullet);
    expect(blocks[2].list?.kind, DocxListKind.numbered);
    expect(blocks[2].list?.level, 1);

    final imgRun = blocks[3].runs.firstWhere((r) => r.isImage);
    expect(imgRun.image!.bytes, pngBytes);
    expect(imgRun.image!.extension, 'png');
    expect(imgRun.image!.widthPx, closeTo(50, 0.1));
    expect(imgRun.image!.heightPx, closeTo(50, 0.1));

    expect(reread.header, isNotNull);
    expect((reread.header!.first as DocxParagraph).plainText, 'Intestazione di prova');
    expect(reread.footer, isNotNull);
    expect((reread.footer!.first as DocxParagraph).plainText, 'Pagina 1');
  });

  test('scrive e rilegge una tabella semplice', () {
    DocxTableCell cell(String text) =>
        DocxTableCell(paragraphs: [DocxParagraph(runs: [DocxRun.text(text, const DocxRunStyle())])]);

    final table = DocxTable(
      columnWidthsPx: [120, 200],
      rows: [
        DocxTableRow(cells: [cell('Nome'), cell('Ore')]),
        DocxTableRow(cells: [cell('Luca'), cell('275')]),
      ],
    );
    final doc = DocxDocument(blocks: [table]);

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);
    expect(reread.blocks, hasLength(1));
    final t = reread.blocks.single as DocxTable;
    expect(t.rows, hasLength(2));
    expect(t.rows[0].cells[0].paragraphs.first.plainText, 'Nome');
    expect(t.rows[0].cells[1].paragraphs.first.plainText, 'Ore');
    expect(t.rows[1].cells[0].paragraphs.first.plainText, 'Luca');
    expect(t.rows[1].cells[1].paragraphs.first.plainText, '275');
    expect(t.columnWidthsPx, hasLength(2));
    expect(t.columnWidthsPx[0], closeTo(120, 1));
    expect(t.columnWidthsPx[1], closeTo(200, 1));
  });

  test('scrive e rilegge una tabella con celle unite orizzontalmente e verticalmente', () {
    DocxTableCell cell(String text, {int colSpan = 1, int rowSpan = 1}) => DocxTableCell(
          paragraphs: [DocxParagraph(runs: [DocxRun.text(text, const DocxRunStyle())])],
          colSpan: colSpan,
          rowSpan: rowSpan,
        );

    // riga 0: un'intestazione che copre 2 colonne
    // riga 1: una cella a sinistra che si estende su 2 righe, più una cella normale
    // riga 2: solo la cella rimasta (la fusione verticale "copre" la colonna 0)
    final table = DocxTable(rows: [
      DocxTableRow(cells: [cell('Intestazione', colSpan: 2)]),
      DocxTableRow(cells: [cell('A', rowSpan: 2), cell('B1')]),
      DocxTableRow(cells: [cell('B2')]),
    ]);
    final doc = DocxDocument(blocks: [table]);

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);
    final t = reread.blocks.single as DocxTable;
    expect(t.rows, hasLength(3));
    expect(t.rows[0].cells, hasLength(1));
    expect(t.rows[0].cells[0].colSpan, 2);
    expect(t.rows[1].cells, hasLength(2));
    expect(t.rows[1].cells[0].rowSpan, 2);
    expect(t.rows[1].cells[0].paragraphs.first.plainText, 'A');
    expect(t.rows[1].cells[1].paragraphs.first.plainText, 'B1');
    // la riga 2 ha una sola cella "vera": l'altra è assorbita dalla fusione verticale
    expect(t.rows[2].cells, hasLength(1));
    expect(t.rows[2].cells[0].paragraphs.first.plainText, 'B2');
  });

  test('scrive e rilegge una nota a piè di pagina', () {
    final doc = DocxDocument(
      blocks: [
        DocxParagraph(runs: [
          DocxRun.text('Testo con una nota', const DocxRunStyle()),
          DocxRun.footnoteRef(1, const DocxRunStyle()),
        ]),
      ],
      footnotes: {
        1: [DocxParagraph(runs: [DocxRun.text('Questo è il contenuto della nota.', const DocxRunStyle())])],
      },
    );

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);
    final p = reread.blocks.single as DocxParagraph;
    final refRun = p.runs.firstWhere((r) => r.isFootnoteRef);
    expect(refRun.footnoteId, isNotNull);
    final content = reread.footnotes[refRun.footnoteId];
    expect(content, isNotNull);
    expect(content!.first.plainText, 'Questo è il contenuto della nota.');
  });

  test('scrive e rilegge una casella di testo', () {
    final doc = DocxDocument(blocks: [
      DocxParagraph(runs: [
        DocxRun.textBox(
          DocxTextBoxData(
            paragraphs: [
              DocxParagraph(runs: [DocxRun.text('Testo nella casella', const DocxRunStyle(bold: true))]),
            ],
            widthPx: 180,
            heightPx: 90,
          ),
          const DocxRunStyle(),
        ),
      ]),
    ]);

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);
    final p = reread.blocks.single as DocxParagraph;
    final boxRun = p.runs.firstWhere((r) => r.isTextBox);
    expect(boxRun.textBox!.paragraphs.first.plainText, 'Testo nella casella');
    expect(boxRun.textBox!.paragraphs.first.runs.first.style.bold, isTrue);
    expect(boxRun.textBox!.widthPx, closeTo(180, 0.5));
    expect(boxRun.textBox!.heightPx, closeTo(90, 0.5));
  });

  test('scrive e rilegge le 4 forme supportate', () {
    final presets = DocxShapePreset.values;
    final doc = DocxDocument(blocks: [
      DocxParagraph(
        runs: [
          for (final preset in presets)
            DocxRun.shape(
              DocxShapeData(preset: preset, widthPx: 60, heightPx: 40, fillHex: 'FF8800', lineHex: '003366'),
              const DocxRunStyle(),
            ),
        ],
      ),
    ]);

    final reread = readDocx(writeDocx(doc));

    expect(reread.hasUnsupportedContent, isFalse);
    final p = reread.blocks.single as DocxParagraph;
    final shapeRuns = p.runs.where((r) => r.isShape).toList();
    expect(shapeRuns, hasLength(presets.length));
    for (var i = 0; i < presets.length; i++) {
      expect(shapeRuns[i].shape!.preset, presets[i]);
      expect(shapeRuns[i].shape!.fillHex, 'FF8800');
      expect(shapeRuns[i].shape!.lineHex, '003366');
      expect(shapeRuns[i].shape!.widthPx, closeTo(60, 0.5));
      expect(shapeRuns[i].shape!.heightPx, closeTo(40, 0.5));
    }
  });
}
