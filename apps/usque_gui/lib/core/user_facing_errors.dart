import 'dart:async';

import 'package:flutter/services.dart';

import '../models/app_models.dart';
import '../services/engine_client.dart';
import 'app_strings.dart';
import 'chain_strings.dart';
import 'proton_strings.dart';

/// Translate structured failure codes, never backend messages or exception text.
/// Raw diagnostics may contain paths, addresses or credentials. The existing
/// diagnostic view and sanitized export provide structured technical evidence.
String userFacingError(AppStrings strings, Object error) {
  if (error is TimeoutException) return strings.get('operation_timeout');
  return switch (error) {
    EngineException() => userFacingFailure(
      strings,
      code: error.code,
      details: error.message,
    ),
    PlatformException() => userFacingFailure(
      strings,
      code: error.code,
      details: error.message,
    ),
    _ => strings.get('operation_failed'),
  };
}

/// A VPN Gate country can run out of nodes, or its list can be unreachable,
/// before any node is contacted.
String? gateDirectoryFailure(AppStrings strings, String? failure) =>
    switch (failure) {
      'no_nodes' => strings.get('exit_gate_no_nodes'),
      'directory_unavailable' => strings.get('gate_fetch_error'),
      _ => null,
    };

/// A node and WARP can report the same transport code. Only the attempt's
/// structured evidence can justify recommending changes to either one.
String userFacingConnectionFailure(
  AppStrings strings,
  EngineSnapshot snapshot,
) {
  final chain = snapshot.chainExit;
  final code = snapshot.errorCode;
  final failedChain =
      chain.stage == 'error' ||
      (chain.stage == 'disabled' && snapshot.vpnGate.stage == 'error');
  // Preserve specific platform, protection, cleanup and Proton advice.
  if (failedChain &&
      const {
        null,
        'AUTHENTICATION_FAILED',
        'AUTHENTICATIONFAILED',
        'PACKET_RECEIVE_FAILED',
        'ENDPOINT_PIN_MISMATCH',
        'CONFIGURATION_INVALID',
        'ADDRESS_ASSIGNMENT_INVALID',
        'INTERNAL',
      }.contains(code)) {
    final reason = chain.failure ?? snapshot.vpnGate.failure;
    final proton = protonGateFailure(strings, reason);
    if (proton != null) return proton;
    final directory = gateDirectoryFailure(strings, reason);
    if (directory != null) return directory;
    if (chain.failureSource == 'proxy_node') {
      return strings.chain(switch (reason) {
        'authentication' => 'node_auth_error',
        'certificate' => 'node_certificate_error',
        'protocol' => 'node_protocol_error',
        _ => 'node_error',
      });
    }
    if (chain.failureSource == null) {
      return strings.chain('unknown_chain_error');
    }
  }
  return userFacingFailure(
    strings,
    code: code,
    details: snapshot.warning,
    sanitizedDetail: snapshot.failure?.sanitizedDetail,
  );
}

String userFacingFailure(
  AppStrings strings, {
  String? code,
  String? details,
  String? sanitizedDetail,
}) {
  final regionError = switch (sanitizedDetail) {
    'exit_region_no_verified_nodes' => strings.get('region_no_nodes'),
    'exit_region_directory_unavailable' => strings.get('gate_fetch_error'),
    'exit_region_missing_helper' ||
    'exit_region_helper_unavailable' => strings.get('region_failed'),
    'exit_region_wrong_country' => strings.get('region_wrong_country'),
    'exit_region_timeout' => strings.get('operation_timeout'),
    'exit_region_cleanup' => strings.get('disconnect_cleanup_failed'),
    'vpn_gate_no_nodes' => strings.get('exit_gate_no_nodes'),
    'vpn_gate_directory_unavailable' => strings.get('gate_fetch_error'),
    _ => null,
  };
  if (regionError != null) return regionError;
  final proton = protonConnectionFailure(strings, code);
  if (proton != null) {
    final context = sanitizedDetail;
    if (context != null &&
        RegExp(
          r'^proton api [0-9]{1,10} http [1-5][0-9]{2}$',
        ).hasMatch(context)) {
      final parts = context.split(' ');
      return '$proton\nProton API ${parts[2]} · HTTP ${parts[4]}';
    }
    if (context != null &&
        RegExp(r'^proton agent [0-9]{1,10}$').hasMatch(context)) {
      return '$proton\nProton agent ${context.split(' ').last}';
    }
    return proton;
  }
  final key = switch (code) {
    'WARP_DNS_IPV4_REQUIRED' => 'warp_dns_ipv4_required',
    'DISCONNECT_CLEANUP_FAILED' ||
    'DISCONNECT_CLEANUP_UNCONFIRMED' => 'disconnect_cleanup_failed',
    'SECURE_STORAGE_FAILED' => 'engine_unavailable',
    'ENGINE_UNAVAILABLE' ||
    'ENGINE_IPC_UNAVAILABLE' ||
    'ENGINE_IPC_INVALID_RESPONSE' ||
    'ENGINE_CLOSED' ||
    'AGENT_UNREACHABLE' ||
    'VPN_SERVICE_UNAVAILABLE' => 'engine_unavailable',
    'ENGINE_REQUEST_TIMEOUT' || 'DIAGNOSTIC_TIMEOUT' => 'operation_timeout',
    'INITIAL_IDENTITY_UNSUPPORTED' => 'onboarding_unavailable',
    'INITIAL_IDENTITY_INTERRUPTED' => 'onboarding_interrupted',
    'INITIAL_IDENTITY_CLEANUP_REQUIRED' => 'onboarding_cleanup_required',
    'VPN_PERMISSION_DENIED' => 'onboarding_vpn_required',
    'VPN_PERMISSION_LAUNCH_FAILED' => 'vpn_permission_request_failed',
    'VPN_PERMISSION_IN_PROGRESS' => 'vpn_permission_request_busy',
    'IDENTITY_SETUP_REQUIRED' ||
    'IDENTITY_INVALID' ||
    'INVALID_STORED_IDENTITY' ||
    'MISSING_CREDENTIAL' ||
    'MISSINGCREDENTIAL' ||
    'AUTHENTICATION_FAILED' ||
    'AUTHENTICATIONFAILED' => 'diag_fix_refresh_or_replace_identity',
    'CONFIGURATION_INVALID' => 'diag_fix_review_configuration',
    'IMPORT_CONFIG_INVALID' => 'cfg_err_invalid',
    'IMPORT_CONFIG_TOO_LARGE' => 'cfg_err_too_large',
    'IMPORT_ZERO_TRUST_TEAM_REQUIRED' => 'cfg_err_team_required',
    'IMPORT_ZERO_TRUST_ENDPOINT_REQUIRED' => 'cfg_err_zero_trust_endpoint',
    'IMPORT_CREDENTIALS_REJECTED' => 'cfg_err_rejected',
    'IMPORT_IDENTITY_EXISTS' => 'cfg_err_exists',
    'IMPORT_UNAVAILABLE' => 'cfg_err_unavailable',
    'IMPORT_FILE_UNAVAILABLE' || 'IMPORT_FILE_BUSY' => 'cfg_err_picker',
    'IMPORT_FILE_READ_FAILED' => 'cfg_err_read_failed',
    'IMPORT_FILE_REQUIRED' => 'cfg_err_file_required',
    'ZERO_TRUST_TEAM_INVALID' => 'zero_trust_team_invalid',
    'IDENTITY_PROVIDER_CHANGE_UNSUPPORTED' =>
      'identity_provider_change_unsupported',
    // The same refusal from a config.json import, named by the controller.
    'IMPORT_PROVIDER_MISMATCH' => 'cfg_err_provider_mismatch',
    'L4_UNSUPPORTED' => 'l4_unsupported',
    'AUTOMATIC_ENDPOINTS_UNSUPPORTED' => 'endpoint_unsupported',
    'ENDPOINT_PRESETS_UNSUPPORTED' => 'endpoint_preset_unsupported',
    'ENDPOINT_PRESET_REQUIRES_IPV6' => 'endpoint_preset_policy',
    'ENDPOINT_PRESET_REQUIRES_CUSTOM' => 'endpoint_custom',
    'NETWORK_SETTINGS_UNSUPPORTED' ||
    'ACCOUNT_PROTECTION_UNAVAILABLE' ||
    'ACCOUNT_HANDOFF_UNCONFIRMED' ||
    'SCENARIO_PROTECTION_UNAVAILABLE' => 'protection_handoff_unavailable',
    'PROXY_AUTH_UNSUPPORTED' => 'settings_unsupported',
    'PROXY_AUTH_APPLY_FAILED' => 'settings_failed',
    'PROXY_AUTH_SAVE_FAILED' => 'settings_save_failed',
    _ => null,
  };
  if (key != null) return strings.get(key);
  if (code == 'VPN_GATE_UNSUPPORTED') return strings.vpnGateUnsupported;
  // Only translate known diagnostic codes. Never turn an unknown code into
  // English prose or append it to the user's message.
  if (code != null) {
    final titleKey = 'diag_fail_$code';
    final title = strings.get(titleKey);
    if (title != titleKey) {
      final remediation = code == 'H3_DATAGRAM_UNAVAILABLE'
          ? 'diag_fix_try_http2'
          : 'diag_fix_default';
      return '$title\n${strings.get(remediation)}';
    }
  }
  return strings.get('operation_failed');
}
