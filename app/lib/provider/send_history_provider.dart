import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/model/persistence/send_history_entry.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:sqlite3/sqlite3.dart';

final sendHistoryProvider = Provider<SendHistoryService>((ref) {
  return SendHistoryService(ref.read(persistenceProvider));
});

const sendHistoryPageSize = 50;

class SendHistoryResult {
  final List<SendHistoryEntry> entries;
  final bool hasMore;
  const SendHistoryResult(this.entries, this.hasMore);
}

/// All database operations are serialized, and SQL/legacy decoding run off the
/// UI isolate. Only the requested page is returned to the UI.
class SendHistoryService {
  final PersistenceService _persistence;
  final revision = ValueNotifier<int>(0);
  Future<void> _tail = Future<void>.value();
  String? _path;

  SendHistoryService(this._persistence);

  int get retentionDays => _persistence.getSendHistoryRetentionDays();

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    return next;
  }

  Future<String> _database() async {
    if (_path != null) return _path!;
    final configured = _persistence.getSendHistoryDatabasePath();
    final path = configured ?? p.join((await getApplicationSupportDirectory()).path, 'send_history.sqlite3');
    await runSendHistoryDatabaseOperation(path, 'init', {'legacy': _persistence.getLegacySendHistoryRaw(), 'days': retentionDays});
    _path = path;
    return path;
  }

  Future<SendHistoryResult> query({
    String search = '',
    String? receiver,
    DateTime? start,
    DateTime? endExclusive,
    SendHistoryEntry? after,
  }) => _enqueue(() async {
    final result = await runSendHistoryDatabaseOperation(await _database(), 'query', {
      'search': search.trim().toLowerCase(),
      'receiver': receiver,
      'start': start?.microsecondsSinceEpoch,
      'end': endExclusive?.microsecondsSinceEpoch,
      'cursorTime': after?.timestamp.microsecondsSinceEpoch,
      'cursorId': after?.id,
      'days': retentionDays,
    });
    return result as SendHistoryResult;
  });

  Future<List<String>> receivers() => _enqueue(() async {
    return (await runSendHistoryDatabaseOperation(await _database(), 'receivers', {'days': retentionDays})) as List<String>;
  });

  Future<List<SendHistoryEntry>> transferEntries(String sessionId, DateTime start, DateTime end) => _enqueue(() async {
    return (await runSendHistoryDatabaseOperation(await _database(), 'transfer', {
      'sessionId': sessionId, 'start': start.microsecondsSinceEpoch, 'end': end.microsecondsSinceEpoch, 'days': retentionDays,
    })) as List<SendHistoryEntry>;
  });

  Future<void> addEntries(List<SendHistoryEntry> entries) => _enqueue(() async {
    if (entries.isEmpty) return;
    await runSendHistoryDatabaseOperation(await _database(), 'add', {'entries': entries, 'days': retentionDays});
    revision.value++;
  });

  Future<void> linkSourcePath(String id, String sourcePath) => _enqueue(() async {
    await runSendHistoryDatabaseOperation(await _database(), 'link', {'id': id, 'path': sourcePath});
    revision.value++;
  });

  Future<void> removeEntry(String id) => _enqueue(() async {
    await runSendHistoryDatabaseOperation(await _database(), 'remove', {'id': id});
    revision.value++;
  });

  Future<void> clear() => _enqueue(() async {
    await runSendHistoryDatabaseOperation(await _database(), 'clear', {});
    revision.value++;
  });

  Future<void> setRetention(int days) => _enqueue(() async {
    if (![0, 30, 90].contains(days)) return;
    final path = await _database();
    await _persistence.setSendHistoryRetentionDays(days);
    await runSendHistoryDatabaseOperation(path, 'prune', {'days': days});
    revision.value++;
  });
}

// Do not capture the service or plugin objects in the isolate closure.
Future<Object?> runSendHistoryDatabaseOperation(String path, String action, Map<String, Object?> args) =>
    Isolate.run(() => _executeSql(path, action, args));

void _transaction(Database db, void Function() work) {
  db.execute('BEGIN IMMEDIATE');
  try {
    work();
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

void _upsert(Database db, Iterable<SendHistoryEntry> entries) {
  final statement = db.prepare('''
    INSERT INTO outgoing_history(id, file_name, file_size, receiver, sent_at, succeeded, source_path, search_text, receiver_fingerprint)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET file_name=excluded.file_name,
      file_size=excluded.file_size, receiver=excluded.receiver,
      sent_at=excluded.sent_at, succeeded=excluded.succeeded,
      source_path=COALESCE(excluded.source_path, outgoing_history.source_path),
      search_text=excluded.search_text,
      receiver_fingerprint=COALESCE(excluded.receiver_fingerprint, outgoing_history.receiver_fingerprint)
  ''');
  try {
    for (final e in entries) {
      statement.execute([e.id, e.fileName, e.fileSize, e.receiverAlias,
        e.timestamp.microsecondsSinceEpoch, e.succeeded ? 1 : 0,
        e.sourcePath, (e.fileName + '\n' + e.receiverAlias).toLowerCase(), e.receiverFingerprint]);
    }
  } finally {
    statement.dispose();
  }
}

void _prune(Database db, int days) {
  if (days > 0) {
    db.execute('DELETE FROM outgoing_history WHERE sent_at < ?',
        [DateTime.now().toUtc().subtract(Duration(days: days)).microsecondsSinceEpoch]);
  }
}

SendHistoryEntry _entryFromRow(Row row) => SendHistoryEntry(
        id: row['id'] as String,
        fileName: row['file_name'] as String,
        fileSize: row['file_size'] as int,
        receiverAlias: row['receiver'] as String,
        timestamp: DateTime.fromMicrosecondsSinceEpoch(row['sent_at'] as int, isUtc: true),
        succeeded: row['succeeded'] == 1,
        sourcePath: row['source_path'] as String?,
        receiverFingerprint: row['receiver_fingerprint'] as String?,
      );

Object? _executeSql(String path, String action, Map<String, Object?> args) {
  Directory(p.dirname(path)).createSync(recursive: true);
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA busy_timeout=5000');
    if (action == 'init') {
      db.execute('PRAGMA journal_mode=WAL');
      _transaction(db, () {
        db.execute('''
          CREATE TABLE IF NOT EXISTS outgoing_history (
            id TEXT PRIMARY KEY, file_name TEXT NOT NULL, file_size INTEGER NOT NULL,
            receiver TEXT NOT NULL, sent_at INTEGER NOT NULL, succeeded INTEGER NOT NULL,
            source_path TEXT, search_text TEXT NOT NULL, receiver_fingerprint TEXT
          )
        ''');
        // Additive migration: preserve existing history and source paths.
        if (!db.select('PRAGMA table_info(outgoing_history)').any((row) => row['name'] == 'receiver_fingerprint')) {
          db.execute('ALTER TABLE outgoing_history ADD COLUMN receiver_fingerprint TEXT');
        }
        db.execute('CREATE INDEX IF NOT EXISTS outgoing_history_receiver_date ON outgoing_history(receiver, sent_at DESC, id DESC)');
        db.execute('CREATE INDEX IF NOT EXISTS outgoing_history_date ON outgoing_history(sent_at DESC, id DESC)');
        db.execute('CREATE TABLE IF NOT EXISTS history_meta (key TEXT PRIMARY KEY)');
        if (db.select("SELECT key FROM history_meta WHERE key='legacy_imported'").isEmpty) {
          final legacy = args['legacy'] as List<String>;
          _upsert(db, legacy.map((raw) => SendHistoryEntry.fromJson(jsonDecode(raw) as Map<String, dynamic>)));
          db.execute("INSERT INTO history_meta(key) VALUES ('legacy_imported')");
        }
        _prune(db, args['days'] as int);
      });
      return null;
    }
    if (action == 'receivers') {
      final days = args['days'] as int;
      final rows = days > 0
          ? db.select("SELECT DISTINCT receiver FROM outgoing_history WHERE receiver <> '' AND sent_at >= ? ORDER BY receiver COLLATE NOCASE",
              [DateTime.now().toUtc().subtract(Duration(days: days)).microsecondsSinceEpoch])
          : db.select("SELECT DISTINCT receiver FROM outgoing_history WHERE receiver <> '' ORDER BY receiver COLLATE NOCASE");
      return rows.map((row) => row['receiver'] as String).toList();
    }
    if (action == 'transfer') {
      final id = args['sessionId'] as String;
      final days = args['days'] as int;
      final start = args['start'] as int;
      final cutoff = days > 0 ? DateTime.now().toUtc().subtract(Duration(days: days)).microsecondsSinceEpoch : start;
      // IDs are session UUID + underscore + file UUID. The primary-key range
      // retrieves only the selected transfer, not the entire database.
      final rows = db.select(
        'SELECT * FROM outgoing_history WHERE (id = ? OR (id >= ? AND id < ?)) AND sent_at >= ? AND sent_at < ? ORDER BY sent_at DESC, id DESC',
        [id, id + '_', id + '`', start > cutoff ? start : cutoff, args['end']],
      );
      return rows.map(_entryFromRow).toList();
    }
    if (action == 'query') {
      final conditions = <String>[];
      final parameters = <Object?>[];
      final days = args['days'] as int;
      if (days > 0) {
        conditions.add('sent_at >= ?');
        parameters.add(DateTime.now().toUtc().subtract(Duration(days: days)).microsecondsSinceEpoch);
      }
      if (args['receiver'] != null) {
        conditions.add('receiver = ?');
        parameters.add(args['receiver']);
      }
      if (args['start'] != null) {
        conditions.add('sent_at >= ?');
        parameters.add(args['start']);
      }
      if (args['end'] != null) {
        conditions.add('sent_at < ?');
        parameters.add(args['end']);
      }
      if ((args['search'] as String).isNotEmpty) {
        conditions.add('instr(search_text, ?) > 0');
        parameters.add(args['search']);
      }
      if (args['cursorTime'] != null) {
        conditions.add('(sent_at < ? OR (sent_at = ? AND id < ?))');
        parameters.addAll([args['cursorTime'], args['cursorTime'], args['cursorId']]);
      }
      final where = conditions.isEmpty ? '' : ' WHERE ' + conditions.join(' AND ');
      final rows = db.select('SELECT * FROM outgoing_history' + where +
          ' ORDER BY sent_at DESC, id DESC LIMIT ?', [...parameters, sendHistoryPageSize + 1]);
      final entries = rows.take(sendHistoryPageSize).map(_entryFromRow).toList();
      return SendHistoryResult(entries, rows.length > sendHistoryPageSize);
    }
    _transaction(db, () {
      switch (action) {
        case 'add':
          _upsert(db, args['entries'] as List<SendHistoryEntry>);
          _prune(db, args['days'] as int);
          break;
        case 'link':
          db.execute('UPDATE outgoing_history SET source_path = ? WHERE id = ?', [args['path'], args['id']]);
          break;
        case 'remove':
          db.execute('DELETE FROM outgoing_history WHERE id = ?', [args['id']]);
          break;
        case 'clear':
          db.execute('DELETE FROM outgoing_history');
          break;
        case 'prune':
          _prune(db, args['days'] as int);
          break;
        default:
          throw ArgumentError.value(action);
      }
    });
    return null;
  } finally {
    db.dispose();
  }
}
