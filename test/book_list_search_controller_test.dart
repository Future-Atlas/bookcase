import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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

class RecordingClient extends http.BaseClient {
  final requests = <http.BaseRequest>[];
  final responses = <Completer<http.StreamedResponse>>[];
  final aborted = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests.add(request);
    final response = Completer<http.StreamedResponse>();
    responses.add(response);
    if (request is http.Abortable) {
      request.abortTrigger?.then((_) {
        aborted.add(request.url);
        if (!response.isCompleted) {
          response.completeError(http.RequestAbortedException(request.url));
        }
      });
    }
    return response.future;
  }

  void finishPending() {
    for (final response in responses) {
      if (!response.isCompleted) {
        response.complete(http.StreamedResponse(Stream<List<int>>.empty(), 503));
      }
    }
  }
}

void main() {
  testWidgets('rapid edits wait two seconds after the last edit and query only the final text', (tester) async {
    // Establish the initial frame before measuring the fake clock.
    await tester.pumpWidget(const SizedBox.shrink());
    final calls = <String>[];
    final requestedCounts = <int>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        // Record rather than assert inside the repository's caught fetch.
        calls.add(term);
        requestedCounts.add(count);
        return Future.value(books('NDL result'));
      },
    ));
    try {
      controller.searchController.text = '鬼';
      await tester.pump(const Duration(milliseconds: 1500));
      expect(calls, isEmpty);
      controller.searchController.text = '鬼滅';
      await tester.pump(const Duration(milliseconds: 1500));
      expect(calls, isEmpty);
      controller.searchController.text = '鬼滅の刃';
      expect(controller.searchQuery, '鬼滅の刃');
      expect(controller.isSearching, isTrue);
      await tester.pump(const Duration(milliseconds: 1999));
      expect(calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(calls, ['鬼滅の刃']);
      expect(requestedCounts, [50]);
      expect(controller.searchResults.length, 10);
      expect(controller.searchResults.first.title, 'NDL result 0');
      expect(controller.isSearching, isFalse);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('Enter submits immediately and cancels the idle timer without a duplicate search', (tester) async {
    final calls = <String>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        calls.add(term);
        return books('result');
      },
    ));
    try {
      controller.searchController.text = '芥川';
      await tester.pump(const Duration(milliseconds: 300));
      expect(calls, isEmpty);
      controller.submitSearch();
      await tester.pump();
      expect(calls, ['芥川']);
      controller.submitSearch();
      await tester.pump(const Duration(seconds: 3));
      expect(calls, ['芥川']);
      expect(controller.searchResults.length, 10);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('editing an active search abandons its result and starts the latest without waiting', (tester) async {
    final first = Completer<NdlSearchBatch>();
    final calls = <String>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        calls.add(term);
        return term == '鬼' ? first.future : Future.value(books('latest'));
      },
    ));
    try {
      controller.searchController.text = '鬼';
      controller.submitSearch();
      await tester.pump();
      expect(calls, ['鬼']);
      controller.searchController.text = '鬼滅';
      await tester.pump(const Duration(milliseconds: 1500));
      controller.searchController.text = '鬼滅の刃';
      await tester.pump(const Duration(milliseconds: 1999));
      expect(calls, ['鬼']);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(first.isCompleted, isFalse);
      expect(calls, ['鬼', '鬼滅の刃']);
      expect(controller.searchResults.first.title, 'latest 0');
      expect(controller.isSearching, isFalse);
      first.complete(books('old'));
      await tester.pump();
      expect(controller.searchResults.first.title, 'latest 0');
      expect(controller.searchResults.length, 10);
      expect(controller.isSearching, isFalse);
    } finally {
      controller.dispose();
      if (!first.isCompleted) first.complete(books('old'));
      await tester.pump();
    }
  });

  testWidgets('IME composition, caret changes and clearing never cause an unintended request', (tester) async {
    final calls = <String>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        calls.add(term);
        return books('result');
      },
    ));
    try {
      controller.searchController.value = const TextEditingValue(
        text: 'あくたがわ', composing: TextRange(start: 0, end: 5),
      );
      controller.submitSearch();
      await tester.pump(const Duration(seconds: 3));
      expect(calls, isEmpty);
      controller.searchController.value = const TextEditingValue(
        text: '芥川', selection: TextSelection.collapsed(offset: 2),
      );
      await tester.pump(const Duration(milliseconds: 1500));
      expect(calls, isEmpty);
      controller.searchController.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(calls, ['芥川']);
      controller.searchController.text = '夏目';
      controller.searchController.clear();
      await tester.pump(const Duration(seconds: 3));
      expect(calls, ['芥川']);
      expect(controller.searchResults, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('changing target invalidates active search even with identical text', (tester) async {
    final first = Completer<NdlSearchBatch>();
    final fields = <BookSearchField>[];
    final controller = BookListController(repository: BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        fields.add(field);
        return field == BookSearchField.title ? first.future : Future.value(books('author'));
      },
    ));
    try {
      controller.searchController.text = '村上';
      controller.submitSearch();
      await tester.pump();
      expect(fields, [BookSearchField.title]);
      controller.setBookSearchTarget(BookSearchTarget.author);
      await tester.pump();
      expect(first.isCompleted, isFalse);
      expect(fields, [BookSearchField.title, BookSearchField.author]);
      expect(controller.searchResults.first.title, 'author 0');
      first.complete(books('old'));
      await tester.pump();
      expect(controller.searchResults.first.title, 'author 0');
    } finally {
      controller.dispose();
      if (!first.isCompleted) first.complete(books('old'));
      await tester.pump();
    }
  });

  test('invalidating a running queue operation does not block its replacement', () async {
    final queue = LatestBookSearchQueue();
    final gate = Completer<void>();
    final calls = <int>[];
    final first = queue.submit(() async { calls.add(1); await gate.future; });
    queue.cancelPending();
    final latest = queue.submit(() async { calls.add(2); });
    try {
      await Future<void>.delayed(Duration.zero);
      expect(calls, [1, 2]);
      expect(gate.isCompleted, isFalse);
    } finally {
      gate.complete();
      await Future.wait([first, latest]);
    }
  });

  test('editing an active NDL request signals transport cancellation before the next search', () async {
    final client = RecordingClient();
    await http.runWithClient(() async {
      final controller = BookListController(repository: BookRepository(
        rakutenBookEnricher: (books) async => books,
      ));
      try {
        controller.searchController.text = '鬼';
        controller.submitSearch();
        await Future<void>.delayed(Duration.zero);
        expect(client.requests, hasLength(1));
        final request = client.requests.first;
        expect(request, isA<http.Abortable>());
        expect((request as http.Abortable).abortTrigger, isNotNull);
        controller.searchController.text = '鬼滅の刃';
        await Future<void>.delayed(Duration.zero);
        expect(client.aborted, contains(request.url));
        expect(client.requests, hasLength(1));
        controller.submitSearch();
        await Future<void>.delayed(Duration.zero);
        expect(client.requests, hasLength(2));
        expect(client.requests.last.url.queryParameters['title'], '鬼滅の刃');
      } finally {
        controller.dispose();
        client.finishPending();
        await Future<void>.delayed(Duration.zero);
      }
    }, () => client);
  });
}
