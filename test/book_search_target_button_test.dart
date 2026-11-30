import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/repositories/book_repository.dart';
import 'package:sharemarium/widgets/book_search_target_button.dart';

void main() {
  testWidgets('search target menu sends an explicit author selection', (tester) async {
    var target = BookSearchTarget.all;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(
      builder: (context, setState) => BookSearchTargetButton(
        target: target,
        onChanged: (value) => setState(() => target = value),
      ),
    ))));
    await tester.tap(find.byKey(const ValueKey('book-search-target-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('著者名').last);
    await tester.pumpAndSettle();
    expect(target, BookSearchTarget.author);
    expect(find.text('著者名'), findsOneWidget);
  });
}
