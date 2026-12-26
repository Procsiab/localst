import 'dart:convert';

import 'package:localst/cast.dart';
import 'package:localst/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// The standard method codec decodes object maps with nullable keys and values.
String? _stringArg(MethodCall call, String key) {
  final args = call.arguments as Map<Object?, Object?>;
  return args[key] as String?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localcast/setup');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final api = CastApi();
  const ip = '192.168.1.25';
  const ssid = ' café "lab"\\ ';
  const password = ' p@ss"word🪴 ';
  final calls = <MethodCall>[];
  String? failure;
  bool newlyListed = false;

  Future<Object?> mock(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'open':
        return {
          'info': jsonEncode({'name': 'Kitchen', 'public_key': 'test-key'}),
          'fingerprint': List.filled(64, 'A').join(),
        };
      case 'encrypt':
        expect(_stringArg(call, 'password'), password);
        expect(_stringArg(call, 'key'), 'test-key');
        return 'sealed';
      case 'factoryReset':
        if (failure != null) {
          throw PlatformException(code: failure!, message: 'Factory reset returned HTTP 403.');
        }
        return null;
      case 'join':
        if (failure != null) {
          throw PlatformException(code: failure!, message: 'Save not confirmed.');
        }
        return {'attempts': newlyListed ? 1 : 2, 'newlyListed': newlyListed};
      case 'request':
        switch (_stringArg(call, 'operation')) {
          case 'scan_results':
            return jsonEncode([{'ssid': ssid, 'wpa_auth': 7, 'wpa_cipher': 4}]);
          case 'configured_networks':
            return '[{"ssid":"Old","wpa_id":8}]';
          default:
            return '';
        }
      default: return null;
    }
  }

  setUp(() {
    calls.clear();
    failure = null;
    newlyListed = false;
    messenger.setMockMethodCallHandler(channel, mock);
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('only canonical private and link-local IPv4', () {
    for (final address in [ip, '10.0.0.5', '172.16.0.1', '172.31.0.1', '169.254.1.1']) {
      expect(isLocalIp(address), isTrue);
    }
    for (final address in ['172.32.0.1', '10.01.2.3', '8.8.8.8', '10.2.0.300', '10.0.0.1:8443']) {
      expect(isLocalIp(address), isFalse);
    }
  });

  test('scan keeps exact names, distinct security and strongest duplicate', () {
    final results = Wifi.parse([
      {'ssid': ssid, 'wpa_auth': '7', 'wpa_cipher': 4, 'signal_level': -81},
      {'ssid': ssid, 'wpa_auth': 7, 'wpa_cipher': 4, 'signal_level': -42},
      {'ssid': ssid, 'wpa_auth': 5, 'wpa_cipher': 4},
      {'ssid': '', 'wpa_auth': 7, 'wpa_cipher': 4},
      {'ssid': 'Missing cipher', 'wpa_auth': 7},
    ]);
    expect(results, hasLength(2));
    expect(results.first.signal, -42);
    expect(results.first.ssid, ssid);
    expect(results.last.auth, 5);
    expect(() => Wifi.parse({}), throwsFormatException);
  });

  test('reject incomplete credentials before platform calls', () async {
    const wifi = Wifi('Lab', 7, 4);
    await expectLater(api.join(Device(ip, '', {}), wifi, password), throwsFormatException);
    await expectLater(api.join(Device(ip, '', {'public_key': 'x'}), wifi, ''), throwsFormatException);
    expect(calls, isEmpty);
  });

  testWidgets('Test encryption uses a sample and never calls join', (tester) async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'encrypt') return mock(call);
      calls.add(call);
      return 'sample-ciphertext';
    });
    await tester.pumpWidget(const Localst());
    await tester.enterText(find.byKey(const ValueKey('ip')), ip);
    await tester.tap(find.text('Check device'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test encryption'));
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.method), ['open', 'encrypt']);
    expect(_stringArg(calls.last, 'key'), 'test-key');
    expect(_stringArg(calls.last, 'password'), 'Localst import check');
    expect(find.textContaining('Local encryption passed'), findsOneWidget);
    expect(find.text('Scan for Wi-Fi'), findsOneWidget);
  });

  test('a key import failure stops join before any Wi-Fi request', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(code: 'key_import', message: '[KEY_IMPORT] InvalidKeySpecException');
    });
    final device = Device(ip, '', {'public_key': 'test-key'});
    await expectLater(
      api.join(device, const Wifi('Lab', 7, 4), password),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'key_import')),
    );
    expect(calls.map((c) => c.method), ['encrypt']);
  });

  test('each pair of distinct hours encodes a daily window ending at the chosen hour', () {
    for (var start = 0; start < 24; start++) {
      for (var end = 0; end < 24; end++) {
        final schedule = NightSchedule(start: start, end: end);
        if (start == end) {
          expect(schedule.command, throwsFormatException);
          continue;
        }
        final window = (schedule.command()['windows'] as List).single as Map;
        final length = window['length_hours'] as int;
        expect(window['start_hour'], start);
        expect(window['days'], [0, 1, 2, 3, 4, 5, 6]);
        expect(length, inInclusiveRange(1, 23));
        expect(start + length, end < start ? end + 24 : end);
        expect(schedule.overnight, end < start);
      }
    }
  });

  test('invalid hours never send a command, and disable sends only enabled=false', () async {
    for (final schedule in const [
      NightSchedule(start: -1), NightSchedule(end: 24), NightSchedule(start: 8),
    ]) {
      await expectLater(api.night(true, schedule: schedule), throwsFormatException);
    }
    expect(calls, isEmpty);
    await api.night(false);
    expect(_stringArg(calls.single, 'operation'), 'assistant/set_night_mode_params');
    expect(jsonDecode(_stringArg(calls.single, 'body')!), {'enabled': false});
  });

  test('prefill requires one daily window with exact, valid whole hours', () {
    const daily = {
      'days': [1, 2, 3, 4, 5, 6, 0], 'start_hour': 22.0, 'length_hours': 8.0,
    };
    NightSchedule? read(Object? windows) => NightSchedule.fromInfo({
      'night_mode_params': {'windows': windows},
    });
    final schedule = read([daily])!;
    expect(schedule.start, 22);
    expect(schedule.end, 6);
    expect(read(null), isNull);
    expect(read([daily, daily]), isNull);
    expect(read([{...daily, 'days': [0, 1, 2, 3, 4, 5, 5]}]), isNull);
    expect(read([{...daily, 'start_hour': 22.5}]), isNull);
    expect(read([{...daily, 'length_hours': 24}]), isNull);
  });

  test('optional tools reproduce the examples and use returned network IDs', () async {
    await api.region('it', 'it', 'Europe/Rome', 2);
    await api.night(true);
    await api.identity('Study', true);
    final networks = await api.saved();
    await api.forget(networks.single);
    await api.reboot();
    expect(calls.map((c) => _stringArg(c, 'operation')), [
      'set_eureka_info', 'assistant/set_night_mode_params', 'set_eureka_info',
      'configured_networks', 'forget_wifi', 'reboot',
    ]);
    Object? payload(int i) => jsonDecode(_stringArg(calls[i], 'body')!);
    expect(payload(0), {'settings': {'locale': 'it', 'country_code': 'IT',
      'time_format': 2, 'timezone': 'Europe/Rome'}});
    expect(payload(1), {
      'enabled': true, 'do_not_disturb': true, 'led_brightness': 0, 'volume': 0,
      'demo_to_user': false,
      'windows': [{'length_hours': 12, 'days': [0, 1, 2, 3, 4, 5, 6], 'start_hour': 20}],
    });
    expect(payload(2), {'name': 'Study', 'opt_in': {'crash': false, 'stats': false, 'opencast': false}});
    expect(payload(4), {'wpa_id': 8});
    expect(payload(5), {'params': 'now'});
  });

  testWidgets('Localst follows Android brightness and keeps the entered address', (tester) async {
    final platform = tester.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpWidget(const Localst());
    ThemeData currentTheme() => Theme.of(tester.element(find.byType(Scaffold)));

    expect(find.text('Localst'), findsOneWidget);
    expect(currentTheme().brightness, Brightness.dark);
    final darkBackground = currentTheme().scaffoldBackgroundColor;
    final field = find.byKey(const ValueKey('ip'));
    await tester.enterText(field, ip);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();

    platform.platformBrightnessTestValue = Brightness.light;
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.light);
    expect(currentTheme().scaffoldBackgroundColor, isNot(darkBackground));
    expect(tester.widget<TextField>(field).controller!.text, ip);

    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(currentTheme().brightness, Brightness.dark);
    expect(currentTheme().scaffoldBackgroundColor, darkBackground);
    expect(tester.widget<TextField>(field).controller!.text, ip);
    expect(calls, isEmpty);
  });

  Future<void> resetPrompt(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(760, 2000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(const Localst());
    await tester.enterText(find.byKey(const ValueKey('ip')), ip);
    await tester.tap(find.text('Check device'));
    await tester.pumpAndSettle();
    final reset = find.text('Factory reset');
    expect(tester.getTopLeft(reset).dy, greaterThan(tester.getTopLeft(find.text('Reboot device')).dy));
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(find.text('Factory reset device?'), findsOneWidget);
    final warning = find.descendant(of: find.byType(AlertDialog), matching: find.textContaining(ip));
    expect(tester.widget<Text>(warning).data, contains('Kitchen'));
    expect(tester.widget<Text>(warning).data, contains('cannot be undone'));
    expect(calls.map((c) => c.method), ['open']);
  }

  testWidgets('Cancel and dismiss both leave the selected device untouched', (tester) async {
    await resetPrompt(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.text('Factory reset'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Device tools'), findsOneWidget);
    expect(calls.map((c) => c.method), ['open']);
  });

  for (final code in <String?>[null, 'network', 'tls', 'http']) {
    testWidgets('confirmed factory reset sends once, response = $code', (tester) async {
      failure = code;
      await resetPrompt(tester);
      await tester.tap(find.text('Erase and reset'));
      await tester.pumpAndSettle();
      expect(calls[1].arguments, {'ip': ip, 'fingerprint': List.filled(64, 'A').join()});
      if (code == 'http') {
        expect(calls.map((c) => c.method), ['open', 'factoryReset']);
        expect(find.textContaining('HTTP 403'), findsOneWidget);
        expect(find.text('Device tools'), findsOneWidget);
      } else {
        expect(calls.map((c) => c.method), ['open', 'factoryReset', 'close']);
        expect(find.textContaining(code == null ? 'Factory reset requested.' : 'Factory reset unconfirmed.'),
            findsOneWidget);
        expect(tester.widget<TextField>(find.byKey(const ValueKey('ip'))).controller!.text, isEmpty);
      }
    });
  }

  for (final outcome in ['accepted', 'listed', 'save_unknown', 'save_rejected', 'connect_unknown']) {
    testWidgets('provision from UI, outcome = $outcome', (tester) async {
      newlyListed = outcome == 'listed';
      if (!newlyListed && outcome != 'accepted') failure = outcome;
      await tester.pumpWidget(const Localst());
      await tester.enterText(find.byKey(const ValueKey('ip')), ip);
      await tester.tap(find.text('Check device'));
      await tester.pumpAndSettle();
      expect(find.text('Kitchen'), findsOneWidget);
      await tester.tap(find.text('Scan for Wi-Fi'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 19));
      expect(_stringArg(calls.last, 'operation'), 'scan_wifi');
      expect(_stringArg(calls.last, 'body'), isNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(_stringArg(calls.last, 'operation'), 'scan_results');
      await tester.tap(find.text(ssid));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('password')), password);
      await tester.tap(find.text('Connect & save'));
      await tester.pumpAndSettle();
      expect(calls.map((c) => c.method), ['open', 'request', 'request', 'encrypt', 'join']);
      expect(jsonDecode(_stringArg(calls.last, 'body')!), {
        'ssid': ssid, 'wpa_auth': 7, 'wpa_cipher': 4, 'enc_passwd': 'sealed',
      });
      expect(find.byKey(const ValueKey('password')), findsNothing);
      expect(find.text('Factory reset'), findsNothing);
      if (failure != null) {
        expect(find.text('Check the device'), findsOneWidget);
        expect(find.text('Check saved networks'), findsOneWidget);
        expect(find.text('Reboot device'), findsNothing);
        return;
      }

      expect(find.text(newlyListed ? 'Network added' : 'Save accepted'), findsOneWidget);
      expect(find.text('Reboot the Cast device'), findsOneWidget);
      final rebootButton = find.text('Reboot device');
      await tester.ensureVisible(rebootButton);
      await tester.pumpAndSettle();
      await tester.tap(rebootButton);
      await tester.pumpAndSettle();
      expect(find.text('Reboot device?'), findsOneWidget);
      expect(calls.last.method, 'join');
      if (newlyListed) {
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(calls.last.method, 'join');
      } else {
        await tester.tap(find.text('Reboot'));
        await tester.pumpAndSettle();
        expect(_stringArg(calls[calls.length - 2], 'operation'), 'reboot');
        expect(calls.last.method, 'close');
        expect(find.textContaining('Reboot requested.'), findsOneWidget);
      }
    });
  }
}
