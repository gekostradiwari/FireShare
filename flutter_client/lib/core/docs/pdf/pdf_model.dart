import 'dart:typed_data';

/// Modello di basso livello per un file PDF.
///
/// Scopo di questo motore (deciso insieme all'utente): "vedere" un PDF
/// esistente e aggiungerci sopra delle annotazioni nostre, non modificarne
/// il contenuto originale. Il modello è quindi scarno:
/// - un valore PDF grezzo è rappresentato con i tipi Dart più diretti
///   possibile: null, bool, num, String, List<Object?>, Map<String, Object?>;
/// - tre classi coprono ciò che Dart non ha già: [PdfName] (per distinguere
///   un /Nome da una stringa), [PdfRef] (riferimento indiretto "N G R") e
///   [PdfStream] (dizionario + byte grezzi, ancora secondo i filtri
///   dichiarati nel dizionario, non ancora decodificati).
///
/// La lettura vera e propria è in pdf_reader.dart; l'interpretazione degli
/// operatori di uno stream di contenuto (per disegnare una pagina) e il
/// livello di annotazioni/scrittura arrivano in file successivi.

class PdfName {
  const PdfName(this.value);

  /// Il nome senza la barra iniziale (es. "Type", non "/Type").
  final String value;

  @override
  bool operator ==(Object other) => other is PdfName && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => '/$value';
}

/// Riferimento indiretto "N G R" (numero oggetto, numero di generazione).
class PdfRef {
  const PdfRef(this.num, this.gen);

  final int num;
  final int gen;

  @override
  bool operator ==(Object other) => other is PdfRef && other.num == num && other.gen == gen;

  @override
  int get hashCode => Object.hash(num, gen);

  @override
  String toString() => '$num $gen R';
}

/// Un oggetto-stream: dizionario più byte grezzi, ancora da decodificare
/// secondo il/i filtro/i dichiarato/i in [dict] (es. /FlateDecode).
class PdfStream {
  PdfStream(this.dict, this.rawBytes);

  final Map<String, Object?> dict;
  final Uint8List rawBytes;
}

class PdfFormatException implements Exception {
  const PdfFormatException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Una pagina già risolta: dimensioni in punti, rotazione, risorse (il
/// dizionario /Resources grezzo, usato dall'interprete di contenuto) e il
/// contenuto decodificato (byte dei content stream, concatenati se erano
/// più di uno, filtri già tolti).
class PdfPage {
  PdfPage({
    required this.index,
    required this.objNum,
    required this.originXPt,
    required this.originYPt,
    required this.widthPt,
    required this.heightPt,
    required this.rotate,
    required this.resources,
    required this.contentBytes,
  });

  final int index; // 0-based
  /// Numero dell'oggetto PDF di questa pagina, o -1 se non determinabile.
  /// Serve a un futuro scrittore di annotazioni per sapere quale oggetto
  /// aggiornare (il suo /Annots) senza toccare il resto del file.
  final int objNum;
  /// Angolo in basso a sinistra del MediaBox, nello stesso spazio di
  /// coordinate in cui sono già espresse le posizioni di [contentBytes]
  /// (quello del content stream, non spostato a (0,0)): quasi sempre (0,0),
  /// ma un MediaBox come "12 12 600 800" avrebbe origine (12,12). Chi
  /// disegna la pagina deve sottrarre questa origine per ottenere
  /// coordinate locali da 0 a [widthPt]/[heightPt].
  final double originXPt;
  final double originYPt;
  final double widthPt;
  final double heightPt;
  /// Gradi di rotazione da applicare in visualizzazione: 0, 90, 180 o 270.
  final int rotate;
  final Map<String, Object?> resources;
  final Uint8List contentBytes;
}

/// Il documento: le pagine già risolte, più la tabella completa degli
/// oggetti indiretti e i byte originali del file — servono entrambi non
/// per la visualizzazione ma per un futuro scrittore che aggiunga
/// annotazioni con un aggiornamento incrementale senza toccare il resto.
class PdfDocument {
  PdfDocument({
    required this.pages,
    required this.objects,
    required this.sourceBytes,
    required this.rootObjNum,
  });

  final List<PdfPage> pages;
  final Map<int, Object?> objects;
  final Uint8List sourceBytes;

  /// Numero dell'oggetto Catalog (/Root), o -1 se non determinabile.
  /// Serve a un futuro scrittore di annotazioni per scrivere un trailer
  /// di aggiornamento incrementale corretto senza dover ricercare di
  /// nuovo la radice.
  final int rootObjNum;
}
