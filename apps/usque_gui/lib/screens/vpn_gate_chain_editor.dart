import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../core/app_strings.dart';
import '../core/chain_strings.dart';
import '../core/country_strings.dart';
import '../core/user_facing_errors.dart';
import '../models/app_models.dart';
import '../models/chain_exit_reputation.dart';
import '../state/app_controller.dart';
import '../services/chain_exit_reputation_store.dart';
import '../services/vpngate_probe.dart';
import '../state/exit_choice.dart';
import '../state/exit_region_sources.dart';
import '../state/scenario_gate_leases.dart';
import '../widgets/chain_editor_layout.dart';
import '../widgets/common.dart';
import '../widgets/controller_selector.dart';
import '../widgets/country_flag.dart';
import '../widgets/exit_region.dart';
import '../widgets/unsaved_changes_guard.dart';
import '../widgets/vpn_gate_filters.dart';
import '../widgets/vpn_gate_server_row.dart';
import '../widgets/vpn_gate_summary.dart';

typedef _GateView = ({
  String catalogId,
  ConnectionPhase phase,
  VpnGateStatus gate,
  ChainExitStatus chain,
  bool tcpSupported,
  bool favoritesSupported,
  bool countrySupported,
  String? networkMessage,
  bool refreshingNetworkSettings,
});

/// VPN Gate source editor hosted by the shared chain proxy page.
class VpnGateChainEditor extends StatefulWidget {
  const VpnGateChainEditor({
    required this.controller,
    required this.chainPageBuilder,
    this.active = true,
    this.leaveGuardKey,
    this.now = DateTime.now,
    this.initialDraft,
    this.initialServer,
    this.initialEnabled,
    this.onDraftChanged,
    this.downloadOnFirstVisit = true,
    this.allowCountry = true,
    this.otherPending = false,
    this.draftProfile,
    this.onDraftSelected,
    this.preparedGateDraft,
    this.onDraftGateLease,
    this.retainedGateDraft,
    this.onRetainPreparedGate,
    super.key,
  });
  final AppController controller;
  final bool active;

  /// The exit-region picker requires an explicit first download. Its parent
  /// can already have been set up using only a Proton account.
  final bool downloadOnFirstVisit;

  /// Offers any working node of a country beside one pinned node.
  final bool allowCountry;
  final GlobalKey<UnsavedChangesGuardState>? leaveGuardKey;
  final DateTime Function() now;

  /// The chain page owns the heading, enable switch and current connection.
  final ChainPageBuilder chainPageBuilder;

  /// A draft retained by the chain page from an earlier visit to this source.
  final VpnGateSettings? initialDraft;
  final VpnGateServer? initialServer;

  /// The chain page switch as the user last left it under another source.
  final bool? initialEnabled;

  /// Lets the chain page retain the draft across source switches.
  final void Function(VpnGateSettings draft, VpnGateServer? server)?
  onDraftChanged;

  /// Whether another source on the chain page holds an unapplied draft, so
  /// leaving the page still asks before discarding it.
  final bool otherPending;
  final UsqueProfile? draftProfile;
  final ValueChanged<UsqueProfile>? onDraftSelected;
  final ScenarioGateLease? preparedGateDraft;
  final ValueChanged<ScenarioGateLease?>? onDraftGateLease;
  final ScenarioGateLease? retainedGateDraft;
  final ValueChanged<ScenarioGateLease>? onRetainPreparedGate;

  /// Whether [draft] would change what is stored, seen from the chain page.
  static bool chainPending(UsqueProfile profile, VpnGateSettings draft) =>
      draft != chainBaseline(profile);

  /// The stored settings as the chain page sees them: the page switch belongs
  /// to the chain as a whole, and a server counts as selected only while
  /// VPN Gate is the stored source. Looking at this source while another one
  /// is stored is therefore not an edit; picking a server is.
  static VpnGateSettings chainBaseline(UsqueProfile profile) =>
      profile.chainSource == ChainSource.vpnGate
      ? profile.vpnGate.copyWith(enabled: profile.chainEnabled)
      : VpnGateSettings(enabled: profile.chainEnabled);

  @override
  State<VpnGateChainEditor> createState() => _VpnGateChainEditorState();
}

class _VpnGateChainEditorState extends State<VpnGateChainEditor>
    with WidgetsBindingObserver {
  late VpnGateSettings _draft, _baseline;
  VpnGateServer? _draftServer;
  VpnGateSettings? _preparedDraft;
  ScenarioGateLease? _scenePreparedDraft;
  VpnGateDirectory _directory = const VpnGateDirectory();
  // Directory text needs no persisted scroll offset. A storage boundary with
  // no descendant PageStorageKeys keeps its internal scrollables from sharing
  // the page's double offset or the failure tile's bool expansion state.
  final _directoryTextStorage = PageStorageBucket();
  Timer? _hourly, _poll, _ageTick;

  /// Minute pulse for the "fetched … ago" labels only. Bumping this
  /// rebuilds the age text and the already-built server rows, instead of
  /// setState-ing the whole page (header, filters, bottom bar) each minute.
  final ValueNotifier<int> _agePulse = ValueNotifier<int>(0);
  String _country = 'ALL';
  bool _favoritesOnly = false;
  VpnGateSort _sort = VpnGateSort.status;

  /// 日本TCP已验证 preset: page filter (the Engine has no protocol or
  /// probe-status filter), so paging still walks the Japanese pool.
  bool _japanTcpVerifiedOnly = false;
  bool _japanBusy = false;
  final _hostProbe = VpnGateHostProbe();
  Map<String,int?> _measuredRtt = const {};
  String? _japanNotice;

  /// Local reputation learning (what actually worked on this device)
  /// plus the last ranked failover candidates for the runtime
  /// watchdog. The engine runs one chain session, so failover is
  /// sequential apply+verify, never parallel dual sessions.
  ChainExitReputationBook _reputation = ChainExitReputationBook();
  List<VpnGateServer> _failoverCandidates = const [];
  Timer? _watchdog;
  int _watchdogBad = 0;
  bool _watchdogBusy = false;
  DateTime? _watchdogCooldownUntil;
  final List<DateTime> _watchdogSwitches = [];

  /// Rows actually shown: the loaded page, narrowed by the preset filter.
  List<VpnGateServer> get _visibleServers => _japanTcpVerifiedOnly
      ? _directory.servers.where(vpnGateIsVerifiedTcp).toList()
      : _directory.servers;
  final _search = TextEditingController();

  /// The view the user opened. Null follows the draft, and offers countries
  /// before anything is chosen.
  bool? _countryView;
  bool get _countrySupported =>
      widget.allowCountry &&
      _controller.engineCapabilities?.vpnGateCountry == true;
  bool get _byCountry =>
      _countrySupported && (_countryView ?? !_draft.hasSelection);
  String? _nodeOperation, _nodeError;
  String _nodeEpoch = '';
  int _offset = 0, _query = 0;

  /// Offset of the page actually in [_directory]. Paging controls move
  /// [_offset] first and load after; labelling the old rows with the new
  /// range (or "51–50" on an empty page) misstates what is shown.
  int _directoryOffset = 0;
  int _refreshGeneration = 0;
  Future<void>? _refreshRequest;
  bool _cancellingRefresh = false;
  // v2.5 数据源刷新退避：自动刷新连续失败指数退避，手动不受限。
  final _refreshBackoff = VpnGateRefreshBackoff();
  String _lastRefreshStageSeen = 'idle';
  bool _refreshFailureCounted = false;

  void _noteRefreshStage(String stage) {
    if (stage == _lastRefreshStageSeen) return;
    final previous = _lastRefreshStageSeen;
    _lastRefreshStageSeen = stage;
    if (stage == 'complete') {
      _refreshBackoff.recordSuccess();
      _refreshFailureCounted = false;
    } else if (stage == 'failed' &&
        previous != 'failed' &&
        !_refreshFailureCounted) {
      _refreshBackoff.recordFailure(widget.now().millisecondsSinceEpoch);
      _refreshFailureCounted = true;
    } else if (stage != 'failed' && stage != 'complete') {
      // A new refresh is running: its outcome counts afresh.
      _refreshFailureCounted = false;
    }
  }
  bool _loading = false,
      _pollingRefresh = false,
      _saving = false,
      _ownsRefresh = false,
      _appResumed = true;
  bool get _foreground => _appResumed && widget.active;
  bool _accepted = false;
  bool get _sceneDraft => widget.draftProfile != null;
  UsqueProfile get _profile => widget.draftProfile ?? _controller.activeProfile;
  ScenarioGateLease? _borrowedReference(VpnGateSettings selection) {
    if (!_sceneDraft || !selection.hasSelection) return null;
    final references = [
      widget.preparedGateDraft,
      widget.retainedGateDraft,
    ].whereType<ScenarioGateLease>().where((value) => value.matches(selection));
    return references
            .where(
              (value) =>
                  value.sourceEpoch ==
                  _controller.networkSettings.state?.sourceEpoch,
            )
            .firstOrNull ??
        references.firstOrNull;
  }

  bool _borrowed(VpnGateSettings selection) =>
      _borrowedReference(selection) != null;
  String? _fetchError, _saveError;
  VpnGateSettings get _stored => VpnGateChainEditor.chainBaseline(_profile);

  /// L4 mode has no UDP chain transport, so UDP nodes cannot be used there.
  bool _l4Blocked(VpnGateServer server) =>
      server.requiresUdp && _profile.dataPlane == DataPlaneMode.l4Proxy;

  /// The enabled draft names a UDP node while L4 mode is active.
  bool get _modeConflict =>
      _draft.enabled &&
      (_draftServer?.matches(_draft) ?? false) &&
      _l4Blocked(_draftServer!);
  // A new settings snapshot can refresh a clean draft; it is not an edit.
  bool get _dirty => _draft != _baseline;
  AppController get _controller => widget.controller;

  /// Replaces the draft and reports it to the chain page.
  void _updateDraft(VpnGateSettings draft, VpnGateServer? server) {
    _draft = draft;
    _draftServer = server;
    widget.onDraftChanged?.call(draft, server);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _baseline = _stored;
    _draft =
        widget.initialDraft ??
        _baseline.copyWith(enabled: widget.initialEnabled);
    _draftServer = widget.initialServer;
    _controller.addListener(_settingsChanged);
    unawaited(
      ChainExitReputationStore.load().then((book) {
        if (mounted && _reputation.entries.isEmpty) _reputation = book;
      }),
    );
    // Runtime watchdog: sustained chain-exit failure while this page
    // is mounted/foreground switches to the next ranked candidate.
    // It cannot run in the background — that would need engine-side
    // session control, which this layer deliberately does not fake.
    _watchdog = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_watchdogTick()),
    );
    unawaited(_load(refreshIfOld: true));
    _hourly = Timer.periodic(const Duration(hours: 1), (_) {
      if (_foreground &&
          (widget.downloadOnFirstVisit || _directory.fetchedAt != null)) {
        unawaited(_refresh());
      }
    });
    _ageTick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_foreground) _agePulse.value++;
    });
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_foreground &&
          !_loading &&
          !_japanBusy &&
          !_pollingRefresh &&
          _refreshRequest == null &&
          !_cancellingRefresh &&
          _nodeOperation == null &&
          (_ownsRefresh || _directory.refreshing)) {
        unawaited(_pollRefresh());
      }
    });
  }

  void _settingsChanged() {
    final settings = _stored;
    if (!mounted || _saving || settings == _baseline) return;
    setState(() {
      if (!_dirty) {
        _updateDraft(
          settings,
          _directory.savedServer?.matches(settings) == true
              ? _directory.savedServer
              : null,
        );
      }
      _baseline = settings;
    });
  }

  @override
  void didUpdateWidget(covariant VpnGateChainEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _visibilityChanged();
    if (oldWidget.controller == _controller) return;
    _abandonRefresh(oldWidget.controller);
    oldWidget.controller.removeListener(_settingsChanged);
    _controller.addListener(_settingsChanged);
    _baseline = _stored;
    _updateDraft(_baseline, null);
    unawaited(_load(refreshIfOld: true));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    _visibilityChanged();
  }

  void _visibilityChanged() {
    _query++;
    _loading = false;
    if (_foreground) {
      unawaited(_load(refreshIfOld: true));
    } else if (_ownsRefresh) {
      unawaited(_cancelRefresh());
    }
    if (!_foreground && _nodeOperation != null) unawaited(_cancelNode());
  }

  @override
  void dispose() {
    _query++;
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_settingsChanged);
    _hourly?.cancel();
    _poll?.cancel();
    _ageTick?.cancel();
    _watchdog?.cancel();
    _agePulse.dispose();
    _search.dispose();
    if (_nodeOperation != null) unawaited(_cancelNode(rebuild: false));
    if (_scenePreparedDraft case final prepared?
        when widget.onRetainPreparedGate != null) {
      // The chain page retains this source's draft while another source is
      // shown. Its temporary configuration reference must survive with it.
      widget.onRetainPreparedGate!(prepared);
      _scenePreparedDraft = null;
    }
    unawaited(_releaseDraft());
    _abandonRefresh(_controller);
    super.dispose();
  }

  Future<void> _load({bool refreshIfOld = false}) async {
    if (!mounted || !_foreground) return;
    final query = ++_query;
    final refreshGeneration = _refreshGeneration;
    final startedDuringRefreshRequest = _refreshRequest != null;
    setState(() => _loading = true);
    try {
      final value = await _controller.listVpnGate(
        favoritesOnly: _favoritesOnly,
        countryCode: _country == 'ALL' || _country == 'UNKNOWN'
            ? null
            : _country,
        unknownCountry: _country == 'UNKNOWN',
        offset: _offset,
        sort: _sort,
      );
      if (!mounted ||
          !_foreground ||
          query != _query ||
          refreshGeneration != _refreshGeneration) {
        return;
      }
      _noteRefreshStage(value.refreshStage);
      if (_offset > 0 && _offset >= value.total) {
        // Pool shrank under us: land on the last page that still has
        // rows, not back at the first page.
        _offset = value.total == 0 ? 0 : ((value.total - 1) ~/ 50) * 50;
        await _load(refreshIfOld: refreshIfOld);
        return;
      }
      setState(() {
        _directory = value;
        _directoryOffset = _offset;
        _fetchError = null;
        if (!startedDuringRefreshRequest &&
            _refreshRequest == null &&
            value.refreshFinished) {
          _ownsRefresh = false;
        }
        if (_draftServer == null &&
            value.savedServer?.matches(_draft) == true) {
          _draftServer = value.savedServer;
        }
      });
      if (refreshIfOld &&
          (value.fetchedAt == null
              ? widget.downloadOnFirstVisit
              : widget.now().difference(value.fetchedAt!) >
                    const Duration(hours: 1))) {
        await _refresh();
      }
    } on Object {
      if (mounted && query == _query) {
        setState(
          () => _fetchError = _controller.strings.get('gate_fetch_error'),
        );
      }
      if (refreshIfOld &&
          widget.downloadOnFirstVisit &&
          mounted &&
          query == _query) {
        await _refresh();
      }
    } finally {
      if (mounted && query == _query) setState(() => _loading = false);
    }
  }

  Future<void> _pollRefresh() async {
    final query = _query;
    _pollingRefresh = true;
    try {
      // A directory query validates and sorts the entire pool before paging.
      // Status-only queries bypass that work and keep the visible rows intact.
      final value = await _controller.listVpnGate(statusOnly: true, limit: 1);
      if (!mounted ||
          !_foreground ||
          query != _query ||
          _nodeOperation != null) {
        return;
      }
      _noteRefreshStage(value.refreshStage);
      if (!value.refreshing) await _load();
    } on Object {
      if (mounted && _foreground && query == _query && _fetchError == null) {
        setState(
          () => _fetchError = _controller.strings.get('gate_fetch_error'),
        );
      }
    } finally {
      _pollingRefresh = false;
    }
  }

  Future<void> _refresh({bool manual = false}) async {
    if (!mounted ||
        _ownsRefresh ||
        _cancellingRefresh ||
        !_foreground ||
        _nodeOperation != null ||
        _saving) {
      return;
    }
    // Auto refresh backs off after repeated datasource failures;
    // a manual refresh is the user's explicit action and always runs.
    if (!manual &&
        !_refreshBackoff.allowsAuto(widget.now().millisecondsSinceEpoch)) {
      return;
    }
    final generation = ++_refreshGeneration;
    _query++;
    final controller = _controller;
    setState(() {
      _loading = false;
      _ownsRefresh = true;
      _fetchError = null;
    });
    final request = controller.refreshVpnGate();
    _refreshRequest = request;
    try {
      await request;
    } on Object catch (error) {
      if (!_refreshFailureCounted) {
        _refreshBackoff.recordFailure(widget.now().millisecondsSinceEpoch);
        _refreshFailureCounted = true;
      }
      if (mounted && generation == _refreshGeneration) {
        setState(() {
          _ownsRefresh = false;
          _fetchError = userFacingError(controller.strings, error);
        });
      }
    } finally {
      if (identical(_refreshRequest, request)) _refreshRequest = null;
    }
  }

  Future<void> _cancelRefresh() async {
    if (_cancellingRefresh) return;
    final generation = ++_refreshGeneration;
    _query++;
    final controller = _controller;
    final pending = _refreshRequest;
    setState(() {
      _cancellingRefresh = true;
      _loading = false;
    });
    try {
      await _stopRefresh(controller, pending);
    } on Object {
      if (mounted && generation == _refreshGeneration) {
        setState(
          () => _fetchError = _controller.strings.get('gate_fetch_error'),
        );
      }
    }
    if (mounted && generation == _refreshGeneration) {
      setState(() {
        _ownsRefresh = false;
        _cancellingRefresh = false;
      });
      await _load();
    }
  }

  Future<void> _stopRefresh(
    AppController controller,
    Future<void>? pending,
  ) async {
    try {
      await pending;
    } on Object {
      // A failed acknowledgement may still have started the native refresh.
    }
    await controller.refreshVpnGate(cancel: true);
  }

  void _abandonRefresh(AppController controller) {
    _refreshGeneration++;
    if (_ownsRefresh && !_cancellingRefresh) {
      unawaited(
        _stopRefresh(controller, _refreshRequest).catchError((Object _) {}),
      );
    }
    _ownsRefresh = false;
    _cancellingRefresh = false;
    _refreshRequest = null;
  }

  Future<void> _save() async {
    if (_saving || _accepted) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final target = _draft;
    final account = _controller.activeProfile.id;
    final intent = _controller.connectionIntent;
    // A country has no fixed configuration to prepare.
    if (target.hasSelection &&
        (target.enabled || _sceneDraft) &&
        !await (_sceneDraft
            ? _prepareSceneSelection(target)
            : _runNode('prepare', target.serverId, target.configSha256))) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    if (!mounted ||
        account != _controller.activeProfile.id ||
        intent != _controller.connectionIntent ||
        target != _draft) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    final base = _profile;
    final choice = ChainExit.gate(
      target.configured
          ? target
          : base.vpnGate.copyWith(enabled: target.enabled),
    );
    if (_sceneDraft) {
      setState(() {
        _saving = false;
        _accepted = true;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      // The parent scene now owns this prepared reference until it is saved or
      // discarded. Releasing it while popping this subpage could collect the
      // chosen configuration before the scene transaction retains it.
      final lease = target.hasSelection
          ? _scenePreparedDraft ?? _borrowedReference(target)
          : null;
      widget.onDraftGateLease?.call(lease);
      _scenePreparedDraft = null;
      widget.onDraftSelected!(
        base.copyWith(vpnGate: choice.gate, chainExit: choice.chain),
      );
      return;
    }
    if (!await confirmExitChoice(context, _controller, base, choice) ||
        !mounted ||
        intent != _controller.connectionIntent ||
        !sameExitInputs(_controller.activeProfile, base)) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    acknowledgeExitChoice(_controller, base, choice);
    final change = exitChange(base, choice);
    final saved = await _controller.saveNetwork(
      change.profile,
      changedFields: change.fields,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (saved) {
        _baseline = _stored;
        if (_draft != _baseline) {
          _updateDraft(
            _baseline,
            _directory.savedServer?.matches(_baseline) == true
                ? _directory.savedServer
                : _draftServer,
          );
        }
      } else {
        _saveError =
            _controller.networkSettings.saveError == 'VPN_GATE_SELECTION_STALE'
            ? 'gate_select_again'
            : 'gate_save_error';
      }
    });
    if (saved) {
      unawaited(_releaseDraft());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _controller.networkSettingsMessage ??
                _controller.strings.get('settings_unknown'),
          ),
        ),
      );
    }
  }

  Future<void> _releaseDraft() async {
    final sceneLease = _scenePreparedDraft;
    _scenePreparedDraft = null;
    if (sceneLease != null) {
      await ScenarioGateLeases.of(_controller).release(sceneLease);
    }
    final selection = _preparedDraft;
    _preparedDraft = null;
    if (selection == null || _borrowed(selection)) return;
    try {
      await _controller.vpnGateNode(
        VpnGateNodeRequest(
          operationId: _controller.newVpnGateOperationId(),
          action: 'release',
          serverId: selection.serverId,
          configSha256: selection.configSha256,
        ),
      );
    } on Object {
      // Service startup also sweeps abandoned temporary references.
    }
  }

  Future<bool> _prepareSceneSelection(VpnGateSettings selection) async {
    final previous = _scenePreparedDraft;
    final borrowed = _borrowedReference(selection);
    final lease = await ScenarioGateLeases.of(_controller).ensure(
      selection,
      existing: previous?.matches(selection) == true ? previous : borrowed,
      isCurrent: () =>
          mounted &&
          _foreground &&
          selection.serverId == _draft.serverId &&
          selection.configSha256 == _draft.configSha256,
      prepare: (epoch) => _runNode(
        'prepare',
        selection.serverId,
        selection.configSha256,
        expectedSourceEpoch: epoch,
      ),
    );
    if (!mounted) {
      if (lease != null &&
          !identical(lease, borrowed) &&
          !identical(lease, previous)) {
        unawaited(ScenarioGateLeases.of(_controller).release(lease));
      }
      return false;
    }
    if (lease == null) {
      setState(() => _saveError = 'gate_prepare_error');
      return false;
    }
    _scenePreparedDraft = identical(lease, borrowed) ? null : lease;
    if (previous != null && !identical(previous, lease)) {
      unawaited(ScenarioGateLeases.of(_controller).release(previous));
    }
    return true;
  }

  Future<void> _cancelNode({bool rebuild = true}) async {
    final operation = _nodeOperation;
    final epoch = _nodeEpoch;
    _nodeOperation = null;
    _nodeEpoch = '';
    if (operation == null) return;
    if (mounted && rebuild) setState(() {});
    try {
      await _controller.vpnGateNode(
        VpnGateNodeRequest(
          operationId: operation,
          action: 'cancel',
          expectedSourceEpoch: epoch,
        ),
      );
    } on Object {
      /* A disconnected service cannot complete a UI apply. */
    }
  }

  Future<bool> _runNode(
    String action,
    String id,
    String hash, {
    String expectedHash = '',
    String expectedSourceEpoch = '',
  }) async {
    if (_nodeOperation != null) return false;
    final operation = _controller.newVpnGateOperationId();
    final account = _controller.activeProfile.id;
    final intent = _controller.connectionIntent;
    setState(() {
      _nodeOperation = operation;
      _nodeEpoch = expectedSourceEpoch;
      _nodeError = null;
      _saveError = null;
    });
    try {
      await _controller.vpnGateNode(
        VpnGateNodeRequest(
          operationId: operation,
          action: action,
          serverId: id,
          configSha256: hash,
          expectedFavoriteHash: expectedHash,
          expectedSourceEpoch: expectedSourceEpoch,
        ),
      );
      while (mounted && _nodeOperation == operation && _foreground) {
        if (account != _controller.activeProfile.id ||
            intent != _controller.connectionIntent) {
          await _cancelNode();
          return false;
        }
        final progress = (await _controller.listVpnGate(
          limit: 1,
          statusOnly: true,
        )).nodeProgress;
        if (!mounted || _nodeOperation != operation) return false;
        if (progress.operationId != operation) {
          throw StateError('The node operation was replaced.');
        }
        if (progress.stage == 'complete') {
          if (action == 'prepare' && !_sceneDraft) {
            _preparedDraft = VpnGateSettings(serverId: id, configSha256: hash);
          }
          return true;
        }
        if (progress.stage == 'cancelled') return false;
        if (progress.stage == 'failed') {
          throw StateError(progress.error ?? 'Node preparation failed.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      return false;
    } on Object catch (error) {
      if (mounted && _nodeOperation == operation) {
        setState(() {
          _saveError = 'gate_prepare_error';
          _nodeError = userFacingError(_controller.strings, error);
        });
      }
      await _cancelNode();
      return false;
    } finally {
      if (mounted && _nodeOperation == operation) {
        setState(() {
          _nodeOperation = null;
          _nodeEpoch = '';
        });
      }
      if (mounted) unawaited(_load());
    }
  }

  Future<void> _favorite(VpnGateServer server, {bool update = false}) async {
    final favorite = server.favorite;
    final selected = _draft.copyWith(enabled: false);
    if (favorite != null &&
        selected.serverId == server.id &&
        selected.configSha256 == favorite.configSha256 &&
        (_sceneDraft || !_borrowed(selected) && _preparedDraft != selected) &&
        _nodeOperation == null) {
      // Retain the user's exact local draft before its favorite is changed.
      if (!await (_sceneDraft
          ? _prepareSceneSelection(selected)
          : _runNode('prepare', server.id, favorite.configSha256))) {
        return;
      }
    }
    if (favorite != null && !update) {
      try {
        await _controller.vpnGateNode(
          VpnGateNodeRequest(
            operationId: _controller.newVpnGateOperationId(),
            action: 'remove_favorite',
            serverId: server.id,
            configSha256: favorite.configSha256,
            expectedFavoriteHash: favorite.configSha256,
          ),
        );
        if (mounted) await _load();
      } on Object {
        if (mounted) setState(() => _saveError = 'gate_prepare_error');
      }
      return;
    }
    await _runNode(
      update ? 'update_favorite' : 'favorite',
      server.id,
      update ? favorite!.latestConfigSha256! : server.configSha256,
      expectedHash: favorite?.configSha256 ?? '',
    );
  }

  /// Japan-first quick preset: sets country/sort (and the page filter for
  /// 日本TCP已验证) and reloads. Manual filter changes clear the preset.
  void _applyPreset(VpnGateJapanPreset preset) {
    if (_saving || _japanBusy || _nodeOperation != null) return;
    setState(() {
      _favoritesOnly = false;
      _country = preset.country;
      _sort = preset.sort;
      _japanTcpVerifiedOnly = preset.tcpVerifiedOnly;
      _offset = 0;
      _japanNotice = preset.tcpVerifiedOnly
          ? '日本TCP已验证为本页过滤（引擎无协议/探测筛选）：每页 50 个日本节点中只显示已验证 TCP，翻页继续看；「一键日本链式」会全量扫描。'
          : null;
    });
    unawaited(_load());
  }

  /// Waits for an engine refresh to finish, starting one first when the
  /// list is missing or over an hour old. Returns a note when the scan
  /// has to fall back to the existing list, or null when it is fresh.
  Future<String?> _refreshJapanIfNeeded() async {
    final fetchedAt = _directory.sourceFetchedAt ?? _directory.fetchedAt;
    final stale =
        fetchedAt == null ||
        widget.now().difference(fetchedAt) > const Duration(hours: 1) ||
        _directory.total == 0;
    if (!stale && !_ownsRefresh && !_directory.refreshing) return null;
    if (stale && !_ownsRefresh && !_directory.refreshing) {
      // One-tap is a user action: manual refresh bypasses backoff.
      await _refresh(manual: true);
      if (!mounted || !_foreground) return '已取消，未做任何更改。';
      if (_fetchError != null && !_ownsRefresh) {
        return '刷新失败，已用现有列表扫描；';
      }
    }
    for (var attempt = 0; attempt < 60; attempt++) {
      if (!mounted || !_foreground) return '已取消，未做任何更改。';
      try {
        final value = await _controller.listVpnGate(
          statusOnly: true,
          limit: 1,
        );
        if (!value.refreshing) {
          if (mounted) setState(() => _ownsRefresh = false);
          return _fetchError == null ? null : '刷新失败，已用现有列表扫描；';
        }
      } on Object {
        return '刷新状态读取失败，已用现有列表扫描；';
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return '刷新未在 60 秒内完成，已用现有列表扫描；';
  }


  void _recordReputation(
    VpnGateServer server, {
    required bool success,
    double weight = 1,
  }) {
    _reputation.record(
      server.ip,
      server.protocol,
      success: success,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      weight: weight,
    );
    unawaited(ChainExitReputationStore.save(_reputation));
  }

  /// Exit verification gate: after applying [server], wait until the
  /// engine reports that exact node connected through the chain.
  /// Applying while disconnected only stores the selection, so the
  /// gate is skipped (and the node is not penalised). A hard engine
  /// error fails fast; a full-budget timeout is soft evidence because
  /// the WARP front hop may be the slow part.
  Future<ChainExitVerify> _verifyExit(
    VpnGateServer server, {
    required bool expectConnecting,
    Duration budget = const Duration(seconds: 45),
  }) async {
    final intent = _controller.connectionIntent;
    final started = DateTime.now();
    while (mounted && _foreground) {
      if (intent != _controller.connectionIntent) {
        return ChainExitVerify.skipped;
      }
      final snapshot = _controller.snapshot;
      final elapsed = DateTime.now().difference(started);
      final verdict = chainExitVerifyDecide(
        enabled: _baseline.enabled,
        expectConnecting: expectConnecting,
        phaseConnected: snapshot.isConnected,
        phaseError: snapshot.phase == ConnectionPhase.error,
        phaseTransitional: snapshot.isTransitional,
        chainStage: snapshot.chainExit.stage,
        gateStage: snapshot.vpnGate.stage,
        gateServerMatches: snapshot.vpnGate.server?.id == server.id,
        graceElapsed: elapsed > const Duration(seconds: 8),
        budgetElapsed: elapsed >= budget,
      );
      if (verdict != ChainExitVerify.pending) return verdict;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return ChainExitVerify.skipped;
  }

  /// Sequential hedged failover over ranked [chain]: apply, verify the
  /// exit, record local reputation, and move to the next candidate on
  /// save/verify failure. One engine session only — candidates are
  /// never dialed in parallel. Returns the last node tried and its
  /// verdict (verified / skipped-unverified / failed / timedOut).
  Future<(VpnGateServer, ChainExitVerify)> _applyChainWithFailover(
    List<VpnGateServer> chain, {
    int maxAttempts = 4,
  }) async {
    // Error counts as expecting: applying a new exit is the reconnect
    // attempt, so the gate must wait for it (watchdog path). Only a
    // plain disconnected apply skips verification.
    final expectConnecting =
        _controller.snapshot.isConnected ||
        _controller.snapshot.isTransitional ||
        _controller.snapshot.phase == ConnectionPhase.error;
    var node = chain.first;
    var verdict = ChainExitVerify.failed;
    for (var attempt = 0;
        attempt < chain.length && attempt < maxAttempts;
        attempt++) {
      node = chain[attempt];
      _selectServer(node);
      await _save();
      if (!mounted || !_foreground) return (node, ChainExitVerify.skipped);
      final applied = _saveError == null && node.matches(_baseline);
      if (!applied) {
        // Stale selection / prepare failure: soft evidence only.
        _recordReputation(node, success: false, weight: 0.5);
        verdict = ChainExitVerify.failed;
        continue;
      }
      verdict = await _verifyExit(node, expectConnecting: expectConnecting);
      switch (verdict) {
        case ChainExitVerify.verified:
          _recordReputation(node, success: true);
          return (node, verdict);
        case ChainExitVerify.skipped:
          return (node, verdict);
        case ChainExitVerify.failed:
          _recordReputation(node, success: false);
        case ChainExitVerify.timedOut:
          _recordReputation(node, success: false, weight: 0.5);
        case ChainExitVerify.pending:
          return (node, verdict);
      }
    }
    return (node, verdict);
  }

  /// Runtime watchdog tick (15 s, foreground page only): sustained
  /// chain-exit error switches to the next ranked candidate through
  /// the same apply+verify failover, with cooldown and an hourly cap
  /// so a flapping front hop cannot churn exits. Never touches a
  /// dirty draft or an in-flight operation.
  Future<void> _watchdogTick() async {
    if (!mounted ||
        !_foreground ||
        _sceneDraft ||
        _watchdogBusy ||
        _japanBusy ||
        _saving ||
        _dirty ||
        _nodeOperation != null ||
        !_baseline.enabled ||
        !_baseline.hasSelection ||
        _profile.chainSource != ChainSource.vpnGate) {
      return;
    }
    final snapshot = _controller.snapshot;
    final healthy =
        snapshot.isConnected &&
        snapshot.vpnGate.stage == 'connected' &&
        snapshot.chainExit.stage == 'connected';
    final hardBad =
        snapshot.phase == ConnectionPhase.error ||
        snapshot.chainExit.stage == 'error' ||
        snapshot.vpnGate.stage == 'error';
    if (healthy) {
      _watchdogBad = 0;
      return;
    }
    // Transitional = engine is already reconnecting; do not fight it.
    if (!hardBad) return;
    _watchdogBad++;
    final now = DateTime.now();
    _watchdogSwitches.removeWhere(
      (t) => now.difference(t) > const Duration(hours: 1),
    );
    var candidates = _failoverCandidates
        .where((c) => c.id != _baseline.serverId)
        .toList();
    if (candidates.isEmpty) {
      candidates = vpnGateFailoverChain(
        _directory.servers,
        l4: _profile.dataPlane == DataPlaneMode.l4Proxy,
        excludeIds: {_baseline.serverId},
        reputation: _reputation,
      );
    }
    final action = chainExitWatchdogDecide(
      enabled: _baseline.enabled,
      expectConnected: true,
      healthy: healthy,
      consecutiveBad: _watchdogBad,
      inCooldown:
          _watchdogCooldownUntil != null &&
          now.isBefore(_watchdogCooldownUntil!),
      switchesLastHour: _watchdogSwitches.length,
      hasCandidate: candidates.isNotEmpty,
      busyOrDirty: false,
    );
    if (action != ChainExitWatchdog.switchNode) return;
    _watchdogBusy = true;
    _watchdogBad = 0;
    _watchdogSwitches.add(now);
    _watchdogCooldownUntil = now.add(const Duration(minutes: 5));
    final dead = _directory.servers
        .where((c) => c.matches(_baseline))
        .firstOrNull;
    if (dead != null) _recordReputation(dead, success: false);
    try {
      if (mounted) {
        setState(
          () => _japanNotice = '链式出口持续异常，看门狗自动切换备选节点并验证出口…',
        );
      }
      final (node, verdict) = await _applyChainWithFailover(
        candidates,
        maxAttempts: 3,
      );
      if (!mounted) return;
      setState(
        () => _japanNotice = switch (verdict) {
          ChainExitVerify.verified =>
            '看门狗已自动切换链式出口：${node.countryCode ?? ''} · ${node.ip}，出口已验证连接。',
          ChainExitVerify.skipped =>
            '看门狗已切换链式出口：${node.countryCode ?? ''} · ${node.ip}（当前未连接，未验证出口）。',
          _ =>
            '看门狗切换后出口未确认（${node.countryCode ?? ''} · ${node.ip}），已记录本地信誉，冷却 5 分钟后可再切。',
        },
      );
    } finally {
      _watchdogBusy = false;
    }
  }

  /// 一键日本链式: refresh if needed, scan the Japanese pool (up to 500
  /// nodes), pick the best (verified first, TCP under L4, lowest ping,
  /// speed tiebreak, residential-hint bonus), then select + enable +
  /// apply through the existing [_save] flow. The chain itself goes via
  /// the Japan WARP front (50 ms hunt in the WARP Buff); this only picks
  /// the VPN Gate exit. No usable Japanese node is an honest error and
  /// changes nothing — another country is never substituted.
  Future<void> _oneTapJapan() async {
    if (_japanBusy || _saving || _nodeOperation != null || _cancellingRefresh) {
      return;
    }
    if (!_sceneDraft && _controller.snapshot.isTransitional) {
      setState(() => _japanNotice = '连接状态变化中，稍后再试，未做任何更改。');
      return;
    }
    setState(() {
      _japanBusy = true;
      _japanNotice =
          '正在并行扫描日/韩/台/港节点并实测延迟…链式经 WARP 前置（50ms 猎取）。';
    });
    try {
      final refreshNote = await _refreshJapanIfNeeded();
      if (!mounted || !_foreground) return;
      if (refreshNote != null && refreshNote.startsWith('已取消')) {
        setState(() => _japanNotice = refreshNote);
        return;
      }
      final l4 = _profile.dataPlane == DataPlaneMode.l4Proxy;
      // Parallel fetch: 4 countries at once, pages in parallel batches
      // (was up to 10 serial round trips for Japan alone).
      final scanned = <String, VpnGateServer>{};
      var total = 0;
      Future<void> scanCountry(String code) async {
        final first = await _controller.listVpnGate(
            countryCode: code, offset: 0, sort: VpnGateSort.status);
        total += first.total;
        void add(VpnGateDirectory page) {
          for (final server in page.servers) {
            scanned['${server.id}\n${server.configSha256}'] = server;
          }
        }
        add(first);
        final offsets = [
          for (var o = 50; o < first.total && o < 500; o += 50) o
        ];
        for (var i = 0; i < offsets.length; i += 4) {
          final pages = await Future.wait(offsets.skip(i).take(4).map(
              (o) => _controller.listVpnGate(
                  countryCode: code, offset: o, sort: VpnGateSort.status)));
          pages.forEach(add);
        }
      }
      await Future.wait(
          vpnGateFourCountries.keys.map(scanCountry));
      if (!mounted || !_foreground) return;
      // Real local RTT for the pre-ranked top 24, then composite rank
      // (pool stability + local reputation). Hedged probing: stagger
      // launches and stop once 5 hosts answered instead of waiting
      // out every timeout; only if too few answered do we fall back
      // to probing the rest (cache/inflight make that cheap).
      final preRanked = vpnGateFailoverChain(scanned.values,
          l4: l4, limit: 24, reputation: _reputation);
      _measuredRtt = await _hostProbe.probeHedged(preRanked);
      if (!mounted || !_foreground) return;
      if (_measuredRtt.values.whereType<int>().length < 3) {
        _measuredRtt = await _hostProbe.probeAll(preRanked);
        if (!mounted || !_foreground) return;
      }
      final chain = vpnGateFailoverChain(scanned.values,
          l4: l4,
          measuredRttMs: _measuredRtt,
          limit: 5,
          reputation: _reputation);
      _failoverCandidates = chain;
      final best = chain.firstOrNull;
      if (best == null) {
        setState(() {
          _japanNotice =
              '${refreshNote ?? ''}未找到可用的四国节点：已扫描 ${scanned.length}/$total 个'
              '（池探测失败${l4 ? '、L4 下 UDP' : ''}不选），未做任何更改，也不会拿其他国家冒充。可刷新后重试。';
        });
        return;
      }
      setState(() {
        _favoritesOnly = false;
        _country = best.countryCode?.toUpperCase() ?? 'JP';
        _sort = VpnGateSort.latency;
        _japanTcpVerifiedOnly = false;
        _offset = 0;
      });
      _selectServer(best);
      await _load();
      if (!mounted || !_foreground) return;
      String summaryOf(VpnGateServer node) {
        final probe = node.pool;
        final probeText = switch (probe?.vpnStatus) {
          VpnGateProbeStatus.verified =>
            '池探测已验证（检测于 ${_time(probe?.checkedAt)}）',
          VpnGateProbeStatus.failed => '池探测失败',
          _ => '池探测未验证',
        };
        final riskFlags =
            vpnGateVolunteerRiskFlags(node, now: widget.now());
        return '${node.countryCode ?? ''} · ${node.ip} · ${node.protocol?.toUpperCase() ?? '协议未报告'} · '
            '${node.pingMs == null ? 'ping 未报告' : '${node.pingMs} ms'} · '
            '${vpnGateResidentialLabel(node)} · $probeText'
            '（已扫描 ${scanned.length}/$total 个四国节点，实测主机RTT ${_measuredRtt.containsKey(node.id) ? (_measuredRtt[node.id] == null ? '超时' : '${_measuredRtt[node.id]}ms') : '竞速未测'}）'
            '\n为什么选它：${vpnGateRankExplanation(node, measuredRttMs: _measuredRtt, reputation: _reputation, l4: l4)}'
            '${riskFlags.isEmpty ? '' : '\n风险旗标：${riskFlags.join('、')}'}';
      }

      final summary = summaryOf(best);
      if (!_sceneDraft && _draft == _baseline && _draft.enabled) {
        setState(
          () => _japanNotice =
              '${refreshNote ?? ''}已是当前最优链式节点：$summary。',
        );
        return;
      }
      // Apply + exit-verification gate + sequential failover (scene
      // drafts only store the selection, so they keep the single
      // save). Save/verify failure records local reputation and moves
      // to the next ranked candidate, up to 4 attempts.
      var appliedNode = best;
      var verdict = ChainExitVerify.skipped;
      if (_sceneDraft) {
        await _save();
      } else {
        (appliedNode, verdict) = await _applyChainWithFailover(chain);
      }
      if (!mounted) return;
      final applied =
          _sceneDraft ? _accepted : _saveError == null && appliedNode.matches(_baseline);
      final verdictText = switch (verdict) {
        ChainExitVerify.verified => '出口已验证连接',
        ChainExitVerify.skipped => '当前未连接，未验证出口，连接后看门狗会盯着',
        ChainExitVerify.timedOut => '出口验证超时，已记录本地信誉',
        _ => '出口未确认，已记录本地信誉',
      };
      setState(() {
        // Name the node actually applied: after a failover that is a
        // backup, not the originally picked best in [summary].
        _japanNotice = applied
            ? '${refreshNote ?? ''}已一键应用四国最优链式：${summaryOf(appliedNode)}（$verdictText；备选 ${chain.length - 1} 个，失败自动转移）。'
            : '一键四国链式未确认应用（已选 ${summaryOf(appliedNode)}），请看下方错误后重试。';
      });
    } on Object catch (error) {
      if (mounted) {
        setState(
          () => _japanNotice =
              '一键四国链式失败：${userFacingError(_controller.strings, error)} 未确认应用，请刷新后重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _japanBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ControllerSelector<_GateView>(
    controller: _controller,
    active: (_) => _foreground,
    // Throughput and network-quality samples do not change this page.
    selector: (controller) => (
      catalogId: controller.strings.catalogId,
      phase: controller.snapshot.phase,
      gate: controller.snapshot.vpnGate,
      chain: controller.snapshot.chainExit,
      tcpSupported: controller.engineCapabilities?.vpnGateTcp ?? false,
      favoritesSupported:
          controller.engineCapabilities?.vpnGatePoolFavorites ?? false,
      countrySupported: _countrySupported,
      networkMessage: controller.networkSettingsMessage,
      refreshingNetworkSettings: controller.networkSettings.refreshing,
    ),
    builder: (context, _) {
      final strings = _controller.strings;
      final snapshot = _controller.snapshot;
      final refreshing = _ownsRefresh || _directory.refreshing;
      final supported =
          (_controller.engineCapabilities?.vpnGateTcp ?? false) &&
          (_controller.engineCapabilities?.vpnGatePoolFavorites ?? false);
      final onEnabledChanged = _saving || !supported
          ? null
          : (bool enabled) => setState(
              () =>
                  _updateDraft(_draft.copyWith(enabled: enabled), _draftServer),
            );
      final statusLabel = _sceneDraft
          ? null
          : !_dirty ||
                _controller.networkSettings.unconfirmed ||
                _controller.networkSettings.saveError != null
          ? _controller.networkSettingsMessage
          : null;
      // With nothing to apply or report, the bar would only hold a disabled
      // button, so it appears with the first edit, save or status instead.
      final showBar =
          _sceneDraft ||
          _dirty ||
          _saving ||
          _nodeOperation != null ||
          _nodeError != null ||
          _saveError != null ||
          statusLabel != null ||
          _controller.networkSettings.canRefresh;
      final bottomBar = VpnGateSelectionBar(
        strings: strings,
        onRefresh: !_sceneDraft && _controller.networkSettings.canRefresh
            ? () => _controller.networkSettings.refresh(requireRuntime: true)
            : null,
        refreshing: _controller.networkSettings.refreshing,
        statusLabel: statusLabel,
        draft: _draft,
        savedEnabled: _baseline.enabled,
        dirty: _sceneDraft || _dirty,
        connected: snapshot.isConnected,
        saving: _saving,
        preparing: _nodeOperation != null,
        server: _draftServer,
        saveError: _saveError,
        nodeError: _nodeError,
        saveLabel: _sceneDraft ? strings.get('scenario_choose_exit') : null,
        blockedReason: _modeConflict ? strings.chain('l4') : null,
        byCountry: _byCountry,
        onCancel: _cancelNode,
        onApply:
            _saving ||
                _nodeOperation != null ||
                !_sceneDraft && !_dirty ||
                !_sceneDraft && snapshot.isTransitional ||
                _draft.enabled && (!_draft.configured || !supported) ||
                _modeConflict
            ? null
            : _save,
      );
      final onRefresh = _nodeOperation != null || _cancellingRefresh || _japanBusy
          ? null
          : refreshing
          ? _cancelRefresh
          : () => unawaited(_refresh(manual: true));
      // Grouped page: headers interleaved with the same server rows (same
      // radio keys), so selection and paging behave as before.
      final visibleServers = _visibleServers;
      final groupedItems = <(VpnGateCountryGroup?, VpnGateServer?)>[
        for (final group in groupVpnGateByCountry(visibleServers,
            l4: _profile.dataPlane == DataPlaneMode.l4Proxy)) ...[
          (group, null),
          for (final server in group.servers) (null, server),
        ],
      ];
      final fetchedAt = _directory.sourceFetchedAt;
      // Row index by server identity, so findChildIndexCallback is a map
      // lookup instead of a linear scan per keyed row.
      final groupedIndex = <(String, String), int>{};
      for (var i = 0; i < groupedItems.length; i++) {
        final server = groupedItems[i].$2;
        if (server != null) {
          groupedIndex[(server.id, server.configSha256)] = i;
        }
      }
      final theme = Theme.of(context);
      final byCountry = _byCountry;
      final slivers = <Widget>[
        if (_countrySupported) SliverToBoxAdapter(child: _modeSwitch(strings)),
        SliverToBoxAdapter(
          child: FocusTraversalGroup(
            child: ContentSection(
              key: const ValueKey('chain-gate-directory'),
              title: strings.get('gate_servers'),
              gap: 12,
              subtitle: byCountry
                  ? strings.get('exit_gate_country_hint')
                  : '${strings.get('gate_source_metrics')} ${strings.get('gate_tcp_scope')}',
              // Refresh belongs to the list it updates, beside its heading.
              trailing: TextButton.icon(
                key: const ValueKey('vpn-gate-refresh'),
                onPressed: onRefresh,
                icon: Icon(
                  refreshing ? LucideIcons.x : LucideIcons.refreshCw,
                  size: 18,
                ),
                label: Text(
                  strings.get(refreshing ? 'cancel' : 'gate_refresh'),
                ),
              ),
              children: [
                // Only this label (and its stale warning) refreshes on the
                // minute pulse; the rest of the page does not rebuild.
                ValueListenableBuilder<int>(
                  valueListenable: _agePulse,
                  builder: (context, _, _) {
                    final now = widget.now();
                    final age = fetchedAt == null
                        ? null
                        : now.difference(fetchedAt);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          key: const ValueKey('vpn-gate-list-age'),
                          '${strings.get('gate_source_fetched')}: ${vpnGateObservationAge(fetchedAt, now, strings)}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (age != null && age > const Duration(hours: 3))
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: InlineStatus(
                              label: strings.get(
                                age > const Duration(hours: 24)
                                    ? 'gate_source_very_old'
                                    : 'gate_source_old',
                              ),
                              tone: StatusTone.warning,
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 16),
                if (_fetchError != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: WarningBanner(
                      title: strings.get('error_generic'),
                      message: _fetchError!,
                      danger: true,
                    ),
                  ),
                if (byCountry)
                  ..._countryHeader(strings)
                else ...[
                Wrap(
                  key: const ValueKey('vpn-gate-japan-presets'),
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    for (final preset in VpnGateJapanPreset.values)
                      ChoiceChip(
                        key: ValueKey('vpn-gate-preset-${preset.name}'),
                        label: Text(preset.label),
                        selected: preset.matches(
                          favoritesOnly: _favoritesOnly,
                          country: _country,
                          sort: _sort,
                          tcpVerifiedOnly: _japanTcpVerifiedOnly,
                        ),
                        onSelected:
                            _saving || _japanBusy || _nodeOperation != null
                            ? null
                            : (_) => _applyPreset(preset),
                      ),
                    FilledButton.icon(
                      key: const ValueKey('vpn-gate-one-tap-japan'),
                      onPressed:
                          !supported ||
                              _saving ||
                              _japanBusy ||
                              _nodeOperation != null ||
                              _cancellingRefresh
                          ? null
                          : () => unawaited(_oneTapJapan()),
                      icon: _japanBusy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(LucideIcons.zap, size: 16),
                      label: Text(_japanBusy ? '扫描四国节点中…' : '一键四国最优链式'),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '经日本 WARP 前置（Buff 50ms 猎取日本 colo）；池探测为远程镜像检测+检测时间，'
                    '无 OpenVPN 端口不做本地假探测；住宅仅主机名启发式，绝不冒充已证实。\n'
                    '$vpnGateVolunteerRiskNote',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_japanNotice != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: InlineStatus(
                      key: const ValueKey('vpn-gate-japan-notice'),
                      label: _japanNotice!,
                      tone: _japanBusy
                          ? StatusTone.neutral
                          : StatusTone.brand,
                    ),
                  ),
                Builder(builder: (context) {
                  final backoffNote = _refreshBackoff
                      .noteZh(widget.now().millisecondsSinceEpoch);
                  final now = DateTime.now();
                  final switchesLastHour = _watchdogSwitches
                      .where(
                        (t) =>
                            now.difference(t) <= const Duration(hours: 1),
                      )
                      .length;
                  final health = chainSessionHealth(
                    enabled: _baseline.enabled &&
                        _profile.chainSource == ChainSource.vpnGate,
                    phaseConnected: snapshot.isConnected,
                    phaseError: snapshot.phase == ConnectionPhase.error,
                    phaseTransitional: snapshot.isTransitional,
                    chainStage: snapshot.chainExit.stage,
                    gateStage: snapshot.vpnGate.stage,
                    consecutiveBad: _watchdogBad,
                    switchesLastHour: switchesLastHour,
                    inCooldown: _watchdogCooldownUntil != null &&
                        now.isBefore(_watchdogCooldownUntil!),
                  );
                  return Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '会话健康：${health.labelZh} · ${health.detailZh}'
                      '${backoffNote == null ? '' : '\n$backoffNote'}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 8),
                VpnGateFilters(
                  strings: strings,
                  favoritesOnly: _favoritesOnly,
                  favoriteCount: _directory.favoriteCount,
                  country: _country,
                  countries: _directory.countries,
                  onScopeChanged: (favorites) {
                    if (_japanBusy) return;
                    setState(() {
                      _favoritesOnly = favorites;
                      _country = 'ALL';
                      _japanTcpVerifiedOnly = false;
                      _offset = 0;
                    });
                    unawaited(_load());
                  },
                  onCountryChanged: _saving || _japanBusy
                      ? null
                      : (country) {
                          setState(() {
                            _country = country;
                            _japanTcpVerifiedOnly = false;
                            _offset = 0;
                          });
                          unawaited(_load());
                        },
                  sort: _sort,
                  onSortChanged: _saving || _japanBusy
                      ? null
                      : (sort) {
                          setState(() {
                            _sort = sort;
                            _japanTcpVerifiedOnly = false;
                            _offset = 0;
                          });
                          unawaited(_load());
                        },
                ),
                ],
                if (_loading || refreshing || _japanBusy)
                  const LinearProgressIndicator(minHeight: 2),
                if (!byCountry && visibleServers.isEmpty && !_loading)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      _japanTcpVerifiedOnly && _directory.servers.isNotEmpty
                          ? '本页 50 个日本节点中无已验证 TCP，翻下一页继续，或点「一键日本链式」全量扫描。'
                          : strings.get(
                              _favoritesOnly
                                  ? 'gate_favorites_empty'
                                  : 'gate_empty',
                            ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (byCountry)
          SliverList.list(children: _countryRows(strings))
        else
        SliverList.builder(
          itemCount: groupedItems.length,
          findChildIndexCallback: (key) =>
              key is ValueKey<(String, String)>
              ? groupedIndex[key.value]
              : null,
          itemBuilder: (context, index) {
            final (group, server) = groupedItems[index];
            if (group != null) return _groupHeader(group, theme);
            // Rows show observation ages too: refresh built rows on the
            // minute pulse without rebuilding the page around them. The
            // key stays on the direct sliver child for element reuse.
            return ValueListenableBuilder<int>(
              key: ValueKey((server!.id, server.configSha256)),
              valueListenable: _agePulse,
              builder: (context, _, _) => _serverRow(server, strings),
            );
          },
        ),
        SliverToBoxAdapter(
          child: PanelStack(
            spacing: 28,
            children: [
              if (!byCountry)
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '${strings.get('gate_paging').replaceAll('{current}', '${_directory.total == 0 || _directory.servers.isEmpty ? 0 : _directoryOffset + 1}–${_directoryOffset + _directory.servers.length}').replaceAll('{total}', '${_directory.total}')}'
                    '${_japanTcpVerifiedOnly ? ' · 本页已验证TCP ${visibleServers.length}/${_directory.servers.length}' : ''}',
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: strings.get('gate_previous'),
                        onPressed:
                            _directoryOffset == 0 || _loading || _japanBusy
                            ? null
                            : () {
                                setState(
                                  () => _offset = (_directoryOffset - 50)
                                      .clamp(0, _directory.total),
                                );
                                unawaited(_load());
                              },
                        icon: const Icon(LucideIcons.chevronLeft),
                      ),
                      IconButton(
                        tooltip: strings.get('gate_next'),
                        onPressed:
                            _directoryOffset + _directory.servers.length >=
                                    _directory.total ||
                                _loading ||
                                _japanBusy
                            ? null
                            : () {
                                setState(
                                  () => _offset = _directoryOffset + 50,
                                );
                                unawaited(_load());
                              },
                        icon: const Icon(LucideIcons.chevronRight),
                      ),
                    ],
                  ),
                ],
              ),
              // Provenance and licensing stay one tap away instead of
              // trailing the list as a second section.
              ContentSection(
                children: [
                  ExpansionTile(
                    key: const PageStorageKey<String>(
                      'vpn-gate-source-details',
                    ),
                    tilePadding: EdgeInsets.zero,
                    title: Text(strings.get('gate_directory')),
                    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                    childrenPadding: const EdgeInsets.only(bottom: 12),
                    children: [
                      Text(
                        '${strings.get('gate_source_fetched')}: ${_time(_directory.sourceFetchedAt)}',
                      ),
                      Text(
                        '${strings.get('gate_received')}: ${_directory.fetchedAt?.toLocal().toString().split('.').first ?? '—'}',
                      ),
                      PageStorage(
                        bucket: _directoryTextStorage,
                        child: SelectableText(
                          '${strings.get('gate_source')}: ${_directory.sourceUrl == 'bundled-snapshot' ? '内置快照（离线兜底）' : _directory.sourceUrl ?? '—'}',
                        ),
                      ),
                      Text(
                        strings.get(
                          _directory.fetchedAt == null
                              ? 'gate_no_cache'
                              : _directory.cached
                              ? 'gate_cached'
                              : 'gate_verified',
                        ),
                      ),
                      Text(strings.get('gate_freshness')),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton(
                          onPressed: () => showLicensePage(
                            context: context,
                            applicationName: 'ZERO',
                          ),
                          child: Text(
                            MaterialLocalizations.of(context).licensesPageTitle,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_directory.failures.isNotEmpty)
                    ExpansionTile(
                      key: const PageStorageKey<String>(
                        'vpn-gate-directory-failures',
                      ),
                      title: Text(strings.get('gate_fetch_error')),
                      children: [
                        for (final failure in _directory.failures)
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: PageStorage(
                              bucket: _directoryTextStorage,
                              child: SelectableText(failure),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ];
      final page = widget.chainPageBuilder(
        enabled: _draft.enabled,
        onEnabledChanged: onEnabledChanged,
        bottomBar: showBar ? bottomBar : null,
        warning: !supported
            ? WarningBanner(
                title: strings.get('error_generic'),
                message: strings.vpnGateUnsupported,
              )
            : null,
        slivers: slivers,
      );
      final refreshable = page;
      return UnsavedChangesGuard(
        key: widget.leaveGuardKey,
        strings: strings,
        dirty: !_accepted && (_dirty || widget.otherPending),
        saving: _saving,
        child: RadioGroup<(String, String)>(
          groupValue: _draft.country.isNotEmpty
              ? (_countryRow, _draft.country)
              : (_draft.serverId, _draft.configSha256),
          onChanged: (value) {
            if (value == null || _saving || _japanBusy || _nodeOperation != null) {
              return;
            }
            if (value.$1 == _countryRow) {
              _selectCountry(value.$2);
              return;
            }
            final server = _directory.servers
                .where((server) => (server.id, server.configSha256) == value)
                .firstOrNull;
            if (server != null && !_l4Blocked(server)) _selectServer(server);
          },
          child: refreshable,
        ),
      );
    },
  );
  /// Probe-status/protocol group header for the loaded page.
  Widget _groupHeader(VpnGateCountryGroup group, ThemeData theme) {
    final hints = group.servers.where((s) => vpnGateResidentialHint(s) != null).length;
    return Padding(
      key: ValueKey('vpn-gate-group-${group.code}'),
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Row(
        children: [
          Flexible(
            child: Text(
              '${group.label} · ${group.servers.length} · 延迟排行${group.bestPingMs == null ? '' : ' · 最低 ${group.bestPingMs}ms'}'
              '${hints > 0 ? ' · 疑似住宅 $hints（未证实）' : ''}',
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 12),
          const Expanded(child: Divider(height: 1)),
        ],
      ),
    );
  }

  /// Country rows share the page's radio group with the server rows.
  static const _countryRow = 'country';

  Widget _modeSwitch(AppStrings strings) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: LayoutBuilder(
      builder: (context, constraints) => SegmentedButton<bool>(
        key: const ValueKey('vpn-gate-mode'),
        direction:
            constraints.maxWidth < 320 ||
                MediaQuery.textScalerOf(context).scale(1) > 1.3
            ? Axis.vertical
            : Axis.horizontal,
        showSelectedIcon: false,
        segments: [
          ButtonSegment(
            value: true,
            icon: const Icon(LucideIcons.mapPin, size: 18),
            label: Text(strings.get('region_mode_smart')),
          ),
          ButtonSegment(
            value: false,
            icon: const Icon(LucideIcons.server, size: 18),
            label: Text(strings.get('region_mode_manual')),
          ),
        ],
        selected: {_byCountry},
        onSelectionChanged: _saving
            ? null
            : (selection) => _showCountries(selection.first),
      ),
    ),
  );

  void _showCountries(bool countries) {
    // Favorites carry no current test results to count.
    final reload = countries && _favoritesOnly;
    setState(() {
      _countryView = countries;
      if (reload) {
        _favoritesOnly = false;
        _offset = 0;
      }
    });
    if (reload) unawaited(_load());
  }

  Map<String, int> get _countryCounts =>
      ExitRegionSources.verifiedGateCountries(_directory);

  List<Widget> _countryHeader(AppStrings strings) => [
    if (_profile.dataPlane == DataPlaneMode.l4Proxy)
      HintText(strings.get('gate_udp_l4')),
    if (_countryCounts.length > 8)
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: TextField(
          key: const ValueKey('vpn-gate-country-search'),
          controller: _search,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            isDense: true,
            prefixIcon: const Icon(LucideIcons.search, size: 18),
            hintText: strings.get('geo_search'),
          ),
        ),
      ),
  ];

  List<Widget> _countryRows(AppStrings strings) {
    final counts = _countryCounts;
    final chosen = _draft.country;
    final listed = ExitRegionSources.rankCountries(
      strings,
      counts,
      query: _search.text,
    );
    if (listed.isEmpty && chosen.isEmpty) {
      return [
        if (!_loading && !_ownsRefresh && !_directory.refreshing)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(strings.get('gate_empty')),
          ),
      ];
    }
    return [
      // A saved country stays visible after its nodes drop off the list.
      if (chosen.isNotEmpty && !counts.containsKey(chosen))
        _countryTile(strings, chosen, null),
      for (final code in listed) _countryTile(strings, code, counts[code]),
    ];
  }

  Widget _countryTile(AppStrings strings, String code, int? count) =>
      RadioListTile<(String, String)>(
        key: ValueKey('vpn-gate-country-$code'),
        contentPadding: EdgeInsets.zero,
        value: (_countryRow, code),
        enabled: !_saving && _nodeOperation == null,
        title: Row(
          children: [
            CountryFlag(countryCode: code),
            const SizedBox(width: 10),
            Expanded(child: Text(strings.countryName(code))),
          ],
        ),
        subtitle: Text(
          count == null
              ? strings.get('region_none_now')
              : strings.get('exit_nodes_count').replaceAll('{n}', '$count'),
        ),
      );

  void _selectCountry(String code) {
    if (_draft.country != code) unawaited(_releaseDraft());
    setState(() {
      _updateDraft(_draft.copyWith(enabled: true, country: code), null);
      _saveError = null;
    });
  }

  Widget _serverRow(VpnGateServer server, AppStrings strings) {
    final selected = server.matches(_draft);
    final enabled = !_saving && !_japanBusy && _nodeOperation == null;
    final supported =
        _controller.engineCapabilities?.vpnGatePoolFavorites ?? false;
    final favorite = server.favorite;
    return VpnGateServerRow(
      key: ValueKey((server.id, server.configSha256)),
      server: server,
      strings: strings,
      now: widget.now(),
      selected: selected,
      chainLayout: true,
      l4Blocked: _l4Blocked(server),
      saved:
          _profile.chainSource == ChainSource.vpnGate &&
          _baseline.enabled &&
          server.matches(_baseline),
      current:
          _controller.snapshot.isConnected &&
          _controller.snapshot.chainExit.currentProfile == null &&
          _controller.snapshot.vpnGate.connected &&
          _controller.snapshot.vpnGate.server?.id == server.id &&
          _controller.snapshot.vpnGate.server?.configSha256 ==
              server.configSha256,
      onSelect: !enabled ? null : () => _selectServer(server),
      onFavorite:
          !supported ||
              _japanBusy ||
              (favorite == null && (_saving || _nodeOperation != null))
          ? null
          : () => _favorite(server),
      onUpdateFavorite:
          !supported || _saving || _japanBusy || _nodeOperation != null
          ? null
          : () => _favorite(server, update: true),
    );
  }

  /// Choosing a node also turns the chain on in the draft; nothing changes
  /// until the draft is applied.
  void _selectServer(VpnGateServer server) {
    if (!server.matches(_draft)) unawaited(_releaseDraft());
    setState(() {
      _updateDraft(_draft.copyWith(enabled: true, server: server), server);
      _saveError = null;
    });
  }

  String _time(DateTime? value) =>
      value?.toLocal().toString().split('.').first ?? '—';
}
