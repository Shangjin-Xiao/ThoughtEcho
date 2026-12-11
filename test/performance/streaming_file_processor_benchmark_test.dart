import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:thoughtecho/services/streaming_file_processor.dart';
import 'package:thoughtecho/services/temporary_media_service.dart';

import '../test_harness.dart';

void main() {
  setUp(() async {
    await TestHarness.initialize();
  });

  tearDown(() async {
    await TestHarness.tearDown();
  });

  Future<File> createSyntheticFile(String filePath, int sizeBytes) async {
    final file = File(filePath);
    await file.parent.create(recursive: true);
    final sink = file.openWrite();
    const blockSize = 1024 * 1024;
    final block = Uint8List(blockSize);
    for (var i = 0; i < blockSize; i++) {
      block[i] = i & 0xFF;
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

  test('StreamingFileProcessor 50MB 复制吞吐、单次刷盘与进度节流基准测试', () async {
    const fileSize = 50 * 1024 * 1024;
    final tempDir = await TestHarness.createTempDirectory('stream_bench');
    final source = await createSyntheticFile(
      path.join(tempDir.path, 'source_50mb.mp4'),
      fileSize,
    );
    final targetPath = path.join(tempDir.path, 'target_50mb.mp4');

    var callbackCount = 0;
    int? lastCurrent;
    int? lastTotal;

    final stopwatch = Stopwatch()..start();
    await StreamingFileProcessor.copyFileStreaming(
      source.path,
      targetPath,
      onProgress: (current, total) {
        callbackCount++;
        lastCurrent = current;
        lastTotal = total;
      },
    );
    stopwatch.stop();

    final throughputMBs =
        (fileSize / (1024 * 1024)) / (stopwatch.elapsedMicroseconds / 1e6);
    debugPrint(
      'StreamingFileProcessor 50MB copy: ${stopwatch.elapsedMilliseconds} ms '
      '(${throughputMBs.toStringAsFixed(1)} MB/s), '
      'callbacks=$callbackCount, flushes=${StreamingFileProcessor.lastFlushCountForTesting}',
    );

    expect(StreamingFileProcessor.lastFlushCountForTesting, equals(1));
    expect(lastCurrent, equals(fileSize));
    expect(lastTotal, equals(fileSize));
    // 按 50ms 节流间隔结合实际耗时计算允许回调上限（含终态 100% 通知），避免慢盘误报
    final chunkCount = (fileSize /
            StreamingFileProcessor.getOptimalChunkSizeForTesting(fileSize))
        .ceil();
    final maxExpectedCallbacks = (stopwatch.elapsedMilliseconds ~/ 50) + 2;
    expect(
      callbackCount,
      lessThanOrEqualTo(
        maxExpectedCallbacks < chunkCount ? maxExpectedCallbacks : chunkCount,
      ),
    );
    expect(await File(targetPath).length(), equals(fileSize));
  });

  test('TemporaryMediaService.moveToPermament 20MB 同盘重命名与保留源文件复制基准测试',
      () async {
    const fileSize = 20 * 1024 * 1024;
    final tempVideosDir = Directory(
      path.join(
        TestHarness.applicationDocumentsDirectory.path,
        'temp_media',
        'temp_videos',
      ),
    );
    await tempVideosDir.create(recursive: true);

    final renameSource = await createSyntheticFile(
      path.join(tempVideosDir.path, 'bench_rename.mp4'),
      fileSize,
    );
    final renameWatch = Stopwatch()..start();
    final renamedPath = await TemporaryMediaService.moveToPermament(
      renameSource.path,
      deleteSource: true,
    );
    renameWatch.stop();

    final copySource = await createSyntheticFile(
      path.join(tempVideosDir.path, 'bench_copy.mp4'),
      fileSize,
    );
    final copyWatch = Stopwatch()..start();
    final copiedPath = await TemporaryMediaService.moveToPermament(
      copySource.path,
      deleteSource: false,
    );
    copyWatch.stop();

    debugPrint(
      'TemporaryMediaService.moveToPermament 20MB: '
      'atomic rename=${renameWatch.elapsedMilliseconds} ms, '
      'rollback copy=${copyWatch.elapsedMilliseconds} ms',
    );

    expect(renamedPath, isNotNull);
    expect(await File(renamedPath!).length(), equals(fileSize));
    expect(await renameSource.exists(), isFalse);

    expect(copiedPath, isNotNull);
    expect(await File(copiedPath!).length(), equals(fileSize));
    expect(await copySource.exists(), isTrue);
  });
}
