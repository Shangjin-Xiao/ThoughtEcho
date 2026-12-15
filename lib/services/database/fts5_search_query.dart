import 'package:sqflite/sqflite.dart';

/// FTS5 `trigram` 全文检索查询条件构建与可用性检测工具。
///
/// 使用 `trigram` 分词器作为候选集预筛（配合原有 `LIKE` 精确复核），
/// 保证在任意特殊字符（`%`、`_`、`"` 等）与大小写规则下与原 `LIKE` 语义 100% 等价；
/// 当最长连续字面量片段不足 3 个 Unicode 码点时返回 `null`，自动旁路 FTS5 回退基表扫描。
class Fts5SearchQuery {
  Fts5SearchQuery._();

  static final RegExp _likeWildcardSplitRegex = RegExp(r'[%_\u0000]+');
  static final RegExp _safeColumnNameRegex =
      RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

  /// 仅在确认 FTS5 表存在后缓存 `true`，避免测试或升级过程中的临时缺表状态被永久缓存。
  static final Expando<Map<String, bool>> _ftsTableAvailabilityCache =
      Expando<Map<String, bool>>('Fts5TableAvailability');

  /// 将原始搜索词转换为安全的 FTS5 `trigram` MATCH 表达式。
  ///
  /// - 若 [rawQuery] 为空、包含 NUL 字符，或按 SQLite `LIKE` 通配符（`%`、`_`）切分后
  ///   不存在长度 >= 3 个 Unicode 码点的连续字面量片段，返回 `null`（自动回退 `LIKE`）。
  /// - 若指定 [column]，要求符合安全标识符白名单，生成 `column : "segment"` 形式。
  /// - 多个达标字面量片段以 ` AND ` 连接，确保候选集是 `LIKE '%rawQuery%'` 的严格超集。
  static String? buildMatchExpression(
    String? rawQuery, {
    String? column,
  }) {
    if (rawQuery == null || rawQuery.isEmpty) {
      return null;
    }
    if (rawQuery.contains('\u0000')) {
      return null;
    }
    if (column != null && !_safeColumnNameRegex.hasMatch(column)) {
      throw ArgumentError.value(column, 'column', 'Invalid FTS5 column name');
    }

    final literalSegments = rawQuery
        .split(_likeWildcardSplitRegex)
        .where((segment) => segment.runes.length >= 3)
        .toList(growable: false);

    if (literalSegments.isEmpty) {
      return null;
    }

    final clauses = literalSegments.map((segment) {
      final escaped = segment.replaceAll('"', '""');
      if (column != null) {
        return '$column : "$escaped"';
      }
      return '"$escaped"';
    });

    return clauses.join(' AND ');
  }

  /// 检测指定连接上是否存在给定名称的 FTS5 虚拟表。
  ///
  /// 用于兼容测试中通过 `setTestDatabase` 注入的最小手工建表临时库（无 FTS5 表时自动回退）。
  static Future<bool> hasFtsTable(
    DatabaseExecutor db,
    String tableName,
  ) async {
    final cache = _ftsTableAvailabilityCache[db];
    if (cache != null && cache[tableName] == true) {
      return true;
    }

    final rows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      <Object?>[tableName],
    );
    final exists = rows.isNotEmpty;
    if (exists) {
      final target = cache ?? <String, bool>{};
      target[tableName] = true;
      _ftsTableAvailabilityCache[db] = target;
    }
    return exists;
  }

  /// 清除指定连接上的 FTS5 可用性缓存。
  static void invalidateCache(DatabaseExecutor db) {
    _ftsTableAvailabilityCache[db] = null;
  }
}
