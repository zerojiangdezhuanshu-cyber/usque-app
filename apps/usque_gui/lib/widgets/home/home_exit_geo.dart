import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/usque_theme.dart';
import '../../models/app_models.dart';
import '../../services/exit_geo_ipinfo.dart';
import '../../state/app_controller.dart';
import '../common.dart';
import '../controller_selector.dart';
import '../country_flag.dart';

/// Current exit country + region/city (Chinese country name) from
/// ipinfo.io, in the free space under the top button/emotion row.
/// Only fetched while truly connected (request exits via the tunnel);
/// hidden while disconnected, loading, or on any failure.
class HomeExitGeoCard extends StatefulWidget {
  const HomeExitGeoCard({required this.controller, super.key});

  final AppController controller;

  @override
  State<HomeExitGeoCard> createState() => _HomeExitGeoCardState();
}

class _HomeExitGeoCardState extends State<HomeExitGeoCard> {
  String? _key;
  ExitGeo? _geo;
  Timer? _retry;
  int _attempts = 0;

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  void _maybeFetch(bool connected, String? exitIp) {
    final key = connected ? 'on:${exitIp ?? 'self'}' : 'off';
    if (key == _key) return;
    _key = key;
    _retry?.cancel();
    _retry = null;
    _attempts = 0;
    // Exit changed: never keep showing the previous exit's region
    // while the new lookup is in flight.
    _geo = null;
    if (!connected) return;
    // Fetch after the frame: starting work (and mutating state) inside
    // build is fragile, and a rebuild burst must not fan out lookups.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _key == key) _fetch(key, exitIp);
    });
  }

  void _fetch(String key, String? exitIp) {
    _attempts++;
    ExitGeoIpinfo.fetch(exitIp: exitIp).then((geo) {
      if (!mounted || _key != key) return;
      if (geo != null) {
        setState(() => _geo = geo);
        return;
      }
      // A failed lookup used to hide the card for the whole session on
      // this exit. Retry a few times with backoff, then stay quiet.
      if (_attempts >= 4) return;
      _scheduleRetry(key, exitIp, Duration(seconds: 5 * _attempts));
    });
  }

  void _scheduleRetry(String key, String? exitIp, Duration delay) {
    _retry?.cancel();
    _retry = Timer(delay, () {
      if (!mounted || _key != key) return;
      // No lookup while the app is hidden or another section is
      // showing: the request would spend tunnel traffic and battery
      // on a card nobody can see. Defer without burning an attempt;
      // the selector rebuild on return does not refetch by itself
      // because the key is unchanged.
      if (!widget.controller.uiVisible ||
          widget.controller.section != AppSection.home) {
        _scheduleRetry(key, exitIp, const Duration(seconds: 15));
        return;
      }
      _fetch(key, exitIp);
    });
  }

  @override
  Widget build(BuildContext context) =>
      ControllerSelector<({bool connected, String? ip})>(
        controller: widget.controller,
        active: (app) => app.section == AppSection.home,
        selector: (app) => (
          connected: app.snapshot.isConnected,
          // IPv6-only exits must key the lookup too, or an exit change
          // with no IPv4 keeps showing the previous exit's region.
          ip: app.snapshot.exit.ipv4 ?? app.snapshot.exit.ipv6,
        ),
        builder: (context, view) {
          _maybeFetch(view.connected, view.ip);
          final geo = view.connected ? _geo : null;
          final theme = Theme.of(context);
          final muted = theme.colorScheme.onSurfaceVariant;
          // Preview geo card is always present: disconnected shows the
          // honest waiting state, connected shows the ipinfo result.
          // No invented region while the lookup is in flight.
          return Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Panel(
              key: const ValueKey('home-exit-geo'),
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前出口地区 · ipinfo.io',
                    style: theme.textTheme.bodySmall?.copyWith(color: muted),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      if (geo != null && !geo.isEmpty) ...[
                        CountryFlag(countryCode: geo.countryCode),
                        const SizedBox(width: UsqueSpace.s),
                      ],
                      Expanded(
                        child: Text(
                          geo == null || geo.isEmpty ? '—' : geo.label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontSize: 21,
                            letterSpacing: 0,
                            shadows: [
                              Shadow(
                                color: UsqueTokens.of(
                                  context,
                                ).glow.withValues(alpha: 0.35),
                                blurRadius: 12,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    !view.connected
                        ? '连接后显示出口国家 / 地区（中文）'
                        : geo == null || geo.isEmpty
                        ? '正在查询出口地区…'
                        : geo.ip ?? '出口地区已确认',
                    style: theme.textTheme.bodySmall?.copyWith(color: muted),
                  ),
                ],
              ),
            ),
          );
        },
      );
}
