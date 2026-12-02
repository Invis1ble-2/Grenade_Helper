import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

import 'settings/desktop_settings_storage.dart';
import 'settings/hotkey_models.dart';

export 'settings/hotkey_models.dart'
    show HotkeyConfig, HotkeyAction, HotkeyConflictException;

class SettingsService implements Listenable {
  static const String _keyHotkeys = 'desktop_hotkeys';
  static const String _keyOverlayOpacity = 'overlay_opacity';
  static const String _keyOverlaySize = 'overlay_size';
  static const String _keyCloseToTray = 'close_to_tray';
  static const String _keyOverlayX = 'overlay_x';
  static const String _keyOverlayY = 'overlay_y';
  static const String _keyThemeMode = 'theme_mode';
  static const String _keyMarkerMoveMode = 'marker_move_mode';
  static const String _keyGrenadeCreateMode = 'grenade_create_mode';
  static const String _keyShowMapGrenadeList = 'show_map_grenade_list';
  static const String _keyHighDensityClusterMode = 'high_density_cluster_mode';
  static const String _keyMapMarkerUseEmoji = 'map_marker_use_emoji';
  static const String _keyJoystickOpacity = 'joystick_opacity';
  static const String _keyJoystickSpeed = 'joystick_speed';
  static const String _keyOverlayNavSpeed = 'overlay_nav_speed';
  static const String _keyDataPath = 'custom_data_path';
  static const String _keyLaunchCount = 'app_launch_count';
  static const String _keyDonationDialogShown = 'donation_dialog_shown';
  static const String _keyMapLineColor = 'map_line_color';
  static const String _keyMapLineOpacity = 'map_line_opacity';
  static const String _keyImpactAreaOpacity = 'impact_area_opacity';

  SharedPreferences? _prefs;
  Map<String, dynamic> _cache = {};
  Map<String, dynamic> _lastPersistedCache = {};
  final Map<String, int> _keyWriteVersions = {};
  File? _settingsFile;
  String? _customDataPath;
  bool _startedWithCustomDataPath = false;
  bool _syncPendingSettings = false;
  int _writeVersion = 0;
  int _customDataPathWriteVersion = 0;
  final Set<VoidCallback> _listeners = <VoidCallback>{};

  @visibleForTesting
  static bool? debugIsDesktopOverride;

  static bool get isDesktop =>
      debugIsDesktopOverride ??
      (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @override
  void addListener(VoidCallback listener) {
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void _notifyListeners() {
    if (_listeners.isEmpty) return;
    for (final listener in List<VoidCallback>.of(_listeners)) {
      if (_listeners.contains(listener)) {
        listener();
      }
    }
  }

  Future<void> init() async {
    if (isDesktop) {
      final dataPath = await getDataPathBeforeInit();
      final dataDir = Directory(dataPath);
      if (!await dataDir.exists()) {
        await dataDir.create(recursive: true);
      }
      _settingsFile = File(path.join(dataPath, 'settings.json'));
      await DesktopSettingsStorage.migrateLegacySettingsFileToDataDir(
        _settingsFile,
      );
      _cache = await DesktopSettingsStorage.loadSettingsFile(_settingsFile!);
      _cache.remove(_keyDataPath);
      _lastPersistedCache = Map<String, dynamic>.from(_cache);
      _keyWriteVersions.clear();
      _customDataPath =
          await DesktopSettingsStorage.readCustomDataPathFromConfigFile();
      _startedWithCustomDataPath =
          _customDataPath != null && _customDataPath!.trim().isNotEmpty;
      _syncPendingSettings = false;
      await DesktopSettingsStorage.migrateFromSharedPreferences(
        cache: _cache,
        settingsFile: _settingsFile,
        readers: {
          _keyHotkeys: (p) => p.getString(_keyHotkeys),
          _keyOverlayOpacity: (p) => p.getDouble(_keyOverlayOpacity),
          _keyOverlaySize: (p) => p.getInt(_keyOverlaySize),
          _keyCloseToTray: (p) => p.getBool(_keyCloseToTray),
          _keyOverlayX: (p) => p.getDouble(_keyOverlayX),
          _keyOverlayY: (p) => p.getDouble(_keyOverlayY),
          _keyThemeMode: (p) => p.getInt(_keyThemeMode),
          _keyOverlayNavSpeed: (p) => p.getInt(_keyOverlayNavSpeed),
          _keyLaunchCount: (p) => p.getInt(_keyLaunchCount),
          _keyDonationDialogShown: (p) => p.getBool(_keyDonationDialogShown),
          _keyMapLineColor: (p) => p.getInt(_keyMapLineColor),
          _keyMapLineOpacity: (p) => p.getDouble(_keyMapLineOpacity),
          _keyImpactAreaOpacity: (p) => p.getDouble(_keyImpactAreaOpacity),
          _keyHighDensityClusterMode: (p) =>
              p.getBool(_keyHighDensityClusterMode),
        },
      );
      _lastPersistedCache = Map<String, dynamic>.from(_cache);
    } else {
      _prefs = await SharedPreferences.getInstance();
    }
    _notifyListeners();
  }

  Future<void> _saveEntries(Map<String, dynamic> updates) async {
    final writeVersion = ++_writeVersion;
    for (final entry in updates.entries) {
      _keyWriteVersions[entry.key] = writeVersion;
      if (entry.value == null) {
        _cache.remove(entry.key);
      } else {
        _cache[entry.key] = entry.value;
      }
    }
    final file = _settingsFile;
    if (file == null) return;
    try {
      final saved =
          await DesktopSettingsStorage.saveSettingsEntries(file, updates);
      _lastPersistedCache = Map<String, dynamic>.from(saved);
      if (_writeVersion == writeVersion) {
        _cache = saved;
      }
    } catch (_) {
      // 仅回滚仍由本次写持有的键，避免覆盖更新的并发写结果
      for (final key in updates.keys) {
        if (_keyWriteVersions[key] != writeVersion) continue;
        if (_lastPersistedCache.containsKey(key)) {
          _cache[key] = _lastPersistedCache[key];
        } else {
          _cache.remove(key);
        }
      }
      rethrow;
    }
    await _syncPendingSettingsFile(file, updates);
  }

  Future<void> _syncPendingSettingsFile(
    File activeFile,
    Map<String, dynamic> updates,
  ) async {
    if (!_syncPendingSettings) return;
    try {
      final customPath = _customDataPath?.trim();
      final String pendingDirPath;
      if (customPath != null && customPath.isNotEmpty) {
        pendingDirPath = customPath;
      } else if (_startedWithCustomDataPath) {
        pendingDirPath = await getDefaultDataPath();
      } else {
        // 启动时即使用默认目录且当前未配置自定义路径，无需重复解析默认目录
        return;
      }
      if (_normalizeDirPath(pendingDirPath) ==
          _normalizeDirPath(activeFile.parent.path)) {
        return;
      }
      // 目标目录存在即可同步，允许首启无 settings.json 迁移后创建并落盘
      if (!await Directory(pendingDirPath).exists()) return;
      final pendingSettingsFile =
          File(path.join(pendingDirPath, 'settings.json'));
      await DesktopSettingsStorage.saveSettingsEntries(
        pendingSettingsFile,
        updates,
      );
    } catch (e) {
      debugPrint('[Settings] Error syncing pending settings file: $e');
    }
  }

  static String _normalizeDirPath(String rawPath) {
    final normalized = path.normalize(Directory(rawPath.trim()).absolute.path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  Future<void> _saveValue(String key, dynamic value) =>
      _saveEntries({key: value});

  int _getInt(String key, int defaultValue) {
    if (isDesktop) {
      final raw = _cache[key];
      if (raw is int) return raw;
      if (raw is num && raw.isFinite) return raw.toInt();
      return defaultValue;
    }
    return _prefs?.getInt(key) ?? defaultValue;
  }

  Future<void> _setInt(String key, int value) async {
    if (isDesktop) {
      await _saveValue(key, value);
    } else {
      _writeVersion++;
      await _prefs?.setInt(key, value);
    }
    _notifyListeners();
  }

  double _getDouble(String key, double defaultValue) {
    if (isDesktop) {
      final raw = _cache[key];
      if (raw is num && raw.isFinite) return raw.toDouble();
      return defaultValue;
    }
    return _prefs?.getDouble(key) ?? defaultValue;
  }

  double? _getNullableDouble(String key) {
    if (isDesktop) {
      final raw = _cache[key];
      if (raw is num && raw.isFinite) return raw.toDouble();
      return null;
    }
    return _prefs?.getDouble(key);
  }

  Future<void> _setDouble(String key, double value) async {
    if (!value.isFinite) return;
    if (isDesktop) {
      await _saveValue(key, value);
    } else {
      _writeVersion++;
      await _prefs?.setDouble(key, value);
    }
    _notifyListeners();
  }

  bool _getBool(String key, bool defaultValue) {
    if (isDesktop) {
      final raw = _cache[key];
      if (raw is bool) return raw;
      return defaultValue;
    }
    return _prefs?.getBool(key) ?? defaultValue;
  }

  Future<void> _setBool(String key, bool value) async {
    if (isDesktop) {
      await _saveValue(key, value);
    } else {
      _writeVersion++;
      await _prefs?.setBool(key, value);
    }
    _notifyListeners();
  }

  Future<void> reload() async {
    final startVersion = _writeVersion;
    if (isDesktop) {
      final file = _settingsFile;
      final loadedCache = file != null
          ? await DesktopSettingsStorage.loadSettingsFile(file)
          : null;
      final loadedCustomDataPath =
          await DesktopSettingsStorage.readCustomDataPathFromConfigFile();
      // 读盘期间若有更新的写入，丢弃过时快照避免内存状态回滚
      if (_writeVersion != startVersion) return;
      if (loadedCache != null) {
        _cache = loadedCache;
        _cache.remove(_keyDataPath);
        _lastPersistedCache = Map<String, dynamic>.from(_cache);
        _keyWriteVersions.clear();
      }
      _customDataPath = loadedCustomDataPath;
    } else {
      await _prefs?.reload();
      if (_writeVersion != startVersion) return;
    }
    _notifyListeners();
  }

  Map<HotkeyAction, HotkeyConfig> getHotkeys() {
    final defaults = defaultHotkeyBindings();
    try {
      final Object? raw =
          isDesktop ? _cache[_keyHotkeys] : _prefs?.getString(_keyHotkeys);
      final Map<dynamic, dynamic>? decodedMap;
      if (raw is Map) {
        decodedMap = raw;
      } else if (raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        decodedMap = decoded is Map ? decoded : null;
      } else {
        return defaults;
      }
      if (decodedMap == null) return defaults;
      final result = <HotkeyAction, HotkeyConfig>{};
      for (final action in HotkeyAction.values) {
        result[action] = HotkeyConfig.tryFromJson(decodedMap[action.name]) ??
            defaults[action]!;
      }
      return result;
    } catch (_) {
      return defaults;
    }
  }

  Future<void> saveHotkey(HotkeyAction action, HotkeyConfig config) async {
    final hotkeys = getHotkeys();
    for (final entry in hotkeys.entries) {
      if (entry.key == action) continue;
      if (entry.value.conflictsWith(config)) {
        throw HotkeyConflictException(
          action: action,
          conflictingAction: entry.key,
          config: config,
        );
      }
    }

    hotkeys[action] = config;
    final json = <String, dynamic>{
      for (final entry in hotkeys.entries) entry.key.name: entry.value.toJson(),
    };
    final encoded = jsonEncode(json);

    if (isDesktop) {
      await _saveValue(_keyHotkeys, encoded);
    } else {
      _writeVersion++;
      await _prefs?.setString(_keyHotkeys, encoded);
    }
    _notifyListeners();
  }

  Future<void> resetHotkeys() async {
    if (isDesktop) {
      await _saveValue(_keyHotkeys, null);
    } else {
      _writeVersion++;
      await _prefs?.remove(_keyHotkeys);
    }
    _notifyListeners();
  }

  double getOverlayOpacity() => _getDouble(_keyOverlayOpacity, 0.9);
  Future<void> setOverlayOpacity(double value) =>
      _setDouble(_keyOverlayOpacity, value);

  int getOverlaySize() => _getInt(_keyOverlaySize, 1);
  Future<void> setOverlaySize(int value) => _setInt(_keyOverlaySize, value);

  bool getCloseToTray() => _getBool(_keyCloseToTray, true);
  Future<void> setCloseToTray(bool value) => _setBool(_keyCloseToTray, value);

  double? getOverlayX() => _getNullableDouble(_keyOverlayX);
  double? getOverlayY() => _getNullableDouble(_keyOverlayY);

  Future<void> setOverlayPosition(double x, double y) async {
    if (!x.isFinite || !y.isFinite) return;
    if (isDesktop) {
      await _saveEntries({_keyOverlayX: x, _keyOverlayY: y});
    } else {
      _writeVersion++;
      await _prefs?.setDouble(_keyOverlayX, x);
      await _prefs?.setDouble(_keyOverlayY, y);
    }
    _notifyListeners();
  }

  (double width, double height) getOverlaySizePixels() =>
      calculateSizePixels(getOverlaySize());

  static (double width, double height) calculateSizePixels(int sizeIndex) {
    return switch (sizeIndex) {
      0 => (500.0, 800.0),
      2 => (600.0, 950.0),
      _ => (550.0, 850.0),
    };
  }

  int getOverlayNavSpeed() => _getInt(_keyOverlayNavSpeed, 3);
  Future<void> setOverlayNavSpeed(int value) =>
      _setInt(_keyOverlayNavSpeed, value);

  int getThemeMode() => _getInt(_keyThemeMode, 2);
  Future<void> setThemeMode(int value) => _setInt(_keyThemeMode, value);

  int getMarkerMoveMode() => _getInt(_keyMarkerMoveMode, 0);
  Future<void> setMarkerMoveMode(int value) =>
      _setInt(_keyMarkerMoveMode, value);

  int getGrenadeCreateMode() => _getInt(_keyGrenadeCreateMode, 0);
  Future<void> setGrenadeCreateMode(int value) =>
      _setInt(_keyGrenadeCreateMode, value);

  bool getShowMapGrenadeList() => _getBool(_keyShowMapGrenadeList, false);
  Future<void> setShowMapGrenadeList(bool value) =>
      _setBool(_keyShowMapGrenadeList, value);

  bool getHighDensityClusterMode() =>
      _getBool(_keyHighDensityClusterMode, true);
  Future<void> setHighDensityClusterMode(bool value) =>
      _setBool(_keyHighDensityClusterMode, value);

  bool getMapMarkerUseEmoji() => _getBool(_keyMapMarkerUseEmoji, false);
  Future<void> setMapMarkerUseEmoji(bool value) =>
      _setBool(_keyMapMarkerUseEmoji, value);

  double getJoystickOpacity() => _getDouble(_keyJoystickOpacity, 0.8);
  Future<void> setJoystickOpacity(double value) =>
      _setDouble(_keyJoystickOpacity, value);

  int getJoystickSpeed() => _getInt(_keyJoystickSpeed, 3);
  Future<void> setJoystickSpeed(int value) => _setInt(_keyJoystickSpeed, value);

  int getLaunchCount() => _getInt(_keyLaunchCount, 0);

  Future<int> incrementLaunchCount() async {
    final count = getLaunchCount() + 1;
    await _setInt(_keyLaunchCount, count);
    return count;
  }

  bool isDonationDialogShown() => _getBool(_keyDonationDialogShown, false);
  Future<void> setDonationDialogShown() =>
      _setBool(_keyDonationDialogShown, true);

  int getMapLineColor() => _getInt(_keyMapLineColor, 0xFFE040FB);
  Future<void> setMapLineColor(int value) => _setInt(_keyMapLineColor, value);

  double getMapLineOpacity() => _getDouble(_keyMapLineOpacity, 0.6);
  Future<void> setMapLineOpacity(double value) =>
      _setDouble(_keyMapLineOpacity, value);

  double getImpactAreaOpacity() => _getDouble(_keyImpactAreaOpacity, 0.4);
  Future<void> setImpactAreaOpacity(double value) =>
      _setDouble(_keyImpactAreaOpacity, value);

  String? getCustomDataPath() {
    if (isDesktop) {
      return _customDataPath;
    }
    return _prefs?.getString(_keyDataPath);
  }

  Future<void> setCustomDataPath(
    String? customPath, {
    bool syncPendingSettings = false,
  }) async {
    final trimmed = customPath?.trim();
    final normalizedPath =
        (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    debugPrint('[Settings] setCustomDataPath called with: $normalizedPath');
    final pathWriteVersion = ++_customDataPathWriteVersion;
    _writeVersion++;
    if (isDesktop) {
      await DesktopSettingsStorage.writeCustomDataPathToConfigFile(
        normalizedPath,
      );
      if (_customDataPathWriteVersion == pathWriteVersion) {
        _customDataPath = normalizedPath;
        _syncPendingSettings = syncPendingSettings;
      }
    } else {
      if (normalizedPath == null) {
        await _prefs?.remove(_keyDataPath);
      } else {
        await _prefs?.setString(_keyDataPath, normalizedPath);
      }
      if (_customDataPathWriteVersion == pathWriteVersion) {
        _syncPendingSettings = syncPendingSettings;
      }
    }
    _notifyListeners();
  }

  static Future<String> getDefaultDataPath() =>
      DesktopSettingsStorage.getDefaultDataPath();

  Future<String> getEffectiveDataPath() async {
    if (isDesktop) {
      final customPath = _customDataPath?.trim();
      if (customPath != null && customPath.isNotEmpty) {
        return customPath;
      }
      final configPath =
          (await DesktopSettingsStorage.readCustomDataPathFromConfigFile())
              ?.trim();
      if (configPath != null && configPath.isNotEmpty) {
        _customDataPath = configPath;
        return configPath;
      }
    }
    return getDefaultDataPath();
  }

  static Future<String> getDataPathBeforeInit() =>
      DesktopSettingsStorage.getDataPathBeforeInit();

  static Future<void> copyDirectory(
    Directory source,
    Directory destination,
  ) =>
      DesktopSettingsStorage.copyDirectory(source, destination);

  static Future<void> moveData(String fromPath, String toPath) =>
      DesktopSettingsStorage.moveData(fromPath, toPath);
}
