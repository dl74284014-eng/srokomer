import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import 'item_tile.dart';
import 'l10n.dart';
import 'models.dart';
import 'scanner_page.dart';
import 'store.dart';
import 'widgets.dart';

/// «Без ценника»: товары, на которые нужно сделать ценник (обычные и скидочные).
class NoTagPage extends StatelessWidget {
  const NoTagPage({super.key});

  /// Скан → вопрос «обычный / скидочный» → фото и название (как обычно), срок не обязателен.
  Future<void> _scan(BuildContext context) async {
    final code = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScannerPage()));
    if (code == null || !context.mounted) return;
    final kind = await askTagType(context);
    if (kind == null || !context.mounted) return;
    if (code == ScannerPage.manual) {
      await openItemForm(context, Item(id: newId(), noTag: kind), info: t('notag_info'), autoPhoto: true);
      return;
    }
    // уже есть в списке — просто помечаем все его партии
    final existing = batchesOf(code, '');
    if (existing.isNotEmpty) {
      for (final it in existing) {
        await store.upsertItem(Item.fromJson(it.toJson())..noTag = kind);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('🏷 ${existing.first.name.isEmpty ? code : existing.first.name} — ${t('notag_added')}')));
      }
      return;
    }
    final known = store.products[code];
    if (known != null) {
      await openItemForm(
        context,
        Item(
            id: newId(),
            name: known.name,
            nameRu: known.nameRu,
            category: known.category,
            barcode: code,
            photo: known.photo,
            price: known.price,
            noTag: kind),
        info: t('notag_info'),
      );
      return;
    }
    await openItemForm(context, Item(id: newId(), barcode: code, noTag: kind),
        info: t('notag_info'), autoPhoto: true);
  }

  /// Список для отправки (всегда по-корейски): чтобы показать и сделать ценники.
  Future<void> _share(List<Item> items) async {
    final text = await inKorean(() async {
      final b = StringBuffer('🏷 ${t('notag_title')} — ${fmtDate(isoOf(DateTime.now()))}\n');
      for (final kind in ['sale', 'normal']) {
        final l = items.where((i) => i.noTag == kind).toList();
        if (l.isEmpty) continue;
        b.writeln('\n■ ${t(kind == 'sale' ? 'notag_sale' : 'notag_normal')} (${l.length})');
        for (final i in l) {
          b.writeln([
            '• ${i.name.isEmpty ? t('no_name') : i.name}',
            if (i.price > 0) fmtPrice(i.price),
            if (i.barcode.isNotEmpty) i.barcode,
          ].join(' · '));
        }
      }
      return b.toString();
    });
    await Share.share(text);
  }

  Future<void> _allDone(BuildContext context, List<Item> items) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tf('notag_all_done_q', {'n': items.length})),
        actionsAlignment: dialogAlign,
        actions: acts([
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(t('cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(t('notag_all_done'))),
        ]),
      ),
    );
    if (ok != true) return;
    for (final it in items) {
      await store.upsertItem(Item.fromJson(it.toJson())..noTag = '');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final items = store.items.where((i) => i.noTag.isNotEmpty).toList()
          ..sort((a, b) => a.name.compareTo(b.name));
        final sale = items.where((i) => i.noTag == 'sale').toList();
        final normal = items.where((i) => i.noTag != 'sale').toList();
        Widget head(String s, int n, Color c) => Padding(
              padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
              child: Text('$s · $n',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c)),
            );
        return Scaffold(
          appBar: handBar(
            title: Text(t('notag_title')),
            actions: [
              if (items.isNotEmpty)
                IconButton(
                  tooltip: t('notag_all_done'),
                  icon: const Icon(Icons.done_all),
                  onPressed: () => _allDone(context, items),
                ),
              if (items.isNotEmpty)
                IconButton(
                  tooltip: t('notag_share'),
                  icon: const Icon(Icons.share_outlined),
                  onPressed: () => _share(items),
                ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 20),
            children: [
              if (items.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 60, horizontal: 20),
                  child: Text(t('notag_empty'),
                      textAlign: TextAlign.center, style: TextStyle(color: P.muted, fontSize: 16)),
                ),
              if (sale.isNotEmpty) ...[
                head('% ${t('notag_sale')}', sale.length, const Color(0xFFD9480F)),
                ...sale.map((it) => ItemTile(it, key: ValueKey(it.id))),
              ],
              if (normal.isNotEmpty) ...[
                head(t('notag_normal'), normal.length, P.strong),
                ...normal.map((it) => ItemTile(it, key: ValueKey(it.id))),
              ],
              if (items.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(t('notag_hint'),
                      textAlign: TextAlign.center, style: TextStyle(color: P.faint, fontSize: 12.5)),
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
