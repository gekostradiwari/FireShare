import 'dart:typed_data';

/// Modello "artigianale" di un documento Word (.docx), scritto da zero per
/// FireShare. Copre: testo con formattazione di base (grassetto, corsivo,
/// sottolineato, barrato, dimensione, colore, allineamento), immagini
/// incorporate, elenchi puntati/numerati, un'intestazione/piè di pagina
/// unici, tabelle, note a piè di pagina, caselle di testo e alcune forme di
/// base. Resta fuori dal modello solo ciò che in
/// [DocxDocument.unsupportedElements] risulta non vuoto (es. tabelle
/// annidate dentro altre tabelle, disegni VML "vecchio stile", forme con
/// geometrie complesse, note di chiusura).

enum DocxAlign { left, center, right, justify }

enum DocxListKind { bullet, numbered }

/// Un paragrafo che fa parte di un elenco: [level] è la profondità (0 = primo
/// livello). La numerazione vera e propria (1, 2, 3… oppure a, b, c…) non è
/// salvata qui: la calcola Word stesso contando i paragrafi con lo stesso
/// [kind] e [level] che si susseguono.
class DocxListInfo {
  const DocxListInfo({required this.kind, this.level = 0});
  final DocxListKind kind;
  final int level;
}

/// Un'immagine incorporata nel testo (come un carattere molto grande).
class DocxImageData {
  const DocxImageData({
    required this.bytes,
    required this.widthPx,
    required this.heightPx,
    required this.extension,
  });

  final Uint8List bytes;

  /// Dimensioni "naturali" indicate nel documento, già convertite in pixel
  /// (96 dpi, la stessa convenzione di Word/CSS) per comodità di rendering.
  final double widthPx;
  final double heightPx;

  /// Estensione del file originale (png, jpeg, gif…), serve per re-incorporare
  /// l'immagine quando si risalva il documento.
  final String extension;
}

enum DocxShapePreset { rectangle, roundedRectangle, ellipse, line }

/// Una forma semplice (rettangolo, ovale, linea…), inserita in linea col
/// testo. Non copre posizionamento libero/rotazione/geometrie complesse:
/// quelle restano fuori dal modello (vedi [DocxDocument.unsupportedElements]).
class DocxShapeData {
  const DocxShapeData({
    required this.preset,
    required this.widthPx,
    required this.heightPx,
    this.fillHex,
    this.lineHex,
  });
  final DocxShapePreset preset;
  final double widthPx;
  final double heightPx;

  /// Colore di riempimento "RRGGBB", null = nessun riempimento.
  final String? fillHex;

  /// Colore del bordo "RRGGBB", null = nessun bordo.
  final String? lineHex;
}

/// Una casella di testo, trattata come un riquadro in linea col testo (non
/// come un oggetto fluttuante con testo che vi scorre attorno).
class DocxTextBoxData {
  const DocxTextBoxData({
    required this.paragraphs,
    required this.widthPx,
    required this.heightPx,
  });
  final List<DocxParagraph> paragraphs;
  final double widthPx;
  final double heightPx;
}

/// Formattazione di un tratto di testo (un "run" in gergo OOXML).
class DocxRunStyle {
  const DocxRunStyle({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.sizePt,
    this.colorHex,
  });

  final bool bold;
  final bool italic;
  final bool underline;
  final bool strike;

  /// Dimensione in punti tipografici (es. 12.0). Null = default dello stile.
  final double? sizePt;

  /// Colore testo come "RRGGBB" (senza #). Null = colore automatico.
  final String? colorHex;

  DocxRunStyle copyWith({
    bool? bold,
    bool? italic,
    bool? underline,
    bool? strike,
    double? sizePt,
    bool clearSize = false,
    String? colorHex,
    bool clearColor = false,
  }) =>
      DocxRunStyle(
        bold: bold ?? this.bold,
        italic: italic ?? this.italic,
        underline: underline ?? this.underline,
        strike: strike ?? this.strike,
        sizePt: clearSize ? null : (sizePt ?? this.sizePt),
        colorHex: clearColor ? null : (colorHex ?? this.colorHex),
      );

  @override
  bool operator ==(Object other) =>
      other is DocxRunStyle &&
      other.bold == bold &&
      other.italic == italic &&
      other.underline == underline &&
      other.strike == strike &&
      other.sizePt == sizePt &&
      other.colorHex == colorHex;

  @override
  int get hashCode => Object.hash(bold, italic, underline, strike, sizePt, colorHex);
}

enum DocxRunKind { text, lineBreak, image, shape, textBox, footnoteRef }

/// Un tratto di testo con una formattazione uniforme, oppure un elemento "non
/// testuale" dentro lo stesso paragrafo: un a capo manuale, un'immagine, una
/// forma, una casella di testo o un richiamo a nota a piè di pagina.
class DocxRun {
  DocxRun.text(this.text, this.style)
      : kind = DocxRunKind.text,
        image = null,
        shape = null,
        textBox = null,
        footnoteId = null;
  DocxRun.lineBreak(this.style)
      : kind = DocxRunKind.lineBreak,
        text = '',
        image = null,
        shape = null,
        textBox = null,
        footnoteId = null;
  DocxRun.image(DocxImageData data, this.style)
      : kind = DocxRunKind.image,
        text = '',
        image = data,
        shape = null,
        textBox = null,
        footnoteId = null;
  DocxRun.shape(DocxShapeData data, this.style)
      : kind = DocxRunKind.shape,
        text = '',
        image = null,
        shape = data,
        textBox = null,
        footnoteId = null;
  DocxRun.textBox(DocxTextBoxData data, this.style)
      : kind = DocxRunKind.textBox,
        text = '',
        image = null,
        shape = null,
        textBox = data,
        footnoteId = null;
  DocxRun.footnoteRef(int id, this.style)
      : kind = DocxRunKind.footnoteRef,
        text = '',
        image = null,
        shape = null,
        textBox = null,
        footnoteId = id;

  final DocxRunKind kind;
  String text;
  DocxRunStyle style;
  final DocxImageData? image;
  final DocxShapeData? shape;
  final DocxTextBoxData? textBox;
  final int? footnoteId;

  bool get isLineBreak => kind == DocxRunKind.lineBreak;
  bool get isImage => kind == DocxRunKind.image;
  bool get isShape => kind == DocxRunKind.shape;
  bool get isTextBox => kind == DocxRunKind.textBox;
  bool get isFootnoteRef => kind == DocxRunKind.footnoteRef;
}

/// Un elemento "a livello di blocco" nel corpo del documento (o in una
/// cella/nota/intestazione): un paragrafo o una tabella.
abstract class DocxBlock {}

class DocxParagraph extends DocxBlock {
  DocxParagraph({List<DocxRun>? runs, this.align = DocxAlign.left, this.list}) : runs = runs ?? [];

  List<DocxRun> runs;
  DocxAlign align;

  /// Non null se il paragrafo è una voce di un elenco puntato/numerato.
  DocxListInfo? list;

  String get plainText =>
      runs.where((r) => r.kind == DocxRunKind.text || r.kind == DocxRunKind.lineBreak).map((r) => r.isLineBreak ? '\n' : r.text).join();
}

/// Una cella di tabella: per restare semplici, il suo contenuto è sempre una
/// lista di paragrafi (una tabella dentro un'altra tabella non è supportata:
/// viene segnalata in [DocxDocument.unsupportedElements]).
class DocxTableCell {
  DocxTableCell({List<DocxParagraph>? paragraphs, this.colSpan = 1, this.rowSpan = 1})
      : paragraphs = paragraphs ?? [DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())])];

  List<DocxParagraph> paragraphs;

  /// Quante colonne occupa questa cella (fusione orizzontale).
  int colSpan;

  /// Quante righe occupa questa cella (fusione verticale): le celle "coperte"
  /// dalla fusione non compaiono come celle separate nella riga successiva.
  int rowSpan;
}

class DocxTableRow {
  DocxTableRow({List<DocxTableCell>? cells}) : cells = cells ?? [];
  List<DocxTableCell> cells;
}

class DocxTable extends DocxBlock {
  DocxTable({List<DocxTableRow>? rows, List<double>? columnWidthsPx})
      : rows = rows ?? [],
        columnWidthsPx = columnWidthsPx ?? [];

  List<DocxTableRow> rows;

  /// Larghezza di ciascuna colonna in pixel (dal `<w:tblGrid>`); vuota se non
  /// indicata nel documento originale.
  List<double> columnWidthsPx;
}

class DocxDocument {
  DocxDocument({
    List<DocxBlock>? blocks,
    this.header,
    this.footer,
    Map<int, List<DocxParagraph>>? footnotes,
    Set<String>? unsupportedElements,
  })  : blocks = blocks ?? [],
        footnotes = footnotes ?? <int, List<DocxParagraph>>{},
        unsupportedElements = unsupportedElements ?? <String>{};

  /// Il corpo del documento: paragrafi e tabelle, nell'ordine in cui compaiono.
  List<DocxBlock> blocks;

  /// Intestazione e piè di pagina "unici" (non distinti per pagina
  /// pari/dispari/prima pagina): null se il documento non ne ha.
  List<DocxBlock>? header;
  List<DocxBlock>? footer;

  /// Contenuto delle note a piè di pagina, con una chiave intera arbitraria
  /// (riassegnata in sequenza quando si risalva): [DocxRun.footnoteRef] la
  /// referenzia con lo stesso numero.
  Map<int, List<DocxParagraph>> footnotes;

  /// Nomi (locali) di elementi OOXML incontrati in lettura che il nostro
  /// motore non sa ancora interpretare (es. "object" per gli oggetti OLE,
  /// "endnoteReference" per le note di chiusura). Se non è vuoto, l'editor
  /// deve avvisare che aprendo e risalvando il file quel contenuto andrebbe
  /// perso.
  final Set<String> unsupportedElements;

  bool get hasUnsupportedContent => unsupportedElements.isNotEmpty;

  factory DocxDocument.empty() =>
      DocxDocument(blocks: [DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())])]);
}

class DocxFormatException implements Exception {
  const DocxFormatException(this.message);
  final String message;
  @override
  String toString() => message;
}
