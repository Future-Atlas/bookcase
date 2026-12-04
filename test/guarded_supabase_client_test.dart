import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sharemarium/services/guarded_supabase_client.dart';

String jwt(String role) => 'header.' + base64Url.encode(utf8.encode(jsonEncode({
  'role': role, 'session_id': '7d100000-0000-4000-8000-000000000011',
}))).replaceAll('=', '') + '.signature';

void main() {
  final project = Uri.parse('https://wpoigmywpewrrbudqhgh.supabase.co');
  final app = Uri.parse('https://sharemarium-staging.sharemarium.workers.dev');
  test('authenticated writes use the same-origin proxy, public reads and auth stay direct', () async {
    final requests = <http.Request>[];
    final client = GuardedSupabaseClient(project: project, appOrigin: app,
      onRejected: (_, __) {}, inner: MockClient((request) async {
        requests.add(request); return http.Response('{}', 200);
      }));
    addTearDown(client.close);
    final headers = {'Authorization': 'Bearer ' + jwt('authenticated')};
    await client.patch(project.resolve('/rest/v1/posts?id=eq.1'), headers: headers, body: '{}');
    await client.get(project.resolve('/rest/v1/posts'), headers: headers);
    await client.post(project.resolve('/auth/v1/token'), headers: headers, body: '{}');
    await client.post(project.resolve('/rest/v1/rpc/some_public_rpc'),
      headers: {'Authorization': 'Bearer ' + jwt('anon')}, body: '{}');
    expect(requests[0].url.origin, app.origin);
    expect(requests[0].url.path, '/api/session-protected/rest/v1/posts');
    expect(requests[0].url.query, 'id=eq.1');
    expect(requests[0].body, '{}');
    expect(requests.skip(1).map((r) => r.url.origin), everyElement(project.origin));
  });
  test('trusted proxy rejection notifies the service without retrying a mutation', () async {
    final notices = <String>[];
    var requests = 0;
    final token = jwt('authenticated');
    final client = GuardedSupabaseClient(project: project, appOrigin: app,
      onRejected: (checked, reason) { expect(checked, token); notices.add(reason); },
      inner: MockClient((request) async {
        requests++;
        return http.Response('{}', 401, headers: {'x-sharemarium-session-guard':'network_changed'});
      }));
    addTearDown(client.close);
    await client.post(project.resolve('/rest/v1/posts'),
      headers: {'Authorization':'Bearer '+token}, body:'{}');
    expect(notices, ['network_changed']);
    expect(requests, 1);
  });
}
