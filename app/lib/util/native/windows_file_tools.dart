import 'dart:io';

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

/// The established pasteboard plugin remains the primary reader. The native
/// reader is optional, so an unavailable channel cannot break normal paste.
Future<List<String>> readClipboardPathsWithFallback({
  required Future<List<String>> Function() primary,
  required Future<List<String>> Function() secondary,
  required void Function(Object, StackTrace) onError,
}) async {
  for (final read in [primary, secondary]) {
    try {
      final paths = await read();
      if (paths.isNotEmpty) return paths;
    } catch (error, stack) {
      onError(error, stack);
    }
  }
  return const [];
}

/// Returns true if Explorer selected the file, false if the fallback only
/// opened the verified parent folder.
Future<bool> revealWindowsFile(String path) async {
  final absolute = p.windows.normalize(File(path).absolute.path);
  final folder = p.windows.dirname(absolute);
  if (!await File(absolute).exists()) {
    throw FileSystemException('Original file does not exist', absolute);
  }
  try {
    await _windowsFileTools.invokeMethod<void>('revealFile', absolute);
    return true;
  } catch (nativeError) {
    // Do not use /select, with a combined argument: quoting rules can cause
    // Explorer to silently open the wrong location. Open the verified folder
    // as a single argument, without a command shell.
    if (!await Directory(folder).exists()) {
      throw FileSystemException('Original folder does not exist', folder);
    }
    try {
      final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      await Process.start(p.windows.join(root, 'explorer.exe'), [folder],
          mode: ProcessStartMode.detached, runInShell: false);
      return false;
    } catch (fallbackError) {
      throw StateError('Windows Shell: $nativeError; Explorer fallback: $fallbackError');
    }
  }
}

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
