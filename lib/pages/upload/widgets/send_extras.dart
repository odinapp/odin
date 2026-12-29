import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/design/design.dart';
import 'package:odin_core/odin_core.dart' as core;

/// Second line under "Name and note".
String sendExtrasSummary(String from, String note) {
  final cleanName = core.senderText(from, core.maxSenderName);
  if (cleanName != null) return cleanName;
  final cleanNote = core.senderText(note, core.maxSenderNote, lines: true);
  if (cleanNote != null) return 'Note added';
  return 'Optional';
}

/// Phone row above Send: "Name and note" and (when supported) "One download".
class SendExtrasRow extends StatelessWidget {
  const SendExtrasRow({
    super.key,
    required this.from,
    required this.note,
    required this.once,
    required this.oneDownloadAvailable,
    required this.enabled,
    required this.onEditDetails,
    required this.onToggleOnce,
  });

  final String from;
  final String note;
  final bool once;
  final bool oneDownloadAvailable;
  final bool enabled;
  final VoidCallback onEditDetails;
  final VoidCallback onToggleOnce;

  @override
  Widget build(BuildContext context) {
    final detailsLine = sendExtrasSummary(from, note);
    final detailsPanel = _ExtrasPanel(
      icon: Icons.edit_note_rounded,
      title: 'Name and note',
      subtitle: detailsLine,
      semanticLabel: 'Name and note, $detailsLine',
      onTap: enabled ? onEditDetails : null,
    );
    if (!oneDownloadAvailable) return detailsPanel;
    final onceLine = once ? 'Link stops after it' : 'Off';
    final oncePanel = Semantics(
      toggled: once,
      enabled: enabled, // Or iOS calls the switch dimmed.
      label: 'One download',
      value: once ? 'On' : 'Off',
      excludeSemantics: true,
      onTap: enabled ? onToggleOnce : null,
      child: _ExtrasPanel(
        icon: Icons.looks_one_outlined,
        title: 'One download',
        subtitle: onceLine,
        selected: once,
        wrapSemantics: false,
        onTap: enabled ? onToggleOnce : null,
      ),
    );
    final stack =
        MediaQuery.textScalerOf(context).scale(14) > 20 ||
        MediaQuery.sizeOf(context).width < 340;
    if (stack) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [detailsPanel, const SizedBox(height: 8), oncePanel],
      );
    }
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: detailsPanel),
          const SizedBox(width: 8),
          Expanded(child: oncePanel),
        ],
      ),
    );
  }
}

class _ExtrasPanel extends StatelessWidget {
  const _ExtrasPanel({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.selected,
    this.semanticLabel,
    this.wrapSemantics = true,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  final bool? selected;
  final String? semanticLabel;
  final bool wrapSemantics;

  @override
  Widget build(BuildContext context) {
    final tile = Press(
      enabled: onTap != null,
      child: Panel(
        padding: EdgeInsets.zero,
        selected: selected,
        child: InkWell(
          customBorder: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(26),
          ),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 60),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(icon, size: 20, color: Colors.white),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Look.text(
                            13.5,
                            weight: FontWeight.w700,
                            height: 1.15,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Look.text(
                            12,
                            color: dimOf(context),
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!wrapSemantics) return tile;
    return Semantics(
      button: true,
      label: semanticLabel,
      excludeSemantics: true,
      onTap: onTap,
      child: tile,
    );
  }
}

/// Opens the phone bottom sheet for editing the sender's name and note. Every
/// change is reported at once, so swiping the sheet away keeps what was typed.
Future<void> showSendExtrasSheet(
  BuildContext context, {
  required String from,
  required String note,
  required void Function(String from, String note) onChanged,
}) => showLookSheet<void>(
  context,
  children: (_) => [
    _SendExtrasSheetForm(
      initialFrom: from,
      initialNote: note,
      onChanged: onChanged,
    ),
  ],
);

class _SendExtrasSheetForm extends StatefulWidget {
  const _SendExtrasSheetForm({
    required this.initialFrom,
    required this.initialNote,
    required this.onChanged,
  });

  final String initialFrom;
  final String initialNote;
  final void Function(String from, String note) onChanged;

  @override
  State<_SendExtrasSheetForm> createState() => _SendExtrasSheetFormState();
}

class _SendExtrasSheetFormState extends State<_SendExtrasSheetForm> {
  late final _name = TextEditingController(text: widget.initialFrom);
  late final _note = TextEditingController(text: widget.initialNote);

  @override
  void dispose() {
    _name.dispose();
    _note.dispose();
    super.dispose();
  }

  InputDecoration _decoration(String label, String hint) => InputDecoration(
    labelText: label,
    hintText: hint,
    labelStyle: Look.text(14, color: Look.dim),
    hintStyle: Look.text(14, color: const Color(0x80FFFFFF)),
    counterStyle: Look.text(11.5, color: Look.dim),
    filled: true,
    fillColor: const Color(0x14FFFFFF),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(18),
      borderSide: BorderSide.none,
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(18),
      borderSide: const BorderSide(color: Colors.white, width: 1.5),
    ),
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
  );

  @override
  Widget build(BuildContext context) {
    return AutofillGroup(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const BigTitle('Name and note', size: 26),
          const SizedBox(height: 16),
          TextField(
            controller: _name,
            onChanged: (_) => widget.onChanged(_name.text, _note.text),
            maxLength: core.maxSenderName,
            autofillHints: const [AutofillHints.name],
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.next,
            style: Look.text(15.5),
            cursorColor: Colors.white,
            decoration: _decoration('Your name', 'Optional'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _note,
            onChanged: (_) => widget.onChanged(_name.text, _note.text),
            maxLength: core.maxSenderNote,
            minLines: 1,
            maxLines: 3,
            textCapitalization: TextCapitalization.sentences,
            style: Look.text(15.5),
            cursorColor: Colors.white,
            decoration: _decoration('Note', 'Optional'),
          ),
          const SizedBox(height: 8),
          const Body(
            'Encrypted with your files. Odin can’t read it.',
            size: 13,
          ),
          const SizedBox(height: 16),
          BigButton('Done', onPressed: () => Navigator.pop(context)),
        ],
      ),
    );
  }
}

/// Desktop controls: a text button for the name/note dialog and a checkbox row.
class DesktopSendExtras extends StatelessWidget {
  const DesktopSendExtras({
    super.key,
    required this.color,
    required this.from,
    required this.note,
    required this.once,
    required this.oneDownloadAvailable,
    required this.enabled,
    required this.onEditDetails,
    required this.onToggleOnce,
  });

  final OColor color;
  final String from;
  final String note;
  final bool once;
  final bool oneDownloadAvailable;
  final bool enabled;
  final VoidCallback onEditDetails;
  final VoidCallback onToggleOnce;

  @override
  Widget build(BuildContext context) {
    final summary = sendExtrasSummary(from, note);
    final label = summary == 'Optional'
        ? 'Add name and note'
        : 'Name and note: $summary';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: enabled ? onEditDetails : null,
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 44),
              padding: const EdgeInsets.only(right: 12),
              foregroundColor: color.primaryText,
            ),
            icon: const Icon(Icons.edit_note_rounded, size: 20),
            label: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.inter(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        if (oneDownloadAvailable)
          CheckboxListTile(
            value: once,
            onChanged: enabled ? (_) => onToggleOnce() : null,
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
            activeColor: color.primary,
            title: Text(
              'Stop after one download',
              style: GoogleFonts.inter(
                color: color.secondary,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
    );
  }
}

/// Opens the desktop dialog for editing the sender's name and note.
Future<({String from, String note})?> showSendExtrasDialog(
  BuildContext context, {
  required OColor color,
  required String from,
  required String note,
}) => showDialog<({String from, String note})>(
  context: context,
  builder: (_) =>
      _SendExtrasDialog(color: color, initialFrom: from, initialNote: note),
);

class _SendExtrasDialog extends StatefulWidget {
  const _SendExtrasDialog({
    required this.color,
    required this.initialFrom,
    required this.initialNote,
  });

  final OColor color;
  final String initialFrom;
  final String initialNote;

  @override
  State<_SendExtrasDialog> createState() => _SendExtrasDialogState();
}

class _SendExtrasDialogState extends State<_SendExtrasDialog> {
  late final _name = TextEditingController(text: widget.initialFrom);
  late final _note = TextEditingController(text: widget.initialNote);

  @override
  void dispose() {
    _name.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    return AlertDialog(
      backgroundColor: color.cardOnBackground,
      title: Text(
        'Name and note',
        style: GoogleFonts.inter(
          color: color.secondary,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: SizedBox(
        width: 380,
        child: AutofillGroup(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _name,
                  maxLength: core.maxSenderName,
                  autofillHints: const [AutofillHints.name],
                  textCapitalization: TextCapitalization.words,
                  textInputAction: TextInputAction.next,
                  style: GoogleFonts.inter(color: color.secondary),
                  decoration: InputDecoration(
                    labelText: 'Your name',
                    hintText: 'Optional',
                    labelStyle: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _note,
                  maxLength: core.maxSenderNote,
                  minLines: 1,
                  maxLines: 3,
                  textCapitalization: TextCapitalization.sentences,
                  style: GoogleFonts.inter(color: color.secondary),
                  decoration: InputDecoration(
                    labelText: 'Note',
                    hintText: 'Optional',
                    labelStyle: GoogleFonts.inter(
                      color: color.secondaryOnBackground,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  "Encrypted with your files. Odin can't read it.",
                  style: GoogleFonts.inter(
                    color: color.secondaryOnBackground,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.of(context).pop((from: _name.text, note: _note.text)),
          child: const Text('Done'),
        ),
      ],
    );
  }
}
