import 'dart:io';

import 'package:excel/excel.dart' as xl;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';

import 'gemini.dart';
import 'l10n.dart';
import 'lookup.dart';
import 'models.dart';
import 'scanner_page.dart';
import 'store.dart';
import 'widgets.dart';

/// «Без ценника» — отдельный раздел: скан → фото → название (+ цена, если есть) → сохранить.
/// Потом «Экспорт всех»: вопрос «обычные / со скидкой» и файл для ценников.
class NoTagPage extends StatelessWidget {
  const NoTagPage({super.key});

  Future<void> _scan(BuildContext context) async {
    final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScannerPage()));
    if (code == null || !context.mounted) return;
    final bc = code == ScannerPage.manual ? '' : code;
    // уже в этом списке — открыть его
    final dup = bc.isEmpty ? null : store.tagItems.where((e) => e.barcode == bc).firstOrNull;
    if (dup != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t('notag_dup'))));
      await _open(context, dup, isNew: false);
      return;
    }
    // известный товар — название, фото и цена подставятся
    final known = bc.isEmpty ? null : store.products[bc];
    final inList = bc.isEmpty ? null : store.items.where((e) => e.barcode == bc).firstOrNull;
    final it = TagItem(
      id: newId(),
      barcode: bc,
      name: known?.name ?? inList?.name ?? '',
      photo: (known?.photo ?? '').isNotEmpty ? known!.photo : (inList?.photo ?? ''),
      price: (known?.price ?? 0) > 0 ? known!.price : (inList?.price ?? 0),
    );
    await _open(context, it, isNew: true, autoPhoto: it.photo.isEmpty || !File(it.photo).existsSync());
  }

  Future<void> _open(BuildContext context, TagItem it, {required bool isNew, bool autoPhoto = false}) =>
      Navigator.push(context,
          MaterialPageRoute(builder: (_) => TagItemForm(item: it, isNew: isNew, autoPhoto: autoPhoto)));

  // ---------- экспорт ----------
  Future<void> _export(BuildContext context) async {
    final items = [...store.tagItems]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    if (items.isEmpty) return;
    // 1) обычные или со скидкой
    final kind = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(t('notag_q'), style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
            const SizedBox(height: 14),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60)),
              onPressed: () => Navigator.pop(ctx, 'normal'),
              icon: const Icon(Icons.sell_outlined),
              label: Text(t('notag_normal'), style: const TextStyle(fontSize: 17)),
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(60), backgroundColor: const Color(0xFFD9480F)),
              onPressed: () => Navigator.pop(ctx, 'sale'),
              icon: const Icon(Icons.percent),
              label: Text(t('notag_sale'), style: const TextStyle(fontSize: 17)),
            ),
          ]),
        ),
      ),
    );
    if (kind == null || !context.mounted) return;
    // 2) формат
    final fmt = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
              leading: const Icon(Icons.chat_outlined),
              title: Text(t('notag_fmt_msg')),
              onTap: () => Navigator.pop(ctx, 'msg')),
          ListTile(
              leading: const Icon(Icons.picture_as_pdf_outlined),
              title: Text(t('notag_fmt_pdf')),
              onTap: () => Navigator.pop(ctx, 'pdf')),
          ListTile(
              leading: const Icon(Icons.table_chart_outlined),
              title: const Text('Excel'),
              onTap: () => Navigator.pop(ctx, 'xlsx')),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (fmt == null || !context.mounted) return;
    await withLoading(context, t('notag_preparing'), () => inKorean(() async {
          final title = '${t('notag_doc_title')} — ${t(kind == 'sale' ? 'notag_sale' : 'notag_normal')}';
          final kindKo = t(kind == 'sale' ? 'notag_sale' : 'notag_normal');
          if (fmt == 'msg') {
            final b = StringBuffer('🏷 $title (${items.length})\n${fmtDate(isoOf(DateTime.now()))}\n\n');
            for (var i = 0; i < items.length; i++) {
              final e = items[i];
              b.writeln([
                '${i + 1}. ${e.name.isEmpty ? t('no_name') : e.name}',
                if (e.price > 0) fmtPrice(e.price),
                if (e.barcode.isNotEmpty) e.barcode,
              ].join(' · '));
            }
            await Share.share(b.toString(), subject: title);
            return;
          }
          final dir = await getTemporaryDirectory();
          final stamp = isoOf(DateTime.now()).replaceAll('-', '');
          if (fmt == 'xlsx') {
            final ex = xl.Excel.createExcel();
            ex.rename('Sheet1', '가격표');
            final sh = ex['가격표'];
            final head = ['번호', t('name'), t('price'), '바코드', '구분'];
            sh.appendRow([for (final h in head) xl.TextCellValue(h)]);
            for (var i = 0; i < items.length; i++) {
              final e = items[i];
              sh.appendRow([
                xl.IntCellValue(i + 1),
                xl.TextCellValue(e.name),
                e.price > 0 ? xl.IntCellValue(e.price) : xl.TextCellValue(''),
                xl.TextCellValue(e.barcode),
                xl.TextCellValue(kindKo),
              ]);
            }
            const w = [6.0, 40.0, 11.0, 17.0, 10.0];
            for (var i = 0; i < w.length; i++) {
              sh.setColumnWidth(i, w[i]);
            }
            final f = File('${dir.path}/lmart_notag_$stamp.xlsx')..writeAsBytesSync(ex.save()!);
            await Share.shareXFiles([XFile(f.path)], subject: title);
            return;
          }
          // PDF с фото — удобно делать ценники
          final font = pw.Font.ttf(await rootBundle.load('assets/fonts/NanumGothic-Regular.ttf'));
          final bold = pw.Font.ttf(await rootBundle.load('assets/fonts/NanumGothic-Bold.ttf'));
          final doc = pw.Document(theme: pw.ThemeData.withFont(base: font, bold: bold));
          pw.Widget photo(TagItem e) {
            if (e.photo.isEmpty || !File(e.photo).existsSync()) return pw.SizedBox(width: 56, height: 56);
            return pw.Image(pw.MemoryImage(File(e.photo).readAsBytesSync()),
                width: 56, height: 56, fit: pw.BoxFit.contain);
          }

          doc.addPage(pw.MultiPage(
            pageFormat: PdfPageFormat.a4,
            margin: const pw.EdgeInsets.all(28),
            build: (_) => [
              pw.Text('$title (${items.length})',
                  style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
              pw.Text(fmtDate(isoOf(DateTime.now())), style: const pw.TextStyle(fontSize: 10)),
              pw.SizedBox(height: 10),
              pw.Table(
                border: pw.TableBorder.all(width: 0.5, color: PdfColors.grey600),
                columnWidths: {
                  0: const pw.FixedColumnWidth(26),
                  1: const pw.FixedColumnWidth(64),
                  2: const pw.FlexColumnWidth(4),
                  3: const pw.FlexColumnWidth(1.4),
                  4: const pw.FlexColumnWidth(2),
                },
                children: [
                  pw.TableRow(
                    decoration: const pw.BoxDecoration(color: PdfColors.grey300),
                    children: [
                      for (final h in ['#', '사진', t('name'), t('price'), '바코드'])
                        pw.Padding(
                            padding: const pw.EdgeInsets.all(4),
                            child: pw.Text(h, style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 10))),
                    ],
                  ),
                  for (var i = 0; i < items.length; i++)
                    pw.TableRow(verticalAlignment: pw.TableCellVerticalAlignment.middle, children: [
                      pw.Padding(padding: const pw.EdgeInsets.all(4), child: pw.Text('${i + 1}')),
                      pw.Padding(padding: const pw.EdgeInsets.all(3), child: photo(items[i])),
                      pw.Padding(
                          padding: const pw.EdgeInsets.all(4),
                          child: pw.Text(items[i].name, style: const pw.TextStyle(fontSize: 11))),
                      pw.Padding(
                          padding: const pw.EdgeInsets.all(4),
                          child: pw.Text(items[i].price > 0 ? fmtPrice(items[i].price) : '')),
                      pw.Padding(
                          padding: const pw.EdgeInsets.all(4),
                          child: pw.Text(items[i].barcode, style: const pw.TextStyle(fontSize: 9))),
                    ]),
                ],
              ),
            ],
          ));
          final f = File('${dir.path}/lmart_notag_$stamp.pdf')..writeAsBytesSync(await doc.save());
          await Share.shareXFiles([XFile(f.path, mimeType: 'application/pdf')], subject: title);
        }));
  }

  Future<void> _clearAll(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tf('notag_clear_q', {'n': store.tagItems.length})),
        actionsAlignment: dialogAlign,
        actions: acts([
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(t('notag_clear'))),
        ]),
      ),
    );
    if (ok == true) await store.clearTags();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final items = [...store.tagItems]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        return Scaffold(
          appBar: handBar(
            title: Text(t('notag_title')),
            actions: [
              if (items.isNotEmpty)
                IconButton(
                    tooltip: t('notag_clear'),
                    icon: const Icon(Icons.delete_sweep_outlined),
                    onPressed: () => _clearAll(context)),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 20),
            children: [
              if (items.isNotEmpty)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                  onPressed: () => _export(context),
                  icon: const Icon(Icons.ios_share),
                  label: Text('${t('notag_export')} (${items.length})',
                      style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700)),
                ),
              if (items.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 60, horizontal: 20),
                  child: Text(t('notag_empty'),
                      textAlign: TextAlign.center, style: TextStyle(color: P.muted, fontSize: 16)),
                ),
              const SizedBox(height: 8),
              for (final e in items)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    contentPadding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        width: 54,
                        height: 54,
                        color: P.thumb,
                        alignment: Alignment.center,
                        child: e.photo.isNotEmpty && File(e.photo).existsSync()
                            ? Image.file(File(e.photo), width: 54, height: 54, fit: BoxFit.cover, cacheWidth: 200)
                            : const Text('📦', style: TextStyle(fontSize: 24)),
                      ),
                    ),
                    title: Text(e.name.isEmpty ? t('no_name') : e.name,
                        maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text([if (e.price > 0) fmtPrice(e.price), if (e.barcode.isNotEmpty) e.barcode].join(' · ')),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => store.deleteTag(e.id),
                    ),
                    onTap: () => _open(context, e, isNew: false),
                  ),
                ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60)),
                onPressed: () => _scan(context),
                icon: const Icon(Icons.qr_code_scanner, size: 26),
                label: Text(t('notag_scan'), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Карточка товара без ценника: фото, название (Gemini в фоне), цена (необязательно), штрих-код.
class TagItemForm extends StatefulWidget {
  final TagItem item;
  final bool isNew, autoPhoto;
  const TagItemForm({super.key, required this.item, required this.isNew, this.autoPhoto = false});
  @override
  State<TagItemForm> createState() => _TagItemFormState();
}

class _TagItemFormState extends State<TagItemForm> {
  late final TextEditingController name, price, code;
  late String photo;
  bool reading = false, saving = false;
  int _run = 0;
  final picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    final it = widget.item;
    name = TextEditingController(text: it.name);
    price = TextEditingController(text: it.price > 0 ? '${it.price}' : '');
    code = TextEditingController(text: it.barcode);
    photo = it.photo;
    geminiWarmUp();
    if (widget.autoPhoto) WidgetsBinding.instance.addPostFrameCallback((_) => _shoot(true));
  }

  @override
  void dispose() {
    name.dispose();
    price.dispose();
    code.dispose();
    super.dispose();
  }

  Future<void> _shoot(bool camera) async {
    final x = await picker.pickImage(
      source: camera ? ImageSource.camera : ImageSource.gallery,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 80,
      requestFullMetadata: false,
    );
    if (x == null || !mounted) return;
    final p = await store.savePhotoFile(x.path, itemId: widget.item.id);
    if (!mounted) return;
    setState(() => photo = p);
    _readName(p);
  }

  /// Название с фото — в фоне (Gemini; если его нет — телефон).
  Future<void> _readName(String path) async {
    final before = name.text;
    final run = ++_run;
    setState(() => reading = true);
    String best = '';
    final g = await geminiRead(path).catchError((_) => null);
    if (g != null && g.names.isNotEmpty) {
      best = g.names.first;
    } else if (store.geminiKey.isEmpty) {
      try {
        final c = nameCandidates(await ocrLines(path));
        if (c.isNotEmpty) best = c.first;
      } catch (_) {}
    }
    if (!mounted || run != _run) return;
    setState(() {
      reading = false;
      if (best.isNotEmpty && (name.text == before || name.text.trim().isEmpty)) name.text = best;
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 100),
      content: Text(best.isNotEmpty
          ? '✓ $best${lastGeminiMs > 0 ? '  ·  Gemini ${(lastGeminiMs / 1000).toStringAsFixed(1)}s' : ''}'
          : '✗ ${t('read_fail_name')}${store.geminiKey.isNotEmpty ? ' (${geminiWhy(lang == 'ko')})' : ''}'),
    ));
  }

  Future<void> _save() async {
    setState(() => saving = true);
    _run++;
    final it = TagItem(
      id: widget.item.id,
      name: name.text.trim(),
      barcode: code.text.replaceAll(' ', ''),
      photo: photo,
      price: int.tryParse(price.text.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0,
      createdAt: widget.item.createdAt,
    );
    await store.putTag(it);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final left = hand != 'right';
    final hasPhoto = photo.isNotEmpty && File(photo).existsSync();
    return Scaffold(
      appBar: handBar(title: Text(t('notag_title'))),
      body: Column(children: [
        Expanded(
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 16), children: [
            Container(
              height: 220,
              decoration: BoxDecoration(color: P.photoBg, borderRadius: BorderRadius.circular(16)),
              clipBehavior: Clip.antiAlias,
              child: hasPhoto
                  ? Image.file(File(photo), fit: BoxFit.contain)
                  : const Center(child: Text('📦', style: TextStyle(fontSize: 56))),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: () => _shoot(true),
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: Text(t('photo_cam')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: () => _shoot(false),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: Text(t('photo_gal')),
                ),
              ),
            ]),
            const SizedBox(height: 14),
            Row(textDirection: left ? TextDirection.rtl : TextDirection.ltr, children: [
              Expanded(
                child: TextField(
                  controller: name,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    labelText: t('name'),
                    hintText: reading ? t('reading_bg') : t('name_hint'),
                    border: const OutlineInputBorder(),
                    suffixIcon: reading
                        ? const Padding(
                            padding: EdgeInsets.all(14),
                            child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5)),
                          )
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 56,
                child: FilledButton.tonalIcon(
                  onPressed: hasPhoto && !reading ? () => _readName(photo) : null,
                  icon: const Icon(Icons.document_scanner_outlined),
                  label: Text(t('read')),
                ),
              ),
            ]),
            const SizedBox(height: 14),
            TextField(
              controller: price,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: t('price'),
                hintText: t('price_hint'),
                suffixText: '원',
                prefixIcon: const Icon(Icons.sell_outlined),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: code,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: t('barcode'),
                prefixIcon: const Icon(Icons.qr_code),
                border: const OutlineInputBorder(),
              ),
            ),
          ]),
        ),
        Material(
          color: P.bg,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 18),
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                onPressed: saving ? null : _save,
                child: Text(t('save'), style: const TextStyle(fontSize: 17)),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}
