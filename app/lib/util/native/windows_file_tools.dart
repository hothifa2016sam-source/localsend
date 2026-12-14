import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const _windowsFileTools = MethodChannel('org.localsend.localsend_app/windows_file_tools');

Future<List<String>> readWindowsClipboardFilePaths() async {
  // Retry a transient clipboard lock without blocking the Flutter UI.
  for (var attempt = 0; ; attempt++) {
    try {
      return await _windowsFileTools.invokeListMethod<String>('clipboardFilePaths') ?? const [];
    } on PlatformException catch (e) {
      if (e.code != 'clipboard_busy' || attempt >= 3) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }
}

Future<void> revealWindowsFile(String path) =>
    _windowsFileTools.invokeMethod<void>('revealFile', path);

// Explorer's Copy as path may provide one quoted absolute path per line.
// Ordinary clipboard text remains text. Existence is checked by the caller.
List<String> parseWindowsClipboardPaths(String text) {
  final paths = <String>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    var value = line.trim();
    if (value.isEmpty) continue;
    if (value.startsWith('"') && value.endsWith('"') && value.length > 2) {
      value = value.substring(1, value.length - 1);
    }
    if (!p.windows.isAbsolute(value) || value.contains('"') || value.contains('\u0000')) {
      return const [];
    }
    paths.add(value);
  }
  return paths;
}
