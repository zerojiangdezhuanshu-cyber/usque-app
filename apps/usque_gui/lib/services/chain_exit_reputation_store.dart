import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/chain_exit_reputation.dart';

/// Persists the local chain-exit reputation book. Local only: what
/// worked on this device, never uploaded. Corrupt/missing storage is
/// an empty book, never an error the user has to act on.
class ChainExitReputationStore {
  static const _key = 'chain_exit_reputation_v1';

  static Future<ChainExitReputationBook> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return ChainExitReputationBook();
      final book = ChainExitReputationBook.fromJson(jsonDecode(raw));
      book.prune(DateTime.now().millisecondsSinceEpoch);
      return book;
    } on Object {
      return ChainExitReputationBook();
    }
  }

  static Future<void> save(ChainExitReputationBook book) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, jsonEncode(book.toJson()));
    } on Object {
      // Learning is best-effort; a failed write must not break apply.
    }
  }
}
