import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localst/appearance.dart';
import 'package:localst/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.localcast/appearance');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('preserves Android ARGB values for both sets of primary colors', () {
    final palette = {
      'lightPrimary': 0xff314f88.toSigned(32),
      'lightOnPrimary': -1,
      'lightContainer': 0xffdce4ff.toSigned(32),
      'lightOnContainer': 0xff001b43.toSigned(32),
      'darkPrimary': 0xffafc6ff.toSigned(32),
      'darkOnPrimary': 0xff002f67.toSigned(32),
      'darkContainer': 0xff20467f.toSigned(32),
      'darkOnContainer': 0xffdce4ff.toSigned(32),
    };
    final light = localstTheme(Brightness.light, palette).colorScheme;
    final dark = localstTheme(Brightness.dark, palette).colorScheme;
    expect(light.primary, const Color(0xff314f88));
    expect(light.onPrimary, const Color(0xffffffff));
    expect(light.primaryContainer, const Color(0xffdce4ff));
    expect(light.onPrimaryContainer, const Color(0xff001b43));
    expect(dark.primary, const Color(0xffafc6ff));
    expect(dark.onPrimary, const Color(0xff002f67));
    expect(dark.primaryContainer, const Color(0xff20467f));
    expect(dark.onPrimaryContainer, const Color(0xffdce4ff));
  });

  test('unavailable Android palette leaves the fallback theme usable', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'unavailable');
    });
    final palette = await readSystemPalette();
    expect(palette, isEmpty);
    expect(localstTheme(Brightness.dark, palette).brightness, Brightness.dark);
  });

  testWidgets('re-reads the accent on resume and retains the IP field', (tester) async {
    final platform = tester.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    platform.platformBrightnessTestValue = Brightness.light;
    var primary = 0xff314f88;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'palette');
      return {'lightPrimary': primary.toSigned(32), 'lightOnPrimary': -1};
    });
    await tester.pumpWidget(Localst(initialPalette: await readSystemPalette()));
    Color current() => Theme.of(tester.element(find.byType(Scaffold))).colorScheme.primary;
    expect(current(), const Color(0xff314f88));
    final field = find.byKey(const ValueKey('ip'));
    await tester.enterText(field, '192.168.1.25');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    primary = 0xff834177;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(current(), const Color(0xff834177));
    expect(tester.widget<TextField>(field).controller!.text, '192.168.1.25');
  });
}
