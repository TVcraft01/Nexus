import 'dart:async';

import 'package:flutter/material.dart';

import '../core/sync_offer.dart';
import '../mesh/mesh_service.dart';

/// One small card above the composer when a paired device shared a fact,
/// reminder or routine. Nothing is adopted until the owner taps Add once;
/// Not now drops it. One item at a time, no form, no setup screen.
class SyncApprovalCard extends StatelessWidget {
  const SyncApprovalCard({super.key, required this.mesh});

  final MeshService mesh;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: mesh,
      builder: (BuildContext context, Widget? _) {
        final List<SyncOffer> offers = mesh.pendingSyncOffers;
        if (offers.isEmpty) return const SizedBox.shrink();
        final SyncOffer offer = offers.first;
        final ThemeData theme = Theme.of(context);
        final ColorScheme colors = theme.colorScheme;
        final String more = offers.length > 1 ? ' (1 of ${offers.length})' : '';
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          child: Container(
            key: const ValueKey<String>('sync-approval-card'),
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  offer.kind == SyncOfferKind.reminder
                      ? Icons.alarm_rounded
                      : offer.kind == SyncOfferKind.routine
                      ? Icons.repeat_rounded
                      : Icons.lightbulb_outline_rounded,
                  size: 20,
                  color: colors.primary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '${offer.title} from ${offer.displayPeerName}$more',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textDirection: TextDirection.ltr,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (offer.displayPeerId.isNotEmpty)
                        Text(
                          'Device ID: ${offer.displayPeerId}',
                          key: const ValueKey<String>('sync-approval-peer-id'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.ltr,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      const SizedBox(height: 2),
                      Text(
                        offer.preview,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        textDirection: TextDirection.ltr,
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                TextButton(
                  key: const ValueKey<String>('sync-approval-dismiss'),
                  onPressed: () => unawaited(mesh.dismissSyncOffer(offer.id)),
                  child: const Text('Not now'),
                ),
                FilledButton(
                  key: const ValueKey<String>('sync-approval-add'),
                  onPressed: () => unawaited(mesh.approveSyncOffer(offer.id)),
                  child: const Text('Add'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
