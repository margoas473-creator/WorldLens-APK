import 'models.dart';

enum CommandKind { scan, read, find, gallery, distance, repeat, stop, unknown }

class VoiceCommand {
  const VoiceCommand(this.kind, {this.target = ''});
  final CommandKind kind;
  final String target;
  ScanRequest get scan => ScanRequest(
    mode: kind == CommandKind.find
        ? ScanMode.find
        : kind == CommandKind.read
        ? ScanMode.read
        : ScanMode.describe,
    target: target,
  );

  static String normalize(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[\u064B-\u065F\u0670]'), '')
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll('ى', 'ي')
      .replaceAll('é', 'e')
      .replaceAll('è', 'e')
      .replaceAll('ê', 'e')
      .replaceAll('à', 'a')
      .replaceAll('ù', 'u')
      .replaceAll('ç', 'c')
      .replaceAll('’', "'")
      .replaceAll(RegExp(r'[.!?؟،,:;]+$'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static bool readsLatestMemory(String text) => const {
    'read my memory',
    'read memory',
    'what is in memory',
    "what's in memory",
    'read the latest capture',
    'describe the last capture',
    'describe the last photo',
    'describe my latest saved capture',
    'lis ma memoire',
    'decris la derniere photo',
    'اقرا الذاكرة',
    'صف اخر صورة',
  }.contains(normalize(text));

  static bool asksForMemoryOverview(String text) => readsLatestMemory(text) ||
      const {
        'what did i see earlier',
        'what was in front of me earlier',
        'describe what i saw earlier',
        "qu'est-ce que j'ai vu tout a l'heure",
        'شو شفت قبل شوي',
      }.contains(normalize(text));

  static const _photoRequests = [
    'analyze photo',
    'analyze a photo',
    'analyze this photo',
    'take a photo',
    'take a photo and describe it',
    'analyse la photo',
    'حلل الصورة',
  ];

  static String _requestText(String value) => normalize(value)
      .replaceFirst(RegExp(r'^(?:please|can you|could you|peux-tu)\s+'), '')
      .replaceFirst(RegExp(r',?\s+please$'), '');

  static bool asksForSceneOverview(String value) =>
      parse(value).kind == CommandKind.scan &&
      !_photoRequests.contains(_requestText(value));

  static String memoryQuestionText(String value) => _requestText(value)
      .replaceFirst(RegExp(r'^(?:earlier|previously)[, ]+'), '')
      .replaceFirst(RegExp(r'\s+(?:from before|earlier|previously|before|back there|i (?:just )?(?:passed|saw|walked past)|que je viens de (?:passer|voir))$'), '');

  static bool refersToMemory(String value) {
    final text = _requestText(value);
    return RegExp(
      r"\b(?:earlier|previous|the last|ago|i (?:just )?(?:saw|passed|walked past)|previously|saved|remember|recall|memory|avant|dernier|derniere|tout a l.heure|j.ai vu|je viens de (?:passer|voir)|enregistree?|memoire)\b|"
      r"\b(?:where (?:was|were)|ou etai(?:t|ent)|what did (?:i|we|you) see)\b|"
      r"^(?:did i (?:see|pass(?:ed)?(?: by| past)?|walk(?:ed)? (?:by|past))\b|"
      r"(?:what|which words?|what text) (?:was|were) (?:written|printed)\b|what did .+ (?:say|read)(?:\s|$)|"
      r"(?:qu.est-ce qui|qu.etait-il|que) (?:etait )?ecrit\b|que disait\b|(?:ai-je|est-ce que j.ai) (?:vu|passe)\b)|"
      r'قبل شوي|من شوي|من قبل|الصورة السابقة|الصورة اللي قبل|اخر صورة|اللافتة السابقة|^(?:شو|ماذا|ما) كان مكتوب|^هل (?:رايت|مررت)',
    ).hasMatch(text);
  }

  static VoiceCommand parse(String value) {
    final text = _requestText(value);
    const commands = {
      CommandKind.scan: [
        'scan',
        'scan now',
        ..._photoRequests,
        'describe',
        'describe the scene',
        'describe this image',
        'describe this photo',
        'describe what you see',
        'describe surroundings',
        'describe my surroundings',
        'describe what is in front of me',
        'what is in front of me',
        "what's in front of me",
        'whats in front of me',
        "what's infront of me",
        'what is infront of me',
        "what's in front of me right now",
        'what is in front of me right now',
        'what do you see in front of me',
        'what do you see',
        'describe what you see in front of me',
        'decris',
        'decris la scene',
        'decris les alentours',
        'scanner',
        'صف',
        'صف المشهد',
        'وصف المشهد',
        'صف المكان',
        'شو قدامي',
        'شو في قدامي',
        'شو في امامي',
        'ما الذي امامي',
        "qu'est-ce qu'il y a devant moi",
        "qu'est ce qu'il y a devant moi",
      ],
      CommandKind.read: [
        'read',
        'read this',
        'read the text',
        'read the sign',
        'read this sign',
        'what does this sign say',
        'lis',
        'lis ceci',
        'lis le texte',
        'lis le panneau',
        'اقرا',
        'اقرا النص',
        'اقرا اللافتة',
        'اقرا هذا',
      ],
      CommandKind.distance: [
        'measure distance',
        'measure the distance',
        'how far away is this',
        'how far is this',
        'how far away is that',
        'how far away is it',
        'how far is it',
        'mesure la distance',
        'a quelle distance est-ce',
        "c'est a quelle distance",
      ],
      CommandKind.gallery: [
        'open the gallery',
        'choose a photo from my gallery',
        'analyze a photo from my gallery',
        'analyse une photo de ma galerie',
        'ouvre la galerie',
      ],
      CommandKind.repeat: [
        'repeat',
        'repeat that',
        'repete',
        'repete ca',
        'كرر',
        'عيد',
        'اعد الوصف',
      ],
      CommandKind.stop: [
        'stop',
        'stop speaking',
        'stop talking',
        'arrete',
        'arrete de parler',
        'توقف',
        'توقف عن الكلام',
        'وقف',
        'وقف الحكي',
        'اسكت',
      ],
    };
    for (final entry in commands.entries) {
      if (entry.value.contains(text)) return VoiceCommand(entry.key);
    }
    // Anchored verbs prevent incidental words in questions becoming commands.
    final find = RegExp(
      r"^(?:find(?: for)?|look for|where is|where are|where's|trouve|cherche|ou est|ou sont|ابحث عن|دور علي|دور على|وين|اين)\s+(.+)$",
    ).firstMatch(text);
    if (find != null) {
      final target = find.group(1)!.trim();
      if (target.isNotEmpty && target.length <= 80) {
        return VoiceCommand(CommandKind.find, target: target);
      }
    }
    return const VoiceCommand(CommandKind.unknown);
  }
}
