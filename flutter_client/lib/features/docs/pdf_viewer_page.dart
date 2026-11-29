import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/docs/pdf/pdf_annotation.dart';
import '../../core/docs/pdf/pdf_content.dart';
import '../../core/docs/pdf/pdf_model.dart';
import '../../core/docs/pdf/pdf_reader.dart';
import '../../core/docs/pdf/pdf_writer.dart';

/// Tavolozza di colori fissa per le annotazioni: niente color picker
/// completo, solo poche scelte comode (coerente con lo scopo limitato
/// "visualizzazione + annotazioni", non un editor PDF completo).
const List<PdfColor> _kAnnotationPalette = [
  PdfColor(1.0, 0.92, 0.23), // giallo
  PdfColor(0.30, 0.85, 0.39), // verde
  PdfColor(1.0, 0.45, 0.45), // rosso
  PdfColor(0.40, 0.70, 1.0), // azzurro
];

/// Dallo spazio del canvas (punti, prima dello zoom, con /Rotate già
/// applicato: lo stesso spazio in cui [PdfPagePainter] disegna dopo
/// `canvas.scale(zoom)`) allo spazio della pagina PDF (origine in basso a
/// sinistra, asse y verso l'alto, non ruotato). È l'inversa esatta di
/// [PdfPagePainter._toCanvas], verificata invertendo a mano ciascuno dei
/// quattro casi (0/90/180/270) e poi controllando il percorso
/// andata-e-ritorno su un paio di punti di prova.
(double, double) pdfPointFromCanvas(double fx, double fy, PdfPage page) {
  final w = page.widthPt;
  final h = page.heightPt;
  double nx, ny;
  if (page.rotate == 90) {
    nx = fy;
    ny = h - fx;
  } else if (page.rotate == 180) {
    nx = w - fx;
    ny = h - fy;
  } else if (page.rotate == 270) {
    nx = w - fy;
    ny = fx;
  } else {
    nx = fx;
    ny = fy;
  }
  final x = nx + page.originXPt;
  final y = page.originYPt + h - ny;
  return (x, y);
}

/// Visualizzatore di un file .pdf: apre il file con il nostro motore
/// artigianale (core/docs/pdf), interpreta il contenuto di ogni pagina e lo
/// disegna con un CustomPainter. Si può sfogliare le pagine, fare zoom/pan,
/// e aggiungere due tipi di annotazione (nota puntuale, evidenziatore)
/// che restano finché la pagina resta aperta in questa sessione — salvarle
/// nel file è un passo successivo (pdf_writer.dart).
class PdfViewerPage extends StatefulWidget {
  const PdfViewerPage({
    super.key,
    required this.initialBytes,
    required this.fileName,
    this.onSave,
  });

  final Uint8List initialBytes;
  final String fileName;

  /// Chiamato quando l'utente salva: riceve i byte del PDF con le
  /// annotazioni correnti scritte dentro (vedi pdf_writer.dart). Se è
  /// null non compare alcun pulsante "Salva" — comodo per aprire un file
  /// in sola visualizzazione.
  final Future<void> Function(Uint8List bytes)? onSave;

  @override
  State<PdfViewerPage> createState() => _PdfViewerPageState();
}

class _PdfViewerPageState extends State<PdfViewerPage> {
  PdfDocument? _doc;
  String? _loadError;
  int _pageIndex = 0;
  final Map<int, List<PdfDrawOp>> _opsCache = {};

  final List<PdfAnnotation> _annotations = [];
  int _nextAnnotationId = 1;
  bool _dirty = false;
  bool _saving = false;
  PdfAnnotationType? _tool; // null = nessuno strumento attivo, si naviga/zooma normalmente
  PdfColor _currentColor = _kAnnotationPalette.first;
  Offset? _dragStart;
  Offset? _dragCurrent;

  @override
  void initState() {
    super.initState();
    try {
      _doc = readPdf(widget.initialBytes);
    } catch (e) {
      _loadError = 'Non è stato possibile aprire il file: $e';
    }
  }

  Object? _resolve(Object? v) {
    final doc = _doc;
    if (doc == null) return v;
    var cur = v;
    var guard = 0;
    while (cur is PdfRef && guard < 32) {
      cur = doc.objects[cur.num];
      guard++;
    }
    return cur;
  }

  List<PdfDrawOp> _opsFor(int index) {
    return _opsCache.putIfAbsent(index, () {
      final page = _doc!.pages[index];
      return interpretContentStream(page.contentBytes, page.resources, resolve: _resolve);
    });
  }

  List<PdfAnnotation> _annotationsForPage(int index) {
    return _annotations.where((a) => a.pageIndex == index).toList();
  }

  void _toggleTool(PdfAnnotationType type) {
    setState(() {
      _tool = _tool == type ? null : type;
      _dragStart = null;
      _dragCurrent = null;
    });
  }

  /// Evidenziatore e testo libero si posano trascinando per disegnare un
  /// riquadro; la nota si posa con un semplice tocco (vedi onTapUp).
  bool _isDragTool(PdfAnnotationType? type) =>
      type == PdfAnnotationType.highlight || type == PdfAnnotationType.freeText;

  String _modeBannerText() {
    if (_tool == PdfAnnotationType.note) return 'Modalità nota: tocca la pagina per aggiungere un appunto.';
    if (_tool == PdfAnnotationType.highlight) return 'Modalità evidenziatore: trascina per disegnare un rettangolo.';
    return 'Modalità testo libero: trascina per disegnare un riquadro, poi scrivi il testo.';
  }

  Future<void> _addNoteAt((double, double) p) async {
    final text = await _promptText(title: 'Nuova nota');
    if (text == null) return; // annullato dall'utente
    setState(() {
      _annotations.add(PdfAnnotation(
        id: _nextAnnotationId++,
        pageIndex: _pageIndex,
        type: PdfAnnotationType.note,
        x: p.$1,
        y: p.$2,
        color: _currentColor,
        text: text,
      ));
      _dirty = true;
    });
  }

  void _commitHighlight((double, double) p1, (double, double) p2) {
    // un rettangolo troppo piccolo è quasi certamente solo un tocco
    // accidentale durante il trascinamento, non un vero evidenziatore
    final dx = (p1.$1 - p2.$1).abs();
    final dy = (p1.$2 - p2.$2).abs();
    if (dx < 2 && dy < 2) return;
    setState(() {
      _annotations.add(PdfAnnotation(
        id: _nextAnnotationId++,
        pageIndex: _pageIndex,
        type: PdfAnnotationType.highlight,
        x: p1.$1,
        y: p1.$2,
        x2: p2.$1,
        y2: p2.$2,
        color: _currentColor,
      ));
      _dirty = true;
    });
  }

  Future<void> _commitFreeText((double, double) p1, (double, double) p2) async {
    // come per l'evidenziatore: un riquadro minuscolo è quasi certamente un
    // tocco accidentale, non un vero riquadro di testo.
    final dx = (p1.$1 - p2.$1).abs();
    final dy = (p1.$2 - p2.$2).abs();
    if (dx < 2 && dy < 2) return;
    final text = await _promptText(title: 'Nuovo testo');
    // a differenza della nota (che resta visibile come iconcina anche
    // senza testo), un riquadro di testo libero senza testo non
    // disegnerebbe nulla: non ha senso crearlo.
    if (text == null || text.trim().isEmpty) return;
    setState(() {
      _annotations.add(PdfAnnotation(
        id: _nextAnnotationId++,
        pageIndex: _pageIndex,
        type: PdfAnnotationType.freeText,
        x: p1.$1,
        y: p1.$2,
        x2: p2.$1,
        y2: p2.$2,
        color: _currentColor,
        text: text,
      ));
      _dirty = true;
    });
  }

  Future<String?> _promptText({required String title}) {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: TextField(
            controller: controller,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(hintText: 'Testo del commento (opzionale)'),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Annulla')),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Salva'),
            ),
          ],
        );
      },
    );
  }

  IconData _annotationIcon(PdfAnnotationType type) {
    if (type == PdfAnnotationType.note) return Icons.push_pin;
    if (type == PdfAnnotationType.highlight) return Icons.border_color;
    return Icons.text_fields;
  }

  String _annotationLabel(PdfAnnotationType type) {
    if (type == PdfAnnotationType.note) return 'Nota';
    if (type == PdfAnnotationType.highlight) return 'Evidenziatore';
    return 'Testo libero';
  }

  void _showAnnotationsPanel() {
    final list = _annotationsForPage(_pageIndex);
    showModalBottomSheet<void>(
      context: context,
      builder: (context) {
        if (list.isEmpty) {
          return const Padding(
            padding: EdgeInsets.all(24),
            child: Text('Nessuna annotazione in questa pagina.'),
          );
        }
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final a in list)
                ListTile(
                  leading: Icon(_annotationIcon(a.type), color: _toFlutterColor(a.color)),
                  title: Text(a.text.isEmpty ? '(senza testo)' : a.text),
                  subtitle: Text(_annotationLabel(a.type)),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: 'Elimina',
                    onPressed: () {
                      setState(() {
                        _annotations.removeWhere((x) => x.id == a.id);
                        _dirty = true;
                      });
                      Navigator.pop(context);
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _save() async {
    final doc = _doc;
    if (doc == null || widget.onSave == null) return;
    setState(() => _saving = true);
    try {
      final bytes = writePdfAnnotations(doc, _annotations);
      await widget.onSave!(bytes);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Annotazioni salvate')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Errore nel salvataggio: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loadError != null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.fileName)),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_loadError!, textAlign: TextAlign.center),
          ),
        ),
      );
    }
    final doc = _doc;
    if (doc == null) {
      return Scaffold(appBar: AppBar(title: Text(widget.fileName)));
    }

    final page = doc.pages[_pageIndex];
    final rotated = page.rotate == 90 || page.rotate == 270;
    final displayW = rotated ? page.heightPt : page.widthPt;
    final displayH = rotated ? page.widthPt : page.heightPt;
    final aspect = (displayW > 0 && displayH > 0) ? displayW / displayH : 1.0;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.fileName),
        actions: [
          IconButton(
            tooltip: 'Aggiungi nota',
            icon: Icon(Icons.push_pin, color: _tool == PdfAnnotationType.note ? Theme.of(context).colorScheme.primary : null),
            onPressed: () => _toggleTool(PdfAnnotationType.note),
          ),
          IconButton(
            tooltip: 'Evidenzia',
            icon: Icon(Icons.border_color, color: _tool == PdfAnnotationType.highlight ? Theme.of(context).colorScheme.primary : null),
            onPressed: () => _toggleTool(PdfAnnotationType.highlight),
          ),
          IconButton(
            tooltip: 'Testo libero',
            icon: Icon(Icons.text_fields, color: _tool == PdfAnnotationType.freeText ? Theme.of(context).colorScheme.primary : null),
            onPressed: () => _toggleTool(PdfAnnotationType.freeText),
          ),
          PopupMenuButton<PdfColor>(
            tooltip: 'Colore annotazione',
            icon: Icon(Icons.circle, color: _toFlutterColor(_currentColor)),
            onSelected: (c) => setState(() => _currentColor = c),
            itemBuilder: (context) => [
              for (final c in _kAnnotationPalette)
                PopupMenuItem(value: c, child: Icon(Icons.circle, color: _toFlutterColor(c))),
            ],
          ),
          IconButton(
            tooltip: 'Annotazioni di questa pagina',
            icon: const Icon(Icons.list_alt),
            onPressed: _showAnnotationsPanel,
          ),
          if (widget.onSave != null)
            IconButton(
              tooltip: 'Salva',
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save),
              onPressed: (_dirty && !_saving) ? _save : null,
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Center(child: Text('${_pageIndex + 1} / ${doc.pages.length}')),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_tool != null)
            Container(
              width: double.infinity,
              color: Theme.of(context).colorScheme.primaryContainer,
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
              child: Text(_modeBannerText(), style: const TextStyle(fontSize: 12)),
            ),
          Expanded(
            child: Builder(
              builder: (context) {
                // InteractiveViewer intercetta i gesti di trascinamento per
                // conto proprio ANCHE quando panEnabled/scaleEnabled sono
                // false (i documenti ufficiali dicono che le sue callback di
                // interazione vengono comunque chiamate), quindi disattivarlo
                // con quei flag non basta a liberare il trascinamento per
                // l'evidenziatore: va tolto proprio dall'albero dei widget
                // mentre uno strumento di annotazione è attivo.
                final pageArea = Center(
                  child: AspectRatio(
                    aspectRatio: aspect,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                      final size = Size(
                        constraints.maxWidth.isFinite ? constraints.maxWidth : displayW,
                        constraints.maxHeight.isFinite ? constraints.maxHeight : displayH,
                      );
                      final rotatedW = rotated ? page.heightPt : page.widthPt;
                      final zoom = rotatedW > 0 ? size.width / rotatedW : 1.0;

                      (double, double) toPageSpace(Offset local) {
                        final fx = zoom > 0 ? local.dx / zoom : local.dx;
                        final fy = zoom > 0 ? local.dy / zoom : local.dy;
                        return pdfPointFromCanvas(fx, fy, page);
                      }

                      return Stack(
                        children: [
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapUp: _tool == PdfAnnotationType.note
                                ? (details) => _addNoteAt(toPageSpace(details.localPosition))
                                : null,
                            onPanStart: _isDragTool(_tool)
                                ? (details) => setState(() {
                                      _dragStart = details.localPosition;
                                      _dragCurrent = details.localPosition;
                                    })
                                : null,
                            onPanUpdate: _isDragTool(_tool)
                                ? (details) => setState(() => _dragCurrent = details.localPosition)
                                : null,
                            onPanEnd: _isDragTool(_tool)
                                ? (details) {
                                    final start = _dragStart;
                                    final current = _dragCurrent;
                                    final tool = _tool;
                                    setState(() {
                                      _dragStart = null;
                                      _dragCurrent = null;
                                    });
                                    if (start == null || current == null) return;
                                    if (tool == PdfAnnotationType.freeText) {
                                      _commitFreeText(toPageSpace(start), toPageSpace(current));
                                    } else {
                                      _commitHighlight(toPageSpace(start), toPageSpace(current));
                                    }
                                  }
                                : null,
                            child: CustomPaint(
                              size: size,
                              painter: PdfPagePainter(
                                page: page,
                                ops: _opsFor(_pageIndex),
                                annotations: _annotationsForPage(_pageIndex),
                              ),
                            ),
                          ),
                          if (_dragStart != null && _dragCurrent != null)
                            Positioned.fromRect(
                              rect: Rect.fromPoints(_dragStart!, _dragCurrent!),
                              child: IgnorePointer(
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: _toFlutterColor(_currentColor).withOpacity(0.35),
                                    border: Border.all(color: _toFlutterColor(_currentColor)),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                      },
                    ),
                  ),
                );
                if (_tool == null) {
                  return InteractiveViewer(
                    minScale: 0.5,
                    maxScale: 4,
                    child: pageArea,
                  );
                }
                return pageArea;
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: 'Pagina precedente',
                  icon: const Icon(Icons.chevron_left),
                  onPressed: _pageIndex > 0 ? () => setState(() => _pageIndex--) : null,
                ),
                IconButton(
                  tooltip: 'Pagina successiva',
                  icon: const Icon(Icons.chevron_right),
                  onPressed: _pageIndex < doc.pages.length - 1 ? () => setState(() => _pageIndex++) : null,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Color _toFlutterColor(PdfColor c) {
  final r = (c.r < 0 ? 0.0 : (c.r > 1 ? 1.0 : c.r));
  final g = (c.g < 0 ? 0.0 : (c.g > 1 ? 1.0 : c.g));
  final b = (c.b < 0 ? 0.0 : (c.b > 1 ? 1.0 : c.b));
  return Color.fromRGBO((r * 255).round(), (g * 255).round(), (b * 255).round(), 1.0);
}

/// Disegna una singola pagina PDF già interpretata ([PdfDrawOp]) più le sue
/// annotazioni su un canvas Flutter: si occupa di tutto ciò che il motore
/// di interpretazione (pdf_content.dart) lascia volutamente a questo
/// livello — capovolgere l'asse y (PDF ha origine in basso a sinistra,
/// Flutter in alto a sinistra), applicare /Rotate e scalare per riempire
/// [size].
class PdfPagePainter extends CustomPainter {
  PdfPagePainter({required this.page, required this.ops, this.annotations = const []});

  final PdfPage page;
  final List<PdfDrawOp> ops;
  final List<PdfAnnotation> annotations;

  @override
  void paint(Canvas canvas, Size size) {
    final w = page.widthPt;
    final h = page.heightPt;
    final rotated = page.rotate == 90 || page.rotate == 270;
    final rotatedW = rotated ? h : w;
    final rotatedH = rotated ? w : h;
    final zoom = rotatedW > 0 ? size.width / rotatedW : 1.0;

    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));
    if (zoom > 0 && zoom.isFinite) canvas.scale(zoom);

    canvas.drawRect(
      Rect.fromLTWH(0, 0, rotatedW > 0 ? rotatedW : size.width, rotatedH > 0 ? rotatedH : size.height),
      Paint()..color = const Color(0xFFFFFFFF),
    );

    for (final op in ops) {
      if (op is PdfPathOp) _paintPath(canvas, op, w, h);
      if (op is PdfTextOp) _paintText(canvas, op, w, h);
    }
    for (final a in annotations) {
      _paintAnnotation(canvas, a, w, h);
    }
    canvas.restore();
  }

  /// Dallo spazio di pagina PDF (origine [page.originXPt]/[page.originYPt],
  /// asse y verso l'alto) allo spazio del canvas (origine in alto a
  /// sinistra, asse y verso il basso, con /Rotate già applicato): un
  /// capovolgimento dell'asse y seguito, per le rotazioni di 90/180/270
  /// gradi, dalla formula esatta per quel caso (PDF ammette solo multipli
  /// di 90, quindi è più semplice e sicuro trattare i quattro casi
  /// separatamente piuttosto che comporre una rotazione generica). La
  /// funzione [pdfPointFromCanvas] in cima a questo file ne è l'esatta
  /// inversa, usata per posare le annotazioni dove l'utente tocca.
  (double, double) _toCanvas(double x, double y, double w, double h) {
    final nx = x - page.originXPt;
    final ny = page.originYPt + h - y;
    if (page.rotate == 90) return (h - ny, nx);
    if (page.rotate == 180) return (w - nx, h - ny);
    if (page.rotate == 270) return (ny, w - nx);
    return (nx, ny);
  }

  void _paintPath(Canvas canvas, PdfPathOp op, double w, double h) {
    final path = Path();
    for (final cmd in op.commands) {
      if (cmd is PdfMoveTo) {
        final p = _toCanvas(cmd.x, cmd.y, w, h);
        path.moveTo(p.$1, p.$2);
      } else if (cmd is PdfLineTo) {
        final p = _toCanvas(cmd.x, cmd.y, w, h);
        path.lineTo(p.$1, p.$2);
      } else if (cmd is PdfCurveTo) {
        final p1 = _toCanvas(cmd.x1, cmd.y1, w, h);
        final p2 = _toCanvas(cmd.x2, cmd.y2, w, h);
        final p3 = _toCanvas(cmd.x3, cmd.y3, w, h);
        path.cubicTo(p1.$1, p1.$2, p2.$1, p2.$2, p3.$1, p3.$2);
      } else if (cmd is PdfClosePath) {
        path.close();
      }
    }
    path.fillType = op.evenOdd ? PathFillType.evenOdd : PathFillType.nonZero;
    if (op.fill) {
      canvas.drawPath(path, Paint()..style = PaintingStyle.fill..color = _toFlutterColor(op.fillColor));
    }
    if (op.stroke) {
      final width = op.strokeWidth <= 0 ? 1.0 : (op.strokeWidth > 200 ? 200.0 : op.strokeWidth);
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = _toFlutterColor(op.strokeColor)
          ..strokeWidth = width,
      );
    }
  }

  void _paintText(Canvas canvas, PdfTextOp op, double w, double h) {
    if (op.text.isEmpty || op.fontSize <= 0) return;
    final p = _toCanvas(op.x, op.y, w, h);
    canvas.save();
    canvas.translate(p.$1, p.$2);
    // l'angolo del testo è nello spazio di pagina (y verso l'alto,
    // antiorario); nello spazio del canvas (y verso il basso) la stessa
    // rotazione visiva corrisponde, per come ruota canvas.rotate, al segno
    // opposto.
    canvas.rotate(-op.angle);
    final style = TextStyle(
      fontSize: op.fontSize,
      color: _toFlutterColor(op.color),
      fontFamily: op.fontHint.monospace ? 'monospace' : (op.fontHint.serif ? 'serif' : null),
      fontWeight: op.fontHint.bold ? FontWeight.bold : FontWeight.normal,
      fontStyle: op.fontHint.italic ? FontStyle.italic : FontStyle.normal,
    );
    final painter = TextPainter(
      text: TextSpan(text: op.text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    // l'origine PDF è sulla linea di base: la spostiamo in alto di circa
    // l'ascendente del font (stima, senza le metriche reali) per
    // avvicinarsi a dove TextPainter (che parte dall'angolo in alto a
    // sinistra) deve cominciare a disegnare.
    painter.paint(canvas, Offset(0, -op.fontSize * 0.85));
    canvas.restore();
  }

  void _paintAnnotation(Canvas canvas, PdfAnnotation a, double w, double h) {
    final color = _toFlutterColor(a.color);
    if (a.type == PdfAnnotationType.highlight) {
      final p1 = _toCanvas(a.rectXMin, a.rectYMin, w, h);
      final p2 = _toCanvas(a.rectXMax, a.rectYMax, w, h);
      final rect = Rect.fromPoints(Offset(p1.$1, p1.$2), Offset(p2.$1, p2.$2));
      canvas.drawRect(rect, Paint()..color = color.withOpacity(0.35));
    } else if (a.type == PdfAnnotationType.freeText) {
      if (a.text.isEmpty) return;
      final p1 = _toCanvas(a.rectXMin, a.rectYMin, w, h);
      final p2 = _toCanvas(a.rectXMax, a.rectYMax, w, h);
      final rect = Rect.fromPoints(Offset(p1.$1, p1.$2), Offset(p2.$1, p2.$2));
      final maxWidth = rect.width > 0 ? rect.width : double.infinity;
      final painter = TextPainter(
        text: TextSpan(text: a.text, style: TextStyle(color: color, fontSize: 12)),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: maxWidth);
      // ritaglia al riquadro: un testo più lungo del previsto non deve
      // spandersi arbitrariamente sopra il resto della pagina.
      canvas.save();
      canvas.clipRect(rect);
      painter.paint(canvas, rect.topLeft);
      canvas.restore();
    } else {
      final p = _toCanvas(a.x, a.y, w, h);
      final center = Offset(p.$1, p.$2);
      canvas.drawCircle(center, 6, Paint()..color = color);
      canvas.drawCircle(
        center,
        6,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const Color(0xFF000000),
      );
    }
  }

  @override
  bool shouldRepaint(covariant PdfPagePainter oldDelegate) =>
      oldDelegate.page != page || oldDelegate.ops != ops || oldDelegate.annotations != annotations;
}
