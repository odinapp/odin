import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/design/design.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:odin_core/odin_core.dart' as core;

const _reasonLabels = <core.ReportReason, String>{
  core.ReportReason.illegal: 'Illegal content',
  core.ReportReason.csam: 'Child sexual abuse material',
  core.ReportReason.malware: 'Malware or phishing',
  core.ReportReason.copyright: 'Copyright infringement',
  core.ReportReason.harassment: 'Harassment',
  core.ReportReason.other: 'Something else',
};

/// Plain-language reason a report was not sent.
String reportFailureMessage(core.OdinFailure failure) =>
    switch (failure.reason) {
      core.OdinFailureReason.notFound =>
        'This file is no longer available, so it cannot be reported.',
      core.OdinFailureReason.rateLimited =>
        'Too many requests from this network. Wait a minute and try again.',
      core.OdinFailureReason.invalidRequest =>
        'The report was not valid. Check the fields and try again.',
      _ => 'Could not send the report. Check your connection and try again.',
    };

/// A small text button for the receive flow. Shown once a valid code is open.
class ReportButton extends StatelessWidget {
  const ReportButton({super.key, required this.color, this.fontSize = 13});

  final OColor color;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: () => showReportSheet(context),
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
      child: Text(
        'Report this file',
        style: GoogleFonts.inter(
          color: color.secondaryOnBackground,
          fontSize: fontSize,
          fontWeight: FontWeight.w500,
          decoration: TextDecoration.underline,
          decorationColor: color.secondaryOnBackground,
        ),
      ),
    );
  }
}

/// Opens the report form (a bottom sheet on phones, a dialog on desktop) and
/// shows a snackbar with the outcome.
Future<void> showReportSheet(BuildContext context) async {
  final messenger = ScaffoldMessenger.of(context);
  final String? message;
  if (isMobileLayout(context)) {
    message = await showLookSheet<String>(
      context,
      children: (_) => const [_ReportForm()],
    );
  } else {
    message = await showDialog<String>(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: const SheetBody(child: _ReportForm()),
        ),
      ),
    );
  }
  if (message != null && messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
}

class _ReportForm extends StatefulWidget {
  const _ReportForm();

  @override
  State<_ReportForm> createState() => _ReportFormState();
}

class _ReportFormState extends State<_ReportForm> {
  final _details = TextEditingController();
  final _contact = TextEditingController();
  core.ReportReason? _reason;
  bool _includeKey = true;
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _details.dispose();
    _contact.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final reason = _reason;
    if (reason == null || _sending) return;
    setState(() => _sending = true);
    setState(() => _error = null);
    final result = await locator<OdinNotifier>().reportFile(
      reason: reason,
      details: _details.text,
      contact: _contact.text,
      includeKey: _includeKey,
    );
    if (!mounted) return;
    // Keep the sheet open on a failure so the text typed is not lost.
    result.resolve(
      (_) => Navigator.of(context).pop('Report sent. Thank you.'),
      (failure) {
        setState(() {
          _sending = false;
          _error = reportFailureMessage(failure);
        });
      },
    );
  }

  InputDecoration _decoration(String label) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(20),
      borderSide: BorderSide.none,
    );
    return InputDecoration(
      labelText: label,
      labelStyle: Look.text(15, color: Look.dim),
      floatingLabelStyle: Look.text(14, color: Look.dim),
      filled: true,
      fillColor: const Color(0x14FFFFFF),
      counterText: '',
      border: border,
      enabledBorder: border,
      disabledBorder: border,
      focusedBorder: border.copyWith(
        borderSide: const BorderSide(color: Colors.white, width: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final typed = Look.text(15);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: BigTitle(
                'What’s wrong?',
                size: 27,
                align: TextAlign.start,
              ),
            ),
            const SizedBox(width: 10),
            IconTile.close(
              onPressed: _sending ? null : () => Navigator.of(context).pop(),
            ),
          ],
        ),
        const SizedBox(height: 6),
        const Body(
          'Pick the closest reason. Odin reads every report.',
          size: 13.5,
          align: TextAlign.start,
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          children: [
            for (final entry in _reasonLabels.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: _reason == entry.key,
                showCheckmark: false,
                labelStyle: Look.text(
                  14.5,
                  weight: FontWeight.w600,
                  color: _reason == entry.key ? Look.ink : Colors.white,
                ),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
                backgroundColor: const Color(0x17FFFFFF),
                selectedColor: Colors.white,
                disabledColor: const Color(0x0FFFFFFF),
                side: BorderSide.none,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                onSelected: _sending
                    ? null
                    : (_) => setState(() => _reason = entry.key),
              ),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _details,
          maxLength: 1000,
          maxLines: 3,
          minLines: 2,
          enabled: !_sending,
          style: typed,
          cursorColor: Colors.white,
          decoration: _decoration('Details (optional)'),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _contact,
          maxLength: 200,
          enabled: !_sending,
          keyboardType: TextInputType.emailAddress,
          style: typed,
          cursorColor: Colors.white,
          decoration: _decoration('Your email (optional)'),
        ),
        const SizedBox(height: 4),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          activeThumbColor: Colors.white,
          activeTrackColor: const Color(0xFF1FA874),
          title: Text(
            'Include the link',
            style: Look.text(15, weight: FontWeight.w700),
          ),
          subtitle: const Body(
            "Lets Odin open the file to check it. Without it we can't "
            "see what's inside.",
            size: 13,
            align: TextAlign.start,
          ),
          value: _includeKey,
          onChanged: _sending ? null : (v) => setState(() => _includeKey = v),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Body(
              error,
              size: 14,
              color: Look.badText,
              align: TextAlign.start,
              live: true,
            ),
          ),
        const SizedBox(height: 12),
        BigButton(
          'Send report',
          busy: _sending,
          onPressed: _reason == null || _sending ? null : _send,
        ),
      ],
    );
  }
}
