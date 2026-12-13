import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/utils/motion_photo_utils.dart';
import 'package:thoughtecho/widgets/motion_photo_preview_page.dart';
import 'package:video_player/video_player.dart';

import '../../test_harness.dart';

class _HangingMotionPhotoUtils extends MotionPhotoUtils {
  final Completer<MotionPhotoInfo?> completer = Completer<MotionPhotoInfo?>();
  int detectCallCount = 0;

  @override
  Future<MotionPhotoInfo?> detect(String filePath) {
    detectCallCount++;
    return completer.future;
  }

  @override
  Future<String> extractVideoToTemporaryFile(
    String filePath, {
    MotionPhotoInfo? info,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<void> deleteTemporaryVideo(String filePath) async {}
}

class _PerPathMotionPhotoUtils extends MotionPhotoUtils {
  final Map<String, Completer<MotionPhotoInfo?>> completers = {};
  final List<String> detectedPaths = [];

  @override
  Future<MotionPhotoInfo?> detect(String filePath) {
    detectedPaths.add(filePath);
    return completers
        .putIfAbsent(filePath, () => Completer<MotionPhotoInfo?>())
        .future;
  }

  @override
  Future<String> extractVideoToTemporaryFile(
    String filePath, {
    MotionPhotoInfo? info,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<void> deleteTemporaryVideo(String filePath) async {}
}

void main() {
  setUpAll(TestHarness.initialize);
  tearDownAll(TestHarness.tearDown);

  group('Motion photo preview playback', () {
    test('auto returns to still image when playback reaches the end', () {
      final value = VideoPlayerValue(
        duration: const Duration(milliseconds: 1200),
        position: const Duration(milliseconds: 1200),
        isInitialized: true,
        isPlaying: false,
      );

      expect(shouldAutoReturnToStillImage(value), isTrue);
    });

    test('does not auto return while playback is still running', () {
      final value = VideoPlayerValue(
        duration: const Duration(milliseconds: 1200),
        position: const Duration(milliseconds: 400),
        isInitialized: true,
        isPlaying: true,
      );

      expect(shouldAutoReturnToStillImage(value), isFalse);
    });

    test('does not auto return for uninitialized or zero-duration states', () {
      final uninitialized = VideoPlayerValue.uninitialized();
      final zeroDuration = VideoPlayerValue(
        duration: Duration.zero,
        position: Duration.zero,
        isInitialized: true,
        isPlaying: false,
      );

      expect(shouldAutoReturnToStillImage(uninitialized), isFalse);
      expect(shouldAutoReturnToStillImage(zeroDuration), isFalse);
    });
  });

  group('MotionPhotoPreviewPage lifecycle and disposal', () {
    testWidgets(
      'does not throw or leak state when destroyed before detection completes',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final fakeUtils = _HangingMotionPhotoUtils();
          final tempDir = Directory.systemTemp.createTempSync(
            'motion_page_test',
          );
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final testFile = File('${tempDir.path}/test.jpg');
          testFile.writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrl: testFile.path,
                motionPhotoUtils: fakeUtils,
              ),
            ),
          );

          // Initial build: post-frame callback has been registered and executed post-frame
          expect(fakeUtils.detectCallCount, 1);

          // Now immediately destroy/unmount the page before detect finishes
          await tester.pumpWidget(const SizedBox());

          // Resolve the hanging detection after the page has been disposed
          fakeUtils.completer.complete(
            const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          );

          // Pump to process any asynchronous microtasks and timers
          await tester.pump();

          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'does not throw or log crash when error occurs after page is destroyed',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final fakeUtils = _HangingMotionPhotoUtils();
          final tempDir = Directory.systemTemp.createTempSync(
            'motion_page_err_test',
          );
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final testFile = File('${tempDir.path}/test.jpg');
          testFile.writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrl: testFile.path,
                motionPhotoUtils: fakeUtils,
              ),
            ),
          );

          expect(fakeUtils.detectCallCount, 1);

          // Destroy the page
          await tester.pumpWidget(const SizedBox());

          // Complete with error
          fakeUtils.completer.completeError(
            const FileSystemException('File deleted during isolate scan'),
          );

          await tester.pump();
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'safely ignores detection result when popped during transition',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final fakeUtils = _HangingMotionPhotoUtils();
          final tempDir = Directory.systemTemp.createTempSync(
            'motion_page_nav_test',
          );
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final testFile = File('${tempDir.path}/test.jpg');
          testFile.writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          late BuildContext savedContext;
          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: Builder(
                builder: (context) {
                  savedContext = context;
                  return const Scaffold(body: Text('Root'));
                },
              ),
            ),
          );

          // Push the route
          unawaited(
            Navigator.of(savedContext).push(
              MaterialPageRoute(
                builder: (_) => MotionPhotoPreviewPage(
                  imageUrl: testFile.path,
                  motionPhotoUtils: fakeUtils,
                ),
              ),
            ),
          );

          await tester.pump(); // Start push transition
          expect(fakeUtils.detectCallCount, 1);

          // Immediately pop before detection finishes
          Navigator.of(savedContext).pop();
          // Finish pop transition with bounded pump
          await tester.pump(const Duration(milliseconds: 500));

          // Now complete the detection
          fakeUtils.completer.complete(
            const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          );
          await tester.pump();

          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('MotionPhotoPreviewPage multi-image gallery', () {
    testWidgets('does not show page indicator for a single image', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MotionPhotoPreviewPage(
            imageUrl: 'https://example.com/single.jpg',
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(MotionPhotoPreviewPage.pageIndicatorKey), findsNothing);
      expect(find.text('1 / 1'), findsNothing);
    });

    testWidgets(
      'shows 1 / N indicator for multiple images and updates when swiping',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: MotionPhotoPreviewPage(
              imageUrls: const [
                'https://example.com/1.jpg',
                'https://example.com/2.jpg',
                'https://example.com/3.jpg',
              ],
              initialIndex: 1,
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(MotionPhotoPreviewPage.pageIndicatorKey),
          findsOneWidget,
        );
        expect(find.text('2 / 3'), findsOneWidget);

        // Swipe left to page 3
        await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('3 / 3'), findsOneWidget);

        // Swipe right back to page 2
        await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);

        // Swipe right to page 1
        await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
        await tester.pumpAndSettle();
        expect(find.text('1 / 3'), findsOneWidget);
      },
    );

    testWidgets('clamps out-of-bounds initialIndex safely', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MotionPhotoPreviewPage(
            imageUrls: const [
              'https://example.com/a.jpg',
              'https://example.com/b.jpg',
            ],
            initialIndex: 99,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('2 / 2'), findsOneWidget);
    });

    testWidgets(
      'ignores stale motion photo detection from previous page and caches results per page',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final fakeUtils = _PerPathMotionPhotoUtils();
          final tempDir = Directory.systemTemp.createTempSync(
            'motion_gallery_test',
          );
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final img1 = File('${tempDir.path}/1.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);
          final img2 = File('${tempDir.path}/2.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrls: [img1.path, img2.path],
                motionPhotoUtils: fakeUtils,
              ),
            ),
          );
          await tester.pump();
          expect(fakeUtils.detectedPaths, [img1.path]);

          // Swipe to page 2 before page 1 detection finishes
          await tester.fling(
            find.byType(PageView),
            const Offset(-400, 0),
            1000,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('2 / 2'), findsOneWidget);
          expect(fakeUtils.detectedPaths, [img1.path, img2.path]);

          // Resolve stale page 1 as a motion photo while viewing page 2
          fakeUtils.completers[img1.path]!.complete(
            const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          );
          fakeUtils.completers[img2.path]!.complete(null);
          await tester.pump();

          // Page 2 is NOT a motion photo: button must not appear
          expect(find.byIcon(Icons.motion_photos_on), findsNothing);

          // Swipe back to page 1: uses cached result without re-scanning disk
          await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('1 / 2'), findsOneWidget);
          expect(find.byIcon(Icons.motion_photos_on), findsOneWidget);
          expect(fakeUtils.detectedPaths, [img1.path, img2.path]);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
