import 'package:material_ui/material_ui.dart';

import 'brand.dart';
import 'core.dart';
import 'upload.dart';

String formatSize(int? bytes) {
  if (bytes == null) return '—';
  if (bytes < 1024) return '$bytes Б';
  const kb = 1024, mb = kb * 1024, gb = mb * 1024;
  final (value, unit) = switch (bytes) {
    < mb => (bytes / kb, 'КБ'),
    < gb => (bytes / mb, 'МБ'),
    _ => (bytes / gb, 'ГБ'),
  };
  return '${value.toStringAsFixed(1).replaceAll('.', ',')} $unit';
}

String _title(List<String> path) => path.isEmpty ? 'Все файлы' : path.join(' / ');

/// Один вопрос на всю загрузку. null — ничего не загружать.
Future<OnExisting?> askExisting(BuildContext context, List<List<String>> paths) =>
    showDialog<OnExisting>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(paths.length == 1
            ? 'Такой файл уже есть'
            : 'Такие файлы уже есть: ${paths.length}'),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final path in paths.take(5))
                Text('• ${_title(path)}', maxLines: 2, overflow: TextOverflow.ellipsis),
              if (paths.length > 5) Text('и ещё ${paths.length - 5}'),
              const SizedBox(height: 12),
              const Text('Новая версия заменит нынешнюю, а прежняя останется в '
                  'истории. Выбор относится ко всем этим файлам.'),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('existing-cancel'),
            onPressed: () => Navigator.pop(context),
            child: const Text('Отменить'),
          ),
          OutlinedButton(
            key: const ValueKey('existing-replace'),
            onPressed: () => Navigator.pop(context, OnExisting.replace),
            child: const Text('Загрузить новыми версиями'),
          ),
          FilledButton(
            key: const ValueKey('existing-skip'),
            autofocus: true,
            onPressed: () => Navigator.pop(context, OnExisting.skip),
            child: const Text('Пропустить'),
          ),
        ],
      ),
    );

/// Спрашивает перед выходом, пока файлы передаются.
Future<bool> askLeave(BuildContext context, String action) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Файлы ещё передаются'),
        content: const SizedBox(
          width: 420,
          child: Text('Текущий файл не сохранится, следующие не начнутся. Уже '
              'переданные останутся. Загрузку можно закончить позже: перетащите те '
              'же файлы ещё раз и выберите «Пропустить».'),
        ),
        actions: [
          TextButton(
            key: const ValueKey('leave'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
          FilledButton(
            key: const ValueKey('stay'),
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Продолжить передачу'),
          ),
        ],
      ),
    ) ??
    false;

/// Ход загрузки, а после неё итог.
class UploadPanel extends StatelessWidget {
  const UploadPanel({super.key, required this.job, required this.onRetry, required this.onClose});

  final UploadJob job;
  final VoidCallback? onRetry;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    child: Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: Brand.line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: job.phase == UploadPhase.done ? _summary(context) : _progress(),
    ),
  );

  Widget _progress() {
    final sending = job.phase == UploadPhase.sending;
    final text = switch (job.phase) {
      UploadPhase.reading => 'Читаем список файлов… Найдено: ${job.found}',
      UploadPhase.asking => 'Ждём вашего ответа…',
      _ => 'Загружаем: ${job.doneFiles} из ${job.files} файлов, '
          '${formatSize(job.doneBytes)} из ${formatSize(job.bytes)}',
    };
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(text, key: const ValueKey('upload-progress')),
              const SizedBox(height: 6),
              // Пока человек выбирает, индикатор не крутится.
              if (job.phase != UploadPhase.asking)
                LinearProgressIndicator(
                  minHeight: 3,
                  value: sending && job.bytes > 0
                      ? (job.doneBytes / job.bytes).clamp(0, 1).toDouble()
                      : null,
                ),
              const SizedBox(height: 6),
              Text(
                job.cancelled
                    ? 'Останавливаем…'
                    : job.waiting
                    ? 'Ждём, пока система отдаст файл «${job.current}». Возможно, '
                          'она скачивает его из облака.'
                    : job.current,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Brand.muted, fontSize: 13),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        TextButton(
          key: const ValueKey('upload-cancel'),
          onPressed: job.cancelled ? null : job.cancel,
          child: const Text('Отменить'),
        ),
      ],
    );
  }

  Widget _summary(BuildContext context) {
    final stopped = job.stopped;
    final bad = stopped != null || job.issues.isNotEmpty;
    final facts = [
      if (stopped != null) 'Загрузка остановлена. ${stopped.message}',
      if (job.cancelled) 'Загрузка отменена.',
      'Загружено файлов: ${job.uploaded}.',
      if (job.folders > 0) 'Создано папок: ${job.folders}.',
      if (job.skipped > 0) 'Уже были на сервере, пропущены: ${job.skipped}.',
      if (job.service > 0) 'Служебных файлов пропущено: ${job.service}.',
      if (job.issues.isNotEmpty) 'Не загружено файлов и папок: ${job.issues.length}.',
      if (job.pendingFiles > 0) 'Осталось загрузить: ${job.pendingFiles}.',
    ];
    final color = bad ? Brand.danger : Brand.pine;
    final retry = onRetry != null && job.unfinished.isNotEmpty;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Icon(bad ? Icons.error_outline : Icons.check_circle_outline,
            color: color, size: 20),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Semantics(
                  liveRegion: true,
                  child: Text(facts.join(' '),
                    key: const ValueKey('upload-summary'),
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: color, height: 1.35)),
                ),
              ),
              if (retry || job.issues.isNotEmpty)
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (retry)
                      OutlinedButton(
                        key: const ValueKey('upload-retry'),
                        onPressed: onRetry,
                        child: Text(job.pending.isEmpty ? 'Повторить неудачные' : 'Продолжить'),
                      ),
                    if (job.issues.isNotEmpty)
                      TextButton(
                        key: const ValueKey('upload-details'),
                        onPressed: () => showDialog<void>(
                          context: context,
                          builder: (_) => _IssuesDialog(job.issues),
                        ),
                        child: const Text('Подробнее'),
                      ),
                  ],
                ),
            ],
          ),
        ),
        IconButton(
          onPressed: onClose,
          tooltip: 'Скрыть итог',
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.close, size: 18, color: color),
        ),
      ],
    );
  }
}

class _IssuesDialog extends StatelessWidget {
  const _IssuesDialog(this.issues);

  final List<UploadIssue> issues;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Не загружено: ${issues.length}'),
    content: SizedBox(
      width: 640,
      height: 420,
      child: SelectionArea(
        child: ListView.builder(
          itemCount: issues.length,
          itemBuilder: (_, index) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_title(issues[index].path),
                  style: const TextStyle(fontWeight: FontWeight.w600)),
                Text(issues[index].message, style: const TextStyle(color: Brand.danger)),
              ],
            ),
          ),
        ),
      ),
    ),
    actions: [
      FilledButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Закрыть'),
      ),
    ],
  );
}

/// Текст для экрана входа, если доступ отозвали во время загрузки.
String revokedDetail(UploadJob job) => job.stopped?.kind != CloudErrorKind.unauthorized
    ? ''
    : 'Загрузка остановлена, загружено файлов: ${job.uploaded}. ';
