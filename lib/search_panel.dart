import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'search.dart';

/// Поиск по всему облаку: имена и текст документов. Ищет, пока человек пишет.
class SearchPanel extends StatefulWidget {
  const SearchPanel({
    super.key,
    required this.query,
    required this.search,
    required this.onOpen,
    required this.onFolder,
    required this.onHere,
    required this.onRevoked,
    required this.onUnknown,
  });

  final String query;
  final Future<SearchResults> Function(String query, int page) search;

  /// Открыть найденное. Для файла это его папка и сам файл.
  final void Function(SearchHit hit) onOpen;
  final void Function(List<String> folder) onFolder;

  /// Искать только среди имён открытой папки.
  final VoidCallback onHere;
  final VoidCallback onRevoked;

  /// Сервер старше программы и такого поиска не умеет.
  final VoidCallback onUnknown;

  @override
  State<SearchPanel> createState() => _SearchPanelState();
}

class _SearchPanelState extends State<SearchPanel> {
  static const _pause = Duration(milliseconds: 350);

  Timer? _timer;
  int _generation = 0;
  SearchResults? _results;
  String? _error;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _timer = Timer(_pause, _start);
  }

  @override
  void didUpdateWidget(SearchPanel old) {
    super.didUpdateWidget(old);
    if (old.query == widget.query) return;
    // Прежний список остаётся на месте, пока не придёт новый.
    _generation++;
    _busy = true;
    _timer?.cancel();
    _timer = Timer(_pause, _start);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _start() => _load(1);

  Future<void> _load(int page) async {
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final found = await widget.search(widget.query, page);
      if (!mounted || generation != _generation) return;
      setState(() {
        _busy = false;
        _results = page == 1 ? found : _results!.followedBy(found);
      });
    } on CloudException catch (error) {
      if (!mounted) return;
      if (error.kind == CloudErrorKind.unauthorized) return widget.onRevoked();
      if (generation != _generation) return;
      if (error.kind == CloudErrorKind.notFound) return widget.onUnknown();
      setState(() {
        _busy = false;
        _error = error.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              switch (_results) {
                _ when _error != null => '',
                null => 'Ищем…',
                SearchResults(:final total) => 'Найдено во всём облаке: $total',
              },
              key: const ValueKey('search-count'),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          TextButton(
            key: const ValueKey('search-here'),
            onPressed: widget.onHere,
            child: const Text('Только в этой папке'),
          ),
        ],
      ),
      if (_results case SearchResults(:final waiting) when waiting > 0 && _error == null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            'Сервер ещё читает документы: $waiting. Пока они находятся только по имени.',
            style: const TextStyle(color: Brand.muted, fontSize: 13),
          ),
        ),
      SizedBox(
        height: 3,
        child: _busy ? const LinearProgressIndicator(minHeight: 3) : null,
      ),
      const SizedBox(height: 6),
      Expanded(child: _list()),
    ],
  );

  Widget _list() {
    if (_error case final error?) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(error, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton(
              key: const ValueKey('search-retry'),
              onPressed: _start,
              child: const Text('Повторить'),
            ),
          ],
        ),
      );
    }
    final results = _results;
    if (results == null) return const SizedBox.shrink();
    if (results.items.isEmpty) {
      return _busy
          ? const SizedBox.shrink()
          : const Center(child: Text('Ничего не найдено'));
    }
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: ListView.separated(
        itemCount: results.items.length + (results.more ? 1 : 0),
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (_, index) => index == results.items.length
            ? TextButton(
                key: const ValueKey('search-more'),
                onPressed: _busy ? null : () => _load(results.page + 1),
                child: const Text('Показать ещё'),
              )
            : _HitRow(
                hit: results.items[index],
                onOpen: () => widget.onOpen(results.items[index]),
                onFolder: () => widget.onFolder(results.items[index].folder),
              ),
      ),
    );
  }
}

class _HitRow extends StatelessWidget {
  const _HitRow({required this.hit, required this.onOpen, required this.onFolder});

  final SearchHit hit;
  final VoidCallback onOpen;
  final VoidCallback onFolder;

  @override
  Widget build(BuildContext context) {
    const muted = TextStyle(color: Brand.muted, fontSize: 13);
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              hit.isFolder ? Icons.folder : Icons.description_outlined,
              color: hit.isFolder ? Brand.coral : Brand.pine,
              size: 24,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    hit.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                  ),
                  if (hit.folder.isNotEmpty)
                    InkWell(
                      onTap: onFolder,
                      child: Text(
                        hit.folder.join(' / '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                  if (hit.snippet.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text.rich(
                        TextSpan(
                          children: [
                            for (final (text, found) in hit.snippet)
                              TextSpan(
                                text: text,
                                style: found
                                    ? TextStyle(
                                        fontWeight: FontWeight.w700,
                                        backgroundColor: Brand.mint.withValues(alpha: .45),
                                      )
                                    : null,
                              ),
                          ],
                        ),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13, height: 1.35),
                      ),
                    ),
                  if (hit.state case final state?) Text(state, style: muted),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
