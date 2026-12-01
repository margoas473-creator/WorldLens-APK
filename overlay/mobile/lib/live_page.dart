import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:image/image.dart' as imaging;

import 'api.dart';
import 'commands.dart';
import 'door_alert_gate.dart';
import 'emergency_button.dart';
import 'live_camera_view.dart';
import 'live_consent_dialog.dart';
import 'models.dart';
import 'finder_cue.dart';
import 'screens/distance_page.dart';
import 'screens/depth_warning_page.dart';
import 'store.dart';
import 'voice_input.dart';
import 'voice_language_picker.dart';
import 'widgets.dart';

// Kept for importing legacy images; live capture uses WebRTC.
Uint8List prepareCapture(Uint8List bytes) {
  var image = imaging.decodeImage(bytes);
  if (image == null) throw ApiException('The camera image could not be read.');
  image = imaging.bakeOrientation(image);
  if (image.width > 1280 || image.height > 1280) {
    image = image.width >= image.height
        ? imaging.copyResize(image, width: 1280)
        : imaging.copyResize(image, height: 1280);
  }
  return Uint8List.fromList(imaging.encodeJpg(image, quality: 85));
}

// History is ordered by insertion time. Choose by capture time instead.
@visibleForTesting
Analysis? selectLiveQuestionFrame(
  Iterable<Analysis> frames, {
  required String session,
  required DateTime now,
  required Duration maximumAge,
  bool sceneOnly = false,
}) {
  Analysis? latest;
  for (final frame in frames) {
    if (frame.json['session_id'] != session ||
        frame.status != 'completed' ||
        frame.isDemo ||
        (sceneOnly && !frame.isSceneCapture)) {
      continue;
    }
    final capturedAt = frame.capturedAt;
    final age = now.difference(capturedAt);
    final expiry = DateTime.tryParse(frame.json['expires_at'] as String? ?? '');
    if (age.isNegative ||
        age >= maximumAge ||
        (expiry != null && !expiry.isAfter(now))) {
      continue;
    }
    if (latest == null || capturedAt.isAfter(latest.capturedAt)) {
      latest = frame;
    }
  }
  return latest;
}

class LivePage extends StatefulWidget {
  const LivePage({
    super.key,
    required this.store,
    required this.onAsk,
    required this.onSpeak,
    required this.onRepeat,
    required this.onStopSpeech,
    required this.onCommandSpeech,
    this.onAnswerSpeech,
    this.onDoorAlert,
    this.voicePlayback,
    required this.onPauseSpeech,
    this.onOpenGallery,
    this.onMenu,
    this.lastSign,
    this.resetFinder,
    this.active = true,
  });
  final AppStore store;
  final void Function(Analysis) onAsk, onSpeak;
  final VoidCallback onRepeat, onStopSpeech;
  final Future<void> Function(String text, {String? language}) onCommandSpeech;
  final Future<void> Function(Answer, String?, VoidCallback)? onAnswerSpeech;
  final void Function(String text, String language)? onDoorAlert;
  final VoidCallback onPauseSpeech;
  final VoidCallback? onOpenGallery;
  final ValueChanged<String>? onMenu;
  final String? Function()? lastSign;
  final VoidCallback? resetFinder;
  final bool active;
  final String? voicePlayback;
  @override
  State<LivePage> createState() => LivePageState();
}

class LivePageState extends State<LivePage> with WidgetsBindingObserver {
  static const _liveControls = MethodChannel('worldlens/live-controls');
  static const _doorMonitor = MethodChannel('worldlens/door-monitor');
  final _doorAlerts = DoorAlertGate();
  String? _doorMonitorState;
  RTCVideoRenderer? _renderer;
  final _voiceButton = GlobalKey<VoiceInputButtonState>();
  final _target = TextEditingController();
  RTCPeerConnection? _peer;
  bool _cameraConnected = false;
  bool _shareQuestionAudio = false;
  bool _adminAssistance = false;
  RTCPeerConnection? _previewPeer;
  MediaStream? _media;
  Timer? _previewTimer;
  bool _protectedPreviewReady = false;
  String? _previewIssue;
  Timer? _poll;
  int _generation = 0;
  bool _opening = false,
      _stopping = false,
      _foreground = true,
      _disposed = false;
  bool _nativeVolumeTalk = false, _keysForeground = true;
  bool _hardwareFinderHeld = false, _finderEntry = false;
  String? _issue;
  bool voiceActive = false, _distanceOpen = false;
  VoiceInputPhase _voicePhase = VoiceInputPhase.idle;
  Timer? _workingNotice;
  bool _stillWorking = false, _speakingAnswer = false;
  bool get microphoneActive => _voiceButton.currentState?.capturing == true;
  bool _details = false, _autoStarted = false, _namingTarget = false;
  int _cameraHeight = 720;
  String walkingTarget = '';

  void resumeAfterPhoto() => _autoStarted = false;

  void _offerStart() {
    if (_autoStarted ||
        !widget.active ||
        !store.connected ||
        store.settings.demo ||
        store.capabilities['privacy_ready'] != true ||
        _details) {
      return;
    }
    _autoStarted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active && _foreground && !store.streaming) {
        unawaited(_start());
      }
    });
  }

  Answer? _voiceAnswer;
  DateTime? _voiceFrameCapturedAt;
  Answer? _photoChoices;
  String? _voiceMessage, _voiceTiming;
  Stopwatch? _voiceClock;
  int? _transcriptionMs;
  Duration? _transcriptionRequestTime;
  String? _answerImageSize;
  bool _checkingAnswerImage = false;

  void _setVoiceActivity(bool active) {
    if (!mounted || _disposed) return;
    setState(() {
      voiceActive = active;
      if (!active) _namingTarget = false;
    });
  }

  void _setVoicePhase(VoiceInputPhase phase) {
    if (!mounted || _disposed ||
        (phase != VoiceInputPhase.idle && !_canTalk)) {
      return;
    }
    _workingNotice?.cancel();
    setState(() {
      _voicePhase = phase;
      _stillWorking = false;
      if (phase == VoiceInputPhase.openingMicrophone) _voiceMessage = null;
      if (phase == VoiceInputPhase.idle ||
          phase == VoiceInputPhase.openingMicrophone) {
        _speakingAnswer = false;
      }
    });
    if (phase == VoiceInputPhase.processing) {
      _workingNotice = Timer(const Duration(seconds: 6), () {
        if (mounted && _canTalk && !_speakingAnswer) {
          setState(() => _stillWorking = true);
        }
      });
    }
  }

  void _voiceSubmitted() {
    ++_voiceGeneration;
    _voiceClock = Stopwatch()..start();
    _transcriptionMs = null;
    _transcriptionRequestTime = null;
    _answerImageSize = null;
    _checkingAnswerImage = false;
    setState(() {
      _voiceTiming = null;
      _voiceMessage = store.settings.language == 'fr'
          ? 'Transcription en cours…'
          : 'Transcribing your question…';
    });
  }

  Future<void> _checkAnswerImageSize() async {
    final answer = _voiceAnswer;
    final id = answer?.analysisId;
    if (id == null || _checkingAnswerImage) return;
    final ticket = _voiceGeneration;
    setState(() => _checkingAnswerImage = true);
    String size;
    try {
      final image = await store.api.image(id);
      final info = imaging.JpegDecoder().startDecode(image);
      size = info == null
          ? 'Could not read the image size.'
          : '${info.width} × ${info.height}';
    } catch (_) {
      size = 'Answer image unavailable. It may have expired.';
    }
    if (!mounted || ticket != _voiceGeneration || answer != _voiceAnswer) {
      return;
    }
    setState(() {
      _answerImageSize = size;
      _checkingAnswerImage = false;
    });
  }

  int _voiceGeneration = 0;
  ScanMode _mode = ScanMode.describe;
  AppStore get store => widget.store;
  bool get finding => _mode == ScanMode.find;
  FinderCue? get currentCue =>
      !finding || _media == null || !store.streaming || !store.consented
      ? null
      : FinderCue.from(store.latest, _target.text, DateTime.now());

  bool get _canTalk =>
      widget.active &&
      _foreground &&
      store.connected &&
      store.consented &&
      store.streaming &&
      _peer != null;

  bool get _shouldUseVolumeTalk =>
      _keysForeground &&
      _canTalk &&
      store.voiceInput &&
      store.volumeTalkEnabled &&
      !store.connectionIssue;

  void _syncVolumeTalk() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final enabled = !_disposed && _shouldUseVolumeTalk;
    if (_nativeVolumeTalk == enabled) return;
    _nativeVolumeTalk = enabled;
    unawaited(
      _liveControls
          .invokeMethod<void>('setVolumeTalkEnabled', enabled)
          .onError<MissingPluginException>((_, _) {})
          .onError<PlatformException>((_, _) {}),
    );
  }

  Future<void> _startDoorMonitor(String trackId, int ticket) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _doorAlerts.reset();
    try {
      await _doorMonitor.invokeMethod<void>('start', {'track': trackId, 'ticket': ticket});
    } on PlatformException {
      if (mounted && ticket == _generation) setState(() => _doorMonitorState = 'unavailable');
    } on MissingPluginException {
      if (mounted && ticket == _generation) setState(() => _doorMonitorState = 'unavailable');
    }
  }

  Future<void> _onDoorEvent(MethodCall call) async {
    if (!mounted || _disposed || call.arguments is! Map) return;
    final event = call.arguments as Map;
    if (event['ticket'] != _generation) return;
    if (call.method == 'status' && event['state'] is String) {
      setState(() => _doorMonitorState = event['state'] as String);
      return;
    }
    final time = event['capturedMs'];
    if (call.method != 'frame' || time is! int || !_canTalk || !_keysForeground) return;
    if (!_doorAlerts.observe(
      capturedMs: time,
      closed: event['closed'] == true,
      canSpeak: _cameraConnected && store.settings.autoSpeak && !voiceActive &&
          !microphoneActive && !_speakingAnswer && !store.asking,
    )) {
      return;
    }
    final language = store.settings.language;
    final message = switch (language) {
      'fr' => 'Une porte semble fermée.',
      'ar' => 'يبدو أن هناك بابًا مغلقًا.',
      _ => 'A door appears closed.',
    };
    if (widget.onDoorAlert case final notify?) {
      notify(message, language);
    } else {
      await widget.onCommandSpeech(message, language: language);
    }
  }

  void _clearVoice() {
    ++_voiceGeneration;
    voiceActive = false;
    _workingNotice?.cancel();
    _voicePhase = VoiceInputPhase.idle;
    _stillWorking = _speakingAnswer = false;
    _voiceAnswer = null;
    _voiceFrameCapturedAt = null;
    _photoChoices = null;
    _voiceMessage = null;
    _voiceTiming = null;
    _voiceClock = null;
    _transcriptionMs = null;
    _transcriptionRequestTime = null;
    _answerImageSize = null;
    _checkingAnswerImage = false;
    _namingTarget = _hardwareFinderHeld = _finderEntry = false;
    _voiceButton.currentState?.cancelHold();
    walkingTarget = '';
    widget.resetFinder?.call();
  }

  @override
  void didUpdateWidget(covariant LivePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) _clearVoice();
    _syncVolumeTalk();
  }

  Future<Analysis?> _waitForLiveQuestionFrame(
    WorldApi api, {
    required String session,
    required bool Function() current,
    required bool allowEarlierFrame,
    bool sceneOnly = false,
  }) async {
    const freshAge = Duration(seconds: 15);
    var frames = <Analysis>[];
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (!current()) return null;
      frames = await api.recent(session);
      if (!current()) return null;
      final fresh = selectLiveQuestionFrame(
        frames,
        session: session,
        now: DateTime.now(),
        maximumAge: freshAge,
        sceneOnly: sceneOnly,
      );
      if (fresh != null) return fresh;
    }
    if (!allowEarlierFrame) return null;
    return selectLiveQuestionFrame(
      frames,
      session: session,
      now: DateTime.now(),
      maximumAge: const Duration(seconds: 60),
    );
  }

  String? _voiceFramePrefix(DateTime? frameCapturedAt, String language) {
    if (frameCapturedAt == null) return null;
    final age = DateTime.now().difference(frameCapturedAt).inSeconds;
    if (language == 'ar') {
      if (age < 2) return 'من أحدث صورة تم تحليلها.';
      if (age >= 60) return 'من صورة التُقطت قبل أكثر من دقيقة.';
      return 'من صورة التُقطت قبل $age ثانية.';
    }
    final french = language == 'fr';
    if (age < 2) {
      return french
          ? 'D’après la dernière image analysée.'
          : 'From the latest analyzed frame.';
    }
    final interval = age >= 60
        ? (french ? 'plus d’une minute' : 'over a minute')
        : (french ? '$age secondes' : '$age seconds');
    return french
        ? 'D’après une image prise il y a $interval.'
        : 'From a frame captured $interval ago.';
  }

  // The submitted release deliberately hides unimplemented experimental
  // depth endpoints and continuous watch. Keep the supervised prototype
  // source available for a future, separately validated release.
  bool get _supportsDistance =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android &&
      store.capabilities['depth_measurement'] == true;

  Future<void> _openDistance({bool startImmediately = false}) => _openDepthPage(
    DistancePage(store: store, startImmediately: startImmediately),
  );

  Future<void> _openDepthPage(Widget page) async {
    if (!_supportsDistance || _opening || _distanceOpen) return;
    _distanceOpen = true;
    try {
      // Release the rear camera before opening the ARCore session.
      if (_media != null || _peer != null) {
        await _stop(markServer: false);
        unawaited(
          store.stopSession().catchError((Object error) {
            if (mounted) store.report(error);
          }),
        );
      }
      if (!mounted ||
          !widget.active ||
          !_foreground ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await Navigator.of(context)
          .push<void>(MaterialPageRoute(builder: (_) => page));
    } finally {
      _distanceOpen = false;
    }
  }

  String? get _recentVoiceReply {
    final answer = _voiceAnswer;
    if (answer == null) return null;
    final expiry = DateTime.tryParse(answer.json['expires_at']?.toString() ?? '');
    if (expiry == null || !expiry.isAfter(DateTime.now())) return null;
    return [_voiceFramePrefix(_voiceFrameCapturedAt, answer.language ?? store.settings.language), answer.text]
        .nonNulls
        .join(' ');
  }

  Future<void> _repeatRecentReply() async {
    final text = _recentVoiceReply;
    if (text == null || !_canTalk || voiceActive) return;
    widget.onPauseSpeech();
    await widget.onCommandSpeech(text, language: _voiceAnswer?.language);
  }

  Future<void> _runVoiceCommand(VoiceTranscript transcript) async {
    final session = store.sessionId;
    if (!_canTalk || session == null) return;
    final ticket = ++_voiceGeneration;
    _transcriptionMs = _voiceClock?.elapsedMilliseconds;
    final request = transcript.text.trim();
    final language = transcript.language;
    final command = VoiceCommand.parse(request);
    final french = language == 'fr';
    final arabic = language == 'ar';
    String localized(String en, String fr, String ar) =>
        arabic ? ar : french ? fr : en;
    final settings = store.settings;
    bool current() =>
        mounted &&
        _canTalk &&
        ticket == _voiceGeneration &&
        session == store.sessionId &&
        identical(settings, store.settings);
    Future<void> speak(String text, {String? replyLanguage}) async {
      if (!current()) return;
      setState(() => _voiceMessage = text);
      await widget.onCommandSpeech(text, language: replyLanguage ?? language);
    }

    if (request.isEmpty) {
      await speak(
        localized(
          'I didn’t hear a request. Try again.',
          'Je n’ai rien entendu. Réessayez.',
          'لم أسمع السؤال. حاول مرة أخرى.',
        ),
      );
      return;
    }
    final normalized = VoiceCommand.normalize(request);
    if (const {'stop finding', 'cancel search', 'وقف البحث', 'اوقف البحث', 'arrete la recherche'}.contains(normalized)) {
      walkingTarget = '';
      widget.resetFinder?.call();
      await speak(localized('Search stopped.', 'Recherche arrêtée.', 'توقف البحث.'));
      return;
    }
    if (const {
      'read that again', 'read it again', 'repeat the sign',
      'relis le panneau', 'repete le panneau', 'اقرا اللافتة مرة تانية', 'عيد قراءة اللافتة',
    }.contains(normalized)) {
      await speak(
        widget.lastSign?.call() ??
            localized('No sign has been read yet.', 'Aucun panneau lu.', 'لم أقرأ أي لافتة بعد.'),
      );
      return;
    }
    final namedTarget = _namingTarget;
    final past = !namedTarget && VoiceCommand.refersToMemory(request);
    if (namedTarget || (!past && command.kind == CommandKind.find)) {
      final name = command.kind == CommandKind.find
          ? command.target
          : normalized;
      _namingTarget = false;
      walkingTarget = name
          .replaceFirst(RegExp(r'^(?:the|my|an?|ma|mon|le|la)\s+'), '')
          .trim();
      widget.resetFinder?.call();
      if (walkingTarget.isEmpty || walkingTarget.length > 80) {
        walkingTarget = '';
        await speak(localized('Please say the object name again.', 'Répétez le nom de l’objet.', 'قل اسم الغرض مرة أخرى.'));
        return;
      }
    }
    if (command.kind == CommandKind.stop) {
      widget.onStopSpeech();
      return;
    }
    if (!namedTarget && command.kind == CommandKind.distance) {
      if (!_supportsDistance) {
        await speak(
          french
              ? 'La mesure de distance expérimentale n’est pas activée dans cette version.'
              : 'Experimental distance measurement is not enabled in this release.',
        );
        return;
      }
      await speak(
        french ? 'Restez immobile et visez la surface à mesurer.' : 'Stand still and aim the rear camera at the surface you want to measure.',
      );
      if (current()) await _openDistance(startImmediately: true);
      return;
    }
    if (command.kind == CommandKind.gallery && widget.onOpenGallery != null) {
      await speak(
        french
            ? 'J’arrête la caméra pour ouvrir le sélecteur de photos.'
            : 'I’ll stop the live camera and open the photo picker.',
      );
      if (!current()) return;
      await _stop();
      if (mounted && widget.active && session == store.sessionId) {
        widget.onOpenGallery?.call();
      }
      return;
    }
    if (command.kind == CommandKind.repeat) {
      await speak(
        _recentVoiceReply ?? localized(
          'There is no recent answer to repeat.',
          'Il n’y a pas de réponse à répéter.',
          'لا توجد إجابة حديثة لأعيدها.',
        ),
        replyLanguage: _recentVoiceReply != null ? _voiceAnswer?.language : language,
      );
      return;
    }

    final wording = normalized;
    final memoryOverview = !namedTarget && VoiceCommand.asksForMemoryOverview(request);
    final useCamera = !past && !memoryOverview;
    final sceneOverview = useCamera && !namedTarget &&
        VoiceCommand.asksForSceneOverview(request);
    // Keep the actual spoken question in the server history. The only
    // synthesized request is when the user supplies a bare finder target.
    final question = namedTarget
        ? localized('Find $walkingTarget.', 'Trouve $walkingTarget.', 'ابحث عن $walkingTarget.')
        : request;
    setState(
      () => _voiceMessage = french
          ? 'Analyse en cours…'
          : 'Working on your request…',
    );
    try {
      final api = store.api;
      final choices = _photoChoices;
      final photos = (choices?.json['candidates'] as List? ?? []).cast<Json>();
      final position = switch (wording) {
        '١' || 'واحد' || 'الاول' || 'الصورة الاولي' ||
        '1' ||
        'one' ||
        'first' ||
        'first photo' ||
        'photo one' ||
        'photo 1' ||
        'premiere' ||
        'photo un' ||
        'premiere photo' => 0,
        '٢' || 'اثنين' || 'الثاني' || 'الصورة الثانية' ||
        '2' ||
        'two' ||
        'second' ||
        'second photo' ||
        'photo two' ||
        'photo 2' ||
        'deuxieme' ||
        'photo deux' ||
        'deuxieme photo' => 1,
        '٣' || 'ثلاثة' || 'الثالث' || 'الصورة الثالثة' ||
        '3' ||
        'three' ||
        'third' ||
        'third photo' ||
        'photo three' ||
        'photo 3' ||
        'troisieme' ||
        'photo trois' ||
        'troisieme photo' => 2,
        _ => null,
      };
      Answer answer;
      DateTime? frameCapturedAt;
      _photoChoices = null;
      if (choices != null && position != null) {
        if (position >= photos.length) {
          _photoChoices = choices;
          await speak(
            french
                ? 'Cette photo ne figure pas dans les choix.'
                : 'That photo is not among the choices.',
          );
          return;
        }
        answer = await api.ask(
          photos[position]['id'] as String,
          choices.question,
          language: choices.language ?? language,
        );
      } else if (!useCamera) {
        // All recall answers, including uncertainty and ambiguous options,
        // come from one shared server API and therefore reach the dashboard.
        answer = await api.askMemory(session, question, language: language);
      } else if (store.capabilities['live_voice_commands'] == true) {
        answer = await api.askCurrentScene(session, question, language: language);
      } else {
        // Compatibility only for older servers: select a fresh completed
        // frame and ask by its exact ID, rather than generating a local reply.
        final frame = await _waitForLiveQuestionFrame(
          api,
          session: session,
          current: current,
          allowEarlierFrame: false,
          sceneOnly: sceneOverview,
        );
        if (!current()) return;
        if (frame == null) {
          await speak(localized(
            'No recent camera view is ready yet. Try again in a few seconds.',
            'Aucune vue récente n’est prête. Réessayez dans quelques secondes.',
            'لا توجد صورة حديثة جاهزة بعد. حاول مرة أخرى بعد بضع ثوانٍ.',
          ));
          return;
        }
        frameCapturedAt = frame.capturedAt;
        answer = await api.ask(frame.id, question, language: language);
      }
      if (!current()) return;
      _voiceAnswer = answer;
      _voiceFrameCapturedAt = answer.capturedAt ?? frameCapturedAt;
      if (answer.json['outcome'] == 'needs_selection' &&
          answer.json['candidates'] is List) {
        _photoChoices = answer;
        final candidates = (answer.json['candidates'] as List).cast<Json>();
        final descriptions = [
          for (final (index, photo) in candidates.indexed)
            '${index + 1}. ${photo['description'] ?? ''}',
        ];
        await speak(
          [
            localized('Several photos match. Say the photo number.', 'Plusieurs photos correspondent. Dites le numéro de la photo.', 'هناك عدة صور مطابقة. قل رقم الصورة.'),
            ...descriptions,
          ].join(' '),
        );
        return;
      }
      final prefix = _voiceFramePrefix(_voiceFrameCapturedAt, answer.language ?? language);
      final text = [prefix, answer.text].nonNulls.join(' ');
      final clock = _voiceClock;
      final transcribed = _transcriptionMs;
      final transcriptionRequest = _transcriptionRequestTime?.inMilliseconds;
      final ready = clock?.elapsedMilliseconds;
      final captured = frameCapturedAt ?? answer.capturedAt;
      final ageMs = captured == null
          ? null
          : DateTime.now().difference(captured).inMilliseconds;
      final timing = [
        if (ageMs != null && ageMs >= 0) 'Frame age at answer ${_seconds(ageMs)}',
        if (transcribed != null && transcriptionRequest != null)
          'Prepare recording ${_seconds(transcribed - transcriptionRequest)}',
        if (transcriptionRequest != null)
          'Transcription request ${_seconds(transcriptionRequest)}',
        if (transcribed != null && ready != null)
          'Answer request ${_seconds(ready - transcribed)}',
      ].join(' · ');
      setState(() {
        _voiceMessage = text;
        _voiceTiming = timing;
      });
      final playback = widget.onAnswerSpeech;
      if (playback == null) {
        setState(() => _speakingAnswer = true);
        await widget.onCommandSpeech(text, language: answer.language ?? language);
      } else {
        await playback(answer, prefix, () {
          if (!current()) return;
          setState(() => _speakingAnswer = true);
          if (clock == null || ready == null) return;
          final started = clock.elapsedMilliseconds;
          setState(() {
            _voiceTiming = [
              if (timing.isNotEmpty) timing,
              'Audio startup ${_seconds(started - ready)}',
              'Send to audio ${_seconds(started)}',
            ].join(' · ');
          });
        });
      }
    } catch (e) {
      if (!current()) return;
      // No disconnected client-generated answer is represented as a
      // successful, persisted memory result.
      await speak(AppStore.friendly(e));
    } finally {
      if (current() && _speakingAnswer) {
        setState(() => _speakingAnswer = false);
      }
    }
  }

  String _seconds(int milliseconds) =>
      '${(milliseconds.clamp(0, 999999) / 1000).toStringAsFixed(1)} s';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _doorMonitor.setMethodCallHandler(_onDoorEvent);
      _liveControls.setMethodCallHandler((call) async {
        final microphone = _voiceButton.currentState;
        switch (call.method) {
          case 'finderHoldStarted':
            if (_shouldUseVolumeTalk &&
                (ModalRoute.of(context)?.isCurrent ?? true) &&
                microphone?.beginHold(objectSearch: true) == true) {
              _hardwareFinderHeld = true;
              setState(() {
                _finderEntry = false;
                _namingTarget = true;
              });
            }
          case 'finderHoldEnded':
            if (_hardwareFinderHeld) {
              _hardwareFinderHeld = false;
              microphone?.endHold();
            }
          case 'finderHoldCancelled':
            if (_hardwareFinderHeld) {
              _hardwareFinderHeld = false;
              microphone?.cancelHold();
            }
        }
      });
    }
    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
      await store.pollMemory();
      if (mounted) _syncVolumeTalk();
      if (mounted && !store.consented && _peer != null) {
        await _stop(markServer: false);
      }
    });
  }

  void openFinder() {
    if (!widget.active) return;
    if (_canTalk && store.voiceInput && !store.connectionIssue && !voiceActive &&
        !store.busy && !store.asking) {
      final microphone = _voiceButton.currentState;
      if (microphone != null) {
        setState(() {
          _finderEntry = false;
          _namingTarget = true;
        });
        microphone.toggleRecording(objectSearch: true);
        return;
      }
    }
    setState(() => _finderEntry = true);
  }

  void selectMode(ScanMode mode) {
    if (_opening || _media != null || store.streaming) return;
    setState(() {
      _details = mode != ScanMode.describe;
      _mode = mode;
      _issue = null;
    });
  }

  Future<LiveConsent?> _permission() => showDialog<LiveConsent>(
    context: context,
    barrierDismissible: false,
    builder: (context) => LiveConsentDialog(
      consentText:
          store.capabilities['consent_text'] as String? ??
          'Only record with everyone’s explicit permission.',
      canShareWithAdmin: store.cloudAccount,
      canUseAdminAssistance: store.capabilities['admin_assistance'] == true,
      canShareQuestionAudio: store.cloudAccount && store.capabilities['question_audio'] == true,
      offerAzureSpeech: store.offerAzureSpeech,
      offerGoogleVoice: store.offerGoogleVoice,
      requiresCloudConsent: store.capabilities['cloud_processing'] == true,
      azureReadingVersion:
          store.capabilities['azure_question_consent_version'] as String?,
      azureLiveVersion:
          store.capabilities['azure_live_consent_version'] as String?,
    ),
  );

  void _speakLiveControls() {
    if (!widget.active || !store.voiceInput) return;
    if (_finderEntry && !_shouldUseVolumeTalk) {
      unawaited(widget.onCommandSpeech(store.settings.language == 'fr'
          ? 'Activez Rechercher un objet, puis dites son nom.'
          : 'Tap Find an object, then say its name.'));
      return;
    }
    unawaited(
      widget.onCommandSpeech(
        store.settings.language == 'fr'
            ? (_shouldUseVolumeTalk
                  ? 'Pour chercher un objet, maintenez Volume Plus, attendez la vibration, dites son nom, puis relâchez.'
                  : 'Activez le bouton Parler pour enregistrer, puis de nouveau pour envoyer.')
            : (_shouldUseVolumeTalk
                  ? 'To find an object, hold Volume Up, wait for the vibration, say its name, then release.'
                  : 'Activate Ask a question to start, then activate Send question.'),
      ),
    );
  }

  Future<void> _start() async {
    if (_opening || _stopping || _peer != null || _distanceOpen) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final ticket = ++_generation;
    setState(() {
      _opening = true;
      _issue = null;
    });
    try {
      if (_mode == ScanMode.find && _target.text.trim().isEmpty) {
        throw ApiException('Enter an object to find.');
      }
      final consent = await _permission();
      if (consent == null) {
        await store.revokeSession();
        return;
      }
      if (!mounted || !_foreground || ticket != _generation) return;
      await store.grantSession(
        shareWithAdmin: consent.shareWithAdmin,
        azureReadingConsent: consent.azureReadingConsent,
        cloudVoiceConsent: consent.cloudVoiceConsent,
      );
      if (!mounted || !_foreground || ticket != _generation) {
        await store.stopSession();
        return;
      }
      final ice = store.capabilities['webrtc_turn'] == true
          ? await store.api.ice(store.sessionId!)
          : <String, dynamic>{'iceServers': []};
      if (!mounted || !_foreground || ticket != _generation) return;
      final media = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          'facingMode': 'environment',
          'width': _cameraHeight == 720 ? 1280 : 640,
          'height': _cameraHeight,
          'frameRate': 10,
        },
      });
      if (!mounted || !_foreground || ticket != _generation) {
        for (final track in media.getTracks()) {
          await track.stop();
        }
        await media.dispose();
        return;
      }
      _media = media;
      final peer = await createPeerConnection(ice);
      if (!mounted || !_foreground || ticket != _generation) {
        await peer.close();
        return;
      }
      _peer = peer;
      peer.onConnectionState = (connection) {
        if (!mounted || _peer != peer) return;
        if (connection ==
                RTCPeerConnectionState.RTCPeerConnectionStateConnected &&
            !_cameraConnected) {
          setState(() => _cameraConnected = true);
          if (store.streaming && _foreground) _speakLiveControls();
        }
        if (connection == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            connection ==
                RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          setState(
            () => _issue = 'Live camera disconnected. Check your connection and start again.',
          );
          unawaited(
            _stop().then((_) async {
              if (mounted && widget.active && _foreground) {
                await widget.onCommandSpeech(_issue!);
              }
            }),
          );
        }
      };
      for (final track in media.getVideoTracks()) {
        await peer.addTrack(track, media);
      }
      final adminAssistance = consent.shareWithAdmin &&
          store.capabilities['admin_assistance'] == true;
      if (adminAssistance) {
        peer.onTrack = (event) async {
          if (event.track.kind != 'audio' || _peer != peer || kIsWeb) return;
          if (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS) {
            try {
              await Helper.setSpeakerphoneOnButPreferBluetooth();
            } catch (error) {
              store.report(error);
            }
          }
        };
        await peer.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
        );
      }
      final gathered = Completer<void>();
      peer.onIceGatheringState = (value) {
        if (value == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            !gathered.isCompleted) {
          gathered.complete();
        }
      };
      await peer.setLocalDescription(await peer.createOffer());
      if (peer.iceGatheringState !=
          RTCIceGatheringState.RTCIceGatheringStateComplete) {
        await gathered.future.timeout(const Duration(seconds: 15));
      }
      final description = await peer.getLocalDescription();
      final answer = await store.api.offer(
        store.sessionId!,
        description!.sdp!,
        ScanRequest(
          mode: _mode,
          target: _mode == ScanMode.find ? _target.text.trim() : '',
        ),
        shareQuestionAudio: consent.shareQuestionAudio,
        receiveAdminAudio: adminAssistance,
      );
      if (!mounted || !_foreground || ticket != _generation) return;
      await peer.setRemoteDescription(
        RTCSessionDescription(
          answer['sdp'] as String,
          answer['type'] as String,
        ),
      );
      if (!mounted || !_foreground || ticket != _generation) return;
      store.streaming = true;
      _shareQuestionAudio = consent.shareQuestionAudio;
      _adminAssistance = adminAssistance;
      final cameraTrackId = media.getVideoTracks().firstOrNull?.id;
      if (cameraTrackId != null) {
        unawaited(_startDoorMonitor(cameraTrackId, ticket));
      }
      _syncVolumeTalk();
      if (mounted) setState(() {});
      unawaited(_startProtectedPreview(ice, ticket));
      if (_cameraConnected) _speakLiveControls();
    } catch (e) {
      if (mounted) setState(() => _issue = AppStore.friendly(e));
      await _stop();
    } finally {
      if (mounted && !_disposed) setState(() => _opening = false);
    }
  }

  Future<void> _startProtectedPreview(Map<String, dynamic> ice, int ticket) async {
    RTCPeerConnection? viewer;
    try {
      viewer = await createPeerConnection(ice);
      if (!mounted || !_foreground || ticket != _generation || _media == null) {
        await viewer.close();
        return;
      }
      _previewPeer = viewer;
      final renderer = RTCVideoRenderer();
      try {
        await renderer.initialize();
      } catch (_) {
        if (renderer.textureId != null) await renderer.dispose();
        rethrow;
      }
      if (!mounted ||
          !_foreground ||
          ticket != _generation ||
          _previewPeer != viewer) {
        await renderer.dispose();
        return;
      }
      setState(() => _renderer = renderer);
      final activeViewer = viewer;
      void unavailable() {
        if (!mounted || ticket != _generation || _previewPeer != activeViewer) return;
        _previewTimer?.cancel();
        renderer.srcObject = null;
        renderer.onFirstFrameRendered = null;
        _previewPeer = null;
        unawaited(activeViewer.close());
        setState(() {
          _protectedPreviewReady = false;
          _previewIssue = 'Protected preview unavailable. Restart the camera to try again.';
        });
        unawaited(widget.onCommandSpeech(_previewIssue!));
      }
      renderer.onFirstFrameRendered = () {
        if (!mounted || ticket != _generation || _previewPeer != activeViewer) return;
        _previewTimer?.cancel();
        setState(() {
          _protectedPreviewReady = true;
          _previewIssue = null;
        });
      };
      viewer.onConnectionState = (state) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          unavailable();
        }
      };
      viewer.onTrack = (event) async {
        if (!mounted || ticket != _generation || _previewPeer != activeViewer) return;
        if (event.track.kind != 'video' || event.streams.isEmpty) {
          unavailable();
          return;
        }
        event.track.onEnded = unavailable;
        try {
          await renderer.setSrcObject(
            stream: event.streams.first,
            trackId: event.track.id,
          );
        } catch (_) {
          unavailable();
        }
      };
      await viewer.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      final gathered = Completer<void>();
      viewer.onIceGatheringState = (state) {
        if (state == RTCIceGatheringState.RTCIceGatheringStateComplete && !gathered.isCompleted) {
          gathered.complete();
        }
      };
      await viewer.setLocalDescription(await viewer.createOffer());
      if (viewer.iceGatheringState != RTCIceGatheringState.RTCIceGatheringStateComplete) {
        await gathered.future.timeout(const Duration(seconds: 15));
      }
      if (!mounted || ticket != _generation || _previewPeer != viewer) return;
      final offer = await viewer.getLocalDescription();
      final answer = await store.api.protectedPreviewOffer(store.sessionId!, offer!.sdp!)
          .timeout(const Duration(seconds: 15));
      if (!mounted || ticket != _generation || _previewPeer != viewer) return;
      _previewTimer = Timer(const Duration(seconds: 15), unavailable);
      await viewer.setRemoteDescription(RTCSessionDescription(answer['sdp'] as String, answer['type'] as String));
    } catch (_) {
      if (mounted && ticket == _generation && (viewer == null || _previewPeer == viewer)) {
        _previewTimer?.cancel();
        _previewPeer = null;
        _renderer?.onFirstFrameRendered = null;
        _renderer?.srcObject = null;
        setState(() {
          _protectedPreviewReady = false;
          _previewIssue = 'Protected preview unavailable. Restart the camera to try again.';
        });
        unawaited(widget.onCommandSpeech(_previewIssue!));
      }
      if (viewer != null) await viewer.close();
    }
  }

  Future<void> _stop({bool markServer = true, bool notify = true}) async {
    ++_generation;
    _clearVoice();
    if (notify) widget.onStopSpeech();
    final media = _media, peer = _peer, previewPeer = _previewPeer;
    final renderer = _renderer;
    _renderer = null;
    _previewTimer?.cancel();
    _previewTimer = null;
    _previewPeer = null;
    _protectedPreviewReady = false;
    _previewIssue = null;
    _media = null;
    _peer = null;
    _cameraConnected = false;
    _doorMonitorState = null;
    _doorAlerts.reset();
    _shareQuestionAudio = false;
    _adminAssistance = false;
    store.streaming = false;
    _stopping = true;
    if (mounted && !_disposed) setState(() {});
    _syncVolumeTalk();
    try {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        await _doorMonitor.invokeMethod<void>('stop')
            .onError<MissingPluginException>((_, _) {})
            .onError<PlatformException>((_, _) {});
      }
      if (renderer != null) {
        renderer.onFirstFrameRendered = null;
        try {
          await renderer.dispose();
        } catch (error) {
          store.report(error);
        }
      }
      for (final track in media?.getTracks() ?? <MediaStreamTrack>[]) {
        await track.stop();
      }
      await media?.dispose();
      await previewPeer?.close();
      await peer?.close();
    } finally {
      if (markServer) {
        try {
          await store.stopSession();
        } catch (error) {
          store.report(error);
        }
      }
      _stopping = false;
      if (mounted && !_disposed) setState(() => _opening = false);
    }
  }

  Future<void> _revoke() async {
    await _stop(markServer: false);
    await store.revokeSession();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _keysForeground = state == AppLifecycleState.resumed;
    _foreground =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _syncVolumeTalk();
    if (!_foreground) unawaited(_stop());
  }

  @override
  void dispose() {
    _disposed = true;
    _syncVolumeTalk();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _doorMonitor.setMethodCallHandler(null);
      _liveControls.setMethodCallHandler(null);
    }
    _poll?.cancel();
    _target.dispose();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_stop(notify: false));
    super.dispose();
  }

  String get _cameraStatus {
    if (store.connectionIssue) return 'Connection lost';
    if (_cameraConnected && store.streaming) return 'Camera started';
    if (_stopping) return 'Stopping camera…';
    if (_opening || _media != null) return 'Connecting…';
    return 'Camera off';
  }

  LiveCameraNotice _cameraNotice(bool live, bool tapPreview) {
    if (store.connectionIssue) {
      return const LiveCameraNotice(
        'Connection lost',
        'Check your connection, then restart the camera.',
        Icons.wifi_off_rounded,
        warning: true,
      );
    }
    if (_issue case final issue?) {
      return LiveCameraNotice('Camera issue', issue, Icons.info_outline, warning: true);
    }
    if (!live) {
      if (_stopping) {
        return const LiveCameraNotice('Stopping camera', '', Icons.stop_circle_outlined);
      }
      return _opening
          ? const LiveCameraNotice('Camera connecting', '', Icons.sync)
          : const LiveCameraNotice(
              'Camera is off',
              'Start the camera to ask about what’s in view.',
              Icons.videocam_off_outlined,
            );
    }
    if (_speakingAnswer) {
      return LiveCameraNotice('Speaking', _voiceMessage ?? '', Icons.volume_up_outlined);
    }
    switch (_voicePhase) {
      case VoiceInputPhase.openingMicrophone:
        return const LiveCameraNotice('Opening microphone', '', Icons.mic_none);
      case VoiceInputPhase.listening:
        return LiveCameraNotice(
          _shareQuestionAudio ? 'Listening · Mic shared' : 'Listening',
          _namingTarget ? 'Say the name of the object.' : 'Speak now.',
          Icons.graphic_eq,
        );
      case VoiceInputPhase.processing:
        return LiveCameraNotice(
          _stillWorking ? 'Still working' : 'Thinking',
          _stillWorking
              ? ''
              : _transcriptionMs == null
              ? 'Transcribing your question.'
              : 'Working on your request.',
          Icons.hourglass_top_rounded,
        );
      case VoiceInputPhase.idle:
        break;
    }
    if (_voiceMessage case final message?) {
      final isAnswer = _recentVoiceReply == message;
      return LiveCameraNotice(
        isAnswer ? 'Answer' : 'Voice update',
        message,
        isAnswer ? Icons.chat_bubble_outline : Icons.info_outline,
      );
    }
    if (!_protectedPreviewReady) {
      return LiveCameraNotice(
        _previewIssue == null ? 'Connecting protected preview' : 'Preview unavailable',
        _previewIssue ?? '',
        _previewIssue == null ? Icons.sync : Icons.visibility_off_outlined,
        warning: _previewIssue != null,
      );
    }
    if (!store.voiceInput) {
      return const LiveCameraNotice(
        'Voice input unavailable',
        'Open Live controls for more options.',
        Icons.mic_off_outlined,
      );
    }
    return LiveCameraNotice(
      'Ready to listen',
      _finderEntry
          ? 'Tap Find an object, then say its name.'
          : tapPreview ? 'Tap the preview or Ask a question.' : '',
      Icons.mic_none,
    );
  }

  Future<bool> _sendEmergency() async {
    final id = store.sessionId;
    if (!_canTalk || !_adminAssistance || id == null) return false;
    var sent = false;
    try {
      await store.api.sendEmergency(id);
      sent = true;
    } catch (error) {
      store.report(error);
    }
    if (mounted && _foreground && store.sessionId == id) {
      final message = sent ? 'Emergency alert sent.' : 'Emergency alert could not be sent. Try again.';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      unawaited(widget.onCommandSpeech(message));
    }
    return sent;
  }

  Widget _cameraHome(bool live) {
    final renderer = _renderer;
    final canRecord = _canTalk && store.voiceInput && !store.connectionIssue;
    final tapPreview =
        store.tapPreviewToAsk && !MediaQuery.accessibleNavigationOf(context);
    return LiveCameraView(
      cameraStatus: _cameraStatus,
      cameraOn: live,
      menu: _cameraMenu(live),
      notice: _cameraNotice(live, tapPreview),
      preview: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: canRecord && tapPreview
            ? () => _voiceButton.currentState?.toggleRecording()
            : null,
        onLongPressStart: canRecord
            ? (_) => _voiceButton.currentState?.beginHold()
            : null,
        onLongPressEnd: canRecord ? (_) => _voiceButton.currentState?.endHold() : null,
        onLongPressCancel: canRecord ? () => _voiceButton.currentState?.endHold() : null,
        child: live && renderer != null
            ? ExcludeSemantics(
                child: RTCVideoView(
                  renderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                ),
              )
            : const SizedBox.expand(),
      ),
      onStop: live ? _stop : null,
      emergencyAction: live && _canTalk && _adminAssistance
          ? EmergencyButton(onSend: _sendEmergency)
          : null,
      onRepeat: _canTalk && !voiceActive && _recentVoiceReply != null
          ? _repeatRecentReply
          : null,
      onFind: canRecord && !voiceActive && !store.busy && !store.asking
          ? openFinder
          : null,
      primaryAction: live
          ? _canTalk
                ? VoiceInputButton(
                    key: _voiceButton,
                    store: store,
                    enabled: !store.connectionIssue,
                    holdToTalk: true,
                    liveCamera: true,
                    shareQuestionAudio: _shareQuestionAudio,
                    speaking: _speakingAnswer,
                    label: 'Ask a question',
                    beforeRecording: widget.onPauseSpeech,
                    onPhase: _setVoicePhase,
                    onActivity: _setVoiceActivity,
                    onError: (error) async {
                      if (!_canTalk) return;
                      final message = AppStore.friendly(error);
                      setState(() {
                        _voiceClock = null;
                        _voiceMessage = message;
                      });
                      await widget.onCommandSpeech(message);
                    },
                    onSubmitted: _voiceSubmitted,
                    onTranscribed: (time) => _transcriptionRequestTime = time,
                    onTranscript: _runVoiceCommand,
                  )
                : null
          : FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: LiveCameraView.yellow,
                foregroundColor: LiveCameraView.navy,
                disabledBackgroundColor: LiveCameraView.navy,
                disabledForegroundColor: Colors.white,
                minimumSize: const Size(0, 68),
              ),
              onPressed: _opening || _stopping || !store.connected || store.settings.demo
                  ? null
                  : _start,
              icon: const Icon(Icons.videocam),
              label: Text(_stopping ? 'Stopping…' : _opening ? 'Connecting…' : 'Start live camera'),
            ),
    );
  }

  Widget _cameraMenu(bool live) => Material(
    color: LiveCameraView.navy,
    shape: const CircleBorder(),
    child: PopupMenuButton<String>(
      tooltip: 'Camera menu',
      icon: const Icon(Icons.more_vert, color: Colors.white),
      onSelected: (action) async {
        if (action == 'questionLanguage') {
          final selected = await showModalBottomSheet<String>(
            context: context,
            showDragHandle: true,
            builder: (context) => SafeArea(
              child: ListView(
                shrinkWrap: true,
                children: [
                  const ListTile(title: Text('Voice question language')),
                  for (final language in store.voiceQuestionChoices)
                    ListTile(
                      title: Text(voiceLanguageLabels[language]!),
                      selected: language == store.voiceQuestionLanguage,
                      trailing: language == store.voiceQuestionLanguage
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(context, language),
                    ),
                ],
              ),
            ),
          );
          if (mounted && selected != null) {
            await store.setVoiceQuestionLanguage(selected);
          }
          return;
        }
        if (action == 'controls') {
          setState(() => _details = true);
          return;
        }
        if (action == 'stop') {
          await _stop();
          return;
        }
        if (action == 'distance') {
          await _openDistance();
          return;
        }
        if (action == 'gallery') {
          if (live) await _stop();
          if (mounted && widget.active) widget.onOpenGallery?.call();
          return;
        }
        widget.onMenu?.call(action);
      },
      itemBuilder: (_) => [
        if (live && store.voiceInput)
          PopupMenuItem(
            value: 'questionLanguage',
            enabled: !voiceActive,
            child: const Text('Voice question language'),
          ),
        if (_supportsDistance)
          PopupMenuItem(
            value: 'distance',
            enabled: !_opening && !voiceActive,
            child: const Text('Measure distance'),
          ),
        for (final item in const {
          'settings': 'Settings',
          'memory': 'Memory',
          'gallery': 'Analyze a photo',
          'controls': 'Advanced camera controls',
          'home': 'All features',
        }.entries)
          PopupMenuItem(value: item.key, child: Text(item.value)),
        if (live)
          const PopupMenuItem(value: 'stop', child: Text('Stop live camera')),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final live = _media != null;
    final renderer = _renderer;
    final finding = _mode == ScanMode.find;
    _offerStart();
    if (!_details && !store.settings.demo) return _cameraHome(live);
    final content = ListView(
      padding: const EdgeInsets.all(20),
      children: [
        if (!store.settings.demo)
          TextButton.icon(
            onPressed: () => setState(() {
              _details = false;
              if (_media == null) _mode = ScanMode.describe;
            }),
            icon: const Icon(Icons.arrow_back),
            label: const Text('Return to live view'),
          ),
        Section(
          finding ? 'Find an object' : 'Live camera',
          subtitle: finding
              ? 'Hear where an object appears in the camera view.'
              : 'Live video with permission. Short answers from recent memory.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!store.settings.demo)
                Semantics(liveRegion: true, child: Text(_cameraStatus)),
              if (_canTalk) ...[
                VoiceInputButton(
                  key: _voiceButton,
                  store: store,
                  label: store.settings.language == 'fr' ? 'Parler' : 'Talk',
                  holdToTalk: true,
                  shareQuestionAudio: _shareQuestionAudio,
                  beforeRecording: widget.onPauseSpeech,
                  onActivity: _setVoiceActivity,
                  onPhase: _setVoicePhase,
                  onError: (error) async {
                    if (_canTalk) {
                      setState(() => _voiceMessage = AppStore.friendly(error));
                      await widget.onCommandSpeech(_voiceMessage!);
                    }
                  },
                  onSubmitted: _voiceSubmitted,
                  onTranscribed: (time) => _transcriptionRequestTime = time,
                  onTranscript: _runVoiceCommand,
                ),
                Text(
                  store.settings.language == 'fr'
                      ? (_shouldUseVolumeTalk
                            ? 'Maintenez Volume Plus pour rechercher un objet, ou activez Parler pour poser une question.'
                            : 'Maintenez l’écran, ou activez Parler pour enregistrer puis de nouveau pour envoyer.')
                      : (_shouldUseVolumeTalk
                            ? 'Hold Volume Up to find an object, or activate Talk to ask a question.'
                            : 'Hold the screen to talk, or activate Talk to start and again to send.'),
                ),
                if (_voiceMessage != null)
                  Semantics(
                    liveRegion: !store.voiceOutput,
                    child: Text(_voiceMessage!),
                  ),
                const SizedBox(height: 12),
              ],
              if (finding) ...[
                TextField(
                  controller: _target,
                  enabled: !live && !_opening,
                  maxLength: 80,
                  decoration: const InputDecoration(
                    labelText: 'Object to find',
                  ),
                ),
                if (!live && !_opening)
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final name in ['Chair', 'Backpack', 'Cup'])
                        ActionChip(
                          label: Text(name),
                          onPressed: () =>
                              setState(() => _target.text = name.toLowerCase()),
                        ),
                    ],
                  ),
                if (defaultTargetPlatform == TargetPlatform.android &&
                    store.capabilities['depth_target_matching'] == true &&
                    !live &&
                    !_opening)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.straighten),
                    label: const Text('Measure distance · experimental'),
                    onPressed: () {
                      final name = _target.text.trim();
                      if (name.isEmpty) {
                        setState(() => _issue = 'Choose an object first.');
                        return;
                      }
                      Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              DistancePage(store: store, target: name),
                        ),
                      );
                    },
                  ),
                const SizedBox(height: 12),
              ],
              if (live && finding)
                InfoCard(
                  color: const Color(0xFFE5F4EB),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: const Text(
                          'Object position',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      Semantics(
                        liveRegion: !store.settings.autoSpeak,
                        child: Text(
                          currentCue?.text ?? 'Waiting for a fresh view.',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: currentCue == null ? null : widget.onRepeat,
                        icon: const Icon(Icons.replay),
                        label: const Text('Repeat position'),
                      ),
                    ],
                  ),
                ),
              if (live && renderer != null)
                AspectRatio(
                  aspectRatio: 4 / 3,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(22),
                    child: ColoredBox(
                      color: ink,
                      child: RTCVideoView(
                        renderer,
                        objectFit:
                            RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                      ),
                    ),
                  ),
                )
              else
                InfoCard(
                  child: Row(
                    children: [
                      const Icon(
                        Icons.videocam_off_outlined,
                        size: 28,
                        color: teal,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          _opening ? 'Connecting…' : 'Camera is stopped',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              if (_issue != null)
                Text(_issue!, style: const TextStyle(color: Colors.red)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed:
                        _opening || !store.connected || store.settings.demo
                        ? null
                        : live
                        ? _stop
                        : _start,
                    icon: Icon(live ? Icons.stop : Icons.videocam_outlined),
                    label: Text(
                      live ? 'Stop live camera' : 'Start live camera',
                    ),
                  ),
                  OutlinedButton(
                    onPressed: store.sessionId == null ? null : _revoke,
                    child: const Text(
                      'Someone said no\nStop & delete',
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text(
                'The server covers detected faces before showing the preview, analyzing images, or saving them. Detection can miss people.',
              ),
              if (!store.settings.demo) ...[
                if (_supportsDistance && store.capabilities['depth_warning'] == true)
                  OutlinedButton(
                    onPressed: _opening || voiceActive ? null :
                        () => _openDepthPage(const DepthWarningPage()),
                    child: const Text('Obstacle warning test'),
                  ),
                const SizedBox(height: 12),
                DropdownButtonFormField<int>(
                  initialValue: _cameraHeight,
                  decoration: const InputDecoration(
                    labelText: 'Requested camera resolution',
                  ),
                  items: const [
                    DropdownMenuItem(value: 720, child: Text('1280 × 720')),
                    DropdownMenuItem(value: 480, child: Text('640 × 480')),
                  ],
                  onChanged: live || _opening
                      ? null
                      : (height) => setState(() => _cameraHeight = height!),
                ),
              ],
              if (live)
                if (_doorMonitorState case final state?)
                  Text(switch (state) {
                    'ready' => 'On-device door alerts ready',
                    'loading' => 'Loading door detector…',
                    _ => 'On-device door alerts unavailable',
                  }),
              if (live && renderer != null) ...[
                const SizedBox(height: 12),
                ValueListenableBuilder(
                  valueListenable: renderer,
                  builder: (context, video, _) => Text(
                    _protectedPreviewReady && video.width > 0 && video.height > 0
                        ? 'Protected preview ${video.width.toInt()} × ${video.height.toInt()}'
                        : 'Protected preview resolution unavailable',
                  ),
                ),
                if (_voiceAnswer?.json['description_provider'] is String)
                  Text(_voiceAnswer!.json['description_provider'] == 'azure'
                      ? 'Scene description by Azure Vision'
                      : 'Scene description by the local model'),
                if (_voiceTiming case final timing?) Text(timing),
                if (_voiceAnswer?.analysisId != null)
                  OutlinedButton(
                    onPressed: _checkingAnswerImage || voiceActive
                        ? null : _checkAnswerImageSize,
                    child: const Text('Check answer image resolution'),
                  ),
                if (_checkingAnswerImage || _answerImageSize != null)
                  Semantics(
                    liveRegion: true,
                    child: Text(_checkingAnswerImage
                        ? 'Checking answer image…'
                        : 'Answer image $_answerImageSize'),
                  ),
              ],
              if (!store.settings.demo)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Tap the preview to ask'),
                  subtitle: const Text(
                    'Tap the camera image to start recording, then tap it again to send.',
                  ),
                  value: store.tapPreviewToAsk,
                  onChanged: (enabled) =>
                      unawaited(store.setTapPreviewToAsk(enabled)),
                ),
              if (!kIsWeb &&
                  defaultTargetPlatform == TargetPlatform.android &&
                  (store.capabilities['voice_input'] == true ||
                      store.volumeTalkEnabled))
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    store.settings.language == 'fr'
                        ? 'Raccourci vocal Volume Plus'
                        : 'Hold Volume Up to find an object',
                  ),
                  subtitle: Text(
                    store.settings.language == 'fr'
                        ? 'Maintenez Volume Plus, dites le nom de l’objet, puis relâchez. Un appui court règle le volume.'
                        : 'Hold Volume Up, say the object name, then release. A short press changes volume.',
                  ),
                  value: store.volumeTalkEnabled,
                  onChanged: (enabled) =>
                      unawaited(store.setVolumeTalkEnabled(enabled)),
                ),
              if (store.settings.demo)
                OutlinedButton(
                  onPressed: store.loadExample,
                  child: const Text('Load labelled example'),
                ),
              const SizedBox(height: 12),
              DropdownButtonFormField<ScanMode>(
                isExpanded: true,
                initialValue: _mode,
                decoration: const InputDecoration(labelText: 'Capture mode'),
                items: const [
                  DropdownMenuItem(
                    value: ScanMode.describe,
                    child: Text('Describe'),
                  ),
                  DropdownMenuItem(
                    value: ScanMode.read,
                    child: Text('Read text'),
                  ),
                  DropdownMenuItem(
                    value: ScanMode.find,
                    child: Text('Find an object'),
                  ),
                ],
                onChanged: live || _opening
                    ? null
                    : (mode) => selectMode(mode!),
              ),
              const SizedBox(height: 12),
              Text(
                'Useful frames expire after ${store.capabilities['retention_minutes'] ?? 15} minutes, including bookmarks. No full video is recorded.',
              ),
            ],
          ),
        ),
        Section(
          'Latest observation',
          subtitle: 'From the most recent completed frame.',
          child: store.latest == null
              ? const EmptyState(
                  icon: Icons.image_outlined,
                  title: 'Waiting for a useful frame',
                  detail: 'Aim at a well-lit sign or object and hold the camera steady. AI can take several seconds.',
                )
              : ResultCard(
                  analysis: store.latest!,
                  onSave: store.latest!.isExample
                      ? null
                      : () => store.toggleSaved(store.latest!),
                  onSpeak: store.voiceOutput && !store.latest!.isExample
                      ? () => widget.onSpeak(store.latest!)
                      : null,
                  onAsk: () => widget.onAsk(store.latest!),
                ),
        ),
        const Text(
          'Research prototype. It cannot judge whether a route is safe. Use your usual mobility aid.',
        ),
      ],
    );
    if (!_canTalk || !store.voiceInput) return content;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onLongPressStart: (_) => _voiceButton.currentState?.beginHold(),
      onLongPressEnd: (_) => _voiceButton.currentState?.endHold(),
      child: content,
    );
  }
}
