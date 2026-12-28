import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sharemarium/screens/profile_book_search_screen.dart';
import 'package:sharemarium/services/supabase_service.dart';

class _CountingService extends ChangeNotifier implements SupabaseService {
  int calls = 0;
  final first = Completer<bool>();
  final second = Completer<bool>();

  @override
  Future<bool> canViewAdultContent() {
    calls++;
    return calls == 1 ? first.future : second.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('profile search waits for idle or Enter and abandons prior work', (tester) async {
    final service = _CountingService();
    try {
      await tester.pumpWidget(ChangeNotifierProvider<SupabaseService>.value(
        value: service,
        child: const MaterialApp(home: ProfileBookSearchScreen()),
      ));
      final input = find.byType(TextField);
      await tester.enterText(input, '夏');
      await tester.pump(const Duration(milliseconds: 1500));
      expect(service.calls, 0);
      await tester.enterText(input, '夏目');
      await tester.pump(const Duration(milliseconds: 1999));
      expect(service.calls, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(service.calls, 1);

      await tester.enterText(input, '夏目漱石');
      await tester.pump(const Duration(milliseconds: 500));
      expect(service.calls, 1);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      expect(service.calls, 2);
      expect(service.first.isCompleted, isFalse);
      await tester.pump(const Duration(seconds: 3));
      expect(service.calls, 2);

      // A superseded failure must not end the newest search or show an error.
      service.first.completeError(StateError('superseded request'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('書籍の取得に失敗しました。再試行してください。'), findsNothing);
      service.second.completeError(StateError('latest request failed'));
      await tester.pump();
      expect(find.text('書籍の取得に失敗しました。再試行してください。'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (!service.first.isCompleted) service.first.complete(false);
      if (!service.second.isCompleted) service.second.complete(false);
      await tester.pump();
      service.dispose();
    }
  });
}
