import 'package:flutter/services.dart';

/// Что происходит с файлами, которые тащат над окном. Координаты логические,
/// от левого верхнего угла содержимого окна.
sealed class FileDrag {
  const FileDrag();
}

class DragHover extends FileDrag {
  const DragHover(this.position);

  final Offset position;
}

class DragLeave extends FileDrag {
  const DragLeave();
}

class DragDrop extends FileDrag {
  const DragDrop(this.position, this.paths);

  final Offset position;
  final List<String> paths;
}

/// Система передаёт только пути. Читает и пишет файлы сам клиент.
abstract interface class FilesBridge {
  /// Пустой список, если выбор отменён.
  Future<List<String>> pick();

  /// Путь для нового файла или null, если сохранение отменено.
  Future<String?> saveAs(String name);

  /// С null окно не принимает перетаскивание, и система сразу это показывает.
  void listen(void Function(FileDrag)? handler);
}

/// Системные диалоги и перетаскивание через канал приложения.
class NativeFilesBridge implements FilesBridge {
  const NativeFilesBridge();

  static const _channel = MethodChannel('perimetr/files');

  @override
  Future<List<String>> pick() async =>
      await _channel.invokeListMethod<String>('pick') ?? const [];

  @override
  Future<String?> saveAs(String name) =>
      _channel.invokeMethod<String>('saveAs', name);

  @override
  void listen(void Function(FileDrag)? handler) {
    _channel.setMethodCallHandler(handler == null
        ? null
        : (call) async {
            final event = _parse(call);
            if (event != null) handler(event);
          });
    _channel.invokeMethod<void>('accept', handler != null).ignore();
  }

  static FileDrag? _parse(MethodCall call) {
    if (call.method == 'dragLeave') return const DragLeave();
    if (call.arguments case {'x': final double x, 'y': final double y}) {
      final position = Offset(x, y);
      if (call.method == 'dragOver') return DragHover(position);
      if (call.arguments case {'paths': final List<Object?> paths}
          when call.method == 'drop') {
        return DragDrop(position, paths.whereType<String>().toList());
      }
    }
    return null;
  }
}
