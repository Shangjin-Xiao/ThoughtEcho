import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/widgets/note_list_view.dart';

Quote _quote({
  required String id,
  required String content,
  String? deltaContent,
  String? editSource,
}) {
  return Quote(
    id: id,
    content: content,
    date: DateTime(2026, 6, 9).toIso8601String(),
    deltaContent: deltaContent,
    editSource: editSource,
  );
}

void main() {
  group('NoteListView.shouldKeepAliveQuoteItem', () {
    test('普通文本不永久保活', () {
      final quote = _quote(
        id: 'plain',
        content: List.filled(8, 'plain text').join('\n'),
        editSource: 'inline',
      );

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isFalse);
    });

    test('短 fullscreen 富文本不永久保活', () {
      final delta = jsonEncode([
        {'insert': 'short rich text\n'},
      ]);
      final quote = _quote(
        id: 'short-rich',
        content: 'short rich text',
        deltaContent: delta,
        editSource: 'fullscreen',
      );

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isFalse);
    });

    test('需要折叠的 fullscreen 富文本保活', () {
      final content = List.filled(12, 'long rich text').join('\n');
      final delta = jsonEncode([
        {'insert': '$content\n'},
      ]);
      final quote = _quote(
        id: 'long-rich',
        content: content,
        deltaContent: delta,
        editSource: 'fullscreen',
      );

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isTrue);
    });

    test('包含媒体的 fullscreen 富文本保活', () {
      final delta = jsonEncode([
        {
          'insert': {'image': 'file:///tmp/image.jpg'},
        },
        {'insert': '\n'},
      ]);
      final quote = _quote(
        id: 'image-rich',
        content: 'image',
        deltaContent: delta,
        editSource: 'fullscreen',
      );

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isTrue);
    });

    test('保活口径由媒体解析决定，不由子串扫描决定', () {
      // 判定原本是三次 `deltaContent.contains(...)`，现在走 DeltaMediaCache。
      // 这里钉住「子串出现 ≠ 有媒体」：`image` 只是某个 op 的属性名时，
      // 子串扫描会当成有媒体而永久保活，解析不会。
      final delta = jsonEncode([
        {
          'insert': '短笔记\n',
          'attributes': {'image': 'not-an-embed'},
        },
      ]);
      expect(delta.contains('"image"'), isTrue);

      final quote = _quote(
        id: 'image-attribute-only',
        content: '短笔记',
        deltaContent: delta,
        editSource: 'fullscreen',
      );

      expect(NoteListView.shouldKeepAliveQuoteItem(quote), isFalse);
    });
  });

  group('分级有界保活窗口与滞回边界', () {
    test('保活半径、滞回、步进与空闲缓存区上限符合收紧配置', () {
      expect(NoteListViewState.plainKeepAliveWindowRadius, 6);
      expect(NoteListViewState.plainKeepAliveHysteresis, 2);
      expect(NoteListViewState.plainKeepAliveWindowStep, 2);
      expect(NoteListViewState.richKeepAliveWindowRadius, 10);
      expect(NoteListViewState.richKeepAliveHysteresis, 2);
      expect(NoteListViewState.maxIdleCacheExtentBoostPx, 800.0);
    });

    test('普通卡片入窗半径为 6、滞回退出半径为 8', () {
      // 首次进入窗口：<= 6 命中，7 不命中
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: false,
          isKeepAll: false,
          itemIndex: 16,
          centerIndex: 10,
          currentlyKeptAlive: false,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: false,
          isKeepAll: false,
          itemIndex: 17,
          centerIndex: 10,
          currentlyKeptAlive: false,
        ),
        isFalse,
      );

      // 已保活普通卡片滞回：距离 7、8 维持保活，距离 9 退出回收
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: false,
          isKeepAll: false,
          itemIndex: 18,
          centerIndex: 10,
          currentlyKeptAlive: true,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: false,
          isKeepAll: false,
          itemIndex: 19,
          centerIndex: 10,
          currentlyKeptAlive: true,
        ),
        isFalse,
      );
    });

    test('折叠态富媒体与可展开卡片按分级有界窗口回收（入窗 10、退出 12）', () {
      // 首次进入分级窗口：<= 10 命中，11 不命中
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: true,
          isKeepAll: false,
          itemIndex: 30,
          centerIndex: 20,
          currentlyKeptAlive: false,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: true,
          isKeepAll: false,
          itemIndex: 31,
          centerIndex: 20,
          currentlyKeptAlive: false,
        ),
        isFalse,
      );

      // 已保活折叠态富媒体卡片滞回：距离 12 维持保活，距离 13 释放不再永久驻留
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: true,
          isKeepAll: false,
          itemIndex: 32,
          centerIndex: 20,
          currentlyKeptAlive: true,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: true,
          isKeepAll: false,
          itemIndex: 33,
          centerIndex: 20,
          currentlyKeptAlive: true,
        ),
        isFalse,
      );
    });

    test('展开态卡片无视距离优先保活，短列表全量保活', () {
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: true,
          isRichTier: true,
          isKeepAll: false,
          itemIndex: 0,
          centerIndex: 100,
          currentlyKeptAlive: false,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: true,
          isRichTier: false,
          isKeepAll: false,
          itemIndex: 0,
          centerIndex: 100,
          currentlyKeptAlive: false,
        ),
        isTrue,
      );
      expect(
        NoteListView.computeKeepAliveForItem(
          isExpanded: false,
          isRichTier: false,
          isKeepAll: true,
          itemIndex: 12,
          centerIndex: 0,
          currentlyKeptAlive: false,
        ),
        isTrue,
      );
    });
  });
}
