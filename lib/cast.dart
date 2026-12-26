import 'dart:convert';

import 'package:flutter/services.dart';

typedef Json = Map<String, dynamic>;

bool isLocalIp(String ip) {
  final fields = ip.split('.');
  if (fields.length != 4) return false;
  final parts = <int>[];
  for (final field in fields) {
    final number = int.tryParse(field);
    if (number == null || '$number' != field || number < 0 || number > 255) {
      return false;
    }
    parts.add(number);
  }
  final a = parts[0], b = parts[1];
  return a == 10 ||
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 169 && b == 254);
}

int? _number(Object? v) => v is int ? v : v is String ? int.tryParse(v) : null;

String _text(Object? v) => v is String ? v : '';

class Device {
  final String ip;
  final String fingerprint;
  final Json info;
  Device(this.ip, this.fingerprint, this.info);

  String get key => _text(info['public_key']);
  String get name => _text(info['name']);
  String get model {
    final details = info['device_info'];
    final nested = details is Map ? _text(details['model_name']) : '';
    return nested.isEmpty ? _text(info['model_name']) : nested;
  }
  String get label => name.isNotEmpty ? name : model.isNotEmpty ? model : 'Cast device';
  String get ssid => _text(info['ssid']);

  // Use device identity fields only. A Chromecast can be named "Home Mini".
  Iterable<Map<Object?, Object?>> get _descriptions sync* {
    yield info;
    final nested = info['device_info'];
    if (nested is Map) yield nested;
  }

  bool get _rulesOutSpeaker => _descriptions.any((row) {
    final caps = row['capabilities'];
    return caps is Map && (caps['bluetooth_supported'] == false ||
        caps['bluetooth_audio_sink_supported'] == false ||
        caps['audio_supported'] == false);
  });

  bool get needsModelCheck => !_rulesOutSpeaker && _descriptions.every((row) =>
      _text(row['model_name']).trim().isEmpty &&
      _text(row['product_name']).trim().isEmpty);

  bool get canPairSpeaker => isHomeMini && !_rulesOutSpeaker;

  bool get isHomeMini {
    var identified = false;
    for (final row in _descriptions) {
      final model = _text(row['model_name']).trim().toLowerCase();
      final product = _text(row['product_name']).trim().toLowerCase();
      if (model.isNotEmpty && model != 'google home mini' && model != 'home mini') {
        return false;
      }
      // The first-generation Home Mini reports the product code "mushroom".
      if (product.isNotEmpty && product != 'mushroom') return false;
      if (model.isNotEmpty || product.isNotEmpty) identified = true;
    }
    return identified;
  }
}

class PairedDevice {
  final String name;
  final String? macAddress;
  const PairedDevice._(this.name, this.macAddress);

  static final _address = RegExp(r'^[0-9a-f]{2}(:[0-9a-f]{2}){5}$', caseSensitive: false);

  static List<PairedDevice> parse(Object? data) {
    if (data is! List) throw const FormatException('Expected a list of paired devices.');
    final devices = <PairedDevice>[];
    final seen = <String>{};
    for (final row in data) {
      if (row is! Json) throw const FormatException('Invalid entry in the paired device list.');
      final name = _text(row['name']).trim();
      final address = _text(row['mac_address']);
      final valid = _address.hasMatch(address);
      if (valid && !seen.add(address.toUpperCase())) continue;
      // Keep entries without a usable address visible, but never offer removal.
      devices.add(PairedDevice._(name.isEmpty ? 'Unnamed device' : name, valid ? address : null));
    }
    return devices;
  }
}

class Wifi {
  final String ssid;
  final int auth;
  final int cipher;
  final int? signal;
  const Wifi(this.ssid, this.auth, this.cipher, [this.signal]);

  static List<Wifi> parse(Object? data) {
    if (data is! List) throw const FormatException('Expected a Wi-Fi scan list.');
    final groups = <(String, int, int), Wifi>{};
    for (final row in data.whereType<Json>()) {
      final ssid = _text(row['ssid']);
      final auth = _number(row['wpa_auth']);
      final cipher = _number(row['wpa_cipher']);
      final signal = _number(row['signal_level'] ?? row['rssi']);
      if (ssid.isEmpty || auth == null || cipher == null) continue;
      final id = (ssid, auth, cipher);
      if (!groups.containsKey(id) || (signal ?? -9999) > (groups[id]?.signal ?? -9999)) {
        groups[id] = Wifi(ssid, auth, cipher, signal);
      }
    }
    return groups.values.toList()
      ..sort((a, b) => (b.signal ?? -9999).compareTo(a.signal ?? -9999));
  }

  Json command(String encrypted) => {
    'ssid': ssid, 'wpa_auth': auth, 'wpa_cipher': cipher, 'enc_passwd': encrypted,
  };
}

class SavedWifi {
  final String ssid;
  final int id;
  const SavedWifi(this.ssid, this.id);
}

class SaveReport {
  final int attempts;
  final bool newlyListed;
  const SaveReport(this.attempts, this.newlyListed);
}

class NightSchedule {
  const NightSchedule({this.start = 20, this.end = 8});
  final int start, end;
  static const _days = [0, 1, 2, 3, 4, 5, 6];

  int get hours => (end - start) % 24;
  bool get overnight => end < start;
  bool get valid => start >= 0 && start < 24 && end >= 0 && end < 24 && start != end;

  // Only prefill a schedule the editor can represent exactly.
  static NightSchedule? fromInfo(Json info) {
    final params = info['night_mode_params'];
    if (params is! Map) return null;
    final windows = params['windows'];
    if (windows is! List || windows.length != 1) return null;
    final window = windows.single;
    if (window is! Map) return null;
    final days = window['days'];
    if (days is! List || days.length != 7 || !_days.every(days.contains)) return null;
    final start = window['start_hour'];
    final length = window['length_hours'];
    if (start is! num || start < 0 || start >= 24 || start % 1 != 0 ||
        length is! num || length < 1 || length >= 24 || length % 1 != 0) {
      return null;
    }
    return NightSchedule(start: start.toInt(), end: (start + length).toInt() % 24);
  }

  Json command() {
    if (!valid) throw const FormatException('Choose two different hours from 00 to 23.');
    return {
      'enabled': true, 'do_not_disturb': true, 'led_brightness': 0,
      'volume': 0, 'demo_to_user': false,
      'windows': [
        {'length_hours': hours, 'days': _days, 'start_hour': start}
      ],
    };
  }
}

class CastApi {
  static const _channel = MethodChannel('org.localcast/setup');
  static const scanTime = Duration(seconds: 20);

  Future<void> wifiSettings() => _channel.invokeMethod<void>('wifiSettings');
  Future<void> close() => _channel.invokeMethod<void>('close');

  Future<Device> open(String ip) async {
    if (!isLocalIp(ip)) throw const FormatException('Enter a local IPv4 address.');
    final result = await _channel.invokeMapMethod<String, String>('open', {'ip': ip});
    if (result == null || result['fingerprint'] == null) {
      throw const FormatException('Missing device identity.');
    }
    return _device(ip, result['fingerprint']!, result['info'] ?? '');
  }

  Device _device(String ip, String fingerprint, String body) {
    final info = jsonDecode(body);
    if (info is! Json) throw const FormatException('Expected a device information object.');
    return Device(ip, fingerprint, info);
  }

  Future<String> _request(String path, [Json? json]) async {
    return await _channel.invokeMethod<String>('request', {
      'operation': path, 'body': json == null ? null : jsonEncode(json),
    }) ?? '';
  }

  Future<Device> refresh(Device old) async =>
      _device(old.ip, old.fingerprint, await _request('eureka_info'));

  // Only for the optional model check. Never replace the setup response
  // (which holds the public key and Wi-Fi information) with this subset.
  Future<Device> checkModel(Device current) async {
    if (!current.needsModelCheck) return current;
    final body = await _request('eureka_info?options=detail&params=device_info');
    return _device(current.ip, current.fingerprint, body);
  }

  Map<String, String> _bluetoothArgs(Device speaker, String token) {
    if (!speaker.canPairSpeaker) {
      throw const FormatException('Bluetooth pairing requires a Google Home Mini.');
    }
    return {
      'fingerprint': speaker.fingerprint,
      if (token.trim().isNotEmpty) 'token': token.trim(),
    };
  }

  Future<bool> speakerDiscoverable(Device speaker, {String token = ''}) async {
    final raw = await _channel.invokeMethod<String>(
        'bluetoothStatus', _bluetoothArgs(speaker, token));
    final status = jsonDecode(raw ?? '');
    // scanning_enabled describes the Mini looking for other speakers.
    final enabled = status is Json ? status['discovery_enabled'] : null;
    if (enabled is! bool) throw const FormatException('Missing Bluetooth discovery status.');
    return enabled;
  }

  Future<void> setSpeakerPairing(Device speaker, bool enabled, {String token = ''}) async {
    await _channel.invokeMethod<void>('bluetoothDiscovery', {
      ..._bluetoothArgs(speaker, token),
      'enabled': enabled,
    });
  }

  Future<List<PairedDevice>> pairedDevices(Device speaker, {String token = ''}) async {
    final raw = await _channel.invokeMethod<String>(
        'bluetoothPaired', _bluetoothArgs(speaker, token));
    return PairedDevice.parse(jsonDecode(raw ?? ''));
  }

  Future<void> forgetPairedDevice(Device speaker, PairedDevice item, {String token = ''}) async {
    final address = item.macAddress;
    if (address == null) throw const FormatException('Missing Bluetooth address.');
    await _channel.invokeMethod<void>('bluetoothForget', {
      ..._bluetoothArgs(speaker, token),
      'macAddress': address,
    });
  }

  Future<List<Wifi>> scan() async {
    await _request('scan_wifi');
    await Future<void>.delayed(scanTime);
    return Wifi.parse(jsonDecode(await _request('scan_results')));
  }

  Future<String> _encrypt(Device device, String password) async {
    if (device.key.trim().isEmpty || password.isEmpty) {
      throw const FormatException('The device key and password are required.');
    }
    final encrypted = await _channel.invokeMethod<String>('encrypt', {
      'key': device.key, 'password': password,
    });
    if (encrypted == null || encrypted.isEmpty) {
      throw const FormatException('Encryption failed. Nothing was sent.');
    }
    return encrypted;
  }

  // Use the cached public key and a fixed, non-secret input. Discard the
  // ciphertext here so this check never sends credentials or changes Wi-Fi.
  Future<void> testEncryption(Device device) async {
    await _encrypt(device, 'Localst import check');
  }

  Future<SaveReport> join(Device device, Wifi network, String password, {
    void Function(int attempt)? onSaveCheck,
  }) async {
    final encrypted = await _encrypt(device, password);
    if (onSaveCheck != null) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'saveProgress') onSaveCheck(call.arguments as int);
        return null;
      });
    }
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('join', {
        'body': jsonEncode(network.command(encrypted)),
      });
      if (result == null || result['attempts'] is! int || result['newlyListed'] is! bool) {
        throw PlatformException(code: 'save_unknown', message: 'No usable save result. Check Saved networks.');
      }
      return SaveReport(result['attempts'] as int, result['newlyListed'] as bool);
    } finally {
      if (onSaveCheck != null) _channel.setMethodCallHandler(null);
    }
  }

  Future<List<SavedWifi>> saved() async {
    final rows = jsonDecode(await _request('configured_networks'));
    if (rows is! List) throw const FormatException('Expected a saved network list.');
    return rows.map((row) {
      if (row is! Json || _number(row['wpa_id']) == null || row['ssid'] is! String) {
        throw const FormatException('Missing saved network name or ID.');
      }
      return SavedWifi(row['ssid'] as String, _number(row['wpa_id'])!);
    }).toList();
  }

  Future<void> forget(SavedWifi item) async {
    await _request('forget_wifi', {'wpa_id': item.id});
  }

  Future<void> reboot() async {
    await _request('reboot', {'params': 'now'});
  }

  Future<void> factoryReset(Device target) async {
    await _channel.invokeMethod<void>('factoryReset', {
      'ip': target.ip,
      'fingerprint': target.fingerprint,
    });
  }

  Future<void> identity(String name, bool optOut) async {
    if (name.trim().isEmpty && !optOut) {
      throw const FormatException('Enter a name or choose the privacy option.');
    }
    await _request('set_eureka_info', {
      if (name.trim().isNotEmpty) 'name': name.trim(),
      if (optOut) 'opt_in': {'crash': false, 'stats': false, 'opencast': false},
    });
  }

  Future<List<RegionChoice>> supportedLocales() async {
    final options = RegionChoice.parse(jsonDecode(await _request('supported_locales')), locales: true);
    if (options.isEmpty) return options;
    // Android supplies local display names without contacting the Cast device.
    try {
      final names = await _channel.invokeMapMethod<String, String>('regionLabels', {
        'tags': options.map((o) => o.value).toList(),
      });
      if (names == null) return options;
      return options.map((o) => RegionChoice(
        o.value,
        o.label == o.value ? names[o.value] ?? o.label : o.label,
        names['country:${o.country}'],
      )).toList()..sort(RegionChoice.byLabel);
    } on PlatformException {
      return options;
    } on MissingPluginException {
      return options;
    }
  }

  Future<List<RegionChoice>> supportedTimezones() async =>
      RegionChoice.parse(jsonDecode(await _request('supported_timezones')), locales: false);

  Future<void> region(String locale, String country, String zone, int format) async {
    if (locale.trim().isEmpty || !RegExp(r'^[A-Za-z]{2}$').hasMatch(country.trim()) ||
        zone.trim().isEmpty) {
      throw const FormatException('Enter a locale, two-letter country and time zone.');
    }
    await _request('set_eureka_info', {
      'settings': {
        'locale': locale.trim(), 'country_code': country.trim().toUpperCase(),
        'time_format': format, 'timezone': zone.trim(),
      }
    });
  }

  Future<void> night(bool enable, {NightSchedule schedule = const NightSchedule()}) async {
    await _request('assistant/set_night_mode_params',
        enable ? schedule.command() : {'enabled': false});
  }
}

class RegionChoice {
  final String value;
  final String label;
  final String? countryName;
  const RegionChoice(this.value, this.label, [this.countryName]);

  // An optional *trailing* two-letter country leaves script subtags intact.
  static final _country = RegExp(r'-([a-zA-Z]{2})$');
  static final _localeTag = RegExp(r'^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$');
  static final _zoneId = RegExp(r'^[a-zA-Z][a-zA-Z0-9_+.-]*(/[a-zA-Z0-9_+.-]+)*$');
  String? get country => _country.firstMatch(value)?.group(1)?.toUpperCase();
  String get language => value.replaceFirst(_country, '');

  static int byLabel(RegionChoice a, RegionChoice b) =>
      a.label.toLowerCase().compareTo(b.label.toLowerCase());

  static List<RegionChoice> countries(List<RegionChoice> locales) {
    final choices = <String, RegionChoice>{};
    for (final option in locales) {
      final code = option.country;
      if (code != null) choices[code] = RegionChoice(code, option.countryName ?? code);
    }
    return choices.values.toList()..sort(byLabel);
  }

  static List<RegionChoice> parse(Object? data, {required bool locales}) {
    if (data is! List) return [];
    final key = locales ? 'locale' : 'timezone';
    final choices = <String, RegionChoice>{};
    for (final row in data) {
      final raw = _text(row is Map ? row[key] : row).trim();
      if (raw.isEmpty) continue;
      final value = locales ? raw.replaceAll('_', '-') : raw;
      if (!(locales ? _localeTag : _zoneId).hasMatch(value)) continue;
      var label = row is Map ? _text(row['display_string']).trim() : '';
      if (label.isEmpty) label = locales ? value : value.split('/').last.replaceAll('_', ' ');
      choices.putIfAbsent(value.toLowerCase(), () => RegionChoice(value, label));
    }
    return choices.values.toList()..sort(byLabel);
  }
}
