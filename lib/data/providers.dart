import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api.dart';
import '../core/offline_queue.dart';
import '../core/telemetry.dart';
import '../models/models.dart';
import 'repository.dart';

final apiClientProvider = Provider<ApiClient>((ref) => ApiClient());

/* --------------------------------------------------------------- appearance */

/// Light / dark, as the prototype's `body.light` toggle. Persisted so the
/// choice survives a restart.
class ThemeModeNotifier extends Notifier<bool> {
  static const _key = 'pfep.theme.light';

  @override
  bool build() {
    unawaited(_restore());
    return false;
  }

  Future<void> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    final light = prefs.getBool(_key);
    if (light != null && light != state) state = light;
  }

  Future<void> toggle() async {
    state = !state;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, state);
  }
}

final themeModeProvider = NotifierProvider<ThemeModeNotifier, bool>(ThemeModeNotifier.new);

/// The role whose navigation and screens are currently rendered.
///
/// Normally this is just the signed-in role. An Admin can preview another
/// role's layout from the top bar; that changes what is *shown*, never what is
/// permitted - every request still goes out as the real user and the API
/// enforces the real role.
class EffectiveRoleNotifier extends Notifier<String> {
  String? _override;

  @override
  String build() {
    final role = ref.watch(sessionProvider.select((s) => s.user?.role)) ?? 'Viewer';
    if (role != 'Admin') _override = null;
    return _override ?? role;
  }

  void set(String role) {
    final real = ref.read(sessionProvider).user?.role;
    if (real != 'Admin') return;
    _override = role == real ? null : role;
    state = role;
  }
}

final effectiveRoleProvider =
    NotifierProvider<EffectiveRoleNotifier, String>(EffectiveRoleNotifier.new);

final repositoryProvider = Provider<PfepRepository>((ref) => PfepRepository(ref.watch(apiClientProvider)));

/* ------------------------------------------------------------------ session */

/// How far the check of a session kept on this device has come.
enum KeptSession { checking, unreachable }

class SessionState {
  const SessionState({
    this.user,
    this.customers = const [],
    this.activeCustomerId,
    this.loading = true,
    this.error,
    this.kept,
  });

  final AppUser? user;
  final List<Customer> customers;
  final String? activeCustomerId;
  final bool loading;
  final String? error;

  /// Set from the start of the app until the server has said whether it still
  /// honours the kept session, or it was given up. Never set again after that.
  final KeptSession? kept;

  bool get signedIn => user != null;

  Customer? get activeCustomer {
    if (customers.isEmpty) return null;
    return customers.firstWhere(
      (c) => c.id == activeCustomerId,
      orElse: () => customers.first,
    );
  }

  SessionState copyWith({
    AppUser? user,
    List<Customer>? customers,
    String? activeCustomerId,
    bool? loading,
    String? error,
    bool clearUser = false,
    bool clearError = false,
  }) =>
      SessionState(
        user: clearUser ? null : (user ?? this.user),
        customers: customers ?? this.customers,
        activeCustomerId: activeCustomerId ?? this.activeCustomerId,
        loading: loading ?? this.loading,
        error: clearError ? null : (error ?? this.error),
      );
}

class SessionNotifier extends Notifier<SessionState> {
  static const _tokenKey = 'pfep.auth.token';
  static const _customerKey = 'pfep.active.customer';

  PfepRepository get _repo => ref.read(repositoryProvider);
  ApiClient get _api => ref.read(apiClientProvider);

  Timer? _checkAgain;
  bool _checking = false;

  @override
  SessionState build() {
    ref.onDispose(() => _checkAgain?.cancel());
    unawaited(restore());
    return const SessionState(kept: KeptSession.checking);
  }

  /// Re-uses a saved token so the field team is not asked to sign in every
  /// time the app is reopened at a vendor site.
  ///
  /// Only a refusal by the server ends that session. No answer says nothing
  /// about it, and signing in again would need the signal that is missing: it
  /// is kept, and asked about again every ten seconds.
  Future<void> restore() async {
    if (_checking) return;
    _checking = true;
    _checkAgain?.cancel();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (state.kept == null) return;
      final token = prefs.getString(_tokenKey);
      final customerId = prefs.getString(_customerKey);
      if (token == null) {
        state = const SessionState(loading: false);
        return;
      }
      _api.setToken(token);
      final me = await _repo.me().timeout(const Duration(seconds: 30));
      // Given up for someone else's sign-in while it was asked.
      if (state.kept == null) return;
      // Load this user's own offline queue (keyed per user, so a shared device
      // never flushes another user's work).
      await OfflineQueue.instance.useUser(me.user.id);
      // Usage analytics, before the state change so the screen it leads to is
      // already theirs. Fire and forget.
      _identify(me.user);
      state = SessionState(
        user: me.user,
        customers: me.customers,
        activeCustomerId: customerId ?? (me.customers.isEmpty ? null : me.customers.first.id),
        loading: false,
      );
    } catch (e) {
      if (state.kept == null) return;
      if (e is ApiException && e.refusesSession) {
        await signOut();
      } else {
        state = const SessionState(kept: KeptSession.unreachable);
        _checkAgain = Timer(const Duration(seconds: 10), restore);
      }
    } finally {
      _checking = false;
    }
  }

  /// "Try again", while the server cannot be reached.
  void retryRestore() {
    if (state.kept == null) return;
    state = const SessionState(kept: KeptSession.checking);
    unawaited(restore());
  }

  Future<void> signIn(String username, String password) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      final res = await _repo.login(username, password, device: _deviceLabel());
      _api.setToken(res.token);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, res.token);

      final me = await _repo.me();
      await OfflineQueue.instance.useUser(me.user.id);
      final saved = prefs.getString(_customerKey);
      final active = me.customers.any((c) => c.id == saved)
          ? saved
          : (me.customers.isEmpty ? null : me.customers.first.id);

      // Before the state change, so the screen it leads to is already theirs.
      _identify(me.user);
      state = SessionState(user: me.user, customers: me.customers, activeCustomerId: active, loading: false);
    } on ApiException catch (e) {
      state = state.copyWith(loading: false, error: e.message);
    } catch (e) {
      state = state.copyWith(loading: false, error: '$e');
    }
  }

  /// Usage analytics: who this is (the opaque user id and the role only,
  /// never the username or name). Fire and forget.
  void _identify(AppUser user) => Telemetry.signedIn(userId: user.id, role: user.role);

  Future<void> signOut() async {
    // Not awaited: sign-out never waits for analytics.
    Telemetry.signedOut();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenKey);
    _api.setToken(null);
    // Switch the offline queue off this user: their unsynced ops stay persisted
    // under their own key and come back when they sign in again on this device.
    await OfflineQueue.instance.useUser(null);
    state = const SessionState(loading: false);
  }

  Future<void> setCustomer(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_customerKey, id);
    state = state.copyWith(activeCustomerId: id);
    ref.invalidate(dashboardProvider);
    ref.invalidate(myWorkProvider);
    ref.invalidate(reviewQueueProvider);
    ref.invalidate(recordsProvider);
    ref.invalidate(fieldConfigProvider);
  }

  Future<void> refreshCustomers() async {
    try {
      final list = await _repo.customers();
      state = state.copyWith(customers: list);
    } catch (_) {
      // keep the cached list; the banner already tells the user we are offline
    }
  }

  String _deviceLabel() {
    if (kIsWeb) return 'WEB';
    return defaultTargetPlatform.name.toUpperCase();
  }
}

final sessionProvider = NotifierProvider<SessionNotifier, SessionState>(SessionNotifier.new);

final activeCustomerIdProvider = Provider<String?>((ref) => ref.watch(sessionProvider).activeCustomerId);

/* ------------------------------------------------------------- connectivity */

/// Polls the API so the UI can show an honest online/offline pill and flush
/// the offline queue the moment a connection returns.
class ConnectivityNotifier extends Notifier<bool> {
  Timer? _timer;

  @override
  bool build() {
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => check());
    ref.onDispose(() => _timer?.cancel());
    unawaited(check());
    return true;
  }

  Future<bool> check() async {
    if (ref.read(sessionProvider).user == null) return state;
    final ok = await ref.read(repositoryProvider).ping();
    if (ok != state) state = ok;
    if (ok && OfflineQueue.instance.length > 0) {
      try {
        await ref.read(repositoryProvider).flushQueue();
        ref.invalidate(myWorkProvider);
        ref.invalidate(recordsProvider);
      } catch (_) {
        // stay queued; the sync screen has a manual retry
      }
    }
    return ok;
  }
}

final connectivityProvider = NotifierProvider<ConnectivityNotifier, bool>(ConnectivityNotifier.new);

final queueCountProvider = StreamProvider<int>((ref) {
  final controller = StreamController<int>();
  void emit() => controller.add(OfflineQueue.instance.length);
  OfflineQueue.instance.addListener(emit);
  emit();
  ref.onDispose(() {
    OfflineQueue.instance.removeListener(emit);
    controller.close();
  });
  return controller.stream;
});

/* ------------------------------------------------------------------- data */

final dashboardProvider = FutureProvider.autoDispose<Dashboard?>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  if (cid == null) return null;
  return ref.watch(repositoryProvider).dashboard(cid);
});

final myWorkProvider = FutureProvider.autoDispose<MyWork>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  return ref.watch(repositoryProvider).myWork(customerId: cid);
});

final reviewQueueProvider = FutureProvider.autoDispose<List<PfepRecord>>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  return ref.watch(repositoryProvider).reviewQueue(customerId: cid);
});

class RecordFilter {
  const RecordFilter({this.status, this.query, this.mine = false});

  final String? status;
  final String? query;
  final bool mine;

  @override
  bool operator ==(Object other) =>
      other is RecordFilter && other.status == status && other.query == query && other.mine == mine;

  @override
  int get hashCode => Object.hash(status, query, mine);
}

class RecordFilterNotifier extends Notifier<RecordFilter> {
  @override
  RecordFilter build() {
    // A collector's record list is always their own work - the screen is headed
    // "My submissions" and the sidebar badge counts the same rows. Defaulting it
    // here rather than in the screen's initState keeps the two in step on the
    // first frame; otherwise the badge counts the whole customer until the
    // screen has mounted and corrected the filter.
    //
    // `select` narrows the dependency to the role, so refreshing the customer
    // list does not throw away a filter the user has chosen.
    final isCollector =
        ref.watch(sessionProvider.select((s) => s.user?.isCollector ?? false));
    return RecordFilter(mine: isCollector);
  }

  void set(RecordFilter next) => state = next;
}

final recordFilterProvider =
    NotifierProvider<RecordFilterNotifier, RecordFilter>(RecordFilterNotifier.new);

final recordsProvider = FutureProvider.autoDispose<List<PfepRecord>>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  if (cid == null) return [];
  final f = ref.watch(recordFilterProvider);
  return ref.watch(repositoryProvider).records(cid, status: f.status, q: f.query, mine: f.mine);
});

final recordProvider = FutureProvider.autoDispose.family<PfepRecord, String>(
  (ref, id) => ref.watch(repositoryProvider).record(id),
);

final fieldConfigProvider = FutureProvider.autoDispose<FieldConfig?>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  if (cid == null) return null;
  return ref.watch(repositoryProvider).fieldConfig(cid);
});

/// BRD 4.3 - whether the server's optional vendor-distance lookup is switched
/// on, so the vendor screen offers the action or explains why it cannot.
final distanceStatusProvider = FutureProvider<DistanceStatus>(
  (ref) => ref.watch(repositoryProvider).distanceStatus(),
);

/// BRD 4.8 - the label formats for the active customer, with the tokens and
/// examples the editor previews against.
final labelTemplatesProvider = FutureProvider.autoDispose<LabelTemplateConfig?>((ref) async {
  final cid = ref.watch(activeCustomerIdProvider);
  if (cid == null) return null;
  return ref.watch(repositoryProvider).labelTemplates(cid);
});

final partSearchProvider = FutureProvider.autoDispose.family<List<Part>, String>((ref, q) async {
  final cid = ref.watch(activeCustomerIdProvider);
  if (cid == null) return [];
  return ref.watch(repositoryProvider).parts(cid, q: q.isEmpty ? null : q);
});

final vendorsProvider = FutureProvider.autoDispose<List<Vendor>>(
  (ref) => ref.watch(repositoryProvider).vendors(),
);

final usersProvider = FutureProvider.autoDispose<List<AppUser>>(
  (ref) => ref.watch(repositoryProvider).users(),
);

final auditProvider = FutureProvider.autoDispose.family<List<AuditEntry>, String?>((ref, q) async {
  final cid = ref.watch(activeCustomerIdProvider);
  return ref.watch(repositoryProvider).audit(customerId: cid, q: q);
});
