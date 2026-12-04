import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;

/// Only web deployments served by the trusted Cloudflare Worker use the
/// guarded write proxy. Auth sign-in, refresh and public reads remain direct.
class GuardedSupabaseClient extends http.BaseClient {
  GuardedSupabaseClient({
    required this.project,
    required this.appOrigin,
    required this.onRejected,
    http.Client? inner,
  }) : _inner = inner ?? http.Client();

  final Uri project;
  final Uri appOrigin;
  final void Function(String token, String reason) onRejected;
  final http.Client _inner;
  static const _functions = {
    'delete-account', 'admin-delete-account', 'totp-recovery',
    'billing-checkout', 'billing-cancel-subscription', 'billing-change-plan',
  };
  static const _methods = {'POST','PUT','PATCH','DELETE'};

  static String? sessionId(String? token) {
    if (token == null) return null;
    try {
      final payload = jsonDecode(utf8.decode(base64Url.decode(
        base64Url.normalize(token.split('.')[1]))));
      return payload is Map && payload['role'] == 'authenticated'
          ? payload['session_id']?.toString() : null;
    } catch (_) { return null; }
  }

  static bool supports(Uri uri) =>
      uri.scheme == 'https' && const {
        'www.sharemarium.com', 'sharemarium.com',
        'sharemarium-staging.sharemarium.workers.dev', 'staging.sharemarium.com',
      }.contains(uri.host);

  static bool protects(String method, String path) =>
      _methods.contains(method) &&
      (RegExp(r'^/rest/v1/(rpc/)?[a-zA-Z0-9_]+$').hasMatch(path) ||
       path == '/storage/v1/object/avatars' ||
       path.startsWith('/storage/v1/object/avatars/') ||
       (method == 'POST' && path.startsWith('/functions/v1/') &&
        _functions.contains(path.substring('/functions/v1/'.length))));

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    String? auth;
    for (final entry in request.headers.entries) {
      if (entry.key.toLowerCase() == 'authorization') { auth = entry.value; break; }
    }
    final token = auth != null && auth.toLowerCase().startsWith('bearer ')
        ? auth.substring(7) : null;
    if (request.url.origin != project.origin ||
        !protects(request.method, request.url.path) ||
        sessionId(token) == null) {
      return _inner.send(request);
    }
    final bytes = await request.finalize().toBytes();
    final proxy = http.Request(request.method, appOrigin.resolve(
      '/api/session-protected' + request.url.path +
      (request.url.hasQuery ? '?' + request.url.query : ''),
    ));
    proxy.bodyBytes = bytes;
    proxy.headers.addAll(request.headers);
    proxy.followRedirects = false;
    final response = await _inner.send(proxy);
    final reason = response.headers['x-sharemarium-session-guard'];
    if (response.statusCode == 401 && reason != null && token != null) {
      onRejected(token, reason);
    }
    return response;
  }

  @override
  void close() { _inner.close(); super.close(); }
}
