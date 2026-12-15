import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'app_logger.dart';
import 'package:sqflite/sqflite.dart' as sqflite_core;

/// 数据库平台初始化工具类
/// 统一在 Windows、Android、iOS 三端配置随包 sqflite_common_ffi + sqlite3_flutter_libs，
/// 确保全平台使用内置启用 FTS5（trigram 分词器）的现代 SQLite 引擎，且只初始化一次。
class DatabasePlatformInit {
  static bool _isInitialized = false;
  static sqflite_core.DatabaseFactory? _originalFactory;

  /// 判断当前桌面/移动平台是否应启用随包 SQLite FFI 工厂。
  @visibleForTesting
  static bool shouldUseBundledFfi({
    required bool isWindows,
    required bool isAndroid,
    required bool isIOS,
  }) =>
      isWindows || isAndroid || isIOS;

  /// 初始化数据库平台支持
  /// 在 Windows、Android、iOS 三端统一切换为随包 FFI 工厂。
  static void initialize() {
    if (_isInitialized) {
      logDebug('数据库平台已初始化，跳过重复初始化', source: 'DatabasePlatformInit');
      return;
    }

    if (shouldUseBundledFfi(
      isWindows: Platform.isWindows,
      isAndroid: Platform.isAndroid,
      isIOS: Platform.isIOS,
    )) {
      try {
        _originalFactory ??= databaseFactory;
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        logInfo(
          '${Platform.operatingSystem} 平台随包 SQLite FFI 数据库工厂初始化成功',
          source: 'DatabasePlatformInit',
        );
      } catch (e) {
        logError(
          '${Platform.operatingSystem} 平台 FFI 初始化失败: $e',
          error: e,
          source: 'DatabasePlatformInit',
        );
        rethrow;
      }
    }

    _isInitialized = true;
  }

  /// 检查是否已初始化
  static bool get isInitialized => _isInitialized;

  /// 重置初始化状态（仅用于测试）
  @visibleForTesting
  static void resetForTesting() {
    _isInitialized = false;
    if (_originalFactory != null) {
      databaseFactory = _originalFactory!;
      _originalFactory = null;
    }
  }
}
