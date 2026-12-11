import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../utils/app_logger.dart';

/// 真正的流式文件处理器
///
/// 基于最佳实践，彻底解决大文件OOM问题：
/// 1. 使用固定大小的缓冲区（上限 1 MB）
/// 2. 分块读取，避免一次性加载整个文件
/// 3. 单次末尾刷盘，避免逐块同步刷盘开销
/// 4. 支持取消操作
/// 5. 节流进度报告并确保终态 100% 回调
class StreamingFileProcessor {
  // 根据文件大小动态调整的固定缓冲区大小（严格限制 <= 1 MB 防止 OOM）
  static const int _smallChunkSize = 256 * 1024; // 256KB - 小于 10MB 文件
  static const int _mediumChunkSize = 512 * 1024; // 512KB - 10MB-100MB 文件
  static const int _largeChunkSize = 1024 * 1024; // 1MB - 100MB 以上文件
  static const int _maxChunkSize = 1024 * 1024; // 1MB - 最大块大小上限

  // 进度回调最小节流间隔（50ms，即最高 20 Hz）
  static const int _progressThrottleMs = 50;

  // 仅供测试验证刷盘次数与复制调用次数的诊断计数
  @visibleForTesting
  static int lastFlushCountForTesting = 0;

  @visibleForTesting
  static int copyInvocationCountForTesting = 0;

  @visibleForTesting
  static int getOptimalChunkSizeForTesting(int fileSize) =>
      _getOptimalChunkSize(fileSize);

  /// 流式复制文件（防OOM版本）
  static Future<void> copyFileStreaming(
    String sourcePath,
    String targetPath, {
    Function(int current, int total)? onProgress,
    Function(String status)? onStatusUpdate,
    bool Function()? shouldCancel,
  }) async {
    RandomAccessFile? sourceFile;
    RandomAccessFile? targetFile;
    lastFlushCountForTesting = 0;
    copyInvocationCountForTesting++;

    try {
      onStatusUpdate?.call('正在准备文件复制...');

      if (shouldCancel?.call() == true) {
        throw Exception('操作已取消');
      }

      // 检查源文件
      final source = File(sourcePath);
      if (!await source.exists()) {
        throw Exception('源文件不存在: $sourcePath');
      }

      final totalSize = await source.length();
      logDebug(
        '开始流式复制文件，大小: ${(totalSize / 1024 / 1024).toStringAsFixed(2)}MB',
      );

      // 确保目标目录存在
      final target = File(targetPath);
      await target.parent.create(recursive: true);

      // 根据文件大小选择合适的固定缓冲区
      final chunkSize = _getOptimalChunkSize(totalSize);
      logDebug('使用块大小: ${(chunkSize / 1024).toStringAsFixed(1)}KB');

      // 打开文件流
      sourceFile = await source.open(mode: FileMode.read);
      targetFile = await target.open(mode: FileMode.write);

      int copiedBytes = 0;
      int lastReportedBytes = 0;
      int lastProgressReportMs = 0;
      final progressStopwatch = Stopwatch()..start();
      final buffer = Uint8List(chunkSize);

      onStatusUpdate?.call('正在复制文件...');

      while (copiedBytes < totalSize) {
        // 检查是否需要取消
        if (shouldCancel?.call() == true) {
          throw Exception('操作已取消');
        }

        // 计算本次读取的大小
        final remainingBytes = totalSize - copiedBytes;
        final bytesToRead =
            remainingBytes < chunkSize ? remainingBytes : chunkSize;

        // 读取数据块
        final bytesRead = await sourceFile.readInto(buffer, 0, bytesToRead);
        if (bytesRead == 0) break;

        // 写入数据块（不在循环内逐块 flush）
        await targetFile.writeFrom(buffer, 0, bytesRead);

        copiedBytes += bytesRead;

        // 按时间间隔节流报告中间进度，避免主 Isolate 高频回调
        if (onProgress != null && copiedBytes < totalSize) {
          final elapsedMs = progressStopwatch.elapsedMilliseconds;
          if (elapsedMs - lastProgressReportMs >= _progressThrottleMs) {
            lastProgressReportMs = elapsedMs;
            lastReportedBytes = copiedBytes;
            onProgress(copiedBytes, totalSize);
          }
        }
      }

      if (shouldCancel?.call() == true) {
        throw Exception('操作已取消');
      }

      // 写入循环正常结束后执行单次刷盘，确保数据完整落盘
      await targetFile.flush();
      lastFlushCountForTesting++;

      // 强制补发终态 100% 进度回调，保持与上游逻辑和既有测试一致
      if (onProgress != null &&
          totalSize > 0 &&
          lastReportedBytes < copiedBytes) {
        onProgress(copiedBytes, totalSize);
      }

      onStatusUpdate?.call('文件复制完成');
      logDebug('文件复制完成: ${(copiedBytes / 1024 / 1024).toStringAsFixed(2)}MB');
    } catch (e) {
      logDebug('流式文件复制失败: $e');
      // 清理不完整的目标文件
      try {
        final target = File(targetPath);
        if (await target.exists()) {
          await target.delete();
        }
      } catch (cleanupError) {
        logDebug('清理失败的文件时出错: $cleanupError');
      }
      rethrow;
    } finally {
      // 确保文件流被关闭
      try {
        await sourceFile?.close();
        await targetFile?.close();
      } catch (e) {
        logDebug('关闭文件流时出错: $e');
      }
    }
  }

  /// 流式读取文件内容（用于文本文件）
  static Stream<String> readFileAsStream(
    String filePath, {
    int chunkSize = _smallChunkSize,
  }) async* {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('文件不存在: $filePath');
    }

    final stream = file.openRead();
    await for (final chunk in stream) {
      yield String.fromCharCodes(chunk);

      // 短暂休息，避免内存压力
      await Future.delayed(const Duration(microseconds: 100));
    }
  }

  /// 获取最优的块大小（区间 256KB-1MB）
  static int _getOptimalChunkSize(int fileSize) {
    if (fileSize < 10 * 1024 * 1024) {
      // 小于 10MB 的文件
      return _smallChunkSize;
    } else if (fileSize < 100 * 1024 * 1024) {
      // 10MB-100MB 的文件
      return _mediumChunkSize;
    } else if (fileSize < 500 * 1024 * 1024) {
      // 100MB-500MB 的文件
      return _largeChunkSize;
    } else {
      // 超过 500MB 的文件，严格封顶 1MB
      return _maxChunkSize;
    }
  }

  /// 验证文件完整性
  static Future<bool> verifyFileCopy(
    String sourcePath,
    String targetPath,
  ) async {
    try {
      final sourceFile = File(sourcePath);
      final targetFile = File(targetPath);

      if (!await sourceFile.exists() || !await targetFile.exists()) {
        return false;
      }

      final sourceSize = await sourceFile.length();
      final targetSize = await targetFile.length();

      return sourceSize == targetSize;
    } catch (e) {
      logDebug('验证文件完整性失败: $e');
      return false;
    }
  }

  /// 获取文件大小（安全方式）
  static Future<int> getFileSize(String filePath) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return 0;
      return await file.length();
    } catch (e) {
      logDebug('获取文件大小失败: $e');
      return 0;
    }
  }

  /// 检查磁盘空间是否足够
  static Future<bool> hasEnoughDiskSpace(
    String targetPath,
    int requiredSize,
  ) async {
    try {
      // 这里可以添加磁盘空间检查逻辑
      // 目前简单返回true，实际项目中应该实现真正的磁盘空间检查
      return true;
    } catch (e) {
      logDebug('检查磁盘空间失败: $e');
      return false;
    }
  }
}
