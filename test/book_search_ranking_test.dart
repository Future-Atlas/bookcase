import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/api/rakuten_api.dart';
import 'package:sharemarium/repositories/book_repository.dart';
import 'package:flutter_test/flutter_test.dart';

Book _book({
  required String id,
  required String title,
  required String author,
  required String publisher,
  int reviewCount = 0,
  double ratingAvg = 0,
}) {
  return Book(
    id: id,
    title: title,
    author: author,
    publisher: publisher,
    pubDate: '',
    isbn: id,
    coverUrl: '',
    reviewCount: reviewCount,
    ratingAvg: ratingAvg,
  );
}

void main() {
  test('weak English broad results trigger the foreign title/author endpoint', () async {
    final calls = <String>[];
    final result = await RakutenApi.searchByKeywordPage(
      keyword: 'Andy Weir',
      searchFields: const ['author', 'title', 'publisherName'],
      totalSearch: (_, __, ___) async => RakutenKeywordSearchBatch(
        books: [_book(id: 'related', title: 'Science fiction',
          author: 'Other writer', publisher: 'Publisher')],
        hasMore: false,
      ),
      specificFieldSearch: (field, term, page, count, foreign) async {
        calls.add('$foreign:$field');
        return foreign && field == 'author'
            ? [_book(id: 'foreign', title: 'Project Hail Mary',
                author: 'Andy Weir', publisher: 'Publisher')]
            : [];
      },
    );
    expect(calls.take(2), ['true:author', 'true:title']);
    expect(result.books.map((book) => book.id), contains('foreign'));
  });

  test('weak broad matches are supplemented with precise author/title queries', () async {
    final calls = <String>[];
    final result = await RakutenApi.searchByKeywordPage(
      keyword: '村上春樹',
      searchFields: const ['author', 'title', 'publisherName'],
      totalSearch: (term, page, count) async => RakutenKeywordSearchBatch(
        books: [_book(id: 'related', title: '村上春樹を読む',
          author: '別の著者', publisher: '出版社')],
        hasMore: false,
      ),
      fieldSearch: (field, term, page, count) async {
        calls.add(field);
        return field == 'author'
            ? [_book(id: 'exact-author', title: 'ノルウェイの森',
                author: '村上春樹', publisher: '講談社')]
            : [];
      },
    );
    expect(calls, containsAll(['author', 'title']));
    expect(result.books.map((book) => book.id), containsAll(['related', 'exact-author']));
    expect(BookRepository.rankSearchResults(result.books, '村上春樹').first.id,
        'exact-author');
  });

  test('an exact title in broad results avoids redundant field requests', () async {
    final exact = _book(id: 'exact-title', title: '三体', author: '劉慈欣',
        publisher: '早川書房');
    final result = await RakutenApi.searchByKeywordPage(
      keyword: '三体',
      searchFields: const ['author', 'title', 'publisherName'],
      totalSearch: (_, __, ___) async => RakutenKeywordSearchBatch(
        books: [exact], hasMore: false,
      ),
      fieldSearch: (_, __, ___, ____) async {
        fail('A good broad match should require no further calls');
      },
    );
    expect(result.books, [exact]);
  });


  test('4/3/3 means display allocation, not an upstream fetch limit', () async {
    final limits = <String, int>{};
    final batch = await RakutenApi.searchByKeywordPage(
      keyword: '芥川',
      count: 10,
      searchFields: const ['author', 'title', 'publisherName'],
      fieldSearch: (field, term, page, limit) async {
        limits[field] = limit;
        if (field == 'publisherName') return [];
        return List.generate(field == 'author' ? 8 : 5, (i) => _book(
          id: '$field-$i',
          title: field == 'title' ? '芥川 Book $i' : 'Book $i',
          author: field == 'author' ? '芥川龍之介' : 'Another Writer',
          publisher: 'Publisher',
        ));
      },
    );
    expect(limits, {'author': 10, 'title': 10, 'publisherName': 10});
    expect(batch.books.length, 13);
    expect(batch.hasMore, isFalse, reason: 'No field filled its upstream page');
    final ranked = BookRepository.rankSearchResults(batch.books, '芥川');
    expect(ranked.take(10).length, 10);
  });

  test('full author upstream page keeps continuation after only 7 unique matches', () async {
    final batch = await RakutenApi.searchByKeywordPage(
      keyword: '芥川',
      count: 10,
      searchFields: const ['author', 'title', 'publisherName'],
      fieldSearch: (field, term, page, limit) async {
        if (field == 'author') {
          return List.generate(10, (i) => _book(
            id: 'author-$i', title: 'Story $i', author: '芥川龍之介',
            publisher: 'Publisher',
          ));
        }
        return [];
      },
    );
    expect(batch.hasMore, isTrue);
  });

  test('楽天検索は表示配分と無関係に各条件10件まで取得する', () async {
    final calls = <String>[];
    final found = await RakutenApi.searchByKeyword(
      keyword: '芥川',
      count: 10,
      searchFields: const ['author', 'title', 'publisherName'],
      fieldSearch: (field, term, page, limit) async {
        calls.add('$field:$term:$limit');
        return List.generate(limit, (i) => _book(
          id: '$field-$i',
          title: term,
          author: '芥川龍之介',
          publisher: '出版社',
        ));
      },
    );
    expect(calls, [
      'author:芥川:10',
      'title:芥川:10',
      'publisherName:芥川:10',
    ]);
    expect(found.length, 30);
  });

  test('楽天検索は途中のフィールドが障害でも取得済みの本を破棄しない', () async {
    final calls = <String>[];
    final found = await RakutenApi.searchByKeyword(
      keyword: '芥川',
      count: 10,
      searchFields: const ['author', 'title', 'publisherName'],
      fieldSearch: (field, term, page, limit) async {
        calls.add(field);
        if (field == 'title') throw StateError('upstream unavailable');
        return [_book(id: '9780000000001', title: '羅生門', author: '芥川龍之介', publisher: '出版社')];
      },
    );
    expect(found.length, 1);
    expect(found.single.title, '羅生門');
    expect(calls, ['author', 'title']);
  });

  test('一部フィールドが失敗したページは継続可能で失敗情報を維持する', () async {
    final batch = await RakutenApi.searchByKeywordPage(
      keyword: '芥川',
      count: 10,
      searchFields: const ['author', 'title', 'publisherName'],
      fieldSearch: (field, term, page, limit) async {
        if (field == 'title') throw StateError('temporary outage');
        return [_book(id: 'one', title: '羅生門', author: '芥川龍之介',
            publisher: '出版社')];
      },
    );
    expect(batch.books.length, 1);
    expect(batch.temporarilyUnavailable, true);
    expect(batch.hasMore, true, reason: 'Incomplete search is not exhausted');
  });

  test('楽天検索は全フィールド障害時にNDLの代替検索へ例外を返す', () async {
    await expectLater(
      RakutenApi.searchByKeyword(
        keyword: '芥川',
        fieldSearch: (_, __, ___, ____) async =>
          throw StateError('upstream unavailable'),
      ),
      throwsStateError,
    );
  });

  test('楽天検索は表記違いを試しつつ最大5回で打ち切る', () async {
    final calls = <String>[];
    await RakutenApi.searchByKeyword(
      keyword: 'プロジェクト・へイル・メアリー',
      count: 10,
      fieldSearch: (field, term, page, limit) async {
        calls.add('$field:$term');
        return const [];
      },
    );
    expect(calls.length, lessThanOrEqualTo(5));
    expect(calls.toSet().length, calls.length);
  });

  test('楽天検索ではスペースと中点を除いた検索語も生成する', () {
    expect(RakutenApi.buildSearchKeywordVariants('プロジェクト・へイル・メアリー'), [
      'プロジェクト・へイル・メアリー',
      'プロジェクトへイルメアリー',
      'プロジェクト',
    ]);
    expect(RakutenApi.buildSearchKeywordVariants('プロジェクトへイル'), [
      'プロジェクトへイル',
      'プロジェクト',
    ]);
    expect(RakutenApi.buildSearchKeywordVariants('Andy Weir'), [
      'Andy Weir',
      'AndyWeir',
    ]);
  });

  test('横断検索は全ひらがなだけカタカナ表記も検索する', () {
    expect(RakutenApi.buildBroadSearchKeywordVariants('なると'), ['なると', 'ナルト']);
    expect(RakutenApi.buildBroadSearchKeywordVariants('蜘蛛の'), ['蜘蛛の']);
    expect(RakutenApi.buildBroadSearchKeywordVariants('one piece'), ['one piece']);
  });

  test('通常検索はタイトル・著者・出版社を横断する1回の検索を優先する', () async {
    final calls = <String>[];
    final result = await RakutenApi.searchByKeywordPage(
      keyword: '太宰',
      page: 1,
      count: 20,
      totalSearch: (term, page, count) async {
        calls.add('$term:$page:$count');
        return RakutenKeywordSearchBatch(
          books: [_book(
            id: '9780000000001',
            title: '人間失格',
            author: '太宰治',
            publisher: '出版社',
          )],
          hasMore: true,
        );
      },
    );
    expect(calls, ['太宰:1:20']);
    expect(result.books.single.title, '人間失格');
    expect(result.hasMore, isTrue);
  });

  test('ひらがな検索はカタカナ候補を統合して重複を除く', () async {
    final calls = <String>[];
    final same = _book(
      id: '9780000000002',
      title: 'NARUTO―ナルト―',
      author: '岸本斉史',
      publisher: '集英社',
    );
    final result = await RakutenApi.searchByKeywordPage(
      keyword: 'なると',
      totalSearch: (term, page, count) async {
        calls.add(term);
        return RakutenKeywordSearchBatch(books: [same], hasMore: false);
      },
    );
    expect(calls, ['なると', 'ナルト']);
    expect(result.books, [same]);
  });

  test('ひらがな検索ではカタカナ表記の作品も一致候補として順位付けする', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'naruto',
        title: 'NARUTO―ナルト― 72',
        author: '岸本斉史',
        publisher: '集英社',
        reviewCount: 100,
      ),
      _book(
        id: 'generic',
        title: '80代になると知っておきたいこと',
        author: '別の著者',
        publisher: '出版社',
      ),
    ], 'なると');

    expect(ranked.first.id, 'naruto');
  });

  group('検索入力の分類', () {
    test('社で終わる場合は出版社を優先する', () {
      expect(
        BookRepository.searchFieldPriority('講談社').first,
        BookSearchField.publisher,
      );
    });

    test('社で終わらない漢字だけの検索語は文字数にかかわらず著者を優先する', () {
      for (final query in ['海', '三体', '村上春樹', '日本文学研究', '佐々木']) {
        expect(
          BookRepository.searchFieldPriority(query),
          [
            BookSearchField.author,
            BookSearchField.title,
            BookSearchField.publisher,
          ],
          reason: '漢字のみの入力: $query',
        );
      }
    });

    test('社で終わる漢字だけの文字列は引き続き出版社を優先する', () {
      expect(
        BookRepository.searchFieldPriority('講談社'),
        [BookSearchField.publisher, BookSearchField.title, BookSearchField.author],
      );
    });

    test('仮名混じりの検索語は既存の分類を維持する', () {
      expect(BookRepository.searchFieldPriority('君の名は').first, BookSearchField.author);
      expect(BookRepository.searchFieldPriority('あ').first, BookSearchField.title);
    });

    test('スペースなし3〜5文字の日本語は著者を優先する', () {
      expect(
        BookRepository.searchFieldPriority('村上春樹').first,
        BookSearchField.author,
      );
    });

    test('カタカナ・カタカナは著者を優先する', () {
      expect(
        BookRepository.searchFieldPriority('アンディ・ウィアー').first,
        BookSearchField.author,
      );
    });

    test('漢字のみ以外の長い書名はタイトルを優先する', () {
      expect(
        BookRepository.searchFieldPriority('プロジェクトヘイルメアリー').first,
        BookSearchField.title,
      );
    });

    test('英語の記号入りはタイトルを優先する', () {
      expect(
        BookRepository.searchFieldPriority('What If?').first,
        BookSearchField.title,
      );
    });

    test('英単語2語は著者を優先する', () {
      expect(
        BookRepository.searchFieldPriority('Andy Weir').first,
        BookSearchField.author,
      );
    });

    test('Co.またはcomicsで終わる場合は出版社を優先する', () {
      expect(
        BookRepository.searchFieldPriority('Kodansha Co.').first,
        BookSearchField.publisher,
      );
      expect(
        BookRepository.searchFieldPriority('Marvel Comics').first,
        BookSearchField.publisher,
      );
    });
  });

  test('スペースや中点を除いた完全一致は部分一致より先に並ぶ', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'contains',
        title: 'アンディ・ウィアー傑作集',
        author: '別人',
        publisher: '出版社',
        reviewCount: 100,
      ),
      _book(id: 'exact', title: '別の本', author: 'アンディウィアー', publisher: '出版社'),
    ], 'アンディ・ウィアー');

    expect(ranked.first.id, 'exact');
  });

  test('全角英数字と漢字の繰り返し記号を検索時に失わない', () {
    final books = [
      _book(id: 'ai', title: 'AIを学ぶ', author: '著者', publisher: '出版社'),
      _book(id: 'repeat', title: '人々の物語', author: '著者', publisher: '出版社'),
    ];
    expect(BookRepository.rankSearchResults(books, 'ＡＩ').first.id, 'ai');
    expect(BookRepository.rankSearchResults(books, '人々').first.id, 'repeat');
  });

  test('漢字のみの書名もタイトル完全一致なら著者の部分一致より先に表示される', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'author-match',
        title: '別の書名',
        author: '三体研究会',
        publisher: '架空出版',
        reviewCount: 1000,
      ),
      _book(
        id: 'title-exact',
        title: '三体',
        author: '劉慈欣',
        publisher: '早川書房',
      ),
    ], '三体');

    expect(ranked.first.id, 'title-exact');
  });

  test('中点の有無が異なるタイトルも完全一致として扱う', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'match',
        title: 'プロジェクト・へイル・メアリー',
        author: 'アンディ・ウィアー',
        publisher: '早川書房',
      ),
      _book(
        id: 'partial',
        title: 'プロジェクトへイルメアリー読本',
        author: '別の著者',
        publisher: '別の出版社',
        reviewCount: 100,
      ),
    ], 'プロジェクトへイルメアリー');

    expect(ranked.first.id, 'match');
  });

  test('最初の10冊を優先度1に4冊、優先度2に3冊、優先度3に3冊配分する', () {
    final books = <Book>[
      for (var i = 0; i < 12; i++)
        _book(
          id: 'author-$i',
          title: '別の本$i',
          author: '村上春樹作品$i',
          publisher: '別の出版社',
          reviewCount: 100 - i,
        ),
      for (var i = 0; i < 7; i++)
        _book(
          id: 'title-$i',
          title: '村上春樹を読む$i',
          author: '別の著者$i',
          publisher: '別の出版社',
          reviewCount: 100 - i,
        ),
      for (var i = 0; i < 7; i++)
        _book(
          id: 'publisher-$i',
          title: '別の本$i',
          author: '別の著者$i',
          publisher: '村上春樹出版$i',
          reviewCount: 100 - i,
        ),
    ];

    final ranked = BookRepository.rankSearchResults(books, '村上春樹');

    expect(
      ranked.take(4).every((book) => book.id.startsWith('author-')),
      isTrue,
    );
    expect(
      ranked.skip(4).take(3).every((book) => book.id.startsWith('title-')),
      isTrue,
    );
    expect(
      ranked.skip(7).take(3).every((book) => book.id.startsWith('publisher-')),
      isTrue,
    );
  });

  test('優先度3の候補がない場合は優先度2で枠を補う', () {
    final books = <Book>[
      for (var i = 0; i < 10; i++)
        _book(
          id: 'author-$i',
          title: '別の本$i',
          author: '村上春樹作品$i',
          publisher: '別の出版社',
        ),
      for (var i = 0; i < 10; i++)
        _book(
          id: 'title-$i',
          title: '村上春樹を読む$i',
          author: '別の著者$i',
          publisher: '別の出版社',
        ),
    ];

    final ranked = BookRepository.rankSearchResults(books, '村上春樹');
    expect(
      ranked.skip(4).take(6).every((book) => book.id.startsWith('title-')),
      isTrue,
    );
  });

  test('強い書名一致は弱い著者・出版社一致より上位', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'weak-author',
        title: '別の作品',
        author: '日本における羅生門という言葉の歴史と研究',
        publisher: '出版社',
        reviewCount: 999,
      ),
      _book(
        id: 'strong-title',
        title: '羅生門を読む',
        author: '芥川龍之介',
        publisher: '出版社',
      ),
      _book(
        id: 'weak-publisher',
        title: '別の作品集',
        author: '別の著者',
        publisher: '日本羅生門研究会の出版社',
        reviewCount: 1000,
      ),
    ], '羅生門');
    expect(ranked.first.id, 'strong-title',
        reason: 'A weak field must not occupy a 4/3/3 slot ahead of a prefix title');
  });

  test('漢字のみの書名は著者名推定にかかわらず強い書名一致を優先', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'author-substring',
        title: '別の本',
        author: '日本羅生門研究会',
        publisher: '架空出版',
      ),
      _book(
        id: 'title-prefix',
        title: '羅生門考',
        author: '芥川龍之介',
        publisher: '架空出版',
      ),
    ], '羅生門');
    expect(ranked.first.id, 'title-prefix');
  });

  test('同程度の関連度なら従来の4/3/3を柔軟な表示目標にできる', () {
    final books = [
      for (var i = 0; i < 5; i++)
        _book(
          id: 'author-$i', title: '作品$i',
          author: '芥川関連$i', publisher: '一般出版',
        ),
      for (var i = 0; i < 5; i++)
        _book(
          id: 'title-$i', title: '芥川関連の本$i',
          author: '別の著者', publisher: '一般出版',
        ),
    ];
    final ranked = BookRepository.rankSearchResults(books, '芥川');
    expect(ranked.length, 10);
    expect(ranked.map((book) => book.id).toSet().length, 10);
    expect(ranked.take(4).every((book) => book.id.startsWith('author-')), true);
    expect(ranked.skip(4).take(5).where(
      (book) => book.id.startsWith('title-'),
    ).isNotEmpty, true);
  });

  test('同じ優先度と一致度では楽天レビュー件数が多い本を優先する', () {
    final ranked = BookRepository.rankSearchResults([
      _book(
        id: 'less-popular',
        title: '検索する本 A',
        author: '著者',
        publisher: '出版社',
        reviewCount: 3,
      ),
      _book(
        id: 'popular',
        title: '検索する本 B',
        author: '著者',
        publisher: '出版社',
        reviewCount: 120,
      ),
    ], '検索する本');

    expect(ranked.first.id, 'popular');
  });
}
