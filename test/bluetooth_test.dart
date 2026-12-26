import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localst/cast.dart';
import 'package:localst/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localcast/setup');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  const ip = '192.168.1.25';
  const mini = {'model_name': 'Google Home Mini'};
  const mac = '02:1a:2B:3C:4D:5E';
  const otherMac = '02:10:20:30:40:50';
  const phone = {'name': 'Phone', 'mac_address': mac};
  const otherPhone = {'name': 'Phone', 'mac_address': otherMac};
  const discoveryOff = '{"discovery_enabled":false,"scanning_enabled":true}';
  const discoveryOn = '{"discovery_enabled":true,"scanning_enabled":false}';
  String statusJson = discoveryOff;
  Completer<String>? pendingStatus;
  bool applyChanges = true;
  Json info = {};
  var deny = false;
  var lostReply = false;
  var pairedJson = '[]';

  setUp(() {
    calls.clear();
    info = {'name': 'Kitchen', 'device_info': mini};
    deny = false;
    lostReply = false;
    statusJson = discoveryOff;
    pendingStatus = null;
    applyChanges = true;
    pairedJson = jsonEncode([phone, otherPhone]);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (deny && call.method.startsWith('bluetooth')) {
        throw PlatformException(code: 'bluetooth_auth', message: 'Denied (HTTP 403).');
      }
      switch (call.method) {
        case 'open':
          return {'info': jsonEncode(info), 'fingerprint': 'pin'};
        case 'request':
          return jsonEncode({'device_info': mini});
        case 'bluetoothStatus':
          if (pendingStatus != null) return pendingStatus!.future;
          return statusJson;
        case 'bluetoothPaired':
          return pairedJson;
        case 'bluetoothForget':
          if (lostReply) throw PlatformException(code: 'network');
          return null;
        case 'bluetoothDiscovery':
          if (applyChanges) statusJson = (call.arguments as Map)['enabled'] == true ? discoveryOn : discoveryOff;
          if (lostReply) throw PlatformException(code: 'network');
          return null;
        default:
          throw StateError('Unexpected method ${call.method}');
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('only an identified Home Mini with no conflicting capability can pair', () async {
    for (final fields in <Json>[
      mini,
      {'model_name': '  HOME mini '},
      {'device_info': {'product_name': 'mushroom'}},
      {'device_info': mini, 'name': 'Kitchen'},
    ]) {
      expect(Device(ip, 'pin', fields).canPairSpeaker, isTrue);
    }
    for (final fields in <Json>[
      {},
      {'name': 'Google Home Mini'},
      {'model_name': 'Chromecast', 'name': 'Google Home Mini'},
      {'model_name': 'Chromecast Audio', 'device_info': mini},
      {'device_info': {'model_name': 'Google Nest Mini'}},
      {'model_name': 'Google Home'},
      {'model_name': 'Google Home Mini Plus'},
      {'capabilities': {'bluetooth_supported': true}},
      {...mini, 'capabilities': {'bluetooth_supported': false}},
      {'device_info': {...mini, 'capabilities': {'bluetooth_audio_sink_supported': false}}},
    ]) {
      final device = Device(ip, 'pin', fields);
      expect(device.canPairSpeaker, isFalse);
      await expectLater(CastApi().speakerDiscoverable(device), throwsFormatException);
      await expectLater(CastApi().setSpeakerPairing(device, true), throwsFormatException);
      await expectLater(CastApi().pairedDevices(device), throwsFormatException);
      await expectLater(CastApi().forgetPairedDevice(device, PairedDevice.parse([phone]).single),
          throwsFormatException);
    }
    expect(calls, isEmpty);
  });

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  test('address identifies a pairing and invalid addresses cannot be forgotten', () async {
    final peers = PairedDevice.parse([
      phone, otherPhone, {'mac_address': mac.toUpperCase()}, {'mac_address': 'bad'},
    ]);
    expect(peers.map((p) => p.macAddress), [mac, otherMac, null]);
    expect(peers.last.name, 'Unnamed device');
    expect(() => PairedDevice.parse({}), throwsFormatException);
    expect(() => PairedDevice.parse([null]), throwsFormatException);
    await expectLater(CastApi().forgetPairedDevice(Device(ip, 'pin', mini), peers.last),
        throwsFormatException);
    expect(calls, isEmpty);
  });

  Future<void> settings(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(760, 2000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(const Localst());
    await tester.enterText(find.byKey(const ValueKey('ip')), ip);
    await tap(tester, 'Check device');
    await tap(tester, 'Device settings');
    expect(calls.map((c) => c.method), ['open']);
  }

  Future<void> openList(WidgetTester tester) async {
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    await tap(tester, 'List paired devices');
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus', 'bluetoothPaired']);
    expect(calls.last.arguments, {'fingerprint': 'pin'});
  }

  void expectNightMode(bool visible) {
    final count = visible ? findsOneWidget : findsNothing;
    expect(find.text('Home Mini night mode'), count);
    expect(find.text('Apply schedule'), findsNothing);
    expect(find.text('Disable night mode'), findsNothing);
  }

  Future<void> pickHour(WidgetTester tester, String field, String value) async {
    await tap(tester, field);
    final option = find.widgetWithText(ChoiceChip, value);
    await tester.ensureVisible(option);
    await tester.pumpAndSettle();
    await tester.tap(option);
    await tester.pumpAndSettle();
  }

  testWidgets('only Apply sends a new overnight schedule and Disable is independent', (tester) async {
    await settings(tester);
    await tap(tester, 'Home Mini night mode');
    expect(find.text('20:00'), findsOneWidget);
    expect(find.text('08:00'), findsOneWidget);
    await tap(tester, 'Start time');
    await tap(tester, 'Cancel');
    expect(find.text('20:00'), findsOneWidget);
    await pickHour(tester, 'Start time', '22:00');
    await pickHour(tester, 'End time', '22:00');
    expect(find.text('Start and end times must be different.'), findsOneWidget);
    final apply = find.ancestor(
      of: find.text('Apply schedule'),
      matching: find.byWidgetPredicate((w) => w is FilledButton),
    );
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    expect(calls, hasLength(1));
    await pickHour(tester, 'End time', '06:00');
    expect(find.text('8 hours daily · Ends the next day'), findsOneWidget);
    expect(calls, hasLength(1));
    await tap(tester, 'Apply schedule');
    expect(calls.map((c) => c.method), ['open', 'request']);
    final args = calls.last.arguments as Map;
    expect(args['operation'], 'assistant/set_night_mode_params');
    expect(jsonDecode(args['body'] as String), {
      'enabled': true, 'do_not_disturb': true, 'led_brightness': 0, 'volume': 0,
      'demo_to_user': false,
      'windows': [{'start_hour': 22, 'length_hours': 8, 'days': [0, 1, 2, 3, 4, 5, 6]}],
    });
    await tap(tester, 'Home Mini night mode');
    expect(find.text('22:00'), findsOneWidget);
    expect(find.text('06:00'), findsOneWidget);
    await tap(tester, 'Disable night mode');
    expect(calls, hasLength(3));
    expect(jsonDecode((calls.last.arguments as Map)['body'] as String), {'enabled': false});
  });

  testWidgets('reported daily times are reused and Back discards edits', (tester) async {
    info['night_mode_params'] = {
      'windows': [{'start_hour': 9, 'length_hours': 3, 'days': [0, 1, 2, 3, 4, 5, 6]}],
    };
    await settings(tester);
    await tap(tester, 'Home Mini night mode');
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('12:00'), findsOneWidget);
    await pickHour(tester, 'End time', '10:00');
    expect(find.text('1 hour daily'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tap(tester, 'Home Mini night mode');
    expect(find.text('12:00'), findsOneWidget);
    expect(calls, hasLength(1));
  });

  testWidgets('a renamed Chromecast gets neither Home Mini section', (tester) async {
    info = {'name': 'Google Home Mini', 'model_name': 'Chromecast'};
    await settings(tester);
    expect(find.text('Name & privacy'), findsOneWidget);
    expect(find.text('Region & time'), findsOneWidget);
    expectNightMode(false);
    expect(find.text('Bluetooth pairing'), findsNothing);
    expect(find.text('Check device model'), findsNothing);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.textContaining('night mode'), findsNothing);
  });

  testWidgets('a known Home Mini shows both controls without extra requests', (tester) async {
    await settings(tester);
    expectNightMode(true);
    expect(find.text('Bluetooth pairing'), findsOneWidget);
    expect(calls, hasLength(1));
  });

  testWidgets('a Nest Mini is not a first-generation Home Mini', (tester) async {
    info = {'device_info': {'model_name': 'Google Nest Mini'}};
    await settings(tester);
    expectNightMode(false);
    expect(find.text('Bluetooth pairing'), findsNothing);
  });

  testWidgets('night mode does not require Bluetooth support', (tester) async {
    info = {'device_info': {
      'product_name': 'mushroom', 'capabilities': {'bluetooth_supported': false},
    }};
    await settings(tester);
    expectNightMode(true);
    expect(find.text('Bluetooth pairing'), findsNothing);
  });

  test('only a boolean discovery_enabled determines the pairing mode', () async {
    final api = CastApi();
    final speaker = Device(ip, 'pin', mini);
    for (final body in ['bad JSON', '[]', '{}', '{"scanning_enabled":true}',
        '{"discovery_enabled":1}', '{"discovery_enabled":"false"}']) {
      statusJson = body;
      await expectLater(api.speakerDiscoverable(speaker), throwsFormatException);
    }
    statusJson = discoveryOn;
    expect(await api.speakerDiscoverable(speaker), isTrue);
    statusJson = discoveryOff;
    expect(await api.speakerDiscoverable(speaker), isFalse);
    expect(calls.every((c) => c.method == 'bluetoothStatus'), isTrue);
  });

  void expectMode(bool? active) {
    expect(find.text('Start pairing'), active == false ? findsOneWidget : findsNothing);
    expect(find.text('Stop pairing'), active == true ? findsOneWidget : findsNothing);
  }

  testWidgets('read on entry and verify each single action with another read', (tester) async {
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus']);
    expect(calls.last.arguments, {'fingerprint': 'pin'});
    expect(find.byType(TextField), findsNothing);
    expectMode(false);
    await tap(tester, 'Start pairing');
    expectMode(true);
    await tap(tester, 'Stop pairing');
    expectMode(false);
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus', 'bluetoothDiscovery',
        'bluetoothStatus', 'bluetoothDiscovery', 'bluetoothStatus']);
    expect(calls[2].arguments, {'fingerprint': 'pin', 'enabled': true});
    expect(calls[4].arguments, {'fingerprint': 'pin', 'enabled': false});
  });

  testWidgets('the Mini can already be on and stop discovery on its own', (tester) async {
    statusJson = discoveryOn;
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    expectMode(true);
    statusJson = discoveryOff;
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expectMode(false);
    await tester.pump(const Duration(seconds: 25));
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus', 'bluetoothStatus']);
  });

  testWidgets('no polling in the background or outside Bluetooth', (tester) async {
    statusJson = discoveryOn;
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 25));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus', 'bluetoothStatus']);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 25));
    expect(calls, hasLength(3));
  });

  testWidgets('a late read cannot overwrite a new visit to Bluetooth', (tester) async {
    await settings(tester);
    final pending = Completer<String>();
    pendingStatus = pending;
    await tester.tap(find.text('Bluetooth pairing'));
    await tester.pump();
    expectMode(null);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    pendingStatus = null;
    await tap(tester, 'Bluetooth pairing');
    expectMode(false);
    pending.complete(discoveryOn);
    await tester.pumpAndSettle();
    expectMode(false);
  });

  testWidgets('a missing status does not hide the list and can be retried', (tester) async {
    statusJson = '{"scanning_enabled":true}';
    await openList(tester);
    expectMode(null);
    expect(find.text(mac), findsOneWidget);
    statusJson = discoveryOff;
    await tap(tester, 'Refresh status');
    expectMode(false);
    expect(find.text(mac), findsOneWidget);
    expect(calls.last.method, 'bluetoothStatus');
  });

  testWidgets('follow the readback even after an accepted change or missing reply', (tester) async {
    applyChanges = false;
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    await tap(tester, 'Start pairing');
    expectMode(false);
    expect(find.textContaining('previous pairing mode'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expectMode(false);
    expect(calls.map((c) => c.method), ['open', 'bluetoothStatus', 'bluetoothDiscovery',
        'bluetoothStatus', 'bluetoothStatus']);
    applyChanges = true;
    lostReply = true;
    await tap(tester, 'Start pairing');
    expectMode(true);
    expect(calls.where((c) => c.method == 'bluetoothDiscovery'), hasLength(2));
    expect(calls.last.method, 'bluetoothStatus');
    statusJson = discoveryOff;
    await tester.tap(find.byTooltip('Refresh status'));
    await tester.pumpAndSettle();
    expectMode(false);
  });

  testWidgets('model lookup is explicit and leaves the Wi-Fi key in place', (tester) async {
    info = {'name': 'Kitchen', 'public_key': 'test-key'};
    await settings(tester);
    expectNightMode(false);
    expect(find.text('Bluetooth pairing'), findsNothing);
    await tap(tester, 'Check device model');
    expectNightMode(true);
    expect(find.text('Bluetooth pairing'), findsOneWidget);
    expect(calls.map((c) => c.method), ['open', 'request']);
    expect(calls.last.arguments, {
      'operation': 'eureka_info?options=detail&params=device_info', 'body': null,
    });
    await tap(tester, 'Home Mini night mode');
    expect(find.text('Start time'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expectNightMode(true);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Test encryption'), findsOneWidget);
    expect(calls, hasLength(2));
  });

  Future<void> askToForget(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Forget Phone ($mac)'));
    await tester.pumpAndSettle();
    expect(find.text('Forget Bluetooth device?'), findsOneWidget);
    expect(find.textContaining('“Phone”\n$mac'), findsOneWidget);
  }

  testWidgets('cancel is inert and confirming removes only the chosen address', (tester) async {
    await openList(tester);
    expect(find.text('Phone'), findsNWidgets(2));
    await askToForget(tester);
    await tap(tester, 'Cancel');
    expect(calls, hasLength(3));
    await askToForget(tester);
    pairedJson = jsonEncode([otherPhone]);
    await tap(tester, 'Forget');
    expect(calls.map((c) => c.method),
        ['open', 'bluetoothStatus', 'bluetoothPaired', 'bluetoothForget', 'bluetoothPaired']);
    expect(calls[3].arguments, {'fingerprint': 'pin', 'macAddress': mac});
    expect(find.textContaining('no longer lists'), findsOneWidget);
    expect(find.text(mac), findsNothing);
    expect(find.text(otherMac), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tap(tester, 'Bluetooth pairing');
    expect(find.text(otherMac), findsNothing);
    expect(find.text('List paired devices'), findsOneWidget);
    expect(calls, hasLength(6));
  });

  testWidgets('a lost removal reply triggers one read and no second removal', (tester) async {
    await openList(tester);
    await askToForget(tester);
    lostReply = true;
    pairedJson = '[]';
    await tap(tester, 'Forget');
    expect(calls.map((c) => c.method),
        ['open', 'bluetoothStatus', 'bluetoothPaired', 'bluetoothForget', 'bluetoothPaired']);
    expect(find.text('No paired devices on this Mini.'), findsOneWidget);
    pairedJson = jsonEncode([{'name': 'Tablet'}]);
    await tap(tester, 'Refresh list');
    expect(find.text('Address unavailable'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsNothing);
  });

  testWidgets('unchanged or malformed results never confirm removal', (tester) async {
    await openList(tester);
    await askToForget(tester);
    await tap(tester, 'Forget');
    expect(find.textContaining('still lists'), findsOneWidget);
    expect(find.text(mac), findsOneWidget);
    await askToForget(tester);
    pairedJson = 'bad JSON';
    await tap(tester, 'Forget');
    expect(find.textContaining('could not be verified'), findsOneWidget);
    expect(find.text('No paired devices on this Mini.'), findsNothing);
    expect(find.text('List paired devices'), findsOneWidget);
  });

  testWidgets('optional token applies to list, forget and verification', (tester) async {
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    deny = true;
    await tap(tester, 'List paired devices');
    expect(find.text('Denied (HTTP 403).'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'local-test');
    deny = false;
    await tap(tester, 'List paired devices');
    await askToForget(tester);
    pairedJson = '[]';
    await tap(tester, 'Forget');
    expect(calls.map((c) => c.method), [
      'open', 'bluetoothStatus', 'bluetoothPaired', 'bluetoothPaired', 'bluetoothForget', 'bluetoothPaired',
    ]);
    for (final call in calls.skip(3)) {
      expect((call.arguments as Map)['token'], 'local-test');
    }
  });

  testWidgets('authorization is manual and cleared on exit', (tester) async {
    deny = true;
    await settings(tester);
    await tap(tester, 'Bluetooth pairing');
    expectMode(null);
    expect(find.text('Denied (HTTP 403).'), findsOneWidget);
    expect(calls, hasLength(2));
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.enterText(field, 'local-test');
    deny = false;
    await tap(tester, 'Refresh status');
    expect(calls.last.arguments, {'fingerprint': 'pin', 'token': 'local-test'});
    expectMode(false);
    await tap(tester, 'Start pairing');
    expect(calls[3].arguments, {'fingerprint': 'pin', 'enabled': true, 'token': 'local-test'});
    expect(calls.last.arguments, {'fingerprint': 'pin', 'token': 'local-test'});
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tap(tester, 'Bluetooth pairing');
    expect(field, findsNothing);
    expectMode(true);
    expect(calls.last.arguments, {'fingerprint': 'pin'});
    await tap(tester, 'Stop pairing');
    expect(calls[6].arguments, {'fingerprint': 'pin', 'enabled': false});
    expect(calls, hasLength(8));
  });
}
