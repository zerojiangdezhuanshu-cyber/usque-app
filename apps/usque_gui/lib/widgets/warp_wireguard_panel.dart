import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/chain_strings.dart';
import '../core/warp_strings.dart';
import '../models/app_models.dart';
import '../services/engine_client.dart';
import '../state/app_controller.dart';
import 'common.dart';
import 'tv_text_input.dart';

class WarpWireguardPanel extends StatefulWidget {
  const WarpWireguardPanel({
    required this.controller,
    required this.endpoint,
    required this.overrideEndpoint,
    required this.onEndpoint,
    required this.onValid,
    required this.onGenerated,
    super.key,
  });
  final AppController controller;
  final ChainEndpoint? endpoint, overrideEndpoint;
  final ValueChanged<ChainEndpoint?> onEndpoint;
  final ValueChanged<bool> onValid;
  final VoidCallback onGenerated;
  @override
  State<WarpWireguardPanel> createState() => WarpWireguardPanelState();
}

class WarpWireguardPanelState extends State<WarpWireguardPanel> {
  Future<void> generate() async {
    if (!_running) await _command('generate');
  }

  final _ip = TextEditingController(), _port = TextEditingController();
  Timer? _timer;
  Map<Object?, Object?> _response = const {};
  bool _busy = false, _invalid = false;
  bool? _lastValid;
  ChainEndpoint? _lastEndpoint;
  String? _jobId, _error, _generated;
  Map<Object?, Object?> get _job =>
      _response['job'] as Map<Object?, Object?>? ?? const {};
  bool get _running => _job['state'] == 'running';
  AppController get _app => widget.controller;
  String w(String key) => _app.strings.warp(key);
  @override
  void initState() {
    super.initState();
    _setText();
    unawaited(_command('get'));
  }

  /// Poll only while a generation job is actually running (and the app
  /// is visible); a lifetime 2s timer woke the panel forever.
  void _updatePolling() {
    if (!_running) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer.periodic(const Duration(seconds: 2), (_) {
      if (_running && _app.uiVisible) {
        unawaited(_command('get', silent: true));
      }
    });
  }

  @override
  void didUpdateWidget(covariant WarpWireguardPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.endpoint != widget.endpoint ||
        oldWidget.overrideEndpoint != widget.overrideEndpoint) {
      _setText();
      // The fields now hold the (valid) stored endpoint, but the parent
      // still carries the previous edit's invalid flag and would keep
      // blocking apply. Report validity after the frame — calling the
      // parent back during its build would setState an ancestor.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _invalid) return;
        _lastValid = true;
        widget.onValid(true);
      });
    }
  }

  void _setText() {
    final endpoint = widget.overrideEndpoint ?? widget.endpoint;
    _ip.text = endpoint?.host ?? '';
    _port.text = '${endpoint?.port ?? 2408}';
    _invalid = false;
    _lastValid = null;
    _lastEndpoint = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ip.dispose();
    _port.dispose();
    super.dispose();
  }

  void _edit() {
    final address = InternetAddress.tryParse(_ip.text.trim());
    final port = int.tryParse(_port.text);
    final valid =
        address != null &&
        !address.isLoopback &&
        !address.isMulticast &&
        !address.isLinkLocal &&
        address.address != '0.0.0.0' &&
        address.address != '::' &&
        port != null &&
        port > 0 &&
        port <= 65535;
    // Notify the parent only on real changes: every keystroke used to
    // setState the whole chain editor page through these callbacks.
    if (_invalid == valid) setState(() => _invalid = !valid);
    if (_lastValid != valid) {
      _lastValid = valid;
      widget.onValid(valid);
    }
    if (valid) {
      final endpoint = ChainEndpoint(address.address, port);
      if (_lastEndpoint != endpoint) {
        _lastEndpoint = endpoint;
        widget.onEndpoint(endpoint);
      }
    }
  }

  String _failure(String? code) {
    // Only native codes from this fixed grammar are suitable for user-visible
    // diagnostics. Never echo arbitrary platform exception text.
    if (code != null &&
        RegExp(
          r'^registration_((create|device|activate)_(http_[345][0-9]{2}|timeout|dns|connect|tls|protocol|size_limit|encoding|cancelled)|response_invalid)$',
        ).hasMatch(code)) {
      return '${w('registration_failed')}\n$code';
    }
    return switch (code) {
      'connect_ip_required' => _app.strings.chain('l4'),
      'generation_busy' => '${w('generate')}…',
      'secure_storage_failed' => _app.strings.chain('secure_storage_failed'),
      'identity_required' || 'identity_invalid' => w('identity_required'),
      'underlay_unavailable' || 'underlay_start_failed' => w('underlay_failed'),
      _ => w('unavailable'),
    };
  }

  Future<void> _command(String action, {bool silent = false}) async {
    if (_busy) return;
    if (silent) {
      _busy = true;
    } else {
      setState(() {
        _busy = true;
        _error = null;
      });
    }
    try {
      final result = await _app.warpWireguard({
        'action': action,
        if (action == 'cancel' && _jobId != null) 'job_id': _jobId,
      });
      if (!mounted) return;
      if (result['error'] case final String error) {
        final failure = _failure(error);
        if (!silent || _error != failure) {
          setState(() => _error = failure);
        }
        return;
      }
      final job = result['job'] as Map<Object?, Object?>?;
      final changed =
          _job['state'] != job?['state'] ||
          _job['id'] != job?['id'] ||
          _job['profile_id'] != job?['profile_id'] ||
          _error != null;
      _response = result;
      _jobId = _job['id'] as String?;
      if (!silent || changed) setState(() {});
      final generated = job?['profile_id'] as String?;
      if (generated != null && generated != _generated) {
        _generated = generated;
        widget.onGenerated();
      }
    } on EngineException catch (failure) {
      if (mounted) setState(() => _error = _failure(failure.code));
    } on Exception {
      if (mounted) setState(() => _error = w('unavailable'));
    } finally {
      if (mounted) {
        if (silent) {
          _busy = false;
        } else {
          setState(() => _busy = false);
        }
        _updatePolling();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = _app.strings;
    return ContentSection(
      title: 'WARP via WireGuard',
      gap: 12,
      children: [
        // The endpoint belongs to a selected configuration; until one is
        // chosen there is nothing to edit, so the fields stay out of view.
        if (widget.endpoint == null)
          HintText(strings.chain('endpoint_select_first'))
        else ...[
          tvTextField(
            key: const ValueKey('warp-endpoint-ip'),
            controller: _ip,
            decoration: InputDecoration(
              labelText: strings.chain('endpoint_ip'),
            ),
            onChanged: (_) => _edit(),
          ),
          const SizedBox(height: 12),
          tvTextField(
            key: const ValueKey('warp-endpoint-port'),
            controller: _port,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: strings.get('port'),
              errorText: _invalid ? strings.chain('invalid_endpoint') : null,
            ),
            onChanged: (_) => _edit(),
          ),
          if (widget.overrideEndpoint != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () {
                  widget.onValid(true);
                  widget.onEndpoint(null);
                },
                child: Text(strings.get('reset')),
              ),
            ),
        ],
        if (_running)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: _busy ? null : () => unawaited(_command('cancel')),
              child: Text(strings.get('cancel')),
            ),
          ),
        if (_busy || _running) const LinearProgressIndicator(minHeight: 2),
        if (_job.isNotEmpty)
          Text(
            '${w('generate')}${_running ? '…' : ' · ${w(_job['state'] as String? ?? 'failed')}'}',
          ),
        if (_error != null ||
            (_job['failure'] != null && _job['state'] != 'cancelled'))
          Text(
            _error ?? _failure(_job['failure'] as String?),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    );
  }
}
