import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:odin/constants/colors.dart';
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
  final sheet = _ReportForm(color: OColor.withContext(context));
  final String? message;
  if (isMobileLayout(context)) {
    message = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => sheet,
    );
  } else {
    message = await showDialog<String>(
      context: context,
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: sheet,
        ),
      ),
    );
  }
  if (message != null && messenger.mounted) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }
}

class _ReportForm extends StatefulWidget {
  const _ReportForm({required this.color});

  final OColor color;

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

  OColor get color => widget.color;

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

  InputDecoration _decoration(String label) => InputDecoration(
    labelText: label,
    filled: true,
    fillColor: color.background,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(color: color.borderSubtleOnBackground),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final label = GoogleFonts.inter(
      color: color.secondary,
      fontSize: 14,
      fontWeight: FontWeight.w500,
    );
    return Material(
      color: color.cardOnBackground,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            20,
            24,
            20 + MediaQuery.of(context).viewInsets.bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Tell us what is wrong',
                        style: GoogleFonts.inter(
                          color: color.secondary,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Pick the closest reason. Odin reads every report.',
                        style: GoogleFonts.inter(
                          color: color.secondaryOnBackground,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final entry in _reasonLabels.entries)
                            ChoiceChip(
                              label: Text(entry.value),
                              selected: _reason == entry.key,
                              onSelected: _sending
                                  ? null
                                  : (_) => setState(() => _reason = entry.key),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _details,
                        maxLength: 1000,
                        maxLines: 3,
                        minLines: 2,
                        enabled: !_sending,
                        decoration: _decoration('Details (optional)'),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _contact,
                        maxLength: 200,
                        enabled: !_sending,
                        keyboardType: TextInputType.emailAddress,
                        decoration: _decoration('Your email (optional)'),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text('Include the link', style: label),
                        subtitle: Text(
                          "Lets Odin open the file to check it. Without it we can't "
                          "see what's inside.",
                          style: GoogleFonts.inter(
                            color: color.secondaryOnBackground,
                            fontSize: 13,
                            height: 1.4,
                          ),
                        ),
                        value: _includeKey,
                        onChanged: _sending
                            ? null
                            : (v) => setState(() => _includeKey = v),
                      ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _error!,
                              style: GoogleFonts.inter(
                                color: color.error,
                                fontSize: 14,
                                height: 1.4,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  TextButton(
                    onPressed: _sending
                        ? null
                        : () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const Spacer(),
                  ElevatedButton(
                    onPressed: _reason == null || _sending ? null : _send,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: color.primary,
                      foregroundColor: Colors.white,
                    ),
                    child: _sending
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text('Send report'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
