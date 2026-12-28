import 'dart:async';

import 'package:flutter/cupertino.dart'
    show CupertinoPageRoute, CupertinoTextField;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;

import '../core/nexus_clipboard.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/network_info.dart';
import '../core/pair_payload.dart';
import '../core/pair_scope.dart';
import '../core/qr_pairing.dart';
import '../mesh/discovery.dart';
import '../mesh/iroh_link.dart' show IrohLink, IrohStatus;
import '../mesh/mesh_service.dart';
import 'cable_pair_page.dart';
import 'components/nexus_ui.dart';
import 'offline_pair_page.dart';
import 'scan_qr_page.dart';
import 'theme.dart';

/// Asks what a paired device may do, right after it paired.
///
/// The name field starts with the name the device reported (its own model
/// name on a phone, its hostname on a PC). All boxes start clear: nothing is
/// allowed until the person ticks it and taps Save.
Future<void> showPairScopeApproval(
  BuildContext context, {
  required MeshService mesh,
  required String deviceId,
  required String initialName,
}) async {
  final nameController = TextEditingController(text: initialName);
  final selected = <PairScope>{};
  final saved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setDialog) => AlertDialog(
        key: const ValueKey<String>('pair-scope-sheet'),
        title: Text(
          'What may ${initialName.isEmpty ? 'this device' : initialName} do?',
          key: const ValueKey<String>('pair-scope-title'),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const ValueKey<String>('pair-scope-name-field'),
                controller: nameController,
                maxLength: 24,
                decoration: const InputDecoration(labelText: 'Device name'),
              ),
              const SizedBox(height: 4),
              const Text('Nothing outside the ticked boxes is allowed.'),
              const SizedBox(height: 8),
              for (final scope in PairScope.values)
                CheckboxListTile(
                  key: ValueKey<String>(
                    'pair-scope-checkbox-${scope.name}',
                  ),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: selected.contains(scope),
                  title: Text(scope.label),
                  subtitle: Text(scope.description),
                  onChanged: (value) => setDialog(() {
                    if (value == true) {
                      selected.add(scope);
                    } else {
                      selected.remove(scope);
                    }
                  }),
                ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('pair-scope-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey<String>('pair-scope-save'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
  final wantedName = nameController.text.trim();
  nameController.dispose();
  if (saved != true) return;
  if (wantedName.isNotEmpty && wantedName != initialName) {
    // A rejected name leaves the old name in place; the scope still saves.
    await mesh.renamePairedDevice(deviceId, wantedName);
  }
  await mesh.setDeviceScopes(deviceId, selected, freshYes: true);
}

/// Confirms a scope change for a device that is already paired.
///
/// Nothing changes unless this returns a set and the caller applies it with
/// `freshYes: true` — the tap on Save is that fresh yes.
Future<Set<PairScope>?> showScopeChangeDialog(
  BuildContext context, {
  required String deviceName,
  required Set<PairScope> initial,
}) {
  final selected = <PairScope>{...initial};
  return showDialog<Set<PairScope>>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setDialog) => AlertDialog(
        key: const ValueKey<String>('scope-change-dialog'),
        title: Text('Allow $deviceName to do these things?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Nothing outside the ticked boxes is allowed. This takes effect now.',
              ),
              const SizedBox(height: 8),
              for (final scope in PairScope.values)
                CheckboxListTile(
                  key: ValueKey<String>(
                    'scope-change-checkbox-${scope.name}',
                  ),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: selected.contains(scope),
                  title: Text(scope.label),
                  subtitle: Text(scope.description),
                  onChanged: (value) => setDialog(() {
                    if (value == true) {
                      selected.add(scope);
                    } else {
                      selected.remove(scope);
                    }
                  }),
                ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('scope-change-cancel'),
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey<String>('scope-change-save'),
            onPressed: () => Navigator.pop(dialogContext, selected),
            child: const Text('Yes, save'),
          ),
        ],
      ),
    ),
  );
}

/// One device the sheet found on the network, ready to pair with.
class _NearbyPick extends StatelessWidget {
  const _NearbyPick({
    required this.name,
    required this.platform,
    required this.onPair,
  });

  final String name;
  final String platform;
  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) {
    final palette = NexusPalette.of(context);
    return NexusGroup(
      children: [
        NexusRow(
          title: name,
          subtitle: '${platformLabel(platform)} · on your network',
          minHeight: NexusSize.row,
          leading: Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: palette.accentTint(0.10),
              borderRadius: NexusRadius.row,
            ),
            child: Icon(
              platformIcon(platform),
              size: 20,
              color: palette.accent,
            ),
          ),
          trailing: FilledButton(
            onPressed: onPair,
            child: const Text('Pair'),
          ),
        ),
      ],
    );
  }
}

/// Opens the pairing sheet. If [nearby] is given, the "Enter code" tab is
/// pre-filled with that device's address and port.
Future<void> showPairSheet(
  BuildContext context, {
  required MeshService mesh,
  DiscoveredDevice? nearby,
}) async {
  // Pairing is a form, not a list of verbs, so it opens as a real iOS sheet:
  // the page behind it pushes back, the grabber is the framework's own and is
  // wired to the drag, and the sheet stops just below the top of the screen
  // instead of floating in the bottom two thirds of it.
  await showNexusSheet<void>(
    context: context,
    color: NexusColors.surface,
    builder: (context, controller) =>
        _PairSheet(mesh: mesh, nearby: nearby, scroll: controller),
  );
}

/// A form field's caption, above the field.
///
/// A Cupertino field has no floating label to hold it, and that is not a loss:
/// a caption over a field is how iOS labels a form, and it stays readable once
/// the field has text in it.
class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: NexusSpace.sm),
        child: Text(
          text,
          style: NexusType.caption.copyWith(
            color: NexusColors.muted,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
}

class _PairSheet extends StatefulWidget {
  final MeshService mesh;
  final DiscoveredDevice? nearby;

  /// The sheet's scroll controller. A tab has to hand it to its own
  /// scrollable: the framework watches that controller to know when the
  /// content is at the top, which is the moment a downward drag stops
  /// scrolling the form and starts dismissing the sheet.
  final ScrollController scroll;

  const _PairSheet({required this.mesh, this.nearby, required this.scroll});

  @override
  State<_PairSheet> createState() => _PairSheetState();
}

class _PairSheetState extends State<_PairSheet> {
  /// Which step of the sheet is showing.
  ///
  /// The sheet opens on a chooser, not on a wall of transports: there is one
  /// obvious way to pair (the device you can see, or a QR code) and the rest
  /// is one tap away. -1 = chooser, 0 = show my code, 1 = enter a code,
  /// 2 = pair over cable.
  int _tab = -1;

  /// Whether "More ways to connect" is open.
  bool _moreWays = false;

  late PairingSession _session;
  late final TextEditingController _codeController;
  late final TextEditingController _addressController;
  late final TextEditingController _portController;
  bool _pairing = false;
  String? _error;

  /// The anywhere ticket a scanned code carried, held until the pairing it
  /// belongs to succeeds — there is no row to write it to before that.
  String? _scannedTicketFor;
  String? _scannedTicket;

  /// Camera scanning needs a real camera; the phone can scan, desktop types.
  bool get _canScan =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS;

  /// Cable pairing is a desktop feature: the PC identifies the connected
  /// device and serves the matching app over the cable.
  bool get _canCable =>
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS;

  @override
  void initState() {
    super.initState();
    // The code is spent by the first device that pairs with it. Rebuild when
    // that happens so the sheet stops offering a code that no longer works.
    widget.mesh.addListener(_onMeshChanged);
    _session = widget.mesh.beginQrPairing();
    _codeController = TextEditingController();
    _addressController = TextEditingController(
      text: widget.nearby?.address ?? '',
    );
    // Only a device we already found has a known peer port to prefill. Opening
    // the manual "Enter a code" tab with no nearby device must leave the port
    // empty: pre-filling this device's own port reads as "use this", and the
    // form then rejects it (or dials ourselves) when the user submits.
    _portController = TextEditingController(
      text: widget.nearby == null ? '' : '${widget.nearby!.port}',
    );
    if (widget.nearby != null) _prefill(widget.nearby);
    // Add our LAN IP to the QR as soon as we know it, so the other device can
    // connect straight from a scan without typing an address.
    unawaited(_refreshQrWithIp());
  }

  /// Points the code step at a device the user picked from the nearby list,
  /// so the common path is one tap instead of an address to type.
  void _prefill(DiscoveredDevice? device) {
    if (device == null) return;
    _tab = 1;
    _addressController.text = device.address;
    _portController.text = '${device.port}';
  }

  Future<void> _refreshQrWithIp() async {
    // The token is minted from the IP cache, which fills in seconds after
    // start. If it was empty, mint once more so the QR carries an address.
    // No artificial delay: a pending timer outlives widget tests (and the
    // sheet itself) and fails them on dispose.
    if (!mounted) return;
    if (widget.mesh.qrShown?.address?.isNotEmpty == true) return;
    final ips = await detectAllIpv4s();
    if (!mounted || ips.isEmpty) return;
    setState(() {
      _session = widget.mesh.beginQrPairing();
    });
  }

  /// Opens the camera and scans. A v2 QR only SENDS a pairing request —
  /// the other device must still tap Allow, and nothing is read from it.
  /// A legacy v1 QR falls back to the manual-code path.
  Future<void> _scanQr() async {
    final scanned = await Navigator.push(
      context,
      CupertinoPageRoute(builder: (_) => const ScanQrPage()),
    );
    if (scanned == null || !mounted) return;
    if (scanned is QrPairingToken) {
      await _pairWithQrToken(scanned);
      return;
    }
    if (scanned is! PairPayload) return;
    final payload = scanned;
    if (payload.id == widget.mesh.identity.id) {
      setState(
        () =>
            _error = 'That is this device’s own code — scan the other device.',
      );
      return;
    }
    // Build the full candidate list: the primary IP first, then every
    // announced IP, then any address we already know for this device.
    final candidates = <String>[];
    void add(String a) {
      if (a.isNotEmpty && !candidates.contains(a)) candidates.add(a);
    }

    add(payload.ip ?? '');
    for (final a in payload.ips) add(a);
    for (final a
        in widget.mesh.pairedDevices
            .where((d) => d.id == payload.id)
            .expand((d) => [d.address, ...d.addresses])) {
      add(a);
    }
    if (payload.irohTicket.isNotEmpty) {
      _scannedTicketFor = payload.id;
      _scannedTicket = payload.irohTicket;
    }
    setState(() {
      _codeController.text = payload.code;
      _portController.text = '${payload.port}';
      _addressController.text = candidates.isNotEmpty ? candidates.first : '';
      _error = null;
    });
    // Try every address the QR advertised, not just the first: a QR carries
    // them all precisely because any single one can be stale (the device
    // changed networks, a VPN is down, a Docker bridge looks like a LAN).
    await _pair(addresses: candidates);
  }

  /// Sends a v2 QR pairing request after the scanner's explicit confirm.
  /// Shows the 4-digit code so both users compare the same value.
  Future<void> _pairWithQrToken(QrPairingToken token) async {
    if (token.expired) {
      setState(() => _error = 'That QR expired — ask for a fresh one.');
      return;
    }
    final addresses = <String>[];
    void add(String a) {
      if (a.isNotEmpty && !addresses.contains(a)) addresses.add(a);
    }
    add(token.address ?? '');
    setState(() {
      _pairing = true;
      _error = null;
    });
    final result = await widget.mesh.pairWithQrCandidates(
      token: token,
      addresses: addresses,
    );
    if (!mounted) return;
    setState(() => _pairing = false);
    if (result.ok) {
      final paired = widget.mesh.pairedDevices
          .where((d) => d.name == result.peerName)
          .lastOrNull;
      if (paired != null && mounted) {
        await showPairScopeApproval(
          context,
          mesh: widget.mesh,
          deviceId: paired.id,
          initialName: paired.name,
        );
        if (!mounted) return;
      }
      HapticFeedback.lightImpact();
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Paired with ${result.peerName ?? 'device'}. 🎉')),
      );
    } else {
      // "reached" means the request landed and waits for Allow on the
      // other side — that is the flow working, not an error to hide.
      setState(
        () => _error = result.reached
            ? 'Request sent — ask the other device to tap Allow (code ${token.code}).'
            : result.error,
      );
    }
  }

  void _onMeshChanged() {
    if (mounted) setState(() {});
  }

  /// Issues a new QR so the next device has something that works.
  /// Single-use: the old pid can never pair afterwards.
  void _newCode() {
    setState(() {
      _session = widget.mesh.beginQrPairing();
      _error = null;
    });
    HapticFeedback.selectionClick();
  }

  @override
  void dispose() {
    widget.mesh.removeListener(_onMeshChanged);
    _codeController.dispose();
    _addressController.dispose();
    _portController.dispose();
    super.dispose();
  }

  /// Pairs with the code in the fields. When [addresses] is given (a scanned
  /// QR), every advertised address is tried before giving up; otherwise the
  /// single address the user typed is used.
  Future<void> _pair({List<String>? addresses}) async {
    final code = _codeController.text.trim();
    final address = _addressController.text.trim();
    final port = int.tryParse(_portController.text.trim());

    if (code.isEmpty) {
      setState(() => _error = 'Enter the code shown on the other device.');
      return;
    }
    if (address.isEmpty || port == null || port <= 0 || port > 65535) {
      setState(
        () => _error = 'Enter the address and port of the other device.',
      );
      return;
    }

    HapticFeedback.selectionClick();
    setState(() {
      _pairing = true;
      _error = null;
    });
    final result = addresses == null
        ? await widget.mesh.pairWith(
            address: address,
            port: port,
            code: code,
          )
        : await widget.mesh.pairWithCandidates(
            addresses: addresses,
            port: port,
            code: code,
          );
    if (!mounted) return;
    setState(() => _pairing = false);
    if (result.ok) {
      // The scanned ticket belongs to the row that pairing just made: with it,
      // the two devices can reach each other the moment they leave this Wi-Fi.
      final String? ticketFor = _scannedTicketFor;
      final String? ticket = _scannedTicket;
      if (ticketFor != null && ticket != null && ticket.isNotEmpty) {
        await widget.mesh.setIrohTicket(ticketFor, ticket);
      }
      if (!mounted) return;
      final paired = widget.mesh.pairedDevices
          .where((d) => d.name == result.peerName)
          .lastOrNull;
      if (paired != null && mounted) {
        await showPairScopeApproval(
          context,
          mesh: widget.mesh,
          deviceId: paired.id,
          initialName: paired.name,
        );
        if (!mounted) return;
      }
      HapticFeedback.lightImpact();
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Paired with ${result.peerName ?? 'device'}. 🎉'),
        ),
      );
    } else {
      setState(() => _error = result.error);
    }
  }

  /// Takes the ticket the other device shows and keeps it with its pairing row.
  Future<void> _enterTicket() async {
    final peers = widget.mesh.pairedDevices.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    if (peers.isEmpty) {
      setState(
        () => _error = 'Pair with the other device first, then paste its '
            'ticket here.',
      );
      return;
    }
    final controller = TextEditingController();
    String chosen = peers.first.id;
    final bool? save = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialog) => AlertDialog(
          title: const Text('The other device’s ticket'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'On the other device: Settings → Reach this device from '
                'anywhere. Copy its ticket and paste it here.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              CupertinoTextField(
                controller: controller,
                autofocus: true,
                placeholder: 'nexus://iroh?t=…',
                padding: const EdgeInsets.all(10),
              ),
              if (peers.length > 1) ...<Widget>[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final peer in peers)
                      ChoiceChip(
                        label: Text(peer.name),
                        selected: chosen == peer.id,
                        onSelected: (_) => setDialog(() => chosen = peer.id),
                      ),
                  ],
                ),
              ],
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    final String ticket = controller.text.trim();
    controller.dispose();
    if (save != true || !mounted) return;
    final bool ok = await widget.mesh.setIrohTicket(chosen, ticket);
    if (!mounted) return;
    setState(
      () => _error = ok
          ? null
          : 'That does not look like a ticket. Copy the whole line from the '
                'other device.',
    );
    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Ticket saved — reach works from anywhere.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        // Room under the framework's grabber, and under the keyboard when a
        // field on the "Enter code" tab has focus.
        top: 14,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 18),
          Row(
            children: [
              if (_tab >= 0)
                IconButton(
                  onPressed: () => setState(() => _tab = -1),
                  tooltip: 'Back',
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _tab < 0 ? 'Add device' : 'Finish pairing',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    // Where the user is in the flow, so the second screen is not
                    // an unexplained jump from the chooser (§9 Goal-Gradient).
                    if (_tab >= 0)
                      Text(
                        'Step 2 of 2',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => Navigator.pop(context),
                tooltip: 'Close',
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: switch (_tab) {
              -1 => _buildChooseTab(context),
              0 => _buildShowTab(context),
              1 => _buildEnterTab(context),
              _ => _buildCableTab(context),
            },
          ),
        ],
      ),
    );
  }

  /// The chooser: the one obvious way in, the rest behind a tap.
  Widget _buildChooseTab(BuildContext context) {
    final palette = NexusPalette.of(context);
    final nearby = widget.mesh.nearbyDevices
        .where((d) => !widget.mesh.isPaired(d.id))
        .toList();

    return ListView(
      controller: widget.scroll,
      padding: const EdgeInsets.only(top: NexusSpace.sm, bottom: NexusSpace.lg),
      children: [
        Text(
          nearby.isEmpty
              ? 'No devices nearby yet. Open Devices → Add device on the other '
                  'one, or use a QR code below.'
              : 'Pick a device you can see. Pairing asks for a code on the '
                  'other side.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (nearby.isNotEmpty) ...[
          const SizedBox(height: NexusSpace.md),
          for (final device in nearby)
            Padding(
              padding: const EdgeInsets.only(bottom: NexusSpace.sm),
              child: _NearbyPick(
                name: device.name,
                platform: device.platform,
                onPair: () => setState(() {
                  _prefill(device);
                  _error = null;
                }),
              ),
            ),
        ],
        if (_canScan) ...[
          const SizedBox(height: NexusSpace.lg),
          FilledButton.tonalIcon(
            onPressed: () => unawaited(_scanQr()),
            icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
            label: const Text('Scan a QR code'),
          ),
        ],
        const SizedBox(height: NexusSpace.lg),
        Divider(color: palette.separator, height: 1),
        const SizedBox(height: NexusSpace.sm),
        // Progressive disclosure: every transport is here, none of them is in
        // the way of the two that matter.
        NexusPressable(
          onTap: () => setState(() => _moreWays = !_moreWays),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: NexusSpace.md),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'More ways to connect',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                Icon(
                  _moreWays
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  color: palette.textTertiary,
                ),
              ],
            ),
          ),
        ),
        if (_moreWays) ...[
          NexusGroup(
            children: [
              NexusRow(
                title: 'Enter a code from the other device',
                minHeight: NexusSize.rowCompact,
                leading: Icon(
                  Icons.keyboard_rounded,
                  size: 20,
                  color: palette.textSecondary,
                ),
                chevron: true,
                onTap: () => setState(() => _tab = 1),
              ),
              NexusRow(
                title: 'Show my code instead',
                minHeight: NexusSize.rowCompact,
                leading: Icon(
                  Icons.qr_code_2_rounded,
                  size: 20,
                  color: palette.textSecondary,
                ),
                chevron: true,
                onTap: () => setState(() => _tab = 0),
              ),
              NexusRow(
                title: 'Pair without a network',
                subtitle:
                    'Two codes, no Wi-Fi. Works in airplane mode.',
                minHeight: NexusSize.rowCompact,
                leading: Icon(
                  Icons.wifi_off_rounded,
                  size: 20,
                  color: palette.textSecondary,
                ),
                chevron: true,
                onTap: () => unawaited(
                  OfflinePairPage.show(context, widget.mesh),
                ),
              ),
              if (_canCable)
                NexusRow(
                  title: 'Pair over a USB cable',
                  subtitle: 'Needs the device plugged into this computer.',
                  minHeight: NexusSize.rowCompact,
                  leading: Icon(
                    Icons.usb_rounded,
                    size: 20,
                    color: palette.textSecondary,
                  ),
                  chevron: true,
                  onTap: () => setState(() => _tab = 2),
                ),
            ],
          ),
          const SizedBox(height: NexusSpace.md),
        ],
      ],
    );
  }

  Widget _buildShowTab(BuildContext context) {
    final valid = widget.mesh.qrShownActive;
    return SingleChildScrollView(
      controller: widget.scroll,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // A spent code's QR is dead — scanning it would fail. Only draw a
          // code that can still pair, so the picture never lies.
          if (valid)
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Center(
                child: QrImageView(
                  data: _session.qrPayload,
                  size: 200,
                  backgroundColor: Colors.white,
                  // Dense QRs fail on cheap cameras: Q stays readable while
                  // keeping the minimal v2 payload small.
                  errorCorrectionLevel: QrErrorCorrectLevel.Q,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Color(0xFF0B0F14),
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Color(0xFF0B0F14),
                  ),
                ),
              ),
            )
          else
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: NexusColors.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: NexusColors.border),
              ),
              child: const Center(
                child: Icon(
                  Icons.check_circle_outline_rounded,
                  size: 48,
                  color: NexusColors.ok,
                ),
              ),
            ),
          const SizedBox(height: 16),
          Center(
            child: Text(
              valid ? _session.code : 'Code no longer usable',
              // The two sizes come from the scale; the wide tracking is the
              // code's own, because eight digits read as groups, not words.
              style: NexusType.display.copyWith(
                fontSize: valid
                    ? NexusType.display.fontSize
                    : NexusType.title.fontSize,
                fontWeight: FontWeight.w800,
                letterSpacing: valid ? 6 : 0,
                color: valid ? NexusColors.text : NexusColors.muted,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(height: NexusSpace.sm),
          Text(
            'On the other device: add this one, then enter the code above. The '
            'two devices pair directly — no cloud, no account.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(
            valid
                ? 'Code expires in 2 minutes and works once. Scanning only '
                    'sends a request — nothing pairs until you tap Allow below.'
                : 'Each code pairs one device. Show a new code for the next one.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: NexusColors.muted),
          ),
          const SizedBox(height: 10),
          _TailscaleBanner(),
          const SizedBox(height: 14),
          if (valid)
            OutlinedButton.icon(
              onPressed: () => NexusClipboard.setSensitiveText(_session.code),
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('Copy code'),
            )
          else
            FilledButton.icon(
              onPressed: _newCode,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Show a new code'),
            ),
          const SizedBox(height: 14),
          _buildAnywhere(context),
          const SizedBox(height: 14),
          _buildInboundRequests(context),
        ],
      ),
    );
  }

  /// The anywhere half of pairing: this device's iroh ticket as a QR and a
  /// short code, plus the way to enter the other device's.
  ///
  /// It is on the same screen as the code because it is the same act — "this
  /// is how you reach me" — and it is below the LAN code because the LAN code
  /// is still the fast path when both devices are on one Wi-Fi.
  Widget _buildAnywhere(BuildContext context) {
    final IrohLink? link = widget.mesh.irohLink;
    if (link == null) return const SizedBox.shrink();
    final bool ready = link.status == IrohStatus.ready && link.ticket.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Reach from anywhere',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 6),
        Text(
          'The ticket below is this device’s address outside your Wi-Fi. It '
          'does not change, and it keeps working on mobile data or behind two '
          'routers.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (ready) ...<Widget>[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Center(
              child: QrImageView(
                data: link.ticket,
                size: 132,
                backgroundColor: Colors.white,
                errorCorrectionLevel: QrErrorCorrectLevel.Q,
                eyeStyle: const QrEyeStyle(
                  eyeShape: QrEyeShape.square,
                  color: Color(0xFF0B0F14),
                ),
                dataModuleStyle: const QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.square,
                  color: Color(0xFF0B0F14),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Center(
            child: Text(
              link.shortCode,
              style: NexusType.title.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: 3,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: NexusColors.text,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            link.sentence,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: NexusColors.muted,
            ),
          ),
        ] else
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              link.sentence,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: () => unawaited(_enterTicket()),
          icon: const Icon(Icons.content_paste_rounded, size: 16),
          label: const Text('Enter the other device’s ticket'),
        ),
      ],
    );
  }

  /// Inbound QR requests: "Device wants to pair. Code: XXXX. Allow?"
  /// Nothing here paired anything — Allow is the pairing act.
  Widget _buildInboundRequests(BuildContext context) {
    final reqs = widget.mesh.pendingQrRequests;
    if (reqs.isEmpty) {
      return Text(
        'No pairing requests yet. When the other device scans, its request '
        'appears here for you to allow.',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: NexusColors.muted,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final req in reqs)
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: NexusColors.accent.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: NexusColors.accent.withValues(alpha: 0.3),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'A device wants to pair. Code: ${req.code}. Allow?',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: () async {
                          final ok = await widget.mesh.acceptQrPairing(
                            req.pairingId,
                          );
                          if (!mounted) return;
                          setState(
                            () => _error = ok
                                ? null
                                : 'That request expired — ask for a fresh scan.',
                          );
                        },
                        child: const Text('Allow'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () =>
                            widget.mesh.rejectQrPairing(req.pairingId),
                        child: const Text('Deny'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildCableTab(BuildContext context) {
    // The PC is the one that drives cable pairing — it identifies the
    // connected device, installs the matching app over the cable, and opens
    // the tunnel. A phone is the device being set up, so it gets a guide
    // instead of a "start" button (a phone cannot install apps on a PC).
    if (!_canCable) {
      return SingleChildScrollView(
        controller: widget.scroll,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: NexusColors.accent.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: NexusColors.accent.withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.usb_rounded,
                    size: 20,
                    color: NexusColors.accent,
                  ),
                  const SizedBox(width: NexusSpace.sm),
                  Expanded(
                    child: Text(
                      'Plug this phone into a PC running Nexus and the PC does '
                      'the work: it spots this phone over the cable, installs '
                      'or updates Nexus on it if needed, and opens a secure '
                      'tunnel — no Wi-Fi used for the pairing.',
                      style: NexusType.caption.copyWith(
                        color: NexusColors.text,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Phone to PC pairing',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Text(
              '1. On this phone: enable USB debugging (Settings > Developer '
              'options > USB debugging).',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              '2. Plug this phone into the PC, then on the PC open Nexus > '
              'Pair a device > Pair over cable.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              '3. When the PC shows a code and a port: open \"Enter a code\" '
              'here and type Address 127.0.0.1, the port shown on the PC, and '
              'that code, then tap Pair.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),
            Text(
              'Two phones and one cable?',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Text(
              'Android cannot bridge two phones over a single USB cable, so '
              'phone-to-phone pairing over USB is not possible on a normal '
              'phone. To pair two phones anywhere with no router and no '
              'internet: put one in hotspot mode and pair the other to it '
              'with a code or a QR scan — same direct, private pairing, over '
              'the hotspot link instead of a cable.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      controller: widget.scroll,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: NexusColors.accent.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: NexusColors.accent.withValues(alpha: 0.3),
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.usb_rounded,
                  size: 20,
                  color: NexusColors.accent,
                ),
                const SizedBox(width: NexusSpace.sm),
                Expanded(
                  child: Text(
                    'Plug the device into this PC with a cable. This PC identifies '
                    'what is connected and sends the matching Nexus app — a phone '
                    'gets the Android app over the cable, a Raspberry Pi or other '
                    'Linux device gets a setup script.',
                    style: NexusType.caption.copyWith(
                      color: NexusColors.text,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: () async {
              final paired = await Navigator.push<bool>(
                this.context,
                CupertinoPageRoute(
                  builder: (_) => CablePairPage(mesh: widget.mesh),
                ),
              );
              if (paired == true && mounted) {
                Navigator.pop(this.context);
                ScaffoldMessenger.of(this.context).showSnackBar(
                  const SnackBar(
                    content: Text('Device paired over the cable. 🎉'),
                  ),
                );
              }
            },
            icon: const Icon(Icons.usb_rounded, size: 18),
            label: const Text('Start cable pairing'),
          ),
          const SizedBox(height: 10),
          Text(
            'Only runs when you start it — nothing is detected or installed '
            'until you tap the button.',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: NexusColors.muted),
          ),
        ],
      ),
    );
  }

  Widget _buildEnterTab(BuildContext context) {
    return SingleChildScrollView(
      controller: widget.scroll,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.nearby != null)
            Container(
              padding: const EdgeInsets.all(12),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: NexusColors.accent.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: NexusColors.accent.withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.wifi_rounded,
                    size: 18,
                    color: NexusColors.accent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Pairing with ${widget.nearby!.name} — enter the code it is showing.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          // Cupertino fields, not Material `TextField`s: this form lives in a
          // sheet, which is a Cupertino route with no `Material` above it, and
          // a Material field asserts (`debugCheckHasMaterial`) the moment it
          // builds. The label sits above the field instead of floating in it,
          // which is where iOS puts a form's captions anyway.
          const _FieldLabel('Code'),
          CupertinoTextField(
            controller: _codeController,
            textCapitalization: TextCapitalization.characters,
            placeholder: 'XXXX-XXXX',
            style: NexusType.title.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: 4,
              color: NexusColors.text,
            ),
            onSubmitted: (_) => _pair(),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _FieldLabel('Address'),
                    CupertinoTextField(
                      controller: _addressController,
                      placeholder: '192.168.1.23',
                      onSubmitted: (_) => _pair(),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const _FieldLabel('Port'),
                    CupertinoTextField(
                      controller: _portController,
                      keyboardType: TextInputType.number,
                      onSubmitted: (_) => _pair(),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Address and port are usually filled in for you when the device was '
            'found on your network.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: NexusColors.danger.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: NexusColors.danger.withValues(alpha: 0.4),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    size: 18,
                    color: NexusColors.danger,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _error!,
                      style: NexusType.caption.copyWith(
                        color: NexusColors.danger,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          if (_canScan)
            OutlinedButton.icon(
              onPressed: _pairing ? null : _scanQr,
              icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
              label: const Text('Scan a QR code instead'),
            ),
          if (_canScan) const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: _pairing ? null : _pair,
            icon: _pairing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Color(0xFF06251F),
                    ),
                  )
                : const Icon(Icons.link_rounded, size: 18),
            label: Text(_pairing ? 'Pairing…' : 'Pair'),
          ),
        ],
      ),
    );
  }
}

/// Shows Tailscale status in the pairing UI so users know their device
/// is reachable across the internet (not just on the same WiFi).
class _TailscaleBanner extends StatefulWidget {
  const _TailscaleBanner();

  @override
  State<_TailscaleBanner> createState() => _TailscaleBannerState();
}

class _TailscaleBannerState extends State<_TailscaleBanner> {
  bool _loading = true;
  TailscaleInfo? _info;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final info = await detectTailscaleInfo();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _info = info;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const SizedBox.shrink();
    if (_info == null || !_info!.online) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: NexusColors.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: NexusColors.border),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.wifi_off_rounded,
              size: 14,
              color: NexusColors.muted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'No Tailscale — devices must be on the same network.',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: NexusColors.muted),
              ),
            ),
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: NexusColors.ok.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: NexusColors.ok.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.check_circle_rounded,
            size: 14,
            color: NexusColors.ok,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Tailscale active — paired devices can connect from anywhere.',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: NexusColors.ok),
            ),
          ),
        ],
      ),
    );
  }
}
