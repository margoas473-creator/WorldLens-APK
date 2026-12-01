import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'commands.dart';
import 'models.dart';
import 'api.dart';
import 'strings.dart';

class AppStore extends ChangeNotifier {
  AppStore({WorldApi Function(AppSettings)? apiFactory})
    : _apiFactory = apiFactory ?? ((value) => WorldApi(value));
  final WorldApi Function(AppSettings) _apiFactory;
  int _generation = 0, _historyGeneration = 0, _selectionGeneration = 0;
  final Set<String> _mutating = {};
  bool _current(int ticket) => _alive && ticket == _generation;
  AppSettings settings = const AppSettings();
  final CaptureGate gate = CaptureGate();
  WorldApi? _api;
  String? _session;
  bool consented = false;
  bool streaming = false;
  bool _pollingMemory = false;
  String? get sessionId => _session;
  Future<void> grantSession({
    bool shareWithAdmin = false,
    String? azureReadingConsent,
    bool? cloudVoiceConsent,
  }) async {
    if (settings.demo || !connected) {
      throw ApiException('Connect the backend first.');
    }
    final ticket = _generation;
    final client = api;
    final identifier = await client.session();
    if (!_current(ticket)) {
      await client.revokeSession(identifier);
      return;
    }
    _session = identifier;
    await client.consent(
      identifier,
      true,
      capabilities['cloud_processing'] == true || azureReadingConsent != null,
      shareWithAdmin: shareWithAdmin,
      version: azureReadingConsent ?? '2026-10-v1',
    );
    if (!_current(ticket)) {
      await client.revokeSession(identifier);
      return;
    }
    if (cloudVoiceConsent != null) {
      await _applyCloudVoiceChoice(cloudVoiceConsent);
      if (!_current(ticket)) {
        await client.revokeSession(identifier);
        return;
      }
    }
    _sessionCloudVoiceAllowed = cloudVoiceConsent != false;
    consented = true;
    latest = selected = null;
    answer = null;
    questions = [];
    _notify();
  }

  Future<void> stopSession() async {
    streaming = false;
    if (_session != null && consented) await api.stopSession(_session!);
    _notify();
  }

  void clearPrivateMemory() {
    ++_generation;
    ++_selectionGeneration;
    ++_historyGeneration;
    gate.reset();
    consented = false;
    streaming = false;
    asking = false;
    latest = selected = null;
    answer = null;
    history = [];
    signs.clear();
    questions = [];
    _notify();
  }

  Future<void> revokeSession() async {
    final identifier = _session;
    clearPrivateMemory();
    if (identifier == null) return;
    try {
      final result = await api.revokeSession(identifier);
      if ((result['files_pending_cleanup'] as int? ?? 0) > 0) {
        throw ApiException(
          'Permission revoked. Some files await deletion; retry this action.',
        );
      }
      notice = 'Session frames and answers deleted.';
    } catch (e) {
      error = 'Camera stopped. Deletion is not confirmed: ${friendly(e)}';
    }
    _notify();
  }

  void useRecentMemory() {
    selected = null;
    answer = null;
    _notify();
  }

  Future<void> pollMemory() async {
    if (!consented || _session == null || _pollingMemory) return;
    _pollingMemory = true;
    final ticket = _generation, session = _session!;
    bool current() => _current(ticket) && session == _session && consented;
    try {
      final status = await api.sessionInfo(session);
      if (!current()) return;
      if (status['consent'] != 'allowed') {
        clearPrivateMemory();
        return;
      }
      streaming = status['streaming'] == true;
      final items = await api.recent(session);
      if (!current()) return;
      final completed = items.where((a) => a.status == 'completed');
      if (completed.isNotEmpty && completed.first.id != latest?.id) {
        final item = completed.first;
        item.image = await api.image(item.id);
        if (!current()) return;
        latest = item;
        phase = 'Result ready';
      } else if (completed.isEmpty) {
        latest = null;
      }
      if (selected != null &&
          (selected!.json['session_id'] == null ||
              selected!.json['session_id'] == _session) &&
          !items.any((a) => a.id == selected!.id)) {
        selected = null;
        answer = null;
      }
      notice = status['message'] as String?;
    } catch (e) {
      if (current()) error = friendly(e);
    } finally {
      _pollingMemory = false;
      _notify();
    }
  }

  int _sequence = 0;
  bool _alive = true;
  bool connecting = false, asking = false, historyLoading = false;
  bool volumeTalkEnabled = false;
  bool tapPreviewToAsk = false;
  bool? _googleVoicePreference, _azureSpeechPreference;
  bool _sessionCloudVoiceAllowed = true;

  bool get googleVoiceEnabled => _googleVoicePreference == true;
  bool get azureSpeechEnabled => _azureSpeechPreference == true;

  bool get offerAzureSpeech =>
      _azureSpeechPreference != false &&
      capabilities['azure_speech_available'] == true;
  bool get offerGoogleVoice =>
      _googleVoicePreference != false && capabilities['chirp_voice'] == true;

  Future<void> _applyCloudVoiceChoice(bool accepted) async {
    if (_azureSpeechPreference == null && offerAzureSpeech) {
      await setAzureSpeechEnabled(accepted);
    }
    if (_googleVoicePreference == null && offerGoogleVoice) {
      await setGoogleVoiceEnabled(accepted);
    }
  }

  bool get useAzureSpeech =>
      _sessionCloudVoiceAllowed &&
      azureSpeechEnabled &&
      capabilities['azure_speech_available'] == true;

  Future<void> setAzureSpeechEnabled(bool enabled) async {
    if (enabled && capabilities['azure_speech_available'] != true) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('azure_speech_enabled', enabled);
    if (!_alive) return;
    _azureSpeechPreference = enabled;
    _notify();
  }

  String voiceQuestionLanguage = 'auto';
  String? _recentVoiceLanguage;
  List<String> get voiceQuestionChoices => [
    if (capabilities['voice_language_detection'] == true) 'auto',
    ...voiceQuestionLanguages,
  ];

  List<String> get voiceQuestionLanguages => [
    'en',
    'fr',
    if (capabilities['voice_question_languages'] case final List languages
        when languages.contains('ar'))
      'ar',
  ];

  bool get detectVoiceQuestionLanguage =>
      voiceQuestionLanguage == 'auto' &&
      capabilities['voice_language_detection'] == true;

  String get voiceQuestionFallback {
    if (voiceQuestionLanguages.contains(voiceQuestionLanguage)) {
      return voiceQuestionLanguage;
    }
    final recent = _recentVoiceLanguage;
    if (detectVoiceQuestionLanguage &&
        voiceQuestionLanguages.contains(recent)) {
      return recent!;
    }
    return settings.language;
  }

  String get objectSearchVoiceLanguage {
    if (voiceQuestionLanguages.contains(voiceQuestionLanguage)) {
      return voiceQuestionLanguage;
    }
    // A single object name gives the recognizer little evidence for language detection.
    return voiceQuestionLanguages.contains(settings.language) ? settings.language : 'en';
  }

  void rememberVoiceQuestionLanguage(String language) {
    if (detectVoiceQuestionLanguage &&
        voiceQuestionLanguages.contains(language)) {
      _recentVoiceLanguage = language;
    }
  }

  Future<void> setVoiceQuestionLanguage(String language) async {
    if (language != 'auto' && !voiceQuestionLanguages.contains(language)) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('voice_question_language', language);
    if (!_alive) return;
    voiceQuestionLanguage = language;
    _notify();
  }

  bool get useGoogleVoice =>
      _sessionCloudVoiceAllowed &&
      googleVoiceEnabled &&
      capabilities['chirp_voice'] == true;

  Future<void> setGoogleVoiceEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('google_hd_voice', enabled);
    if (!_alive) return;
    _googleVoicePreference = enabled;
    _notify();
  }

  bool connectionIssue = false, _checkingConnection = false;
  String? notice;
  DateTime? lastContactAt;
  Words get words => Words(settings.language);
  String phase = 'Ready';
  String? error;
  Analysis? latest, selected;
  Answer? answer;
  Json capabilities = {};
  List<Analysis> history = [];
  final List<SignReading> signs = [];
  List<Answer> questions = [];
  bool signingIn = false;
  bool get cloudAccount => !settings.demo && settings.baseUrl == worldLensUrl;
  bool get busy => gate.busy;
  bool get connected => _session != null;
  bool get voiceInput =>
      connected && consented && capabilities['voice_input'] == true;
  bool get voiceOutput => connected && capabilities['voice_output'] == true;
  WorldApi get api =>
      _api ?? (throw ApiException('Connect your backend in Settings first.'));
  void _notify() {
    if (_alive) notifyListeners();
  }

  Future<bool> signupAvailable() async {
    final client = _apiFactory(
      settings.copyWith(baseUrl: worldLensUrl, token: ''),
    );
    try {
      return await client.signupAvailable();
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  Future<bool> register(String username, String password) async {
    if (signingIn || connecting) return false;
    final client = _apiFactory(
      settings.copyWith(baseUrl: worldLensUrl, token: ''),
    );
    signingIn = true;
    error = null;
    _notify();
    try {
      await client.register(username.trim(), password);
      return true;
    } catch (e) {
      error = friendly(e);
      return false;
    } finally {
      client.close();
      signingIn = false;
      _notify();
    }
  }

  Future<void> signIn(String username, String password) async {
    if (signingIn || connecting) return;
    signingIn = true;
    error = null;
    _notify();
    final client = _apiFactory(
      settings.copyWith(baseUrl: worldLensUrl, token: ''),
    );
    try {
      final token = await client.signIn(username.trim(), password);
      if (!_alive) return;
      await configure(
        settings.copyWith(demo: false, baseUrl: worldLensUrl, token: token),
      );
    } catch (e) {
      error = friendly(e);
    } finally {
      client.close();
      signingIn = false;
      _notify();
    }
  }

  Future<void> signOut() async {
    if (!cloudAccount || busy || asking || connecting || streaming) return;
    try {
      await api.signOut();
    } on ApiException catch (e) {
      if (e.status != 401) rethrow;
    }
    await configure(settings.copyWith(demo: true, baseUrl: '', token: ''));
  }

  Future<void> updateVoicePreferences({
    String? language,
    bool? autoSpeak,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (language != null) await prefs.setString('language', language);
    if (autoSpeak != null) await prefs.setBool('auto_speak', autoSpeak);
    final updated = settings.copyWith(language: language, autoSpeak: autoSpeak);
    settings = updated;
    _api?.updateSettings(updated);
    _notify();
  }

  Future<void> setVolumeTalkEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('live_volume_talk', enabled);
    if (!_alive) return;
    volumeTalkEnabled = enabled;
    _notify();
  }

  Future<void> setTapPreviewToAsk(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('live_tap_preview_to_ask', enabled);
    if (!_alive) return;
    tapPreviewToAsk = enabled;
    _notify();
  }

  void rememberSign(SignReading sign) {
    signs.insert(0, sign);
    if (signs.length > 50) signs.removeLast();
    _notify();
  }

  void expireMemory() {
    final before = signs.length;
    final now = DateTime.now();
    signs.removeWhere((sign) => !sign.expiresAt.isAfter(now));
    final source = selected;
    final expires = DateTime.tryParse(
      source?.json['expires_at']?.toString() ?? '',
    );
    if (expires != null && !expires.isAfter(now)) {
      ++_selectionGeneration;
      selected = null;
      answer = null;
      _notify();
    } else if (before != signs.length) {
      _notify();
    }
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    volumeTalkEnabled = prefs.getBool('live_volume_talk') ?? false;
    tapPreviewToAsk = prefs.getBool('live_tap_preview_to_ask') ?? false;
    _googleVoicePreference = prefs.getBool('google_hd_voice');
    _azureSpeechPreference = prefs.getBool('azure_speech_enabled');
    voiceQuestionLanguage =
        prefs.getString('voice_question_language') ?? 'auto';
    String token = '';
    try {
      token = await const FlutterSecureStorage().read(key: 'app_token') ?? '';
    } catch (_) {
      error = 'The stored token could not be read. Enter it again in Settings.';
    }
    final interval = prefs.getInt('interval') ?? 60;
    settings = AppSettings(
      demo: prefs.getBool('demo') ?? true,
      baseUrl: prefs.getString('base_url') ?? '',
      token: token,
      intervalSeconds: [30, 60, 120].contains(interval) ? interval : 60,
      autoSpeak: prefs.getBool('auto_speak') ?? true,
      language: ['en', 'fr'].contains(prefs.getString('language'))
          ? prefs.getString('language')!
          : 'en',
      briefSpeech: prefs.getBool('brief_speech') ?? true,
      vibrate: prefs.getBool('vibrate') ?? false,
      alertCooldownSeconds:
          [30, 60, 120].contains(prefs.getInt('alert_cooldown'))
          ? prefs.getInt('alert_cooldown')!
          : 120,
      trafficSignals: prefs.getBool('traffic_signals') ?? false,
    );
    _notify();
  }

  Future<void> configure(AppSettings value) async {
    if (busy || asking || connecting || streaming) {
      throw ApiException('Wait for the current request to finish.');
    }
    final prefs = await SharedPreferences.getInstance();
    await const FlutterSecureStorage().write(
      key: 'app_token',
      value: value.token,
    );
    await prefs.setBool('demo', value.demo);
    await prefs.setString('base_url', value.baseUrl);
    await prefs.setInt('interval', value.intervalSeconds);
    await prefs.setBool('auto_speak', value.autoSpeak);
    await prefs.setString('language', value.language);
    await prefs.setBool('brief_speech', value.briefSpeech);
    await prefs.setBool('vibrate', value.vibrate);
    await prefs.setInt('alert_cooldown', value.alertCooldownSeconds);
    await prefs.setBool('traffic_signals', value.trafficSignals);
    ++_generation;
    _api?.close();
    _api = null;
    _session = null;
    consented = false;
    streaming = false;
    historyLoading = false;
    ++_historyGeneration;
    ++_selectionGeneration;
    gate.reset();
    latest = selected = null;
    answer = null;
    history = [];
    signs.clear();
    questions = [];
    capabilities = {};
    connectionIssue = false;
    notice = null;
    settings = value;
    error = null;
    _notify();
    if (!value.demo) await connect();
  }

  Future<void> connect() async {
    if (settings.demo || connecting || busy || asking) return;
    if (settings.baseUrl.isEmpty || settings.token.isEmpty) {
      error = 'Enter your backend URL and app token in Settings.';
      _notify();
      return;
    }
    final ticket = ++_generation;
    connecting = true;
    _session = null;
    consented = false;
    streaming = false;
    historyLoading = false;
    error = null;
    _notify();
    try {
      _api?.close();
      final client = _apiFactory(settings);
      _api = client;
      final status = await client.status();
      if (!_current(ticket)) return;
      if ((status['schema_version'] as int? ?? 0) < 4) {
        throw ApiException(
          'Update the backend to v0.4 and run scripts/init_db.py.',
        );
      }
      final session = await client.session();
      if (!_current(ticket)) return;
      capabilities = status;
      _session = session;
      lastContactAt = DateTime.now();
      connectionIssue = false;
    } catch (e) {
      if (_current(ticket)) {
        _session = null;
        consented = false;
        streaming = false;
        capabilities = {};
        error = friendly(e);
      }
    } finally {
      if (_current(ticket)) {
        connecting = false;
        _notify();
      }
    }
  }

  void loadExample() {
    latest = selected = Analysis.example();
    answer = null;
    error = null;
    _notify();
  }

  Future<void> analyze(
    Future<Uint8List> Function() capture, {
    ScanRequest scan = const ScanRequest(),
  }) async {
    if (settings.demo || !connected || !consented) {
      error = 'Connect your backend to analyze the camera. Demo mode only displays examples.';
      _notify();
      return;
    }
    final ticket = gate.begin();
    if (ticket == null) return;
    error = null;
    phase = 'Capturing';
    _notify();
    try {
      if (scan.mode == ScanMode.find &&
          (scan.target.trim().isEmpty || scan.target.trim().length > 80)) {
        throw ApiException(words.get('targetRequired'));
      }
      final capturedAt = DateTime.now();
      final bytes = await capture();
      if (!gate.isCurrent(ticket)) return;
      phase = 'Uploading';
      _notify();
      var job = await api.upload(
        bytes,
        sessionId: _session!,
        requestId: const Uuid().v4(),
        sequence: ++_sequence,
        capturedAt: capturedAt,
        scan: scan,
      );
      final completed = await api.waitForAnalysis(
        job,
        active: () => gate.isCurrent(ticket),
        onProgress: (value) {
          phase = value;
          _notify();
        },
      );
      if (completed == null) return;
      job = completed;
      if (!gate.isCurrent(ticket)) return;
      try {
        job.image = await api.image(job.id);
      } catch (_) {
        job.image = null; // Never show a raw fallback after privacy processing.
      }
      if (!gate.isCurrent(ticket)) return;
      latest = selected = job;
      answer = null;
      phase = 'Result ready';
      lastContactAt = DateTime.now();
      connectionIssue = false;
      notice = words.get('resultReady');
    } catch (e) {
      if (gate.isCurrent(ticket)) error = friendly(e);
    } finally {
      gate.finish(ticket);
      _notify();
    }
  }

  void announce(String key) {
    notice = words.get(key);
    _notify();
  }

  void announceText(String value) {
    notice = value;
    _notify();
  }

  Future<void> checkConnection() async {
    if (!connected || settings.demo || connecting || _checkingConnection) {
      return;
    }
    _checkingConnection = true;
    final ticket = _generation;
    try {
      await api.status();
      await pollMemory();
      if (!_current(ticket)) return;
      if (connectionIssue) notice = words.get('restored');
      connectionIssue = false;
      lastContactAt = DateTime.now();
    } catch (e) {
      if (!_current(ticket)) return;
      if (cloudAccount && e is ApiException && e.status == 401) {
        clearPrivateMemory();
        _session = null;
        error = 'Your session expired. Sign in again.';
        _notify();
        return;
      }
      if (!connectionIssue) notice = words.get('connectionLost');
      connectionIssue = true;
    } finally {
      _checkingConnection = false;
      if (_current(ticket)) _notify();
    }
  }

  Future<void> toggleSaved(Analysis item) async {
    if (item.isExample || !_mutating.add(item.id)) return;
    final ticket = _generation;
    final client = api;
    try {
      final updated = await client.save(item.id, !item.saved);
      if (!_current(ticket)) return;
      updated.image = item.image;
      if (latest?.id == item.id) latest = updated;
      if (selected?.id == item.id) selected = updated;
      await loadHistory();
    } catch (e) {
      if (_current(ticket)) error = friendly(e);
    } finally {
      _mutating.remove(item.id);
      _notify();
    }
  }

  Future<void> loadHistory([String query = '']) async {
    if (!connected) return;
    final ticket = _generation, search = ++_historyGeneration;
    final client = api;
    historyLoading = true;
    error = null;
    _notify();
    try {
      final items = cloudAccount
          ? await client.recentHistory(query)
          : await client.history(query);
      if (_current(ticket) && search == _historyGeneration) history = items;
      if (cloudAccount && consented && _session != null) {
        final answers = await client.questions(_session!);
        if (_current(ticket) && search == _historyGeneration) {
          questions = answers;
        }
      }
    } catch (e) {
      if (_current(ticket) && search == _historyGeneration) error = friendly(e);
    } finally {
      if (_current(ticket) && search == _historyGeneration) {
        historyLoading = false;
        _notify();
      }
    }
  }

  Future<void> select(Analysis item) async {
    final ticket = _generation, selection = ++_selectionGeneration;
    selected = item;
    answer = null;
    error = null;
    _notify();
    if (item.image == null && !item.isExample) {
      try {
        final bytes = await api.image(item.id);
        if (_current(ticket) && selection == _selectionGeneration) {
          item.image = bytes;
        }
      } catch (e) {
        if (_current(ticket) && selection == _selectionGeneration) {
          error = friendly(e);
        }
      }
      _notify();
    }
  }

  Future<bool> delete(Analysis item) async {
    if (!_mutating.add(item.id)) return false;
    final ticket = _generation;
    final client = api;
    try {
      await client.delete(item.id);
      if (!_current(ticket)) return false;
      if (selected?.id == item.id) {
        selected = null;
        answer = null;
      }
      if (latest?.id == item.id) latest = null;
      await loadHistory();
      _notify();
      return true;
    } catch (e) {
      if (_current(ticket)) error = friendly(e);
      _notify();
      return false;
    } finally {
      _mutating.remove(item.id);
    }
  }

  Future<void> ask(String question, {String? language, String sourceScope = 'auto'}) async {
    final source = selected;
    if ((source == null && !consented) || question.trim().isEmpty || asking) {
      return;
    }
    final ticket = _generation;
    asking = true;
    answer = null;
    error = null;
    _notify();
    try {
      if (source?.isExample == true) {
        answer = Answer({
          'id': 'demo',
          'analysis_id': source!.id,
          'question': question,
          'answer': 'Example only: the illustrated sign says “Staff only”. No AI inspected your surroundings. Connect a backend for answers about a captured image.',
        });
      } else {
        final text = question.trim();
        // The server records the original question, answer and source. Do not
        // substitute an unsaved client-only summary of the selected image.
        final value = source != null
            ? await api.ask(source.id, text, language: language)
            : capabilities['question_source_scope'] == true
            ? await api.askSession(_session!, text,
                language: language, sourceScope: sourceScope)
            : sourceScope == 'live' ||
                  (sourceScope == 'auto' && streaming &&
                   capabilities['live_voice_commands'] == true &&
                   !VoiceCommand.refersToMemory(text))
            ? await api.askCurrentScene(_session!, text, language: language)
            : await api.askMemory(_session!, text, language: language);
        if (_current(ticket) && selected?.id == source?.id) answer = value;
      }
    } catch (e) {
      if (_current(ticket) && selected?.id == source?.id) error = friendly(e);
    } finally {
      if (_current(ticket)) {
        asking = false;
        _notify();
      }
    }
  }

  Future<void> chooseMemoryCandidate(String identifier) async {
    final prior = answer;
    final candidates = prior?.json['candidates'];
    if (prior == null || asking || !consented || candidates is! List ||
        !candidates.any((item) => item is Map && item['id'] == identifier)) {
      return;
    }
    final ticket = _generation;
    asking = true;
    error = null;
    _notify();
    try {
      final value = await api.ask(identifier, prior.question, language: prior.language);
      if (_current(ticket) && answer == prior) answer = value;
    } catch (e) {
      if (_current(ticket)) error = friendly(e);
    } finally {
      if (_current(ticket)) {
        asking = false;
        _notify();
      }
    }
  }

  void report(Object e) {
    error = friendly(e);
    _notify();
  }

  void clearError() {
    error = null;
    _notify();
  }

  static String friendly(Object e) => e is ApiException
      ? e.message
      : e is TimeoutException
      ? 'Connection timed out. Check your backend and network.'
      : 'The request could not finish. Check your connection and try again.';
  @override
  void dispose() {
    _alive = false;
    ++_generation;
    gate.reset();
    _api?.close();
    super.dispose();
  }
}
