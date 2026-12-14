import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/windows_file_tools.dart';

void main() {
  test('working original reader is used even if the new native reader is unavailable', () async {
    var fallbackCalls = 0;
    final paths = await readClipboardPathsWithFallback(
      primary: () async => ['original.pdf'],
      secondary: () async { fallbackCalls++; throw StateError('unavailable'); },
      onError: (_, _) {},
    );
    expect(paths, ['original.pdf']);
    expect(fallbackCalls, 0);
  });

  test('clipboard reader failures fall back without blocking paste', () async {
    var errors = 0;
    final paths = await readClipboardPathsWithFallback(
      primary: () async => throw StateError('plugin busy'),
      secondary: () async => ['original.tif'],
      onError: (_, _) { errors++; },
    );
    expect(paths, ['original.tif']);
    expect(errors, 1);
    expect(await readClipboardPathsWithFallback(
      primary: () async => [],
      secondary: () async => throw StateError('native channel missing'),
      onError: (_, _) {},
    ), isEmpty);
  });

  test('recognizes copied Windows file paths without altering Arabic or spaces', () {
    expect(parseWindowsClipboardPaths(r'"D:\تصاميم العملاء\يافطة 01.pdf"'),
        [r'D:\تصاميم العملاء\يافطة 01.pdf']);
    expect(parseWindowsClipboardPaths(r'"C:\Job A\one.pdf"' + '\r\n' + r'"\\server\share\ملف.tif"'),
        [r'C:\Job A\one.pdf', r'\\server\share\ملف.tif']);
    expect(parseWindowsClipboardPaths(r'D:\تصميم.pdf'), [r'D:\تصميم.pdf']);
    expect(parseWindowsClipboardPaths('ordinary text'), isEmpty);
    expect(parseWindowsClipboardPaths(r'folder\file.pdf'), isEmpty);
    expect(parseWindowsClipboardPaths(r'D:\file.pdf' + '\nordinary text'), isEmpty);
  });
}
