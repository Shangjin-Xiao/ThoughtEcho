import 'dart:async';
import 'dart:typed_data';

class PlatformHelper {
  static bool get isAndroid => false;
  static bool get isIOS => false;
  static bool get isWindows => false;
  static bool get isMacOS => false;
  static bool get isLinux => false;

  static bool get is64BitProcess => false;
  static int get pointerBits => 32;

  static Future<T> withCrossIsolateLock<T>(
    String lockName,
    Future<T> Function() action, {
    String? customLockFilePath,
    Duration staleLockTimeout = const Duration(seconds: 60),
    Duration acquireTimeout = const Duration(seconds: 180),
  }) =>
      action();

  static Future<String> getCpuArchitecture() async {
    return 'web';
  }

  static Future<String?> readAndroidSystemTimeZone() async {
    return null;
  }

  static Future<({int size, int modifiedMicroseconds})?> statFileIfExists(
    String filePath,
  ) async {
    return null;
  }

  static Future<Uint8List?> readFileBytesIfExists(String filePath) async {
    return null;
  }

  static Future<bool> archiveOrWipeMmkvFile(
    String mmkvFilePath, {
    required bool wipePlaintext,
  }) async {
    return false;
  }

  static Future<List<String>> resolveCandidateMmkvFiles({
    List<String>? customPaths,
  }) async {
    return customPaths ?? const [];
  }

  static Future<bool> hasPopulatedThoughtEchoDatabase({
    List<String>? customDbPaths,
    String? customDataDirectoryPath,
  }) async {
    return false;
  }
}
