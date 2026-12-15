part of '../note_full_editor_page.dart';

/// Document initialization, content processing, and memory-safe content
/// retrieval for the rich text editor.
extension _NoteEditorDocumentInit on _NoteFullEditorPageState {
  /// 异步获取完整笔记数据（去重保存 Future，供快速保存与 AI 入口等待补全）
  Future<void> _fetchFullQuote() {
    final existing = _editorState.fullQuoteFetchFuture;
    if (existing != null) return existing;
    if (!mounted || widget.initialQuote?.id == null) {
      return Future<void>.value();
    }

    final future = _runFetchFullQuote();
    _editorState.fullQuoteFetchFuture = future;
    return future;
  }

  Future<void> _runFetchFullQuote() async {
    if (!mounted || widget.initialQuote?.id == null) return;

    try {
      final db = Provider.of<DatabaseService>(context, listen: false);
      final fullQuote = await db.getQuoteById(widget.initialQuote!.id!);
      if (fullQuote != null && mounted) {
        _updateState(() {
          _editorState.isFullQuoteHydrated = true;
          _editorState.fullInitialQuote = fullQuote;
          // 如果列表页传入的是精简版 Quote，这里的补全不应被算作用户修改。
          _metadataState.hydrateAiAnalysisIfUnchanged(fullQuote.aiAnalysis);
        });
        logDebug('已获取完整笔记数据，ID: ${fullQuote.id}');
      }
    } catch (e) {
      logDebug('获取完整笔记数据失败: $e');
    } finally {
      if (!_editorState.isFullQuoteHydrated) {
        _editorState.fullQuoteFetchFuture = null;
      }
      if (mounted) {
        _updateState(() {
          _editorState.isLoadingFullQuote = false;
        });
      }
    }
  }

  /// 等待编辑模式下的 `getQuoteById` 补全完成（带短超时兜底）。
  ///
  /// 返回 `true` 表示无需补全或已完成完整记录补全，可安全执行整行保存；
  /// 返回 `false` 表示补全超时、失败或记录不存在，调用方必须中止整行写回以免覆盖
  /// 数据库中的 `ext_attributes`、`ai_analysis` 与 `summary`。
  Future<bool> _awaitFullQuoteHydration({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (widget.initialQuote?.id == null) {
      return true;
    }
    if (_editorState.isFullQuoteHydrated) {
      return true;
    }
    try {
      await _fetchFullQuote().timeout(timeout);
    } on TimeoutException {
      logDebug('等待完整笔记数据超时，中止整行写回以防覆盖未加载字段');
      return false;
    } catch (_) {
      // _runFetchFullQuote 内部已兜底记录异常
      return false;
    }
    return mounted && _editorState.isFullQuoteHydrated;
  }

  /// 显示编辑器功能引导：元数据和工具栏两个候选里只放一个。
  ///
  /// 原来是两个 `show` 前后脚调用，谁也没等谁——两个气泡会同时插进 Overlay
  /// 叠在屏幕上。现在一次只弹靠前的那个，另一个留到下次打开编辑器。
  void _showEditorGuide() {
    FeatureGuideHelper.showFirstAvailable(
      context: context,
      guides: [
        ('editor_metadata', _metadataButtonKey),
        ('editor_toolbar_usage', _toolbarGuideKey),
      ],
      autoDismissDuration: const Duration(milliseconds: 3200),
    );
  }

  /// 异步初始化文档内容
  /// 优先级 Fallback 逻辑：
  /// P1: 有富文本deltaContent → 直接使用
  /// P2: 内存充足且有纯文本content → 生成富文本表示
  /// P3: 内存紧张 → 使用纯文本
  /// P4: 其他错误 → 创建空文档并日志记录
  Future<void> _initializeDocumentAsync() async {
    try {
      final initialQuote = widget.initialQuote;
      final deltaContent = initialQuote?.deltaContent;
      final plainContent = initialQuote?.content;
      if (deltaContent != null && deltaContent.isNotEmpty) {
        // P1: 优先使用富文本内容
        logDebug('开始异步解析富文本内容...');

        // 使用内存安全的处理策略
        await _initializeRichTextContentSafely(deltaContent);
      } else if (plainContent != null && plainContent.isNotEmpty) {
        // P2: Fallback 到从纯文本生成富文本
        logDebug('无富文本内容，尝试从纯文本生成富文本表示...');
        await _initializeFromPlainTextFallback(plainContent);
      } else {
        logDebug('使用纯文本初始化编辑器');
        _editorState.richTextLoadFailed = false;
        _initializeAsPlainText();
      }
    } catch (e) {
      logDebug('文档初始化失败: $e，尝试使用纯文本fallback');
      _editorState.richTextLoadFailed =
          widget.initialQuote?.deltaContent != null;
      try {
        final plainContent = widget.initialQuote?.content ??
            _editorState.fullInitialQuote?.content;
        if (plainContent != null && plainContent.isNotEmpty) {
          await _initializeFromPlainTextFallback(plainContent);
        } else {
          _initializeAsPlainText();
        }
      } catch (fallbackError) {
        logDebug('纯文本fallback也失败: $fallbackError，初始化为空');
        _initializeAsPlainText();
      }
    } finally {
      _editorState.draftLoaded = true;
    }
  }

  TextSelection _clampSelection(TextSelection selection, int docLength) {
    if (!selection.isValid) {
      return const TextSelection.collapsed(offset: 0);
    }
    final maxOffset = docLength > 0 ? docLength - 1 : 0;
    final base = selection.baseOffset.clamp(0, maxOffset);
    final extent = selection.extentOffset.clamp(0, maxOffset);
    return selection.copyWith(baseOffset: base, extentOffset: extent);
  }

  /// P2 Fallback: 从纯文本生成富文本表示
  /// 确保内容不丢失，即使缺少原始deltaContent
  Future<void> _initializeFromPlainTextFallback(String plainText) async {
    try {
      logDebug('从纯文本生成富文本表示，长度: ${plainText.length}');

      final memoryManager = DeviceMemoryManager();
      final memoryPressure = await memoryManager.getMemoryPressureLevel();
      if (!mounted) return;

      if (memoryPressure >= 3) {
        // 内存临界：直接使用纯文本
        logDebug('内存临界，使用纯文本模式');
        _initializeAsPlainText(plainText);
        return;
      }

      // 生成简单的Delta格式富文本
      final generatedDelta = _generateDeltaFromPlainText(plainText);

      if (mounted) {
        final document = quill.Document.fromJson(generatedDelta);
        final selection = _clampSelection(
          _editorState.controller.selection,
          document.length,
        );
        final loadedDelta = document.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: document,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
        });
        logDebug('从纯文本生成的富文本初始化完成');
      }
    } catch (e) {
      logDebug('从纯文本生成富文本失败: $e');
      rethrow;
    }
  }

  /// 从纯文本生成基础Delta JSON格式
  /// 保留原始内容，同时提供基础格式支持
  List<dynamic> _generateDeltaFromPlainText(String plainText) {
    try {
      // 按段落分割文本
      final paragraphs = plainText.split('\n');
      final List<Map<String, dynamic>> ops = [];

      for (int i = 0; i < paragraphs.length; i++) {
        final paragraph = paragraphs[i];
        if (paragraph.isNotEmpty) {
          ops.add({
            'insert': paragraph,
          });
        }
        // 每段后添加换行符（除了最后一段）
        if (i < paragraphs.length - 1) {
          ops.add({'insert': '\n'});
        }
      }

      // 确保至少有一个换行符
      if (ops.isEmpty) {
        ops.add({'insert': '\n'});
      } else if (!ops.last.containsKey('insert') ||
          ops.last['insert'] != '\n') {
        ops.add({'insert': '\n'});
      }

      logDebug('生成的Delta操作数: ${ops.length}');
      return ops;
    } catch (e) {
      logDebug('生成Delta格式失败: $e，返回空文档');
      return [
        {'insert': plainText},
        {'insert': '\n'},
      ];
    }
  }

  /// 内存安全的富文本内容初始化
  Future<void> _initializeRichTextContentSafely(String deltaContent) async {
    try {
      final memoryManager = DeviceMemoryManager();
      final contentSize = deltaContent.length;

      logDebug(
        '开始内存安全的富文本初始化，内容大小: ${(contentSize / 1024).toStringAsFixed(1)}KB',
      );

      // 检查内存压力
      final memoryPressure = await memoryManager.getMemoryPressureLevel();
      if (!mounted) return;

      if (memoryPressure >= 3) {
        // 临界状态
        logDebug('内存不足，回退到纯文本模式');
        _editorState.richTextLoadFailed = true;
        final plainContent = widget.initialQuote?.content ??
            _editorState.fullInitialQuote?.content;
        _initializeAsPlainText(plainContent);
        return;
      }

      // 根据内容大小和内存压力选择处理策略
      if (contentSize > 10 * 1024 * 1024) {
        // 10MB以上
        logDebug('超大富文本内容，使用分段加载');
        await _initializeWithChunkedLoading(deltaContent);
      } else if (contentSize > 2 * 1024 * 1024 || memoryPressure >= 2) {
        // 2MB以上或高内存压力
        logDebug('大富文本内容，使用后台处理');
        await _initializeWithIsolate(deltaContent);
      } else {
        logDebug('普通富文本内容，直接处理');
        await _initializeDirectly(deltaContent);
      }
    } catch (e) {
      logDebug('富文本初始化失败: $e，回退到纯文本');
      _editorState.richTextLoadFailed = true;
      if (!mounted) return;
      final plainContent = widget.initialQuote?.content ??
          _editorState.fullInitialQuote?.content;
      _initializeAsPlainText(plainContent);
    }
  }

  /// 修复：直接初始化富文本内容，增加Delta格式验证
  Future<void> _initializeDirectly(String deltaContent) async {
    try {
      // 修复：验证Delta格式的完整性
      if (!_isValidDeltaFormat(deltaContent)) {
        throw const FormatException('Delta格式无效');
      }

      final deltaJson = jsonDecode(deltaContent);

      // 修复：验证解析后的JSON结构
      if (!_isValidDeltaJson(deltaJson)) {
        throw const FormatException('Delta JSON结构无效');
      }

      final document = quill.Document.fromJson(deltaJson);

      if (mounted) {
        final selection = _clampSelection(
          _editorState.controller.selection,
          document.length,
        );
        final loadedDelta = document.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: document,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
          _editorState.richTextLoadFailed = false;
        });
        logDebug('富文本内容直接初始化完成');
      }
    } catch (e) {
      logDebug('直接初始化失败: $e');
      rethrow;
    }
  }

  /// 修复：验证Delta格式的基本有效性
  bool _isValidDeltaFormat(String deltaContent) {
    try {
      if (deltaContent.trim().isEmpty) return false;

      // 基本JSON格式检查
      final decoded = jsonDecode(deltaContent);
      return decoded is List || decoded is Map;
    } catch (e) {
      return false;
    }
  }

  /// 修复：验证Delta JSON结构的有效性
  bool _isValidDeltaJson(dynamic deltaJson) {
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
        // 验证Document格式
        return deltaJson.containsKey('ops') && deltaJson['ops'] is List;
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  /// 使用Isolate初始化富文本内容
  Future<void> _initializeWithIsolate(String deltaContent) async {
    try {
      final deltaJson = await compute(
        _NoteFullEditorPageState._parseJsonInIsolate,
        deltaContent,
      );
      final document = quill.Document.fromJson(deltaJson);

      if (mounted) {
        final selection = _clampSelection(
          _editorState.controller.selection,
          document.length,
        );
        final loadedDelta = document.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: document,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
          _editorState.richTextLoadFailed = false;
        });
        logDebug('富文本内容后台初始化完成');
      }
    } catch (e) {
      logDebug('后台初始化失败: $e');
      rethrow;
    }
  }

  /// 修复：使用分段加载初始化超大富文本内容，优化内存管理
  Future<void> _initializeWithChunkedLoading(String deltaContent) async {
    try {
      // 对于超大内容，先创建一个空文档，然后逐步加载内容
      logDebug('开始分段加载超大富文本内容，大小: ${deltaContent.length} 字符');

      // 首先创建一个简单的占位符文档
      if (!mounted) return;
      final loadingMessage = AppLocalizations.of(context).loadingLargeDocument;
      final placeholderDocument = quill.Document()..insert(0, loadingMessage);

      if (mounted) {
        final selection = _clampSelection(
          _editorState.controller.selection,
          placeholderDocument.length,
        );
        final finalPlaceholderDoc = appendWindowInput(
          loadedDoc: placeholderDocument,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalPlaceholderDoc,
              selection: selection,
            ),
            newBaselineWindowDelta: placeholderDocument.toDelta(),
          );
        });
      }

      final deltaJson = await _processLargeContentSafely(deltaContent);

      if (deltaJson == null) {
        throw Exception('大型内容处理失败');
      }

      final document = quill.Document.fromJson(deltaJson);

      // 替换为实际文档
      if (mounted) {
        final selection = _clampSelection(
          _editorState.controller.selection,
          document.length,
        );
        final loadedDelta = document.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: document,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
          ignorePlaceholder: loadingMessage,
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
          _editorState.richTextLoadFailed = false;
        });
        logDebug('超大富文本内容分段加载完成');
      }
    } catch (e) {
      logDebug('分段加载失败: $e');
      rethrow;
    }
  }

  /// 获取针对当前设备优化的块大小
  Future<int> _getOptimalChunkSize() async {
    try {
      final memoryManager = DeviceMemoryManager();
      final memoryPressure = await memoryManager.getMemoryPressureLevel();

      // 根据内存压力级别调整块大小
      switch (memoryPressure) {
        case 0: // 内存充足
          return 4 * 1024 * 1024; // 4MB
        case 1: // 内存正常
          return 2 * 1024 * 1024; // 2MB
        case 2: // 内存紧张
          return 1 * 1024 * 1024; // 1MB
        case 3: // 内存临界
          return 512 * 1024; // 512KB
        default: // 内存不足或未知状态
          return 256 * 1024; // 256KB（最保守）
      }
    } catch (e) {
      logDebug('获取设备内存状况失败，使用默认块大小: $e');
      return 1024 * 1024; // 回退到1MB
    }
  }

  /// 安全处理大型内容。必须保持 Delta 原样，禁止为省内存丢弃媒体。
  Future<dynamic> _processLargeContentSafely(String deltaContent) async {
    try {
      final chunkSize = await _getOptimalChunkSize();
      logDebug('使用动态块大小: ${(chunkSize / 1024).toStringAsFixed(1)}KB');

      if (deltaContent.length > chunkSize) {
        logDebug('内容较大，使用后台无损解析');
      }

      return await compute(
        _NoteFullEditorPageState._parseJsonInIsolate,
        deltaContent,
      );
    } catch (e) {
      logDebug('大型内容处理失败: $e');
      return null;
    }
  }

  /// 快速启发式估算 Delta 内容序列化后的 JSON 字节大小，避免主线程 deltaData.toString() 调用
  int _estimateDeltaDataSize(dynamic deltaData) {
    if (deltaData == null) return 0;
    List<dynamic>? ops;
    if (deltaData is List) {
      ops = deltaData;
    } else if (deltaData is Map && deltaData['ops'] is List) {
      ops = deltaData['ops'] as List<dynamic>;
    }
    if (ops == null || ops.isEmpty) return 0;

    int totalChars = 0;
    for (final op in ops) {
      if (op is Map) {
        final insert = op['insert'];
        if (insert is String) {
          totalChars += insert.length;
        } else if (insert is Map) {
          for (final entry in insert.entries) {
            totalChars += entry.key.toString().length;
            final val = entry.value;
            if (val is String) {
              totalChars += val.length;
            } else if (val != null) {
              totalChars += val.toString().length;
            }
          }
          totalChars += 50;
        } else if (insert != null) {
          totalChars += 200; // 嵌入式多媒体节点估算值
        }
        final attributes = op['attributes'];
        if (attributes is Map) {
          for (final entry in attributes.entries) {
            totalChars += entry.key.toString().length;
            final val = entry.value;
            if (val is String) {
              totalChars += val.length;
            } else if (val is Map || val is List) {
              totalChars += val.toString().length;
            } else if (val != null) {
              totalChars += val.toString().length;
            }
            totalChars += 10;
          }
        }
        totalChars += 30; // JSON 结构开销估算值
      }
    }
    return totalChars * 2;
  }

  Future<String> _getDocumentContentSafely([
    NoteEditorDocumentSnapshot? snapshot,
  ]) async {
    try {
      final memoryManager = DeviceMemoryManager();
      final delta =
          snapshot?.delta ?? _editorState.controller.document.toDelta();
      final deltaData = delta.toJson();

      // 快速估算内容大小，不再执行 deltaData.toString()
      final estimatedSize = _estimateDeltaDataSize(deltaData);
      logDebug('文档内容估算大小: ${(estimatedSize / 1024).toStringAsFixed(1)}KB');

      // 检查内存压力
      final memoryPressure = await memoryManager.getMemoryPressureLevel();

      if (memoryPressure >= 3) {
        // 临界状态
        logDebug('内存不足，阻止富文本有损保存');
        throw const DeltaContentSerializationException('内存不足，无法无损保存富文本');
      }

      // 根据内容大小和内存压力选择处理策略
      if (estimatedSize > 5 * 1024 * 1024) {
        // 5MB以上
        logDebug('超大文档，使用后台无损处理');
        return await _getDocumentContentWithIsolate(deltaData);
      } else if (estimatedSize > 1 * 1024 * 1024 || memoryPressure >= 2) {
        // 1MB以上或高内存压力
        logDebug('大文档，使用后台处理');
        return await _getDocumentContentWithIsolate(deltaData);
      } else {
        logDebug('普通文档，直接处理');
        return DeltaContentSerializer.encode(deltaData);
      }
    } catch (e) {
      logDebug('获取文档内容失败: $e');
      if (e is DeltaContentSerializationException) {
        rethrow;
      }
      throw DeltaContentSerializationException(e.toString());
    }
  }

  /// 使用Isolate处理文档内容
  Future<String> _getDocumentContentWithIsolate(dynamic deltaData) async {
    try {
      return await compute(
        _NoteFullEditorPageState._encodeJsonInIsolate,
        deltaData,
      );
    } catch (e) {
      logDebug('后台处理失败: $e');
      if (e is DeltaContentSerializationException) {
        rethrow;
      }
      throw DeltaContentSerializationException(e.toString());
    }
  }
}
