import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:localsend_app/model/persistence/send_history_entry.dart';
import 'package:localsend_app/provider/send_history_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_app/util/native/windows_file_tools.dart';
import 'package:localsend_app/widget/dialogs/history_clear_dialog.dart';
import 'package:localsend_app/widget/responsive_list_view.dart';
import 'package:localsend_isolates/util/file_size_helper.dart';
import 'package:open_file/open_file.dart';
import 'package:refena_flutter/refena_flutter.dart';

enum _DateFilter { all, today, yesterday, lastSeven, lastThirty, single, custom }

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
      _DateFilter.single || _DateFilter.custom => (_custom?.start, _custom == null ? null : _shift(_custom!.end, 1)),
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
    if (value == _DateFilter.single) {
      final today = _day(DateTime.now());
      final picked = await showDatePicker(
        context: context, firstDate: DateTime(1970), lastDate: _shift(today, 365),
        initialDate: _custom?.start ?? today,
      );
      if (picked == null || !mounted) return;
      _custom = DateTimeRange(start: picked, end: picked);
    } else if (value == _DateFilter.custom) {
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

  void _notify(String ar, String en) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_tr(ar, en))));
  }

  Future<String?> _linkFile(SendHistoryEntry entry) async {
    final picked = await fs.openFile(confirmButtonText: _tr('ربط الملف بالسجل', 'Link file'));
    if (picked == null || !mounted) return null;
    final expectedName = entry.fileName.replaceAll('\\', '/').split('/').last;
    final actualSize = await picked.length();
    if (!mounted) return null;
    if (picked.name.toLowerCase() != expectedName.toLowerCase() || actualSize != entry.fileSize) {
      _notify('اسم الملف أو حجمه لا يطابق السجل. اختر الملف الأصلي.', 'The file name or size does not match. Choose the original file.');
      return null;
    }
    await _service.linkSourcePath(entry.id, picked.path);
    if (mounted) _notify('تم ربط مكان الملف بالسجل.', 'File location linked to history.');
    return picked.path;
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
    try {
      if (action == 'link') {
        await _linkFile(entry);
        return;
      }
      var path = entry.sourcePath;
      if (path == null || path.isEmpty) {
        // Old history entries contain no original path; never guess or scan the disk.
        path = await _linkFile(entry);
        if (path == null || !mounted) return;
      }
      if (action == 'path') {
        await Clipboard.setData(ClipboardData(text: path));
        return;
      }
      var file = File(path);
      if (!await file.exists()) {
        if (!mounted) return;
        final locate = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(_tr('الملف غير موجود في مساره', 'File no longer at its original path')),
            content: Text(_tr('هل تريد تحديد موقع الملف الجديد؟', 'Would you like to locate the file again?')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(_tr('إلغاء', 'Cancel'))),
              TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(_tr('تحديد الملف', 'Locate file'))),
            ],
          ),
        );
        if (locate != true || !mounted) return;
        path = await _linkFile(entry);
        if (path == null || !mounted) return;
        file = File(path);
      }
      if (!mounted) return;
      if (action == 'open') {
        final result = await OpenFile.open(path);
        if (result.type != ResultType.done) {
          _notify('تعذر فتح الملف: ' + result.message.toString(), 'Unable to open file: ' + result.message.toString());
        }
      } else if (action == 'folder' && Platform.isWindows) {
        final selected = await revealWindowsFile(file.absolute.path);
        if (!selected) {
          _notify('تم فتح المجلد الأصلي، لكن تعذر تحديد الملف تلقائياً.', 'Original folder opened; automatic file selection was unavailable.');
        }
      } else if (action == 'resend') {
        // Add to the normal selection rather than silently sending to a device.
        await context.redux(selectedSendingFilesProvider).dispatchAsync(
          AddFilesAction(files: [file], converter: CrossFileConverters.convertFile),
        );
        if (mounted) Navigator.of(context).pop();
      }
    } catch (error) {
      if (!mounted) return;
      final details = 'Action: ' + action + '\nFile: ' + entry.fileName +
          '\nSaved path: ' + (entry.sourcePath ?? '(none)') + '\nError: ' + error.toString();
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(_tr('تعذر تنفيذ عملية الملف', 'File action failed')),
          content: SingleChildScrollView(child: SelectableText(details)),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: details));
                if (dialogContext.mounted) Navigator.pop(dialogContext);
              },
              child: Text(_tr('نسخ تفاصيل الخطأ', 'Copy error details')),
            ),
            TextButton(onPressed: () => Navigator.pop(dialogContext),
                child: Text(_tr('إغلاق', 'Close'))),
          ],
        ),
      );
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
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final (filter, ar, en) in [
                (_DateFilter.all, 'الكل', 'All'),
                (_DateFilter.today, 'اليوم', 'Today'),
                (_DateFilter.yesterday, 'أمس', 'Yesterday'),
                (_DateFilter.lastSeven, 'آخر 7 أيام', 'Last 7 days'),
                (_DateFilter.lastThirty, 'آخر 30 يوماً', 'Last 30 days'),
              ])
                ChoiceChip(
                  label: Text(_tr(ar, en)),
                  selected: _filter == filter,
                  onSelected: (_) => _setFilter(filter),
                ),
              FilterChip(
                avatar: const Icon(Icons.calendar_today_outlined, size: 16),
                label: Text(_tr('اختر تاريخاً', 'Pick a date')),
                selected: _filter == _DateFilter.single,
                onSelected: (_) => _setFilter(_DateFilter.single),
              ),
              FilterChip(
                avatar: const Icon(Icons.date_range_outlined, size: 16),
                label: Text(_tr('من تاريخ – إلى تاريخ', 'Date range')),
                selected: _filter == _DateFilter.custom,
                onSelected: (_) => _setFilter(_DateFilter.custom),
              ),
            ],
          ),
          if ((_filter == _DateFilter.custom || _filter == _DateFilter.single) && _custom != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_filter == _DateFilter.single
                  ? DateFormat.yMd().format(_custom!.start)
                  : DateFormat.yMd().format(_custom!.start) + ' – ' + DateFormat.yMd().format(_custom!.end)),
            ),
          Row(
            children: [
              Text(_tr('حفظ السجل:', 'Keep history:')),
              const SizedBox(width: 8),
              DropdownButton<int>(
                value: _service.retentionDays, onChanged: _setRetention,
                items: [
                  DropdownMenuItem(value: 30, child: Text(_tr('30 يوماً', '30 days'))),
                  DropdownMenuItem(value: 90, child: Text(_tr('90 يوماً', '90 days'))),
                  DropdownMenuItem(value: 0, child: Text(_tr('دائماً', 'Forever'))),
                ],
              ),
              const Spacer(),
              Text(_tr('عرض ', 'Showing ') + _entries.length.toString()),
            ],
          ),
          const Divider(),
        ],
      ),
    );
  }

  Widget _tile(SendHistoryEntry entry) {
    final status = entry.succeeded ? _tr('تم الإرسال', 'Sent') : _tr('فشل الإرسال', 'Failed');
    final linked = entry.sourcePath != null && entry.sourcePath!.isNotEmpty;
    return Card(
      key: ValueKey(entry.id),
      margin: const EdgeInsets.symmetric(horizontal: 15, vertical: 4),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 4, 10, 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(entry.succeeded ? Icons.check_circle_outline : Icons.error_outline,
                color: entry.succeeded ? Colors.green : Theme.of(context).colorScheme.error),
              title: Tooltip(message: entry.fileName,
                child: Text(entry.fileName, maxLines: 1, overflow: TextOverflow.ellipsis)),
              subtitle: Text(DateFormat.Hm().format(entry.timestamp.toLocal()) + ' · ' +
                  entry.fileSize.asReadableFileSize + '\n' + entry.receiverAlias + ' · ' + status,
                  maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: PopupMenuButton<String>(
                tooltip: _tr('خيارات', 'Options'),
                onSelected: (action) => _fileAction(action, entry),
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'copy', child: Text(_tr('نسخ اسم الملف', 'Copy file name'))),
                  if (linked) PopupMenuItem(value: 'path', child: Text(_tr('نسخ المسار', 'Copy path'))),
                  PopupMenuItem(value: 'link', child: Text(_tr('تحديد مكان الملف', 'Locate file'))),
                  PopupMenuItem(value: 'delete', child: Text(_tr('حذف من السجل', 'Remove from history'))),
                ],
              ),
            ),
            if (linked)
              Tooltip(
                message: entry.sourcePath!,
                child: Text(entry.sourcePath!, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall),
              ),
            if (!linked)
              Text(_tr('مسار الملف غير محفوظ — حدد مكانه مرة واحدة.', 'File path not saved — locate it once.'),
                  style: Theme.of(context).textTheme.bodySmall),
            Wrap(
              spacing: 4,
              runSpacing: 2,
              children: [
                if (!linked)
                  TextButton.icon(onPressed: () => _fileAction('link', entry),
                    icon: const Icon(Icons.add_link, size: 18),
                    label: Text(_tr('تحديد مكان الملف', 'Locate file'))),
                if (Platform.isWindows)
                  TextButton.icon(onPressed: () => _fileAction('folder', entry),
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: Text(_tr('مكان الملف', 'Show in folder'))),
                TextButton.icon(onPressed: () => _fileAction('open', entry),
                  icon: const Icon(Icons.open_in_new, size: 18),
                  label: Text(_tr('فتح الملف', 'Open file'))),
                TextButton.icon(onPressed: () => _fileAction('resend', entry),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(_tr('إعادة إرسال', 'Send again'))),
              ],
            ),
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
        title: Text(_tr('سجل الإرسال', 'Send history') + ' · 1.0.4'),
        actions: [
          IconButton(tooltip: _tr('تحديث', 'Refresh'), icon: const Icon(Icons.refresh),
            onPressed: () => _load(reset: true)),
          IconButton(tooltip: _tr('حذف السجل', 'Clear history'), icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: _clear),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            children: [
              _controls(),
              Expanded(child: ResponsiveListView.builder(
        maxWidth: 780,
        controller: _scroll,
        padding: const EdgeInsets.symmetric(vertical: 4),
        tabletPadding: const EdgeInsets.symmetric(vertical: 4),
        itemCount: rows.length + 1,
        itemBuilder: (context, index) {
          if (index == rows.length) {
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
          final row = rows[index];
          if (row is DateTime) {
            return ListTile(
              key: ValueKey(row),
              leading: const Icon(Icons.calendar_today_outlined),
              title: Text(_dateLabel(row), style: Theme.of(context).textTheme.titleSmall),
              subtitle: row == _day(DateTime.now()) || row == _shift(_day(DateTime.now()), -1)
                  ? Text(DateFormat.yMd().format(row)) : null,
              trailing: Icon(_collapsed.contains(row) ? Icons.expand_more : Icons.expand_less),
              onTap: () => setState(() {
                if (!_collapsed.add(row)) _collapsed.remove(row);
              }),
            );
          }
          return _tile(row as SendHistoryEntry);
        },
      )),
            ],
          ),
        ),
      ),
    );
  }
}
