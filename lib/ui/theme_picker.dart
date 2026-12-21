// Settings → Theme: the theme row, the picker with the built-in and saved
// themes, and the editor where a user builds their own five-colour theme with
// a live preview and a contrast warning.
//
// A part of the shell library so the picker uses the same `context.ui` tokens,
// text styles and `_ThemeRow` placement as every other Settings row.

part of '../main_ui.dart';

/// The Settings row that opens the theme picker.
const Key kNexusThemeRow = Key('nexus-theme-row');

/// The 40dp swatch on that row, and the whole row as its tap target.
const Key kNexusThemeSwatch = Key('nexus-theme-swatch');
const Key kNexusPickTheme = Key('nexus-pick-theme');

/// The picker dialog, its "Create your own theme" button, and the editor
/// fields and actions.
const Key kNexusThemePicker = Key('nexus-theme-picker');
const Key kNexusCreateTheme = Key('nexus-create-theme');
const Key kNexusThemeNameField = Key('nexus-theme-name');
const Key kNexusThemeHexBackground = Key('nexus-theme-hex-background');
const Key kNexusThemeHexSurface = Key('nexus-theme-hex-surface');
const Key kNexusThemeHexPrimary = Key('nexus-theme-hex-primary');
const Key kNexusThemeHexAccent = Key('nexus-theme-hex-accent');
const Key kNexusThemeHexText = Key('nexus-theme-hex-text');
const Key kNexusThemeSave = Key('nexus-theme-save');
const Key kNexusThemeError = Key('nexus-theme-error');
const Key kNexusThemeWarning = Key('nexus-theme-warning');
const Key kNexusThemeContrastOk = Key('nexus-theme-contrast-ok');
const Key kNexusThemeDeleteConfirm = Key('nexus-theme-delete-confirm');
const Key kNexusThemeDeleteCancel = Key('nexus-theme-delete-cancel');

/// The live preview panel and its parts, so tests can read the painted
/// colours directly.
const Key kNexusThemeEditorPreview = Key('nexus-theme-editor-preview');
const Key kNexusThemePreviewCard = Key('nexus-theme-preview-card');
const Key kNexusThemePreviewPrimaryButton = Key(
  'nexus-theme-preview-primary-button',
);
const Key kNexusThemePreviewAccentBadge = Key(
  'nexus-theme-preview-accent-badge',
);
const Key kNexusThemePreviewInput = Key('nexus-theme-preview-input');
const Key kNexusThemePreviewBubbleMine = Key(
  'nexus-theme-preview-bubble-mine',
);
const Key kNexusThemePreviewBubbleTheirs = Key(
  'nexus-theme-preview-bubble-theirs',
);

Key nexusThemeOptionKey(String id) => ValueKey<String>('nexus-theme-option-$id');
Key nexusThemeEditKey(String id) => ValueKey<String>('nexus-theme-edit-$id');
Key nexusThemeDeleteKey(String id) =>
    ValueKey<String>('nexus-theme-delete-$id');

/// The leading mark of the Theme row and every picker option: one rounded
/// tile made of the theme's own background, surface, text, primary and accent.
class _ThemeSwatch extends StatelessWidget {
  const _ThemeSwatch({super.key, required this.theme});

  final NexusThemeSpec theme;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 40,
      height: 40,
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: theme.background,
        borderRadius: const BorderRadius.all(NexusLayout.tile),
        border: Border.all(color: theme.primary.withValues(alpha: 0.6)),
      ),
      child: Column(
        children: <Widget>[
          Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                color: theme.surface,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Container(
                      height: 3,
                      decoration: BoxDecoration(
                        color: theme.text,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: theme.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 3),
          Container(
            height: 4,
            decoration: BoxDecoration(
              color: theme.primary,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ],
      ),
    );
  }
}

/// The Theme row in Settings: what is painted now, and the way into the picker.
class _ThemeRow extends StatelessWidget {
  const _ThemeRow({
    required this.selected,
    required this.customThemes,
    required this.onSelected,
    required this.onCustomSaved,
    required this.onCustomDeleted,
  });

  final NexusThemeSpec selected;
  final List<NexusThemeSpec> customThemes;
  final ValueChanged<NexusThemeSpec>? onSelected;
  final ValueChanged<NexusThemeSpec>? onCustomSaved;
  final ValueChanged<String>? onCustomDeleted;

  Future<void> _open(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => _ThemePickerDialog(
        selected: selected,
        customThemes: customThemes,
        onSelected: onSelected,
        onCustomSaved: onCustomSaved,
        onCustomDeleted: onCustomDeleted,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    final bool interactive =
        onSelected != null ||
        onCustomSaved != null ||
        onCustomDeleted != null;
    return Padding(
      key: kNexusThemeRow,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
      child: Semantics(
        container: true,
        button: true,
        label: 'Theme. ${selected.name}. Opens the theme picker.',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: kNexusPickTheme,
            onTap: interactive ? () => _open(context) : null,
            borderRadius: const BorderRadius.all(NexusLayout.tile),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 64),
              child: Row(
                children: <Widget>[
                  _ThemeSwatch(key: kNexusThemeSwatch, theme: selected),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          'Theme',
                          style: NexusType.rowTitle(
                            c,
                          ).copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${selected.name} · ${selected.builtIn ? 'built-in' : 'custom'} · choose theme',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NexusType.rowMeta(c),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: c.textMuted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The theme picker: built-in themes, the user's saved themes, and the way to
/// create one. Picking a theme applies it and closes the picker.
class _ThemePickerDialog extends StatefulWidget {
  const _ThemePickerDialog({
    required this.selected,
    required this.customThemes,
    required this.onSelected,
    required this.onCustomSaved,
    required this.onCustomDeleted,
  });

  final NexusThemeSpec selected;
  final List<NexusThemeSpec> customThemes;
  final ValueChanged<NexusThemeSpec>? onSelected;
  final ValueChanged<NexusThemeSpec>? onCustomSaved;
  final ValueChanged<String>? onCustomDeleted;

  @override
  State<_ThemePickerDialog> createState() => _ThemePickerDialogState();
}

class _ThemePickerDialogState extends State<_ThemePickerDialog> {
  late String _selectedId = widget.selected.id;
  late final List<NexusThemeSpec> _custom = List<NexusThemeSpec>.of(
    widget.customThemes,
  );

  NexusThemeSpec get _selectedTheme {
    for (final NexusThemeSpec theme in NexusThemes.builtIn) {
      if (theme.id == _selectedId) return theme;
    }
    for (final NexusThemeSpec theme in _custom) {
      if (theme.id == _selectedId) return theme;
    }
    return NexusThemes.defaultTheme;
  }

  void _choose(NexusThemeSpec theme) {
    widget.onSelected?.call(theme);
    Navigator.of(context).pop();
  }

  Future<void> _openEditor(NexusThemeSpec? existing) async {
    final NexusThemeSpec? saved = await showDialog<NexusThemeSpec>(
      context: context,
      builder: (BuildContext dialogContext) => _ThemeEditorDialog(
        initial: existing,
        seed: existing ?? _selectedTheme,
      ),
    );
    if (saved == null || !mounted) return;
    setState(() {
      final int index = _custom.indexWhere(
        (NexusThemeSpec theme) => theme.id == saved.id,
      );
      final bool isNew = index < 0;
      if (isNew) {
        _custom.add(saved);
      } else {
        _custom[index] = saved;
      }
      if (isNew || _selectedId == saved.id) _selectedId = saved.id;
    });
    widget.onCustomSaved?.call(saved);
  }

  Future<void> _delete(NexusThemeSpec theme) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final NexusUiColors c = dialogContext.ui;
        return AlertDialog(
          insetPadding: nexusDialogInsetPadding(dialogContext),
          backgroundColor: c.surface,
          title: Text('Delete ${theme.name}?', style: NexusType.rowTitle(c)),
          content: Text(
            'This theme is removed from this device.',
            style: NexusType.rowMeta(c).copyWith(color: c.textStrong),
          ),
          actions: <Widget>[
            TextButton(
              key: kNexusThemeDeleteCancel,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              key: kNexusThemeDeleteConfirm,
              style: TextButton.styleFrom(foregroundColor: c.danger),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;
    setState(() {
      _custom.removeWhere((NexusThemeSpec item) => item.id == theme.id);
      if (_selectedId == theme.id) {
        _selectedId = NexusThemes.defaultTheme.id;
      }
    });
    widget.onCustomDeleted?.call(theme.id);
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    return AlertDialog(
      key: kNexusThemePicker,
      insetPadding: nexusDialogInsetPadding(context),
      backgroundColor: c.surface,
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
      contentPadding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      actionsPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      title: Text(
        'Choose theme',
        style: NexusType.rowTitle(c).copyWith(fontSize: 18, fontWeight: FontWeight.w600),
      ),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (final NexusThemeSpec theme in NexusThemes.builtIn)
                _ThemeOptionTile(
                  theme: theme,
                  selected: theme.id == _selectedId,
                  onTap: () => _choose(theme),
                ),
              if (_custom.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                  child: Text('Your themes', style: NexusType.section(c)),
                ),
                for (final NexusThemeSpec theme in _custom)
                  _ThemeOptionTile(
                    theme: theme,
                    selected: theme.id == _selectedId,
                    onTap: () => _choose(theme),
                    onEdit: () => unawaited(_openEditor(theme)),
                    onDelete: () => unawaited(_delete(theme)),
                  ),
              ],
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: kNexusCreateTheme,
                onPressed: widget.onCustomSaved == null
                    ? null
                    : () => unawaited(_openEditor(null)),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('Create your own theme'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _ThemeOptionTile extends StatelessWidget {
  const _ThemeOptionTile({
    required this.theme,
    required this.selected,
    required this.onTap,
    this.onEdit,
    this.onDelete,
  });

  final NexusThemeSpec theme;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected ? c.accent.withValues(alpha: 0.12) : Colors.transparent,
        borderRadius: const BorderRadius.all(NexusLayout.tile),
        child: InkWell(
          key: nexusThemeOptionKey(theme.id),
          onTap: onTap,
          borderRadius: const BorderRadius.all(NexusLayout.tile),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
            child: Row(
              children: <Widget>[
                _ThemeSwatch(theme: theme),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        theme.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NexusType.rowTitle(
                          c,
                        ).copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        theme.builtIn ? 'Built-in theme' : 'Custom theme',
                        style: NexusType.rowMeta(c),
                      ),
                    ],
                  ),
                ),
                if (onEdit != null)
                  IconButton(
                    key: nexusThemeEditKey(theme.id),
                    tooltip: 'Edit ${theme.name}',
                    visualDensity: VisualDensity.compact,
                    onPressed: onEdit,
                    icon: Icon(
                      Icons.edit_outlined,
                      size: 19,
                      color: c.textMuted,
                    ),
                  ),
                if (onDelete != null)
                  IconButton(
                    key: nexusThemeDeleteKey(theme.id),
                    tooltip: 'Delete ${theme.name}',
                    visualDensity: VisualDensity.compact,
                    onPressed: onDelete,
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 19,
                      color: c.danger,
                    ),
                  ),
                if (selected)
                  Padding(
                    padding: const EdgeInsets.only(left: 2, right: 4),
                    child: Icon(
                      Icons.check_circle_rounded,
                      size: 20,
                      color: c.highlight,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds or edits one custom theme: name, five hex fields, a live preview and
/// the contrast warning.
class _ThemeEditorDialog extends StatefulWidget {
  const _ThemeEditorDialog({required this.initial, required this.seed});

  /// The saved theme being edited, or null for a new theme.
  final NexusThemeSpec? initial;

  /// The colours a new theme starts from — the selected theme at the time.
  final NexusThemeSpec seed;

  @override
  State<_ThemeEditorDialog> createState() => _ThemeEditorDialogState();
}

class _ThemeEditorDialogState extends State<_ThemeEditorDialog> {
  late final NexusThemeSpec _base = widget.initial ?? widget.seed;
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name ?? '',
  );
  late final TextEditingController _background = TextEditingController(
    text: nexusHex(_base.background),
  );
  late final TextEditingController _surface = TextEditingController(
    text: nexusHex(_base.surface),
  );
  late final TextEditingController _primary = TextEditingController(
    text: nexusHex(_base.primary),
  );
  late final TextEditingController _accent = TextEditingController(
    text: nexusHex(_base.accent),
  );
  late final TextEditingController _text = TextEditingController(
    text: nexusHex(_base.text),
  );

  late Color _backgroundColor = _base.background;
  late Color _surfaceColor = _base.surface;
  late Color _primaryColor = _base.primary;
  late Color _accentColor = _base.accent;
  late Color _textColor = _base.text;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _background.dispose();
    _surface.dispose();
    _primary.dispose();
    _accent.dispose();
    _text.dispose();
    super.dispose();
  }

  NexusThemeSpec _draft() => NexusThemeSpec(
    id: widget.initial?.id ?? 'custom-draft',
    name: _name.text.trim().isEmpty ? 'Your theme' : _name.text.trim(),
    background: _backgroundColor,
    surface: _surfaceColor,
    primary: _primaryColor,
    accent: _accentColor,
    text: _textColor,
  );

  void _setHex(String field, String raw) {
    final Color? parsed = nexusParseHex(raw);
    if (parsed == null) return;
    setState(() {
      switch (field) {
        case 'background':
          _backgroundColor = parsed;
        case 'surface':
          _surfaceColor = parsed;
        case 'primary':
          _primaryColor = parsed;
        case 'accent':
          _accentColor = parsed;
        case 'text':
          _textColor = parsed;
      }
      _error = null;
    });
  }

  void _save() {
    final String name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Enter a theme name.');
      return;
    }
    final List<(String, TextEditingController)> fields =
        <(String, TextEditingController)>[
          ('Background', _background),
          ('Surface', _surface),
          ('Primary', _primary),
          ('Accent', _accent),
          ('Text', _text),
        ];
    for (final (String label, TextEditingController controller) in fields) {
      if (nexusParseHex(controller.text) == null) {
        setState(
          () => _error =
              'Enter a valid 6-digit hex colour for $label, like #9277FF.',
        );
        return;
      }
    }
    final NexusThemeSpec saved = NexusThemeSpec(
      id: widget.initial?.id ?? 'custom-${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      background: nexusParseHex(_background.text)!,
      surface: nexusParseHex(_surface.text)!,
      primary: nexusParseHex(_primary.text)!,
      accent: nexusParseHex(_accent.text)!,
      text: nexusParseHex(_text.text)!,
    );
    Navigator.of(context).pop(saved);
  }

  Widget _hexField({
    required String label,
    required Key key,
    required TextEditingController controller,
    required Color color,
    required String field,
  }) {
    final NexusUiColors c = context.ui;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: <Widget>[
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.hairline),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              key: key,
              controller: controller,
              onChanged: (String value) => _setHex(field, value),
              style: TextStyle(
                color: c.textStrong,
                fontFamily: 'monospace',
                fontSize: 14,
              ),
              decoration: InputDecoration(
                labelText: label,
                hintText: '#RRGGBB',
                isDense: true,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    final NexusThemeSpec draft = _draft();
    final NexusUiColors preview = NexusUiColors.fromTheme(draft);
    final List<NexusContrastIssue> issues = nexusContrastIssues(draft);
    return AlertDialog(
      insetPadding: nexusDialogInsetPadding(context),
      backgroundColor: c.surface,
      title: Text(
        widget.initial == null ? 'Create your own theme' : 'Edit theme',
        style: NexusType.rowTitle(c).copyWith(fontSize: 18, fontWeight: FontWeight.w600),
      ),
      contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _ThemePreview(key: kNexusThemeEditorPreview, palette: preview),
              const SizedBox(height: 14),
              TextField(
                key: kNexusThemeNameField,
                controller: _name,
                textCapitalization: TextCapitalization.words,
                style: TextStyle(color: c.textStrong, fontSize: 15),
                decoration: const InputDecoration(
                  labelText: 'Theme name',
                  hintText: 'My theme',
                  isDense: true,
                ),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
              _hexField(
                label: 'Background',
                key: kNexusThemeHexBackground,
                controller: _background,
                color: _backgroundColor,
                field: 'background',
              ),
              _hexField(
                label: 'Surface',
                key: kNexusThemeHexSurface,
                controller: _surface,
                color: _surfaceColor,
                field: 'surface',
              ),
              _hexField(
                label: 'Primary',
                key: kNexusThemeHexPrimary,
                controller: _primary,
                color: _primaryColor,
                field: 'primary',
              ),
              _hexField(
                label: 'Accent',
                key: kNexusThemeHexAccent,
                controller: _accent,
                color: _accentColor,
                field: 'accent',
              ),
              _hexField(
                label: 'Text',
                key: kNexusThemeHexText,
                controller: _text,
                color: _textColor,
                field: 'text',
              ),
              const SizedBox(height: 12),
              if (issues.isNotEmpty)
                Container(
                  key: kNexusThemeWarning,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: c.danger.withValues(alpha: 0.12),
                    border: Border.all(color: c.danger.withValues(alpha: 0.45)),
                    borderRadius: const BorderRadius.all(NexusLayout.tile),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            Icons.warning_amber_rounded,
                            size: 18,
                            color: c.danger,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              'Low contrast',
                              style: NexusType.rowTitle(c).copyWith(
                                color: c.danger,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      for (final NexusContrastIssue issue in issues)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            issue.message,
                            style: NexusType.rowMeta(
                              c,
                            ).copyWith(color: c.textStrong),
                          ),
                        ),
                    ],
                  ),
                )
              else
                Row(
                  key: kNexusThemeContrastOk,
                  children: <Widget>[
                    Icon(
                      Icons.check_circle_outline_rounded,
                      size: 18,
                      color: c.online,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'Contrast looks good.',
                        style: NexusType.rowMeta(c).copyWith(color: c.online),
                      ),
                    ),
                  ],
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _error!,
                    key: kNexusThemeError,
                    style: NexusType.rowMeta(c).copyWith(color: c.danger),
                  ),
                ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: kNexusThemeSave,
          onPressed: _save,
          child: const Text('Save theme'),
        ),
      ],
    );
  }
}

/// The editor's live preview: one small mock of the app painted with the
/// draft palette, so every colour change is visible before it is saved.
class _ThemePreview extends StatelessWidget {
  const _ThemePreview({super.key, required this.palette});

  final NexusUiColors palette;

  @override
  Widget build(BuildContext context) {
    final NexusUiColors p = palette;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.background,
        borderRadius: const BorderRadius.all(NexusLayout.card),
        border: Border.all(color: p.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('Preview', style: NexusType.section(p)),
          const SizedBox(height: 8),
          Container(
            key: kNexusThemePreviewCard,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: const BorderRadius.all(NexusLayout.tile),
              border: Border.all(color: p.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Card title',
                  style: NexusType.rowTitle(
                    p,
                  ).copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  'Body text on a card in your theme.',
                  style: NexusType.rowMeta(p).copyWith(color: p.textStrong),
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Container(
                      key: kNexusThemePreviewPrimaryButton,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: p.accent,
                        borderRadius: const BorderRadius.all(
                          NexusLayout.tile,
                        ),
                      ),
                      child: Text(
                        'Primary',
                        style: TextStyle(
                          color: p.onAccent,
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      key: kNexusThemePreviewAccentBadge,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: p.highlight,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        'Badge',
                        style: TextStyle(
                          color: p.onHighlight,
                          fontWeight: FontWeight.w600,
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  key: kNexusThemePreviewInput,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: const BorderRadius.all(NexusLayout.tile),
                    border: Border.all(color: p.accent),
                  ),
                  child: Row(
                    children: <Widget>[
                      Text('Message…', style: NexusType.hint(p)),
                      const Spacer(),
                      Icon(
                        Icons.send_rounded,
                        size: 16,
                        color: p.highlight,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    key: kNexusThemePreviewBubbleMine,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: p.bubbleMine,
                      borderRadius: const BorderRadius.all(NexusLayout.bubble),
                    ),
                    child: Text(
                      'You',
                      style: NexusType.rowMeta(p).copyWith(
                        color: p.textStrong,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    key: kNexusThemePreviewBubbleTheirs,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: p.bubbleTheirs,
                      borderRadius: const BorderRadius.all(NexusLayout.bubble),
                      border: Border.all(color: p.hairline),
                    ),
                    child: Text(
                      'Nexus',
                      style: NexusType.rowMeta(p).copyWith(
                        color: p.textStrong,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
