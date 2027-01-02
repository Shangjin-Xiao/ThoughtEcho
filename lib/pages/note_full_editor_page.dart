import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:flex_color_picker/flex_color_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_quill_extensions/flutter_quill_extensions.dart';
import 'package:geolocator/geolocator.dart' show Position;
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart';
import '../models/quote_model.dart';
import '../models/thoughter_entry.dart';
import '../services/database_service.dart';
import '../services/location_service.dart';
import '../services/weather_service.dart';
import '../utils/app_logger.dart';
import '../utils/app_scroll_behavior.dart';
import '../utils/aptabase_helper.dart';
import '../utils/color_utils.dart';
import '../utils/icon_utils.dart';
import '../utils/string_utils.dart';
import '../utils/time_utils.dart';
import 'thoughter_page.dart';

import '../extensions/note_tag_localization_extension.dart';
import '../utils/delta_content_serializer.dart';
import '../utils/device_memory_manager.dart';
import '../widgets/quill_enhanced_toolbar_unified.dart';
import '../widgets/ai_options_menu.dart';
import '../utils/quill_editor_extensions.dart'; // 导入自定义embedBuilders
import '../services/temporary_media_service.dart';
import '../widgets/media_player_widget.dart';
import '../constants/app_constants.dart';
import '../services/media_file_service.dart';
import '../services/media_reference_service.dart';
import '../services/draft_service.dart'; // 导入草稿服务
import '../utils/feature_guide_helper.dart';
import '../utils/location_weather_helper.dart';
import '../services/settings_service.dart';
import '../controllers/note_editor_states.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/note_metadata_dialogs.dart';
import '../theme/theme_style.dart';
import 'nearby_location_picker.dart';

part 'note_editor/editor_document_init.dart';
part 'note_editor/editor_save_and_draft.dart';
part 'note_editor/editor_location_dialogs.dart';
part 'note_editor/editor_location_fetch.dart';
part 'note_editor/editor_build.dart';
part 'note_editor/editor_color_and_media.dart';
part 'note_editor/editor_metadata_dialog.dart';
part 'note_editor/editor_metadata_location_section.dart';
part 'note_editor/editor_map_picker.dart';
part 'note_editor/editor_metadata_ai_section.dart';
part 'note_editor/editor_ai_features.dart';

/// 富文本初始化策略枚举（用于阈值分流决策与单元测试验证）
@visibleForTesting
enum RichTextInitStrategy {
  direct,
  isolate,
  chunked,
  plainTextFallback,
}

class NoteFullEditorPage extends StatefulWidget {
  /// 富文本后台 Isolate 解码阈值（UTF-16 码元）。
  ///
  /// 256K 字符对应中文富文本约 435 KB UTF-8，主线程单次解码耗时位于 60fps
  /// 16.67ms 帧预算内；超过该阈值时统一下沉至后台 Isolate 解码与校验。
  static const int isolateDecodeCharThreshold = 256 * 1024;

  /// 超大富文本分段加载阈值（UTF-16 码元，保持 10M 不变）
  static const int chunkedLoadCharThreshold = 10 * 1024 * 1024;

  final String initialContent;
  final Quote? initialQuote;
  final List<NoteTag>? allTags;
  final String? initialAuthor;
  final String? initialWork;
  final bool skipDefaultMetadataAutofill;
  final bool isRestoredDraft; // 新增：标记是否为恢复的草稿
  final String? restoredDraftId; // 新增：恢复草稿的原始ID
  final bool isFromDailyQuote; // 新增：标记是否来自每日一言
  /// 新建笔记从快捷弹窗切入全屏编辑器时复用的预分配 ID。
  ///
  /// 与 `initialQuote.id`（表示数据库既有笔记、需走水合与 `updateQuote`）语义隔离：
  /// 仅在新建保存（`addQuote`）时复用该 ID，防止快捷弹窗先触发慢写/超时重试后再切全屏产生重复笔记。
  final String? draftNewNoteId;

  /// 保存成功后的回调，携带落库的笔记（用于调用方回写采纳状态）
  final void Function(Quote quote)? onSaved;

  /// 测试辅助：记录 NoteFullEditorPage 的 build 次数
  @visibleForTesting
  static int debugBuildCount = 0;

  /// 测试辅助：在草稿异步序列化阶段挂起，用于验证并发编辑与撤销竞态
  @visibleForTesting
  static Future<void> Function()? debugOnDraftSerializeHook;

  /// 测试辅助：在后台 Isolate 解码前挂起，用于验证加载窗口期早输入与提前退出
  @visibleForTesting
  static Future<void> Function()? debugBeforeIsolateParseHook;

  /// 根据富文本内容长度与内存压力等级选择初始化策略
  @visibleForTesting
  static RichTextInitStrategy selectRichTextInitStrategy({
    required int contentLength,
    required int memoryPressure,
  }) {
    if (memoryPressure >= 3) {
      return RichTextInitStrategy.plainTextFallback;
    }
    if (contentLength > chunkedLoadCharThreshold) {
      return RichTextInitStrategy.chunked;
    }
    if (contentLength > isolateDecodeCharThreshold || memoryPressure >= 2) {
      return RichTextInitStrategy.isolate;
    }
    return RichTextInitStrategy.direct;
  }

  /// 单次解码并校验 Quill Delta JSON 结构，供主线程与后台 Isolate 共用。
  ///
  /// 仅执行一次 JSON 解码并在解码后直接校验结构；空白、非法 JSON 或畸形节点
  /// 统一抛出 [FormatException]。
  @visibleForTesting
  static dynamic parseAndValidateDeltaJson(
    String deltaContent, {
    dynamic Function(String source)? decoder,
  }) {
    if (deltaContent.trim().isEmpty) {
      throw const FormatException('Delta格式无效');
    }

    final decoded = (decoder ?? jsonDecode)(deltaContent);
    if (!_isValidDeltaJson(decoded)) {
      throw const FormatException('Delta JSON结构无效');
    }
    return decoded;
  }

  /// 验证 Delta JSON 结构的有效性
  static bool _isValidDeltaJson(dynamic deltaJson) {
    try {
      if (deltaJson is List) {
        // 验证Delta操作数组
        for (final op in deltaJson) {
          if (op is! Map<String, dynamic>) return false;
          if (!op.containsKey('insert') &&
              !op.containsKey('retain') &&
              !op.containsKey('delete')) {
            return false;
          }
        }
        return true;
      } else if (deltaJson is Map<String, dynamic>) {
        // 验证Document格式（保留既有判定，交由下游 Document.fromJson 统一捕获回退）
        return deltaJson.containsKey('ops') && deltaJson['ops'] is List;
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  const NoteFullEditorPage({
    super.key,
    required this.initialContent,
    this.initialQuote,
    this.allTags,
    this.initialAuthor,
    this.initialWork,
    this.skipDefaultMetadataAutofill = false,
    this.isRestoredDraft = false, // 默认为 false
    this.restoredDraftId, // 恢复草稿的原始ID
    this.isFromDailyQuote = false, // 默认为 false
    this.draftNewNoteId,
    this.onSaved,
  });

  @override
  State<NoteFullEditorPage> createState() => _NoteFullEditorPageState();
}

class _NoteFullEditorPageState extends State<NoteFullEditorPage> {
  late final NoteEditorState _editorState;
  late final NoteEditorMetadataState _metadataState;
  final NoteEditorMediaState _mediaState = NoteEditorMediaState();

  String _createDraftStorageKey() {
    final restoredDraftId = widget.restoredDraftId;
    if (restoredDraftId != null && restoredDraftId.isNotEmpty) {
      return restoredDraftId;
    }
    final quoteId = widget.initialQuote?.id;
    if (quoteId != null && quoteId.isNotEmpty) return quoteId;
    final draftNewNoteId = widget.draftNewNoteId;
    if (draftNewNoteId != null && draftNewNoteId.isNotEmpty) {
      return 'new_note_$draftNewNoteId';
    }
    return 'new_note_${const Uuid().v4()}';
  }

  // 功能引导：元数据编辑按钮的 Key
  final GlobalKey _metadataButtonKey = GlobalKey();
  // 新增：工具栏气泡引导 Key
  final GlobalKey _toolbarGuideKey = GlobalKey();
  // Quill 底层编辑器 Key，用于在 Escape 触发退出前优先检查并收起浮动选区菜单
  final GlobalKey<quill.EditorState> _quillRawEditorKey =
      GlobalKey<quill.EditorState>();

  bool _isOpeningLocationPicker = false;
  bool _isPoppingAfterSave = false;

  void _updateState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  /// 在Isolate中单次解码并校验Delta JSON
  static dynamic _parseJsonInIsolate(String jsonString) {
    return NoteFullEditorPage.parseAndValidateDeltaJson(jsonString);
  }

  /// 在Isolate中编码JSON
  static String _encodeJsonInIsolate(dynamic data) {
    return DeltaContentSerializer.encode(data);
  }

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('note_editor');
    _metadataState = NoteEditorMetadataState(
      initialQuote: widget.initialQuote,
      initialAuthor: widget.initialAuthor,
      initialWork: widget.initialWork,
      initialTagIds: widget.initialQuote?.tagIds,
    );
    _editorState = NoteEditorState(
      initialPlainText: widget.initialContent,
      initialDeltaContent: widget.initialQuote?.deltaContent,
      draftStorageKey: _createDraftStorageKey(),
      restoredFromDraft: widget.isRestoredDraft,
      hasPersistedDraft: widget.isRestoredDraft ||
          (widget.restoredDraftId?.isNotEmpty ?? false) ||
          (widget.initialQuote?.id?.isNotEmpty ?? false),
    );

    // 如果是编辑模式，异步获取完整笔记数据
    if (widget.initialQuote != null && widget.initialQuote!.id != null) {
      _editorState
        ..beginFullQuoteHydration()
        ..setFullInitialQuote(widget.initialQuote); // 先使用传入的数据
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _fetchFullQuote();
      });
    }

    // 先初始化为基本控制器，避免阻塞UI
    _attachDraftListener();

    // 异步初始化文档内容
    _initializeDocumentAsync();

    // 新建笔记时，自动填充默认作者、出处和标签
    if (widget.initialQuote == null && !widget.skipDefaultMetadataAutofill) {
      try {
        final settingsService = Provider.of<SettingsService>(
          context,
          listen: false,
        );
        if (_metadataState.authorController.text.isEmpty &&
            settingsService.defaultAuthor != null &&
            settingsService.defaultAuthor!.isNotEmpty) {
          _metadataState.setAuthor(settingsService.defaultAuthor!);
        }
        if (_metadataState.workController.text.isEmpty &&
            settingsService.defaultSource != null &&
            settingsService.defaultSource!.isNotEmpty) {
          _metadataState.setWork(settingsService.defaultSource!);
        }
        if (_metadataState.selectedTagIds.isEmpty &&
            settingsService.defaultTagIds.isNotEmpty) {
          _metadataState.setSelectedTagIds(settingsService.defaultTagIds);
        }
      } catch (_) {
        // SettingsService 未注入时忽略
      }
    }
    _metadataState.captureInitialSnapshot();

    // 新建笔记时，读取用户偏好设置自动勾选位置/天气
    if (widget.initialQuote == null) {
      // 性能优化：延迟到首帧渲染后 300ms 执行，避免与页面动画竞争
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Future.delayed(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          final settingsService = Provider.of<SettingsService>(
            context,
            listen: false,
          );
          final autoLocation = settingsService.autoAttachLocation;
          final autoWeather = settingsService.autoAttachWeather;

          if (autoLocation || autoWeather) {
            setState(() {
              if (autoLocation) _metadataState.setShowLocation(true);
              if (autoWeather) _metadataState.setShowWeather(true);
            });
            // 自动获取位置和天气
            _fetchLocationWeatherWithNotification();
          }
        });
      });
    }

    // 性能优化：延迟显示功能引导，避免与编辑器初始化竞争
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 延迟 500ms 显示引导，确保编辑器完全初始化
      Future.delayed(const Duration(milliseconds: 500), () {
        if (mounted) {
          _showEditorGuide();
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    NoteFullEditorPage.debugBuildCount++;
    return _buildEditorPage(context);
  }

  @override
  void dispose() {
    // 未保存退出时，清理本会话导入而未被引用的媒体文件
    _cleanupSessionImportedMediaIfUnsaved();
    // 清理临时媒体文件（异步执行，不阻塞dispose）
    _cleanupTemporaryMedia();

    _editorState.dispose();
    _metadataState.dispose();
    _mediaState.dispose();

    super.dispose();
  }
}
