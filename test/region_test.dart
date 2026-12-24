import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localst/cast.dart';
import 'package:localst/main.dart';
import 'package:localst/region.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localcast/setup');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];
  final writes = <Object?>[];
  const locales = [
    {'locale': 'it-IT', 'display_string': 'Italiano'},
    {'locale': 'en-GB', 'display_string': 'English (UK)'},
    {'locale': 'en-US', 'display_string': 'English (US)'},
    {'locale': 'de'},
  ];
  const zones = [
    {'timezone': 'Europe/Rome', 'display_string': 'Rome', 'offset': 60},
    {'timezone': 'Europe/London', 'display_string': 'London', 'offset': 0},
  ];
  String? languages;
  String? timezones;
  Completer<String>? pending;

  setUp(() {
    calls.clear();
    writes.clear();
    languages = jsonEncode(locales);
    timezones = jsonEncode(zones);
    pending = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'open') {
        calls.add('open');
        return {'info': '{"model_name":"Chromecast","public_key":"key"}', 'fingerprint': 'pin'};
      }
      if (call.method == 'regionLabels') {
        return {'country:IT': 'Italy', 'country:GB': 'United Kingdom',
          'country:US': 'United States', 'de': 'German'};
      }
      final op = args['operation'] as String;
      calls.add(op);
      if (args['body'] != null) writes.add(jsonDecode(args['body'] as String));
      switch (op) {
        case 'supported_locales':
          if (pending != null) return pending!.future;
          if (languages == null) throw PlatformException(code: 'http', message: 'HTTP 403');
          return languages;
        case 'supported_timezones':
          if (timezones == null) throw PlatformException(code: 'network');
          return timezones;
        case 'set_eureka_info':
          return '';
        default:
          throw StateError('Unexpected operation $op');
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('parse device labels, script subtags, language-only tags and duplicates', () {
    final list = RegionChoice.parse([
      ...locales, 'it-IT', 'zh-Hant-TW', 'en_GB', {}, 7, 'not valid',
    ], locales: true);
    expect(list, hasLength(5));
    expect(list.firstWhere((o) => o.value == 'it-IT').label, 'Italiano');
    final draft = RegionDraft({});
    draft.chooseLocale(list.firstWhere((o) => o.value == 'zh-Hant-TW'));
    expect(draft.locale, 'zh-Hant');
    expect(draft.country, 'TW');
    draft.chooseLocale(list.firstWhere((o) => o.value == 'de'));
    expect(draft.locale, 'de');
    expect(draft.country, 'TW');
    expect(RegionChoice.countries(list), hasLength(4));
    expect(RegionChoice.parse(['America/New_York'], locales: false).single.label, 'New York');
    expect(RegionChoice.parse({}, locales: false), isEmpty);
    expect(RegionChoice.parse([null, {}, 2, ''], locales: true), isEmpty);
  });

  test('respect reported settings, explicit country and R9 fallback values', () {
    final draft = RegionDraft({'settings': {
      'locale': 'en-US', 'country_code': 'in', 'timezone': 'Asia/Kolkata', 'time_format': 1,
    }});
    expect([draft.locale, draft.country, draft.zone, draft.format], ['en-US', 'IN', 'Asia/Kolkata', 1]);
    expect(RegionDraft({'settings': {'locale': 'en-GB'}}).country, 'GB');
    final defaults = RegionDraft({});
    expect([defaults.locale, defaults.country, defaults.zone, defaults.format],
        ['it', 'IT', 'Europe/Rome', 2]);
  });

  Finder key(String id) => find.byKey(ValueKey(id));

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> settings(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(760, 2300);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(const Localst());
    await tester.enterText(key('ip'), '192.168.1.25');
    await tap(tester, find.text('Check device'));
    await tap(tester, find.text('Device settings'));
    expect(calls, ['open']);
    expect(writes, isEmpty);
  }

  Future<void> expand(WidgetTester tester) async {
    await settings(tester);
    await tap(tester, find.text('Region & time'));
    expect(calls, ['open', 'supported_locales', 'supported_timezones']);
    expect(writes, isEmpty);
  }

  Future<void> choose(WidgetTester tester, String field, String search, String name) async {
    await tap(tester, key('$field-list'));
    await tester.enterText(key('region-search'), search);
    await tester.pumpAndSettle();
    // The search field can contain the exact same text as the result.
    final result = find.descendant(
      of: find.byType(Dialog),
      matching: find.widgetWithText(ListTile, name),
    );
    expect(result, findsOneWidget);
    await tap(tester, result);
  }

  testWidgets('locale selection fills country, clock maps to 1 and only Apply writes', (tester) async {
    await expand(tester);
    expect(find.text('Italy (IT)'), findsOneWidget);
    await choose(tester, 'language', 'en-gb', 'English (UK)');
    expect(find.text('United Kingdom (GB)'), findsOneWidget);
    await choose(tester, 'zone', 'london', 'London');
    await tap(tester, key('clock'));
    await tap(tester, find.text('12-hour (1:45 PM)').last);
    expect(writes, isEmpty);
    await tap(tester, find.text('Apply region'));
    expect(calls.last, 'set_eureka_info');
    expect(writes.single, {'settings': {'locale': 'en', 'country_code': 'GB',
      'timezone': 'Europe/London', 'time_format': 1}});
  });

  testWidgets('timezone failure leaves country and language choices usable', (tester) async {
    timezones = null;
    await expand(tester);
    await choose(tester, 'language', 'german', 'German');
    expect(find.text('Italy (IT)'), findsOneWidget);
    await choose(tester, 'country', 'United States', 'United States');
    expect(find.text('United States (US)'), findsOneWidget);
    await tester.enterText(key('zone'), 'America/Chicago');
    await tap(tester, find.text('Apply region'));
    expect(writes.single, {'settings': {'locale': 'de', 'country_code': 'US',
      'timezone': 'America/Chicago', 'time_format': 2}});
  });

  testWidgets('denied locales leave time zone selection usable', (tester) async {
    languages = null;
    await expand(tester);
    expect(key('locale'), findsOneWidget);
    expect(key('country'), findsOneWidget);
    await choose(tester, 'zone', 'london', 'London');
    expect(find.text('Europe/London'), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets('malformed and empty responses allow full manual input', (tester) async {
    languages = 'not JSON';
    timezones = '[]';
    await expand(tester);
    await tester.enterText(key('locale'), 'fr');
    await tester.enterText(key('country'), 'fr');
    await tester.enterText(key('zone'), 'Europe/Paris');
    await tap(tester, find.text('Apply region'));
    expect(writes.single, {'settings': {'locale': 'fr', 'country_code': 'FR',
      'timezone': 'Europe/Paris', 'time_format': 2}});
  });

  testWidgets('late reads do not replace edits or cause extra requests', (tester) async {
    final lateResponse = Completer<String>();
    pending = lateResponse;
    await settings(tester);
    await tester.tap(find.text('Region & time'));
    await tester.pump();
    await tap(tester, find.text('Enter manually'));
    await tester.enterText(key('locale'), 'nl');
    await tester.enterText(key('country'), 'NL');
    lateResponse.complete(jsonEncode(locales));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Region & time'));
    await tap(tester, find.text('Region & time'));
    expect(calls, ['open', 'supported_locales', 'supported_timezones']);
    await tap(tester, find.text('Apply region'));
    expect(writes.single, {'settings': {'locale': 'nl', 'country_code': 'NL',
      'timezone': 'Europe/Rome', 'time_format': 2}});
  });
}
