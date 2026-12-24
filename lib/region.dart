import 'package:flutter/material.dart';

import 'cast.dart';

// Keep edits and option lists for one checked device, even if the user
// scrolls the card out of view or visits the Bluetooth submenu.
class RegionDraft {
  String locale = 'it';
  String country = 'IT';
  String zone = 'Europe/Rome';
  int format = 2;
  bool expanded = false;
  bool manual = false;
  String? selectedTag;
  Future<List<RegionChoice>>? locales;
  Future<List<RegionChoice>>? countries;
  Future<List<RegionChoice>>? zones;

  RegionDraft(Json info) {
    final settings = info['settings'];
    if (settings is! Map) return;
    String read(String key) {
      final value = settings[key];
      return value is String ? value.trim() : '';
    }

    final tag = read('locale');
    final code = read('country_code').toUpperCase();
    if (tag.isNotEmpty) {
      locale = tag;
      country = RegionChoice(tag.replaceAll('_', '-'), '').country ?? country;
    }
    // A device can use an English locale while living in another country.
    if (RegExp(r'^[A-Z]{2}$').hasMatch(code)) country = code;
    if (read('timezone').isNotEmpty) zone = read('timezone');
    if (settings['time_format'].toString() == '1') format = 1;
  }

  void chooseLocale(RegionChoice choice) {
    selectedTag = choice.value;
    locale = choice.language;
    country = choice.country ?? country;
  }

  // A denied, malformed or missing list affects only its own field.
  static Future<List<RegionChoice>> _load(Future<List<RegionChoice>> request) async {
    try {
      return await request;
    } catch (_) {
      return const [];
    }
  }

  void expand(CastApi api) {
    expanded = !expanded;
    if (!expanded) return;
    locales ??= _load(api.supportedLocales());
    countries ??= locales!.then(RegionChoice.countries);
    zones ??= _load(api.supportedTimezones());
  }
}

enum _Field { language, country, zone }

class RegionEditor extends StatefulWidget {
  const RegionEditor({super.key, required this.api, required this.draft, required this.onApply});
  final CastApi api;
  final RegionDraft draft;
  final ValueChanged<RegionDraft> onApply;

  @override
  State<RegionEditor> createState() => _RegionEditorState();
}

class _RegionEditorState extends State<RegionEditor> {
  RegionDraft get draft => widget.draft;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Region & time', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 21)),
        subtitle: draft.expanded ? null : const Text('Language, country, time zone and clock format'),
        trailing: Icon(draft.expanded ? Icons.expand_less : Icons.expand_more, color: colors.primary),
        onTap: () => setState(() => draft.expand(widget.api)),
      ),
      if (draft.expanded) ...[
        Text('A language choice can fill in the country. You can change it separately.',
            style: TextStyle(color: colors.onSurfaceVariant, height: 1.4)),
        const SizedBox(height: 14),
        _choices(_Field.language),
        const SizedBox(height: 14),
        _choices(_Field.country),
        const SizedBox(height: 14),
        _choices(_Field.zone),
        const SizedBox(height: 14),
        DropdownButtonFormField<int>(
          key: const ValueKey('clock'),
          initialValue: draft.format,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Clock format'),
          items: const [
            DropdownMenuItem(value: 1, child: Text('12-hour (1:45 PM)')),
            DropdownMenuItem(value: 2, child: Text('24-hour (13:45)')),
          ],
          onChanged: (v) { if (v != null) draft.format = v; },
        ),
        TextButton.icon(
          icon: Icon(draft.manual ? Icons.list_rounded : Icons.edit_outlined),
          label: Text(draft.manual ? 'Use device lists' : 'Enter manually'),
          onPressed: () => setState(() => draft.manual = !draft.manual),
        ),
        FilledButton.icon(
          icon: const Icon(Icons.check_rounded),
          label: const Text('Apply region'),
          onPressed: () => widget.onApply(draft),
        ),
      ],
    ]);
  }

  Widget _input(String id, String label, String value, String example, ValueChanged<String> edit) =>
      TextFormField(
        key: ValueKey(id),
        initialValue: value,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(labelText: label, helperText: example, helperMaxLines: 2),
        onChanged: edit,
      );

  Widget _choices(_Field field) {
    final (title, raw, future) = switch (field) {
      _Field.language => ('Language', draft.locale, draft.locales),
      _Field.country => ('Country', draft.country, draft.countries),
      _Field.zone => ('Time zone', draft.zone, draft.zones),
    };
    Widget manual() => switch (field) {
      _Field.language => _input('locale', 'Language code', raw, 'For example, it or en', (text) {
        draft.selectedTag = null;
        draft.locale = text;
      }),
      _Field.country => _input('country', 'Country code', raw, 'Two letters, e.g. IT for Italy',
          (text) => draft.country = text),
      _Field.zone => _input('zone', 'Time zone', raw, 'For example, Europe/Rome',
          (text) => draft.zone = text),
    };
    if (draft.manual) return manual();
    return FutureBuilder<List<RegionChoice>>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return InputDecorator(
            decoration: InputDecoration(labelText: title, suffixIcon: const Padding(
              padding: EdgeInsets.all(14),
              child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            )),
            child: Text(raw),
          );
        }
        final options = snapshot.data ?? const <RegionChoice>[];
        if (options.isEmpty) {
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('$title list unavailable. Enter the value manually.'),
            const SizedBox(height: 10),
            manual(),
          ]);
        }
        RegionChoice? find(String value) {
          final key = value.toLowerCase();
          for (final option in options) {
            if (option.value.toLowerCase() == key) return option;
          }
          return null;
        }
        final selection = field == _Field.language
            ? find(draft.selectedTag ?? '$raw-${draft.country}') ?? find(raw.replaceAll('_', '-'))
            : find(raw);
        final text = selection?.label ?? (raw.isEmpty ? 'Choose…' : raw);
        return InkWell(
          key: ValueKey('${field.name}-list'),
          borderRadius: BorderRadius.circular(12),
          onTap: () async {
            final picked = await showDialog<RegionChoice>(
              context: context,
              builder: (_) => _ChoiceDialog(title: title, options: options, selected: selection),
            );
            if (!mounted || picked == null) return;
            setState(() {
              switch (field) {
                case _Field.language: draft.chooseLocale(picked);
                case _Field.country: draft.country = picked.value;
                case _Field.zone: draft.zone = picked.value;
              }
            });
          },
          child: InputDecorator(
            decoration: InputDecoration(
              labelText: title,
              helperText: field == _Field.zone && raw != text ? raw : null,
              suffixIcon: const Icon(Icons.arrow_drop_down),
            ),
            child: Text(field == _Field.country && selection != null && text != raw
                ? '$text (${selection.value})' : text, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
        );
      },
    );
  }
}

class _ChoiceDialog extends StatefulWidget {
  const _ChoiceDialog({required this.title, required this.options, required this.selected});
  final String title;
  final List<RegionChoice> options;
  final RegionChoice? selected;

  @override
  State<_ChoiceDialog> createState() => _ChoiceDialogState();
}

class _ChoiceDialogState extends State<_ChoiceDialog> {
  String query = '';

  @override
  Widget build(BuildContext context) {
    final rows = widget.options.where((o) =>
        '${o.label} ${o.value}'.toLowerCase().contains(query)).toList();
    return Dialog(child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480, maxHeight: 540),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
          child: Row(children: [
            Expanded(child: TextField(
              key: const ValueKey('region-search'),
              decoration: InputDecoration(labelText: 'Search ${widget.title.toLowerCase()}',
                  prefixIcon: const Icon(Icons.search)),
              onChanged: (text) => setState(() => query = text.trim().toLowerCase()),
            )),
            IconButton(tooltip: 'Cancel', onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close)),
          ]),
        ),
        Expanded(child: rows.isEmpty
            ? const Center(child: Text('No matches'))
            : ListView.builder(
                key: ValueKey(query),
                itemCount: rows.length,
                itemBuilder: (context, i) {
                  final row = rows[i];
                  return ListTile(
                    title: Text(row.label),
                    subtitle: row.label == row.value ? null : Text(row.value),
                    trailing: row == widget.selected ? const Icon(Icons.check) : null,
                    onTap: () => Navigator.pop(context, row),
                  );
                },
              )),
      ]),
    ));
  }
}
