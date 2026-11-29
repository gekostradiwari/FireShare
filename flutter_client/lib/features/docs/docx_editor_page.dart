import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../core/docs/docx/docx_model.dart';
import '../../core/docs/docx/docx_reader.dart';
import '../../core/docs/docx/docx_writer.dart';

/// Schermata per aprire, visualizzare e modificare un file .docx usando il
/// nostro motore artigianale (core/docs/docx).
///
/// Per restare un progetto gestibile, l'editing "ricco" (stili per singolo
/// tratto di testo, allineamento, elenchi, inserimento di immagini/forme/
/// caselle di testo/note) è disponibile solo per i paragrafi del corpo del
/// documento. Il contenuto delle celle di tabella, delle caselle di testo e
/// delle note a piè di pagina si modifica invece come semplice testo (senza
/// formattazione per tratto): è una scelta per tenere l'interfaccia
/// semplice, a scapito di un po' di fedeltà se quei contenuti avevano già
/// formattazioni miste. L'intestazione e il piè di pagina sono mostrati ma
/// non modificabili da qui.
class DocxEditorPage extends StatefulWidget {
  const DocxEditorPage({
    super.key,
    required this.initialBytes,
    required this.fileName,
    this.onSave,
  });

  final Uint8List initialBytes;
  final String fileName;

  /// Chiamato con i byte del nuovo .docx quando l'utente salva. Chi usa
  /// questa pagina decide cosa farne (es. ricaricarlo nella coda di upload).
  final Future<void> Function(Uint8List bytes)? onSave;

  @override
  State<DocxEditorPage> createState() => _DocxEditorPageState();
}

class _DocxEditorPageState extends State<DocxEditorPage> {
  DocxDocument? _doc;
  String? _loadError;
  bool _editing = false;
  bool _dirty = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    try {
      _doc = readDocx(widget.initialBytes);
    } catch (e) {
      _loadError = 'Non è stato possibile aprire questo documento: $e';
    }
  }

  void _markDirty() {
    if (!_dirty) setState(() => _dirty = true);
  }

  void _rebuild() => setState(() => _dirty = true);

  Future<void> _save() async {
    final doc = _doc;
    if (doc == null || widget.onSave == null) return;
    setState(() => _saving = true);
    try {
      final bytes = writeDocx(doc);
      await widget.onSave!(bytes);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _saving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Documento salvato')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Errore nel salvataggio: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final doc = _doc;
    if (doc == null) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.fileName)),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_loadError ?? 'Documento non disponibile.'),
          ),
        ),
      );
    }

    final listNumbers = _computeListNumbers(doc.blocks);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.fileName),
        actions: [
          IconButton(
            tooltip: _editing ? 'Visualizza' : 'Modifica',
            icon: Icon(_editing ? Icons.visibility : Icons.edit),
            onPressed: () => setState(() => _editing = !_editing),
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
        ],
      ),
      body: Column(
        children: [
          if (doc.hasUnsupportedContent) _UnsupportedBanner(elements: doc.unsupportedElements),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: [
                if (doc.header != null) _PartSection(title: 'Intestazione', blocks: doc.header!, doc: doc),
                for (var i = 0; i < doc.blocks.length; i++)
                  _editing
                      ? _blockEditor(doc, i, _rebuild, _markDirty)
                      : _blockView(doc.blocks[i], doc, listNumbers),
                if (_editing) _InsertToolbar(doc: doc, onChanged: _rebuild),
                if (doc.footer != null) _PartSection(title: 'Piè di pagina', blocks: doc.footer!, doc: doc),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Widget _blockView(DocxBlock b, DocxDocument doc, Map<DocxParagraph, int> listNumbers) {
  if (b is DocxTable) return Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: _TableView(table: b));
  if (b is DocxParagraph) {
    return _ParagraphView(paragraph: b, doc: doc, displayNumber: listNumbers[b]);
  }
  return const SizedBox.shrink();
}

Widget _blockEditor(DocxDocument doc, int index, VoidCallback onChanged, VoidCallback markDirty) {
  final b = doc.blocks[index];
  if (b is DocxTable) {
    return _TableEditor(
      table: b,
      onChanged: onChanged,
      markDirty: markDirty,
      onDelete: () {
        doc.blocks.removeAt(index);
        onChanged();
      },
    );
  }
  if (b is DocxParagraph) {
    return _ParagraphEditor(
      paragraph: b,
      doc: doc,
      onChanged: onChanged,
      onDelete: () {
        doc.blocks.removeAt(index);
        onChanged();
      },
    );
  }
  return const SizedBox.shrink();
}

// --- numerazione elenchi (solo per la visualizzazione) -------------------------------

/// Calcola, per ogni paragrafo numerato, il numero progressivo da mostrare,
/// in modo simile a come lo calcolerebbe Word: la numerazione riparte
/// quando la sequenza di paragrafi con elenco numerato si interrompe.
Map<DocxParagraph, int> _computeListNumbers(List<DocxBlock> blocks) {
  final numbers = <DocxParagraph, int>{};
  final counters = <int, int>{};
  for (final b in blocks) {
    if (b is! DocxParagraph || b.list == null || b.list!.kind != DocxListKind.numbered) {
      counters.clear();
      continue;
    }
    final level = b.list!.level;
    counters.removeWhere((lvl, _) => lvl > level);
    counters[level] = (counters[level] ?? 0) + 1;
    numbers[b] = counters[level]!;
  }
  return numbers;
}

// --- utilità condivise -----------------------------------------------------------------

TextAlign _flutterAlign(DocxAlign a) => switch (a) {
      DocxAlign.left => TextAlign.left,
      DocxAlign.center => TextAlign.center,
      DocxAlign.right => TextAlign.right,
      DocxAlign.justify => TextAlign.justify,
    };

Color _colorFromHex(String hex) {
  final h = hex.replaceFirst('#', '').padLeft(6, '0');
  final parsed = int.tryParse('FF$h', radix: 16);
  return Color(parsed ?? 0xFF000000);
}

TextStyle _flutterStyle(DocxRunStyle s) => TextStyle(
      fontWeight: s.bold ? FontWeight.bold : FontWeight.normal,
      fontStyle: s.italic ? FontStyle.italic : FontStyle.normal,
      decoration: TextDecoration.combine([
        if (s.underline) TextDecoration.underline,
        if (s.strike) TextDecoration.lineThrough,
      ]),
      fontSize: s.sizePt,
      color: s.colorHex != null ? _colorFromHex(s.colorHex!) : null,
    );

/// Trasforma un blocco di paragrafi in un unico testo semplice (una riga per
/// paragrafo/a-capo): usato per l'editing "leggero" di celle, note e
/// caselle di testo.
String _plainTextOf(List<DocxParagraph> paragraphs) => paragraphs.map((p) => p.plainText).join('\n');

/// L'inverso di [_plainTextOf]: ricostruisce un singolo paragrafo con un
/// a-capo manuale per ogni riga del testo.
List<DocxParagraph> _plainParagraphsFromText(String text) {
  final lines = text.split('\n');
  final runs = <DocxRun>[];
  for (var i = 0; i < lines.length; i++) {
    if (i > 0) runs.add(DocxRun.lineBreak(const DocxRunStyle()));
    if (lines[i].isNotEmpty) runs.add(DocxRun.text(lines[i], const DocxRunStyle()));
  }
  if (runs.isEmpty) runs.add(DocxRun.text('', const DocxRunStyle()));
  return [DocxParagraph(runs: runs)];
}

Future<DocxImageData?> _pickImage() async {
  final result = await FilePicker.platform.pickFiles(type: FileType.image, withData: true);
  if (result == null || result.files.isEmpty) return null;
  final file = result.files.first;
  final bytes = file.bytes;
  if (bytes == null) return null;

  double widthPx = 150;
  double heightPx = 150;
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final w = frame.image.width.toDouble();
    final h = frame.image.height.toDouble();
    const maxW = 320.0;
    final scale = w > maxW ? maxW / w : 1.0;
    widthPx = w * scale;
    heightPx = h * scale;
  } catch (_) {
    // dimensioni non determinabili: si usa la dimensione di default sopra
  }

  var ext = (file.extension ?? 'png').toLowerCase();
  if (ext == 'jpg') ext = 'jpeg';
  return DocxImageData(bytes: bytes, widthPx: widthPx, heightPx: heightPx, extension: ext);
}

// --- banner contenuto non supportato ----------------------------------------------------

class _UnsupportedBanner extends StatelessWidget {
  const _UnsupportedBanner({required this.elements});
  final Set<String> elements;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: Theme.of(context).colorScheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Icon(Icons.warning, color: Theme.of(context).colorScheme.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Questo documento contiene elementi che il nostro editor non gestisce '
              '(${elements.join(', ')}): salvandolo, quegli elementi andranno persi.',
              style: TextStyle(color: Theme.of(context).colorScheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}

// --- sezione intestazione/piè di pagina (sola lettura) ----------------------------------

class _PartSection extends StatelessWidget {
  const _PartSection({required this.title, required this.blocks, required this.doc});
  final String title;
  final List<DocxBlock> blocks;
  final DocxDocument doc;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.labelMedium),
          const SizedBox(height: 4),
          for (final b in blocks)
            if (b is DocxTable)
              _TableView(table: b)
            else if (b is DocxParagraph)
              _ParagraphView(paragraph: b, doc: doc, displayNumber: null),
        ],
      ),
    );
  }
}

// --- visualizzazione (sola lettura) -----------------------------------------------------

class _ParagraphView extends StatelessWidget {
  const _ParagraphView({required this.paragraph, required this.doc, required this.displayNumber});
  final DocxParagraph paragraph;
  final DocxDocument doc;
  final int? displayNumber;

  @override
  Widget build(BuildContext context) {
    final spans = <InlineSpan>[
      for (final r in paragraph.runs) _runSpan(context, r, doc),
    ];
    Widget content = Text.rich(
      TextSpan(style: DefaultTextStyle.of(context).style, children: spans),
      textAlign: _flutterAlign(paragraph.align),
    );

    final list = paragraph.list;
    if (list != null) {
      final label = list.kind == DocxListKind.bullet ? '•' : '${displayNumber ?? 1}.';
      content = Padding(
        padding: EdgeInsets.only(left: 18.0 * list.level),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 22, child: Text(label)),
            Expanded(child: content),
          ],
        ),
      );
    }
    return Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: content);
  }
}

InlineSpan _runSpan(BuildContext context, DocxRun r, DocxDocument doc) {
  switch (r.kind) {
    case DocxRunKind.text:
      return TextSpan(text: r.text, style: _flutterStyle(r.style));
    case DocxRunKind.lineBreak:
      return const TextSpan(text: '\n');
    case DocxRunKind.image:
      final img = r.image!;
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Image.memory(img.bytes, width: img.widthPx, height: img.heightPx, fit: BoxFit.contain),
      );
    case DocxRunKind.shape:
      final shape = r.shape!;
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: CustomPaint(size: Size(shape.widthPx, shape.heightPx), painter: _ShapePainter(shape)),
      );
    case DocxRunKind.textBox:
      final box = r.textBox!;
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Container(
          width: box.widthPx,
          height: box.heightPx,
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(border: Border.all(color: Colors.grey)),
          child: SingleChildScrollView(
            child: Text(_plainTextOf(box.paragraphs), style: DefaultTextStyle.of(context).style),
          ),
        ),
      );
    case DocxRunKind.footnoteRef:
      final id = r.footnoteId!;
      return WidgetSpan(
        alignment: PlaceholderAlignment.top,
        child: GestureDetector(
          onTap: () => _showFootnote(context, doc, id),
          child: Transform.translate(
            offset: const Offset(0, -4),
            child: Text(
              '$id',
              style: const TextStyle(fontSize: 11, color: Colors.blue, fontWeight: FontWeight.bold),
            ),
          ),
        ),
      );
  }
}

void _showFootnote(BuildContext context, DocxDocument doc, int id) {
  final content = doc.footnotes[id];
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Nota $id'),
      content: Text(content == null ? '(nota mancante)' : _plainTextOf(content)),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Chiudi'))],
    ),
  );
}

class _TableView extends StatelessWidget {
  const _TableView({required this.table});
  final DocxTable table;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(border: Border.all(color: Theme.of(context).dividerColor)),
      child: Column(
        children: [
          for (final row in table.rows)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final cell in row.cells)
                  Expanded(
                    flex: cell.colSpan,
                    child: Container(
                      decoration: BoxDecoration(border: Border.all(color: Theme.of(context).dividerColor)),
                      padding: const EdgeInsets.all(6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final p in cell.paragraphs) Text(p.plainText),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ShapePainter extends CustomPainter {
  _ShapePainter(this.data);
  final DocxShapeData data;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = data.fillHex != null ? _colorFromHex(data.fillHex!) : Colors.transparent;
    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = data.lineHex != null ? _colorFromHex(data.lineHex!) : Colors.black26;

    switch (data.preset) {
      case DocxShapePreset.rectangle:
        if (data.fillHex != null) canvas.drawRect(rect, fillPaint);
        canvas.drawRect(rect, linePaint);
      case DocxShapePreset.roundedRectangle:
        final rrect = RRect.fromRectAndRadius(rect, Radius.circular(size.shortestSide * 0.15));
        if (data.fillHex != null) canvas.drawRRect(rrect, fillPaint);
        canvas.drawRRect(rrect, linePaint);
      case DocxShapePreset.ellipse:
        if (data.fillHex != null) canvas.drawOval(rect, fillPaint);
        canvas.drawOval(rect, linePaint);
      case DocxShapePreset.line:
        canvas.drawLine(Offset(0, size.height / 2), Offset(size.width, size.height / 2), linePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ShapePainter oldDelegate) =>
      oldDelegate.data.preset != data.preset ||
      oldDelegate.data.fillHex != data.fillHex ||
      oldDelegate.data.lineHex != data.lineHex ||
      oldDelegate.data.widthPx != data.widthPx ||
      oldDelegate.data.heightPx != data.heightPx;
}

// --- editing: paragrafo (corpo del documento) --------------------------------------------

class _ParagraphEditor extends StatelessWidget {
  const _ParagraphEditor({required this.paragraph, required this.doc, required this.onChanged, required this.onDelete});
  final DocxParagraph paragraph;
  final DocxDocument doc;
  final VoidCallback onChanged;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                IconButton(
                  icon: Icon(Icons.format_align_left, color: paragraph.align == DocxAlign.left ? primary : null),
                  onPressed: () {
                    paragraph.align = DocxAlign.left;
                    onChanged();
                  },
                ),
                IconButton(
                  icon: Icon(Icons.format_align_center, color: paragraph.align == DocxAlign.center ? primary : null),
                  onPressed: () {
                    paragraph.align = DocxAlign.center;
                    onChanged();
                  },
                ),
                IconButton(
                  icon: Icon(Icons.format_align_right, color: paragraph.align == DocxAlign.right ? primary : null),
                  onPressed: () {
                    paragraph.align = DocxAlign.right;
                    onChanged();
                  },
                ),
                IconButton(
                  icon: Icon(Icons.format_align_justify, color: paragraph.align == DocxAlign.justify ? primary : null),
                  onPressed: () {
                    paragraph.align = DocxAlign.justify;
                    onChanged();
                  },
                ),
                const Spacer(),
                IconButton(icon: const Icon(Icons.delete), onPressed: onDelete),
              ],
            ),
            Row(
              children: [
                const Text('Elenco:'),
                const SizedBox(width: 8),
                DropdownButton<String>(
                  value: paragraph.list == null ? 'none' : (paragraph.list!.kind == DocxListKind.bullet ? 'bullet' : 'numbered'),
                  items: const [
                    DropdownMenuItem(value: 'none', child: Text('Nessuno')),
                    DropdownMenuItem(value: 'bullet', child: Text('Puntato')),
                    DropdownMenuItem(value: 'numbered', child: Text('Numerato')),
                  ],
                  onChanged: (v) {
                    if (v == null || v == 'none') {
                      paragraph.list = null;
                    } else {
                      final level = paragraph.list?.level ?? 0;
                      paragraph.list = DocxListInfo(kind: v == 'bullet' ? DocxListKind.bullet : DocxListKind.numbered, level: level);
                    }
                    onChanged();
                  },
                ),
                if (paragraph.list != null) ...[
                  const SizedBox(width: 12),
                  const Text('Livello:'),
                  IconButton(
                    icon: const Icon(Icons.remove, size: 18),
                    onPressed: paragraph.list!.level > 0
                        ? () {
                            paragraph.list = DocxListInfo(kind: paragraph.list!.kind, level: paragraph.list!.level - 1);
                            onChanged();
                          }
                        : null,
                  ),
                  Text('${paragraph.list!.level}'),
                  IconButton(
                    icon: const Icon(Icons.add, size: 18),
                    onPressed: () {
                      paragraph.list = DocxListInfo(kind: paragraph.list!.kind, level: paragraph.list!.level + 1);
                      onChanged();
                    },
                  ),
                ],
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (var i = 0; i < paragraph.runs.length; i++) _runChip(context, paragraph, i, doc, onChanged),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.text_fields, size: 16),
                  label: const Text('Testo'),
                  onPressed: () {
                    paragraph.runs.add(DocxRun.text('', const DocxRunStyle()));
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.keyboard_return, size: 16),
                  label: const Text('A capo'),
                  onPressed: () {
                    paragraph.runs.add(DocxRun.lineBreak(const DocxRunStyle()));
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.image, size: 16),
                  label: const Text('Immagine'),
                  onPressed: () async {
                    final picked = await _pickImage();
                    if (picked != null) {
                      paragraph.runs.add(DocxRun.image(picked, const DocxRunStyle()));
                      onChanged();
                    }
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.category, size: 16),
                  label: const Text('Forma'),
                  onPressed: () {
                    paragraph.runs.add(DocxRun.shape(
                      const DocxShapeData(preset: DocxShapePreset.rectangle, widthPx: 80, heightPx: 60, fillHex: 'CCCCCC', lineHex: '333333'),
                      const DocxRunStyle(),
                    ));
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.crop_square, size: 16),
                  label: const Text('Casella'),
                  onPressed: () {
                    paragraph.runs.add(DocxRun.textBox(
                      DocxTextBoxData(paragraphs: [DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())])], widthPx: 180, heightPx: 100),
                      const DocxRunStyle(),
                    ));
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.notes, size: 16),
                  label: const Text('Nota'),
                  onPressed: () {
                    final ids = doc.footnotes.keys;
                    final newId = ids.isEmpty ? 1 : ids.reduce((a, b) => a > b ? a : b) + 1;
                    doc.footnotes[newId] = [DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())])];
                    paragraph.runs.add(DocxRun.footnoteRef(newId, const DocxRunStyle()));
                    onChanged();
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Widget _runChip(BuildContext context, DocxParagraph para, int i, DocxDocument doc, VoidCallback onChanged) {
  final r = para.runs[i];
  Widget label;
  switch (r.kind) {
    case DocxRunKind.text:
      label = Text(r.text.isEmpty ? '(vuoto)' : r.text, style: _flutterStyle(r.style));
    case DocxRunKind.lineBreak:
      label = const Icon(Icons.keyboard_return, size: 16);
    case DocxRunKind.image:
      label = ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Image.memory(r.image!.bytes, width: 28, height: 28, fit: BoxFit.cover),
      );
    case DocxRunKind.shape:
      label = const Icon(Icons.category, size: 16);
    case DocxRunKind.textBox:
      label = const Icon(Icons.crop_square, size: 16);
    case DocxRunKind.footnoteRef:
      label = Text('nota ${r.footnoteId}', style: const TextStyle(fontSize: 12, color: Colors.blue));
  }
  return InputChip(
    label: label,
    onPressed: () => _editRun(context, para, i, doc, onChanged),
    onDeleted: () {
      para.runs.removeAt(i);
      onChanged();
    },
  );
}

Future<void> _editRun(BuildContext context, DocxParagraph para, int i, DocxDocument doc, VoidCallback onChanged) async {
  final r = para.runs[i];
  switch (r.kind) {
    case DocxRunKind.text:
      await _editTextRunDialog(context, r, onChanged);
    case DocxRunKind.lineBreak:
      break; // niente da modificare: si elimina direttamente dalla chip
    case DocxRunKind.image:
      await _editImageRunDialog(context, para, i, onChanged);
    case DocxRunKind.shape:
      await _editShapeRunDialog(context, para, i, onChanged);
    case DocxRunKind.textBox:
      await _editTextBoxRunDialog(context, para, i, onChanged);
    case DocxRunKind.footnoteRef:
      await _editFootnoteDialog(context, doc, r.footnoteId!, onChanged);
  }
}

Future<void> _editTextRunDialog(BuildContext context, DocxRun r, VoidCallback onChanged) async {
  final controller = TextEditingController(text: r.text);
  var style = r.style;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        title: const Text('Testo'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                maxLines: null,
                minLines: 2,
                decoration: const InputDecoration(border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  FilterChip(label: const Text('B'), selected: style.bold, onSelected: (v) => setDialogState(() => style = style.copyWith(bold: v))),
                  FilterChip(label: const Text('I'), selected: style.italic, onSelected: (v) => setDialogState(() => style = style.copyWith(italic: v))),
                  FilterChip(
                      label: const Text('U'), selected: style.underline, onSelected: (v) => setDialogState(() => style = style.copyWith(underline: v))),
                  FilterChip(label: const Text('S'), selected: style.strike, onSelected: (v) => setDialogState(() => style = style.copyWith(strike: v))),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      initialValue: style.sizePt?.toStringAsFixed(0) ?? '',
                      decoration: const InputDecoration(labelText: 'Dimensione (pt)'),
                      keyboardType: TextInputType.number,
                      onChanged: (v) {
                        final n = double.tryParse(v);
                        style = n == null ? style.copyWith(clearSize: true) : style.copyWith(sizePt: n);
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      initialValue: style.colorHex ?? '',
                      decoration: const InputDecoration(labelText: 'Colore (RRGGBB)'),
                      onChanged: (v) {
                        style = v.trim().isEmpty ? style.copyWith(clearColor: true) : style.copyWith(colorHex: v.trim().toUpperCase());
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
          FilledButton(
            onPressed: () {
              r.text = controller.text;
              r.style = style;
              Navigator.pop(ctx);
              onChanged();
            },
            child: const Text('Salva'),
          ),
        ],
      ),
    ),
  );
  controller.dispose();
}

Future<void> _editImageRunDialog(BuildContext context, DocxParagraph para, int i, VoidCallback onChanged) async {
  final r = para.runs[i];
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Immagine'),
      content: SizedBox(width: 220, child: Image.memory(r.image!.bytes, fit: BoxFit.contain)),
      actions: [
        TextButton(
          onPressed: () async {
            final nav = Navigator.of(ctx);
            final picked = await _pickImage();
            if (picked != null) {
              para.runs[i] = DocxRun.image(picked, r.style);
              onChanged();
            }
            nav.pop();
          },
          child: const Text('Sostituisci'),
        ),
        FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Chiudi')),
      ],
    ),
  );
}

Future<void> _editShapeRunDialog(BuildContext context, DocxParagraph para, int i, VoidCallback onChanged) async {
  final r = para.runs[i];
  var preset = r.shape!.preset;
  var width = r.shape!.widthPx;
  var height = r.shape!.heightPx;
  var fillHex = r.shape!.fillHex;
  var lineHex = r.shape!.lineHex;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        title: const Text('Forma'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DropdownButton<DocxShapePreset>(
                value: preset,
                items: const [
                  DropdownMenuItem(value: DocxShapePreset.rectangle, child: Text('Rettangolo')),
                  DropdownMenuItem(value: DocxShapePreset.roundedRectangle, child: Text('Rettangolo arrotondato')),
                  DropdownMenuItem(value: DocxShapePreset.ellipse, child: Text('Ellisse')),
                  DropdownMenuItem(value: DocxShapePreset.line, child: Text('Linea')),
                ],
                onChanged: (v) => setDialogState(() => preset = v ?? preset),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      initialValue: width.round().toString(),
                      decoration: const InputDecoration(labelText: 'Larghezza (px)'),
                      keyboardType: TextInputType.number,
                      onChanged: (v) => width = double.tryParse(v) ?? width,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      initialValue: height.round().toString(),
                      decoration: const InputDecoration(labelText: 'Altezza (px)'),
                      keyboardType: TextInputType.number,
                      onChanged: (v) => height = double.tryParse(v) ?? height,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextFormField(
                initialValue: fillHex ?? '',
                decoration: const InputDecoration(labelText: 'Riempimento RRGGBB (vuoto = nessuno)'),
                onChanged: (v) => fillHex = v.trim().isEmpty ? null : v.trim().toUpperCase(),
              ),
              const SizedBox(height: 8),
              TextFormField(
                initialValue: lineHex ?? '',
                decoration: const InputDecoration(labelText: 'Bordo RRGGBB (vuoto = nessuno)'),
                onChanged: (v) => lineHex = v.trim().isEmpty ? null : v.trim().toUpperCase(),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
          FilledButton(
            onPressed: () {
              para.runs[i] = DocxRun.shape(
                DocxShapeData(preset: preset, widthPx: width, heightPx: height, fillHex: fillHex, lineHex: lineHex),
                r.style,
              );
              Navigator.pop(ctx);
              onChanged();
            },
            child: const Text('Salva'),
          ),
        ],
      ),
    ),
  );
}

Future<void> _editTextBoxRunDialog(BuildContext context, DocxParagraph para, int i, VoidCallback onChanged) async {
  final r = para.runs[i];
  final controller = TextEditingController(text: _plainTextOf(r.textBox!.paragraphs));
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Casella di testo'),
      content: TextField(controller: controller, maxLines: null, minLines: 3, decoration: const InputDecoration(border: OutlineInputBorder())),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
        FilledButton(
          onPressed: () {
            para.runs[i] = DocxRun.textBox(
              DocxTextBoxData(
                paragraphs: _plainParagraphsFromText(controller.text),
                widthPx: r.textBox!.widthPx,
                heightPx: r.textBox!.heightPx,
              ),
              r.style,
            );
            Navigator.pop(ctx);
            onChanged();
          },
          child: const Text('Salva'),
        ),
      ],
    ),
  );
  controller.dispose();
}

Future<void> _editFootnoteDialog(BuildContext context, DocxDocument doc, int footnoteId, VoidCallback onChanged) async {
  final current = doc.footnotes[footnoteId];
  final controller = TextEditingController(text: current == null ? '' : _plainTextOf(current));
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Nota a piè di pagina'),
      content: TextField(controller: controller, maxLines: null, minLines: 3, decoration: const InputDecoration(border: OutlineInputBorder())),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
        FilledButton(
          onPressed: () {
            doc.footnotes[footnoteId] = _plainParagraphsFromText(controller.text);
            Navigator.pop(ctx);
            onChanged();
          },
          child: const Text('Salva'),
        ),
      ],
    ),
  );
  controller.dispose();
}

// --- editing: tabella --------------------------------------------------------------------

class _TableEditor extends StatelessWidget {
  const _TableEditor({required this.table, required this.onChanged, required this.markDirty, required this.onDelete});
  final DocxTable table;
  final VoidCallback onChanged;
  final VoidCallback markDirty;
  final VoidCallback onDelete;

  int get _colCount => table.rows.isEmpty ? 0 : table.rows.map((r) => r.cells.length).reduce((a, b) => a > b ? a : b);

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text('Tabella', style: TextStyle(fontWeight: FontWeight.bold)),
                const Spacer(),
                IconButton(icon: const Icon(Icons.delete), onPressed: onDelete),
              ],
            ),
            Container(
              decoration: BoxDecoration(border: Border.all(color: Theme.of(context).dividerColor)),
              child: Column(
                children: [
                  for (final row in table.rows)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final cell in row.cells)
                          Expanded(
                            flex: cell.colSpan,
                            child: Container(
                              decoration: BoxDecoration(border: Border.all(color: Theme.of(context).dividerColor)),
                              padding: const EdgeInsets.all(4),
                              child: TextFormField(
                                initialValue: _plainTextOf(cell.paragraphs),
                                maxLines: null,
                                decoration: const InputDecoration(isDense: true, border: InputBorder.none),
                                onChanged: (v) {
                                  cell.paragraphs = _plainParagraphsFromText(v);
                                  markDirty();
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Riga'),
                  onPressed: () {
                    final cols = _colCount == 0 ? 1 : _colCount;
                    table.rows.add(DocxTableRow(cells: [for (var c = 0; c < cols; c++) DocxTableCell()]));
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.remove, size: 16),
                  label: const Text('Riga'),
                  onPressed: table.rows.isEmpty
                      ? null
                      : () {
                          table.rows.removeLast();
                          onChanged();
                        },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Colonna'),
                  onPressed: () {
                    for (final row in table.rows) {
                      row.cells.add(DocxTableCell());
                    }
                    if (table.rows.isEmpty) {
                      table.rows.add(DocxTableRow(cells: [DocxTableCell()]));
                    }
                    onChanged();
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.remove, size: 16),
                  label: const Text('Colonna'),
                  onPressed: _colCount <= 1
                      ? null
                      : () {
                          for (final row in table.rows) {
                            if (row.cells.isNotEmpty) row.cells.removeLast();
                          }
                          onChanged();
                        },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// --- barra inserimento blocchi -------------------------------------------------------------

class _InsertToolbar extends StatelessWidget {
  const _InsertToolbar({required this.doc, required this.onChanged});
  final DocxDocument doc;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            icon: const Icon(Icons.text_fields, size: 16),
            label: const Text('Aggiungi paragrafo'),
            onPressed: () {
              doc.blocks.add(DocxParagraph(runs: [DocxRun.text('', const DocxRunStyle())]));
              onChanged();
            },
          ),
          OutlinedButton.icon(
            icon: const Icon(Icons.table_chart, size: 16),
            label: const Text('Aggiungi tabella'),
            onPressed: () async {
              final dims = await _askTableDimensions(context);
              if (dims == null) return;
              doc.blocks.add(DocxTable(rows: [
                for (var r = 0; r < dims.$1; r++) DocxTableRow(cells: [for (var c = 0; c < dims.$2; c++) DocxTableCell()]),
              ]));
              onChanged();
            },
          ),
        ],
      ),
    );
  }
}

Future<(int, int)?> _askTableDimensions(BuildContext context) async {
  var rows = 2;
  var cols = 2;
  return showDialog<(int, int)>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Nuova tabella'),
      content: Row(
        children: [
          Expanded(
            child: TextFormField(
              initialValue: '2',
              decoration: const InputDecoration(labelText: 'Righe'),
              keyboardType: TextInputType.number,
              onChanged: (v) => rows = int.tryParse(v) ?? rows,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextFormField(
              initialValue: '2',
              decoration: const InputDecoration(labelText: 'Colonne'),
              keyboardType: TextInputType.number,
              onChanged: (v) => cols = int.tryParse(v) ?? cols,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annulla')),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, (_clampInt(rows, 1, 20), _clampInt(cols, 1, 10))),
          child: const Text('Crea'),
        ),
      ],
    ),
  );
}

int _clampInt(int v, int lo, int hi) => v < lo ? lo : (v > hi ? hi : v);
