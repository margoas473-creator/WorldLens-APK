import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'models.dart';

class ApiException implements Exception {
  ApiException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => message;
}

class WorldApi {
  WorldApi(this.settings, {http.Client? client})
    : _client = client ?? http.Client();
  AppSettings settings;
  final http.Client _client;
  void updateSettings(AppSettings value) => settings = value;
  Map<String, String> get _headers => {
    'Authorization': 'Bearer ${settings.token}',
  };
  Uri _uri(String path) =>
      Uri.parse('${settings.baseUrl.replaceAll(RegExp(r'/+$'), '')}$path');
  dynamic _decode(http.Response response) {
    if (response.statusCode >= 400) {
      var message = 'Request failed (${response.statusCode}).';
      try {
        final body = jsonDecode(response.body) as Json;
        if (body['detail'] is String) message = body['detail'] as String;
      } catch (_) {
        /* Keep a safe generic message. */
      }
      throw ApiException(message, status: response.statusCode);
    }
    return response.body.isEmpty
        ? null
        : jsonDecode(utf8.decode(response.bodyBytes));
  }

  Future<dynamic> _get(String path) async => _decode(
    await _client
        .get(_uri(path), headers: _headers)
        .timeout(const Duration(seconds: 15)),
  );
  Future<Json> _post(String path, Json body) async => _decode(
    await _client
        .post(
          _uri(path),
          headers: {..._headers, 'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 210)),
  ) as Json;
  Future<List<List<double>>> depthBoxes(
    String session,
    String target,
    int rotation,
    List<Uint8List> images,
  ) async {
    final request =
        http.MultipartRequest('POST', _uri('/sessions/$session/depth-target'))
          ..headers.addAll(_headers)
          ..fields.addAll({'target': target, 'rotation': rotation.toString()});
    for (final image in images) {
      request.files.add(
        http.MultipartFile.fromBytes('images', image, filename: 'frame.jpg'),
      );
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 8));
    final result = _decode(response) as Json;
    return (result['boxes'] as List)
        .map((b) => (b as List).map((n) => (n as num).toDouble()).toList())
        .toList();
  }

  Future<bool> signupAvailable() async =>
      (await _get('/auth/mode'))['signup_enabled'] == true;

  Future<void> register(String username, String password) async {
    await _post('/auth/register', {'username': username, 'password': password});
  }

  Future<String> compareNotice(
    String session,
    String id,
    String key,
    String action,
    String language,
  ) async =>
      (await _post('/sessions/$session/notices', {
            'analysis_id': id,
            'name': key,
            'action': action,
            'language': language == 'fr' ? 'fr' : 'en',
          }))['answer']
          as String;

  Future<Json> status() async => await _get('/status') as Json;
  Future<String> signIn(String username, String password) async =>
      (await _post('/auth/login', {
            'username': username,
            'password': password,
          }))['access_token']
          as String;
  Future<void> signOut() async {
    _decode(
      await _client
          .post(_uri('/auth/logout'), headers: _headers)
          .timeout(const Duration(seconds: 15)),
    );
  }

  Future<String> session() async =>
      (await _post('/sessions', {}))['id'] as String;
  Future<Json> consent(
    String id,
    bool allow,
    bool cloud, {
    bool shareWithAdmin = false,
    String version = '2026-10-v1',
  }) => _post('/sessions/$id/consent', {
    'decision': allow ? 'allow' : 'deny',
    if (shareWithAdmin) 'admin_view_allowed': true,
    'cloud_allowed': cloud,
    'version': version,
  });
  Future<Json> signConsent(String id, String version, bool cloud) => _post(
    '/sessions/$id/consent',
    {'decision': 'allow', 'cloud_allowed': cloud, 'version': version},
  );
  Future<Json> ice(String id) async => await _get('/sessions/$id/ice') as Json;

  Future<Json> readSign(String id, Uint8List image) => _readSign(id, image);

  Future<Json> readSignWithVoice(String id, Uint8List image, String language) =>
      _readSign(id, image, voiceLanguage: language);

  Future<Json> _readSign(
    String id,
    Uint8List image, {
    String? voiceLanguage,
  }) async {
    final request =
        http.MultipartRequest('POST', _uri('/sessions/$id/read-sign'))
          ..headers.addAll(_headers)
          ..fields.addAll(
            voiceLanguage == null
                ? {}
                : {
                    'voice_language': voiceLanguage == 'fr' ? 'fr' : 'en',
                    'chirp': 'true',
                  },
          )
          ..files.add(
            http.MultipartFile.fromBytes('image', image, filename: 'sign.jpg'),
          );
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 90));
    return _decode(response) as Json;
  }

  Future<Json> sessionInfo(String id) async =>
      await _get('/sessions/$id') as Json;
  Future<Json> stopSession(String id) => _post('/sessions/$id/stop', {});
  Future<Json> revokeSession(String id) async => _decode(
    await _client
        .delete(_uri('/sessions/$id'), headers: _headers)
        .timeout(const Duration(seconds: 30)),
  ) as Json;
  Future<Json> offer(
    String id, String sdp, ScanRequest scan, {
    bool shareQuestionAudio = false,
    bool receiveAdminAudio = false,
  }) =>
      _post('/sessions/$id/webrtc', {
        'type': 'offer',
        'sdp': sdp,
        'role': 'publisher',
        if (shareQuestionAudio) 'share_question_audio': true,
        if (receiveAdminAudio) 'receive_admin_audio': true,
        'options': {
          'language': settings.language,
          'mode': scan.mode.name,
          'target': scan.target,
        },
      });

  Future<void> sendEmergency(String id) async {
    _decode(await _client
        .post(_uri('/sessions/$id/emergency'), headers: _headers)
        .timeout(const Duration(seconds: 8)));
  }

  Future<void> pushQuestionAudio(
    String id, Uint8List bytes, Future<void> abort,
  ) async {
    final request = http.AbortableRequest(
      'PUT', _uri('/sessions/$id/live-question-audio'), abortTrigger: abort,
    )
      ..headers.addAll({..._headers, 'Content-Type': 'application/octet-stream'})
      ..bodyBytes = bytes;
    final response = await _client.send(request);
    await response.stream.drain<void>();
  }
  Future<Json> protectedPreviewOffer(String id, String sdp) =>
      _post('/sessions/$id/webrtc', {
        'type': 'offer',
        'sdp': sdp,
        'role': 'viewer',
      });
  Future<List<Analysis>> recent(String sessionId) async {
    final data = await _get(
      '/history?session_id=$sessionId&recent=true&limit=30',
    ) as Json;
    return (data['items'] as List).map((e) => Analysis(e as Json)).toList();
  }

  Future<List<Analysis>> recentMemoryPage(String sessionId, int offset) async {
    final data = await _get(
      '/history?session_id=$sessionId&recent=true&limit=100&offset=$offset',
    ) as Json;
    return (data['items'] as List).map((e) => Analysis(e as Json)).toList();
  }

  Future<Answer> askSession(
    String sessionId, String question, {String? language, String sourceScope = 'auto'}
  ) async => Answer(
    await _post('/questions', {
      'session_id': sessionId,
      'question': question,
      'language': language ?? settings.language,
      'source_scope': sourceScope,
      'recent_seconds': 300,
    }),
  );

  Future<Answer> askMemory(String sessionId, String question, {String? language}) async => Answer(
    await _post('/questions', {
      'session_id': sessionId,
      'question': question,
      'language': language ?? settings.language,
      'recent_seconds': 300,
      'source_scope': 'memory',
    }),
  );
  Future<Answer> askCurrentScene(String sessionId, String question, {String? language}) async =>
      Answer(
        await _post('/questions', {
          'session_id': sessionId,
          'question': question,
          'language': language ?? settings.language,
          'current_scene': true,
          'source_scope': 'live',
        }),
      );
  Future<List<Answer>> questions(String sessionId) async {
    final data = await _get('/sessions/$sessionId/questions') as Json;
    return (data['items'] as List).map((item) => Answer(item as Json)).toList();
  }

  Future<Json> questionSpeechWithVoice(
    String questionId, {
    String? language,
    bool azureSpeech = false,
  }) => _post(
    azureSpeech ? '/speech-text?azure_speech=true' : '/speech-text?chirp=true',
    {'question_id': questionId, 'language': language ?? settings.language},
  ).timeout(const Duration(seconds: 9));

  Future<String> speechText({
    String? analysisId,
    String? questionId,
    String? language,
    String style = 'full',
    List<String> excludeFingerprints = const [],
  }) async =>
      (await _post('/speech-text', {
            'analysis_id': analysisId,
            'question_id': questionId,
            'language': language ?? settings.language,
            'style': style,
            'exclude_fingerprints': excludeFingerprints,
          }))['text']
          as String;

  Future<Analysis> upload(
    Uint8List image, {
    required String sessionId,
    required String requestId,
    required int sequence,
    required DateTime capturedAt,
    ScanRequest scan = const ScanRequest(),
  }) async {
    final request = http.MultipartRequest('POST', _uri('/analyses'))
      ..headers.addAll(_headers)
      ..fields.addAll({
        'session_id': sessionId,
        'request_id': requestId,
        'sequence': '$sequence',
        'captured_at': capturedAt.toUtc().toIso8601String(),
        'language': settings.language,
        'scan_mode': scan.mode.name,
        'target': scan.target.trim(),
        'traffic_signals': settings.trafficSignals.toString(),
      })
      ..files.add(
        http.MultipartFile.fromBytes('image', image, filename: 'capture.jpg'),
      );
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 30));
    return Analysis(_decode(response) as Json);
  }

  Future<Analysis?> waitForAnalysis(
    Analysis job, {
    required bool Function() active,
    void Function(String)? onProgress,
  }) async {
    final deadline = DateTime.now().add(const Duration(minutes: 4));
    while (active() && (job.status == 'queued' || job.status == 'running')) {
      onProgress?.call(
        job.status == 'queued'
            ? 'Waiting for analysis…'
            : 'Analyzing the photo…',
      );
      if (DateTime.now().isAfter(deadline)) {
        throw ApiException('Analysis timed out. Try the photo again.');
      }
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!active()) return null;
      job = await analysis(job.id);
    }
    if (!active()) return null;
    if (job.status != 'completed') {
      throw ApiException(job.json['error'] as String? ?? 'Analysis failed.');
    }
    return job;
  }

  Future<Analysis> analysis(String id) async =>
      Analysis(await _get('/analyses/$id') as Json);
  Future<Uint8List> image(String id) async {
    final r = await _client
        .get(_uri('/analyses/$id/image'), headers: _headers)
        .timeout(const Duration(seconds: 20));
    if (r.statusCode >= 400) _decode(r);
    return r.bodyBytes;
  }

  Future<Analysis> save(String id, bool saved) async {
    final r = await _client
        .patch(
          _uri('/analyses/$id'),
          headers: {..._headers, 'Content-Type': 'application/json'},
          body: jsonEncode({'saved': saved}),
        )
        .timeout(const Duration(seconds: 15));
    return Analysis(_decode(r) as Json);
  }

  Future<List<Analysis>> history(String query) =>
      _history(query, recent: false);
  Future<List<Analysis>> recentHistory(String query) =>
      _history(query, recent: true);

  Future<List<Analysis>> _history(String query, {required bool recent}) async {
    final data = await _get(
      '/history?limit=100&recent=$recent&q=${Uri.encodeQueryComponent(query)}',
    ) as Json;
    return (data['items'] as List).map((e) => Analysis(e as Json)).toList();
  }

  Future<void> delete(String id) async {
    _decode(
      await _client
          .delete(_uri('/analyses/$id'), headers: _headers)
          .timeout(const Duration(seconds: 15)),
    );
  }

  Future<Answer> ask(String id, String question, {String? language}) async => Answer(
    await _post('/questions', {
      'analysis_id': id,
      'question': question,
      'language': language ?? settings.language,
    }),
  );
  Future<VoiceTranscript> transcribe(
    Uint8List bytes, {
    required String sessionId,
    required String fallbackLanguage,
    bool detectLanguage = false,
    bool azureSpeech = false,
  }) async {
    final request = http.MultipartRequest('POST', _uri('/transcriptions'))
      ..headers.addAll(_headers)
      ..fields['language'] = fallbackLanguage
      ..fields['detect_language'] = detectLanguage.toString()
      ..fields['azure_speech'] = azureSpeech.toString()
      ..fields['session_id'] = sessionId
      ..files.add(
        http.MultipartFile.fromBytes('audio', bytes, filename: 'question.wav'),
      );
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 210));
    final data = _decode(response) as Json;
    final language = data['language'];
    return (
      text: data['text'] as String,
      language: language is String && ['en', 'fr', 'ar'].contains(language)
          ? language
          : fallbackLanguage,
    );
  }

  Future<Uint8List> speech({
    String? analysisId,
    String? questionId,
    String? language,
    String style = 'full',
    List<String> excludeFingerprints = const [],
  }) async {
    final r = await _client
        .post(
          _uri('/speech'),
          headers: {..._headers, 'Content-Type': 'application/json'},
          body: jsonEncode({
            'analysis_id': analysisId,
            'question_id': questionId,
            'language': language ?? settings.language,
            'style': style,
            'exclude_fingerprints': excludeFingerprints,
          }),
        )
        .timeout(const Duration(seconds: 210));
    if (r.statusCode >= 400) _decode(r);
    return r.bodyBytes;
  }

  void close() => _client.close();
}
