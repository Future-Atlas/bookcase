import 'package:flutter/material.dart';
import '../repositories/book_repository.dart';

/// Explicit field selection used by both catalogue search entry points.
class BookSearchTargetButton extends StatelessWidget {
  const BookSearchTargetButton({
    super.key,
    required this.target,
    required this.onChanged,
  });

  final BookSearchTarget target;
  final ValueChanged<BookSearchTarget> onChanged;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<BookSearchTarget>(
      key: const ValueKey('book-search-target-button'),
      tooltip: '検索対象を選択',
      initialValue: target,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final option in BookSearchTarget.values)
          PopupMenuItem(
            value: option,
            child: Text(option.label),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(target.label, style: const TextStyle(fontSize: 13)),
            const Icon(Icons.arrow_drop_down, size: 20),
          ],
        ),
      ),
    );
  }
}
