import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../utils/app_logger.dart';
import '../utils/path_security_utils.dart';
import 'assistant_data_sync_service.dart';
import 'media_sync_manifest.dart';

/// 备份文件后台处理器
///
/// ZIP 条目使用流式磁盘 I/O，JSON 解码移至后台 isolate。
/// JSON 结果仍会完整驻留内存，不属于增量 JSON 解析。
class StreamingBackupProcessor {
  /// 在后台 isolate 解析 JSON 备份文件，避免阻塞 UI isolate。
  static Future<Map<String, dynamic>> parseJsonBackupStreaming(
    String filePath, {
    Function(String status)? onStatusUpdate,
    bool Function()? shouldCancel,
  }) async {
    onStatusUpdate?.call('正在解析备份文件...');

    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('备份文件不存在: $filePath');
    }

    final fileSize = await file.length();
    logDebug('备份文件大小: ${(fileSize / 1024 / 1024).toStringAsFixed(2)}MB');

    if (shouldCancel?.call() == true) {
      throw Exception('操作已取消');
    }
    onStatusUpdate?.call('正在后台解析JSON数据...');

    try {
      final result = await Isolate.run(
        () async => await _decodeJsonFile(filePath),
      );
      if (shouldCancel?.call() == true) {
        throw Exception('操作已取消');
      }
      return result;
    } catch (e) {
      throw Exception('JSON解析失败: $e');
    }
  }

  static Future<Map<String, dynamic>> _decodeJsonFile(String filePath) async {
    return json.decode(await File(filePath).readAsString())
        as Map<String, dynamic>;
  }

  /// 流式处理ZIP备份文件
  static Future<Map<String, dynamic>> processZipBackupStreaming(
    String filePath, {
    Function(String status)? onStatusUpdate,
    Function(int current, int total)? onProgress,
    bool Function()? shouldCancel,
    bool extractMediaFiles = true,
    bool validateRestoreSections = false,
  }) async {
    onStatusUpdate?.call('正在处理ZIP备份文件...');

    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('备份文件不存在: $filePath');
    }

    final fileSize = await file.length();
    logDebug('ZIP备份文件大小: ${(fileSize / 1024 / 1024).toStringAsFixed(2)}MB');

    if (shouldCancel?.call() == true) {
      throw Exception('操作已取消');
    }
    onStatusUpdate?.call('正在后台解压并解析备份文件...');
    onProgress?.call(0, 100);

    final appDirectoryPath = extractMediaFiles
        ? (await getApplicationDocumentsDirectory()).path
        : '';
    final map = await Isolate.run(
      () => _decodeZipBackup(
        filePath,
        appDirectoryPath,
        extractMediaFiles,
        validateRestoreSections,
      ),
    );

    if (shouldCancel?.call() == true) {
      throw Exception('操作已取消');
    }
    onProgress?.call(100, 100);
    return map;
  }

  /// 仅解压 ZIP 备份中的受管媒体文件（用于完成前置鉴权与结构校验后再落盘媒体）。
  static Future<void> extractZipMediaStreaming(
    String filePath, {
    Function(int current, int total)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('备份文件不存在: $filePath');
    }

    if (shouldCancel?.call() == true) {
      throw Exception('操作已取消');
    }
    onProgress?.call(0, 100);

    final appDirectoryPath = (await getApplicationDocumentsDirectory()).path;
    await Isolate.run(
      () => _extractZipMediaOnly(filePath, appDirectoryPath),
    );

    if (shouldCancel?.call() == true) {
      throw Exception('操作已取消');
    }
    onProgress?.call(100, 100);
  }

  static Map<String, dynamic> _decodeZipBackup(
    String filePath,
    String appDirectoryPath,
    bool extractMediaFiles,
    bool validateRestoreSections,
  ) {
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final dataFile = _findBackupDataFile(archive);
      if (dataFile == null) {
        throw Exception('备份文件中未找到数据文件 (backup_data.json 或 data.json)');
      }

      final map = _decodeZipJson(dataFile);
      if (validateRestoreSections) {
        AssistantDataSyncService.validateRestorePayload(
          map,
          requireNotesSection: true,
        );
      }

      if (extractMediaFiles) {
        _extractArchiveMediaFiles(archive, dataFile.filename, appDirectoryPath);
      }
      return map;
    } finally {
      inputStream.closeSync();
    }
  }

  static const String shardedManifestEntryName = 'backup_manifest.json';
  static final RegExp shardedEntryNamePattern = RegExp(
    r'^backup_shard_\d+\.json$',
  );

  /// 判断 ZIP 文件是否为多条目分片同步包（含 `backup_manifest.json`）。
  static Future<bool> isShardedZip(String filePath) async {
    try {
      return await Isolate.run(() => _zipContainsShardedManifest(filePath));
    } catch (_) {
      return false;
    }
  }

  /// 在后台 Isolate 读取并校验多条目分片同步包的 `backup_manifest.json`。
  static Future<Map<String, dynamic>> readShardedZipManifest(
    String filePath,
  ) async {
    return Isolate.run(() => _decodeShardedManifestSync(filePath));
  }

  /// 在后台 Isolate 独立解压并解码多条目分片同步包中的单个分片条目（受 32 MiB 单片上限约束）。
  static Future<Map<String, dynamic>> decodeShardedZipEntry(
    String filePath,
    String entryName,
  ) async {
    return Isolate.run(() => _decodeShardedEntrySync(filePath, entryName));
  }

  static bool _isShardedMetadataOrShardEntry(String posixName) {
    return posixName == shardedManifestEntryName ||
        posixName.endsWith('/$shardedManifestEntryName') ||
        shardedEntryNamePattern.hasMatch(posixName) ||
        shardedEntryNamePattern.hasMatch(p.posix.basename(posixName));
  }

  static ZipFile? _findShardedManifestFile(List<ZipFile> archive) {
    for (final file in archive) {
      final posixName = PathSecurityUtils.sanitizeZipEntryName(file.filename);
      if (posixName == shardedManifestEntryName ||
          posixName.endsWith('/$shardedManifestEntryName')) {
        return file;
      }
    }
    return null;
  }

  static ZipFile? _findNamedZipEntry(List<ZipFile> archive, String entryName) {
    final normalizedTarget = PathSecurityUtils.sanitizeZipEntryName(entryName);
    for (final file in archive) {
      final posixName = PathSecurityUtils.sanitizeZipEntryName(file.filename);
      if (posixName == normalizedTarget ||
          p.posix.basename(posixName) == normalizedTarget) {
        return file;
      }
    }
    return null;
  }

  static bool _zipContainsShardedManifest(String filePath) {
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final manifestFile = _findShardedManifestFile(archive);
      if (manifestFile == null ||
          manifestFile.uncompressedSize > _BackupJsonOutput.maxBytes) {
        return false;
      }
      return true;
    } finally {
      inputStream.closeSync();
    }
  }

  static Map<String, dynamic> _decodeShardedManifestSync(String filePath) {
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final manifestFile = _findShardedManifestFile(archive);
      if (manifestFile == null) {
        throw Exception('分片备份缺少 $shardedManifestEntryName');
      }
      return _decodeZipJson(manifestFile);
    } finally {
      inputStream.closeSync();
    }
  }

  static Map<String, dynamic> _decodeShardedEntrySync(
    String filePath,
    String entryName,
  ) {
    if (!shardedEntryNamePattern.hasMatch(entryName)) {
      throw FormatException('非法的分片条目名: $entryName');
    }
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final entryFile = _findNamedZipEntry(archive, entryName);
      if (entryFile == null) {
        throw Exception('分片备份缺少条目: $entryName');
      }
      return _decodeZipJson(entryFile);
    } finally {
      inputStream.closeSync();
    }
  }

  static void _extractZipMediaOnly(String filePath, String appDirectoryPath) {
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final dataFile = _findBackupDataFile(archive);
      final manifestFile = _findShardedManifestFile(archive);
      if (dataFile == null && manifestFile == null) {
        throw Exception('备份文件中未找到数据文件 (backup_data.json 或 data.json)');
      }
      _extractArchiveMediaFiles(
        archive,
        dataFile?.filename ?? manifestFile!.filename,
        appDirectoryPath,
      );
    } finally {
      inputStream.closeSync();
    }
  }

  static ZipFile? _findBackupDataFile(List<ZipFile> archive) {
    for (final file in archive) {
      final posixName = PathSecurityUtils.sanitizeZipEntryName(file.filename);
      if (posixName == 'backup_data.json' ||
          posixName == 'data.json' ||
          posixName.endsWith('/backup_data.json') ||
          posixName.endsWith('/data.json')) {
        return file;
      }
    }
    return null;
  }

  static void _extractArchiveMediaFiles(
    List<ZipFile> archive,
    String dataFilename,
    String appDirectoryPath,
  ) {
    for (final file in archive) {
      if (file.filename == dataFilename) {
        continue;
      }

      try {
        final posixName = PathSecurityUtils.sanitizeZipEntryName(file.filename);
        if (_isShardedMetadataOrShardEntry(posixName)) {
          continue;
        }
        final platformRelativePath = posixName.replaceAll('/', p.separator);
        final safeRelativePath = _normalizeSafeMediaPath(platformRelativePath);
        if (safeRelativePath == null) continue;

        final targetPath = p.join(appDirectoryPath, safeRelativePath);
        PathSecurityUtils.validateExtractionPath(
          targetPath,
          appDirectoryPath,
        );
        // Lexical containment alone cannot prevent writes through links.
        var currentPath = appDirectoryPath;
        for (final segment in p.split(safeRelativePath)) {
          currentPath = p.join(currentPath, segment);
          if (FileSystemEntity.isLinkSync(currentPath)) {
            throw FileSystemException(
              'Symbolic links are not allowed in backup media paths',
              currentPath,
            );
          }
        }
        Directory(p.dirname(targetPath)).createSync(recursive: true);
        final outputStream = OutputFileStream(targetPath);
        try {
          file.decompress(outputStream);
        } finally {
          outputStream.closeSync();
        }
      } catch (e) {
        // 单个媒体文件损坏不应阻断结构化数据还原，但必须记录日志以便排查
        logWarning(
          '媒体文件解压失败 [${file.filename}]: $e',
          source: 'StreamingBackupProcessor',
        );
      }
    }
  }

  static List<ZipFile> _readZipFiles(InputStream input) {
    // ZipDecoder eagerly expands symbolic-link targets, before size checks.
    // Read metadata only and skip links without ever decompressing their data.
    final directory = ZipDirectory()..read(input);
    final files = <ZipFile>[];
    final names = <String>{};
    for (final header in directory.fileHeaders) {
      final file = header.file!;
      final isLink = header.versionMadeBy >> 8 == 3 &&
          (header.externalFileAttributes >> 16) & 0xf000 == 0xa000;
      if (!names.add(file.filename) ||
          isLink ||
          file.filename.endsWith('/') ||
          file.filename.endsWith(r'\')) {
        continue;
      }
      files.add(file);
    }
    return files;
  }

  static Map<String, dynamic> _decodeZipJson(ZipFile file) {
    _BackupJsonOutput.checkSize(file.uncompressedSize);
    final output = _BackupJsonOutput();
    final input = file.getStream(decompress: false);
    switch (file.compressionMethod) {
      case CompressionType.deflate:
        // archive 4.0.9's native decodeStream buffers all expanded chunks.
        // Inflate writes directly to our capped output as bytes are produced.
        Inflate.stream(input, output: output);
      case CompressionType.bzip2:
        BZip2Decoder().decodeStream(input, output);
      case CompressionType.none:
        output.writeStream(input);
    }
    return json.decode(utf8.decode(output.getBytes())) as Map<String, dynamic>;
  }

  /// 检查备份文件类型
  static Future<String> detectBackupType(String filePath) async {
    logDebug('检测备份文件类型: $filePath');
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('文件不存在: $filePath');
    }

    final extension = filePath.toLowerCase().split('.').last;
    logDebug('文件扩展名: $extension');
    if (extension == 'zip') {
      logDebug('根据扩展名识别为ZIP文件');
      return 'zip';
    } else if (extension == 'json') {
      logDebug('根据扩展名识别为JSON文件');
      return 'json';
    } else {
      // 尝试读取文件头判断
      logDebug('扩展名未知，尝试读取文件头判断...');
      final bytes = await file.openRead(0, 4).first;
      if (bytes.length >= 4) {
        logDebug(
          '文件头字节: ${bytes.map((b) => '0x${b.toRadixString(16).padLeft(2, '0')}').join(' ')}',
        );
        // ZIP文件魔数: PK (0x504B)
        if (bytes[0] == 0x50 && bytes[1] == 0x4B) {
          logDebug('根据文件头识别为ZIP文件');
          return 'zip';
        }
        // JSON文件通常以 { 或 [ 开始
        final firstChar = String.fromCharCode(bytes[0]);
        if (firstChar == '{' || firstChar == '[') {
          logDebug('根据文件头识别为JSON文件');
          return 'json';
        }
      }
    }

    throw Exception('无法识别的备份文件格式');
  }

  static String? _normalizeSafeMediaPath(String relativePath) {
    final normalized = p.normalize(relativePath);

    if (normalized.isEmpty || normalized == '.' || normalized == p.separator) {
      return null;
    }

    if (p.isAbsolute(normalized)) {
      return null;
    }

    final segments = p.split(normalized);
    // Reuse the media inventory's folder contract. Never extract databases or
    // other application files, even when their paths are inside Documents.
    if (segments.length < 3 ||
        segments.first != 'media' ||
        MediaSyncManifest.normalizeRelativePath(
              p.joinAll(segments.skip(1)),
            ) ==
            null) {
      return null;
    }

    // Windows treats colons and trailing dots/spaces specially. Reject these
    // aliases on every platform so a backup has the same write scope everywhere.
    if (segments.any((segment) =>
        segment == '..' ||
        segment.isEmpty ||
        segment.contains(':') ||
        segment.endsWith('.') ||
        segment.endsWith(' '))) {
      return null;
    }

    return normalized;
  }

  /// 验证备份文件完整性
  static Future<bool> validateBackupFile(String filePath) async {
    try {
      logDebug('开始验证备份文件: $filePath');
      final type = await detectBackupType(filePath);
      logDebug('检测到备份文件类型: $type');

      if (type == 'json') {
        // 验证JSON文件 — 对于小文件直接解析，大文件检查头部
        logDebug('验证JSON备份文件...');
        final file = File(filePath);
        final fileSize = await file.length();
        if (fileSize < 10 * 1024 * 1024) {
          // 10MB以下直接验证
          final isValid = await Isolate.run(
            () async => await _isValidJsonBackup(filePath),
          );
          logDebug('JSON备份文件验证${isValid ? '成功' : '失败'}');
          return isValid;
        } else {
          // 大文件：检查文件头是否为合法JSON
          final bytes = await file.openRead(0, 1).first;
          final firstChar = String.fromCharCode(bytes[0]);
          final isValid = firstChar == '{';
          logDebug('大JSON备份文件头部验证${isValid ? '成功' : '失败'}');
          return isValid;
        }
      } else if (type == 'zip') {
        // 轻量验证ZIP文件：仅检查结构和数据文件是否存在
        logDebug('验证ZIP备份文件...');
        final hasDataFile = await Isolate.run(
          () => _zipContainsBackupData(filePath),
        );
        logDebug('ZIP备份文件验证${hasDataFile ? '成功' : '失败：未找到数据文件'}');
        return hasDataFile;
      }

      logDebug('不支持的备份文件类型: $type');
      return false;
    } catch (e) {
      logDebug('备份文件验证失败: $e');
      return false;
    }
  }

  static Future<bool> _isValidJsonBackup(String filePath) async {
    return json.decode(await File(filePath).readAsString())
        is Map<String, dynamic>;
  }

  static bool _zipContainsBackupData(String filePath) {
    final inputStream = InputFileStream(filePath);
    try {
      final archive = _readZipFiles(inputStream);
      final hasSingleData = archive.any(
        (file) {
          final posixName =
              PathSecurityUtils.sanitizeZipEntryName(file.filename);
          return file.uncompressedSize <= _BackupJsonOutput.maxBytes &&
              (posixName == 'backup_data.json' ||
                  posixName == 'data.json' ||
                  posixName.endsWith('/backup_data.json') ||
                  posixName.endsWith('/data.json'));
        },
      );
      if (hasSingleData) return true;

      // 多条目分片同步包：校验清单与每个分片均存在且各自不超过 32 MiB 解压上限
      final manifestFile = _findShardedManifestFile(archive);
      if (manifestFile == null ||
          manifestFile.uncompressedSize > _BackupJsonOutput.maxBytes) {
        return false;
      }
      final manifest = _decodeZipJson(manifestFile);
      final shards = manifest['shards'];
      if (shards is! List || shards.isEmpty) {
        return false;
      }
      for (final item in shards) {
        if (item is! Map) return false;
        final entryName = item['entry']?.toString() ?? '';
        if (!shardedEntryNamePattern.hasMatch(entryName)) return false;
        final entryFile = _findNamedZipEntry(archive, entryName);
        if (entryFile == null ||
            entryFile.uncompressedSize > _BackupJsonOutput.maxBytes) {
          return false;
        }
      }
      return true;
    } finally {
      inputStream.closeSync();
    }
  }

  /// 获取备份文件信息
  static Future<Map<String, dynamic>> getBackupInfo(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('文件不存在: $filePath');
    }

    final fileSize = await file.length();
    final type = await detectBackupType(filePath);
    final lastModified = await file.lastModified();

    return {
      'file_path': filePath,
      'file_size': fileSize,
      'file_size_mb': (fileSize / 1024 / 1024).toStringAsFixed(2),
      'type': type,
      'last_modified': lastModified.toIso8601String(),
      'is_large_file': fileSize > 50 * 1024 * 1024, // 50MB
    };
  }
}

/// JSON still requires bytes, text and an object graph in memory. Bound its
/// expanded input independently of the untrusted ZIP sizes, before allocation.
class _BackupJsonOutput extends OutputMemoryStream {
  static const maxBytes = 32 * 1024 * 1024;

  static void checkSize(int size) {
    if (size > maxBytes) {
      throw const FormatException('备份中的笔记数据超过 32 MiB，无法导入');
    }
  }

  @override
  void writeByte(int value) {
    checkSize(length + 1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    checkSize(this.length + (length ?? bytes.length));
    super.writeBytes(bytes, length: length);
  }

  @override
  void writeStream(InputStream stream) {
    checkSize(length + stream.length);
    super.writeStream(stream);
  }
}
