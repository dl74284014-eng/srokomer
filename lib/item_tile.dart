import 'dart:io';

import 'package:flutter/material.dart';

import 'item_form.dart';
import 'l10n.dart';
import 'models.dart';
import 'store.dart';
import 'widgets.dart';

Future<void> openItemForm(BuildContext context, Item it,
    {bool isNew = true, String info = '', bool focusName = false, bool autoOcr = false, bool autoPhoto = false, bool autoDate = false}) {
  return Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => ItemFormPage(
          item: it, isNew: isNew, info: info, focusName: focusName, autoOcr: autoOcr, autoPhoto: autoPhoto, autoDate: autoDate),
    ),
  );
}

/// Новая партия того же товара: название, фото, категория — те же; срок и количество — новые.
Future<void> newBatch(BuildContext context, Item base) {
  return openItemForm(
    context,
    Item(
      id: newId(),
      name: base.name,
      nameRu: base.nameRu,
      category: base.category,
      barcode: base.barcode,
      photo: base.photo,
      mute: base.mute,
      price: base.price,
    ),
    info: t('batch_new_info'),
    autoDate: true,
  );
}

/// Список партий товара (после сканирования уже известного штрих-кода).
Future<void> openBatches(BuildContext context, List<Item> batches) async {
  final pick = await showModalBottomSheet<Object>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
        child: ListView(shrinkWrap: true, children: [
          ListTile(
            leading: itemThumb(batches.first, size: 48),
            title: Text(batches.first.name.isEmpty ? t('no_name') : batches.first.name,
                maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text(t('scan_batches')),
          ),
          const Divider(height: 1),
          for (final b in batches)
            ListTile(
              leading: const Icon(Icons.inventory_2_outlined),
              title: Text('${t('until')} ${fmtDate(b.expiry)}${b.qty > 1 ? '  ×${b.qty}' : ''}',
                  style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w600)),
              subtitle: Text(leftText(daysLeft(b.expiry)),
                  style: TextStyle(color: urgColor(urgency(daysLeft(b.expiry))), fontWeight: FontWeight.w600)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.pop(ctx, b),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(ctx, 'new'),
              icon: const Icon(Icons.add),
              label: Text(t('batch_add'), style: const TextStyle(fontSize: 16)),
            ),
          ),
        ]),
      ),
    ),
  );
  if (pick == null || !context.mounted) return;
  if (pick is Item) {
    await openItemForm(context, Item.fromJson(pick.toJson()), isNew: false);
  } else {
    await newBatch(context, batches.first);
  }
}

Widget itemThumb(Item it, {double size = 58}) {
  final hasPhoto = it.photo.isNotEmpty && File(it.photo).existsSync();
  return ClipRRect(
    borderRadius: BorderRadius.circular(12),
    child: Container(
      width: size,
      height: size,
      color: P.thumb,
      alignment: Alignment.center,
      child: hasPhoto
          ? Image.file(File(it.photo), width: size, height: size, fit: BoxFit.cover, cacheWidth: 200)
          : Text('📦', style: TextStyle(fontSize: size * 0.45)),
    ),
  );
}

/// Карточка товара: нажатие — открыть, долгое нажатие — меню действий.
class ItemTile extends StatelessWidget {
  final Item it;
  const ItemTile(this.it, {super.key});

  @override
  Widget build(BuildContext context) {
    final dl = daysLeft(it.expiry);
    final u = urgency(dl);
    final nb = batchesOf(it.barcode, it.name).length;
    final sub = [
      if (it.noTag.isNotEmpty) '🏷 ${t(it.noTag == 'sale' ? 'notag_short_sale' : 'notag_short_normal')}',
      if (it.ret) '↩ ${t('ret_short')}',
      '${t('until')} ${fmtDate(it.expiry)}',
      if (it.price > 0) fmtPrice(it.price),
      if (nb > 1) tf('batches_n', {'n': nb}),
      if (it.qty > 1) '${it.qty} ${t('pcs')}',
      if (it.notes.isNotEmpty) '📝 ${it.notes}',
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: P.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => openItemForm(context, Item.fromJson(it.toJson()), isNew: false),
          onLongPress: () => showItemActions(context, it),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(children: [
              itemThumb(it),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(
                    it.name.isEmpty ? t('no_name') : it.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                  ),
                  const SizedBox(height: 3),
                  Text(sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: P.muted)),
                ]),
              ),
              const SizedBox(width: 8),
              Container(
                constraints: const BoxConstraints(minWidth: 66),
                padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
                decoration: BoxDecoration(color: urgSoft(u), borderRadius: BorderRadius.circular(12)),
                child: Column(children: [
                  Text(dl == null ? '?' : (dl < 0 ? '!' : '$dl'),
                      style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800, color: urgColor(u))),
                  Text(
                    dl == null
                        ? t('no_date')
                        : dl < 0
                            ? t('expired')
                            : dl == 0
                                ? t('today')
                                : daysWord(dl),
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: urgColor(u)),
                  ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

Future<void> showItemActions(BuildContext context, Item it) async {
  final dl = daysLeft(it.expiry);
  final act = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      Widget tile(String k, IconData ic, String label, {Color? color}) => ListTile(
            leading: Icon(ic, color: color),
            title: Text(label, style: TextStyle(fontSize: 16.5, color: color, fontWeight: FontWeight.w500)),
            onTap: () => Navigator.pop(ctx, k),
          );
      return SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: itemThumb(it, size: 48),
            title: Text(it.name.isEmpty ? t('no_name') : it.name,
                maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text('${t('until')} ${fmtDate(it.expiry)} · ${leftText(dl)}'),
          ),
          const Divider(height: 1),
          tile('edit', Icons.edit_outlined, t('act_edit')),
          tile('date', Icons.event_outlined, t('act_date')),
          tile('batch', Icons.add_box_outlined, t('act_batch')),
          if (it.noTag.isNotEmpty)
            tile('tagdone', Icons.check_circle_outline, t('notag_done'))
          else
            tile('notag', Icons.sell_outlined, t('notag_mark')),
          tile('ret', Icons.assignment_return_outlined, it.ret ? t('act_ret_off') : t('act_ret_on')),
          tile('move', Icons.drive_file_move_outline, t('act_move')),
          if (it.photo.isNotEmpty) tile('nophoto', Icons.hide_image_outlined, t('act_nophoto')),
          if (it.qty > 1) tile('minus', Icons.remove_circle_outline, t('act_minus')),
          tile('delete', Icons.delete_outline, t('delete'), color: const Color(0xFFD6363B)),
          const SizedBox(height: 8),
        ]),
      );
    },
  );
  if (act == null || !context.mounted) return;

  switch (act) {
    case 'edit':
      await openItemForm(context, Item.fromJson(it.toJson()), isNew: false);
    case 'date':
      final d = await showDatePicker(
        context: context,
        initialDate: parseIso(it.expiry) ?? today(),
        firstDate: DateTime(2020),
        lastDate: DateTime(2045),
        helpText: t('valid_until'),
      );
      if (d != null) {
        final n = Item.fromJson(it.toJson())..expiry = isoOf(d);
        await store.upsertItem(n);
      }
    case 'tagdone':
      await store.upsertItem(Item.fromJson(it.toJson())..noTag = '');
    case 'notag':
      final k = await askTagType(context);
      if (k != null) await store.upsertItem(Item.fromJson(it.toJson())..noTag = k);
    case 'ret':
      await store.upsertItem(Item.fromJson(it.toJson())..ret = !it.ret);
    case 'batch':
      await newBatch(context, it);
    case 'nophoto':
      final n = Item.fromJson(it.toJson())
        ..photo = ''
        ..photoRemote = '';
      await store.upsertItem(n);
    case 'move':
      final k = await pickCategory(context, it.category);
      if (k != null) {
        final n = Item.fromJson(it.toJson())..category = k;
        await store.upsertItem(n);
      }
    case 'minus':
      final n = Item.fromJson(it.toJson())..qty = it.qty - 1;
      await store.upsertItem(n);
    case 'delete':
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tf('delete_q', {'name': it.name})),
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
      if (ok == true) await store.deleteItem(it.id);
  }
}


/// Вопрос «Какой это товар?» — обычный или скидочный (для «Без ценника»).
Future<String?> askTagType(BuildContext context) => showModalBottomSheet<String>(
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
