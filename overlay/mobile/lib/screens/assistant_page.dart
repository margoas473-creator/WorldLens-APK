import 'package:flutter/material.dart';

import '../models.dart';
import '../store.dart';
import '../widgets.dart';
import '../voice_input.dart';

class AssistantPage extends StatefulWidget {
  const AssistantPage({
    super.key,
    required this.store,
    required this.onSpeak,
    this.onStopSpeech,
    this.openLive,
    this.openPhoto,
    this.active = true,
  });
  final AppStore store;
  final void Function(Answer) onSpeak;
  final VoidCallback? onStopSpeech, openLive, openPhoto;
  final bool active;
  @override
  State<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends State<AssistantPage> {
  final _text = TextEditingController();
  bool _voiceActive = false;
  String _questionScope = 'auto';
  AppStore get store => widget.store;
  @override
  void didUpdateWidget(AssistantPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) _voiceActive = false;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  VoiceTranscript? _recordedQuestion;

  @override
  Widget build(BuildContext context) {
    final source = store.selected;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Section(
          'Ask a question',
          subtitle: 'Use the current camera, search recent memory, or choose an image.',
          child: source == null
              ? const EmptyState(
                  icon: Icons.add_a_photo_outlined,
                  title: 'Ask about recent memory',
                  detail: 'After a consented live session, ask what you saw in the last five minutes.',
                )
              : InfoCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        source.isDemo ? 'DEMO EXAMPLE' : 'SELECTED CAPTURE',
                        style: const TextStyle(
                          color: teal,
                          fontWeight: FontWeight.w800,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(captureTime(source.capturedAt)),
                      const SizedBox(height: 10),
                      Text(
                        source.description,
                        maxLines: 5,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
        ),
        if (source == null && !store.consented && store.connected)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: widget.openLive,
                  icon: const Icon(Icons.videocam_outlined),
                  label: const Text('Open live camera'),
                ),
                if (widget.openPhoto != null)
                  OutlinedButton.icon(
                    onPressed: widget.openPhoto,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: const Text('Choose a saved photo'),
                  ),
              ],
            ),
          ),
        if (source != null && store.consented)
          OutlinedButton(
            onPressed: () {
              store.useRecentMemory();
              setState(() => _questionScope = 'memory');
            },
            child: const Text('Search recent memory instead'),
          ),
        if (source == null && store.consented)
          DropdownButtonFormField<String>(
            initialValue: _questionScope,
            decoration: const InputDecoration(labelText: 'Question source'),
            items: [
              const DropdownMenuItem(value: 'auto', child: Text('Automatic')),
              DropdownMenuItem(
                value: 'live',
                enabled: store.streaming && store.capabilities['live_voice_commands'] == true,
                child: const Text('Current camera'),
              ),
              const DropdownMenuItem(value: 'memory', child: Text('Recent memory')),
            ],
            onChanged: store.asking || _voiceActive
                ? null
                : (value) => setState(() => _questionScope = value ?? 'auto'),
          ),
        TextField(
          controller: _text,
          onChanged: (text) {
            if (text.trim().isEmpty) _recordedQuestion = null;
          },
          enabled: (source != null || store.consented) && !store.asking,
          minLines: 2,
          maxLines: 5,
          maxLength: 1000,
          decoration: const InputDecoration(
            labelText: 'Your question',
            hintText: 'What does the sign say?',
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed:
              (source != null || store.consented) &&
                  !store.asking &&
                  !_voiceActive
              ? () => store.ask(
                    _text.text,
                    language: _recordedQuestion?.language,
                    sourceScope: _questionScope,
                  )
              : null,
          icon: const Icon(Icons.arrow_upward),
          label: Text(store.asking ? 'Asking AI…' : 'Ask AI'),
        ),
        const SizedBox(height: 10),
        if (widget.active)
          VoiceInputButton(
            store: store,
            enabled: store.consented,
            label: 'Record a question',
            beforeRecording: widget.onStopSpeech,
            onActivity: (value) {
              if (mounted) setState(() => _voiceActive = value);
            },
            onTranscript: (value) async {
              if (mounted) {
                _recordedQuestion = value;
                _text.text = value.text;
              }
            },
          ),
        const SizedBox(height: 8),
        Text(
          store.voiceInput ? 'Review the transcript, then tap Ask AI.' : 'Voice input becomes available after permission is granted and local speech models are installed. You can type above.',
          style: const TextStyle(fontSize: 13),
        ),
        if (store.asking || _voiceActive)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: LinearProgressIndicator(),
          ),
        if (store.answer != null)
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: Section(
              'AI answer',
              child: InfoCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      store.answer!.question,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 12),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        store.answer!.text,
                        style: const TextStyle(fontSize: 18, height: 1.5),
                      ),
                    ),
                    if (store.answer!.capturedAt != null)
                      Text(
                        'Evidence: ${captureTime(store.answer!.capturedAt!)}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    if (store.answer!.json['outcome'] == 'needs_selection')
                      for (final candidate in (store.answer!.json['candidates'] as List? ?? const []))
                        if (candidate is Map && candidate['id'] is String)
                          OutlinedButton(
                            onPressed: store.asking
                                ? null
                                : () => store.chooseMemoryCandidate(candidate['id'] as String),
                            child: Text(
                              '${candidate['description'] ?? 'Recorded photo'} · ${candidate['captured_at'] ?? ''}',
                            ),
                          ),
                    if (store.voiceOutput && store.answer!.id != 'demo')
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: OutlinedButton.icon(
                          onPressed: () => widget.onSpeak(store.answer!),
                          icon: const Icon(Icons.volume_up_outlined),
                          label: const Text('Read answer'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
