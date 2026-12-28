part of '../main_ui.dart';

/// The per-device Permissions screen.
///
/// Each paired device is listed with a switch for every permission this device
/// can grant it — all off on a new pairing, and each change is saved and sent
/// to the paired device so it sees what it was granted. Under the switches is
/// what that device has granted to this one, as last reported over the mesh,
/// and an Ask button for any permission it has not granted yet, so a request
/// that was declined can be asked again later from here.
class PermissionsPage extends StatefulWidget {
  const PermissionsPage({super.key, required this.mesh});

  final MeshService mesh;

  @override
  State<PermissionsPage> createState() => _PermissionsPageState();
}

class _PermissionsPageState extends State<PermissionsPage> {
  @override
  void initState() {
    super.initState();
    // Ask every paired device what it has granted to this one, so the screen
    // shows the live answer rather than an old one.
    for (final peer in widget.mesh.pairedDevices) {
      unawaited(widget.mesh.requestPermissionState(peer.id));
    }
  }

  Future<void> _ask(
    String peerId,
    String peerName,
    NexusPermission permission,
  ) async {
    final bool sent = await widget.mesh.requestPermission(
      peerId,
      permission,
      reason: 'you asked again from Permissions',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          sent
              ? 'Asked $peerName to allow '
                    '${permission.labelFor(widget.mesh.identity.platform)}.'
              : 'Could not reach $peerName to ask.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    final String myPlatform = widget.mesh.identity.platform;
    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        backgroundColor: c.background,
        title: const Text('Permissions'),
      ),
      body: AnimatedBuilder(
        animation: widget.mesh,
        builder: (BuildContext context, Widget? _) {
          final peers = widget.mesh.pairedDevices;
          if (peers.isEmpty) {
            return Padding(
              padding: const EdgeInsets.all(NexusLayout.gutter),
              child: Text(
                'No paired devices yet. Pair a device, then choose what it is '
                'allowed to do here.',
                style: NexusType.rowMeta(c).copyWith(height: 1.4),
              ),
            );
          }
          return ListView(
            padding: const EdgeInsets.fromLTRB(
              NexusLayout.gutter,
              8,
              NexusLayout.gutter,
              28,
            ),
            children: <Widget>[
              for (final peer in peers) ...<Widget>[
                _PermissionPeerCard(
                  key: ValueKey<String>('permission-peer-${peer.id}'),
                  mesh: widget.mesh,
                  peerId: peer.id,
                  peerName: peer.name,
                  peerPlatform: peer.platform,
                  myPlatform: myPlatform,
                  onAsk: (NexusPermission permission) =>
                      unawaited(_ask(peer.id, peer.name, permission)),
                  onEditScopes: () async {
                    final current = widget.mesh
                        .deviceScopes(peer.id)
                        .toSet();
                    final picked = await showScopeChangeDialog(
                      context,
                      deviceName: peer.name,
                      initial: current,
                    );
                    if (picked == null) return;
                    await widget.mesh.setDeviceScopes(
                      peer.id,
                      picked,
                      freshYes: true,
                    );
                    if (mounted) setState(() {});
                  },
                ),
                const SizedBox(height: 12),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _PermissionPeerCard extends StatelessWidget {
  const _PermissionPeerCard({
    super.key,
    required this.mesh,
    required this.peerId,
    required this.peerName,
    required this.peerPlatform,
    required this.myPlatform,
    required this.onAsk,
    required this.onEditScopes,
  });

  final MeshService mesh;
  final String peerId;
  final String peerName;
  final String peerPlatform;
  final String myPlatform;
  final void Function(NexusPermission permission) onAsk;
  final Future<void> Function() onEditScopes;

  @override
  Widget build(BuildContext context) {
    final NexusUiColors c = context.ui;
    final Set<NexusPermission> peerGrants = mesh.peerGrants(peerId);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            peerName,
            style: NexusType.rowTitle(c).copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 2),
          Text(
            'What $peerName may do on this device',
            style: NexusType.rowMeta(c),
          ),
          const SizedBox(height: 8),
          Text(
            'Nothing outside the ticked boxes is allowed.',
            key: ValueKey<String>('permission-scope-summary-$peerId'),
            style: NexusType.rowMeta(c),
          ),
          const SizedBox(height: 4),
          for (final PairScope scope in PairScope.values)
            InkWell(
              key: ValueKey<String>(
                'permission-scope-row-$peerId-${scope.name}',
              ),
              onTap: () => unawaited(onEditScopes()),
              child: Row(
                children: <Widget>[
                  Checkbox(
                    key: ValueKey<String>(
                      'permission-scope-checkbox-$peerId-${scope.name}',
                    ),
                    value: mesh.deviceScopes(peerId).contains(scope),
                    onChanged: (_) => unawaited(onEditScopes()),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(scope.label, style: NexusType.rowTitle(c)),
                        Text(
                          scope.description,
                          style: NexusType.rowMeta(c).copyWith(height: 1.3),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          const Divider(height: 24),
          Text(
            'Detailed permissions',
            style: NexusType.rowMeta(c).copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          for (final NexusPermission permission in NexusPermission.values)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          permission.labelFor(myPlatform),
                          style: NexusType.rowTitle(c),
                        ),
                        Text(
                          permission.descriptionFor(myPlatform),
                          style: NexusType.rowMeta(c).copyWith(height: 1.3),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    key: ValueKey<String>(
                      'permission-switch-$peerId-${permission.name}',
                    ),
                    value: mesh.hasPermission(peerId, permission),
                    onChanged: (bool value) => unawaited(
                      mesh.setPermission(peerId, permission, value),
                    ),
                  ),
                ],
              ),
            ),
          const Divider(height: 24),
          Text(
            'What $peerName allows you to do there',
            style: NexusType.rowMeta(c).copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          if (peerGrants.isEmpty)
            Text(
              'Nothing granted yet.',
              key: ValueKey<String>('permission-grants-empty-$peerId'),
              style: NexusType.rowMeta(c),
            )
          else
            for (final NexusPermission permission in peerGrants)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.check_rounded, size: 16, color: c.online),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        permission.labelFor(peerPlatform),
                        key: ValueKey<String>(
                          'permission-granted-$peerId-${permission.name}',
                        ),
                        style: NexusType.rowMeta(c),
                      ),
                    ),
                  ],
                ),
              ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              for (final NexusPermission permission in NexusPermission.values)
                if (!peerGrants.contains(permission))
                  OutlinedButton(
                    key: ValueKey<String>(
                      'permission-ask-$peerId-${permission.name}',
                    ),
                    onPressed: () => onAsk(permission),
                    child: Text(
                      'Ask for ${permission.labelFor(peerPlatform).toLowerCase()}',
                    ),
                  ),
            ],
          ),
        ],
      ),
    );
  }
}
