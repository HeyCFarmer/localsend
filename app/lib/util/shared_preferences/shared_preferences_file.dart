import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _beautyEncoder = JsonEncoder.withIndent('  ');
const _encoder = JsonEncoder();

/// Custom implementation of SharedPreferencesStorePlatform
/// that uses a custom file.
class SharedPreferencesFile extends SharedPreferencesStorePlatform {
  final File _file;
  final bool beautify;

  SharedPreferencesFile({
    required String filePath,
    this.beautify = false,
  }) : _file = File(filePath);

  late final Map<String, Object> _cache = _getAll();

  bool exists() {
    return _file.existsSync();
  }

  String getPath() {
    return _file.path;
  }

  @override
  Future<bool> clear() {
    // The cache has to be dropped as well: every later write serialises the
    // whole cache back to the file, so a stale cache would resurrect the
    // device identity, the show token, the receive PIN and the favourites
    // that were just deleted.
    _cache.clear();
    _write({});
    return Future.value(true);
  }

  @override
  Future<Map<String, Object>> getAll() async {
    return _cache;
  }

  Map<String, Object> _getAll() {
    if (!_file.existsSync()) {
      _file.createSync(recursive: true);
    }

    try {
      return json.decode(_file.readAsStringSync()).cast<String, Object>();
    } catch (e) {
      return {};
    }
  }

  @override
  Future<bool> remove(String key) {
    _cache.remove(key);
    _write(_cache);
    return Future.value(true);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    _cache[key] = value;
    _write(_cache);
    return Future.value(true);
  }

  void _write(Map<String, dynamic> data) {
    // The store holds the device's TLS private key, the show token and the
    // receive PIN: it must not be readable by other local users.
    if (!_file.existsSync()) {
      _file.createSync(recursive: true);
    }

    _file.writeAsStringSync((beautify ? _beautyEncoder : _encoder).convert(data));

    // Keep the file owner-only: it holds the device's TLS private key, the
    // show token and the receive PIN.
    if (!Platform.isWindows) {
      try {
        Process.runSync('chmod', ['600', _file.path]);
      } catch (e) {
        // Not fatal: the store still works, it is just less protected.
      }
    }
  }
}
