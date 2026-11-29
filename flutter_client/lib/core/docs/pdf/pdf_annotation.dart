import 'pdf_content.dart' show PdfColor;

/// Tipo di annotazione utente supportato: una nota puntuale (un appunto di
/// testo in un punto preciso della pagina), un evidenziatore (un
/// rettangolo colorato semi-trasparente), oppure un testo libero (un
/// riquadro con del testo scritto direttamente sulla pagina, visibile
/// senza dover aprire nulla — a differenza della nota, che resta
/// un'iconcina finché non la si tocca). Per ora non serviva altro: lo
/// scopo del task è "visualizzazione + annotazioni", non un editor PDF
/// completo.
enum PdfAnnotationType { note, highlight, freeText }

/// Una singola annotazione aggiunta dall'utente su una pagina. Le
/// coordinate sono nello spazio della pagina PDF — origine in basso a
/// sinistra, assi in punti, NON ancora capovolte per lo schermo — la
/// stessa convenzione usata da pdf_content.dart/pdf_reader.dart, così
/// l'annotazione resta corretta indipendentemente da zoom e rotazione.
class PdfAnnotation {
  PdfAnnotation({
    required this.id,
    required this.pageIndex,
    required this.type,
    required this.x,
    required this.y,
    this.x2 = 0,
    this.y2 = 0,
    required this.color,
    this.text = '',
  });

  /// Identificatore locale (contatore crescente), usato solo per trovare e
  /// rimuovere un'annotazione nella sessione corrente: non viene scritto
  /// nel PDF.
  final int id;

  final int pageIndex;
  final PdfAnnotationType type;

  /// Nota: il punto in cui è stata posata.
  /// Evidenziatore e testo libero: un angolo del rettangolo (l'altro è
  /// [x2]/[y2]).
  final double x;
  final double y;

  /// Usati per l'evidenziatore e il testo libero: l'angolo opposto del
  /// rettangolo (per la nota restano 0, inutilizzati).
  final double x2;
  final double y2;

  final PdfColor color;

  /// Commento testuale: obbligatorio solo concettualmente per la nota e
  /// per il testo libero (senza testo il testo libero non disegna nulla),
  /// ma resta una semplice String che può essere vuota; per l'evidenziatore
  /// è opzionale.
  final String text;

  double get rectXMin => x < x2 ? x : x2;
  double get rectXMax => x < x2 ? x2 : x;
  double get rectYMin => y < y2 ? y : y2;
  double get rectYMax => y < y2 ? y2 : y;
}
