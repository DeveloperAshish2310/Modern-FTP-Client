import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import '../../models/connection_model.dart';
import '../../models/file_item_model.dart';
import '../../models/transfer_model.dart';
import '../../providers/connection_provider.dart';
import '../../services/archive_extractor.dart';
import '../../services/connection_manager.dart';
import '../../services/transfer_service.dart';
import '../../core/database/database_helper.dart';
import '../../core/utils/permission_helper.dart';
import '../../core/utils/page_transitions.dart';
import 'transfer_manager_screen.dart';
import 'text_editor_screen.dart';
import '../tour/app_tour.dart';

/// Clipboard action for copy/move operations
enum _ClipboardAction { copy, move }

enum _SortMode {
  nameAsc,
  nameDesc,
  sizeAsc,
  sizeDesc,
  dateAsc,
  dateDesc,
  typeAsc,
}

class _ClipboardData {
  final List<FileItemModel> files;
  final _ClipboardAction action;
  final String sourcePath;

  _ClipboardData({
    required this.files,
    required this.action,
    required this.sourcePath,
  });
}

class FileBrowserScreen extends StatefulWidget {
  final ConnectionModel connection;

  const FileBrowserScreen({super.key, required this.connection});

  @override
  State<FileBrowserScreen> createState() => _FileBrowserScreenState();
}

class _FileBrowserScreenState extends State<FileBrowserScreen> {
  final ConnectionManager _connectionManager = ConnectionManager();
  List<FileItemModel> _files = [];
  List<String> _pathHistory = ['/'];
  bool _isConnecting = true;
  bool _isLoading = false;
  String? _errorMessage;
  String _currentPath = '/';

  // Directory cache for instant back navigation
  final Map<String, List<FileItemModel>> _dirCache = {};

  void _invalidateCache([String? path]) {
    if (path != null) {
      _dirCache.remove(path);
    } else {
      _dirCache.remove(_currentPath);
    }
  }

  final DatabaseHelper _dbHelper = DatabaseHelper();

  void _recordTransfer({
    required String fileName,
    required String localPath,
    required String remotePath,
    required int fileSize,
    required TransferType type,
    required TransferStatus status,
    String? errorMessage,
  }) {
    final transfer = TransferModel(
      connectionId: widget.connection.id ?? 0,
      fileName: fileName,
      localPath: localPath,
      remotePath: remotePath,
      fileSize: fileSize,
      type: type,
      status: status,
      startedAt: DateTime.now(),
      completedAt: status == TransferStatus.completed ? DateTime.now() : null,
      errorMessage: errorMessage,
    );
    _dbHelper.insertTransfer(transfer.toMap());
  }

  // Sort
  _SortMode _sortMode = _SortMode.nameAsc;

  // Multi-select
  bool _isSelectionMode = false;
  final Set<String> _selectedPaths = {};

  // Clipboard for copy/move
  _ClipboardData? _clipboard;

  // Transfer progress
  bool _isTransferring = false;
  String _transferStatus = '';
  bool _cancelRequested = false;
  int _fileDone = 0;
  int _fileTotal = 0;
  int _transferredBytes = 0;
  int _totalBytes = 0;
  DateTime? _transferStartTime;

  // Search
  String _searchQuery = '';

  // ---- First-time guided tour ----
  final GlobalKey _tourBackKey = GlobalKey();
  final GlobalKey _tourSearchKey = GlobalKey();
  final GlobalKey _tourRefreshKey = GlobalKey();
  final GlobalKey _tourTransfersKey = GlobalKey();
  final GlobalKey _tourMenuKey = GlobalKey();
  final GlobalKey _tourBreadcrumbKey = GlobalKey();
  final GlobalKey _tourFirstRowKey = GlobalKey();
  final GlobalKey _tourFirstRowMenuKey = GlobalKey();
  final GlobalKey _tourFabKey = GlobalKey();
  bool _tourScheduled = false;

  // Hidden (dot) files, persisted across sessions
  static const _showHiddenKey = 'show_hidden_files';
  bool _showHidden = true;

  List<FileItemModel> get _visibleFiles => _showHidden
      ? _files
      : _files.where((f) => !f.name.startsWith('.')).toList();

  Future<void> _loadHiddenPref() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getBool(_showHiddenKey);
    if (value != null && mounted) setState(() => _showHidden = value);
  }

  Future<void> _toggleHidden() async {
    setState(() => _showHidden = !_showHidden);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_showHiddenKey, _showHidden);
  }
  final TextEditingController _searchController = TextEditingController();
  bool _isSearching = false;

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024)
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  @override
  void initState() {
    super.initState();
    _loadHiddenPref();
    _connect();
    _lifecycle = AppLifecycleListener(
      onHide: () => _backgroundedAt = DateTime.now(),
      onShow: _onReturnFromBackground,
    );
  }

  // When the app comes back after a while, the server has often dropped the
  // connection. Refresh the folder right away so ConnectionManager's health
  // check reconnects now, instead of on the user's next tap.
  AppLifecycleListener? _lifecycle;
  DateTime? _backgroundedAt;

  void _onReturnFromBackground() {
    final since = _backgroundedAt;
    _backgroundedAt = null;
    if (since == null || !mounted) return;
    if (DateTime.now().difference(since) < const Duration(seconds: 10)) return;
    if (_isConnecting || _isLoading || _errorMessage != null) return;
    _invalidateCache(_currentPath);
    _loadDirectory(_currentPath);
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _connectionManager.disconnect();
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _isConnecting = true;
      _errorMessage = null;
    });

    try {
      final success = await _connectionManager
          .connect(widget.connection)
          .timeout(
            const Duration(seconds: 15),
            onTimeout: () {
              throw Exception('Connection timed out after 15 seconds');
            },
          );

      if (!mounted) return;

      if (success) {
        Provider.of<ConnectionProvider>(
          context,
          listen: false,
        ).updateLastUsed(widget.connection.id!);

        // Try remote directory first, fallback to /
        final initialDir = widget.connection.remoteDirectory;
        if (initialDir != '/') {
          // _loadDirectory reports failures via _errorMessage, not throws
          await _loadDirectory(initialDir);
          if (!mounted) return;
          if (_errorMessage == null) {
            // Seed history with the ancestors so Back walks up to / first
            setState(() => _pathHistory = _ancestorPaths(initialDir));
            return;
          }
          // Path invalid, fallback
        }
        await _loadDirectory('/');
      } else {
        setState(() {
          _isConnecting = false;
          _errorMessage =
              'Failed to connect to ${widget.connection.host}.\nCheck credentials and server settings.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isConnecting = false;
        _errorMessage =
            'Connection error: ${e.toString().replaceAll('Exception: ', '')}';
      });
    }
  }

  Future<void> _loadDirectory(String path, {bool useCache = false}) async {
    // Use cached listing for instant back navigation
    if (useCache && _dirCache.containsKey(path)) {
      setState(() {
        _files = _dirCache[path]!;
        _currentPath = path;
        _isConnecting = false;
        _isLoading = false;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final files = await _connectionManager.listDirectory(path);
      if (!mounted) return;

      _sortFiles(files);
      _dirCache[path] = files;

      setState(() {
        _files = files;
        _currentPath = path;
        _isConnecting = false;
        _isLoading = false;
      });
      _scheduleTour();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _isConnecting = false;
        _errorMessage =
            'Failed to list directory: ${e.toString().replaceAll('Exception: ', '')}';
      });
    }
  }

  // ===================== GUIDED TOUR =====================

  /// Shows the file browser tour once, after the first folder listing
  /// has loaded (never while connecting, loading or showing an error).
  void _scheduleTour() {
    if (_tourScheduled) return;
    _tourScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _showTour());
  }

  void _showTour({bool force = false}) {
    if (!mounted) return;
    if (_isConnecting ||
        _isLoading ||
        _errorMessage != null ||
        _isTransferring ||
        _isSelectionMode) {
      return;
    }
    ScreenTour.maybeShow(
      context: context,
      screenId: 'file_browser',
      stepsBuilder: _tourSteps,
      force: force,
    );
  }

  List<AppTourStep> _tourSteps() {
    final hasRow = _tourFirstRowKey.currentContext != null;
    return [
      const AppTourStep(
        title: 'Your server files',
        text:
            'You are connected! This screen shows the files and folders on '
            'your server. Let me show you how it works.',
        icon: Icons.dns,
      ),
      AppTourStep(
        key: _tourBackKey,
        title: 'Go back',
        text:
            'Go back to the previous folder. In the first folder, this '
            'closes the connection and returns to your server list. '
            'The phone back button works the same way.',
        icon: Icons.arrow_back,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _tourSearchKey,
        title: 'Search',
        text: 'Find a file or folder in this folder by typing its name.',
        icon: Icons.search,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _tourRefreshKey,
        title: 'Refresh',
        text:
            'Load the folder again to see the newest files. You can also '
            'pull the list down to refresh.',
        icon: Icons.refresh,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _tourTransfersKey,
        title: 'Transfers',
        text:
            'See your downloads and their progress. Downloads keep going '
            'even when you leave this screen.',
        icon: Icons.swap_vert,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _tourMenuKey,
        title: 'More options',
        text:
            'Create a New Folder or New File, Select many items, Sort the '
            'list (name, size, date, type), Show or hide hidden files '
            '(names starting with a dot), and Disconnect from the server.',
        icon: Icons.more_vert,
        shape: ShapeLightFocus.Circle,
      ),
      AppTourStep(
        key: _tourBreadcrumbKey,
        title: 'Where you are',
        text:
            'This bar shows the current folder path. Tap the home icon or '
            'any folder name to jump straight to it.',
        icon: Icons.route,
      ),
      if (hasRow) ...[
        AppTourStep(
          key: _tourFirstRowKey,
          title: 'Open folders and files',
          text:
              'Tap a folder to open it. Tap a text file to open it in the '
              'editor. Tap any other file to see its details.',
          icon: Icons.folder_open,
        ),
        AppTourStep(
          key: _tourFirstRowMenuKey,
          title: 'File actions',
          text:
              'Tap ⋮ (or long-press a row) for all actions: Download to '
              'your phone, Edit in Editor for text files, Extract here for '
              '.zip files, Copy, Move, Rename, Details and Delete.',
          icon: Icons.touch_app,
          shape: ShapeLightFocus.Circle,
        ),
        AppTourStep(
          key: _tourFirstRowKey,
          title: 'Select many files',
          text:
              'Choose "Select" in the actions (or "Select Items" in the top '
              'menu) to tick many files. Then you can Download, Copy, Move '
              'or Delete them all together.',
          icon: Icons.checklist,
        ),
      ] else
        const AppTourStep(
          title: 'Working with files',
          text:
              'This folder is empty. When it has files: tap a folder to '
              'open it, and tap ⋮ or long-press a file to Download, Edit, '
              'Extract a .zip, Copy, Move, Rename or Delete it.',
          icon: Icons.touch_app,
        ),
      const AppTourStep(
        title: 'Copy & move, then paste',
        text:
            'After you Copy or Move something, open the folder where you '
            'want it and tap "PASTE HERE" in the bar at the top (or Paste '
            'in the ⋮ menu).',
        icon: Icons.content_paste,
      ),
      AppTourStep(
        key: _tourFabKey,
        title: 'Upload from your phone',
        text:
            'Tap here to pick files from your phone and upload them into '
            'this folder.',
        icon: Icons.upload_file,
        align: ContentAlign.top,
        shape: ShapeLightFocus.Circle,
      ),
      const AppTourStep(
        title: "You're ready!",
        text:
            'That\'s it. Tap the ? icon at the top any time to see this '
            'guide again.',
        icon: Icons.check_circle_outline,
      ),
    ];
  }

  void _navigateTo(String path) {
    _pathHistory.add(path);
    _loadDirectory(path);
  }

  /// '/home/user' -> ['/', '/home', '/home/user']
  List<String> _ancestorPaths(String path) {
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    return [
      '/',
      for (int i = 0; i < parts.length; i++)
        '/${parts.sublist(0, i + 1).join('/')}',
    ];
  }

  void _navigateUp() {
    if (_pathHistory.length > 1) {
      _pathHistory.removeLast();
      _loadDirectory(_pathHistory.last, useCache: true);
    }
  }

  void _sortFiles(List<FileItemModel> files) {
    files.sort((a, b) {
      // Directories always first
      if (a.isDirectory && !b.isDirectory) return -1;
      if (!a.isDirectory && b.isDirectory) return 1;

      switch (_sortMode) {
        case _SortMode.nameAsc:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _SortMode.nameDesc:
          return b.name.toLowerCase().compareTo(a.name.toLowerCase());
        case _SortMode.sizeAsc:
          return a.size.compareTo(b.size);
        case _SortMode.sizeDesc:
          return b.size.compareTo(a.size);
        case _SortMode.dateAsc:
          return (a.modifiedDate ?? DateTime(2000)).compareTo(
            b.modifiedDate ?? DateTime(2000),
          );
        case _SortMode.dateDesc:
          return (b.modifiedDate ?? DateTime(2000)).compareTo(
            a.modifiedDate ?? DateTime(2000),
          );
        case _SortMode.typeAsc:
          final extA = a.name.contains('.') ? a.name.split('.').last : '';
          final extB = b.name.contains('.') ? b.name.split('.').last : '';
          return extA.compareTo(extB);
      }
    });
  }

  void _showSortDialog() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Sort by',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ),
            _sortTile(ctx, 'Name (A → Z)', _SortMode.nameAsc),
            _sortTile(ctx, 'Name (Z → A)', _SortMode.nameDesc),
            _sortTile(ctx, 'Size (Smallest)', _SortMode.sizeAsc),
            _sortTile(ctx, 'Size (Largest)', _SortMode.sizeDesc),
            _sortTile(ctx, 'Date (Oldest)', _SortMode.dateAsc),
            _sortTile(ctx, 'Date (Newest)', _SortMode.dateDesc),
            _sortTile(ctx, 'Type', _SortMode.typeAsc),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _sortTile(BuildContext ctx, String label, _SortMode mode) {
    return ListTile(
      title: Text(label),
      trailing: _sortMode == mode
          ? Icon(Icons.check, color: Theme.of(context).colorScheme.primary)
          : null,
      onTap: () {
        Navigator.pop(ctx);
        setState(() {
          _sortMode = mode;
          _sortFiles(_files);
        });
      },
    );
  }

  // --- Selection ---
  void _toggleSelection(FileItemModel file) {
    setState(() {
      if (_selectedPaths.contains(file.path)) {
        _selectedPaths.remove(file.path);
        if (_selectedPaths.isEmpty) _isSelectionMode = false;
      } else {
        _selectedPaths.add(file.path);
      }
    });
  }

  void _enterSelectionMode(FileItemModel file) {
    setState(() {
      _isSelectionMode = true;
      _selectedPaths.add(file.path);
    });
  }

  void _exitSelectionMode() {
    setState(() {
      _isSelectionMode = false;
      _selectedPaths.clear();
    });
  }

  void _selectAll() {
    setState(() {
      _selectedPaths.addAll(_visibleFiles.map((f) => f.path));
    });
  }

  List<FileItemModel> get _selectedFiles =>
      _files.where((f) => _selectedPaths.contains(f.path)).toList();

  // --- Storage permission helper ---
  /// Only Android 10 and older need a permission to save into Download/
  Future<bool> _ensureStoragePermission() =>
      PermissionHelper.requestStoragePermission(context);

  // --- Overwrite prompt ---
  Future<bool> _askOverwrite(String fileName) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('File Exists'),
        content: Text('"$fileName" already exists. Overwrite?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Skip'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Overwrite'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  void _cancelTransfer() {
    setState(() {
      _cancelRequested = true;
      _transferStatus = 'Cancelling...';
    });
  }

  /// Get the download directory in public Downloads
  Future<Directory> _getDownloadDir() async {
    final dir = Directory('/storage/emulated/0/Download/FTPClient');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  // --- Upload ---
  Future<void> _uploadFiles() async {
    try {
      final result = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (result == null || result.files.isEmpty) return;

      // Calculate total bytes
      int totalSize = 0;
      for (final f in result.files) {
        if (f.path != null) totalSize += f.size;
      }

      setState(() {
        _isTransferring = true;
        _cancelRequested = false;
        _fileDone = 0;
        _fileTotal = result.files.length;
        _transferredBytes = 0;
        _totalBytes = totalSize;
        _transferStartTime = DateTime.now();
        _transferStatus = 'Uploading...';
      });

      int uploaded = 0;
      int failed = 0;
      int skipped = 0;
      String? lastError;

      for (final file in result.files) {
        if (_cancelRequested) break;
        if (file.path == null) continue;

        setState(() {
          _fileDone = uploaded + skipped + failed;
          _transferStatus = 'Uploading: ${file.name}';
        });

        final remotePath = '$_currentPath/${file.name}';
        try {
          // Quick exists check with timeout — don't block upload
          bool fileExists = false;
          try {
            fileExists = await _connectionManager
                .exists(remotePath)
                .timeout(const Duration(seconds: 2), onTimeout: () => false);
          } catch (_) {
            // If exists check fails, just try uploading
          }

          if (fileExists) {
            if (!mounted) return;
            final overwrite = await _askOverwrite(file.name);
            if (!overwrite) {
              skipped++;
              continue;
            }
            // Delete existing file on server before overwriting
            try {
              await _connectionManager.deleteFile(remotePath);
            } catch (e) {
              debugPrint('Could not delete existing file: $e');
              // Try uploading anyway
            }
          }

          final baseBytes = _transferredBytes;
          DateTime lastUi = DateTime.now();
          await _connectionManager.uploadFile(
            localPath: file.path!,
            remotePath: remotePath,
            isCancelled: () => _cancelRequested,
            onProgress: (sent, total) {
              final now = DateTime.now();
              if (!mounted || now.difference(lastUi).inMilliseconds < 250) {
                return;
              }
              lastUi = now;
              setState(() => _transferredBytes = baseBytes + sent);
            },
          );
          uploaded++;
          _transferredBytes = baseBytes + File(file.path!).lengthSync();
          setState(() => _fileDone = uploaded + skipped + failed);
        } catch (e) {
          if (_cancelRequested) {
            // Remove the partially uploaded file
            try {
              await _connectionManager.deleteFile(remotePath);
            } catch (_) {}
            break;
          }
          failed++;
          lastError = e.toString().replaceAll('Exception: ', '');
          debugPrint('Upload failed for ${file.name}: $e');
        }
      }

      if (!mounted) return;
      setState(() => _isTransferring = false);

      final parts = <String>[];
      if (uploaded > 0) parts.add('$uploaded uploaded');
      if (skipped > 0) parts.add('$skipped skipped');
      if (failed > 0) parts.add('$failed failed');
      if (_cancelRequested) parts.add('cancelled');

      String message = parts.join(', ');
      if (failed > 0 && lastError != null) {
        message += '\nError: $lastError';
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 4)),
      );

      // Record uploads to DB
      for (final f in result.files) {
        if (f.path != null) {
          final localFile = File(f.path!);
          final size = await localFile.exists() ? await localFile.length() : 0;
          _recordTransfer(
            fileName: f.name,
            localPath: f.path!,
            remotePath: '$_currentPath/${f.name}',
            fileSize: size,
            type: TransferType.upload,
            status: TransferStatus.completed,
          );
        }
      }

      _invalidateCache();
      _loadDirectory(_currentPath);
    } catch (e) {
      if (!mounted) return;
      setState(() => _isTransferring = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Upload error: ${e.toString().replaceAll("Exception: ", "")}',
          ),
        ),
      );
    }
  }

  // --- Open in Text Editor ---
  void _openInEditor(FileItemModel file) {
    Navigator.push(
      context,
      SlidePageRoute(
        page: TextEditorScreen(
          remotePath: file.path,
          fileName: file.name,
          connectionManager: _connectionManager,
        ),
      ),
    );
  }

  // --- Download ---
  Future<void> _downloadFile(FileItemModel file) async {
    if (file.isDirectory) return;

    if (!await _ensureStoragePermission()) return;

    try {
      final downloadDir = await _getDownloadDir();
      var localPath = '${downloadDir.path}/${file.name}';

      // Check if local file already exists
      final localFile = File(localPath);
      if (await localFile.exists()) {
        if (!mounted) return;
        final overwrite = await _askOverwrite(file.name);
        if (!overwrite) return;
      }
      // A file we don't own can't be overwritten: save beside it instead
      localPath = await PermissionHelper.writablePath(localPath);

      // Start background download via TransferService
      final transferService = TransferService();
      await transferService.startDownload(
        connection: widget.connection,
        remotePath: file.path,
        localPath: localPath,
        fileName: localPath.split('/').last,
        fileSize: file.size,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Downloading: ${file.name}'),
          duration: const Duration(seconds: 2),
          action: SnackBarAction(
            label: 'VIEW',
            onPressed: () => Navigator.push(
              context,
              SlidePageRoute(page: const TransferManagerScreen()),
            ),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Download error: ${e.toString().replaceAll("Exception: ", "")}',
          ),
        ),
      );
    }
  }

  Future<void> _downloadSelected() async {
    final files = _selectedFiles.where((f) => !f.isDirectory).toList();
    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No files selected (folders are skipped)'),
        ),
      );
      return;
    }

    if (!await _ensureStoragePermission()) return;

    final downloadDir = await _getDownloadDir();
    final transferService = TransferService();
    int queued = 0;
    int skipped = 0;

    for (final file in files) {
      var localPath = '${downloadDir.path}/${file.name}';

      // Check if local file already exists
      final localFile = File(localPath);
      if (await localFile.exists()) {
        if (!mounted) return;
        final overwrite = await _askOverwrite(file.name);
        if (!overwrite) {
          skipped++;
          continue;
        }
      }
      localPath = await PermissionHelper.writablePath(localPath);

      await transferService.startDownload(
        connection: widget.connection,
        remotePath: file.path,
        localPath: localPath,
        fileName: localPath.split('/').last,
        fileSize: file.size,
      );
      queued++;
    }

    if (!mounted) return;
    _exitSelectionMode();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Queued $queued download(s)${skipped > 0 ? ', $skipped skipped' : ''}',
        ),
        duration: const Duration(seconds: 3),
        action: SnackBarAction(
          label: 'VIEW',
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const TransferManagerScreen()),
          ),
        ),
      ),
    );
  }

  /// Delete one file or a whole folder (with its contents).
  /// Returns null on success, or a short readable reason on failure.
  Future<String?> _deleteItem(FileItemModel file) async {
    try {
      if (file.isDirectory) {
        await _connectionManager.deleteDirectoryRecursive(
          file.path,
          onDeleted: (n) {
            if (mounted) {
              setState(() => _transferStatus = 'Deleting... ($n removed)');
            }
          },
        );
        return null;
      }
      if (await _connectionManager.deleteFile(file.path)) return null;
      return _connectionManager.deleteErrorReason();
    } catch (e) {
      return e.toString().replaceAll('Exception: ', '');
    }
  }

  // --- Delete Selected ---
  Future<void> _deleteSelected() async {
    final files = _selectedFiles;
    if (files.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Selected'),
        content: Text(
          files.any((f) => f.isDirectory)
              ? 'Delete ${files.length} item(s)?\n\nFolders are deleted '
                    'together with everything inside them. This cannot be '
                    'undone.'
              : 'Delete ${files.length} item(s)?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    setState(() {
      _isTransferring = true;
      _transferStatus = 'Deleting...';
    });

    int deleted = 0;
    int failed = 0;
    String? firstError;

    for (final file in files) {
      final error = await _deleteItem(file);
      if (error == null) {
        deleted++;
      } else {
        failed++;
        firstError ??= '${file.name}: $error';
      }
    }

    if (!mounted) return;
    setState(() => _isTransferring = false);
    _exitSelectionMode();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: failed > 0 ? Colors.red.shade700 : null,
        duration: Duration(seconds: failed > 0 ? 6 : 3),
        content: Text(
          'Deleted $deleted item(s)'
          '${failed > 0 ? ', $failed failed\n$firstError' : ''}',
        ),
      ),
    );
    _invalidateCache();
    _loadDirectory(_currentPath);
  }

  // --- Copy / Move ---
  void _copySelected() {
    final files = _selectedFiles;
    if (files.isEmpty) return;

    setState(() {
      _clipboard = _ClipboardData(
        files: List.from(files),
        action: _ClipboardAction.copy,
        sourcePath: _currentPath,
      );
    });
    _exitSelectionMode();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${files.length} item(s) copied. Navigate to destination and paste.',
        ),
      ),
    );
  }

  void _moveSelected() {
    final files = _selectedFiles;
    if (files.isEmpty) return;

    setState(() {
      _clipboard = _ClipboardData(
        files: List.from(files),
        action: _ClipboardAction.move,
        sourcePath: _currentPath,
      );
    });
    _exitSelectionMode();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${files.length} item(s) cut. Navigate to destination and paste.',
        ),
      ),
    );
  }

  Future<void> _paste() async {
    if (_clipboard == null) return;

    final actionName = _clipboard!.action == _ClipboardAction.move
        ? 'Moved'
        : 'Copied';

    setState(() {
      _isTransferring = true;
      _cancelRequested = false;
      _transferStatus = 'Pasting...';
    });

    int succeeded = 0;
    int failed = 0;
    int skipped = 0;

    for (final file in _clipboard!.files) {
      if (_cancelRequested) break;
      final newPath = '$_currentPath/${file.name}';

      try {
        // Check if file already exists at destination
        bool fileExists = false;
        try {
          fileExists = await _connectionManager.exists(newPath);
        } catch (_) {}

        if (fileExists) {
          if (!mounted) return;
          final overwrite = await _askOverwrite(file.name);
          if (!overwrite) {
            skipped++;
            continue;
          }
          // Delete existing file at destination
          try {
            await _connectionManager.deleteFile(newPath);
          } catch (_) {}
        }

        if (_clipboard!.action == _ClipboardAction.move) {
          final result = await _connectionManager.rename(file.path, newPath);
          result ? succeeded++ : failed++;
        } else {
          if (file.isDirectory) {
            failed++;
            continue;
          }

          setState(() => _transferStatus = 'Copying: ${file.name}');

          // Fast path: copy on the server itself (SFTP via `cp`)
          if (await _connectionManager.copyFileOnServer(file.path, newPath)) {
            succeeded++;
            continue;
          }

          // Fallback: download temp, upload to new location
          final tempDir = await getTemporaryDirectory();
          final tempFile = File('${tempDir.path}/${file.name}');
          try {
            await _connectionManager.downloadFile(
              remotePath: file.path,
              localPath: tempFile.path,
              isCancelled: () => _cancelRequested,
            );
            if (_cancelRequested) throw Exception('Cancelled');
            await _connectionManager.uploadFile(
              localPath: tempFile.path,
              remotePath: newPath,
              isCancelled: () => _cancelRequested,
            );
            succeeded++;
          } finally {
            if (await tempFile.exists()) await tempFile.delete();
          }
        }
      } catch (e) {
        if (_cancelRequested) {
          // Remove the partially uploaded copy
          try {
            await _connectionManager.deleteFile(newPath);
          } catch (_) {}
        } else {
          failed++;
        }
        debugPrint('Paste failed for ${file.name}: $e');
      }
    }

    if (!mounted) return;

    setState(() {
      _isTransferring = false;
      _clipboard = null;
    });

    final parts = <String>[];
    if (succeeded > 0) parts.add('$actionName $succeeded');
    if (skipped > 0) parts.add('$skipped skipped');
    if (failed > 0) parts.add('$failed failed');
    if (_cancelRequested) parts.add('cancelled');

    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(parts.join(', '))));
    _invalidateCache();
    _loadDirectory(_currentPath);
  }

  // --- Copy/Move single file from context menu ---
  void _copySingle(FileItemModel file) {
    setState(() {
      _clipboard = _ClipboardData(
        files: [file],
        action: _ClipboardAction.copy,
        sourcePath: _currentPath,
      );
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '"${file.name}" copied. Navigate to destination and paste.',
        ),
      ),
    );
  }

  void _moveSingle(FileItemModel file) {
    setState(() {
      _clipboard = _ClipboardData(
        files: [file],
        action: _ClipboardAction.move,
        sourcePath: _currentPath,
      );
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('"${file.name}" cut. Navigate to destination and paste.'),
      ),
    );
  }

  // ===================== BUILD =====================

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _pathHistory.length <= 1 && !_isSelectionMode,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_isSelectionMode) {
          _exitSelectionMode();
        } else {
          _navigateUp();
        }
      },
      child: Scaffold(
        appBar: _isSelectionMode
            ? _buildSelectionAppBar()
            : _buildNormalAppBar(),
        body: _buildBody(),
        floatingActionButton:
            (!_isConnecting && _errorMessage == null && !_isSelectionMode)
            ? FloatingActionButton(
                key: _tourFabKey,
                tooltip: 'Upload files',
                onPressed: _uploadFiles,
                child: const Icon(Icons.upload_file),
              )
            : null,
      ),
    );
  }

  PreferredSizeWidget _buildNormalAppBar() {
    return AppBar(
      title: Text(widget.connection.name),
      leading: IconButton(
        key: _tourBackKey,
        icon: const Icon(Icons.arrow_back),
        onPressed: () async {
          if (_pathHistory.length > 1) {
            _navigateUp();
          } else {
            await _connectionManager.disconnect();
            if (mounted) Navigator.pop(context);
          }
        },
      ),
      actions: [
        if (!_isConnecting && _errorMessage == null) ...[
          IconButton(
            key: _tourSearchKey,
            icon: Icon(_isSearching ? Icons.search_off : Icons.search),
            onPressed: () => setState(() {
              _isSearching = !_isSearching;
              if (!_isSearching) {
                _searchQuery = '';
                _searchController.clear();
              }
            }),
          ),
          IconButton(
            key: _tourRefreshKey,
            icon: const Icon(Icons.refresh),
            onPressed: () => _loadDirectory(_currentPath),
          ),
          IconButton(
            key: _tourTransfersKey,
            icon: const Icon(Icons.swap_vert),
            tooltip: 'Transfers',
            onPressed: () => Navigator.push(
              context,
              SlidePageRoute(page: const TransferManagerScreen()),
            ),
          ),
          TourHelpButton(onPressed: () => _showTour(force: true)),
          PopupMenuButton<String>(
            key: _tourMenuKey,
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'new_folder',
                child: ListTile(
                  leading: Icon(Icons.create_new_folder),
                  title: Text('New Folder'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              const PopupMenuItem(
                value: 'new_file',
                child: ListTile(
                  leading: Icon(Icons.note_add),
                  title: Text('New File'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              const PopupMenuItem(
                value: 'select',
                child: ListTile(
                  leading: Icon(Icons.checklist),
                  title: Text('Select Items'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              if (_clipboard != null)
                PopupMenuItem(
                  value: 'paste',
                  child: ListTile(
                    leading: const Icon(Icons.paste),
                    title: Text('Paste (${_clipboard!.files.length})'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              const PopupMenuItem(
                value: 'sort',
                child: ListTile(
                  leading: Icon(Icons.sort),
                  title: Text('Sort'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              PopupMenuItem(
                value: 'hidden',
                child: ListTile(
                  leading: Icon(
                    _showHidden ? Icons.visibility_off : Icons.visibility,
                  ),
                  title: Text(
                    _showHidden ? 'Hide hidden files' : 'Show hidden files',
                  ),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              const PopupMenuItem(
                value: 'disconnect',
                child: ListTile(
                  leading: Icon(Icons.link_off, color: Colors.red),
                  title: Text(
                    'Disconnect',
                    style: TextStyle(color: Colors.red),
                  ),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            ],
            onSelected: (value) {
              switch (value) {
                case 'new_folder':
                  _showCreateFolderDialog();
                  break;
                case 'new_file':
                  _showCreateFileDialog();
                  break;
                case 'select':
                  setState(() => _isSelectionMode = true);
                  break;
                case 'paste':
                  _paste();
                  break;
                case 'sort':
                  _showSortDialog();
                  break;
                case 'hidden':
                  _toggleHidden();
                  break;
                case 'disconnect':
                  _connectionManager.disconnect();
                  Navigator.pop(context);
                  break;
              }
            },
          ),
        ],
      ],
    );
  }

  PreferredSizeWidget _buildSelectionAppBar() {
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.close),
        onPressed: _exitSelectionMode,
      ),
      title: Text('${_selectedPaths.length} selected'),
      actions: [
        IconButton(
          icon: const Icon(Icons.select_all),
          tooltip: 'Select All',
          onPressed: _selectAll,
        ),
        // Download selected files
        IconButton(
          icon: const Icon(Icons.download),
          tooltip: 'Download',
          onPressed: _selectedPaths.isNotEmpty ? _downloadSelected : null,
        ),
        // More actions
        PopupMenuButton<String>(
          itemBuilder: (context) => [
            const PopupMenuItem(
              value: 'copy',
              child: ListTile(
                leading: Icon(Icons.copy),
                title: Text('Copy'),
                dense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
            const PopupMenuItem(
              value: 'move',
              child: ListTile(
                leading: Icon(Icons.content_cut),
                title: Text('Move'),
                dense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
            const PopupMenuItem(
              value: 'delete',
              child: ListTile(
                leading: Icon(Icons.delete, color: Colors.red),
                title: Text('Delete', style: TextStyle(color: Colors.red)),
                dense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ],
          onSelected: (value) {
            switch (value) {
              case 'copy':
                _copySelected();
                break;
              case 'move':
                _moveSelected();
                break;
              case 'delete':
                _deleteSelected();
                break;
            }
          },
        ),
      ],
    );
  }

  Widget _buildBody() {
    // Transfer overlay
    if (_isTransferring) {
      final pct = _totalBytes > 0
          ? (_transferredBytes / _totalBytes * 100).round()
          : 0;
      final progressValue = _totalBytes > 0
          ? _transferredBytes / _totalBytes
          : null;

      // Calculate speed
      String speedText = '';
      if (_transferStartTime != null && _transferredBytes > 0) {
        final elapsed = DateTime.now()
            .difference(_transferStartTime!)
            .inMilliseconds;
        if (elapsed > 0) {
          final bytesPerSec = (_transferredBytes / elapsed * 1000).round();
          speedText = '${_formatBytes(bytesPerSec)}/s';
        }
      }

      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (_totalBytes > 0) ...[
                Text(
                  'File $_fileDone / $_fileTotal',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                Text(
                  '${_formatBytes(_transferredBytes)} / ${_formatBytes(_totalBytes)}',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyLarge?.copyWith(color: Colors.grey),
                ),
                if (speedText.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    speedText,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: Colors.grey),
                  ),
                ],
                const SizedBox(height: 12),
                LinearProgressIndicator(value: progressValue),
                const SizedBox(height: 8),
                Text('$pct%', style: Theme.of(context).textTheme.bodyLarge),
              ] else
                const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                _transferStatus,
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              OutlinedButton.icon(
                icon: const Icon(Icons.cancel, color: Colors.red),
                label: const Text(
                  'Cancel',
                  style: TextStyle(color: Colors.red),
                ),
                onPressed: _cancelRequested ? null : _cancelTransfer,
              ),
            ],
          ),
        ),
      );
    }

    // Connecting state
    if (_isConnecting && _errorMessage == null) {
      return Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 48,
                height: 48,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
              const SizedBox(height: 20),
              Text(
                'Connecting to ${widget.connection.host}...',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.connection.protocol.displayName} • Port ${widget.connection.port}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    }

    // Error state
    if (_errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text(
                'Connection Failed',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 12),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Go Back'),
                  ),
                  const SizedBox(width: 16),
                  ElevatedButton.icon(
                    icon: const Icon(Icons.refresh),
                    label: const Text('Retry'),
                    onPressed: _connect,
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    // File list
    final filteredFiles = _searchQuery.isEmpty
        ? _visibleFiles
        : _visibleFiles
              .where(
                (f) =>
                    f.name.toLowerCase().contains(_searchQuery.toLowerCase()),
              )
              .toList();

    return Column(
      children: [
        _buildBreadcrumbs(),
        // Search bar
        if (_isSearching)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: TextField(
              controller: _searchController,
              autofocus: true,
              decoration: InputDecoration(
                hintText: 'Search files...',
                prefixIcon: const Icon(Icons.search, size: 20),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => setState(() {
                    _isSearching = false;
                    _searchQuery = '';
                    _searchController.clear();
                  }),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onChanged: (v) => setState(() => _searchQuery = v),
            ),
          ),
        // Clipboard banner
        if (_clipboard != null)
          Container(
            width: double.infinity,
            color: Theme.of(context).colorScheme.primary.withAlpha(30),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(
                  _clipboard!.action == _ClipboardAction.copy
                      ? Icons.copy
                      : Icons.content_cut,
                  size: 16,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${_clipboard!.files.length} item(s) ${_clipboard!.action == _ClipboardAction.copy ? 'copied' : 'cut'}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(onPressed: _paste, child: const Text('PASTE HERE')),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => _clipboard = null),
                ),
              ],
            ),
          ),
        const Divider(height: 1),
        if (_isLoading) const LinearProgressIndicator(),
        Expanded(
          child: filteredFiles.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.folder_open,
                        size: 64,
                        color: Colors.grey[600],
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _searchQuery.isNotEmpty
                            ? 'No matches'
                            : 'Empty directory',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ],
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => _loadDirectory(_currentPath),
                  child: ListView.builder(
                    itemCount: filteredFiles.length,
                    itemBuilder: (context, index) => _buildFileItem(
                      filteredFiles[index],
                      isFirst: index == 0,
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildBreadcrumbs() {
    final parts = _currentPath.split('/').where((p) => p.isNotEmpty).toList();

    return Container(
      key: _tourBreadcrumbKey,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      width: double.infinity,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            InkWell(
              onTap: () {
                _pathHistory = ['/'];
                _loadDirectory('/');
              },
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: parts.isEmpty
                      ? Theme.of(context).colorScheme.primary.withAlpha(40)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.home, size: 16),
                    SizedBox(width: 4),
                    Text('/'),
                  ],
                ),
              ),
            ),
            for (int i = 0; i < parts.length; i++) ...[
              const Icon(Icons.chevron_right, size: 16),
              InkWell(
                onTap: () {
                  final targetPath = '/${parts.sublist(0, i + 1).join('/')}';
                  _pathHistory = ['/'];
                  for (int j = 0; j <= i; j++) {
                    _pathHistory.add('/${parts.sublist(0, j + 1).join('/')}');
                  }
                  _loadDirectory(targetPath);
                },
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: i == parts.length - 1
                        ? Theme.of(context).colorScheme.primary.withAlpha(40)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(parts[i]),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFileItem(FileItemModel file, {bool isFirst = false}) {
    final isSelected = _selectedPaths.contains(file.path);

    return InkWell(
      key: isFirst ? _tourFirstRowKey : null,
      onTap: () {
        if (_isSelectionMode) {
          _toggleSelection(file);
        } else if (file.isDirectory) {
          _navigateTo(file.path);
        } else if (isTextFile(file.name)) {
          _openInEditor(file);
        } else {
          _showFileInfoDialog(file);
        }
      },
      onLongPress: () {
        if (!_isSelectionMode) {
          _showFileActions(file);
        }
      },
      child: Container(
        color: isSelected
            ? Theme.of(context).colorScheme.primary.withAlpha(30)
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            // Checkbox in selection mode, otherwise file icon
            if (_isSelectionMode)
              Checkbox(
                value: isSelected,
                onChanged: (_) => _toggleSelection(file),
              )
            else
              Icon(
                file.icon,
                size: 32,
                color: file.isDirectory
                    ? Theme.of(context).colorScheme.primary
                    : Colors.grey[400],
              ),
            const SizedBox(width: 16),
            // File info
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.name,
                    style: Theme.of(context).textTheme.bodyLarge,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      if (!file.isDirectory)
                        Text(
                          file.formattedSize,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      if (!file.isDirectory && file.modifiedDate != null)
                        Text(
                          ' • ',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      if (file.modifiedDate != null)
                        Text(
                          DateFormat(
                            'MMM dd, yyyy HH:mm',
                          ).format(file.modifiedDate!),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            // 3-dot menu (not in selection mode)
            if (!_isSelectionMode)
              IconButton(
                key: isFirst ? _tourFirstRowMenuKey : null,
                icon: const Icon(Icons.more_vert, size: 20),
                onPressed: () => _showFileActions(file),
              ),
          ],
        ),
      ),
    );
  }

  void _showFileActions(FileItemModel file) {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.6,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Icon(file.icon, size: 28),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            file.name,
                            style: Theme.of(context).textTheme.titleMedium,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (!file.isDirectory)
                            Text(
                              file.formattedSize,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (file.isDirectory)
                        ListTile(
                          leading: const Icon(Icons.folder_open),
                          title: const Text('Open'),
                          onTap: () {
                            Navigator.pop(ctx);
                            _navigateTo(file.path);
                          },
                        ),
                      if (!file.isDirectory)
                        ListTile(
                          leading: const Icon(Icons.download),
                          title: const Text('Download'),
                          onTap: () {
                            Navigator.pop(ctx);
                            _downloadFile(file);
                          },
                        ),
                      if (!file.isDirectory &&
                          file.name.toLowerCase().endsWith('.zip'))
                        ListTile(
                          leading: const Icon(Icons.unarchive),
                          title: const Text('Extract here'),
                          onTap: () {
                            Navigator.pop(ctx);
                            _showExtractDialog(file);
                          },
                        ),
                      if (!file.isDirectory && isTextFile(file.name))
                        ListTile(
                          leading: const Icon(Icons.edit_note),
                          title: const Text('Edit in Editor'),
                          onTap: () {
                            Navigator.pop(ctx);
                            _openInEditor(file);
                          },
                        ),
                      ListTile(
                        leading: const Icon(Icons.copy),
                        title: const Text('Copy'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _copySingle(file);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.content_cut),
                        title: const Text('Move'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _moveSingle(file);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.edit),
                        title: const Text('Rename'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _showRenameDialog(file);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.info_outline),
                        title: const Text('Details'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _showFileInfoDialog(file);
                        },
                      ),
                      ListTile(
                        leading: const Icon(Icons.delete, color: Colors.red),
                        title: const Text(
                          'Delete',
                          style: TextStyle(color: Colors.red),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          _showDeleteDialog(file);
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.checklist),
                        title: const Text('Select'),
                        onTap: () {
                          Navigator.pop(ctx);
                          _enterSelectionMode(file);
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ===================== EXTRACT ZIP =====================

  void _showExtractDialog(FileItemModel file) {
    final baseName = file.name.substring(0, file.name.length - '.zip'.length);
    final controller = TextEditingController(
      text: baseName.isEmpty ? 'extracted' : baseName,
    );
    var overwrite = false;
    showDialog(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Extract archive'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Destination folder',
                  helperText: 'Created in the current folder',
                ),
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                value: overwrite,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Overwrite existing files'),
                onChanged: (v) => setDialogState(() => overwrite = v ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () {
                final name = controller.text.trim();
                // A single folder name: no separators or dot-only names
                if (name.isEmpty ||
                    name.contains('/') ||
                    name.contains('\\') ||
                    name == '.' ||
                    name == '..') {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Enter a valid folder name')),
                  );
                  return;
                }
                Navigator.pop(context);
                _extractArchive(file, name, overwrite);
              },
              child: const Text('Extract'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _extractArchive(
    FileItemModel file,
    String folderName,
    bool overwrite,
  ) async {
    final extractor = ArchiveExtractor(
      manager: _connectionManager,
      connection: widget.connection,
    );
    final progress = ValueNotifier<ExtractProgress>(
      const ExtractProgress(ExtractPhase.server),
    );
    final destDir = joinRemotePath(_currentPath, folderName);

    // Non-dismissible progress dialog; closed below once extraction ends
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Extracting'),
          content: ValueListenableBuilder<ExtractProgress>(
            valueListenable: progress,
            builder: (context, p, _) {
              String label;
              double? value;
              switch (p.phase) {
                case ExtractPhase.server:
                  label = 'Extracting on server…';
                case ExtractPhase.downloading:
                  label = p.total > 0
                      ? 'Downloading archive… '
                          '${_formatBytes(p.done)} / ${_formatBytes(p.total)}'
                      : 'Downloading archive…';
                  if (p.total > 0) value = p.done / p.total;
                case ExtractPhase.unpacking:
                  label = 'Unpacking…';
                case ExtractPhase.uploading:
                  label = 'Extracting… ${p.done}/${p.total}';
                  if (p.total > 0) value = p.done / p.total;
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(file.name, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 16),
                  LinearProgressIndicator(value: value),
                  const SizedBox(height: 12),
                  Text(label),
                ],
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: extractor.cancel,
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );

    ExtractResult result;
    try {
      result = await extractor.extract(
        zipPath: file.path,
        destDir: destDir,
        overwrite: overwrite,
        onProgress: (p) => progress.value = p,
      );
    } catch (e) {
      result = ExtractResult(
        success: false,
        error: e.toString().replaceAll('Exception: ', ''),
      );
    }

    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    progress.dispose();

    final parts = <String>[];
    if (result.extracted != null && result.extracted! > 0) {
      parts.add('${result.extracted} extracted');
    }
    if (result.skipped > 0) parts.add('${result.skipped} skipped');
    if (result.failed > 0) parts.add('${result.failed} failed');
    final counts = parts.isEmpty ? '' : ' (${parts.join(', ')})';

    final String message;
    if (result.cancelled) {
      message = 'Extraction cancelled$counts';
    } else if (result.success) {
      message = 'Extracted to $folderName$counts';
    } else {
      message = 'Extraction failed$counts'
          '${result.error != null ? ': ${result.error}' : ''}';
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: result.success ? null : Colors.red,
      ),
    );

    // Folder entries are cached under their listing path, which is
    // '$_currentPath/name' (so '//name' at root), not always destDir
    _invalidateCache(destDir);
    _invalidateCache('$_currentPath/$folderName');
    _invalidateCache();
    _loadDirectory(_currentPath);
  }

  // ===================== DIALOGS =====================

  void _showFileInfoDialog(FileItemModel file) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(file.name),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _infoRow('Type', file.isDirectory ? 'Directory' : 'File'),
            _infoRow('Path', file.path),
            if (!file.isDirectory) _infoRow('Size', file.formattedSize),
            if (file.modifiedDate != null)
              _infoRow(
                'Modified',
                DateFormat('MMM dd, yyyy HH:mm').format(file.modifiedDate!),
              ),
            if (file.permissions != null)
              _infoRow('Permissions', file.permissions!),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 80,
            child: Text(
              '$label:',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: Colors.grey[400],
              ),
            ),
          ),
          Expanded(child: Text(value)),
        ],
      ),
    );
  }

  void _showCreateFileDialog() {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New File'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'File name (e.g. notes.txt)',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                Navigator.pop(context);
                final result = await _connectionManager.createFile(
                  _currentPath,
                  name,
                );
                if (result && mounted) {
                  _invalidateCache();
                  _loadDirectory(_currentPath);
                } else if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Failed to create file')),
                  );
                }
              }
            },
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }

  void _showCreateFolderDialog() {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New Folder'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Folder name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                Navigator.pop(context);
                final result = await _connectionManager.createDirectory(
                  _currentPath,
                  name,
                );
                if (result && mounted) {
                  _invalidateCache();
                  _loadDirectory(_currentPath);
                } else if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Failed to create folder')),
                  );
                }
              }
            },
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }

  void _showRenameDialog(FileItemModel file) {
    final controller = TextEditingController(text: file.name);
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'New name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              final newName = controller.text.trim();
              if (newName.isNotEmpty && newName != file.name) {
                Navigator.pop(context);
                final newPath = '$_currentPath/$newName';
                final result = await _connectionManager.rename(
                  file.path,
                  newPath,
                );
                if (result && mounted) {
                  _invalidateCache();
                  _loadDirectory(_currentPath);
                } else if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Failed to rename')),
                  );
                }
              }
            },
            child: const Text('Rename'),
          ),
        ],
      ),
    );
  }

  void _showDeleteDialog(FileItemModel file) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(file.isDirectory ? 'Delete folder' : 'Delete'),
        content: Text(
          file.isDirectory
              ? 'Delete the folder "${file.name}" and everything inside it?'
                    '\n\nThis cannot be undone.'
              : 'Are you sure you want to delete "${file.name}"?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(context);
              if (file.isDirectory) {
                setState(() {
                  _isTransferring = true;
                  _transferStatus = 'Deleting ${file.name}...';
                });
              }
              final error = await _deleteItem(file);
              if (!mounted) return;
              if (file.isDirectory) setState(() => _isTransferring = false);
              if (error == null) {
                _invalidateCache();
                _loadDirectory(_currentPath);
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    backgroundColor: Colors.red.shade700,
                    duration: const Duration(seconds: 6),
                    content: Text('Could not delete "${file.name}": $error'),
                  ),
                );
                // Part of a folder may already be gone; show what is left.
                if (file.isDirectory) {
                  _invalidateCache();
                  _loadDirectory(_currentPath);
                }
              }
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }
}
