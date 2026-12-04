import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;


import 'models.dart';
import 'store.dart';

final _client = http.Client(); // одно соединение на всё время — без повторных рукопожатий

/// Распознавание упаковки через Google Gemini (точнее встроенного ML Kit).
class GeminiResult {
  final List<String> names; // варианты названия, первый — самый вероятный
  final String category;
  final String expiry; // YYYY-MM-DD или ''
  final String rawDate;
  GeminiResult(this.names, this.category, this.expiry, this.rawDate);
}

// Варианты (модель + настройки) от самого быстрого. Первый сработавший запоминается,
// чтобы в следующий раз не тратить время на неподходящие.
const _variants = <(String, Map<String, Object>?)>[
  // по результатам проверки 04.12.2026: 3.5-flash — самая быстрая (1.9 с), 3.5-flash-lite — запасная
  ('gemini-3.5-flash', {'thinkingLevel': 'minimal'}),
  ('gemini-3.5-flash-lite', {'thinkingLevel': 'minimal'}),
  ('gemini-flash-lite-latest', null),
  ('gemini-3.1-flash-lite', {'thinkingLevel': 'minimal'}),
  ('gemini-flash-lite-latest', {'thinkingLevel': 'minimal'}),
  ('gemini-flash-latest', null),
];

/// Текст последней ошибки по каждому варианту — для диагностики.
final _errMsg = <int, String>{};

/// Перегрузка / лимит у Google — временно: пробуем другую модель.
bool _overloaded(int code) => code == 429 || code >= 500;

/// Следующий вариант с ДРУГОЙ моделью (при перегрузке менять только настройки той же модели бесполезно).
int _otherModel(int idx) {
  final m = _variants[idx % _variants.length].$1;
  for (var k = 1; k < _variants.length; k++) {
    final j = (idx + k) % _variants.length;
    if (_variants[j].$1 != m) return j;
  }
  return idx;
}

/// Сколько длился последний ответ Gemini (мс) — показывается в окне распознавания.
int lastGeminiMs = 0;

/// Почему Gemini не ответил в последний раз (коды ошибок) — для понятного сообщения.
List<int> lastGeminiErrors = [];

const _catGuide = '''Categories (key: what belongs there):
milk: dairy — 우유, 가공유, 요거트/요구르트, 치즈, 버터, 생크림, 두유 (soy milk)
meat: 육류 — pork, beef, chicken, 햄, 소시지, 베이컨, 스팸
fish: 수산 — fish, seafood, 어묵, 맛살, 젓갈, frozen shrimp
veg: fresh fruits and vegetables, 버섯, 샐러드
kimchi: 김치, 반찬, 단무지, 장아찌, 나물
tofu: 두부, 계란/달걀, 메추리알
noodle: 라면, 컵라면, 국수, 우동, 냉면, 파스타
ready: 도시락, 김밥, 삼각김밥, 즉석식품/HMR, 샌드위치, 밀키트, 죽, 국/찌개 팩
frozen: 냉동식품, 아이스크림, 만두, 냉동피자
bread: 빵, 케이크, 베이커리, 떡
snack: 과자, 초콜릿, 사탕, 젤리, 견과, 쿠키
drink: 음료 — 탄산음료, 주스, 커피, 차, 생수, 이온/에너지 음료, 홍삼·건강 음료, 무알콜 음료
alcohol: 주류 — 소주, 맥주, 막걸리, 와인, 하이볼, 위스키, 사케/청주, 과실주, 양주 (any drink containing alcohol)
sauce: 소스, 장류(고추장/된장/간장), 양념, 조미료, 케첩, 마요네즈, 드레싱
grocery: 쌀, 즉석밥, 밀가루, 설탕, 소금, 식용유, 통조림, 김(조미김), 시리얼, 잼, 꿀
other: anything else (non-food, household, gift sets of mixed goods)''';

String _prompt() {
  final now = DateTime.now();
  final today =
      '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
  return '''
Korean supermarket product photo. Read the package. Return ONLY JSON:
{"brand":"","product":"","series":"","size":"","category":"","expiry":""}
brand = manufacturer/brand in Korean (e.g. 해표, 농심, CJ 비비고, 오뚜기, 서울우유, 코카콜라).
product = the main product name, usually the biggest text (e.g. 감자전분, 신라면, 왕교자).
series = product line / flavor / variant if printed (e.g. 맛있는 요리비법, 매운맛, 제로, 1급A), else "".
size = weight/volume/count exactly as printed (e.g. 1kg, 500g, 1.5L, 120g×5, 10개입), else "".
ALL text values MUST be in Korean (Hangul). If something is printed in English or another language, write the Korean name used in Korean stores (e.g. Coca-Cola → 코카콜라, Pringles → 프링글스, Original → 오리지널, Zero → 제로, Cham Sauce → 참소스). Keep numbers and units as is (500ml, 1.5L, 300g, 120g×5). Never invent; "" if not visible. No slogans, ingredients, nutrition.
expiry = 소비기한/유통기한/까지/EXP date as YYYY-MM-DD (not 제조일/MFG), else "". Today $today.
category = one key:
$_catGuide
''';
}

/// Название для ценника: производитель + название + серия + вес/объём (без повторов).
List<String> _namesFrom(Map o) {
  String f(String k) => (o[k] ?? '').toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  final brand = f('brand'), product = f('product'), series = f('series'), size = f('size');
  final parts = <String>[];
  void add(String x) {
    if (x.isEmpty) return;
    final low = parts.join(' ').toLowerCase();
    if (low.contains(x.toLowerCase())) return;
    parts.add(x);
  }

  add(brand);
  add(series);
  add(product);
  add(size);
  final full = parts.join(' ');
  final short = [brand, product].where((e) => e.isNotEmpty).join(' ');
  final old = ((o['names'] as List?) ?? []).map((e) => e.toString().trim());
  return [full, short, product, ...old].where((e) => e.isNotEmpty).toSet().toList();
}

final cats_ = cats.map((c) => c.k).toList();

bool _keyInQuery = false;
String _rejectedKey = ''; // ключ отклонён — до смены ключа не тратим время на Gemini // запомнить, если ключ принимается только в адресе запроса

Future<http.Response> _post(String model, String key, String body, {Duration timeout = const Duration(seconds: 15)}) async {
  Future<http.Response> send(bool inQuery) => _client
      .post(
        Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent'
            '${inQuery ? '?key=${Uri.encodeQueryComponent(key)}' : ''}'),
        headers: {if (!inQuery) 'x-goog-api-key': key, 'Content-Type': 'application/json'},
        body: body,
      )
      .timeout(timeout);
  var r = await send(_keyInQuery);
  if (r.statusCode == 401 && !_keyInQuery) {
    final r2 = await send(true);
    if (r2.statusCode != 401) {
      _keyInQuery = true;
      r = r2;
    }
  }
  return r;
}

/// null — ключа нет или не удалось (тогда используется ML Kit).
/// Только срок годности — короткий запрос и короткий ответ (быстрее).
String _datePrompt() {
  final n = DateTime.now();
  final today = '${n.year}-${n.month.toString().padLeft(2, '0')}-${n.day.toString().padLeft(2, '0')}';
  return 'Photo of a Korean product package. Find the EXPIRY / best-before date '
      '(유통기한, 소비기한, 까지, EXP, BB, BEST BEFORE). Ignore manufacturing date (제조일자, 제조, MFD, PROD). '
      'Two-digit years mean 20YY. Today is $today. '
      'Answer ONLY JSON: {"expiry":"YYYY-MM-DD","expiry_raw":"as printed"}; if no expiry date is visible: {"expiry":""}';
}

/// Новые модели по умолчанию «разглядывают» фото в высоком разрешении (много токенов — медленно).
/// Для этикетки хватает среднего. Если модель такую настройку не принимает — без неё.
bool _noMediaRes = false;

/// Один запрос к одной модели. Возвращает результат, или код ошибки (int), или null.
Future<Object?> _readOnce(int idx, String key, String b64, bool dateOnly, Duration timeout) async {
  final (model, thinking) = _variants[idx];
  final body = jsonEncode({
    'contents': [
      {
        'parts': [
          {'text': dateOnly ? _datePrompt() : _prompt()},
          {
            'inline_data': {'mime_type': 'image/jpeg', 'data': b64}
          },
        ]
      }
    ],
    'generationConfig': {
      'temperature': 0,
      'maxOutputTokens': dateOnly ? 512 : 1024, // запас: у новых моделей «размышления» тоже входят в лимит
      'responseMimeType': 'application/json',
      if (thinking != null) 'thinkingConfig': thinking,
      if (!_noMediaRes) 'mediaResolution': 'MEDIA_RESOLUTION_MEDIUM',
    },
  });
  try {
    var r = await _post(model, key, body, timeout: timeout);
    if (r.statusCode == 400 && !_noMediaRes && utf8.decode(r.bodyBytes, allowMalformed: true).toLowerCase().contains('media')) {
      _noMediaRes = true;
      return _readOnce(idx, key, b64, dateOnly, timeout);
    }
    if (r.statusCode != 200) {
      final b = utf8.decode(r.bodyBytes, allowMalformed: true);
      final m = RegExp(r'"message":\s*"([^"]*)"').firstMatch(b);
      _errMsg[idx] = 'HTTP ${r.statusCode} ${m?.group(1) ?? ''}';
      return r.statusCode;
    }
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    final parts = j['candidates']?[0]?['content']?['parts'];
    if (parts is! List) {
      _errMsg[idx] = 'empty answer (${j['candidates']?[0]?['finishReason'] ?? j['promptFeedback']?['blockReason'] ?? '?'})';
      return 0;
    }
    final text = parts.map((p) => (p is Map && p['thought'] != true ? (p['text'] ?? '') : '').toString()).join();
    final mm = RegExp(r'\{[\s\S]*\}').firstMatch(text);
    if (mm == null) {
      _errMsg[idx] = 'no JSON (${j['candidates']?[0]?['finishReason'] ?? '?'})';
      return 0;
    }
    final o = jsonDecode(mm.group(0)!) as Map;
    var exp = (o['expiry'] ?? '').toString().trim();
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(exp) || parseIso(exp) == null) exp = '';
    final cat = (o['category'] ?? '').toString().trim();
    return GeminiResult(dateOnly ? <String>[] : _namesFrom(o), catMap.containsKey(cat) ? cat : 'other', exp,
        (o['expiry_raw'] ?? '').toString());
  } on TimeoutException {
    _errMsg[idx] = 'timeout';
    return 504;
  } catch (e) {
    _errMsg[idx] = '$e';
    return 0;
  }
}

/// Быстро и надёжно: запрос к основной модели; если она не ответила за 3 с —
/// параллельно к другой модели. Берётся первый ответ. Если обе не смогли — остальные по очереди.
Future<GeminiResult?> geminiRead(String imagePath, {bool dateOnly = false}) async {
  lastGeminiMs = 0;
  lastGeminiErrors = [];
  final key = store.geminiKey;
  if (key.isEmpty || key == _rejectedKey) return null; // сразу встроенное распознавание
  final sw = Stopwatch()..start();
  final b64 = base64Encode(await File(imagePath).readAsBytes());
  final start = (int.tryParse(store.settings['gemVariant'] ?? '') ?? 0) % _variants.length;
  final second = _otherModel(start);
  final tried = <int>{start, second};

  final done = Completer<GeminiResult?>();
  var pending = 2;
  final codes = <int>[];
  void finish(Object? r) {
    if (done.isCompleted) return;
    if (r is GeminiResult) {
      done.complete(r);
      return;
    }
    if (r is int) codes.add(r);
    if (--pending == 0) done.complete(null);
  }

  _readOnce(start, key, b64, dateOnly, const Duration(seconds: 20)).then(finish);
  Future.delayed(const Duration(seconds: 3), () {
    if (done.isCompleted) return;
    _readOnce(second, key, b64, dateOnly, const Duration(seconds: 20)).then(finish);
  });
  var res = await done.future;

  if (res == null) {
    if (codes.contains(401) || codes.contains(403)) {
      _rejectedKey = key;
      return null;
    }
    // обе не смогли (не та модель / перегрузка) — остальные по очереди
    for (var k = 1; k < _variants.length && res == null; k++) {
      final idx = (start + k) % _variants.length;
      if (tried.contains(idx)) continue;
      tried.add(idx);
      final r = await _readOnce(idx, key, b64, dateOnly, const Duration(seconds: 15));
      if (r is int) codes.add(r);
      if (r is GeminiResult) {
        res = r;
        // основная модель не подходит вообще (400/404) — запомнить рабочую
        if (codes.every((c) => c == 400 || c == 404)) {
          store.settings['gemVariant'] = '$idx';
          store.save();
        }
      } else if (r == 401 || r == 403) {
        _rejectedKey = key;
        return null;
      }
    }
  }
  if (res != null) {
    lastGeminiMs = sw.elapsedMilliseconds;
  } else {
    lastGeminiErrors = codes;
  }
  return res;
}

/// Проверка ключа настоящим (маленьким) запросом распознавания — так же, как работает приложение.
/// null — работает.
Future<String?> testGeminiKey(String key) async {
  String? last;
  var onlyBusy = true;
  for (final (model, thinking) in _variants) {
    try {
      final r = await _post(model, key, jsonEncode({
              'contents': [
                {
                  'parts': [
                    {'text': 'Reply with: ok'}
                  ]
                }
              ],
              'generationConfig': {'maxOutputTokens': 300, if (thinking != null) 'thinkingConfig': thinking},
            }));
      if (r.statusCode == 200) return null;
      final b = utf8.decode(r.bodyBytes);
      last = 'HTTP ${r.statusCode} ${b.length > 160 ? b.substring(0, 160) : b}';
      if (r.statusCode == 401 || r.statusCode == 403) return last; // ключ отклонён — дальше пробовать нет смысла
      if (!_overloaded(r.statusCode) && r.statusCode != 400 && r.statusCode != 404) onlyBusy = false;
    } catch (e) {
      last = '$e';
      onlyBusy = false;
    }
  }
  return onlyBusy && last != null && RegExp(r'HTTP (429|5\d\d)').hasMatch(last) ? 'BUSY' : last;
}

/// Заранее открыть соединение с Google (без запроса к списку моделей — новые ключи AQ. его не принимают).
Future<void> geminiWarmUp() async {
  try {
    await _client.head(Uri.parse('https://generativelanguage.googleapis.com/')).timeout(const Duration(seconds: 8));
  } catch (_) {}
}

/// Названия товаров с нескольких фото за один запрос (быстрее и не упирается в лимиты).
/// Возвращает список той же длины ('' — не прочитано), или null, если Gemini недоступен.
Future<List<String>?> geminiReadNames(List<String> paths) async {
  final key = store.geminiKey;
  if (key.isEmpty || key == _rejectedKey) return null;
  final parts = <Map<String, Object>>[
    {
      'text': 'You get ${paths.length} photos of products from a Korean supermarket, in order. '
          'For EACH photo return the product name exactly as printed on the package: brand + name + flavor/variant + '
          'size/count (ml, L, g, kg, 개입, ×N; for multi-packs/combos like "코카콜라 1.5L + 스프라이트 1.5L" include every part). '
          'Original language, no translation. If a photo has no readable product name, use "". '
          'Return ONLY JSON: {"names": ["...", "..."]} with exactly ${paths.length} entries in the same order.'
    },
  ];
  for (final p in paths) {
    parts.add({
      'inline_data': {'mime_type': 'image/jpeg', 'data': base64Encode(await File(p).readAsBytes())}
    });
  }
  var cur = (int.tryParse(store.settings['gemVariant'] ?? '') ?? 0) % _variants.length;
  for (var attempt = 0; attempt < 5; attempt++) {
    final (model, thinking) = _variants[cur];
    final body = jsonEncode({
      'contents': [
        {'parts': parts}
      ],
      'generationConfig': {
        'temperature': 0,
        'maxOutputTokens': 200 * paths.length + 800,
        'responseMimeType': 'application/json',
        if (thinking != null) 'thinkingConfig': thinking,
      },
    });
    try {
      final r = await _post(model, key, body);
      if (_overloaded(r.statusCode)) {
        // перегрузка — сразу другая модель; если и она занята — подождать
        cur = _otherModel(cur);
        if (attempt > 0) await Future.delayed(Duration(seconds: 5 + attempt * 5));
        continue;
      }
      if (r.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      final ps = j['candidates']?[0]?['content']?['parts'];
      if (ps is! List) return null;
      final text = ps.map((p) => (p is Map && p['thought'] != true ? (p['text'] ?? '') : '').toString()).join();
      final mm = RegExp(r'\{[\s\S]*\}').firstMatch(text);
      if (mm == null) return null;
      final names = ((jsonDecode(mm.group(0)!) as Map)['names'] as List?) ?? [];
      return List.generate(paths.length, (i) => i < names.length ? names[i].toString().trim() : '');
    } catch (_) {
      await Future.delayed(const Duration(seconds: 3));
    }
  }
  return null;
}


/// Категории для списка названий (без фото, один запрос на 40 товаров). null — Gemini недоступен.
Future<List<String>?> geminiCategorize(List<String> names) async {
  final key = store.geminiKey;
  if (key.isEmpty || key == _rejectedKey) return null;
  final list = [for (var i = 0; i < names.length; i++) '$i. ${names[i]}'].join('\n');
  final body = jsonEncode({
    'contents': [
      {
        'parts': [
          {
            'text': 'Korean supermarket products. For each product choose the single best category key.\n'
                '$_catGuide\n\nProducts:\n$list\n\n'
                'Return ONLY JSON: {"cats": ["key", ...]} with exactly ${names.length} keys in the same order.'
          }
        ]
      }
    ],
    'generationConfig': {'temperature': 0, 'maxOutputTokens': 30 * names.length + 800, 'responseMimeType': 'application/json'},
  });
  var cur = (int.tryParse(store.settings['gemVariant'] ?? '') ?? 0) % _variants.length;
  for (var attempt = 0; attempt < 5; attempt++) {
    final (model, _) = _variants[cur];
    try {
      final r = await _post(model, key, body);
      if (_overloaded(r.statusCode)) {
        cur = _otherModel(cur);
        if (attempt > 0) await Future.delayed(Duration(seconds: 5 + attempt * 5));
        continue;
      }
      if (r.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      final ps = j['candidates']?[0]?['content']?['parts'];
      if (ps is! List) return null;
      final text = ps.map((p) => (p is Map && p['thought'] != true ? (p['text'] ?? '') : '').toString()).join();
      final mm = RegExp(r'\{[\s\S]*\}').firstMatch(text);
      if (mm == null) return null;
      final out = ((jsonDecode(mm.group(0)!) as Map)['cats'] as List?) ?? [];
      return List.generate(names.length, (i) {
        final k = i < out.length ? out[i].toString().trim() : '';
        return catMap.containsKey(k) ? k : 'other';
      });
    } catch (_) {
      await Future.delayed(const Duration(seconds: 3));
    }
  }
  return null;
}


/// Короткое объяснение, почему Gemini не ответил.
String geminiWhy(bool ko) {
  final c = lastGeminiErrors;
  if (c.contains(429)) return ko ? '요청 한도 초과 (Google 무료 한도)' : 'исчерпан лимит запросов Google';
  if (c.any((e) => e >= 500)) return ko ? 'Google 서버 혼잡' : 'серверы Google перегружены';
  if (c.contains(401) || c.contains(403)) return ko ? '키 오류' : 'ключ не принят';
  if (c.isNotEmpty && c.every((e) => e == 0)) return ko ? '응답 없음 (인터넷?)' : 'нет ответа (интернет?)';
  return c.isEmpty ? '' : 'HTTP ${c.toSet().join(', ')}';
}


/// Диагностика: настоящий запрос распознавания (тестовая картинка с текстом) к каждой модели.
/// Возвращает строки отчёта; самая быстрая рабочая модель запоминается и используется дальше.
Future<List<String>> geminiDiagnose(String key, String testJpgPath) async {
  final out = <String>[];
  final b64 = base64Encode(await File(testJpgPath).readAsBytes());
  final seen = <String>{};
  int? best;
  var bestMs = 1 << 30;
  for (var i = 0; i < _variants.length; i++) {
    final (model, thinking) = _variants[i];
    final tag = '$model${thinking == null ? '' : ' (${thinking.values.first})'}';
    if (!seen.add(tag)) continue;
    final sw = Stopwatch()..start();
    final r = await _readOnce(i, key, b64, false, const Duration(seconds: 25));
    final ms = sw.elapsedMilliseconds;
    if (r is GeminiResult) {
      out.add('✅ $tag — ${(ms / 1000).toStringAsFixed(1)}s — «${r.names.isEmpty ? '' : r.names.first}»');
      if (ms < bestMs) {
        bestMs = ms;
        best = i;
      }
    } else {
      out.add('❌ $tag — ${_errMsg[i] ?? r}');
      if (r == 401 || r == 403) break; // ключ не принят — дальше смысла нет
    }
  }
  if (best != null) {
    store.settings['gemVariant'] = '$best';
    await store.save();
    _rejectedKey = '';
    out.insert(0, '⭐ ${_variants[best].$1} — ${(bestMs / 1000).toStringAsFixed(1)}s');
  }
  return out;
}
