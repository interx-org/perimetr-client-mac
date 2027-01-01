import 'dart:convert';

import 'core.dart';

/// Предел запроса на сервере, в байтах.
const _queryBytes = 255;

/// Найденный файл или папка.
class SearchHit {
  const SearchHit({
    required this.path,
    required this.isFolder,
    this.state,
    this.snippet = const [],
  });

  /// Полный путь, как в списке папок.
  final List<String> path;
  final bool isFolder;

  /// Почему файл нельзя найти по тексту. Для прочитанного файла null.
  final String? state;

  /// Отрывок по частям: текст и признак найденного слова.
  final List<(String, bool)> snippet;

  String get name => path.last;
  List<String> get folder => path.sublist(0, path.length - 1);
}

class SearchResults {
  const SearchResults({
    required this.total,
    required this.waiting,
    required this.items,
    this.page = 1,
    this.more = false,
  });

  final int total;

  /// Сколько файлов сервер ещё не прочитал.
  final int waiting;
  final List<SearchHit> items;
  final int page;

  /// Есть ли следующая страница.
  final bool more;

  /// Этот список и следующая за ним страница.
  SearchResults followedBy(SearchResults next) => SearchResults(
    total: next.total,
    waiting: next.waiting,
    items: [...items, ...next.items],
    page: next.page,
    more: next.more,
  );
}

const _malformed = CloudException(
  CloudErrorKind.protocol,
  'Сервер прислал неожиданный ответ. Операция остановлена.',
);

/// Управляющие знаки и знаки направления: они подменяют то, что видно.
final _hidden = RegExp(
  r'[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);

const _states = {
  'empty': 'Текста нет, возможно, это скан',
  'waiting': 'Текст ещё читается',
  'failed': 'Текст прочитать не удалось',
  'protected': 'Файл с паролем, текст не прочитан',
  'large': 'Файл слишком большой, текст не прочитан',
};

/// Запрос не длиннее, чем принимает сервер.
String clipQuery(String text) {
  final query = text.trim();
  if (utf8.encode(query).length <= _queryBytes) return query;
  final kept = StringBuffer();
  var size = 0;
  for (final rune in query.runes) {
    final char = String.fromCharCode(rune);
    size += utf8.encode(char).length;
    if (size > _queryBytes) break;
    kept.write(char);
  }
  return kept.toString().trim();
}

/// На странице сервера 50 строк, всего он отдаёт не больше двадцати страниц.
SearchResults parseSearch(List<int> bytes, {int page = 1}) {
  try {
    final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final total = data['total'] as int;
    final waiting = data['waiting'] as int;
    final rows = data['items'] as List;
    if (total < 0 || waiting < 0 || rows.length > 50) throw _malformed;
    return SearchResults(
      total: total,
      waiting: waiting,
      page: page,
      more: page < 20 && total > page * 50,
      items: [
        for (final row in rows.cast<Map<String, dynamic>>())
          if (_path(row['path']) case final path?)
            SearchHit(
              path: path,
              isFolder: switch (row['kind']) {
                'folder' => true,
                'file' => false,
                _ => throw _malformed,
              },
              state: _states[row['state']],
              snippet: List.unmodifiable([
                for (final part in (row['snippet'] as List).cast<List<dynamic>>())
                  ((part[0] as String).replaceAll(_hidden, ' '), part[1] as bool),
              ]),
            ),
      ],
    );
  } on CloudException {
    rethrow;
  } catch (_) {
    throw _malformed;
  }
}

/// Объект с недопустимым именем не показывается, как и в списке папки.
List<String>? _path(Object? value) {
  final path = List<String>.unmodifiable((value! as List).cast<String>());
  if (path.isEmpty) throw _malformed;
  return path.every(isSafeName) ? path : null;
}
