part of '../smart_push_service.dart';

/// 平台相关 — 时区、AlarmManager、WorkManager、本地通知调度
extension SmartPushPlatform on SmartPushService {
  /// 取消周期性备用任务
  Future<void> _cancelPeriodicFallbackTask() async {
    if (!_isAndroid && !_isIOS) return;

    try {
      await Workmanager().cancelByUniqueName('smart_push_periodic_check');
      AppLogger.d('已取消 WorkManager 周期性备用任务');
    } catch (e) {
      AppLogger.w('取消周期性备用任务失败', error: e);
    }
  }

  /// 检查是否可以调度精确闹钟
  ///
  /// Android 12+ 需要 SCHEDULE_EXACT_ALARM 权限，Android 14+ 默认不授予
  Future<bool> _canScheduleExactAlarms() async {
    final override = _canScheduleExactAlarmsOverride;
    if (override != null) {
      return override();
    }
    if (!_isAndroid) return true;

    try {
      final androidPlugin =
          _notificationsPlugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final canSchedule =
            await androidPlugin.canScheduleExactNotifications() ?? false;
        return canSchedule;
      }
      return true; // 无法确定时默认允许
    } catch (e) {
      AppLogger.w('检查精确闹钟权限失败', error: e);
      return false; // 失败时保守处理，使用降级方案
    }
  }

  /// 判断 Android 是否应使用系统本地通知预调度队列（无需后台冷启动 Dart Isolate）
  Future<bool> shouldUseAndroidPreScheduledNotifications() {
    return _shouldUseAndroidPreScheduledNotifications();
  }

  Future<bool> _shouldUseAndroidPreScheduledNotifications({
    bool? canScheduleExact,
  }) async {
    if (!_isAndroid) return false;
    if (DistributionConfig.isPlayStore) return true;
    final exactGranted = canScheduleExact ?? await _canScheduleExactAlarms();
    return !exactGranted;
  }

  /// 注册低频周期性预调度续期任务（每 24 小时由系统 JobScheduler 滚动续期未来 3 天本地通知队列，不使用前台服务）
  Future<void> _registerPreScheduleRenewalTask() async {
    final override = _registerPreScheduleRenewalOverride;
    if (override != null) {
      await override();
      return;
    }
    if (!_isAndroid) return;

    try {
      await Workmanager().registerPeriodicTask(
        SmartPushService._preScheduleRenewalUniqueName,
        kPreScheduleRenewTask,
        frequency: SmartPushService._preScheduleRenewalFrequency,
        initialDelay: SmartPushService._preScheduleRenewalFrequency,
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      );
      AppLogger.d('已注册预调度通知队列后台续期任务 (24h)');
    } catch (e) {
      AppLogger.w('注册预调度通知队列后台续期任务失败', error: e);
    }
  }

  /// 取消预调度续期后台任务
  Future<void> _cancelPreScheduleRenewalTask() async {
    final override = _cancelPreScheduleRenewalOverride;
    if (override != null) {
      await override();
      return;
    }
    if (!_isAndroid) return;

    try {
      await Workmanager().cancelByUniqueName(
        SmartPushService._preScheduleRenewalUniqueName,
      );
      AppLogger.d('已取消预调度通知队列后台续期任务');
    } catch (e) {
      AppLogger.w('取消预调度通知队列后台续期任务失败', error: e);
    }
  }

  /// 取消旧版 Android AlarmManager 与一次性/高频 WorkManager 后台推送任务（保留预调度续期任务，避免后台续期执行时自取消）
  Future<void> _cancelLegacyAndroidPushTasks({bool force = false}) async {
    if (!_isAndroid) return;
    if (_legacyAndroidTasksCleared && !force) return;

    for (int i = 0; i < 10; i++) {
      try {
        await AndroidAlarmManager.cancel(SmartPushService._androidAlarmId + i);
      } catch (_) {}
      try {
        await Workmanager().cancelByUniqueName('android_push_fallback_$i');
      } catch (_) {}
    }
    try {
      await AndroidAlarmManager.cancel(SmartPushService._dailyQuoteAlarmId);
    } catch (_) {}
    try {
      await Workmanager().cancelByUniqueName('daily_quote_fallback');
    } catch (_) {}
    await _cancelPeriodicFallbackTask();
    _legacyAndroidTasksCleared = true;
  }

  /// 取消所有 Android AlarmManager 与 WorkManager 后台调度任务
  Future<void> _cancelAndroidBackgroundTasks() async {
    if (!_isAndroid) return;
    await _cancelLegacyAndroidPushTasks(force: true);
    await _cancelPreScheduleRenewalTask();
  }

  List<_PreScheduledEntry> _loadTrackedPreScheduledEntries() {
    try {
      final raw = _mmkv.getString(SmartPushService._preScheduledEntriesKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map(
            (item) => _PreScheduledEntry.fromJson(
              Map<String, dynamic>.from(item),
            ),
          )
          .where((entry) => entry.id >= 0)
          .toList();
    } catch (e) {
      AppLogger.w('读取已追踪预调度通知列表失败', error: e);
      return const [];
    }
  }

  Future<void> _saveTrackedPreScheduledEntries(
    List<_PreScheduledEntry> entries, {
    int? expectedGeneration,
    int? expectedSettingsGeneration,
    int? expectedEpoch,
    int? expectedScheduleEpoch,
    int? expectedCommitSeq,
    bool fromBackground = false,
  }) async {
    try {
      if (expectedGeneration != null &&
          !_isScheduleGenerationCurrent(expectedGeneration)) {
        return;
      }
      if (expectedSettingsGeneration != null &&
          !_isSettingsMutationGenerationCurrent(expectedSettingsGeneration)) {
        return;
      }
      if (expectedEpoch != null ||
          expectedScheduleEpoch != null ||
          expectedCommitSeq != null) {
        await _reloadSharedStorageIfSupported();
        if (expectedGeneration != null &&
            !_isScheduleGenerationCurrent(expectedGeneration)) {
          return;
        }
        if (expectedSettingsGeneration != null &&
            !_isSettingsMutationGenerationCurrent(expectedSettingsGeneration)) {
          return;
        }
        if ((expectedEpoch != null &&
                _readStoredSettingsEpoch() != expectedEpoch) ||
            (expectedScheduleEpoch != null &&
                _readStoredScheduleEpoch() != expectedScheduleEpoch) ||
            (expectedCommitSeq != null &&
                _readStoredNotificationCommitSeq() != expectedCommitSeq) ||
            (fromBackground && _areStoredSettingsAllDisabled())) {
          return;
        }
      }
      if (entries.isEmpty) {
        await _mmkv.remove(SmartPushService._preScheduledEntriesKey);
        return;
      }
      final encoded = jsonEncode(entries.map((e) => e.toJson()).toList());
      await _mmkv.setString(SmartPushService._preScheduledEntriesKey, encoded);
    } catch (e) {
      AppLogger.w('保存预调度通知追踪列表失败', error: e);
    }
  }

  /// 查询系统本地通知队列中仍处于待触发状态（尚未由 ScheduledNotificationReceiver 送达）的通知 ID 集合。
  ///
  /// 在无精确闹钟权限（inexactAllowWhileIdle）场景下，即使当前时间已过计划时间点（epochMs <= nowMs），
  /// 只要系统尚未送达该通知，其 ID 仍会保留在 pendingNotificationRequests 中。
  Future<Set<int>?> _queryPendingLocalNotificationIds() async {
    try {
      final pending = await _notificationsPlugin.pendingNotificationRequests();
      return pending.map((request) => request.id).toSet();
    } catch (_) {
      return null;
    }
  }

  /// 查询系统通知栏中当前仍可见（尚未被用户划掉或点击清除）的本地通知 ID 集合。
  Future<Set<int>?> _queryActiveLocalNotificationIds() async {
    if (!_isAndroid) return null;
    try {
      final active = await _notificationsPlugin.getActiveNotifications();
      return active.map((item) => item.id).whereType<int>().toSet();
    } catch (_) {
      return null;
    }
  }

  bool _isEntryDisabledByCurrentSettings(_PreScheduledEntry entry) {
    if (entry.isDailyQuote) {
      return !_settings.dailyQuotePushEnabled;
    }
    if (!_settings.enabled) {
      return true;
    }
    if (_settings.pushMode != PushMode.smart) {
      if (!_settings.pushTimeSlots.any((s) => s.enabled)) {
        return true;
      }
      if (entry.slotHour != null && entry.slotMinute != null) {
        return !_settings.pushTimeSlots.any(
          (s) =>
              s.enabled &&
              s.hour == entry.slotHour &&
              s.minute == entry.slotMinute,
        );
      }
    }
    return false;
  }

  /// 对账并取消不再处于当前有效计划内、或关联笔记已被隐藏/删除的预调度通知。
  ///
  /// 返回实际被取消的通知 ID 集合与因关联笔记被隐藏/删除而失效的通知 ID 集合。
  Future<({Set<int> cancelledIds, Set<int> invalidatedIds})>
      _reconcileTrackedPreScheduledNotifications({
    required Set<int> activeIds,
    required bool futureOnly,
    Set<String>? visibleNoteIds,
    List<_PreScheduledEntry>? entriesOverride,
    Set<int>? pendingRequestIds,
    bool alreadyQueriedPendingIds = false,
    bool canScheduleExact = true,
    Set<int> retainedOverduePendingIds = const <int>{},
  }) async {
    final previousEntries =
        entriesOverride ?? _loadTrackedPreScheduledEntries();
    if (previousEntries.isEmpty) {
      return (cancelledIds: const <int>{}, invalidatedIds: const <int>{});
    }

    final effectivePendingIds = alreadyQueriedPendingIds
        ? pendingRequestIds
        : (pendingRequestIds ?? await _queryPendingLocalNotificationIds());

    final cancelledIds = <int>{};
    final invalidatedIds = <int>{};
    final nowMs = _now().millisecondsSinceEpoch;
    for (final entry in previousEntries) {
      final hasInvalidatedNote = visibleNoteIds != null &&
          entry.noteId != null &&
          !visibleNoteIds.contains(entry.noteId);
      if (hasInvalidatedNote) {
        invalidatedIds.add(entry.id);
      } else {
        if (activeIds.contains(entry.id)) continue;
        if (entry.epochMs <= nowMs) {
          final isStillPending = effectivePendingIds != null
              ? effectivePendingIds.contains(entry.id)
              : (!canScheduleExact && !entry.accounted);
          if (isStillPending) {
            if (futureOnly || retainedOverduePendingIds.contains(entry.id)) {
              continue;
            }
          } else {
            if (futureOnly || !_isEntryDisabledByCurrentSettings(entry)) {
              continue;
            }
          }
        }
      }
      cancelledIds.add(entry.id);
      try {
        await _notificationsPlugin.cancel(entry.id);
      } catch (e) {
        AppLogger.w('取消过期预调度通知失败 (ID: ${entry.id})', error: e);
      }
    }
    return (cancelledIds: cancelledIds, invalidatedIds: invalidatedIds);
  }

  /// 初始化时区 - 正确设置设备本地时区
  Future<void> _initializeTimezone() async {
    if (!tz.timeZoneDatabase.isInitialized) {
      tz_data.initializeTimeZones();
    }

    // 获取设备时区并设置为本地时区
    try {
      final String timeZoneName = await _getDeviceTimeZone();
      final location =
          _tryGetTzLocation(timeZoneName) ?? tz.getLocation(timeZoneName);
      tz.setLocalLocation(location);
      AppLogger.d('时区设置为: $timeZoneName');
    } catch (e) {
      // 降级：使用 UTC 偏移量估算时区
      AppLogger.w('获取设备时区失败，使用偏移量估算: $e');
      final now = DateTime.now();
      final offset = now.timeZoneOffset;
      final hours = offset.inHours;

      // 尝试找到匹配的时区
      String fallbackZone = 'Asia/Shanghai'; // 默认
      if (hours >= 8) {
        fallbackZone = 'Asia/Shanghai';
      } else if (hours >= 5 && hours < 8) {
        fallbackZone = 'Asia/Kolkata';
      } else if (hours >= 0 && hours < 5) {
        fallbackZone = 'Europe/London';
      } else if (hours >= -5 && hours < 0) {
        fallbackZone = 'America/New_York';
      } else {
        fallbackZone = 'America/Los_Angeles';
      }

      try {
        tz.setLocalLocation(tz.getLocation(fallbackZone));
        AppLogger.d('使用降级时区: $fallbackZone');
      } catch (_) {
        // 最终降级：使用 UTC
        tz.setLocalLocation(tz.UTC);
        AppLogger.w('无法设置时区，使用 UTC');
      }
    }
  }

  static const List<String> _canonicalIanaZones = <String>[
    'UTC',
    'Asia/Shanghai',
    'Asia/Tokyo',
    'Asia/Seoul',
    'Asia/Hong_Kong',
    'Asia/Taipei',
    'Asia/Singapore',
    'Asia/Kolkata',
    'Asia/Dubai',
    'Europe/London',
    'Europe/Paris',
    'Europe/Berlin',
    'Europe/Moscow',
    'America/New_York',
    'America/Chicago',
    'America/Denver',
    'America/Los_Angeles',
    'America/Phoenix',
    'America/Toronto',
    'America/Vancouver',
    'America/Sao_Paulo',
    'Australia/Sydney',
    'Pacific/Auckland',
  ];

  static final RegExp _posixEtcGmtPattern = RegExp(
    r'^Etc/GMT(?:([+-]?\d{1,2}))?$',
  );

  tz.Location? _tryGetTzLocation(String? zoneName) {
    if (zoneName == null || zoneName.trim().isEmpty) return null;
    final trimmed = zoneName.trim();
    try {
      return tz.getLocation(trimmed);
    } catch (_) {
      final match = _posixEtcGmtPattern.firstMatch(trimmed);
      if (match == null) return null;
      final rawOffset = match.group(1);
      final posixHours = (rawOffset == null || rawOffset.isEmpty)
          ? 0
          : int.tryParse(rawOffset);
      if (posixHours == null) return null;
      // POSIX Etc/GMT 符号与 ISO 偏移相反：Etc/GMT-8 表示 UTC+8，Etc/GMT+5 表示 UTC-5。
      final utcOffsetHours = -posixHours;
      if (utcOffsetHours < -14 || utcOffsetHours > 14) return null;
      final abbreviation = utcOffsetHours == 0
          ? 'GMT'
          : '${utcOffsetHours > 0 ? '+' : '-'}${utcOffsetHours.abs().toString().padLeft(2, '0')}';
      final location = tz.Location(
        trimmed,
        [tz.minTime],
        [0],
        [
          tz.TimeZone(
            utcOffsetHours * Duration.millisecondsPerHour,
            isDst: false,
            abbreviation: abbreviation,
          ),
        ],
      );
      if (tz.timeZoneDatabase.isInitialized) {
        tz.timeZoneDatabase.add(location);
      }
      return location;
    }
  }

  /// 获取设备时区名称（兼顾前台 Activity 与无界面 WorkManager Isolate）
  Future<String> _getDeviceTimeZone() async {
    final override = _timeZoneOverride;
    if (override != null && override.isNotEmpty) {
      return override;
    }
    if (kIsWeb) {
      return 'UTC';
    }

    try {
      final probeInstant = DateTime.fromMillisecondsSinceEpoch(
        _now().millisecondsSinceEpoch,
      );
      final probe = _localTimeZoneProbeOverride?.call() ??
          (
            name: probeInstant.timeZoneName.trim(),
            offset: probeInstant.timeZoneOffset,
          );

      // 1. Android: 优先通过 MethodChannel、Application 预同步的 SharedPreferences 或系统属性解析精确 IANA ID
      if (_isAndroid) {
        if (PlatformHelper.isAndroid) {
          const channel = MethodChannel('com.shangjin.thoughtecho/timezone');
          try {
            final String? timeZone = await channel.invokeMethod('getTimeZone');
            if (_tryGetTzLocation(timeZone) != null) {
              final resolved = timeZone!.trim();
              await _mmkv.setString(
                SmartPushService._deviceTimeZoneKey,
                resolved,
              );
              return resolved;
            }
          } catch (_) {
            // 无界面后台 Isolate 中 MainActivity 通道不可用，继续走持久化/系统属性/时区库匹配
          }
        }

        await _reloadSharedStorageIfSupported();
        final persistedZone =
            _mmkv.getString(SmartPushService._deviceTimeZoneKey);
        final persistedLoc = _tryGetTzLocation(persistedZone);
        if (persistedLoc != null) {
          final persistedOffset =
              tz.TZDateTime.from(probeInstant, persistedLoc).timeZoneOffset;
          if (_localTimeZoneProbeOverride == null ||
              persistedOffset == probe.offset) {
            return persistedZone!.trim();
          }
        }

        final sysZone = await PlatformHelper.readAndroidSystemTimeZone();
        if (_tryGetTzLocation(sysZone) != null) {
          final resolved = sysZone!.trim();
          await _mmkv.setString(SmartPushService._deviceTimeZoneKey, resolved);
          return resolved;
        }
      }

      return _resolveIanaZoneFromLocalProbe(
        probeInstant: probeInstant,
        timeZoneName: probe.name,
        timeZoneOffset: probe.offset,
      );
    } catch (e) {
      AppLogger.w('获取设备时区失败: $e');
      return 'UTC';
    }
  }

  String _resolveIanaZoneFromLocalProbe({
    required DateTime probeInstant,
    required String timeZoneName,
    required Duration timeZoneOffset,
  }) {
    final persistedZone = _mmkv.getString(SmartPushService._deviceTimeZoneKey);
    final persistedLoc = _tryGetTzLocation(persistedZone);
    if (persistedLoc != null &&
        tz.TZDateTime.from(probeInstant, persistedLoc).timeZoneOffset ==
            timeZoneOffset) {
      return persistedZone!.trim();
    }

    if (timeZoneName.contains('/') && !timeZoneName.startsWith('Etc/')) {
      final directLoc = _tryGetTzLocation(timeZoneName);
      if (directLoc != null &&
          tz.TZDateTime.from(probeInstant, directLoc).timeZoneOffset ==
              timeZoneOffset) {
        return timeZoneName;
      }
    }

    final orderedCandidates = <String>[
      ..._canonicalIanaZones,
      for (final key in tz.timeZoneDatabase.locations.keys)
        if (key.contains('/') &&
            !key.startsWith('Etc/') &&
            !_canonicalIanaZones.contains(key))
          key,
      for (final key in tz.timeZoneDatabase.locations.keys)
        if (!key.contains('/') && !_canonicalIanaZones.contains(key)) key,
    ];

    if (timeZoneName.isNotEmpty) {
      for (final zoneId in orderedCandidates) {
        final loc = _tryGetTzLocation(zoneId);
        if (loc == null) continue;
        final candidateTz = tz.TZDateTime.from(probeInstant, loc);
        if (candidateTz.timeZoneOffset == timeZoneOffset &&
            candidateTz.timeZoneName == timeZoneName) {
          return zoneId;
        }
      }

      final directLoc = _tryGetTzLocation(timeZoneName);
      if (directLoc != null &&
          tz.TZDateTime.from(probeInstant, directLoc).timeZoneOffset ==
              timeZoneOffset) {
        return timeZoneName;
      }
    }

    for (final zoneId in orderedCandidates) {
      final loc = _tryGetTzLocation(zoneId);
      if (loc == null) continue;
      final candidateTz = tz.TZDateTime.from(probeInstant, loc);
      if (candidateTz.timeZoneOffset == timeZoneOffset) {
        return zoneId;
      }
    }

    return 'UTC';
  }

  /// 调度单个 Alarm
  ///
  /// 返回 `false` 表示在异步加载共享候选快照期间调度上下文已失效，调用方应立即中止本轮重排。
  Future<bool> _scheduleSingleAlarm(
    int idIndex,
    tz.TZDateTime scheduledDate,
    PushTimeSlot slot, {
    Future<({SmartPushCandidateIndex? index, bool valid})> Function()?
        sharedCandidateIndexLoader,
  }) async {
    Future<({bool valid, _PushContent? content, bool allowLookup})>
        resolveSharedContent() async {
      if (sharedCandidateIndexLoader == null) {
        return (valid: true, content: null, allowLookup: true);
      }
      final loaded = await sharedCandidateIndexLoader();
      if (!loaded.valid) {
        return (valid: false, content: null, allowLookup: false);
      }
      final precomputed = _selectPrecomputedContentFromIndex(
        loaded.index,
        referenceTime: scheduledDate,
      );
      return (valid: true, content: precomputed, allowLookup: false);
    }

    // 1. Android: 优先使用 AlarmManager 实现精确定时
    if (_isAndroid) {
      // 先检查精确闹钟权限
      final canScheduleExact = await _canScheduleExactAlarms();

      if (canScheduleExact && !DistributionConfig.isPlayStore) {
        try {
          _legacyAndroidTasksCleared = false;
          await AndroidAlarmManager.oneShotAt(
            scheduledDate,
            SmartPushService._androidAlarmId + idIndex,
            backgroundPushCallback,
            exact: true,
            wakeup: true,
            rescheduleOnReboot: true,
            allowWhileIdle: true,
          );
          AppLogger.i(
            '已设定常规 Alarm: $scheduledDate (ID: ${SmartPushService._androidAlarmId + idIndex})',
          );
          return true; // 成功，直接返回
        } catch (e) {
          AppLogger.e('设定常规 Alarm 失败', error: e);
          // 继续降级到本地通知
        }
      }

      final resolved = await resolveSharedContent();
      if (!resolved.valid) return false;

      final notificationId =
          SmartPushService.deterministicPreScheduledNotificationId(
        scheduledDate,
        slotIndex: idIndex,
      );
      await _scheduleLocalNotification(
        notificationId,
        scheduledDate,
        slot,
        precomputedContent: resolved.content,
        allowContentLookup: resolved.allowLookup,
        canScheduleExactOverride: canScheduleExact,
      );
      return true;
    }
    // 2. iOS: 使用 WorkManager 注册后台任务
    else if (_isIOS) {
      final resolved = await resolveSharedContent();
      if (!resolved.valid) return false;

      // iOS 使用本地通知作为用户可见的提醒
      await _scheduleLocalNotification(
        idIndex,
        scheduledDate,
        slot,
        precomputedContent: resolved.content,
        allowContentLookup: resolved.allowLookup,
      );

      // 同时注册 WorkManager 任务以执行后台逻辑（如数据刷新）
      // 注意：iOS 不支持精确定时执行代码，这里注册的是一次性任务，
      // 系统会在"合适的时候"运行。为了周期性检查，我们使用 registerOneOffTask
      // 并在执行完后重新注册。
      try {
        // 计算初始延迟
        final now = DateTime.now();
        final delay = scheduledDate.difference(now);

        await Workmanager().registerOneOffTask(
          'ios_push_check_$idIndex', // 唯一ID
          'com.shangjin.thoughtecho.backgroundPush', // 任务名称
          initialDelay: delay > Duration.zero ? delay : Duration.zero,
          constraints: Constraints(
            networkType: NetworkType.connected, // 需要网络来获取天气/一言
          ),
          existingWorkPolicy: ExistingWorkPolicy.replace,
          inputData: {'triggerKind': 'smartPush'},
        );
        AppLogger.i('已注册 iOS 后台任务: 延迟 ${delay.inMinutes} 分钟');
      } catch (e) {
        AppLogger.w('注册 iOS 后台任务失败', error: e);
      }
      return true;
    }
    // 3. 其他平台：仅本地通知
    else {
      final resolved = await resolveSharedContent();
      if (!resolved.valid) return false;

      await _scheduleLocalNotification(
        idIndex,
        scheduledDate,
        slot,
        precomputedContent: resolved.content,
        allowContentLookup: resolved.allowLookup,
      );
      return true;
    }
  }

  /// 使用本地通知调度（降级方案）
  ///
  /// Android 12+ 需要精确闹钟权限才能使用 exactAllowWhileIdle 模式。
  /// 当权限不可用时，自动降级到 inexactAllowWhileIdle 模式（时间可能有 15 分钟误差）。
  Future<bool> _scheduleLocalNotification(
    int id,
    tz.TZDateTime scheduledDate,
    PushTimeSlot slot, {
    bool isDailyQuote = false,
    _PushContent? precomputedContent,
    bool allowContentLookup = true,
    bool? canScheduleExactOverride,
    bool persistSingleTrackedEntry = true,
  }) async {
    try {
      await _ensureNotificationReady();
      // Android 批量预调度优先复用本地预计算内容，绝不在调度阶段请求外网；
      // iOS/非 Android 单条独立每日一言恢复提供商感知解析，保证无本地笔记时仍能展示在线一言
      _PushContent? content = precomputedContent;
      if (content == null && allowContentLookup) {
        if (isDailyQuote) {
          final nowLocal = tz.TZDateTime.from(_now(), tz.local);
          final isFutureCalendarDay = scheduledDate.year != nowLocal.year ||
              scheduledDate.month != nowLocal.month ||
              scheduledDate.day != nowLocal.day;
          final resolved = _isAndroid
              ? await _resolvePreScheduleDailyQuote()
              : await _resolveStandaloneDailyQuote(
                  updateTodayCache: !isFutureCalendarDay,
                );
          if (resolved != null) {
            content = _PushContent(
              title: '📖 每日一言',
              body: _buildNotificationBody(resolved.quote),
              noteId: null,
              sourceNoteId: resolved.sourceNoteId,
              contentType: 'dailyQuote',
              dailyQuoteData: resolved.quoteData,
              quoteSourceFingerprint: resolved.quoteSourceFingerprint,
            );
          }
        } else {
          content = await _getPrecomputedContent(referenceTime: scheduledDate);
        }
      }

      final isDailyQuoteContent = isDailyQuote ||
          (content?.contentType == 'dailyQuote' && content?.noteId == null);

      final androidActions = _buildAndroidNoteActions(
        noteId: content?.noteId,
        isDailyQuote: isDailyQuoteContent,
      );

      final androidDetails = AndroidNotificationDetails(
        SmartPushService._notificationChannelId,
        SmartPushService._notificationChannelName,
        channelDescription: '回顾过去的笔记和每日一言',
        importance: Importance.high,
        priority: Priority.high,
        actions: androidActions,
        styleInformation: content != null && content.body.length > 50
            ? BigTextStyleInformation(content.body)
            : null,
      );

      const iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      );

      final details = NotificationDetails(
        android: androidDetails,
        iOS: iosDetails,
      );

      // 检查精确闹钟权限，决定使用哪种调度模式
      final canScheduleExact =
          canScheduleExactOverride ?? await _canScheduleExactAlarms();
      final scheduleMode = canScheduleExact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle;

      if (!canScheduleExact) {
        AppLogger.w('精确闹钟权限不可用，使用 inexact 模式调度本地通知（时间可能有 15 分钟误差）');
      }

      // 构建 payload，确保通知点击时能正确路由并定位到该通知对应的展示内容、通知 ID 与计划触发时间戳（仅跨天复用固定 ID 时附加）
      final scheduledEpochMs =
          id < SmartPushService._preScheduledNotificationBaseId
              ? scheduledDate.millisecondsSinceEpoch
              : null;
      String? payload;
      if (isDailyQuoteContent) {
        payload = SmartPushService.buildNotificationPayload(
          contentType: 'dailyQuote',
          notificationId: id,
          scheduledEpochMs: scheduledEpochMs,
        );
      } else if (content?.noteId != null) {
        payload = SmartPushService.buildNotificationPayload(
          noteId: content!.noteId,
          contentType: content.contentType ?? 'dailyQuote',
          routeTarget: 'noteList',
          notificationId: id,
          scheduledEpochMs: scheduledEpochMs,
        );
      } else {
        payload = SmartPushService.buildNotificationPayload(
          contentType: content?.contentType ?? 'pastNote',
          notificationId: id,
          scheduledEpochMs: scheduledEpochMs,
        );
      }

      var usedExactMode = canScheduleExact;
      final notifTitle =
          content?.title ?? (isDailyQuoteContent ? '📖 每日一言' : '💡 回忆时刻');
      final notifBody = content?.body ?? '点击查看今天的灵感';
      try {
        await _notificationsPlugin.zonedSchedule(
          id,
          notifTitle,
          notifBody,
          scheduledDate,
          details,
          androidScheduleMode: scheduleMode,
          payload: payload,
        );
      } on PlatformException catch (e) {
        final codeLower = e.code.toLowerCase();
        final msgLower = (e.message ?? '').toLowerCase();
        final isExactPermError =
            scheduleMode == AndroidScheduleMode.exactAllowWhileIdle &&
                (codeLower.contains('exact_alarm') ||
                    msgLower.contains('exact_alarm') ||
                    msgLower.contains('schedule_exact_alarm'));
        if (!isExactPermError) rethrow;
        usedExactMode = false;
        AppLogger.w('精确闹钟调度在写入时被系统拒绝，回退至 inexact 模式重试', error: e);
        await _notificationsPlugin.zonedSchedule(
          id,
          notifTitle,
          notifBody,
          scheduledDate,
          details,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          payload: payload,
        );
      }

      if (persistSingleTrackedEntry &&
          (isDailyQuoteContent ||
              content?.dailyQuoteData != null ||
              content?.sourceNoteId != null ||
              !isDailyQuote)) {
        await _withScheduleCommitLock(() async {
          final commitSeq = await _nextNotificationCommitSeq();
          final nowMs = _now().millisecondsSinceEpoch;
          final maxRetentionMs =
              SmartPushService._deliveredEntryRetention.inMilliseconds;
          final newEpochMs = scheduledDate.millisecondsSinceEpoch;
          final existing = _loadTrackedPreScheduledEntries().where((e) {
            if (e.id != id) return true;
            return e.epochMs > 0 &&
                e.epochMs <= nowMs &&
                e.epochMs != newEpochMs &&
                nowMs - e.epochMs <= maxRetentionMs;
          }).toList();
          existing.add(
            _PreScheduledEntry(
              id: id,
              epochMs: newEpochMs,
              noteId: content?.sourceNoteId ?? content?.noteId,
              isDailyQuote: isDailyQuote,
              contentType:
                  content?.contentType ?? (isDailyQuote ? 'dailyQuote' : null),
              slotHour: slot.hour,
              slotMinute: slot.minute,
              dailyQuoteData: content?.dailyQuoteData,
              quoteSourceFingerprint:
                  isDailyQuoteContent ? content?.quoteSourceFingerprint : null,
              commitSeq: commitSeq,
            ),
          );
          await _saveTrackedPreScheduledEntries(
            existing,
            expectedCommitSeq: commitSeq,
          );
        });
      }

      AppLogger.i(
        '已设定本地通知: $scheduledDate (ID: $id, 模式: ${usedExactMode ? "精确" : "非精确"})',
      );
      return true;
    } catch (e) {
      AppLogger.e('设定本地通知失败', error: e);
      return false;
    }
  }

  Future<void> _cancelAllSchedules() {
    final bumpFuture = _bumpScheduleEpoch();
    return _enqueueScheduleOperation(
      (_) => _cancelAllSchedulesInternal(),
      prerequisite: bumpFuture,
    );
  }

  Future<void> _cancelAllSchedulesInternal({
    int? expectedSettingsEpoch,
    bool requireDisabledInStorage = false,
  }) {
    return _withScheduleCommitLock(() async {
      await _reloadSharedStorageIfSupported();
      if (expectedSettingsEpoch != null &&
          _readStoredSettingsEpoch() != expectedSettingsEpoch) {
        return;
      }
      if (requireDisabledInStorage && _hasActiveReminderInStoredSettings()) {
        return;
      }
      final commitSeq = await _nextNotificationCommitSeq();
      await _reconcileTrackedPreScheduledNotifications(
        activeIds: const {},
        futureOnly: false,
      );
      await _saveTrackedPreScheduledEntries(
        const [],
        expectedCommitSeq: commitSeq,
      );
      await _notificationsPlugin.cancelAll();
      if (_isAndroid) {
        await _cancelAndroidBackgroundTasks();
      } else {
        await _cancelPeriodicFallbackTask();
      }
    });
  }
}
