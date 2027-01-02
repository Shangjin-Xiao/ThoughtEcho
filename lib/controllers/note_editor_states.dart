import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_quill/flutter_quill.dart' as quill;
import 'package:flutter_quill/quill_delta.dart';

import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/location_service.dart';

/// Explicit hydration lifecycle for fetching the full existing [Quote].
enum NoteEditorHydrationState {
  notRequired,
  loading,
  hydrated,
  failed,
}

/// Explicit document initialization outcome for the rich-text editor.
enum NoteEditorDocumentLoadState {
  loading,
  loaded,
  degradedPlainText,
}

/// Explicit two-stage persistence lifecycle for saving a note.
enum NoteEditorSaveStage {
  idle,
  persisting,
  completing,
}

/// Immutable snapshot of the editor document captured when a save begins.
class NoteEditorDocumentSnapshot {
  const NoteEditorDocumentSnapshot({
    required this.version,
    required this.delta,
    required this.plainText,
  });

  final int version;
  final Delta delta;
  final String plainText;

  List<Map<String, dynamic>> toJson() => delta.toJson();
}

/// Owns the editor document and its draft-related lifecycle.
class NoteEditorState extends ChangeNotifier {
  NoteEditorState({
    required String initialPlainText,
    required this.initialDeltaContent,
    required String draftStorageKey,
    required bool restoredFromDraft,
    bool? hasPersistedDraft,
  })  : _initialPlainText = initialPlainText,
        _draftStorageKey = draftStorageKey,
        _restoredFromDraft = restoredFromDraft,
        _hasPersistedDraft = hasPersistedDraft ?? restoredFromDraft,
        _controller = quill.QuillController.basic() {
    _savedDocumentDelta = _controller.document.toDelta();
    _savedDocumentLength = _getDeltaCharacterLength(_savedDocumentDelta!);
    _baselineWindowDelta = _savedDocumentDelta;
    _subscribeToDocChanges();
  }

  quill.QuillController _controller;
  final ScrollController scrollController = ScrollController();
  final FocusNode focusNode = FocusNode();
  String _initialPlainText;
  final String? initialDeltaContent;
  String _draftStorageKey;
  bool _restoredFromDraft;
  bool _hasPersistedDraft;
  _DraftRevisionFingerprint? _lastPersistedDraftFingerprint;
  NoteEditorDocumentLoadState _documentLoadState =
      NoteEditorDocumentLoadState.loading;
  NoteEditorHydrationState _hydrationState =
      NoteEditorHydrationState.notRequired;
  int _draftAutoSaveSuspensionCount = 0;
  Quote? _fullInitialQuote;
  Future<void>? fullQuoteFetchFuture;
  Timer? _draftSaveTimer;
  VoidCallback? _draftChangeListener;
  bool _disposed = false;
  int _sessionGeneration = 0;
  int _draftSaveSequence = 0;
  final Set<Future<void>> _activeDraftSaveFutures = <Future<void>>{};

  bool _isDirty = false;
  int _documentVersion = 0;
  int _savedDocumentVersion = 0;
  Delta? _savedDocumentDelta;
  int _savedDocumentLength = 0;
  Delta? _baselineWindowDelta;

  static int _getDeltaCharacterLength(Delta delta) {
    int len = 0;
    for (final op in delta.operations) {
      if (op.isInsert) {
        final data = op.data;
        if (data is String) {
          len += data.length;
        } else {
          len += 1;
        }
      }
    }
    return len;
  }

  quill.QuillController get controller => _controller;
  set controller(quill.QuillController value) => replaceController(value);
  String get initialPlainText => _initialPlainText;
  String get draftStorageKey => _draftStorageKey;
  bool get restoredFromDraft => _restoredFromDraft;
  bool get hasPersistedDraft => _hasPersistedDraft;
  bool get hasPendingDraftSave => _draftSaveTimer?.isActive ?? false;
  NoteEditorDocumentLoadState get documentLoadState => _documentLoadState;
  bool get isDocumentInitialized =>
      _documentLoadState != NoteEditorDocumentLoadState.loading;
  bool get draftLoaded => isDocumentInitialized;
  bool get isDraftAutoSaveSuspended => _draftAutoSaveSuspensionCount > 0;
  bool get canAutoSaveDraft =>
      isDocumentInitialized && !isDraftAutoSaveSuspended && !_disposed;
  NoteEditorHydrationState get hydrationState => _hydrationState;
  bool get isLoadingFullQuote =>
      _hydrationState == NoteEditorHydrationState.loading;
  bool get isFullQuoteHydrated =>
      _hydrationState == NoteEditorHydrationState.hydrated;
  bool get richTextLoadFailed =>
      _documentLoadState == NoteEditorDocumentLoadState.degradedPlainText;
  Quote? get fullInitialQuote => _fullInitialQuote;
  set fullInitialQuote(Quote? value) => setFullInitialQuote(value);
  int get sessionGeneration => _sessionGeneration;
  bool get isDisposed => _disposed;
  bool get hasActiveDraftSaves => _activeDraftSaveFutures.isNotEmpty;

  bool get isDirty => _isDirty || _documentVersion != _savedDocumentVersion;

  int get documentVersion => _documentVersion;
  Delta get baselineWindowDelta =>
      _baselineWindowDelta ?? _controller.document.toDelta();

  void updateBaselineWindowDelta([Delta? delta]) {
    _baselineWindowDelta = delta ?? _controller.document.toDelta();
  }

  void markDirty() {
    if (_disposed) return;
    _documentVersion++;
    if (!_isDirty) {
      _isDirty = true;
      notifyListeners();
    }
  }

  NoteEditorDocumentSnapshot captureDocumentSnapshot() {
    final delta = _controller.document.toDelta();
    final plainText = _controller.document.toPlainText().trim();
    return NoteEditorDocumentSnapshot(
      version: _documentVersion,
      delta: delta,
      plainText: plainText,
    );
  }

  void markDraftSaved() {
    if (_disposed) return;
    _restoredFromDraft = false;
    _isDirty = false;
    _savedDocumentVersion = _documentVersion;
    final delta = _controller.document.toDelta();
    _savedDocumentDelta = delta;
    _savedDocumentLength = _getDeltaCharacterLength(delta);
  }

  /// Commits a persisted note snapshot and updates draft identity if needed.
  ///
  /// Only clears `isDirty` if the editor document still matches [snapshot]; if
  /// the user continued typing while persistence was in flight, advances the
  /// saved baseline to [snapshot] while keeping `isDirty` true.
  bool matchesPersistedDraftFingerprint({
    required Object metadataSnapshot,
    int? documentVersion,
    String? draftStorageKey,
  }) {
    final persisted = _lastPersistedDraftFingerprint;
    if (!_hasPersistedDraft || persisted == null) return false;
    return persisted.draftStorageKey == (draftStorageKey ?? _draftStorageKey) &&
        persisted.documentVersion == (documentVersion ?? _documentVersion) &&
        persisted.metadataSnapshot == metadataSnapshot;
  }

  int beginDraftSaveSequence() {
    if (_disposed) return _draftSaveSequence;
    return ++_draftSaveSequence;
  }

  bool isDraftSaveCurrent({
    required int saveSequence,
    required int documentVersion,
    required String draftStorageKey,
    required int expectedSessionGeneration,
  }) {
    if (_disposed) return false;
    if (expectedSessionGeneration != _sessionGeneration) return false;
    if (draftStorageKey != _draftStorageKey) return false;
    if (saveSequence != _draftSaveSequence) return false;
    final persisted = _lastPersistedDraftFingerprint;
    if (_hasPersistedDraft &&
        persisted != null &&
        persisted.draftStorageKey == draftStorageKey &&
        documentVersion < persisted.documentVersion) {
      return false;
    }
    return true;
  }

  void markDraftPersisted({
    required Object metadataSnapshot,
    required int documentVersion,
    String? draftStorageKey,
    int? expectedSessionGeneration,
    int? expectedSaveSequence,
  }) {
    if (_disposed) return;
    final key = draftStorageKey ?? _draftStorageKey;
    if (key != _draftStorageKey) return;
    if (expectedSaveSequence != null &&
        expectedSaveSequence != _draftSaveSequence) {
      return;
    }
    final persisted = _lastPersistedDraftFingerprint;
    if (_hasPersistedDraft &&
        persisted != null &&
        persisted.draftStorageKey == key &&
        documentVersion < persisted.documentVersion) {
      return;
    }
    _hasPersistedDraft = true;
    if (expectedSessionGeneration == null ||
        expectedSessionGeneration == _sessionGeneration) {
      _lastPersistedDraftFingerprint = _DraftRevisionFingerprint(
        draftStorageKey: key,
        documentVersion: documentVersion,
        metadataSnapshot: metadataSnapshot,
      );
    } else {
      _lastPersistedDraftFingerprint = null;
    }
  }

  void markDraftCleared() {
    if (_disposed) return;
    _hasPersistedDraft = false;
    _lastPersistedDraftFingerprint = null;
  }

  void markNotePersisted(
    NoteEditorDocumentSnapshot snapshot, {
    String? savedNoteId,
  }) {
    if (_disposed) return;
    _restoredFromDraft = false;
    _hasPersistedDraft = false;
    _lastPersistedDraftFingerprint = null;
    _initialPlainText = snapshot.plainText;
    if (savedNoteId != null && savedNoteId.isNotEmpty) {
      _draftStorageKey = savedNoteId;
    }
    _savedDocumentDelta = snapshot.delta;
    _savedDocumentLength = _getDeltaCharacterLength(snapshot.delta);

    final matchesSnapshot =
        _controller.document.length == _savedDocumentLength &&
            _controller.document.toDelta() == snapshot.delta;
    if (matchesSnapshot) {
      _isDirty = false;
      _savedDocumentVersion = _documentVersion;
    } else {
      _isDirty = true;
      _savedDocumentVersion = snapshot.version;
    }
  }

  void markClean() {
    if (_disposed) return;
    _isDirty = false;
    _savedDocumentVersion = _documentVersion;
    final delta = _controller.document.toDelta();
    _savedDocumentDelta = delta;
    _savedDocumentLength = _getDeltaCharacterLength(delta);
  }

  StreamSubscription<quill.DocChange>? _docChangeSubscription;

  void _subscribeToDocChanges() {
    _docChangeSubscription = _controller.document.changes.listen(_onDocChanged);
  }

  void _unsubscribeFromDocChanges() {
    _docChangeSubscription?.cancel();
    _docChangeSubscription = null;
  }

  void _onDocChanged(quill.DocChange change) {
    if (_disposed) return;
    _documentVersion++;
    final currentLength = _controller.document.length;

    if (currentLength != _savedDocumentLength) {
      if (!_isDirty) {
        _isDirty = true;
        notifyListeners();
      }
      _draftChangeListener?.call();
      return;
    }

    final currentDelta = _controller.document.toDelta();
    final savedDelta = _savedDocumentDelta;
    if (savedDelta != null && currentDelta == savedDelta) {
      _savedDocumentVersion = _documentVersion;
      if (_isDirty) {
        _isDirty = false;
        notifyListeners();
      }
      _draftChangeListener?.call();
      return;
    }

    if (!_isDirty) {
      _isDirty = true;
      notifyListeners();
    }
    _draftChangeListener?.call();
  }

  void incrementSessionGeneration() {
    if (_disposed) return;
    _sessionGeneration++;
  }

  void registerInFlightDraftSave(Future<void> future) {
    _activeDraftSaveFutures.add(future);
  }

  void unregisterInFlightDraftSave(Future<void> future) {
    _activeDraftSaveFutures.remove(future);
  }

  Future<void> waitForActiveDraftSaves() async {
    while (_activeDraftSaveFutures.isNotEmpty) {
      await Future.wait(_activeDraftSaveFutures.toList(), eagerError: false);
    }
  }

  void replaceController(
    quill.QuillController controller, {
    bool markCleanIfUnchanged = false,
    Delta? newBaselineWindowDelta,
    Delta? savedDocumentDelta,
  }) {
    if (_disposed) {
      controller.dispose();
      return;
    }
    if (identical(_controller, controller)) return;
    final wasDirty = isDirty;
    _unsubscribeFromDocChanges();
    _controller.dispose();
    _controller = controller;
    _subscribeToDocChanges();

    if (savedDocumentDelta != null) {
      _savedDocumentDelta = savedDocumentDelta;
      _savedDocumentLength = _getDeltaCharacterLength(savedDocumentDelta);
      if (_controller.document.length == _savedDocumentLength &&
          _controller.document.toDelta() == savedDocumentDelta) {
        _isDirty = false;
        _savedDocumentVersion = _documentVersion;
      } else {
        _isDirty = true;
      }
    } else {
      if (wasDirty) {
        _isDirty = true;
        _savedDocumentDelta =
            _savedDocumentDelta ?? _controller.document.toDelta();
        _savedDocumentLength = _getDeltaCharacterLength(_savedDocumentDelta!);
      } else if (markCleanIfUnchanged) {
        markClean();
      } else {
        _savedDocumentDelta = _controller.document.toDelta();
        _savedDocumentLength = _getDeltaCharacterLength(_savedDocumentDelta!);
      }
    }
    _baselineWindowDelta =
        newBaselineWindowDelta ?? _controller.document.toDelta();
    notifyListeners();
  }

  void setDraftChangeListener(VoidCallback? listener) {
    if (_disposed) return;
    _draftChangeListener = listener;
  }

  void markDocumentLoaded() {
    if (_disposed ||
        _documentLoadState != NoteEditorDocumentLoadState.loading) {
      return;
    }
    _documentLoadState = NoteEditorDocumentLoadState.loaded;
    notifyListeners();
  }

  void markDocumentLoadDegraded() {
    if (_disposed ||
        _documentLoadState == NoteEditorDocumentLoadState.degradedPlainText) {
      return;
    }
    _documentLoadState = NoteEditorDocumentLoadState.degradedPlainText;
    notifyListeners();
  }

  void suspendDraftAutoSave() {
    if (_disposed) return;
    _draftAutoSaveSuspensionCount++;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = null;
  }

  void resumeDraftAutoSave() {
    if (_disposed) return;
    if (_draftAutoSaveSuspensionCount > 0) {
      _draftAutoSaveSuspensionCount--;
    }
  }

  Future<T> runWithDraftAutoSaveSuspended<T>(
    Future<T> Function() action,
  ) async {
    suspendDraftAutoSave();
    try {
      return await action();
    } finally {
      resumeDraftAutoSave();
    }
  }

  void scheduleDraftSave(Duration delay, Future<void> Function() save) {
    _draftSaveTimer?.cancel();
    if (!canAutoSaveDraft) return;
    _draftSaveTimer = Timer(delay, save);
  }

  void cancelPendingDraftTimer() {
    if (_disposed) return;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = null;
  }

  void cancelDraftSave() {
    if (_disposed) return;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = null;
    _sessionGeneration++;
  }

  void beginFullQuoteHydration() {
    if (_disposed || _hydrationState == NoteEditorHydrationState.loading) {
      return;
    }
    _hydrationState = NoteEditorHydrationState.loading;
    notifyListeners();
  }

  void completeFullQuoteHydration(Quote fullQuote) {
    if (_disposed) return;
    _fullInitialQuote = fullQuote;
    if (_hydrationState == NoteEditorHydrationState.hydrated) {
      return;
    }
    _hydrationState = NoteEditorHydrationState.hydrated;
    notifyListeners();
  }

  void failFullQuoteHydration() {
    if (_disposed) return;
    fullQuoteFetchFuture = null;
    if (_hydrationState == NoteEditorHydrationState.failed) {
      return;
    }
    _hydrationState = NoteEditorHydrationState.failed;
    notifyListeners();
  }

  void setFullInitialQuote(Quote? quote) {
    if (_disposed) return;
    _fullInitialQuote = quote;
  }

  @override
  void dispose() {
    _disposed = true;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = null;
    _draftChangeListener = null;
    _sessionGeneration++;
    _unsubscribeFromDocChanges();
    _controller.dispose();
    scrollController.dispose();
    focusNode.dispose();
    super.dispose();
  }
}

/// Owns source, tag, color, location, weather and AI-analysis state.
class NoteEditorMetadataState extends ChangeNotifier {
  NoteEditorMetadataState({
    Quote? initialQuote,
    String? initialAuthor,
    String? initialWork,
    Iterable<String>? initialTagIds,
  })  : authorController = TextEditingController(
          text: initialQuote?.sourceAuthor ?? initialAuthor ?? '',
        ),
        workController = TextEditingController(
          text: initialQuote?.sourceWork ?? initialWork ?? '',
        ),
        _selectedTagIds = List<String>.from(
          initialQuote?.tagIds ?? initialTagIds ?? const [],
        ),
        _selectedColorHex = initialQuote?.colorHex,
        _location = initialQuote?.location,
        _latitude = initialQuote?.latitude,
        _longitude = initialQuote?.longitude,
        _poiName = initialQuote?.poiName,
        _weather = initialQuote?.weather,
        _temperature = initialQuote?.temperature,
        _currentAiAnalysis = initialQuote?.aiAnalysis,
        _originalLocation = LocationService.isNonDisplayMarker(
          initialQuote?.location,
        )
            ? null
            : initialQuote?.location,
        _originalLatitude = initialQuote?.latitude,
        _originalLongitude = initialQuote?.longitude,
        _originalWeather = initialQuote?.weather,
        _showLocation = initialQuote?.location != null ||
            (initialQuote?.latitude != null && initialQuote?.longitude != null),
        _showWeather = initialQuote?.weather != null,
        _initialSnapshot = NoteEditorMetadataSnapshot.fromQuote(
          initialQuote,
          author: initialQuote?.sourceAuthor ?? initialAuthor ?? '',
          work: initialQuote?.sourceWork ?? initialWork ?? '',
          tagIds: initialQuote?.tagIds ?? initialTagIds ?? const [],
          showLocation: initialQuote?.location != null ||
              (initialQuote?.latitude != null &&
                  initialQuote?.longitude != null),
          showWeather: initialQuote?.weather != null,
        );

  final TextEditingController authorController;
  final TextEditingController workController;
  final TextEditingController tagSearchController = TextEditingController();
  NoteEditorMetadataSnapshot _initialSnapshot;

  List<String> _selectedTagIds;
  String? _selectedColorHex;
  String? _location;
  double? _latitude;
  double? _longitude;
  String? _poiName;
  String? _weather;
  String? _temperature;
  bool _showLocation;
  bool _showWeather;
  String? _originalLocation;
  double? _originalLatitude;
  double? _originalLongitude;
  String? _originalWeather;
  String? _currentAiAnalysis;
  String _tagSearchQuery = '';

  String get author => authorController.text;
  String get work => workController.text;
  UnmodifiableListView<String> get selectedTagIds =>
      UnmodifiableListView(_selectedTagIds);
  String? get selectedColorHex => _selectedColorHex;
  set selectedColorHex(String? value) => setSelectedColorHex(value);
  String? get location => _location;
  set location(String? value) => setLocation(value);
  double? get latitude => _latitude;
  set latitude(double? value) => setLatitude(value);
  double? get longitude => _longitude;
  set longitude(double? value) => setLongitude(value);
  String? get poiName => _poiName;
  set poiName(String? value) => setPoiName(value);
  String? get weather => _weather;
  set weather(String? value) => setWeather(value);
  String? get temperature => _temperature;
  set temperature(String? value) => setTemperature(value);
  bool get showLocation => _showLocation;
  set showLocation(bool value) => setShowLocation(value);
  bool get showWeather => _showWeather;
  set showWeather(bool value) => setShowWeather(value);
  String? get originalLocation => _originalLocation;
  set originalLocation(String? value) => updateOriginalLocation(
        location: value,
        latitude: _originalLatitude,
        longitude: _originalLongitude,
      );
  double? get originalLatitude => _originalLatitude;
  set originalLatitude(double? value) => updateOriginalLocation(
        location: _originalLocation,
        latitude: value,
        longitude: _originalLongitude,
      );
  double? get originalLongitude => _originalLongitude;
  set originalLongitude(double? value) => updateOriginalLocation(
        location: _originalLocation,
        latitude: _originalLatitude,
        longitude: value,
      );
  String? get originalWeather => _originalWeather;
  set originalWeather(String? value) {
    if (_originalWeather == value) return;
    _originalWeather = value;
    notifyListeners();
  }

  String? get currentAiAnalysis => _currentAiAnalysis;
  set currentAiAnalysis(String? value) => setAiAnalysis(value);
  String get tagSearchQuery => _tagSearchQuery;
  set tagSearchQuery(String value) => setTagSearchQuery(value);

  void setAuthor(String value) {
    if (authorController.text == value) return;
    authorController.text = value;
    notifyListeners();
  }

  void setWork(String value) {
    if (workController.text == value) return;
    workController.text = value;
    notifyListeners();
  }

  void setSelectedTagIds(Iterable<String> value) {
    final next = List<String>.from(value);
    if (listEquals(_selectedTagIds, next)) return;
    _selectedTagIds = next;
    notifyListeners();
  }

  void toggleTag(String tagId, {required bool selected}) {
    final next = List<String>.from(_selectedTagIds);
    if (selected) {
      if (!next.contains(tagId)) next.add(tagId);
    } else {
      next.removeWhere((id) => id == tagId);
    }
    setSelectedTagIds(next);
  }

  void removeTag(String tagId) => toggleTag(tagId, selected: false);

  void setSelectedColorHex(String? value) {
    if (_selectedColorHex == value) return;
    _selectedColorHex = value;
    notifyListeners();
  }

  void updateLocation({
    required String? location,
    required double? latitude,
    required double? longitude,
    String? poiName,
    bool? show,
  }) {
    if (_location == location &&
        _latitude == latitude &&
        _longitude == longitude &&
        _poiName == poiName &&
        (show == null || _showLocation == show)) {
      return;
    }
    _location = location;
    _latitude = latitude;
    _longitude = longitude;
    _poiName = poiName;
    if (show != null) _showLocation = show;
    notifyListeners();
  }

  void updateWeather({
    required String? weather,
    required String? temperature,
    bool? show,
  }) {
    if (_weather == weather &&
        _temperature == temperature &&
        (show == null || _showWeather == show)) {
      return;
    }
    _weather = weather;
    _temperature = temperature;
    if (show != null) _showWeather = show;
    notifyListeners();
  }

  void setShowLocation(bool value) {
    if (_showLocation == value) return;
    _showLocation = value;
    notifyListeners();
  }

  void setShowWeather(bool value) {
    if (_showWeather == value) return;
    _showWeather = value;
    notifyListeners();
  }

  void setAiAnalysis(String? value) {
    if (_currentAiAnalysis == value) return;
    _currentAiAnalysis = value;
    notifyListeners();
  }

  void hydrateAiAnalysisIfUnchanged(String? value) {
    if (_currentAiAnalysis != _initialSnapshot.aiAnalysis) return;
    _currentAiAnalysis = value;
    _initialSnapshot = _initialSnapshot.copyWith(aiAnalysis: value);
    notifyListeners();
  }

  void setLocation(String? value) => updateLocation(
        location: value,
        latitude: _latitude,
        longitude: _longitude,
        poiName: _poiName,
      );

  void setLatitude(double? value) => updateLocation(
        location: _location,
        latitude: value,
        longitude: _longitude,
        poiName: _poiName,
      );

  void setLongitude(double? value) => updateLocation(
        location: _location,
        latitude: _latitude,
        longitude: value,
        poiName: _poiName,
      );

  void setPoiName(String? value) => updateLocation(
        location: _location,
        latitude: _latitude,
        longitude: _longitude,
        poiName: value,
      );

  void setWeather(String? value) => updateWeather(
        weather: value,
        temperature: _temperature,
      );

  void setTemperature(String? value) => updateWeather(
        weather: _weather,
        temperature: value,
      );

  void updateOriginalLocation({
    required String? location,
    required double? latitude,
    required double? longitude,
  }) {
    _originalLocation = location;
    _originalLatitude = latitude;
    _originalLongitude = longitude;
    notifyListeners();
  }

  void setTagSearchQuery(String value) {
    if (_tagSearchQuery == value) return;
    _tagSearchQuery = value;
    notifyListeners();
  }

  NoteEditorMetadataSnapshot _buildCurrentSnapshot() {
    return NoteEditorMetadataSnapshot.fromValues(
      author: author,
      work: work,
      tagIds: _selectedTagIds,
      colorHex: _selectedColorHex,
      location: _location,
      latitude: _latitude,
      longitude: _longitude,
      poiName: _poiName,
      weather: _weather,
      temperature: _temperature,
      aiAnalysis: _currentAiAnalysis,
      showLocation: _showLocation,
      showWeather: _showWeather,
    );
  }

  NoteEditorMetadataSnapshot captureSnapshot() => _buildCurrentSnapshot();

  Object captureSnapshotToken() => captureSnapshot();

  void commitSnapshotToken(Object token) {
    if (token is NoteEditorMetadataSnapshot) {
      _initialSnapshot = token;
    }
  }

  /// Establishes the clean baseline after page-level defaults are applied.
  void captureInitialSnapshot() {
    _initialSnapshot = _buildCurrentSnapshot();
  }

  bool hasChangesForSnapshot(
    NoteEditorMetadataSnapshot snapshot, {
    required bool isExistingNote,
  }) {
    return snapshot.differsFrom(
      _initialSnapshot,
      compareLocationAndWeather: isExistingNote,
    );
  }

  bool hasChanges({required bool isExistingNote}) {
    return hasChangesForSnapshot(
      _buildCurrentSnapshot(),
      isExistingNote: isExistingNote,
    );
  }

  @override
  void dispose() {
    authorController.dispose();
    workController.dispose();
    tagSearchController.dispose();
    super.dispose();
  }
}

/// Owns session media tracking and save-progress state.
class NoteEditorMediaState extends ChangeNotifier {
  static const Duration defaultCompletionDisplayDuration = Duration(
    milliseconds: 320,
  );

  final Set<String> _sessionImportedMedia = <String>{};
  bool _didSaveSuccessfully = false;
  NoteEditorSaveStage _saveStage = NoteEditorSaveStage.idle;
  int _saveGeneration = 0;
  Timer? _completionResetTimer;
  bool _disposed = false;
  double _saveProgress = 0;
  String? _saveStatus;

  Set<String> get unsavedImportedMedia =>
      Set<String>.unmodifiable(_sessionImportedMedia);
  Set<String> get sessionImportedMedia =>
      Set<String>.unmodifiable(_sessionImportedMedia);
  bool get didSaveSuccessfully => _didSaveSuccessfully;
  NoteEditorSaveStage get saveStage => _saveStage;
  int get saveGeneration => _saveGeneration;
  bool get isDisposed => _disposed;
  bool get isSaving => _saveStage != NoteEditorSaveStage.idle;
  bool get isPersisting => _saveStage == NoteEditorSaveStage.persisting;
  bool get isCompletingSave => _saveStage == NoteEditorSaveStage.completing;
  double get saveProgress => _saveProgress;
  set saveProgress(double value) => updateSaveProgress(value);
  String? get saveStatus => _saveStatus;
  set saveStatus(String? value) => setSaveStatus(value);

  void _cancelCompletionResetTimer() {
    _completionResetTimer?.cancel();
    _completionResetTimer = null;
  }

  void recordImportedMedia(String path) {
    if (_disposed) return;
    if (_sessionImportedMedia.add(path)) notifyListeners();
  }

  int beginSave({String? status}) {
    if (_disposed) return _saveGeneration;
    _cancelCompletionResetTimer();
    _saveGeneration++;
    _saveStage = NoteEditorSaveStage.persisting;
    _saveProgress = 0;
    _saveStatus = status;
    notifyListeners();
    return _saveGeneration;
  }

  void completeSave({
    String? status,
    Duration resetDelay = defaultCompletionDisplayDuration,
    int? expectedGeneration,
  }) {
    if (_disposed) return;
    if (expectedGeneration != null && expectedGeneration != _saveGeneration) {
      return;
    }
    _cancelCompletionResetTimer();
    final generation = _saveGeneration;
    _saveStage = NoteEditorSaveStage.completing;
    _saveProgress = 1.0;
    if (status != null) _saveStatus = status;
    notifyListeners();

    _completionResetTimer = Timer(resetDelay, () {
      _completionResetTimer = null;
      if (_disposed || _saveGeneration != generation) return;
      if (_saveStage != NoteEditorSaveStage.completing) return;
      _saveStage = NoteEditorSaveStage.idle;
      notifyListeners();
    });
  }

  void setSaveStatus(String? value) {
    if (_disposed || _saveStatus == value) return;
    _saveStatus = value;
    notifyListeners();
  }

  void updateSaveProgress(
    double progress, {
    String? status,
    int? expectedGeneration,
  }) {
    if (_disposed) return;
    if (expectedGeneration != null && expectedGeneration != _saveGeneration) {
      return;
    }
    _saveProgress = progress.clamp(0, 1).toDouble();
    if (status != null) _saveStatus = status;
    notifyListeners();
  }

  void resetSaveAfterFailure({int? expectedGeneration}) {
    if (_disposed) return;
    if (expectedGeneration != null && expectedGeneration != _saveGeneration) {
      return;
    }
    _cancelCompletionResetTimer();
    _saveStage = NoteEditorSaveStage.idle;
    _saveProgress = 0;
    notifyListeners();
  }

  void finishSave({int? expectedGeneration}) {
    if (_disposed) return;
    if (expectedGeneration != null && expectedGeneration != _saveGeneration) {
      return;
    }
    _cancelCompletionResetTimer();
    _saveStage = NoteEditorSaveStage.idle;
    _saveProgress = 1;
    notifyListeners();
  }

  void markSavedSuccessfully([Iterable<String>? savedMediaPaths]) {
    if (_disposed) return;
    _didSaveSuccessfully = true;
    if (savedMediaPaths == null) {
      _sessionImportedMedia.clear();
    } else {
      final pathsToRemove = savedMediaPaths.toList(growable: false);
      _sessionImportedMedia.removeAll(pathsToRemove);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelCompletionResetTimer();
    _saveGeneration++;
    super.dispose();
  }
}

/// Immutable snapshot of editor metadata used for dirty checks, draft
/// fingerprints, and draft payload serialization.
class NoteEditorMetadataSnapshot {
  const NoteEditorMetadataSnapshot({
    required this.author,
    required this.work,
    required this.tagIds,
    required Set<String> tagIdSet,
    required this.colorHex,
    required this.location,
    required this.latitude,
    required this.longitude,
    required this.poiName,
    required this.weather,
    required this.temperature,
    required this.aiAnalysis,
  }) : _tagIdSet = tagIdSet;

  factory NoteEditorMetadataSnapshot.fromValues({
    required String author,
    required String work,
    required Iterable<String> tagIds,
    required String? colorHex,
    required String? location,
    required double? latitude,
    required double? longitude,
    required String? poiName,
    required String? weather,
    required String? temperature,
    required String? aiAnalysis,
    required bool showLocation,
    required bool showWeather,
  }) {
    final frozenTagIds = List<String>.unmodifiable(tagIds);
    return NoteEditorMetadataSnapshot(
      author: author,
      work: work,
      tagIds: frozenTagIds,
      tagIdSet: Set<String>.unmodifiable(frozenTagIds),
      colorHex: colorHex,
      location: showLocation ? location : null,
      latitude: showLocation ? latitude : null,
      longitude: showLocation ? longitude : null,
      poiName: showLocation ? poiName : null,
      weather: showWeather ? weather : null,
      temperature: showWeather ? temperature : null,
      aiAnalysis: aiAnalysis,
    );
  }

  factory NoteEditorMetadataSnapshot.fromQuote(
    Quote? quote, {
    required String author,
    required String work,
    required Iterable<String> tagIds,
    required bool showLocation,
    required bool showWeather,
  }) {
    return NoteEditorMetadataSnapshot.fromValues(
      author: author,
      work: work,
      tagIds: tagIds,
      colorHex: quote?.colorHex,
      location: quote?.location,
      latitude: quote?.latitude,
      longitude: quote?.longitude,
      poiName: quote?.poiName,
      weather: quote?.weather,
      temperature: quote?.temperature,
      aiAnalysis: quote?.aiAnalysis,
      showLocation: showLocation,
      showWeather: showWeather,
    );
  }

  final String author;
  final String work;
  final List<String> tagIds;
  final Set<String> _tagIdSet;
  final String? colorHex;
  final String? location;
  final double? latitude;
  final double? longitude;
  final String? poiName;
  final String? weather;
  final String? temperature;
  final String? aiAnalysis;

  NoteEditorMetadataSnapshot copyWith({String? aiAnalysis}) {
    return NoteEditorMetadataSnapshot(
      author: author,
      work: work,
      tagIds: tagIds,
      tagIdSet: _tagIdSet,
      colorHex: colorHex,
      location: location,
      latitude: latitude,
      longitude: longitude,
      poiName: poiName,
      weather: weather,
      temperature: temperature,
      aiAnalysis: aiAnalysis,
    );
  }

  Map<String, dynamic> toDraftMetadataFields() {
    return {
      'author': author,
      'work': work,
      'tagIds': tagIds,
      'colorHex': colorHex,
      'location': location,
      'poiName': poiName,
      'latitude': latitude,
      'longitude': longitude,
      'weather': weather,
      'temperature': temperature,
      'aiAnalysis': aiAnalysis,
    };
  }

  bool differsFrom(
    NoteEditorMetadataSnapshot other, {
    required bool compareLocationAndWeather,
  }) {
    if (author != other.author ||
        work != other.work ||
        !setEquals(_tagIdSet, other._tagIdSet) ||
        colorHex != other.colorHex ||
        aiAnalysis != other.aiAnalysis) {
      return true;
    }
    if (!compareLocationAndWeather) return false;
    return location != other.location ||
        latitude != other.latitude ||
        longitude != other.longitude ||
        poiName != other.poiName ||
        weather != other.weather ||
        temperature != other.temperature;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NoteEditorMetadataSnapshot &&
        !differsFrom(other, compareLocationAndWeather: true);
  }

  @override
  int get hashCode => Object.hash(
        author,
        work,
        Object.hashAllUnordered(_tagIdSet),
        colorHex,
        location,
        latitude,
        longitude,
        poiName,
        weather,
        temperature,
        aiAnalysis,
      );
}

class _DraftRevisionFingerprint {
  const _DraftRevisionFingerprint({
    required this.draftStorageKey,
    required this.documentVersion,
    required this.metadataSnapshot,
  });

  final String draftStorageKey;
  final int documentVersion;
  final Object metadataSnapshot;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is _DraftRevisionFingerprint &&
        other.draftStorageKey == draftStorageKey &&
        other.documentVersion == documentVersion &&
        other.metadataSnapshot == metadataSnapshot;
  }

  @override
  int get hashCode => Object.hash(
        draftStorageKey,
        documentVersion,
        metadataSnapshot,
      );
}

/// Appends window input typed by the user during asynchronous document loading
/// to the end of [loadedDoc].
///
/// **Boundary and Limitations (`仅追加窗口期新增插入`)**:
/// - This is an append-only window input insertion strategy.
/// - Any text/embed deletions or formatting changes performed during the window load period
///   are not reflected in [loadedDoc].
/// - All inserted text and embeds from the window period are appended to the end of [loadedDoc].
quill.Document appendWindowInput({
  required quill.Document loadedDoc,
  required Delta baselineWindowDelta,
  required Delta currentWindowDelta,
  String? ignorePlaceholder,
}) {
  final windowDiff = baselineWindowDelta.diff(currentWindowDelta);
  if (windowDiff.isEmpty) {
    return loadedDoc;
  }

  final insertOps = <Operation>[];
  for (final op in windowDiff.operations) {
    if (op.isInsert) {
      final data = op.data;
      if (data is String) {
        var cleaned = data;
        if (ignorePlaceholder != null && ignorePlaceholder.isNotEmpty) {
          cleaned = cleaned.replaceAll(ignorePlaceholder, '');
        }
        if (cleaned.isNotEmpty) {
          insertOps.add(Operation.insert(cleaned, op.attributes));
        }
      } else {
        insertOps.add(op);
      }
    }
  }

  if (insertOps.isEmpty) {
    return loadedDoc;
  }

  if (loadedDoc.length <= 1) {
    return quill.Document.fromDelta(currentWindowDelta);
  }

  // Strip trailing newline from insertOps if loadedDoc already ends with newline
  final lastOp = insertOps.last;
  if (lastOp.isInsert && lastOp.data is String) {
    final str = lastOp.data as String;
    if (str.endsWith('\n') && str.length > 1) {
      insertOps[insertOps.length - 1] = Operation.insert(
        str.substring(0, str.length - 1),
        lastOp.attributes,
      );
    } else if (str == '\n' && insertOps.length > 1) {
      insertOps.removeLast();
    }
  }

  final loadedDelta = loadedDoc.toDelta();
  final insertOffset = loadedDoc.length > 0 ? loadedDoc.length - 1 : 0;

  final changeDelta = Delta();
  if (insertOffset > 0) {
    changeDelta.retain(insertOffset);
  }

  for (final op in insertOps) {
    changeDelta.push(op);
  }

  final mergedDelta = loadedDelta.compose(changeDelta);
  return quill.Document.fromDelta(mergedDelta);
}
