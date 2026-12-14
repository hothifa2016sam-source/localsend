import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:localsend_app/model/persistence/send_history_entry.dart';
import 'package:localsend_app/provider/send_history_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/widget/dialogs/history_clear_dialog.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:open_file/open_file.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _DateFilter { all, today, yesterday, lastSeven, lastThirty, custom }

class SendHistoryPage extends StatefulWidget {
  const SendHistoryPage({super.key});

  @override
  State<SendHistoryPage> createState() => _SendHistoryPageState();
}

class _SendHistoryPageState extends State<SendHistoryPage> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _entries = <SendHistoryEntry>[];
  final _collapsed = <DateTime>{};
  late final SendHistoryService _service;
  Timer? _debounce;
  _DateFilter _filter = _DateFilter.all;
  DateTimeRange? _custom;
  bool _loading = true;
  bool _hasMore = false;
  Object? _error;
  int _generation = 0;

  bool get _ar => Localizations.localeOf(context).languageCode == 'ar';
  String _tr(String ar, String en) => _ar ? ar : en;

  @override
  void initState() {
    super.initState();
    _service = context.read(sendHistoryProvider);
    _service.revision.addListener(_changed);
    _search.addListener(_searchChanged);
    _scroll.addListener(_scrolled);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load(reset: true));
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _service.revision.removeListener(_changed);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) unawaited(_load(reset: true));
  }

  void _searchChanged() {
    // Ignore stale responses immediately, even before the debounce expires.
    _generation++;
    _debounce?.cancel();
    setState(() {
      _loading = true;
      _hasMore = false;
      _entries.clear();
      _error = null;
    });
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) unawaited(_load(reset: true));
    });
  }

  void _scrolled() {
    if (_scroll.hasClients && _scroll.position.extentAfter < 350 &&
        !_loading && _hasMore && _error == null) {
      unawaited(_load());
    }
  }

  DateTime _day(DateTime value) {
    final local = value.toLocal();
    return DateTime(local.year, local.month, local.day);
  }

  DateTime _shift(DateTime date, int days) => DateTime(date.year, date.month, date.day + days);

  (DateTime?, DateTime?) _bounds() {
    final today = _day(DateTime.now());
    final tomorrow = _shift(today, 1);
    return switch (_filter) {
      _DateFilter.all => (null, null),
      _DateFilter.today => (today, tomorrow),
      _DateFilter.yesterday => (_shift(today, -1), today),
      _DateFilter.lastSeven => (_shift(today, -6), tomorrow),
      _DateFilter.lastThirty => (_shift(today, -29), tomorrow),
      _DateFilter.custom => (_custom?.start, _custom == null ? null : _shift(_custom!.end, 1)),
    };
  }

  Future<void> _load({bool reset = false}) async {
    if (!mounted || (!reset && (_loading || !_hasMore))) return;
    final generation = ++_generation;
    final bounds = _bounds();
    final cursor = reset || _entries.isEmpty ? null : _entries.last;
    setState(() {
      _loading = true;
      _error = null;
      if (reset) {
        _entries.clear();
        _collapsed.clear();
        _hasMore = false;
      }
    });
    try {
      final page = await _service.query(search: _search.text, start: bounds.$1,
          endExclusive: bounds.$2, after: cursor);
      if (!mounted || generation != _generation) return;
      setState(() {
        _entries.addAll(page.entries);
        _hasMore = page.hasMore;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  Future<void> _setFilter(_DateFilter? value) async {
    if (value == null) return;
    if (value == _DateFilter.custom) {
      final today = _day(DateTime.now());
      final picked = await showDateRangePicker(
        context: context, firstDate: DateTime(1970), lastDate: _shift(today, 365),
        initialDateRange: _custom ?? DateTimeRange(start: today, end: today),
      );
      if (picked == null || !mounted) return;
      _custom = picked;
    }
    if (!mounted) return;
    _debounce?.cancel();
    setState(() => _filter = value);
    await _load(reset: true);
  }

  Future<void> _mutate(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(_tr('تعذر تنفيذ العملية. حاول مجدداً.', 'Operation failed. Please try again.')),
        ));
      }
    }
  }

  Future<void> _setRetention(int? value) async {
    final old = _service.retentionDays;
    if (value == null || value == old) return;
    if (value != 0 && (old == 0 || value < old)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(_tr('تغيير مدة الحفظ', 'Change retention')),
          content: Text(_tr('سيتم حذف السجلات الأقدم من $value يوماً نهائياً. هل تريد المتابعة؟',
              'Records older than $value days will be permanently removed. Continue?')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(_tr('إلغاء', 'Cancel'))),
            TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(_tr('متابعة', 'Continue'))),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    await _mutate(() => _service.setRetention(value));
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(context: context, builder: (_) => const HistoryClearDialog());
    if (mounted && confirmed == true) await _mutate(_service.clear);
  }

  String _dateLabel(DateTime day) {
    final today = _day(DateTime.now());
    if (day == today) return _tr('اليوم', 'Today');
    if (day == _shift(today, -1)) return _tr('أمس', 'Yesterday');
    return DateFormat.yMMMMd(_ar ? 'ar' : 'en').format(day);
  }

  Future<void> _fileAction(String action, SendHistoryEntry entry) async {
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: entry.fileName));
      return;
    }
    if (action == 'delete') {
      await _mutate(() => _service.removeEntry(entry.id));
      return;
    }
    final path = entry.sourcePath;
    if (path == null) return;
    if (action == 'path') {
      await Clipboard.setData(ClipboardData(text: path));
      return;
    }
    try {
      final file = File(path);
      if (!await file.exists()) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(_tr('الملف لم يعد موجوداً في مساره الأصلي.', 'The original file is no longer at this path.')),
        ));
        return;
      }
      if (!mounted) return;
      if (action == 'open') {
        await OpenFile.open(path);
      } else if (action == 'folder' && Platform.isWindows) {
        await Process.start('explorer.exe', [file.parent.path]);
      } else if (action == 'resend') {
        // Add to the normal selection rather than silently sending to a device.
        await context.redux(selectedSendingFilesProvider).dispatchAsync(
          AddFilesAction(files: [file], converter: CrossFileConverters.convertFile),
        );
        if (mounted) Navigator.of(context).pop();
      }
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_tr('تعذر فتح الملف أو إضافته للإرسال.', 'Could not open or select the file.')),
      ));
    }
  }

  Widget _controls() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _search,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: _tr('بحث باسم الملف أو الجهاز', 'Search file or device'),
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                tooltip: _tr('مسح البحث', 'Clear search'), onPressed: _search.clear,
                icon: const Icon(Icons.close),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DropdownButton<_DateFilter>(
                value: _filter, onChanged: _setFilter,
                items: [
                  DropdownMenuItem(value: _DateFilter.all, child: Text(_tr('كل التواريخ', 'All dates'))),
                  DropdownMenuItem(value: _DateFilter.today, child: Text(_tr('اليوم', 'Today'))),
                  DropdownMenuItem(value: _DateFilter.yesterday, child: Text(_tr('أمس', 'Yesterday'))),
                  DropdownMenuItem(value: _DateFilter.lastSeven, child: Text(_tr('آخر 7 أيام', 'Last 7 days'))),
                  DropdownMenuItem(value: _DateFilter.lastThirty, child: Text(_tr('آخر 30 يوماً', 'Last 30 days'))),
                  DropdownMenuItem(value: _DateFilter.custom, child: Text(_tr('تحديد تاريخ أو فترة', 'Custom date range'))),
                ],
              ),
              Text(_tr('حفظ السجل:', 'Keep history:')),
              DropdownButton<int>(
                value: _service.retentionDays, onChanged: _setRetention,
                items: [
                  DropdownMenuItem(value: 30, child: Text(_tr('30 يوماً', '30 days'))),
                  DropdownMenuItem(value: 90, child: Text(_tr('90 يوماً', '90 days'))),
                  DropdownMenuItem(value: 0, child: Text(_tr('دائماً', 'Forever'))),
                ],
              ),
            ],
          ),
          if (_filter == _DateFilter.custom && _custom != null)
            Text(DateFormat.yMd().format(_custom!.start) + ' – ' + DateFormat.yMd().format(_custom!.end)),
        ],
      ),
    );
  }

  Widget _tile(SendHistoryEntry entry) {
    final status = entry.succeeded ? _tr('تم الإرسال', 'Sent') : _tr('فشل الإرسال', 'Failed');
    return Card(
      key: ValueKey(entry.id),
      margin: const EdgeInsets.symmetric(horizontal: 15, vertical: 5),
      child: ListTile(
        leading: Icon(entry.succeeded ? Icons.check_circle_outline : Icons.error_outline,
          color: entry.succeeded ? Colors.green : Theme.of(context).colorScheme.error),
        title: Text(entry.fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(DateFormat.Hm().format(entry.timestamp.toLocal()) + ' · ' +
            entry.fileSize.asReadableFileSize + '\n' + entry.receiverAlias + ' · ' + status,
            maxLines: 2, overflow: TextOverflow.ellipsis),
        trailing: PopupMenuButton<String>(
          tooltip: _tr('خيارات', 'Options'),
          onSelected: (action) => _fileAction(action, entry),
          itemBuilder: (_) => [
            PopupMenuItem(value: 'copy', child: Text(_tr('نسخ اسم الملف', 'Copy file name'))),
            if (entry.sourcePath != null && entry.sourcePath!.isNotEmpty) ...[
              PopupMenuItem(value: 'path', child: Text(_tr('نسخ المسار', 'Copy path'))),
              PopupMenuItem(value: 'open', child: Text(_tr('فتح الملف', 'Open file'))),
              if (Platform.isWindows)
                PopupMenuItem(value: 'folder', child: Text(_tr('فتح المجلد', 'Open folder'))),
              PopupMenuItem(value: 'resend', child: Text(_tr('إعادة تحديده للإرسال', 'Select again to send'))),
            ],
            PopupMenuItem(value: 'delete', child: Text(_tr('حذف من السجل', 'Remove from history'))),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Only fetched pages are grouped; widgets are created lazily by the builder.
    final rows = <Object>[];
    DateTime? previous;
    for (final entry in _entries) {
      final day = _day(entry.timestamp);
      if (day != previous) {
        rows.add(day);
        previous = day;
      }
      if (!_collapsed.contains(day)) rows.add(entry);
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(_tr('سجل الإرسال', 'Send history')),
        actions: [
          IconButton(tooltip: _tr('تحديث', 'Refresh'), icon: const Icon(Icons.refresh),
            onPressed: () => _load(reset: true)),
          IconButton(tooltip: _tr('حذف السجل', 'Clear history'), icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: _clear),
        ],
      ),
      body: ResponsiveListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.symmetric(vertical: 12),
        itemCount: rows.length + 2,
        itemBuilder: (context, index) {
          if (index == 0) return _controls();
          if (index == rows.length + 1) {
            if (_loading) return const Padding(
              padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()));
            if (_error != null) return Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                Text(_tr('تعذر قراءة سجل الإرسال.', 'Unable to load send history.')),
                TextButton(onPressed: () => _load(reset: true), child: Text(_tr('إعادة المحاولة', 'Retry'))),
                TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: _error.toString())),
                  child: Text(_tr('نسخ تفاصيل الخطأ', 'Copy error details'))),
              ]),
            );
            if (_hasMore) return Center(child: TextButton(
              onPressed: () => _load(), child: Text(_tr('تحميل المزيد', 'Load more'))));
            if (_entries.isEmpty) return Padding(padding: const EdgeInsets.all(32),
              child: Center(child: Text(_tr('لا توجد ملفات مطابقة', 'No matching files'))));
            return const SizedBox(height: 12);
          }
          final row = rows[index - 1];
          if (row is DateTime) {
            return ListTile(
              key: ValueKey(row),
              leading: const Icon(Icons.calendar_today_outlined),
              title: Text(_dateLabel(row), style: Theme.of(context).textTheme.titleSmall),
              trailing: Icon(_collapsed.contains(row) ? Icons.expand_more : Icons.expand_less),
              onTap: () => setState(() {
                if (!_collapsed.add(row)) _collapsed.remove(row);
              }),
            );
          }
          return _tile(row as SendHistoryEntry);
        },
      ),
    );
  }
}
