import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import '../../providers/connection_provider.dart';
import '../../models/connection_model.dart';
import '../tour/app_tour.dart';

class AddConnectionScreen extends StatefulWidget {
  final ConnectionModel? connection; // For editing existing connection

  const AddConnectionScreen({super.key, this.connection});

  @override
  State<AddConnectionScreen> createState() => _AddConnectionScreenState();
}

class _AddConnectionScreenState extends State<AddConnectionScreen> {
  final _formKey = GlobalKey<FormState>();
  late TextEditingController _nameController;
  late TextEditingController _hostController;
  late TextEditingController _portController;
  late TextEditingController _usernameController;
  late TextEditingController _passwordController;
  late TextEditingController _sshKeyController;
  late TextEditingController _remoteDirController;

  ConnectionProtocol _selectedProtocol = ConnectionProtocol.ftp;
  bool _obscurePassword = true;
  bool _showAdvanced = false;

  // Guided tour targets.
  final _scrollController = ScrollController();
  final _nameKey = GlobalKey();
  final _protocolKey = GlobalKey();
  final _hostKey = GlobalKey();
  final _portKey = GlobalKey();
  final _usernameKey = GlobalKey();
  final _passwordKey = GlobalKey();
  final _sshKeyKey = GlobalKey();
  final _advancedKey = GlobalKey();
  final _remoteDirKey = GlobalKey();
  final _saveKey = GlobalKey();

  @override
  void initState() {
    super.initState();

    // Initialize controllers with existing connection data if editing
    _nameController = TextEditingController(
      text: widget.connection?.name ?? '',
    );
    _hostController = TextEditingController(
      text: widget.connection?.host ?? '',
    );
    _portController = TextEditingController(
      text:
          widget.connection?.port.toString() ??
          _selectedProtocol.defaultPort.toString(),
    );
    _usernameController = TextEditingController(
      text: widget.connection?.username ?? '',
    );
    _passwordController = TextEditingController(
      text: widget.connection?.password ?? '',
    );
    _sshKeyController = TextEditingController(
      text: widget.connection?.sshKeyPath ?? '',
    );
    _remoteDirController = TextEditingController(
      text: widget.connection?.remoteDirectory ?? '/',
    );

    if (widget.connection != null) {
      _selectedProtocol = widget.connection!.protocol;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => _showTour());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _nameController.dispose();
    _hostController.dispose();
    _portController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _sshKeyController.dispose();
    _remoteDirController.dispose();
    super.dispose();
  }

  /// Shows this screen's guided tour (first open, or [force] from the
  /// "?" button).
  Future<void> _showTour({bool force = false}) async {
    if (!mounted) return;
    FocusScope.of(context).unfocus();
    if (force && _scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    await ScreenTour.maybeShow(
      context: context,
      screenId: 'add_connection',
      stepsBuilder: _tourSteps,
      force: force,
    );
  }

  /// The key if its widget is fully on screen right now, else null (the
  /// step is then shown as a centered card, so it never points off-screen).
  GlobalKey? _ifVisible(GlobalKey key) {
    final ctx = key.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    final top = box.localToGlobal(Offset.zero).dy;
    final bottom = top + box.size.height;
    final media = MediaQuery.of(context);
    final visibleBottom = media.size.height - media.viewInsets.bottom;
    return top >= media.padding.top && bottom <= visibleBottom ? key : null;
  }

  /// Put the card below targets in the upper half and above the others.
  ContentAlign _alignFor(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return ContentAlign.bottom;
    final center = box.localToGlobal(Offset.zero).dy + box.size.height / 2;
    return center > MediaQuery.of(context).size.height * 0.5
        ? ContentAlign.top
        : ContentAlign.bottom;
  }

  /// Only add a step when its control exists (e.g. SSH key is SFTP-only).
  AppTourStep? _step(
    GlobalKey key, {
    required String title,
    required String text,
    required IconData icon,
    bool keepIfHidden = false,
  }) {
    if (key.currentContext == null && !keepIfHidden) return null;
    final visibleKey = _ifVisible(key);
    return AppTourStep(
      key: visibleKey,
      title: title,
      text: text,
      icon: icon,
      align: visibleKey == null ? ContentAlign.bottom : _alignFor(key),
    );
  }

  List<AppTourStep> _tourSteps() {
    final isEditing = widget.connection != null;
    final steps = <AppTourStep?>[
      AppTourStep(
        title: isEditing ? 'Edit your server' : 'Add a new server',
        text:
            'This form saves the details the app needs to reach your server. '
            "Let's look at each field. You only need to fill it once - "
            'after that, one tap on the Dashboard connects you.',
        icon: Icons.add_link,
      ),
      _step(
        _nameKey,
        title: 'Connection name',
        text:
            'Any name you like, only for you. It is shown on the Dashboard, '
            'e.g. "Home NAS" or "Company website".',
        icon: Icons.label,
      ),
      _step(
        _protocolKey,
        title: 'Choose the protocol',
        text:
            'FTP: classic file transfer, not encrypted (port 21).\n'
            'FTPS: the same FTP, but encrypted with TLS (port 21).\n'
            'SFTP: secure file transfer over SSH (port 22) - use this for '
            'Linux servers and VPS. SFTP also unlocks the server dashboard, '
            'terminal and Docker tools.',
        icon: Icons.swap_horiz,
      ),
      _step(
        _hostKey,
        title: 'Host (server address)',
        text:
            'The IP address or domain of the server, without "ftp://", '
            'e.g. 192.168.1.10 or ftp.example.com.',
        icon: Icons.dns,
      ),
      _step(
        _portKey,
        title: 'Port',
        text:
            'Filled in for you when you pick a protocol: 21 for FTP/FTPS, '
            '22 for SFTP. Change it only if your server uses a custom port '
            '(e.g. 2222).',
        icon: Icons.numbers,
      ),
      _step(
        _usernameKey,
        title: 'Username',
        text:
            'The login name for the server, e.g. "root", "ubuntu" or your '
            'hosting account name. For public FTP servers try "anonymous".',
        icon: Icons.person,
      ),
      _step(
        _passwordKey,
        title: 'Password',
        text:
            'The password for this user. Tap the eye icon to show or hide it. '
            'It is saved only on this phone, in the app\'s private storage.',
        icon: Icons.lock,
      ),
      _step(
        _sshKeyKey,
        title: 'SSH private key (optional)',
        text:
            'For SFTP you can log in with a key file instead of a password. '
            'Tap to pick your private key (e.g. id_ed25519 or id_rsa). '
            'When a key is set, the password field is hidden. Leave it empty '
            'to use the password.',
        icon: Icons.key,
      ),
      _step(
        _advancedKey,
        title: 'Advanced options',
        text:
            'Tap here to show extra settings, like the start folder that '
            'opens first after you connect.',
        icon: Icons.tune,
      ),
      _step(
        _remoteDirKey,
        title: 'Remote directory',
        text:
            'The folder the file browser opens first, e.g. /var/www or '
            '/home/ubuntu. Keep "/" to start at the top. If the folder does '
            'not exist, the app opens "/" instead.',
        icon: Icons.folder,
      ),
      _step(
        _saveKey,
        keepIfHidden: true,
        title: isEditing ? 'Save changes' : 'Save the connection',
        text:
            'When all fields are filled, tap the '
            '"${isEditing ? 'Save Changes' : 'Add Connection'}" button at the '
            'bottom. Missing fields are marked in red. Then tap the server '
            'on the Dashboard to connect.',
        icon: Icons.save,
      ),
      const AppTourStep(
        title: "You're ready!",
        text:
            'Fill in your server details and save. Tip: tap the ? button at '
            'the top any time to see this guide again.',
        icon: Icons.check_circle,
      ),
    ];
    return steps.whereType<AppTourStep>().toList();
  }

  /// Pick a private key and copy it into app-private storage: the picker
  /// returns a cache copy Android may delete, and keys shouldn't sit in
  /// shared storage.
  Future<void> _pickSshKey() async {
    final result = await FilePicker.platform.pickFiles();
    final picked = result?.files.single;
    if (picked?.path == null) return;

    final source = File(picked!.path!);
    String content;
    try {
      content = await source.readAsString();
    } catch (_) {
      content = '';
    }
    if (!content.contains('PRIVATE KEY')) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'That file is not an SSH private key (e.g. id_ed25519)',
          ),
        ),
      );
      return;
    }

    final dir = Directory(
      '${(await getApplicationSupportDirectory()).path}/ssh_keys',
    );
    await dir.create(recursive: true);
    final dest = File(
      '${dir.path}/${DateTime.now().millisecondsSinceEpoch}_${picked.name}',
    );
    await dest.writeAsString(content);

    if (!mounted) return;
    setState(() => _sshKeyController.text = dest.path);
  }

  @override
  Widget build(BuildContext context) {
    final isEditing = widget.connection != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(isEditing ? 'Edit Connection' : 'Add Connection'),
        actions: [TourHelpButton(onPressed: () => _showTour(force: true))],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          controller: _scrollController,
          padding: const EdgeInsets.all(16),
          children: [
            // Connection name
            TextFormField(
              key: _nameKey,
              controller: _nameController,
              decoration: const InputDecoration(
                labelText: 'Connection Name',
                hintText: 'My FTP Server',
                prefixIcon: Icon(Icons.label),
              ),
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return 'Please enter a connection name';
                }
                return null;
              },
            ),
            const SizedBox(height: 16),

            // Protocol selector
            Card(
              key: _protocolKey,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Protocol',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    SegmentedButton<ConnectionProtocol>(
                      segments: const [
                        ButtonSegment(
                          value: ConnectionProtocol.ftp,
                          label: Text('FTP'),
                          icon: Icon(Icons.folder_shared),
                        ),
                        ButtonSegment(
                          value: ConnectionProtocol.ftps,
                          label: Text('FTPS'),
                          icon: Icon(Icons.lock),
                        ),
                        ButtonSegment(
                          value: ConnectionProtocol.sftp,
                          label: Text('SFTP'),
                          icon: Icon(Icons.vpn_key),
                        ),
                      ],
                      selected: {_selectedProtocol},
                      onSelectionChanged:
                          (Set<ConnectionProtocol> newSelection) {
                            setState(() {
                              _selectedProtocol = newSelection.first;
                              _portController.text = _selectedProtocol
                                  .defaultPort
                                  .toString();
                            });
                          },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // Host
            TextFormField(
              key: _hostKey,
              controller: _hostController,
              decoration: const InputDecoration(
                labelText: 'Host',
                hintText: 'ftp.example.com',
                prefixIcon: Icon(Icons.dns),
              ),
              keyboardType: TextInputType.url,
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return 'Please enter a host';
                }
                return null;
              },
            ),
            const SizedBox(height: 16),

            // Port
            TextFormField(
              key: _portKey,
              controller: _portController,
              decoration: const InputDecoration(
                labelText: 'Port',
                prefixIcon: Icon(Icons.numbers),
              ),
              keyboardType: TextInputType.number,
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return 'Please enter a port';
                }
                if (int.tryParse(value) == null) {
                  return 'Please enter a valid port number';
                }
                return null;
              },
            ),
            const SizedBox(height: 16),

            // Username
            TextFormField(
              key: _usernameKey,
              controller: _usernameController,
              decoration: const InputDecoration(
                labelText: 'Username',
                prefixIcon: Icon(Icons.person),
              ),
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return 'Please enter a username';
                }
                return null;
              },
            ),
            const SizedBox(height: 16),

            // Password (hide for SFTP if using SSH key)
            if (_selectedProtocol != ConnectionProtocol.sftp ||
                _sshKeyController.text.isEmpty)
              TextFormField(
                key: _passwordKey,
                controller: _passwordController,
                decoration: InputDecoration(
                  labelText: 'Password',
                  prefixIcon: const Icon(Icons.lock),
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility
                          : Icons.visibility_off,
                    ),
                    onPressed: () {
                      setState(() {
                        _obscurePassword = !_obscurePassword;
                      });
                    },
                  ),
                ),
                obscureText: _obscurePassword,
              ),
            const SizedBox(height: 16),

            // SSH Key for SFTP
            if (_selectedProtocol == ConnectionProtocol.sftp)
              Column(
                children: [
                  TextFormField(
                    key: _sshKeyKey,
                    controller: _sshKeyController,
                    readOnly: true,
                    onTap: _pickSshKey,
                    decoration: InputDecoration(
                      labelText: 'SSH Private Key (Optional)',
                      hintText: 'Tap to select key file',
                      prefixIcon: const Icon(Icons.key),
                      helperText: 'Leave empty to use password authentication',
                      suffixIcon: _sshKeyController.text.isEmpty
                          ? const Icon(Icons.folder_open)
                          : IconButton(
                              icon: const Icon(Icons.clear),
                              tooltip: 'Remove key',
                              onPressed: () =>
                                  setState(() => _sshKeyController.clear()),
                            ),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ),

            // Advanced options toggle
            TextButton.icon(
              key: _advancedKey,
              icon: Icon(_showAdvanced ? Icons.expand_less : Icons.expand_more),
              label: Text(
                _showAdvanced
                    ? 'Hide Advanced Options'
                    : 'Show Advanced Options',
              ),
              onPressed: () {
                setState(() {
                  _showAdvanced = !_showAdvanced;
                });
              },
            ),

            if (_showAdvanced) ...[
              const Divider(),
              const SizedBox(height: 8),
              Text(
                'Advanced Settings',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 16),
              const Text(
                'Additional settings like timeout and encoding can be added here.',
              ),
              const SizedBox(height: 16),
              // Remote Directory
              TextFormField(
                key: _remoteDirKey,
                controller: _remoteDirController,
                decoration: const InputDecoration(
                  labelText: 'Remote Directory',
                  hintText: '/',
                  prefixIcon: Icon(Icons.folder),
                  helperText:
                      'Initial directory to open. Falls back to / if invalid.',
                ),
              ),
              const SizedBox(height: 16),
            ],

            const SizedBox(height: 24),

            // Save button
            ElevatedButton(
              key: _saveKey,
              onPressed: _saveConnection,
              style: ElevatedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 16),
                minimumSize: const Size(double.infinity, 50),
              ),
              child: Text(isEditing ? 'Save Changes' : 'Add Connection'),
            ),
          ],
        ),
      ),
    );
  }

  void _saveConnection() async {
    if (_formKey.currentState!.validate()) {
      final connectionProvider = Provider.of<ConnectionProvider>(
        context,
        listen: false,
      );

      final connection = ConnectionModel(
        id: widget.connection?.id,
        name: _nameController.text.trim(),
        host: _hostController.text.trim(),
        port: int.parse(_portController.text),
        username: _usernameController.text.trim(),
        password: _passwordController.text.isEmpty
            ? null
            : _passwordController.text,
        protocol: _selectedProtocol,
        sshKeyPath: _sshKeyController.text.isEmpty
            ? null
            : _sshKeyController.text,
        remoteDirectory: _remoteDirController.text.trim().isEmpty
            ? '/'
            : _remoteDirController.text.trim(),
        createdAt: widget.connection?.createdAt ?? DateTime.now(),
        isFavorite: widget.connection?.isFavorite ?? false,
      );

      final success = widget.connection != null
          ? await connectionProvider.updateConnection(connection)
          : await connectionProvider.addConnection(connection);

      if (mounted) {
        if (success) {
          Navigator.pop(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                widget.connection != null
                    ? 'Connection updated successfully'
                    : 'Connection added successfully',
              ),
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Failed to save connection'),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    }
  }
}
