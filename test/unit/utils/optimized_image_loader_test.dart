import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/utils/optimized_image_loader.dart';
import 'package:thoughtecho/utils/safe_file_image.dart';

void main() {
  group('OptimizedImageLoader', () {
    group('isInlineDataImage', () {
      test('delegates to isDataUrl and returns true for valid data URL', () {
        const source = 'data:image/png;base64,abc';
        expect(isInlineDataImage(source), isTrue);
      });

      test('delegates to isDataUrl and returns false for standard web URL', () {
        const source = 'https://example.com/image.png';
        expect(isInlineDataImage(source), isFalse);
      });
    });

    group('createOptimizedImageProvider', () {
      test('treats Windows drive paths as local files instead of network URLs',
          () {
        for (final path in <String>[
          r'C:\Users\demo\photo.jpg',
          'D:/photos/sample.webp',
        ]) {
          final provider = createOptimizedImageProvider(path);
          expect(provider, isA<SafeFileImage>(), reason: 'path=$path');
          expect((provider! as SafeFileImage).file.path, path);
        }
      });

      test('keeps remote URLs as NetworkImage', () {
        const url = 'https://example.com/photo.jpg';
        final provider = createOptimizedImageProvider(url);
        expect(provider, isA<NetworkImage>());
        expect((provider! as NetworkImage).url, url);
      });
    });
  });
}
