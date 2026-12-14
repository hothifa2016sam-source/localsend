import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/persistence/send_history_entry.dart';
import 'package:localsend_app/provider/send_history_provider.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('legacy import, keyset pagination, date and receiver search, durable clear', () async {
    final dir = await Directory.systemTemp.createTemp('localsend-history-test');
    addTearDown(() => dir.delete(recursive: true));
    final path = p.join(dir.path, 'history.sqlite3');
    final timestamp = DateTime.utc(2026, 12, 14, 9);
    final entries = List.generate(125, (i) => SendHistoryEntry(
      id: i.toString().padLeft(4, '0'), fileName: 'File $i.pdf',
      fileSize: 100, receiverAlias: i == 0 ? 'جهاز الطباعة' : 'Printer',
      timestamp: timestamp, succeeded: true,
    ));
    final legacy = entries.map((e) => jsonEncode(e.toJson())).toList();
    Future<Object?> operation(String action, Map<String, Object?> args) =>
      runSendHistoryDatabaseOperation(path, action, args);
    Future<SendHistoryResult> query({String search = '', String? receiver, int? start, int? end, SendHistoryEntry? after}) async =>
      (await operation('query', {
        'search': search.toLowerCase(), 'receiver': receiver, 'start': start, 'end': end,
        'cursorTime': after?.timestamp.microsecondsSinceEpoch, 'cursorId': after?.id, 'days': 0,
      })) as SendHistoryResult;

    // Reproduce the database schema from 1.0.5 before migration.
    final oldDb = sqlite3.open(path);
    oldDb.execute('CREATE TABLE outgoing_history (id TEXT PRIMARY KEY, file_name TEXT NOT NULL, file_size INTEGER NOT NULL, receiver TEXT NOT NULL, sent_at INTEGER NOT NULL, succeeded INTEGER NOT NULL, source_path TEXT, search_text TEXT NOT NULL)');
    oldDb.dispose();
    await operation('init', {'legacy': legacy, 'days': 0});
    final first = await query();
    final second = await query(after: first.entries.last);
    final third = await query(after: second.entries.last);
    expect(first.entries.length, 50);
    expect(second.entries.length, 50);
    expect(third.entries.length, 25);
    expect(first.hasMore, isTrue);
    expect(third.hasMore, isFalse);
    expect([...first.entries, ...second.entries, ...third.entries].map((e) => e.id).toSet().length, 125);
    expect((await query(search: 'جهاز')).entries.single.id, '0000');
    expect((await query(search: 'FILE 124')).entries.single.id, '0124');
    expect((await query(start: timestamp.microsecondsSinceEpoch)).entries.length, 50);
    expect((await query(end: timestamp.microsecondsSinceEpoch)).entries, isEmpty);
    await operation('link', {'id': '0000', 'path': 'C:/Old.pdf'});
    final linked = (await query(search: 'جهاز')).entries.single;
    expect(linked.sourcePath, 'C:/Old.pdf');
    expect(linked.fileName, 'File 0.pdf');
    expect(linked.receiverAlias, 'جهاز الطباعة');
    await operation('link', {'id': 'missing', 'path': 'C:/Missing.pdf'});
    expect((await query(search: 'Missing')).entries, isEmpty);
    expect((await operation('receivers', {'days': 0}) as List<String>).toSet(), {'Printer', 'جهاز الطباعة'});
    expect((await query(receiver: 'جهاز الطباعة')).entries.single.id, '0000');
    expect((await query(receiver: 'Printer', search: 'جهاز')).entries, isEmpty);
    expect(linked.receiverFingerprint, isNull);
    final group = List.generate(70, (i) => SendHistoryEntry(
      id: 'session_file'+i.toString(), fileName: 'Batch '+i.toString()+'.pdf',
      fileSize: 1, receiverAlias: 'Printer', timestamp: timestamp,
      succeeded: true, receiverFingerprint: 'verified-id',
    ));
    await operation('add', {'entries': group, 'days': 0});
    final batch = await operation('transfer', {
      'sessionId': 'session', 'start': timestamp.microsecondsSinceEpoch,
      'end': timestamp.add(const Duration(days: 1)).microsecondsSinceEpoch, 'days': 0,
    }) as List<SendHistoryEntry>;
    expect(batch.length, 70);
    expect(batch.every((e) => e.sessionId == 'session' && e.receiverFingerprint == 'verified-id'), isTrue);
    final newEntry = SendHistoryEntry(id: 'new', fileName: 'New.pdf', fileSize: 123,
      receiverAlias: 'Printer', timestamp: timestamp.add(const Duration(days: 1)),
      succeeded: true, sourcePath: 'C:/New.pdf', receiverFingerprint: 'verified-id');
    await operation('add', {'entries': [newEntry], 'days': 0});
    await operation('add', {'entries': [newEntry], 'days': 0});
    expect((await query()).entries.first.sourcePath, 'C:/New.pdf');
    expect((await query()).entries.first.receiverFingerprint, 'verified-id');
    expect((await query(search: 'New.pdf')).entries.length, 1);
    await operation('remove', {'id': 'new'});
    expect((await query(search: 'New.pdf')).entries, isEmpty);
    await operation('clear', {});
    await operation('init', {'legacy': legacy, 'days': 0});
    expect((await query()).entries, isEmpty, reason: 'Do not resurrect deleted legacy history');
  });
}
