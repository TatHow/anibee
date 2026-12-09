import 'package:anibee_ai_subs/anibee_ai_subs.dart';
import 'package:flutter/material.dart';

import '../services/ai_subs/ai_languages.dart';
import '../services/ai_subs/ai_subtitle_controller.dart';
import '../settings_store.dart';
import 'premium_picker.dart';
import 'settings_row.dart';

/// Settings → Player → AI SUBTITLES (2.6.0).
class AiSubtitleSettingsSection extends StatefulWidget {
  const AiSubtitleSettingsSection({
    super.key,
    required this.store,
    required this.secondaryText,
  });

  final SettingsStore store;
  final Color secondaryText;

  @override
  State<AiSubtitleSettingsSection> createState() =>
      _AiSubtitleSettingsSectionState();
}

class _AiSubtitleSettingsSectionState extends State<AiSubtitleSettingsSection> {
  final AnibeeAiSubs _ai = AnibeeAiSubs();
  AiCapabilities? _caps;
  String _capsFor = '';

  SettingsStore get store => widget.store;

  void _refreshCaps() {
    final String t = store.aiSubTargetOr;
    if (t == _capsFor) return;
    _capsFor = t;
    _ai.capabilities(t).then((AiCapabilities c) {
      if (mounted) setState(() => _caps = c);
    });
  }

  @override
  Widget build(BuildContext context) {
    _refreshCaps();
    final TextStyle trailing = TextStyle(
      color: widget.secondaryText,
      fontSize: 14,
    );
    final AiCapabilities? c = _caps;
    return SettingsSection(
      title: 'AI SUBTITLES',
      children: <Widget>[
        SettingsTile(
          title: 'Translate from',
          subtitle: 'Runs on your iPhone while you watch',
          trailing: Text(aiSourceLabel(store.aiSubSource), style: trailing),
          showChevron: true,
          onTap: () => pickAiSource(context, store),
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'Translate into',
          trailing: Text(aiLanguage(store.aiSubTargetOr).name, style: trailing),
          showChevron: true,
          onTap: () => pickAiTarget(context, store),
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'Translator',
          subtitle: c == null
              ? null
              : 'Apple Intelligence: ${c.foundationModelsLabel}'
                    '${c.fmAvailable && !c.fmSupportsTarget ? ' (not for this language yet)' : ''}'
                    ' · Apple Translate: ${c.appleTranslate ? 'yes' : 'needs iOS 18'}',
          trailing: Text(engineLabelShort(store.aiSubEngine), style: trailing),
          showChevron: true,
          onTap: () => pickAiEngine(context, store),
        ),
        const SettingsDivider(),
        SettingsTile(
          title: 'Show original line too',
          trailing: Switch(
            value: store.aiSubBilingual,
            onChanged: store.setAiSubBilingual,
          ),
        ),
      ],
    );
  }
}

String aiSourceLabel(String v) => switch (v) {
  'subs' => 'English subtitles',
  'audio' => 'Japanese audio',
  _ => 'Off',
};

String engineLabelShort(String v) => switch (v) {
  'fm' => 'Apple Intelligence',
  'apple' => 'Apple Translate',
  'google' => 'Google (online)',
  _ => 'Automatic',
};

Future<void> pickAiSource(BuildContext context, SettingsStore store) async {
  final String? picked = await showPremiumPicker<String>(
    context: context,
    title: 'Translate from',
    selected: store.aiSubSource,
    options: const <PremiumPickerOption<String>>[
      PremiumPickerOption<String>(value: 'off', label: 'Off'),
      PremiumPickerOption<String>(
        value: 'subs',
        label: 'English subtitles',
        subtitle: 'Fast and accurate timing. Uses the episode\'s English track.',
      ),
      PremiumPickerOption<String>(
        value: 'audio',
        label: 'Japanese audio',
        subtitle:
            'Listens to what is actually said, on the device. Slower, and '
            'recognition can miss words over music or effects.',
      ),
    ],
  );
  if (picked != null) await store.setAiSubSource(picked);
}

Future<void> pickAiTarget(BuildContext context, SettingsStore store) async {
  final String? picked = await showPremiumPicker<String>(
    context: context,
    title: 'Translate into',
    selected: store.aiSubTargetOr,
    options: <PremiumPickerOption<String>>[
      for (final AiLanguage l in kAiLanguages)
        PremiumPickerOption<String>(
          value: l.code,
          label: l.name,
          subtitle: l.nativeName == l.name ? null : l.nativeName,
        ),
    ],
  );
  if (picked != null) await store.setAiSubTarget(picked);
}

Future<void> pickAiEngine(BuildContext context, SettingsStore store) async {
  final String? picked = await showPremiumPicker<String>(
    context: context,
    title: 'Translator',
    selected: store.aiSubEngine,
    options: <PremiumPickerOption<String>>[
      const PremiumPickerOption<String>(
        value: 'auto',
        label: 'Automatic',
        subtitle:
            'Apple Intelligence when this iPhone has it, else Apple Translate, '
            'else Google online.',
      ),
      PremiumPickerOption<String>(
        value: 'fm',
        label: engineLabel('fm'),
        subtitle:
            'Understands context and follows the show\'s glossary. iOS 26, '
            'iPhone 15 Pro or newer.',
      ),
      PremiumPickerOption<String>(
        value: 'apple',
        label: engineLabel('apple'),
        subtitle:
            'Offline after a one-time language download. Line by line, kanji '
            'names from the glossary are kept.',
      ),
      PremiumPickerOption<String>(
        value: 'google',
        label: engineLabel('google'),
        subtitle: 'Needs internet. No glossary.',
      ),
    ],
  );
  if (picked != null) await store.setAiSubEngine(picked);
}
