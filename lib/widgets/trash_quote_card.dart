import 'package:flutter/material.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart';
import '../models/quote_model.dart';
import '../theme/theme_style.dart';
import 'quote_card_helpers.dart';
import 'quote_item_widget.dart';

enum TrashQuoteCardAction { restore, permanentlyDelete }

class TrashQuoteCard extends StatefulWidget {
  final Quote quote;
  final String deletedAtText;
  final String remainingDaysText;
  final bool actionsEnabled;
  final ValueChanged<TrashQuoteCardAction>? onActionSelected;
  final Map<String, NoteTag> tagMap;
  final bool selectionMode;
  final bool isSelected;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleSelection;

  const TrashQuoteCard({
    super.key,
    required this.quote,
    required this.deletedAtText,
    required this.remainingDaysText,
    required this.actionsEnabled,
    required this.tagMap,
    this.onActionSelected,
    this.selectionMode = false,
    this.isSelected = false,
    this.onLongPress,
    this.onToggleSelection,
  });

  @override
  State<TrashQuoteCard> createState() => _TrashQuoteCardState();
}

class _TrashQuoteCardState extends State<TrashQuoteCard> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final shape = AppShapeTokens.of(context);

    final Widget item = QuoteItemWidget(
      quote: widget.quote,
      tagMap: widget.tagMap,
      isExpanded: _isExpanded,
      onToggleExpanded: (expanded) {
        setState(() {
          _isExpanded = expanded;
        });
      },
      // Dummy functions for required parameters that are hidden in trash mode
      onEdit: () {},
      onDelete: () {},
      onAskAI: () {},
      // Enable trash mode
      isTrashMode: true,
      trashDeletedAtText: widget.deletedAtText,
      trashRemainingDaysText: widget.remainingDaysText,
      trashActionsEnabled: widget.actionsEnabled && !widget.selectionMode,
      isSelected: widget.isSelected,
      selectionMode: widget.selectionMode,
      onRestore: () {
        if (widget.onActionSelected != null) {
          widget.onActionSelected!(TrashQuoteCardAction.restore);
        }
      },
      onPermanentlyDelete: () {
        if (widget.onActionSelected != null) {
          widget.onActionSelected!(TrashQuoteCardAction.permanentlyDelete);
        }
      },
    );

    // 保持外层与 Stack/item 槽位在普通态与多选态完全同构，
    // 避免进出多选模式时卸载重建 QuoteItemWidget（丢失展开态等内部状态）。
    return Semantics(
      selected: widget.selectionMode ? widget.isSelected : null,
      value: widget.selectionMode
          ? (widget.isSelected
              ? l10n.selectionCardSelectedSemantic
              : l10n.selectionCardUnselectedSemantic)
          : null,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        supportedDevices: quoteCardTouchLongPressDevices,
        onLongPress: widget.selectionMode ? null : widget.onLongPress,
        child: Stack(
          children: [
            item,
            if (widget.selectionMode)
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: QuoteItemWidget.defaultCardMarginVertical,
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      onTap: widget.onToggleSelection,
                      borderRadius: BorderRadius.circular(shape.cardRadius),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
