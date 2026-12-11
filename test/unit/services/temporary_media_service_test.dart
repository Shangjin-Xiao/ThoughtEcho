import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:thoughtecho/services/large_file_manager.dart';
import 'package:thoughtecho/services/streaming_file_processor.dart';
import 'package:thoughtecho/services/temporary_media_service.dart';

import '../../test_harness.dart';

void main() {
  setUp(() async {
    await TestHarness.initialize();
    StreamingFileProcessor.copyInvocationCountForTesting = 0;
    StreamingFileProcessor.lastFlushCountForTesting = 0;
  });

  tearDown(() async {
    await TestHarness.tearDown();
  });

  Future<File> createTempMediaFile(String fileName, List<int> bytes) async {
    final tempDir = Directory(
      path.join(
        TestHarness.applicationDocumentsDirectory.path,
        'temp_media',
        'temp_images',
      ),
    );
    await tempDir.create(recursive: true);
    final file = File(path.join(tempDir.path, fileName));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  group('TemporaryMediaService.moveToPermament', () {
    test('deleteSource 为 true 且同文件系统时通过原子重命名迁移，无需逐块复制', () async {
      final payload = Uint8List.fromList(
        List<int>.generate(2 * 1024 * 1024, (i) => i & 0xFF),
      );
      final tempFile = await createTempMediaFile('atomic_move.jpg', payload);
      final progresses = <double>[];

      final copyCountBefore =
          StreamingFileProcessor.copyInvocationCountForTesting;

      final permanentPath = await TemporaryMediaService.moveToPermament(
        tempFile.path,
        onProgress: progresses.add,
        deleteSource: true,
      );

      expect(permanentPath, isNotNull);
      expect(await File(permanentPath!).exists(), isTrue);
      expect(await tempFile.exists(), isFalse);
      expect(await File(permanentPath).readAsBytes(), equals(payload));
      expect(progresses, isNotEmpty);
      expect(progresses.last, equals(1.0));
      // 验证未触发流式逐块复制，而是走同文件系统原子重命名
      expect(
        StreamingFileProcessor.copyInvocationCountForTesting,
        equals(copyCountBefore),
      );
    });

    test('deleteSource 为 false 时保留临时源文件以维持保存失败回滚契约，且仅单次刷盘', () async {
      final payload = Uint8List.fromList(
        List<int>.generate(1024 * 1024, (i) => (i * 7) & 0xFF),
      );
      final tempFile = await createTempMediaFile('rollback_keep.png', payload);
      final progresses = <double>[];

      final copyCountBefore =
          StreamingFileProcessor.copyInvocationCountForTesting;

      final permanentPath = await TemporaryMediaService.moveToPermament(
        tempFile.path,
        onProgress: progresses.add,
        deleteSource: false,
      );

      expect(permanentPath, isNotNull);
      expect(await File(permanentPath!).exists(), isTrue);
      expect(await tempFile.exists(), isTrue);
      expect(await File(permanentPath).readAsBytes(), equals(payload));
      expect(progresses, isNotEmpty);
      expect(progresses.last, equals(1.0));
      expect(
        StreamingFileProcessor.copyInvocationCountForTesting,
        equals(copyCountBefore + 1),
      );
      expect(StreamingFileProcessor.lastFlushCountForTesting, equals(1));
    });

    test('已取消的 CancelToken 不会移动或删除临时源文件', () async {
      final payload = Uint8List.fromList([1, 2, 3, 4, 5]);
      final tempFile = await createTempMediaFile('cancelled.jpg', payload);
      final cancelToken = CancelToken()..cancel();

      final permanentPath = await TemporaryMediaService.moveToPermament(
        tempFile.path,
        cancelToken: cancelToken,
        deleteSource: true,
      );

      expect(permanentPath, isNull);
      expect(await tempFile.exists(), isTrue);
    });
  });
}
