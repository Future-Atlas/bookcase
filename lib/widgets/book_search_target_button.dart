import 'package:flutter/material.dart';
import '../repositories/book_repository.dart';

/// Two explicit, immediately visible choices shared by all interactive
/// catalogue search screens. Legacy all/publisher targets are not exposed.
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
    final colors = Theme.of(context).colorScheme;
    final selected = target == BookSearchTarget.author
        ? BookSearchTarget.author
        : BookSearchTarget.title;
    const options = [BookSearchTarget.title, BookSearchTarget.author];
    return Semantics(
      label: '検索対象',
      container: true,
      child: SizedBox(
        key: const ValueKey('book-search-target-button'),
        width: 168,
        child: Material(
          color: colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(3),
            child: Row(
              children: [
                for (final option in options)
                  Expanded(
                    child: Semantics(
                      selected: selected == option,
                      button: true,
                      child: Material(
                        color: selected == option
                            ? colors.primary
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(9),
                        child: InkWell(
                          key: ValueKey('book-search-target-${option.name}'),
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => onChanged(option),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 8,
                            ),
                            child: Text(
                              option.label,
                              textAlign: TextAlign.center,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: selected == option
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: selected == option
                                    ? colors.onPrimary
                                    : colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
