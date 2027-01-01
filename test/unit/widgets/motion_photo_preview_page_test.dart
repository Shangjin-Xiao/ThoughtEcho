import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/utils/delta_media_extractor.dart';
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

class _QueuedMotionPhotoUtils extends MotionPhotoUtils {
  final List<Completer<MotionPhotoInfo?>> completers = [];
  final List<String> detectedPaths = [];

  @override
  Future<MotionPhotoInfo?> detect(String filePath) {
    detectedPaths.add(filePath);
    final completer = Completer<MotionPhotoInfo?>();
    completers.add(completer);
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

class _PlaybackMotionPhotoUtils extends MotionPhotoUtils {
  _PlaybackMotionPhotoUtils(this.resultsByPath);

  final Map<String, MotionPhotoInfo?> resultsByPath;
  final List<String> extractedSourcePaths = [];
  final List<String> deletedVideoPaths = [];
  Completer<void>? deleteGate;
  int _nextTempIndex = 0;

  @override
  Future<MotionPhotoInfo?> detect(String filePath) async =>
      resultsByPath[filePath];

  @override
  Future<String> extractVideoToTemporaryFile(
    String filePath, {
    MotionPhotoInfo? info,
  }) async {
    extractedSourcePaths.add(filePath);
    return '/tmp/motion_${_nextTempIndex++}.mp4';
  }

  @override
  Future<void> deleteTemporaryVideo(String filePath) async {
    deletedVideoPaths.add(filePath);
    if (deleteGate != null && !deleteGate!.isCompleted) {
      await deleteGate!.future;
    }
  }
}

class _FakeVideoPlayerController extends Fake implements VideoPlayerController {
  _FakeVideoPlayerController(this.dataSource, {this.initCompleter});

  @override
  final String dataSource;
  final Completer<void>? initCompleter;

  @override
  DataSourceType get dataSourceType => DataSourceType.file;

  int get textureId => 1;

  @override
  int get playerId => 1;

  @override
  Future<Duration?> get position async => _value.position;

  final List<VoidCallback> _listeners = [];
  VideoPlayerValue _value = const VideoPlayerValue(
    duration: Duration(milliseconds: 1200),
    size: Size(1080, 1920),
    isInitialized: true,
  );
  bool disposed = false;

  @override
  VideoPlayerValue get value => _value;

  @override
  set value(VideoPlayerValue newValue) {
    _value = newValue;
    for (final listener in List<VoidCallback>.from(_listeners)) {
      listener();
    }
  }

  @override
  void addListener(VoidCallback listener) {
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  @override
  Future<void> initialize() async {
    if (initCompleter != null) {
      await initCompleter!.future;
    }
  }

  @override
  Future<void> setLooping(bool looping) async {}

  @override
  Future<void> play() async {
    value = _value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    value = _value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    value = _value.copyWith(position: position);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    _listeners.clear();
  }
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
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_page_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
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
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_page_err_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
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
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_page_nav_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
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
      'ignores stale motion photo detection from previous page and caches results per page even for identical paths',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final fakeUtils = _QueuedMotionPhotoUtils();
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_gallery_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
          final sharedImg = File('${tempDir.path}/shared.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrls: [sharedImg.path, sharedImg.path],
                motionPhotoUtils: fakeUtils,
              ),
            ),
          );
          await tester.pump();
          expect(fakeUtils.completers, hasLength(1));

          // Swipe to page 2 before page 1 detection finishes: must start a fresh detect
          await tester.fling(
            find.byType(PageView),
            const Offset(-400, 0),
            1000,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('2 / 2'), findsOneWidget);
          expect(fakeUtils.completers, hasLength(2));

          // Resolve stale page 1 as a motion photo while page 2 resolves as static
          fakeUtils.completers[0].complete(
            const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          );
          fakeUtils.completers[1].complete(null);
          await tester.pump();

          // Page 2 must not adopt page 1 result even with the same file path
          expect(find.byIcon(Icons.motion_photos_on), findsNothing);

          // Swipe back to page 1: uses cached page-0 result without re-scanning
          await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('1 / 2'), findsOneWidget);
          expect(find.byIcon(Icons.motion_photos_on), findsOneWidget);
          expect(fakeUtils.completers, hasLength(2));

          // Swipe back to page 2: uses cached page-1 result (null) without reusing page 0
          await tester.fling(
            find.byType(PageView),
            const Offset(-400, 0),
            1000,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('2 / 2'), findsOneWidget);
          expect(find.byIcon(Icons.motion_photos_on), findsNothing);
          expect(fakeUtils.completers, hasLength(2));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'remaps initialIndex when whitespace-only imageUrls are filtered out',
      (tester) async {
        final page = MotionPhotoPreviewPage(
          imageUrls: const [
            '   ',
            'https://example.com/a.jpg',
            '  ',
            'https://example.com/b.jpg',
          ],
          initialIndex: 3,
        );
        expect(page.imageUrls, [
          'https://example.com/a.jpg',
          'https://example.com/b.jpg',
        ]);
        expect(page.initialIndex, 1);
        expect(page.imageUrl, 'https://example.com/b.jpg');

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: MotionPhotoPreviewPage(
              imageUrls: const [
                '   ',
                'https://example.com/a.jpg',
                'https://example.com/b.jpg',
              ],
              initialIndex: 1,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('1 / 2'), findsOneWidget);
      },
    );

    test(
        'resolveMotionPhotoLocalFilePath only allows file URI or plain local paths',
        () {
      expect(resolveMotionPhotoLocalFilePath(''), isNull);
      expect(resolveMotionPhotoLocalFilePath('assets/sample.png'), isNull);
      expect(
        resolveMotionPhotoLocalFilePath('http://example.com/a.jpg'),
        isNull,
      );
      expect(
        resolveMotionPhotoLocalFilePath('HTTPS://example.com/a.jpg'),
        isNull,
      );
      expect(
        resolveMotionPhotoLocalFilePath('DATA:image/png;base64,AAAA'),
        isNull,
      );
      expect(
        resolveMotionPhotoLocalFilePath(
          'content://media/external/images/media/1',
        ),
        isNull,
      );
      expect(
        resolveMotionPhotoLocalFilePath('file:///storage/emulated/0/a.jpg'),
        '/storage/emulated/0/a.jpg',
      );
      expect(
        resolveMotionPhotoLocalFilePath('FILE:///storage/emulated/0/a.jpg'),
        '/storage/emulated/0/a.jpg',
      );
      expect(
        resolveMotionPhotoLocalFilePath('/storage/emulated/0/a.jpg'),
        '/storage/emulated/0/a.jpg',
      );
      expect(
        resolveMotionPhotoLocalFilePath(r'C:\Users\demo\a.jpg'),
        r'C:\Users\demo\a.jpg',
      );
      expect(
        resolveMotionPhotoLocalFilePath('D:/photos/b.webp'),
        'D:/photos/b.webp',
      );
    });

    testWidgets(
      'preserves gallery page index across motion video playback and return',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_preserve_page_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
          final img1 = File('${tempDir.path}/1.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);
          final img2 = File('${tempDir.path}/2.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          final fakeUtils = _PlaybackMotionPhotoUtils({
            img1.path: null,
            img2.path: const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          });
          final createdControllers = <_FakeVideoPlayerController>[];

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrls: [img1.path, img2.path],
                initialIndex: 0,
                motionPhotoUtils: fakeUtils,
                videoViewBuilder: (_) => const SizedBox.expand(),
                videoControllerBuilder: (path) {
                  final controller = _FakeVideoPlayerController(path);
                  createdControllers.add(controller);
                  return controller;
                },
              ),
            ),
          );
          await tester.pump();

          // Swipe to page 2 (index 1)
          await tester.fling(
            find.byType(PageView),
            const Offset(-400, 0),
            1000,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('2 / 2'), findsOneWidget);
          expect(find.byIcon(Icons.motion_photos_on), findsOneWidget);

          // Play motion photo on page 2
          await tester.tap(find.byIcon(Icons.motion_photos_on));
          await tester.pump();
          await tester.pump();
          expect(find.byIcon(Icons.photo), findsOneWidget);
          expect(createdControllers, hasLength(1));

          // Return to still photo
          await tester.tap(find.byIcon(Icons.photo));
          await tester.pump();
          await tester.pump();
          expect(find.byIcon(Icons.motion_photos_on), findsOneWidget);
          expect(find.text('2 / 2'), findsOneWidget);

          final pageView = tester.widget<PageView>(find.byType(PageView));
          expect(pageView.controller?.page?.round(), 1);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'serializes resource disposal and isolates extracted path on page swipe before immediate replay',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          final tempDir = (await tester.runAsync(
            () => TestHarness.createTempDirectory(
              'motion_dispose_race_test',
            ),
          ))!;
          addTearDown(() {
            if (tempDir.existsSync()) {
              tempDir.deleteSync(recursive: true);
            }
          });
          final img1 = File('${tempDir.path}/1.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);
          final img2 = File('${tempDir.path}/2.jpg')
            ..writeAsBytesSync(List<int>.filled(50, 0), flush: true);

          final fakeUtils = _PlaybackMotionPhotoUtils({
            img1.path: const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
            img2.path: const MotionPhotoInfo(videoStart: 0, videoEnd: 50),
          });
          final createdControllers = <_FakeVideoPlayerController>[];

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              home: MotionPhotoPreviewPage(
                imageUrls: [img1.path, img2.path],
                initialIndex: 0,
                motionPhotoUtils: fakeUtils,
                videoViewBuilder: (_) => const SizedBox.expand(),
                videoControllerBuilder: (path) {
                  final controller = _FakeVideoPlayerController(path);
                  createdControllers.add(controller);
                  return controller;
                },
              ),
            ),
          );
          await tester.pump();

          // Play motion photo on page 1
          await tester.tap(find.byIcon(Icons.motion_photos_on));
          await tester.pump();
          await tester.pump();
          expect(fakeUtils.extractedSourcePaths, [img1.path]);
          expect(createdControllers.single.dataSource, '/tmp/motion_0.mp4');

          // Return to still image so swipe is available while _extractedVideoPath is still retained
          await tester.tap(find.byIcon(Icons.photo));
          await tester.pump();

          // Gate temp deletion so disposal remains pending when swiping to page 2
          fakeUtils.deleteGate = Completer<void>();

          await tester.fling(
            find.byType(PageView),
            const Offset(-400, 0),
            1000,
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(find.text('2 / 2'), findsOneWidget);
          expect(fakeUtils.deletedVideoPaths, ['/tmp/motion_0.mp4']);

          // Tap play on page 2 while page 1 deletion is still in flight
          await tester.tap(find.byIcon(Icons.motion_photos_on));
          await tester.pump();
          // Must wait for pending disposal rather than reusing /tmp/motion_0.mp4
          expect(fakeUtils.extractedSourcePaths, [img1.path]);
          expect(createdControllers, hasLength(1));

          // Finish pending disposal
          fakeUtils.deleteGate!.complete();
          await tester.pump();
          await tester.pump();

          expect(fakeUtils.extractedSourcePaths, [img1.path, img2.path]);
          expect(createdControllers, hasLength(2));
          expect(createdControllers[0].disposed, isTrue);
          expect(createdControllers[1].dataSource, '/tmp/motion_1.mp4');
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets('图片预览严格限制缩放上下界，禁止无限放大', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: SizedBox.shrink(),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MotionPhotoPreviewPage(
            imageUrl: 'https://example.com/photo.jpg',
          ),
        ),
      );
      await tester.pump();

      final photoView = tester.widget<PhotoView>(find.byType(PhotoView));
      expect(photoView.strictScale, isTrue);
      expect(photoView.minScale, PhotoViewComputedScale.contained);
      expect(
        photoView.maxScale,
        PhotoViewComputedScale.contained *
            MotionPhotoPreviewPage.maxImageScaleFactor,
      );
    });

    testWidgets('混合图集打开视频页时直接初始化视频且不显示动态照片按钮', (tester) async {
      final createdControllers = <_FakeVideoPlayerController>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MotionPhotoPreviewPage(
            items: const [
              PreviewMediaItem.image('https://example.com/photo.jpg'),
              PreviewMediaItem.video('/tmp/clip.mp4'),
            ],
            initialIndex: 1,
            videoControllerBuilder: (path) {
              final controller = _FakeVideoPlayerController(path);
              createdControllers.add(controller);
              return controller;
            },
            videoViewBuilder: (_) => const SizedBox(
              key: ValueKey('test_standalone_video_view'),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('2 / 2'), findsOneWidget);
      expect(find.byIcon(Icons.motion_photos_on), findsNothing);
      expect(
        find.byKey(const ValueKey('test_standalone_video_view')),
        findsOneWidget,
      );
      expect(createdControllers, hasLength(1));
      expect(createdControllers.single.dataSource, '/tmp/clip.mp4');

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(createdControllers.single.disposed, isTrue);
    });

    testWidgets('本地视频文件不存在时展示错误提示而非无限转圈', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: MotionPhotoPreviewPage(
            items: const [
              PreviewMediaItem.video('/nonexistent/thoughtecho_missing.mp4'),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();

      expect(find.byIcon(Icons.videocam_off_outlined), findsOneWidget);
      expect(find.text('视频文件不存在'), findsOneWidget);
    });

    testWidgets('视频初始化挂起时切页会立即释放控制器', (tester) async {
      final initCompleter = Completer<void>();
      final createdControllers = <_FakeVideoPlayerController>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: MotionPhotoPreviewPage(
            items: const [
              PreviewMediaItem.video('/tmp/stalled.mp4'),
              PreviewMediaItem.image('https://example.com/next.jpg'),
            ],
            initialIndex: 0,
            videoControllerBuilder: (path) {
              final controller = _FakeVideoPlayerController(
                path,
                initCompleter: initCompleter,
              );
              createdControllers.add(controller);
              return controller;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(createdControllers, hasLength(1));
      expect(createdControllers.single.disposed, isFalse);

      await tester.drag(find.byType(PageView), const Offset(-500, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(createdControllers.single.disposed, isTrue);

      initCompleter.complete();
      await tester.pump();
      expect(createdControllers, hasLength(1));
    });

    testWidgets('空列表、纯空白地址与仅音频条目安全降级不崩溃', (tester) async {
      final cases = <MotionPhotoPreviewPage>[
        MotionPhotoPreviewPage(imageUrls: const [], initialIndex: 5),
        MotionPhotoPreviewPage(
          imageUrls: const ['   ', '\n'],
          initialIndex: -1,
        ),
        MotionPhotoPreviewPage(
          items: const [],
          initialIndex: 2,
        ),
      ];

      for (final page in cases) {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: page,
          ),
        );
        await tester.pump();
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
        expect(find.byIcon(Icons.close), findsOneWidget);
      }
    });
  });
}
