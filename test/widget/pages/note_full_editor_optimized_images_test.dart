import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/draft_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/utils/optimized_image_loader.dart';
import 'package:thoughtecho/utils/quill_editor_extensions.dart';
import 'package:thoughtecho/widgets/motion_photo_preview_page.dart';

import '../../test_harness.dart';

class _TestSettingsService extends ChangeNotifier implements SettingsService {
  @override
  bool get autoAttachLocation => false;

  @override
  bool get autoAttachWeather => false;

  @override
  String? get defaultAuthor => null;

  @override
  String? get defaultSource => null;

  @override
  List<String> get defaultTagIds => const [];

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestLocationService extends ChangeNotifier implements LocationService {
  @override
  bool get hasLocationPermission => false;

  @override
  bool get isLocationServiceEnabled => false;

  @override
  String? get currentPoiName => null;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestWeatherService extends ChangeNotifier implements WeatherService {
  @override
  bool get hasData => false;

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDatabaseService extends ChangeNotifier implements DatabaseService {
  _TestDatabaseService({this.fullQuote});

  final Quote? fullQuote;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    return fullQuote;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestFeatureGuideService extends FeatureGuideService {
  _TestFeatureGuideService() : super(AppPreferencesService());

  @override
  bool hasShown(String guideId) => true;

  @override
  Future<void> markAsShown(String guideId) async {}

  @override
  Future<void> resetGuide(String guideId) async {}

  @override
  Future<void> resetAllGuides() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DraftService draftService;
  late AppPreferencesService prefsService;

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  setUp(() async {
    draftService = DraftService();
    prefsService = AppPreferencesService();
    await prefsService.clear();
  });

  tearDown(() async {
    //
  });

  testWidgets('全屏编辑器 NoteFullEditorPage 注册 _OptimizedImageEmbedBuilder 作为图片构建器',
      (WidgetTester tester) async {
    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService();
    final mockGuide = _TestFeatureGuideService();

    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
          Provider<DraftService>.value(value: draftService),
        ],
        child: const MaterialApp(
          localizationsDelegates: [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: '测试正文',
            allTags: [],
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final quillEditorFinder = find.byType(QuillEditor);
    expect(quillEditorFinder, findsOneWidget);

    final editorWidget = tester.widget<QuillEditor>(quillEditorFinder);
    final imageBuilder = editorWidget.config.embedBuilders?.firstWhere(
      (builder) => builder.key == 'image',
    );

    expect(
      imageBuilder?.runtimeType.toString(),
      '_OptimizedImageEmbedBuilder',
      reason: '全屏编辑器必须使用 _OptimizedImageEmbedBuilder 进行图片解码优化',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('全屏编辑器加载包含图片的富文本时渲染优化图片组件并隔离重绘，且点击弹出原生操作菜单',
      (WidgetTester tester) async {
    const sampleImageFixture =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

    final imageDelta = jsonEncode([
      {"insert": "图文笔记测试\n"},
      {
        "insert": {"image": sampleImageFixture},
        "attributes": {"width": "200", "height": "200"}
      },
      {"insert": "\n"}
    ]);

    final quoteWithImage = Quote(
      id: 'quote-with-image-1',
      content: '图文笔记测试\n',
      deltaContent: imageDelta,
      date: DateTime.now().toIso8601String(),
    );

    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote: quoteWithImage);
    final mockGuide = _TestFeatureGuideService();

    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
          Provider<DraftService>.value(value: draftService),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: quoteWithImage.content,
            initialQuote: quoteWithImage,
            allTags: const [],
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final quillEditorFinder = find.byType(QuillEditor);
    expect(quillEditorFinder, findsOneWidget);

    // 验证富文本中的 Image 节点正常渲染且使用带有解码尺寸限制的 ResizeImage
    final imageFinder = find.descendant(
      of: quillEditorFinder,
      matching: find.byType(Image),
    );
    expect(imageFinder, findsOneWidget);

    final imageWidget = tester.widget<Image>(imageFinder);
    expect(imageWidget.image, isA<ResizeImage>());
    final resizeImage = imageWidget.image as ResizeImage;
    expect(resizeImage.width, isNotNull);

    // 验证图片节点外层具有 RepaintBoundary 进行重绘隔离
    final imageRepaintBoundaryFinder = find.ancestor(
      of: imageFinder,
      matching: find.byType(RepaintBoundary),
    );
    expect(imageRepaintBoundaryFinder, findsWidgets);

    // 点击图片验证弹出编辑器原生操作菜单（调整大小、复制、删除、保存、缩放）
    await tester.tap(imageFinder);
    await tester.pumpAndSettle();

    final dialogFinder = find.byType(SimpleDialog);
    expect(dialogFinder, findsOneWidget);
    expect(
      find.descendant(
        of: dialogFinder,
        matching: find.byIcon(Icons.settings_outlined),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialogFinder,
        matching: find.byIcon(Icons.copy_all_outlined),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialogFinder,
        matching: find.byIcon(Icons.delete_forever_outlined),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialogFinder,
        matching: find.byIcon(Icons.save),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialogFinder,
        matching: find.byIcon(Icons.zoom_in),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('全屏编辑器点击图片菜单的缩放按钮统一打开 MotionPhotoPreviewPage 高清多图预览',
      (WidgetTester tester) async {
    const sampleImageA =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
    const sampleImageB =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

    final multiImageDelta = jsonEncode([
      {'insert': '第一张\n'},
      {
        'insert': {'image': sampleImageA},
        'attributes': {'width': '160', 'height': '160'},
      },
      {'insert': '\n第二张\n'},
      {
        'insert': {'image': sampleImageB},
        'attributes': {'width': '160', 'height': '160'},
      },
      {'insert': '\n'},
    ]);

    final quoteWithTwoImages = Quote(
      id: 'quote-with-two-images',
      content: '第一张\n\n第二张\n',
      deltaContent: multiImageDelta,
      date: DateTime.now().toIso8601String(),
    );

    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote: quoteWithTwoImages);
    final mockGuide = _TestFeatureGuideService();

    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
          Provider<DraftService>.value(value: draftService),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: quoteWithTwoImages.content,
            initialQuote: quoteWithTwoImages,
            allTags: const [],
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final imageFinder = find.descendant(
      of: find.byType(QuillEditor),
      matching: find.byType(Image),
    );
    expect(imageFinder, findsNWidgets(2));

    // 点击第二张图片，再点击菜单中的「缩放」
    await tester.tap(imageFinder.last);
    await tester.pumpAndSettle();

    expect(find.byType(SimpleDialog), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(SimpleDialog),
        matching: find.byIcon(Icons.zoom_in),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // 应跳转到 MotionPhotoPreviewPage，而不是降采样的 ImageTapWrapper
    final previewFinder = find.byType(MotionPhotoPreviewPage);
    expect(previewFinder, findsOneWidget);

    final previewWidget = tester.widget<MotionPhotoPreviewPage>(previewFinder);
    expect(previewWidget.items, hasLength(2));
    expect(previewWidget.initialIndex, 1);

    // 预览图解码尺寸应采用高清预览上限 previewDecodeSizeFor，而非编辑器内联上限
    final photoViewFinder = find.descendant(
      of: previewFinder,
      matching: find.byType(PhotoView),
    );
    expect(photoViewFinder, findsOneWidget);
    final photoView = tester.widget<PhotoView>(photoViewFinder);
    expect(photoView.imageProvider, isA<ResizeImage>());
    final resized = photoView.imageProvider as ResizeImage;
    expect(resized.width, previewDecodeSizeFor(540, 2.0));
    expect(resized.height, previewDecodeSizeFor(1200, 2.0));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });

  test(
      'resolveImageFileExtension infers extension from local path, mime, uri, or data url',
      () {
    expect(
      resolveImageFileExtension(localPath: '/tmp/photo.JPG'),
      'jpg',
    );
    expect(
      resolveImageFileExtension(
        source: 'https://example.com/image?id=123',
        contentType: 'image/webp; charset=utf-8',
      ),
      'webp',
    );
    expect(
      resolveImageFileExtension(
        source: 'https://example.com/photo.jpeg?size=large',
      ),
      'jpeg',
    );
    expect(
      resolveImageFileExtension(
        source: 'data:image/jpeg;base64,/9j/4AAQ',
      ),
      'jpg',
    );
    expect(
      resolveImageFileExtension(
        source:
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      ),
      'png',
    );
  });

  testWidgets('全屏编辑器调整图片尺寸时同步更新 style 与 width/height 属性',
      (WidgetTester tester) async {
    const sampleImage =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

    final imageDelta = jsonEncode([
      {'insert': '调整尺寸测试\n'},
      {
        'insert': {'image': sampleImage},
        'attributes': {
          'width': '200',
          'height': '200',
          'style': 'width: 200; height: 200;',
        },
      },
      {'insert': '\n'},
    ]);

    final quoteWithImage = Quote(
      id: 'quote-resize-1',
      content: '调整尺寸测试\n',
      deltaContent: imageDelta,
      date: DateTime.now().toIso8601String(),
    );

    final mockSettings = _TestSettingsService();
    final mockLocation = _TestLocationService();
    final mockWeather = _TestWeatherService();
    final mockDatabase = _TestDatabaseService(fullQuote: quoteWithImage);
    final mockGuide = _TestFeatureGuideService();

    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: mockSettings),
          ChangeNotifierProvider<LocationService>.value(value: mockLocation),
          ChangeNotifierProvider<WeatherService>.value(value: mockWeather),
          ChangeNotifierProvider<DatabaseService>.value(value: mockDatabase),
          ChangeNotifierProvider<FeatureGuideService>.value(value: mockGuide),
          Provider<DraftService>.value(value: draftService),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...AppLocalizations.localizationsDelegates,
            FlutterQuillLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('zh'),
          home: NoteFullEditorPage(
            initialContent: quoteWithImage.content,
            initialQuote: quoteWithImage,
            allTags: const [],
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final quillEditorFinder = find.byType(QuillEditor);
    final imageFinder = find.descendant(
      of: quillEditorFinder,
      matching: find.byType(Image),
    );
    await tester.tap(imageFinder);
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.byType(SimpleDialog),
        matching: find.byIcon(Icons.settings_outlined),
      ),
    );
    await tester.pumpAndSettle();

    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(2));
    await tester.drag(sliders.first, const Offset(120, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    final editor = tester.widget<QuillEditor>(quillEditorFinder);
    final imageOp = editor.controller.document.toDelta().toList().firstWhere(
          (op) => op.data is Map && (op.data as Map).containsKey('image'),
        );
    final attrs = imageOp.attributes!;
    expect(attrs['width'], isNot('200'));
    expect(attrs['style'].toString(), contains('width: ${attrs['width']}'));
    expect(attrs['style'].toString(), contains('height: ${attrs['height']}'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 600));
  });
}
