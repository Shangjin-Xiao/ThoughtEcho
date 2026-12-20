import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/utils/delta_media_extractor.dart';
import 'package:thoughtecho/utils/quill_editor_extensions.dart';

void main() {
  group('resolveQuillGallerySelection', () {
    test('提取同条笔记全部图片并按偏移精确定位重复图片索引', () {
      final doc = quill.Document.fromJson([
        {'insert': '抬头\n'}, // offset 0..2 (len 3)
        {
          'insert': {'image': 'dup.jpg'}, // offset 3 (len 1)
        },
        {'insert': '中间\n'}, // offset 4..6 (len 3)
        {
          'insert': {'image': 'mid.jpg'}, // offset 7 (len 1)
        },
        {'insert': '\n'}, // offset 8 (len 1)
        {
          'insert': {'image': 'dup.jpg'}, // offset 9 (len 1)
        },
        {'insert': '\n'},
      ]);

      final first = resolveQuillGallerySelection(
        doc,
        fallbackSource: 'dup.jpg',
        targetDocumentOffset: 3,
      );
      expect(first.imageUrls, ['dup.jpg', 'mid.jpg', 'dup.jpg']);
      expect(first.initialIndex, 0);

      final secondDup = resolveQuillGallerySelection(
        doc,
        fallbackSource: 'dup.jpg',
        targetDocumentOffset: 9,
      );
      expect(secondDup.imageUrls, ['dup.jpg', 'mid.jpg', 'dup.jpg']);
      expect(secondDup.initialIndex, 2);

      final fallback = resolveQuillGallerySelection(
        doc,
        fallbackSource: 'mid.jpg',
      );
      expect(fallback.imageUrls, ['dup.jpg', 'mid.jpg', 'dup.jpg']);
      expect(fallback.initialIndex, 1);
    });
  });

  group('resolveQuillPreviewMediaSelection', () {
    test('支持图片和视频混合列表并按偏移定位重复视频', () {
      final doc = quill.Document.fromJson([
        {'insert': 'ab'}, // offset 0..1
        {
          'insert': {'image': 'cover.jpg'}, // offset 2 (len 1)
        },
        {
          'insert': {'video': 'dup.mp4'}, // offset 3 (len 1)
        },
        {
          'insert': '\ncd'
        }, // offset 4..6 (flutter_quill inserts newline after video)
        {
          'insert': {
            'custom': {'audio': 'rec.m4a'}, // offset 7 (len 1)
          },
        },
        {
          'insert': {'video': 'dup.mp4'}, // offset 8 (len 1)
        },
        {'insert': '\n'},
      ]);

      final firstVideo = resolveQuillPreviewMediaSelection(
        doc,
        fallbackKind: DeltaMediaKind.video,
        fallbackSource: 'dup.mp4',
        targetDocumentOffset: 3,
      );
      expect(firstVideo.items, const [
        PreviewMediaItem.image('cover.jpg'),
        PreviewMediaItem.video('dup.mp4'),
        PreviewMediaItem.video('dup.mp4'),
      ]);
      expect(firstVideo.initialIndex, 1);

      final secondVideo = resolveQuillPreviewMediaSelection(
        doc,
        fallbackKind: DeltaMediaKind.video,
        fallbackSource: 'dup.mp4',
        targetDocumentOffset: 8,
      );
      expect(secondVideo.initialIndex, 2);

      final imageSelection = resolveQuillPreviewMediaSelection(
        doc,
        fallbackKind: DeltaMediaKind.image,
        fallbackSource: 'cover.jpg',
        targetDocumentOffset: 2,
      );
      expect(imageSelection.initialIndex, 0);
    });
  });
}
