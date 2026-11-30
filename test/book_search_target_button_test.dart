import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/repositories/book_repository.dart';
import 'package:sharemarium/widgets/book_search_target_button.dart';
import 'package:sharemarium/controllers/book_list_controller.dart';

void main() {
  test('home search defaults to the title field', () {
    final controller = BookListController();
    expect(controller.bookSearchTarget, BookSearchTarget.title);
    controller.setBookSearchTarget(BookSearchTarget.author);
    expect(controller.bookSearchTarget, BookSearchTarget.author);
    controller.setBookSearchTarget(BookSearchTarget.publisher);
    expect(controller.bookSearchTarget, BookSearchTarget.publisher);
    controller.dispose();
  });

  testWidgets('all three search targets are visible and selectable', (tester) async {
    var target = BookSearchTarget.title;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(
      builder: (context, setState) => Center(
        child: SizedBox(
          width: 220,
          child: BookSearchTargetButton(
            target: target,
            onChanged: (value) => setState(() => target = value),
          ),
        ),
      ),
    ))));
    expect(find.text('書籍名'), findsOneWidget);
    expect(find.text('著者名'), findsOneWidget);
    expect(find.text('すべて'), findsNothing);
    expect(find.text('出版社名'), findsOneWidget);
    expect(find.byKey(const ValueKey('book-search-target-publisher')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('book-search-target-author')));
    await tester.pumpAndSettle();
    expect(target, BookSearchTarget.author);
    await tester.tap(find.byKey(const ValueKey('book-search-target-publisher')));
    await tester.pumpAndSettle();
    expect(target, BookSearchTarget.publisher);
    expect(target.hint, '出版社名で検索');
    await tester.tap(find.byKey(const ValueKey('book-search-target-title')));
    await tester.pumpAndSettle();
    expect(target, BookSearchTarget.title);
    expect(tester.takeException(), isNull);
  });
}
