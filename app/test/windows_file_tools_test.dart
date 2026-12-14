import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/windows_file_tools.dart';

void main() {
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
