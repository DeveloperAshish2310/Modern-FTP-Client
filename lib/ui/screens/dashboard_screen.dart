import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/connection_provider.dart';
import '../../models/connection_model.dart';
import '../../core/utils/page_transitions.dart';
import '../widgets/shimmer_loading.dart';
import '../tour/app_tour.dart';
import 'add_connection_screen.dart';
import 'file_browser_screen.dart';
import 'server_overview_screen.dart';
import 'transfer_manager_screen.dart';
import 'settings_screen.dart';

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  String _searchQuery = '';

  // Guided tour targets
  final GlobalKey _transfersKey = GlobalKey();
  final GlobalKey _settingsKey = GlobalKey();
  final GlobalKey _searchKey = GlobalKey();
  final GlobalKey _fabKey = GlobalKey();
  final GlobalKey _firstCardKey = GlobalKey();
  final GlobalKey _emptyStateKey = GlobalKey();

  /// True while the tour is checking prefs or on screen (prevents doubles)
  bool _tourBusy = false;

  /// Set once connections have loaded and the first check was scheduled
  bool _initialTourCheckScheduled = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('FTP Client'),
        actions: [
          IconButton(
            key: _transfersKey,
            icon: const Icon(Icons.swap_vert),
            tooltip: 'Transfers',
            onPressed: () => Navigator.push(
              context,
              SlidePageRoute(page: const TransferManagerScreen()),
            ),
          ),
          IconButton(
            key: _settingsKey,
            icon: const Icon(Icons.settings),
            tooltip: 'Settings',
            // Settings can reset the tour flag ("Replay app tour"), so
            // re-check it once the user comes back.
            onPressed: () => Navigator.push(
              context,
              FadeScalePageRoute(page: const SettingsScreen()),
            ).then((_) => _maybeShowTour()),
          ),
        ],
      ),
      body: Consumer<ConnectionProvider>(
        builder: (context, connectionProvider, _) {
          if (connectionProvider.isLoading) {
            return ListView(
              children: List.generate(5, (_) => const ConnectionCardSkeleton()),
            );
          }

          if (!_initialTourCheckScheduled) {
            _initialTourCheckScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _maybeShowTour(),
            );
          }

          final favorites = connectionProvider.favorites;
          final nonFavorites = connectionProvider.nonFavorites;
          final filteredFavorites = _filterConnections(favorites);
          final filteredNonFavorites = _filterConnections(nonFavorites);

          return Column(
            children: [
              // Search bar
              Padding(
                padding: const EdgeInsets.all(16),
                child: TextField(
                  key: _searchKey,
                  decoration: InputDecoration(
                    hintText: 'Search connections...',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchQuery.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              setState(() => _searchQuery = '');
                            },
                          )
                        : null,
                  ),
                  onChanged: (value) {
                    setState(() => _searchQuery = value);
                  },
                ),
              ),

              // Connection lists
              Expanded(
                child: filteredFavorites.isEmpty && filteredNonFavorites.isEmpty
                    ? Center(
                        child: Column(
                          key: _emptyStateKey,
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.cloud_off,
                              size: 80,
                              color: Colors.grey[600],
                            ),
                            const SizedBox(height: 16),
                            Text(
                              _searchQuery.isEmpty
                                  ? 'No connections yet'
                                  : 'No matching connections',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _searchQuery.isEmpty
                                  ? 'Tap the + button to add a connection'
                                  : 'Try a different search query',
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                          ],
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        children: [
                          if (filteredFavorites.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                'FAVORITES',
                                style: Theme.of(context).textTheme.titleSmall
                                    ?.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.primary,
                                    ),
                              ),
                            ),
                            ...filteredFavorites.map(
                              (conn) => _buildConnectionCard(
                                context,
                                conn,
                                key: conn == filteredFavorites.first
                                    ? _firstCardKey
                                    : null,
                              ),
                            ),
                            const SizedBox(height: 24),
                          ],
                          if (filteredNonFavorites.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                'ALL CONNECTIONS',
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                            ),
                            ...filteredNonFavorites.map(
                              (conn) => _buildConnectionCard(
                                context,
                                conn,
                                key: filteredFavorites.isEmpty &&
                                        conn == filteredNonFavorites.first
                                    ? _firstCardKey
                                    : null,
                              ),
                            ),
                          ],
                        ],
                      ),
              ),
            ],
          );
        },
      ),
      floatingActionButton: FloatingActionButton(
        key: _fabKey,
        tooltip: 'Add connection',
        onPressed: () {
          Navigator.push(
            context,
            SlidePageRoute(page: const AddConnectionScreen()),
          );
        },
        child: const Icon(Icons.add),
      ),
    );
  }

  /// Shows the guided tour if it was never finished/skipped (or was reset
  /// from Settings). Safe to call repeatedly: it only runs when connections
  /// are loaded, the Dashboard is the visible route and no tour is active.
  Future<void> _maybeShowTour({int attempt = 0}) async {
    if (_tourBusy || !mounted) return;
    _tourBusy = true;
    var shown = false;
    try {
      if (await AppTour.isDone()) return;
      if (!mounted) return;

      final provider = Provider.of<ConnectionProvider>(context, listen: false);
      final route = ModalRoute.of(context);
      if (provider.isLoading || (route != null && !route.isCurrent)) {
        // Something else is on top (dialog, lock, still loading): retry a
        // few times, then give up until the next trigger.
        if (attempt < 5) {
          Future.delayed(
            const Duration(seconds: 1),
            () => _maybeShowTour(attempt: attempt + 1),
          );
        }
        return;
      }

      // Let route transitions / layout settle before measuring targets.
      await Future.delayed(const Duration(milliseconds: 400));
      if (!mounted) return;

      final tour = showAppTour(
        context: context,
        steps: _tourSteps(),
        onClosed: () {
          _tourBusy = false;
          AppTour.markDone();
        },
      );
      shown = tour != null;
    } finally {
      if (!shown) _tourBusy = false;
    }
  }

  List<AppTourStep> _tourSteps() {
    final hasCards = _firstCardKey.currentContext != null;
    return [
      const AppTourStep(
        title: 'Welcome to FTP Client',
        text:
            'Manage your FTP, FTPS and SFTP servers right from your phone. '
            'Here is a quick tour of the main features.',
        icon: Icons.waving_hand_outlined,
      ),
      if (hasCards)
        AppTourStep(
          key: _firstCardKey,
          title: 'Your connections',
          text:
              'Tap a connection to open it. Use the star to pin it to '
              'Favorites, and the menu (⋮) to edit or delete it.',
          icon: Icons.dns_outlined,
        )
      else
        AppTourStep(
          key: _emptyStateKey,
          title: 'Your servers live here',
          text:
              'Saved connections appear in this list. Tap one to connect, '
              'star it to keep it in Favorites.',
          icon: Icons.dns_outlined,
        ),
      AppTourStep(
        key: _fabKey,
        title: 'Add a server',
        text:
            'Tap + to add an FTP, FTPS or SFTP server. Passwords and SSH '
            'keys are supported, and you can test the connection first.',
        icon: Icons.add_circle_outline,
        align: ContentAlign.top,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _searchKey,
        title: 'Find servers fast',
        text: 'Search your connections by name, host or username.',
        icon: Icons.search,
      ),
      AppTourStep(
        key: _transfersKey,
        title: 'Transfer manager',
        text:
            'Follow uploads and downloads with live progress and cancel '
            'them anytime. Interrupted downloads resume automatically.',
        icon: Icons.swap_vert,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _settingsKey,
        title: 'Settings',
        text:
            'Dark mode, accent colors, app lock, default ports and '
            'timeouts, plus encrypted backup to export and import your '
            'connections.',
        icon: Icons.settings_outlined,
        shape: ShapeLightFocus.Circle,
      ),
      const AppTourStep(
        title: 'Inside a connection',
        text:
            'In the file browser, long-press a file to download, edit, '
            'rename, delete or extract a zip. SFTP servers also open a server dashboard '
            'with live CPU/RAM/storage, an SSH terminal, Docker, processes, '
            'services and one-tap command triggers.',
        icon: Icons.tips_and_updates_outlined,
      ),
    ];
  }

  List<ConnectionModel> _filterConnections(List<ConnectionModel> connections) {
    if (_searchQuery.isEmpty) return connections;

    final query = _searchQuery.toLowerCase();
    return connections.where((conn) {
      return conn.name.toLowerCase().contains(query) ||
          conn.host.toLowerCase().contains(query) ||
          conn.username.toLowerCase().contains(query);
    }).toList();
  }

  Widget _buildConnectionCard(
    BuildContext context,
    ConnectionModel connection, {
    Key? key,
  }) {
    final connectionProvider = Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    return Card(
      key: key,
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        onTap: () => _handleConnect(context, connection),
        leading: CircleAvatar(
          backgroundColor: Theme.of(context).colorScheme.primary,
          child: Icon(
            _getProtocolIcon(connection.protocol),
            color: Colors.white,
          ),
        ),
        title: Text(
          connection.name,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${connection.protocol.displayName}://${connection.host}:${connection.port}',
            ),
            if (connection.lastUsed != null)
              Text(
                'Last used: ${_formatLastUsed(connection.lastUsed!)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
        ),
        isThreeLine: connection.lastUsed != null,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Favorite toggle
            IconButton(
              icon: Icon(
                connection.isFavorite ? Icons.star : Icons.star_border,
                color: connection.isFavorite
                    ? Colors.amber
                    : Theme.of(context).iconTheme.color,
              ),
              onPressed: () {
                connectionProvider.toggleFavorite(connection);
              },
            ),
            // More options
            PopupMenuButton(
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: 'connect',
                  child: Row(
                    children: [
                      Icon(Icons.link),
                      SizedBox(width: 8),
                      Text('Connect'),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'edit',
                  child: Row(
                    children: [
                      Icon(Icons.edit),
                      SizedBox(width: 8),
                      Text('Edit'),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Icons.delete, color: Colors.red),
                      SizedBox(width: 8),
                      Text('Delete', style: TextStyle(color: Colors.red)),
                    ],
                  ),
                ),
              ],
              onSelected: (value) {
                switch (value) {
                  case 'connect':
                    _handleConnect(context, connection);
                    break;
                  case 'edit':
                    _handleEdit(context, connection);
                    break;
                  case 'delete':
                    _handleDelete(context, connection);
                    break;
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  IconData _getProtocolIcon(ConnectionProtocol protocol) {
    switch (protocol) {
      case ConnectionProtocol.ftp:
        return Icons.folder_shared;
      case ConnectionProtocol.ftps:
        return Icons.folder_shared_outlined;
      case ConnectionProtocol.sftp:
        return Icons.vpn_key;
    }
  }

  String _formatLastUsed(DateTime lastUsed) {
    final now = DateTime.now();
    final difference = now.difference(lastUsed);

    if (difference.inDays > 365) {
      return '${(difference.inDays / 365).floor()} year${difference.inDays >= 730 ? 's' : ''} ago';
    } else if (difference.inDays > 30) {
      return '${(difference.inDays / 30).floor()} month${difference.inDays >= 60 ? 's' : ''} ago';
    } else if (difference.inDays > 0) {
      return '${difference.inDays} day${difference.inDays > 1 ? 's' : ''} ago';
    } else if (difference.inHours > 0) {
      return '${difference.inHours} hour${difference.inHours > 1 ? 's' : ''} ago';
    } else if (difference.inMinutes > 0) {
      return '${difference.inMinutes} minute${difference.inMinutes > 1 ? 's' : ''} ago';
    } else {
      return 'Just now';
    }
  }

  /// SFTP servers open the server screen (stats, files, terminal,
  /// triggers); plain FTP goes straight to the file browser
  void _handleConnect(BuildContext context, ConnectionModel connection) {
    Navigator.push(
      context,
      SlidePageRoute(
        page: connection.protocol == ConnectionProtocol.sftp
            ? ServerOverviewScreen(connection: connection)
            : FileBrowserScreen(connection: connection),
      ),
    );
  }

  void _handleEdit(BuildContext context, ConnectionModel connection) {
    Navigator.push(
      context,
      SlidePageRoute(page: AddConnectionScreen(connection: connection)),
    );
  }

  void _handleDelete(BuildContext context, ConnectionModel connection) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Connection'),
        content: Text('Are you sure you want to delete "${connection.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Provider.of<ConnectionProvider>(
                context,
                listen: false,
              ).deleteConnection(connection.id!);
              Navigator.pop(context);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }
}
