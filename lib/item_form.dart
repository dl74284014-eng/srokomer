import 'dart:io';

import 'package:flutter/material.dart';

import 'l10n.dart';
import 'package:image_picker/image_picker.dart';

import 'clean_photo.dart';
import 'gemini.dart';
import 'item_tile.dart';
import 'lookup.dart';
import 'models.dart';
import 'store.dart';
import 'widgets.dart';

class ItemFormPage extends StatefulWidget {
  final Item item;
  final bool isNew;
  final String info;
  final bool focusName;
  final bool autoOcr;
  final bool autoPhoto; // сразу открыть камеру для главного фото (название возьмётся с него)
  final bool autoDate; // сразу открыть выбор срока (новая партия)
  const ItemFormPage({
    super.key,
    required this.item,
    this.isNew = true,
    this.info = '',
    this.focusName = false,
    this.autoOcr = false,
    this.autoPhoto = false,
    this.autoDate = false,
  });

  @override
  State<ItemFormPage> createState() => _ItemFormPageState();
}

class _ItemFormPageState extends State<ItemFormPage> {
  late final TextEditingController name, nameRu, code, notes, price;
  final FocusNode nameFocus = FocusNode();
  late String category, expiry, photo;
  String origPhoto = ''; // фото с фоном (до «как сканер»)
  bool reading = false; // идёт распознавание в фоне
  bool readingDate = false;
  int _readRun = 0, _dateRun = 0;
  bool get _busy => reading || readingDate; // удаление фона кнопку не блокирует
  // «Сохранить» — когда есть срок (для товара без ценника срок не обязателен)
  bool get _locked => _busy || (expiry.isEmpty && noTag.isEmpty);
  List<String> altNames = [];
  bool cleaning = false;
  late int qty;
  late bool mute;
  late bool ret;
  late String noTag;
  bool remember = true;
  bool catManual = false; // категорию выбрали вручную — больше не трогаем
  bool saving = false;
  final picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    final it = widget.item;
    name = TextEditingController(text: it.name);
    nameRu = TextEditingController(text: it.nameRu);
    code = TextEditingController(text: it.barcode);
    notes = TextEditingController(text: it.notes);
    price = TextEditingController(text: it.price > 0 ? '${it.price}' : '');
    ret = it.ret;
    noTag = it.noTag;
    category = it.category;
    expiry = it.expiry;
    photo = it.photo;
    qty = it.qty;
    mute = it.mute;
    if (category == 'other' && it.name.isNotEmpty) category = guessCategory(it.name);
    catManual = !widget.isNew;
    geminiWarmUp(); // заранее открыть соединение — первое распознавание быстрее
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.autoPhoto) {
        _changePhoto(true);
      } else if (widget.autoDate) {
        _pickDate();
      } else if (widget.autoOcr) {
        _ocrName();
      } else if (widget.focusName) {
        nameFocus.requestFocus();
        name.selection = TextSelection(baseOffset: 0, extentOffset: name.text.length);
      }
    });
  }

  @override
  void dispose() {
    name.dispose();
    nameRu.dispose();
    code.dispose();
    notes.dispose();
    nameFocus.dispose();
    super.dispose();
  }

  bool get _btnLeft => hand != 'right';

  void _snack(String t) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(t),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 100),
        duration: const Duration(seconds: 3),
      ));

  /// Стандартная камера телефона (быстрее: телефон сам уменьшает фото); галерея — системная.
  Future<XFile?> _shoot({bool camera = true}) => picker.pickImage(
        source: camera ? ImageSource.camera : ImageSource.gallery,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 80,
        requestFullMetadata: false,
      );

  /// Главное фото товара: сохраняем его и сразу берём с него название и описание
  /// (заменяет старое после подтверждения «Это название?»).
  Future<void> _changePhoto(bool camera) async {
    final x = await _shoot(camera: camera);
    if (x == null || !mounted) return;
    final p = await store.savePhotoFile(x.path, itemId: widget.item.id);
    if (!mounted) return;
    setState(() {
      photo = p;
      origPhoto = '';
    });
    // «Как сканер»: фон убирается в фоне и НИЧЕГО не задерживает — можно сохранять сразу.
    // Если товар уже сохранён, чистое фото само подставится в него.
    if (store.settings['cleanBg'] != '0') {
      setState(() => cleaning = true);
      _cleanInBackground(p, widget.item.id);
    }
    await _ocrName(p);
  }

  void _cleanInBackground(String p, String itemId) {
    cleanProductPhoto(p).then((b) async {
      String? c;
      if (b != null) c = await store.savePhotoBytes(b, name: '${itemId}__bg${newId()}.jpg');
      if (c != null) {
        await rememberBgOrig(c, p);
        await replacePhotoEverywhere(p, c);
      }
      if (!mounted) return;
      setState(() {
        cleaning = false;
        if (c != null && photo == p) {
          photo = c;
          origPhoto = p;
        }
      });
    }).catchError((_) {
      if (mounted) setState(() => cleaning = false);
    });
  }

  /// Убрать фон у уже имеющегося фото (кнопка под фото).
  Future<void> _cleanNow() async {
    final p = photo;
    setState(() => cleaning = true);
    final b = await cleanProductPhoto(p);
    String? c;
    if (b != null) c = await store.savePhotoBytes(b, name: '${widget.item.id}__bg${newId()}.jpg');
    if (!mounted) return;
    setState(() {
      cleaning = false;
      if (c != null && photo == p) {
        photo = c;
        origPhoto = p;
      }
    });
    if (c == null) _snack(t('bg_fail'));
  }

  // ---------- считать название ----------
  /// [givenPath] — уже снятое главное фото; без него открывается камера (кнопка «Считать»).
  Future<void> _ocrName([String? givenPath]) async {
    final String? path = givenPath ?? (await _shoot())?.path;
    if (path == null || !mounted) return;
    // Всё в фоне: Gemini (точно) + телефон (запасной вариант). Окно — только если не прочиталось.
    final nameBefore = name.text;
    final runId = ++_readRun;
    setState(() => reading = true);
    // Снятое фото оставляем у товара в любом случае
    if (photo.isEmpty) {
      final saved = await store.savePhotoFile(path, itemId: widget.item.id);
      if (mounted && photo.isEmpty) setState(() => photo = saved);
    }
    final mlF = ocrLines(path).catchError((_) => <OcrLine>[]);
    GeminiResult? g;
    try {
      g = await geminiRead(path).timeout(const Duration(seconds: 25));
    } catch (_) {}
    String? best;
    var alts = <String>[];
    var gCat = 'other';
    var gExp = '';
    if (g != null && g.names.isNotEmpty) {
      best = g.names.first;
      alts = [...g.names];
      gCat = g.category;
    }
    if (g != null) gExp = g.expiry;
    final geminiFailed = g == null && store.geminiKey.isNotEmpty;
    if (best == null || gExp.isEmpty) {
      final lines = await mlF;
      final c = nameCandidates(lines);
      alts = [...alts, ...c.where((e) => !alts.contains(e))];
      // Телефон читает названия плохо («사과57%(국산/370의») — если есть ключ Gemini,
      // такие варианты только в «Другие варианты», в поле не ставим.
      if (!geminiFailed) best ??= c.isNotEmpty ? c.first : null;
      if (gExp.isEmpty) gExp = findExpiry(lines)?.iso ?? '';
    }
    if (!mounted || runId != _readRun) return;
    final typed = name.text != nameBefore && name.text.trim().isNotEmpty; // пока ждали, ввели сами
    var gotName = false, gotDate = false;
    final String? b0 = best;
    final exp0 = gExp;
    setState(() {
      reading = false;
      if (b0 != null && b0.isNotEmpty && !typed) {
        name.text = b0;
        gotName = true;
        altNames = alts.where((e) => e != b0).toList();
        if (!catManual) {
          final c = gCat != 'other' ? gCat : guessCategory(b0);
          if (c != 'other') category = c;
        }
      }
      if (expiry.isEmpty && exp0.isNotEmpty) {
        expiry = exp0;
        gotDate = true;
      }
    });
    final noName = name.text.trim().isEmpty;
    final noDate = expiry.isEmpty;
    _snack([
      if (geminiFailed) '✗ Gemini: ${geminiWhy(lang == 'ko')}',
      if (gotName) '✓ ${name.text}${lastGeminiMs > 0 ? '  ·  Gemini ${(lastGeminiMs / 1000).toStringAsFixed(1)}s' : ''}',
      if (gotDate) '✓ ${t('until')} ${fmtDate(expiry)}',
      if (noName) '✗ ${t('read_fail_name')}',
      if (noDate) '✗ ${t('read_fail_date')}',
    ].join('\n'));
  }

  // ---------- считать срок годности ----------
  /// Срок с отдельного фото — в фоне, без вопросов. Телефон читает мгновенно,
  /// Gemini (короткий запрос только про срок) параллельно уточняет.
  Future<void> _ocrDate() async {
    final x = await _shoot();
    if (x == null || !mounted) return;
    final runId = ++_dateRun;
    setState(() => readingDate = true);
    final gF = geminiRead(x.path, dateOnly: true)
        .timeout(const Duration(seconds: 20))
        .then((g) => g?.expiry ?? '')
        .catchError((_) => '');
    var ml = '';
    try {
      ml = findExpiry(await ocrLines(x.path))?.iso ?? '';
    } catch (_) {}
    if (!mounted || runId != _dateRun) return;
    if (ml.isNotEmpty) {
      // сразу ставим — кнопка «Добавить товар» разблокируется
      setState(() {
        expiry = ml;
        readingDate = false;
      });
      _snack('✓ ${t('until')} ${fmtDate(ml)} · ${leftText(daysLeft(ml))}');
    }
    final gi = await gF;
    if (!mounted || runId != _dateRun) return;
    if (ml.isNotEmpty) {
      // Gemini прочитал иначе, а вы дату не меняли — исправляем
      if (gi.isNotEmpty && gi != ml && expiry == ml) {
        setState(() => expiry = gi);
        _snack('✓ ${t('date_fixed')}: ${fmtDate(gi)} · ${leftText(daysLeft(gi))}');
      }
      return;
    }
    setState(() {
      readingDate = false;
      if (gi.isNotEmpty) expiry = gi;
    });
    _snack(gi.isNotEmpty
        ? '✓ ${t('until')} ${fmtDate(gi)} · ${leftText(daysLeft(gi))}  ·  Gemini ${(lastGeminiMs / 1000).toStringAsFixed(1)}s'
        : '✗ ${t('read_fail_date')}');
  }

  Future<void> _pickDate() async {
    final init = parseIso(expiry) ?? today();
    final d = await showDatePicker(
      context: context,
      initialDate: init,
      firstDate: DateTime(2020),
      lastDate: DateTime(2045),
      helpText: t('valid_until'),
    );
    if (d != null) setState(() => expiry = isoOf(d));
  }

  void _quick({int days = 0, int months = 0}) {
    final t = today();
    setState(() => expiry = isoOf(DateTime(t.year, t.month + months, t.day + days)));
  }

  Future<void> _save() async {
    if (name.text.trim().isEmpty) {
      _snack(t('enter_name'));
      nameFocus.requestFocus();
      return;
    }
    if (expiry.isEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('no_exp_title')),
          content: Text(t('no_exp_text')),
          actionsAlignment: dialogAlign,
          actions: acts([
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(t('without_date'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('set_date'))),
          ]),
        ),
      );
      if (ok != true) {
        _pickDate();
        return;
      }
    }
    // Партии: тот же товар с ТЕМ ЖЕ сроком — одна партия (количество складываем),
    // с другим сроком — отдельная партия.
    var id = widget.item.id;
    var createdAt = widget.item.createdAt;
    final code0 = code.text.replaceAll(' ', '');
    final others = batchesOf(code0, name.text).where((o) => o.id != id).toList();
    final twin = others.where((o) => o.expiry == expiry).firstOrNull;
    if (twin != null) {
      qty += twin.qty;
      if (photo.isEmpty) photo = twin.photo;
      if (notes.text.trim().isEmpty && twin.notes.isNotEmpty) notes.text = twin.notes;
      if (widget.isNew) {
        id = twin.id;
        createdAt = twin.createdAt;
      } else {
        await store.deleteItem(twin.id);
      }
      others.remove(twin);
      _snack(t('batch_merged'));
    }
    setState(() => saving = true);
    final it = Item(
      id: id,
      name: name.text.trim(),
      nameRu: nameRu.text.trim(),
      category: category,
      barcode: code.text.replaceAll(' ', ''),
      expiry: expiry,
      notes: notes.text.trim(),
      qty: qty,
      mute: mute,
      price: int.tryParse(price.text.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0,
      ret: ret,
      noTag: noTag,
      photo: photo,
      createdAt: createdAt,
    );
    await store.upsertItem(it);
    // Название, категория и фото — общие для всех партий товара
    for (final o in others) {
      final noPhoto = o.photo.isEmpty || !File(o.photo).existsSync();
      if (o.name == it.name && o.nameRu == it.nameRu && o.category == it.category && !(noPhoto && it.photo.isNotEmpty)) {
        continue;
      }
      final n = Item.fromJson(o.toJson())
        ..name = it.name
        ..nameRu = it.nameRu
        ..category = it.category;
      if (noPhoto && it.photo.isNotEmpty) {
        n.photo = it.photo;
        n.photoRemote = '';
      }
      await store.upsertItem(n);
    }
    if (remember && it.barcode.isNotEmpty) {
      await store.putProduct(it.barcode,
          Product(name: it.name, nameRu: it.nameRu, category: it.category, photo: it.photo, price: it.price));
    }
    if (mounted) Navigator.pop(context, true);
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tf('delete_q', {'name': name.text})),
        content: Text(t('delete_sub')),
        actionsAlignment: dialogAlign,
        actions: acts([
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFD6363B)),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('delete')),
          ),
        ]),
      ),
    );
    if (ok == true) {
      await store.deleteItem(widget.item.id);
      if (mounted) Navigator.pop(context, true);
    }
  }

  Widget _batchesBox(List<Item> same) {
    Widget row(String date, int q, int? dl, {VoidCallback? onTap, bool current = false}) => InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
            child: Row(children: [
              Icon(current ? Icons.radio_button_checked : Icons.inventory_2_outlined, size: 20, color: P.muted),
              const SizedBox(width: 10),
              Expanded(
                child: Text('${t('until')} ${fmtDate(date)}${q > 1 ? '  ×$q' : ''}${current ? '  (${t('this_batch')})' : ''}',
                    style: TextStyle(fontSize: 15, fontWeight: current ? FontWeight.w700 : FontWeight.w500)),
              ),
              Text(leftText(dl), style: TextStyle(fontSize: 13, color: urgColor(urgency(dl)), fontWeight: FontWeight.w600)),
              if (onTap != null) Icon(Icons.chevron_right, color: P.muted),
            ]),
          ),
        );
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
      decoration: BoxDecoration(border: Border.all(color: P.dim), borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(t('batches_title'), style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
        if (!widget.isNew) row(expiry, qty, daysLeft(expiry), current: true),
        for (final o in same)
          row(o.expiry, o.qty, daysLeft(o.expiry),
              onTap: () => openItemForm(context, Item.fromJson(o.toJson()), isNew: false)
                  .then((_) => mounted ? setState(() {}) : null)),
        if (!widget.isNew)
          TextButton.icon(
            onPressed: () => newBatch(context, widget.item).then((_) => mounted ? setState(() {}) : null),
            icon: const Icon(Icons.add),
            label: Text(t('batch_add')),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dl = daysLeft(expiry);
    final same = batchesOf(code.text, name.text).where((i) => i.id != widget.item.id).toList();
    const gap = SizedBox(height: 14);

    return Scaffold(
      appBar: handBar(
        title: Text(widget.isNew ? t('new_item') : t('item')),
        actions: [
          if (!widget.isNew)
            IconButton(onPressed: _delete, icon: const Icon(Icons.delete_outline), tooltip: t('delete')),
          IconButton(onPressed: saving ? null : _save, icon: const Icon(Icons.check), tooltip: t('save')),
        ],
      ),
      resizeToAvoidBottomInset: true,
      body: Column(children: [
        Expanded(
          child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          if (widget.info.isNotEmpty) InfoNote(widget.info),
          // фото
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Container(
              height: 190,
              color: P.photoBg,
              child: Stack(fit: StackFit.expand, children: [
                photo.isNotEmpty && File(photo).existsSync()
                    ? Image.file(File(photo), fit: BoxFit.contain)
                    : const Center(child: Text('📦', style: TextStyle(fontSize: 56))),
                if (cleaning)
                  Positioned(
                    left: 8,
                    bottom: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(10)),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                        const SizedBox(width: 8),
                        Text(t('bg_cleaning'), style: const TextStyle(color: Colors.white, fontSize: 13)),
                      ]),
                    ),
                  ),
              ]),
            ),
          ),
          if (!cleaning && photo.isNotEmpty && File(photo).existsSync())
            Align(
              alignment: _btnLeft ? Alignment.centerLeft : Alignment.centerRight,
              child: origPhoto.isNotEmpty
                  ? TextButton.icon(
                      onPressed: () => setState(() {
                        photo = origPhoto;
                        origPhoto = '';
                      }),
                      icon: const Icon(Icons.undo, size: 18),
                      label: Text(t('bg_undo')),
                    )
                  : TextButton.icon(
                      onPressed: _cleanNow,
                      icon: const Icon(Icons.auto_fix_high, size: 18),
                      label: Text(t('bg_remove')),
                    ),
            )
          else
            const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _changePhoto(true),
                icon: const Icon(Icons.photo_camera_outlined),
                label: Text(t('photo_cam')),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _changePhoto(false),
                icon: const Icon(Icons.photo_library_outlined),
                label: Text(t('photo_gal')),
              ),
            ),
          ]),

          gap,
          // название
          Row(textDirection: _btnLeft ? TextDirection.rtl : TextDirection.ltr, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: TextField(
                controller: name,
                focusNode: nameFocus,
                onChanged: (v) {
                  if (catManual) return;
                  final g = guessCategory(v);
                  if (g != category && g != 'other') setState(() => category = g);
                },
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
                onPressed: _ocrName,
                icon: const Icon(Icons.document_scanner_outlined),
                label: Text(t('read')),
              ),
            ),
          ]),
          if (!reading && altNames.isNotEmpty)
            Align(
              alignment: _btnLeft ? Alignment.centerLeft : Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final c = await pickOne(context, t('pick_variant'), altNames);
                  if (c != null && mounted) {
                    setState(() {
                      altNames = [name.text, ...altNames.where((e) => e != c)].where((e) => e.trim().isNotEmpty).toList();
                      name.text = c;
                    });
                  }
                },
                icon: const Icon(Icons.swap_horiz, size: 18),
                label: Text(t('other_variants')),
              ),
            )
          else
            const SizedBox(height: 8),
          TextField(
            controller: nameRu,
            decoration: InputDecoration(
              labelText: t('translation'),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
          ),
          gap,
          // срок
          Text(t('exp_title'),
              style: TextStyle(color: P.muted, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Row(textDirection: _btnLeft ? TextDirection.rtl : TextDirection.ltr, children: [
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: _pickDate,
                icon: const Icon(Icons.event),
                label: Text(readingDate || (reading && expiry.isEmpty) ? t('reading_date') : expiry.isEmpty ? t('pick_date') : fmtDate(expiry),
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 52,
              child: FilledButton.tonalIcon(
                onPressed: _ocrDate,
                icon: const Icon(Icons.document_scanner_outlined),
                label: Text(t('read')),
              ),
            ),
          ]),
          const SizedBox(height: 8),
          Wrap(spacing: 6, runSpacing: 6, children: [
            ActionChip(label: Text(t('q_today')), onPressed: () => _quick()),
            ActionChip(label: Text(t('q_tomorrow')), onPressed: () => _quick(days: 1)),
            ActionChip(label: Text(t('q_3')), onPressed: () => _quick(days: 3)),
            ActionChip(label: Text(t('q_7')), onPressed: () => _quick(days: 7)),
            ActionChip(label: Text(t('q_14')), onPressed: () => _quick(days: 14)),
            ActionChip(label: Text(t('q_1m')), onPressed: () => _quick(months: 1)),
            ActionChip(label: Text(t('q_3m')), onPressed: () => _quick(months: 3)),
          ]),
          if (expiry.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(leftText(dl),
                  style: TextStyle(color: urgColor(urgency(dl)), fontWeight: FontWeight.w700)),
            ),
          gap,
          // категория
          InkWell(
            borderRadius: BorderRadius.circular(4),
            onTap: () async {
              final c = await pickCategory(context, category);
              if (c != null) {
                setState(() {
                  category = c;
                  catManual = true;
                });
              }
            },
            child: InputDecorator(
              decoration: InputDecoration(labelText: t('category'), border: const OutlineInputBorder()),
              child: Row(children: [
                Text(catOf(category).e, style: const TextStyle(fontSize: 22)),
                const SizedBox(width: 10),
                Expanded(child: Text(catName(catOf(category)), style: const TextStyle(fontSize: 16))),
                const Icon(Icons.arrow_drop_down),
              ]),
            ),
          ),
          gap,
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              decoration: BoxDecoration(
                border: Border.all(color: P.dim),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                    onPressed: () => setState(() => qty = qty > 1 ? qty - 1 : 1),
                    icon: const Icon(Icons.remove)),
                Text('$qty ${t('pcs')}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                IconButton(onPressed: () => setState(() => qty++), icon: const Icon(Icons.add)),
              ]),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                controller: code,
                keyboardType: TextInputType.number,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(labelText: t('barcode'), border: const OutlineInputBorder()),
              ),
            ),
          ]),
          if (same.isNotEmpty || !widget.isNew) _batchesBox(same),
          gap,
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
          const SizedBox(height: 12),
          Text(t('notag_field'), style: TextStyle(color: P.muted, fontSize: 13)),
          const SizedBox(height: 6),
          SegmentedButton<String>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: '', label: Text(t('tag_ok'))),
              ButtonSegment(value: 'normal', label: Text(t('notag_normal'))),
              ButtonSegment(value: 'sale', label: Text(t('notag_sale'))),
            ],
            selected: {noTag},
            onSelectionChanged: (v) => setState(() => noTag = v.first),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: Icon(Icons.assignment_return_outlined, color: ret ? const Color(0xFF7B4FD6) : null),
            title: Text(t('ret_mark')),
            subtitle: Text(t('ret_sub')),
            value: ret,
            onChanged: (v) => setState(() => ret = v),
          ),
          const SizedBox(height: 4),
          TextField(
            controller: notes,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(
              labelText: t('notes'),
              hintText: t('notes_hint'),
              border: const OutlineInputBorder(),
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.notifications_outlined),
            title: Text(t('notif_item')),
            value: !mute,
            onChanged: (v) => setState(() => mute = !v),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: remember,
            onChanged: (v) => setState(() => remember = v ?? true),
            title: Text(t('remember')),
            subtitle: Text(t('remember_sub')),
          ),
        ],
          ),
        ),
        // Кнопка «Сохранить» всегда над клавиатурой
        Material(
          color: Theme.of(context).scaffoldBackgroundColor,
          elevation: 6,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 18),
              child: Row(children: [
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: saving || _locked ? null : _save,
                    child: _busy && !saving
                        ? Row(mainAxisSize: MainAxisSize.min, children: [
                            const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.5)),
                            const SizedBox(width: 10),
                            Text(t('recognizing'), style: const TextStyle(fontSize: 16)),
                          ])
                        : Text(saving ? t('saving') : expiry.isEmpty ? t('need_date') : t('save'),
                            style: const TextStyle(fontSize: 17)),
                  ),
                ),
                if (_locked && !saving) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 52), padding: const EdgeInsets.symmetric(horizontal: 12)),
                    onPressed: () {
                      _readRun++;
                      _dateRun++;
                      setState(() {
                        reading = false;
                        readingDate = false;
                        cleaning = false;
                      });
                      _save();
                    },
                    child: Text(t('save_now')),
                  ),
                ],
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}
