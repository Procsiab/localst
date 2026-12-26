import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'cast.dart';
import 'region.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(Localst(initialPalette: await readSystemPalette()));
}

class Localst extends StatefulWidget {
  const Localst({super.key, this.initialPalette = const <String, int>{}});

  final Map<String, int> initialPalette;

  @override
  State<Localst> createState() => _LocalstState();
}

class _LocalstState extends State<Localst> with WidgetsBindingObserver {
  late Map<String, int> _palette;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _palette = widget.initialPalette;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshPalette();
  }

  @override
  void didChangePlatformBrightness() => _refreshPalette();

  Future<void> _refreshPalette() async {
    final revision = ++_revision;
    final next = await readSystemPalette();
    if (!mounted || revision != _revision || next.isEmpty || mapEquals(_palette, next)) {
      return;
    }
    setState(() => _palette = next);
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Localst',
    debugShowCheckedModeBanner: false,
    theme: localstTheme(Brightness.light, _palette),
    darkTheme: localstTheme(Brightness.dark, _palette),
    themeMode: ThemeMode.system,
    home: const Setup(),
  );
}

enum Screen { address, device, networks, password, outcome, settings, saved, info, bluetooth, night }

class Setup extends StatefulWidget {
  const Setup({super.key});
  @override
  State<Setup> createState() => _SetupState();
}

class _SetupState extends State<Setup> with WidgetsBindingObserver {
  ColorScheme get colors => Theme.of(context).colorScheme;
  Color get panelColor => colors.brightness == Brightness.dark
      ? colors.surfaceContainer
      : colors.surfaceContainerLowest;

  final api = CastApi();
  final ip = TextEditingController();
  final password = TextEditingController();
  final pairingToken = TextEditingController();
  final name = TextEditingController();
  RegionDraft? regionDraft;
  NightSchedule? _lastNight;
  NightSchedule _night = const NightSchedule();
  final scroll = ScrollController();
  Screen screen = Screen.address;
  Device? device;
  Device? checkedModel;
  bool pairingNeedsToken = false;
  bool? _discoverable;
  String? _statusNote;
  bool _checkingStatus = false;
  bool _foreground = true;
  int _statusRevision = 0;
  Timer? _statusTimer;
  List<PairedDevice>? paired;
  Wifi? selected;
  List<Wifi> networks = [];
  List<SavedWifi> saved = [];
  SaveReport? saveReport;
  String? busy, notice, uncertain;
  bool problem = false, reveal = false, optOut = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (screen != Screen.bluetooth) return;
    if (!_foreground) {
      _statusTimer?.cancel();
      _statusRevision++;
      _checkingStatus = false;
    } else if (!pairingNeedsToken || _discoverable != null) {
      _refreshWhenIdle();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusTimer?.cancel();
    for (final c in [ip, password, pairingToken, name, scroll]) {
      c.dispose();
    }
    super.dispose();
  }

  void top() {
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void show(Screen next, {String? message, bool error = false}) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (next != Screen.bluetooth) {
      if (screen == Screen.bluetooth) _clearStatus();
      pairingToken.clear();
      pairingNeedsToken = false;
      paired = null;
    }
    if (next != Screen.settings && next != Screen.bluetooth && next != Screen.night) {
      checkedModel = null;
    }
    if (next != Screen.password) {
      password.clear();
      reveal = false;
    }
    setState(() {
      notice = message;
      problem = error;
      screen = next;
    });
    top();
  }

  Future<void> run(String label, Future<void> Function() task) async {
    if (busy != null) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() { busy = label; notice = null; });
    try {
      await task();
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (e.code == 'save_unknown' || e.code == 'save_rejected' || e.code == 'connect_unknown') {
        saveReport = null;
        uncertain = e.message ?? 'The device stopped responding.';
        show(Screen.outcome);
      } else {
        show(screen, message: e.message ?? 'Device request failed.', error: true);
      }
    } on FormatException catch (e) {
      if (mounted) {
        show(screen, message: e.source == null ? e.message : 'Unexpected response from the device.', error: true);
      }
    } catch (_) {
      if (mounted) show(screen, message: 'Unexpected error. Check the device before retrying.', error: true);
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  void resetSession() {
    device = null;
    regionDraft = null;
    _lastNight = null;
    _night = const NightSchedule();
    selected = null;
    networks = [];
    saved = [];
    name.clear();
    optOut = false;
    saveReport = null;
    uncertain = null;
  }

  void disconnect() {
    run('Closing session…', () async {
      await api.close();
      if (!mounted) return;
      resetSession();
      show(Screen.address);
    });
  }

  void back() {
    if (busy != null) return;
    switch (screen) {
      case Screen.address: return;
      case Screen.device:
      case Screen.outcome: disconnect();
      case Screen.password: show(Screen.networks);
      case Screen.night:
      case Screen.bluetooth: show(Screen.settings);
      default: show(Screen.device);
    }
  }

  void open() {
    final address = ip.text.trim();
    run('Reading device information…', () async {
      final result = await api.open(address);
      if (!mounted) return;
      device = result;
      name.text = result.name;
      show(Screen.device);
    });
  }

  void scan() => run('Scanning from the device…\nAllow at least 20 seconds.', () async {
    final result = await api.scan();
    if (!mounted) return;
    networks = result;
    show(Screen.networks);
  });

  void join() {
    final secret = password.text;
    if (secret.isEmpty) {
      show(Screen.password, message: 'Enter the Wi-Fi password.', error: true);
      return;
    }
    password.clear();
    reveal = false;
    run('Connecting and saving Wi-Fi…\nKeep this screen open.', () async {
      final result = await api.join(device!, selected!, secret, onSaveCheck: (attempt) {
        if (!mounted || busy == null) return;
        setState(() {
          busy = attempt < 4
              ? 'Save attempt $attempt of 4 was inconclusive.\nChecking saved networks before retrying…'
              : 'Checking saved networks after the last save attempt…';
        });
      });
      if (!mounted) return;
      saveReport = result;
      uncertain = null;
      show(Screen.outcome);
    });
  }

  void listSaved() => run('Reading saved networks…', () async {
    final items = await api.saved();
    if (!mounted) return;
    saved = items;
    show(Screen.saved);
  });

  Future<bool> confirm(String title, String detail, String action, {bool destructive = false}) async {
    return await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: destructive,
        icon: destructive ? Icon(Icons.warning_amber_rounded, color: colors.error) : null,
        title: Text(title), content: Text(detail),
        actions: [
          TextButton(
            autofocus: destructive,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: destructive ? FilledButton.styleFrom(
                backgroundColor: colors.error, foregroundColor: colors.onError) : null,
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    ) ?? false;
  }

  Future<void> forget(SavedWifi item) async {
    if (!await confirm('Forget “' + item.ssid + '”?',
        'Removing network ID ' + item.id.toString() + ' could disconnect this device.', 'Forget') || !mounted) return;
    await run('Removing network…', () async {
      await api.forget(item);
      if (!mounted) return;
      saved.remove(item);
      show(Screen.saved, message: 'Forget request accepted.');
    });
  }

  Future<void> reboot() async {
    if (!await confirm('Reboot device?', 'Playback and the setup connection may stop.', 'Reboot') || !mounted) return;
    await run('Requesting reboot…', () async {
      try {
        await api.reboot();
      } on PlatformException catch (e) {
        if (e.code != 'network') rethrow;
        if (mounted) {
          show(screen, message: 'No reboot reply. The device may already be restarting. Wait and check your router before trying again.', error: true);
        }
        return;
      }
      await api.close();
      if (!mounted) return;
      resetSession();
      show(Screen.address, message: 'Reboot requested. Join the target Wi-Fi on your phone and look for the device’s new IP in your router.');
    });
  }

  bool _resetPromptOpen = false;

  Future<void> factoryReset() async {
    final target = device;
    if (target == null || screen != Screen.device || busy != null || _resetPromptOpen) return;
    _resetPromptOpen = true;
    try {
      final approved = await confirm(
        'Factory reset device?',
        '“${target.label}”\n${target.ip}\n\n'
        'This permanently erases data, saved Wi-Fi networks and settings from this device. '
        'You will need to set it up again. This cannot be undone.',
        'Erase and reset',
        destructive: true,
      );
      if (!approved || !mounted || screen != Screen.device || !identical(device, target)) return;
      await run('Requesting factory reset…', () async {
        var acknowledged = true;
        try {
          await api.factoryReset(target);
        } on PlatformException catch (e) {
          if (e.code != 'network' && e.code != 'tls') rethrow;
          acknowledged = false;
        }
        await api.close();
        if (!mounted) return;
        resetSession();
        ip.clear();
        show(Screen.address, error: !acknowledged, message: acknowledged
            ? 'Factory reset requested. Wait for the device to restart and enter setup mode.'
            : 'Factory reset unconfirmed. The device may already be resetting. '
              'Wait and check the device before trying again. No retry was sent.');
      });
    } finally {
      _resetPromptOpen = false;
    }
  }

  void applySetting(Future<void> Function() operation) {
    run('Applying setting…', () async {
      await operation();
      if (mounted) show(Screen.settings, message: 'Request accepted. Refresh device info to check the result.');
    });
  }

  Device get settingsDevice => checkedModel ?? device!;

  void _openNight() {
    if (!settingsDevice.isHomeMini) return;
    _night = _lastNight ?? NightSchedule.fromInfo(device!.info) ?? const NightSchedule();
    show(Screen.night);
  }

  void _applyNight(bool enable) {
    if (!settingsDevice.isHomeMini) return;
    final schedule = _night;
    applySetting(() async {
      await api.night(enable, schedule: schedule);
      if (enable && mounted) _lastNight = schedule;
    });
  }

  String _clock(int hour) => "${hour.toString().padLeft(2, '0')}:00";

  Future<void> _pickHour({required bool start}) async {
    final selectedHour = start ? _night.start : _night.end;
    final hour = await showDialog<int>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(start ? 'Start time' : 'End time'),
        scrollable: true,
        content: SizedBox(
          width: 360,
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 6,
            children: [
              for (var h = 0; h < 24; h++)
                ChoiceChip(
                  label: Text(_clock(h)),
                  selected: h == selectedHour,
                  showCheckmark: false,
                  onSelected: (_) => Navigator.pop(dialog, h),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
        ],
      ),
    );
    if (!mounted || hour == null || screen != Screen.night) return;
    setState(() {
      notice = null;
      _night = start
          ? NightSchedule(start: hour, end: _night.end)
          : NightSchedule(start: _night.start, end: hour);
    });
  }

  void checkModel() => run('Checking device model…', () async {
    final result = await api.checkModel(device!);
    if (!mounted) return;
    checkedModel = result;
    show(Screen.settings, message: result.isHomeMini
        ? 'Google Home Mini detected.'
        : result.model.isNotEmpty
            ? 'Device model: ${result.model}'
            : 'No supported speaker model was reported.');
  });

  Future<void> runBluetooth(String label, Future<void> Function() task) => run(label, () async {
    try {
      await task();
    } on PlatformException catch (e) {
      if (mounted && e.code == 'bluetooth_auth') {
        _clearStatus();
        pairingToken.clear();
        pairingNeedsToken = true;
      }
      rethrow;
    }
  });

  void _clearStatus() {
    _statusTimer?.cancel();
    _statusRevision++;
    _checkingStatus = false;
    _discoverable = null;
    _statusNote = null;
  }

  void _openBluetooth() {
    show(Screen.bluetooth);
    _refreshStatus();
  }

  void _refreshWhenIdle() {
    if (!mounted || !_foreground || screen != Screen.bluetooth) return;
    if (busy != null || ModalRoute.of(context)?.isCurrent == false) {
      _statusTimer = Timer(const Duration(seconds: 2), _refreshWhenIdle);
      return;
    }
    _refreshStatus();
  }

  // Keep reads local to the pairing panel so they never scroll the saved
  // devices list or clear the result of a forget request.
  Future<void> _refreshStatus({bool? requested}) async {
    if (!mounted || !_foreground || screen != Screen.bluetooth || _checkingStatus) return;
    _statusTimer?.cancel();
    final revision = ++_statusRevision;
    final token = pairingToken.text;
    setState(() {
      _checkingStatus = true;
      _statusNote = null;
    });
    bool? result;
    String? note;
    var needsToken = false;
    try {
      result = await api.speakerDiscoverable(settingsDevice, token: token);
      if (requested != null && result != requested) {
        note = 'The Mini still reports the previous pairing mode. Checking again shortly.';
      }
    } on PlatformException catch (e) {
      needsToken = e.code == 'bluetooth_auth';
      note = e.message ?? 'Could not read pairing mode.';
    } on FormatException {
      note = 'The speaker did not report a valid pairing mode.';
    } catch (_) {
      note = 'Could not read pairing mode.';
    }
    if (!mounted || revision != _statusRevision) return;
    setState(() {
      _checkingStatus = false;
      _discoverable = result;
      _statusNote = note;
      if (needsToken) {
        pairingNeedsToken = true;
        if (pairingToken.text == token) pairingToken.clear();
      }
    });
    // Give a slow mode change one more read. Normal monitoring ends as
    // soon as the Mini stops being discoverable.
    if (requested != null && result != null && result != requested) {
      _statusTimer = Timer(const Duration(seconds: 2), _refreshWhenIdle);
    } else if (result == true) {
      _statusTimer = Timer(const Duration(seconds: 10), _refreshWhenIdle);
    }
  }

  void setPairing(bool enabled) {
    if (_checkingStatus || _discoverable == null || _discoverable == enabled) return;
    runBluetooth('Updating Bluetooth pairing…', () async {
      _clearStatus();
      try {
        await api.setSpeakerPairing(settingsDevice, enabled, token: pairingToken.text);
      } on PlatformException catch (e) {
        // A dropped reply is ambiguous. Read back the state, never repeat a POST.
        if (e.code != 'network') rethrow;
      }
      await _refreshStatus(requested: enabled);
    });
  }

  Future<void> readPaired({String? checkRemoval}) async {
    // Drop stale rows if the read fails. Only an explicit empty array means
    // that the Mini has no stored devices.
    paired = null;
    const unconfirmed = 'Removal could not be verified. Reload the paired devices before trying again.';
    final List<PairedDevice> fresh;
    try {
      fresh = await api.pairedDevices(settingsDevice, token: pairingToken.text);
    } on PlatformException catch (e) {
      if (checkRemoval == null) rethrow;
      throw PlatformException(code: e.code, message: '$unconfirmed ${e.message ?? ''}');
    } on FormatException {
      if (checkRemoval == null) rethrow;
      throw const FormatException(unconfirmed);
    }
    if (!mounted) return;
    setState(() => paired = fresh);
    if (checkRemoval == null) return;
    if (fresh.any((item) => item.macAddress?.toUpperCase() == checkRemoval.toUpperCase())) {
      show(Screen.bluetooth, message: 'The speaker still lists $checkRemoval. Refresh the list in a moment.', error: true);
    } else if (fresh.any((item) => item.macAddress == null)) {
      show(Screen.bluetooth, message: unconfirmed, error: true);
    } else {
      show(Screen.bluetooth, message: 'The speaker no longer lists $checkRemoval.');
    }
  }

  Future<void> forgetPaired(PairedDevice item) async {
    final address = item.macAddress;
    if (address == null || busy != null) return;
    final approved = await confirm('Forget Bluetooth device?',
        '“${item.name}”\n$address\n\nThis removes the pairing from this Home Mini and may interrupt audio. You’ll need to pair again to reconnect.',
        'Forget');
    if (!mounted || !approved || screen != Screen.bluetooth || paired?.contains(item) != true) return;
    await runBluetooth('Removing and checking pairing…', () async {
      try {
        await api.forgetPairedDevice(settingsDevice, item, token: pairingToken.text);
      } on PlatformException catch (e) {
        // A lost reply can still mean the device was forgotten. Read once,
        // never repeat the removal automatically.
        if (e.code != 'network') rethrow;
      }
      if (mounted) await readPaired(checkRemoval: address);
    });
  }

  @override
  Widget build(BuildContext context) {
    final root = screen == Screen.address;
    final items = switch (screen) {
      Screen.address => addressView(),
      Screen.device => deviceView(),
      Screen.networks => networkView(),
      Screen.password => passwordView(),
      Screen.outcome => outcomeView(),
      Screen.settings => settingsView(),
      Screen.night => nightView(),
      Screen.bluetooth => bluetoothView(),
      Screen.saved => savedView(),
      Screen.info => infoView(),
    };
    return PopScope<Object?>(
      canPop: root && busy == null,
      onPopInvokedWithResult: (popped, _) { if (!popped) back(); },
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          leading: root ? const Icon(Icons.cast_rounded) :
              IconButton(onPressed: busy == null ? back : null,
                tooltip: screen == Screen.outcome ? 'Return to address' : 'Back',
                icon: const Icon(Icons.arrow_back_rounded)),
          titleSpacing: 0,
          title: const Text('Localst', style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: -0.6)),
          actions: [
            IconButton(
              tooltip: 'Wi-Fi settings',
              onPressed: busy == null ? () => run('Opening Wi-Fi…', api.wifiSettings) : null,
              icon: const Icon(Icons.wifi_rounded),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: SafeArea(child: Stack(children: [
          Align(alignment: Alignment.topCenter, child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              controller: scroll,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 36),
              children: [
                if (notice != null) ...[
                  banner(notice!, problem), const SizedBox(height: 16),
                ],
                for (final widget in items) Padding(
                  padding: const EdgeInsets.only(bottom: 14), child: widget,
                ),
              ],
            ),
          )),
          if (busy != null) ...[
            ModalBarrier(dismissible: false, color: Theme.of(context).colorScheme.scrim.withAlpha(120)),
            Center(child: SingleChildScrollView(child: panel([
              const Center(child: CircularProgressIndicator()),
              const SizedBox(height: 16),
              Text(busy!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
            ], margin: 28))),
          ]
        ])),
      ),
    );
  }

  List<Widget> addressView() => [
    hero('01   /   DEVICE', 'Find your device', Icons.sensors_rounded,
        'Join its setup hotspot or the same local network. Stay connected even if Android reports no internet.'),
    const SizedBox(height: 2),
    TextField(
      key: const ValueKey('ip'), controller: ip,
      keyboardType: TextInputType.url,
      autocorrect: false, enableSuggestions: false,
      decoration: const InputDecoration(labelText: 'Device IPv4 address',
          hintText: '192.168.1.25', prefixIcon: Icon(Icons.lan_outlined)),
      onSubmitted: (_) => open(),
    ),
    primary('Check device', Icons.arrow_forward_rounded, open),
    tile(Icons.wifi_rounded, 'Open Wi-Fi settings', 'Connect your phone first',
        () => run('Opening Wi-Fi…', api.wifiSettings)),
    Text('Use a trusted network. The first connection accepts the local device certificate without verifying its identity.',
        style: TextStyle(color: colors.onSurfaceVariant, height: 1.5)),
  ];

  List<Widget> deviceView() {
    final d = device!;
    return [
      hero('01   /   DEVICE FOUND', d.label, Icons.cast_connected_rounded,
          [if (d.model.isNotEmpty && d.model != d.label) d.model, d.ip,
           if (d.ssid.isNotEmpty) 'Wi-Fi  ·  ' + d.ssid].join('\n')),
      if (d.key.trim().isEmpty)
        banner('The device did not return a public key. Check setup mode, then refresh device info.', true),
      primary('Scan for Wi-Fi', Icons.wifi_find_rounded, d.key.trim().isEmpty ? null : scan),
      if (d.key.trim().isNotEmpty)
        OutlinedButton.icon(
          icon: const Icon(Icons.lock_outline_rounded),
          label: const Text('Test encryption'),
          onPressed: () => run('Testing encryption on this phone…', () async {
            await api.testEncryption(d);
            if (mounted) {
              show(Screen.device, message: 'Local encryption passed with sample text. No Wi-Fi request was sent.');
            }
          }),
        ),
      Text('Confirm the device before sharing a password. The certificate is pinned until you leave this session.',
          style: TextStyle(color: colors.onSurfaceVariant, height: 1.45)),
      panel([
        Text('Certificate  ·  SHA-256', style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13)),
        const SizedBox(height: 6),
        SelectableText(RegExp('.{1,8}').allMatches(d.fingerprint).map((m) => m[0]).join(' '),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13, height: 1.6)),
      ]),
      heading('Device tools'),
      tile(Icons.tune_rounded, 'Device settings',
          d.isHomeMini ? 'Name, privacy, region and night mode' : 'Name, privacy, region and time',
          () {
            regionDraft ??= RegionDraft(d.info);
            show(Screen.settings);
          }),
      tile(Icons.bookmark_border_rounded, 'Saved networks', 'List or forget a network', listSaved),
      tile(Icons.info_outline_rounded, 'Refresh device info', 'Read the latest setup details', () {
        run('Refreshing device…', () async {
          final result = await api.refresh(d);
          if (!mounted) return;
          device = result;
          if (result.info.containsKey('night_mode_params')) _lastNight = null;
          name.text = result.name;
          show(Screen.info);
        });
      }),
      tile(Icons.restart_alt_rounded, 'Reboot device', 'Interrupts playback', reboot),
      tile(Icons.delete_forever_outlined, 'Factory reset', 'Erase device data and settings',
          factoryReset, destructive: true),
      TextButton(onPressed: disconnect, child: const Text('Change device')),
    ];
  }

  List<Widget> networkView() => [
    hero('02   /   WI-FI', 'Choose a network', Icons.wifi_rounded,
        'Scanned by ' + device!.label + '. Choose a password-protected network.'),
    if (networks.isEmpty)
      banner('No usable networks found. Check the network is visible and scan again.', true),
    for (final w in networks)
      tile(Icons.wifi_rounded, w.ssid,
        'Auth ' + w.auth.toString() + '  ·  Cipher ' + w.cipher.toString() +
        (w.signal == null ? '' : '  ·  Signal ' + w.signal.toString()), () {
          selected = w;
          show(Screen.password);
        }),
    OutlinedButton.icon(onPressed: scan, icon: const Icon(Icons.refresh), label: const Text('Scan again')),
  ];

  List<Widget> passwordView() => [
    hero('03   /   CONNECT', selected!.ssid, Icons.lock_outline_rounded,
        'For ' + device!.label + ' at ' + device!.ip),
    TextField(
      key: const ValueKey('password'), controller: password, obscureText: !reveal,
      autocorrect: false, enableSuggestions: false, enableIMEPersonalizedLearning: false,
      keyboardType: TextInputType.visiblePassword, autofillHints: null,
      decoration: InputDecoration(
        labelText: 'Wi-Fi password',
        suffixIcon: IconButton(
          tooltip: reveal ? 'Hide password' : 'Show password',
          icon: Icon(reveal ? Icons.visibility_off_outlined : Icons.visibility_outlined),
          onPressed: () => setState(() => reveal = !reveal),
        ),
      ),
    ),
    primary('Connect & save', Icons.arrow_forward_rounded, join),
    Text('The password is encrypted with the device public key. Localst does not save it. The hotspot may close while the device switches networks.',
        style: TextStyle(height: 1.5, color: colors.onSurfaceVariant)),
  ];

  List<Widget> outcomeView() {
    final report = saveReport;
    final title = report == null
        ? 'Check the device'
        : report.newlyListed ? 'Network added' : 'Save accepted';
    return [
      hero('CONNECTION REQUEST', title,
          report == null ? Icons.help_outline_rounded : Icons.check_circle_outline_rounded,
          device!.label + '  →  ' + selected!.ssid),
      if (report != null) ...[
        panel([
          Row(children: [
            Icon(Icons.warning_amber_rounded, color: colors.primary),
            const SizedBox(width: 10),
            Expanded(child: heading('Reboot the Cast device')),
          ]),
          const SizedBox(height: 10),
          const Text('The device may wait for a restart before joining Wi-Fi. Reboot it now or unplug its power and reconnect it. Disconnect Ethernet first if you want to use Wi-Fi.',
              style: TextStyle(height: 1.45)),
          const SizedBox(height: 14),
          primary('Reboot device', Icons.restart_alt_rounded, reboot),
        ]),
        banner(report.newlyListed
            ? 'Save attempt ${report.attempts} had no clear reply. The selected network appeared in Saved networks.'
            : 'The device accepted save attempt ${report.attempts}. Check Wi-Fi after the restart.', false),
      ] else ...[
        banner(uncertain ?? 'The device did not confirm the save.', true),
        const Text('Check Saved networks before repeating setup. An older entry cannot confirm a password change. Once saved, reboot the Cast device so it can join Wi-Fi.'),
        OutlinedButton.icon(onPressed: listSaved, icon: const Icon(Icons.bookmark_border_rounded),
          label: const Text('Check saved networks')),
      ],
      heading('Verify the connection'),
      Text('Join the target Wi-Fi on your phone. Find the device’s current IP in your router, then check the device again. A saved network alone does not confirm a live connection.',
        style: TextStyle(height: 1.5, color: colors.onSurfaceVariant)),
      OutlinedButton.icon(onPressed: disconnect, icon: const Icon(Icons.lan_outlined),
        label: const Text('Check another IP')),
      OutlinedButton(onPressed: () => run('Opening Wi-Fi…', api.wifiSettings),
        child: const Text('Open Wi-Fi settings')),
    ];
  }

  List<Widget> savedView() => [
    heading('Saved networks'),
    if (saved.isEmpty) const Text('The device returned an empty list.'),
    for (final item in saved)
      tile(Icons.wifi_rounded, item.ssid, 'ID ' + item.id.toString() + '  ·  Forget network',
        () => forget(item), end: Icons.delete_outline),
    OutlinedButton(onPressed: listSaved, child: const Text('Refresh list')),
  ];

  List<Widget> infoView() => [
    heading('Device info'),
    const Text('Local response from eureka_info. This can include private identifiers.'),
    panel([SelectableText(const JsonEncoder.withIndent('  ').convert(device!.info),
        style: const TextStyle(fontFamily: 'monospace', fontSize: 13))]),
  ];

  List<Widget> settingsView() => [
    heading('Device settings'),
    Text('Each button sends only its own section. Availability depends on the device and firmware.',
        style: TextStyle(color: colors.onSurfaceVariant, height: 1.4)),
    if (settingsDevice.canPairSpeaker)
      tile(Icons.bluetooth_rounded, 'Bluetooth pairing', 'Pair a device or manage saved pairings',
          _openBluetooth)
    else if (settingsDevice.needsModelCheck)
      tile(Icons.info_outline_rounded, 'Check device model', 'Look for model-specific settings', checkModel),
    if (settingsDevice.isHomeMini)
      tile(Icons.nights_stay_outlined, 'Home Mini night mode', 'Schedule Do Not Disturb', _openNight),
    panel([
      heading('Name & privacy'),
      const SizedBox(height: 14),
      field(name, 'Device name'),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero, value: optOut,
        title: const Text('Opt out of crash reports, statistics and OpenCast'),
        onChanged: (v) => setState(() => optOut = v ?? false),
      ),
      primary('Apply name & privacy', Icons.check_rounded,
          () => applySetting(() => api.identity(name.text, optOut))),
    ]),
    panel([
      RegionEditor(
        api: api,
        draft: regionDraft!,
        onApply: (draft) => applySetting(() =>
            api.region(draft.locale, draft.country, draft.zone, draft.format)),
      ),
    ]),
  ];

  List<Widget> nightView() {
    final hours = _night.hours;
    final duration = hours == 1 ? '1 hour' : '$hours hours';
    return [
      hero('HOME MINI NIGHT MODE', 'Do Not Disturb', Icons.nights_stay_outlined,
          'Choose whole hours in the local time of ${device!.label}. The schedule repeats every day.'),
      if (_lastNight == null && NightSchedule.fromInfo(device!.info) == null)
        const Text('No single daily schedule was available. The editor starts with default times.'),
      tile(Icons.schedule_rounded, 'Start time', _clock(_night.start),
          () => _pickHour(start: true), end: Icons.edit_outlined),
      tile(Icons.schedule_rounded, 'End time', _clock(_night.end),
          () => _pickHour(start: false), end: Icons.edit_outlined),
      if (_night.valid)
        banner(_night.overnight ? '$duration daily · Ends the next day' : '$duration daily', false)
      else
        banner('Start and end times must be different.', true),
      panel([
        Text('Applying replaces the previous night schedule and enables Do Not Disturb. '
            'LED brightness and volume are set to zero during these hours.',
            style: TextStyle(color: colors.onSurfaceVariant, height: 1.5)),
        const SizedBox(height: 14),
        primary('Apply schedule', Icons.check_rounded, _night.valid ? () => _applyNight(true) : null),
        TextButton(onPressed: () => _applyNight(false), child: const Text('Disable night mode')),
      ]),
    ];
  }

  List<Widget> bluetoothView() => [
    hero('BLUETOOTH PAIRING', device!.label, Icons.bluetooth_rounded,
        'Use your Google Home Mini as a Bluetooth speaker. Nearby devices can find it while pairing mode is on.'),
    if (pairingNeedsToken)
      panel([
        TextField(
          controller: pairingToken, obscureText: true,
          onChanged: (_) => setState(_clearStatus),
          autocorrect: false, enableSuggestions: false, enableIMEPersonalizedLearning: false,
          decoration: const InputDecoration(labelText: 'Local authorization token'),
        ),
        const SizedBox(height: 8),
        const Text('Use only this Mini’s local token, never a password. It is cleared when you leave this screen. Tap the desired action to try again.'),
      ]),
    pairingModePanel(),
    panel([
      heading('Paired devices'),
      const SizedBox(height: 10),
      Text('These pairings are stored on the Home Mini. Refresh the list after pairing a new device.',
          style: TextStyle(color: colors.onSurfaceVariant, height: 1.5)),
      const SizedBox(height: 12),
      OutlinedButton.icon(
        icon: Icon(paired == null ? Icons.list_rounded : Icons.refresh_rounded),
        label: Text(paired == null ? 'List paired devices' : 'Refresh list'),
        onPressed: () => runBluetooth('Reading paired devices…', () => readPaired()),
      ),
      if (paired?.isEmpty == true) ...[
        const SizedBox(height: 12),
        const Text('No paired devices on this Mini.'),
      ],
      for (final item in paired ?? const <PairedDevice>[]) ...[
        const Divider(height: 24),
        Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(item.macAddress ?? 'Address unavailable',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13)),
          ])),
          if (item.macAddress != null)
            IconButton(
              tooltip: 'Forget ${item.name} (${item.macAddress})',
              icon: Icon(Icons.delete_outline, color: colors.error),
              onPressed: () => forgetPaired(item),
            ),
        ]),
      ],
    ]),
  ];

  Widget pairingModePanel() {
    final active = _discoverable;
    return panel([
      Row(children: [
        Expanded(child: heading(switch (active) {
          true => 'Pairing is on',
          false => 'Pairing is off',
          null => _checkingStatus ? 'Checking pairing mode…' : 'Pairing status unknown',
        })),
        if (_checkingStatus)
          const Padding(padding: EdgeInsets.all(13),
              child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2)))
        else if (active != null)
          IconButton(tooltip: 'Refresh status', icon: const Icon(Icons.refresh_rounded),
              onPressed: () => _refreshStatus()),
      ]),
      if (_statusNote != null) ...[
        const SizedBox(height: 10),
        Text(_statusNote!, style: TextStyle(color: colors.error, height: 1.4)),
      ],
      if (active != null) ...[
        const SizedBox(height: 10),
        Text(active
            ? 'Select the Mini in the other device’s Bluetooth settings. Stopping discovery keeps existing pairings.'
            : 'Start pairing to make the Mini visible to nearby phones, tablets and computers.',
            style: TextStyle(color: colors.onSurfaceVariant, height: 1.5)),
        const SizedBox(height: 16),
        primary(active ? 'Stop pairing' : 'Start pairing',
            active ? Icons.stop_circle_outlined : Icons.bluetooth_searching_rounded,
            _checkingStatus ? null : () => setPairing(!active)),
      ] else if (!_checkingStatus) ...[
        const SizedBox(height: 14),
        OutlinedButton.icon(icon: const Icon(Icons.refresh_rounded), label: const Text('Refresh status'),
            onPressed: () => _refreshStatus()),
      ],
    ]);
  }

  Widget field(TextEditingController c, String label) => TextField(
    controller: c, autocorrect: false, decoration: InputDecoration(labelText: label),
  );

  Widget heading(String text) => Text(text, style: TextStyle(
    color: colors.onSurface, fontSize: 21, fontWeight: FontWeight.w700, letterSpacing: -0.6,
  ));

  Widget panel(List<Widget> children, {double margin = 0}) => Container(
    margin: EdgeInsets.all(margin), padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(color: panelColor, borderRadius: BorderRadius.circular(20)),
    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
  );

  Widget hero(String eyebrow, String title, IconData icon, String detail) => Container(
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(color: colors.primaryContainer, borderRadius: BorderRadius.circular(24)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(eyebrow, style: TextStyle(
            color: colors.onPrimaryContainer, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.6))),
        CircleAvatar(backgroundColor: colors.primary, foregroundColor: colors.onPrimary, child: Icon(icon)),
      ]),
      const SizedBox(height: 22),
      Text(title, style: TextStyle(color: colors.onPrimaryContainer, fontSize: 29,
          height: 1.15, letterSpacing: -0.9, fontWeight: FontWeight.w700)),
      const SizedBox(height: 10),
      Text(detail, style: TextStyle(color: colors.onPrimaryContainer, height: 1.5, fontSize: 15)),
    ]),
  );

  Widget primary(String label, IconData icon, VoidCallback? action) =>
    FilledButton.icon(onPressed: action, icon: Icon(icon), label: Text(label));

  Widget tile(IconData icon, String title, String caption, VoidCallback tap,
      {IconData end = Icons.chevron_right_rounded, bool destructive = false}) => Material(
    color: panelColor, borderRadius: BorderRadius.circular(16), clipBehavior: Clip.antiAlias,
    child: ListTile(
      leading: Icon(icon, color: destructive ? colors.error : colors.primary),
      trailing: Icon(end, color: colors.onSurfaceVariant),
      title: Text(title, style: TextStyle(
          color: destructive ? colors.error : colors.onSurface, fontWeight: FontWeight.w600)),
      subtitle: Text(caption, style: TextStyle(color: colors.onSurfaceVariant)),
      onTap: tap,
    ),
  );

  Widget banner(String text, bool error) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: error ? colors.errorContainer : colors.primaryContainer,
      borderRadius: BorderRadius.circular(14),
    ),
    child: Text(text, style: TextStyle(color: error ? colors.onErrorContainer : colors.onPrimaryContainer, height: 1.45)),
  );
}
