import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/api/ndl_api.dart';
import 'package:sharemarium/controllers/book_list_controller.dart';
import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/repositories/book_repository.dart';
import 'package:sharemarium/utils/latest_book_search_queue.dart';

const empty = NdlSearchBatch(books: [], rawCount: 0, hasMore: false);

NdlSearchBatch books(String title) => NdlSearchBatch(
  books: List.generate(10, (i) => Book(
    id: '$title-$i', isbn: '', title: '$title $i', author: '',
    publisher: '', pubDate: '', coverUrl: '', catalogSource: 'ndl',
  )),
  rawCount: 10, hasMore: false,
);

Future<void> waitForSearch(BookListController controller) async {
  for (var i = 0; i < 100 && controller.isSearching; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(controller.isSearching, isFalse);
}

void main() {
  test('rapid edits query first and latest only, without local matching', () async {
    final first = Completer<NdlSearchBatch>();
    final calls = <String>[];
    final repository = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        expect(count, 500);
        calls.add(term);
        if (term == '鬼') return first.future;
        return Future.value(books('NDL result'));
      },
    );
    final controller = BookListController(repository: repository);
    addTearDown(controller.dispose);
    controller.searchController.text = '鬼';
    controller.searchController.text = '鬼滅';
    controller.searchController.text = '鬼滅の刃';
    expect(calls, ['鬼']);
    expect(controller.searchResults, isEmpty);
    first.complete(books('old'));
    await waitForSearch(controller);
    expect(calls, ['鬼', '鬼滅の刃']);
    expect(controller.searchResults.length, 10);
    expect(controller.searchResults.first.title, 'NDL result 0');
  });

  test('changing target invalidates waiting search even with identical text', () async {
    final first = Completer<NdlSearchBatch>();
    final fields = <BookSearchField>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        fields.add(field);
        return field == BookSearchField.title ? first.future : Future.value(books('author'));
      },
    ));
    addTearDown(controller.dispose);
    controller.searchController.text = '村上';
    controller.setBookSearchTarget(BookSearchTarget.author);
    expect(fields, [BookSearchField.title]);
    expect(controller.isSearching, isTrue);
    first.complete(books('old'));
    await waitForSearch(controller);
    expect(fields, [BookSearchField.title, BookSearchField.author]);
    expect(controller.searchResults.first.title, 'author 0');
  });

  test('shared queue drops intermediate jobs and continues after cancellation', () async {
    final queue = LatestBookSearchQueue();
    final gate = Completer<void>();
    final calls = <int>[];
    final first = queue.submit(() async { calls.add(1); await gate.future; });
    final second = queue.submit(() async { calls.add(2); });
    final third = queue.submit(() async { calls.add(3); });
    await second;
    expect(calls, [1]);
    gate.complete();
    await Future.wait([first, third]);
    expect(calls, [1, 3]);
  });
}
