import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:thoughtecho/services/streaming_file_processor.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('streaming_processor_');
    StreamingFileProcessor.lastFlushCountForTesting = 0;
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<File> createPatternFile(String name, int sizeBytes) async {
    final file = File(path.join(tempDir.path, name));
    final sink = file.openWrite();
    const blockSize = 1024 * 1024;
    final block = Uint8List(blockSize);
    for (var i = 0; i < blockSize; i++) {
      block[i] = (i * 31 + 17) & 0xFF;
    }
    var remaining = sizeBytes;
    while (remaining > 0) {
      final toWrite = remaining < blockSize ? remaining : blockSize;
      sink.add(toWrite == blockSize ? block : block.sublist(0, toWrite));
      remaining -= toWrite;
    }
    await sink.flush();
    await sink.close();
    return file;
  }

  group('StreamingFileProcessor.copyFileStreaming', () {
    test('自适应缓冲区严格限制在 256KB 到 1MB 区间内以防 OOM', () {
      expect(
        StreamingFileProcessor.getOptimalChunkSizeForTesting(1024),
        equals(256 * 1024),
      );
      expect(
        StreamingFileProcessor.getOptimalChunkSizeForTesting(20 * 1024 * 1024),
        equals(512 * 1024),
      );
      expect(
        StreamingFileProcessor.getOptimalChunkSizeForTesting(200 * 1024 * 1024),
        equals(1024 * 1024),
      );
      expect(
        StreamingFileProcessor.getOptimalChunkSizeForTesting(
          2 * 1024 * 1024 * 1024,
        ),
        lessThanOrEqualTo(1024 * 1024),
      );
    });

    test('复制 12MB 大文件仅执行 1 次刷盘、节流进度回调且字节完全一致', () async {
      const fileSize = 12 * 1024 * 1024 + 12345; // 12MB + 非对齐尾部
      final source = await createPatternFile('large_12mb.bin', fileSize);
      final targetPath = path.join(tempDir.path, 'copied_12mb.bin');

      final progressEvents = <(int, int)>[];
      final statuses = <String>[];

      final stopwatch = Stopwatch()..start();
      await StreamingFileProcessor.copyFileStreaming(
        source.path,
        targetPath,
        onProgress: (current, total) => progressEvents.add((current, total)),
        onStatusUpdate: statuses.add,
      );
      stopwatch.stop();

      // 1. 强制刷盘次数收敛为固定 1 次（非 O(fileSize / chunkSize)）
      expect(StreamingFileProcessor.lastFlushCountForTesting, equals(1));

      // 2. 进度回调严格受节流约束，不随分块数（25 块）线性放大，且必达 100%
      final chunkCount = (fileSize /
              StreamingFileProcessor.getOptimalChunkSizeForTesting(fileSize))
          .ceil();
      expect(progressEvents, isNotEmpty);
      expect(progressEvents.last, equals((fileSize, fileSize)));
      // 按 50ms 节流间隔，回调次数应远小于分块数（允许 1 次终态 + 耗时对应的节流窗口）
      final maxExpectedCallbacks = (stopwatch.elapsedMilliseconds ~/ 50) + 2;
      expect(
        progressEvents.length,
        lessThanOrEqualTo(maxExpectedCallbacks < chunkCount
            ? maxExpectedCallbacks
            : chunkCount),
      );

      // 3. 字节级完全一致
      final target = File(targetPath);
      expect(await target.exists(), isTrue);
      expect(await target.length(), equals(fileSize));
      expect(
        await target.readAsBytes(),
        equals(await source.readAsBytes()),
      );
      expect(statuses, contains('文件复制完成'));
    });

    test('中途取消复制会抛出异常并清理不完整的目标文件', () async {
      const fileSize = 4 * 1024 * 1024;
      final source = await createPatternFile('cancel_4mb.bin', fileSize);
      final targetPath = path.join(tempDir.path, 'cancelled.bin');

      var checks = 0;
      await expectLater(
        StreamingFileProcessor.copyFileStreaming(
          source.path,
          targetPath,
          shouldCancel: () {
            checks++;
            return checks >= 3;
          },
        ),
        throwsA(isA<Exception>()),
      );

      expect(await File(targetPath).exists(), isFalse);
      expect(StreamingFileProcessor.lastFlushCountForTesting, equals(0));
    });
  });
}
