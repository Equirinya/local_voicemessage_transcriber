import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'model_manager.dart';

// ─── Shared state ────────────────────────────────────────────────────────────

/// Catalog, download state and active model, shared by every model widget (first-run dialog,
/// settings) so they always agree, also while a download runs.
class ModelStore extends ChangeNotifier {
  ModelStore._();

  static final instance = ModelStore._();

  List<ModelDefinition> catalog = [];
  Set<String> downloaded = {};
  String? activeId;
  bool loading = false;
  String? error;

  /// Speeds measured on this phone, by model id (see [estimateRtf]).
  Map<String, double> measuredRtf = {};

  final Map<String, DownloadProgress> downloading = {};
  final Map<String, CancelToken> _tokens = {};

  ModelDefinition? get active => catalog.where((d) => d.id == activeId).firstOrNull;

  bool isDownloaded(ModelDefinition def) => downloaded.contains(def.id);

  /// Tiers that have a model, in slider order.
  List<String> get tiers => [
    for (final t in modelTiers)
      if (catalog.any((d) => d.tier == t)) t,
  ];

  ModelDefinition? modelForTier(String tier) => catalog.where((d) => d.tier == tier).firstOrNull;

  /// The model a new user gets without being asked: High, or the best tier this phone supports.
  ModelDefinition? get defaultModel =>
      modelForTier('high') ?? [for (final t in tiers.reversed) modelForTier(t)!].firstOrNull ?? catalog.firstOrNull;

  Future<void> load() async {
    loading = true;
    error = null;
    notifyListeners();
    try {
      catalog = await ModelManager.fetchCatalogAndRefreshDownloaded();
      downloaded = {
        for (final def in catalog)
          if (await ModelManager.isDownloaded(def.id, def.files)) def.id,
      };
      activeId = await ModelManager.getSelectedId();
      measuredRtf = await ModelManager.getMeasuredRtf();
    } catch (e, st) {
      if (kDebugMode) print('Catalog load error: $e\n$st');
      error = e.toString();
    }
    loading = false;
    notifyListeners();
  }

  Future<void> select(ModelDefinition def) async {
    await ModelManager.setSelectedId(def.id);
    activeId = def.id;
    notifyListeners();
  }

  /// Downloads [def] and makes it the active model. Returns false if it failed or was cancelled.
  Future<bool> download(ModelDefinition def, {void Function(String error)? onError}) async {
    if (downloading.containsKey(def.id)) return false;
    final token = CancelToken();
    _tokens[def.id] = token;
    downloading[def.id] = const DownloadProgress(0, 0, 0, '');
    notifyListeners();
    try {
      await ModelManager.downloadModel(
        def: def,
        cancelToken: token,
        onProgress: (p) {
          downloading[def.id] = p;
          notifyListeners();
        },
      );
      downloaded.add(def.id);
      await select(def);
      return true;
    } on DioException catch (e, st) {
      if (CancelToken.isCancel(e)) {
        await ModelManager.deleteModel(def.id);
      } else {
        if (kDebugMode) print('Download error for ${def.id}: $e\n$st');
        onError?.call(e.message ?? e.toString());
      }
      return false;
    } finally {
      downloading.remove(def.id);
      _tokens.remove(def.id);
      notifyListeners();
    }
  }

  ({double rtf, bool measured})? estimatedRtf(ModelDefinition def) => estimateRtf(def, measuredRtf, catalog);

  /// Saves how fast [modelId] just ran, so the speeds shown fit this phone.
  Future<void> recordSpeed(String modelId, Duration audio, double rtf) async {
    if (audio < minMeasuredAudio || rtf <= 0) return;
    measuredRtf = await ModelManager.recordMeasuredRtf(modelId, rtf);
    notifyListeners();
  }

  void cancel(ModelDefinition def) => _tokens[def.id]?.cancel();

  Future<void> delete(ModelDefinition def) async {
    await ModelManager.deleteModel(def.id);
    downloaded.remove(def.id);
    if (activeId == def.id) activeId = null;
    notifyListeners();
  }
}

// ─── Formatting ──────────────────────────────────────────────────────────────

String _mb(num bytes) => bytes >= 1e9 ? '${(bytes / 1e9).toStringAsFixed(2)} GB' : '${(bytes / 1e6).round()} MB';

String sizeLabel(ModelDefinition def) => def.sizeMb == null ? '' : _mb(def.sizeMb! * 1e6);

/// "~5 s per min of audio": the speed expected on this phone (see [estimateRtf]).
String speedLabel(ModelDefinition def) {
  final e = ModelStore.instance.estimatedRtf(def);
  if (e == null) return '';
  final s = e.rtf * 60;
  final time = s < 60 ? '~${max(1, s.round())} s' : '~${(s / 60).toStringAsFixed(1)} min';
  return '$time per min of audio${e.measured ? ' (measured)' : ''}';
}

/// Whether [def] would take longer than the audio itself on this phone.
bool tooSlowHere(ModelDefinition def) => (ModelStore.instance.estimatedRtf(def)?.rtf ?? 0) > 1;

String languagesLabel(ModelDefinition def) =>
    def.languages.isEmpty ? '' : '${def.languages.length} language${def.languages.length == 1 ? '' : 's'}';

String progressLabel(DownloadProgress p) {
  final parts = <String>[
    p.totalBytes > 0 ? '${_mb(p.receivedBytes)} of ${_mb(p.totalBytes)}' : _mb(p.receivedBytes),
    if (p.bytesPerSecond > 0) '${(p.bytesPerSecond / 1e6).toStringAsFixed(1)} MB/s',
  ];
  return parts.join(' · ');
}

// ─── Picker ──────────────────────────────────────────────────────────────────

/// Quality slider (Base / High / Ultra) with an arrow that opens the full model list with
/// languages, speed and size.
class ModelPicker extends StatefulWidget {
  const ModelPicker({super.key, this.initiallyExpanded = false});

  final bool initiallyExpanded;

  @override
  State<ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<ModelPicker> {
  final store = ModelStore.instance;
  late bool _expanded = widget.initiallyExpanded;

  /// Tier on the slider. Can differ from the active model's tier while that tier's model
  /// is not downloaded yet.
  String? _tier;

  @override
  void initState() {
    super.initState();
    store.addListener(_changed);
    if (store.catalog.isEmpty && !store.loading) store.load();
  }

  @override
  void dispose() {
    store.removeListener(_changed);
    super.dispose();
  }

  String? _lastActiveId = ModelStore.instance.activeId;

  void _changed() {
    if (!mounted) return;
    setState(() {
      // Another model became active (picked in the list or downloaded): follow it.
      if (store.activeId != _lastActiveId) {
        _lastActiveId = store.activeId;
        _tier = null;
      }
    });
  }

  void _showError(String e) {
    if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('Download failed: $e')));
  }

  void _onTier(String tier) {
    setState(() => _tier = tier);
    final def = store.modelForTier(tier);
    if (def != null && store.isDownloaded(def)) store.select(def);
  }

  @override
  Widget build(BuildContext context) {
    if (store.loading && store.catalog.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (store.error != null && store.catalog.isEmpty) {
      return ListTile(
        leading: const Icon(Icons.cloud_off),
        title: const Text('Could not load the model list'),
        trailing: TextButton(onPressed: store.load, child: const Text('Retry')),
      );
    }

    final tiers = store.tiers;
    final tier = _tier ?? store.active?.tier ?? store.defaultModel?.tier;
    final tierModel = tier == null ? null : store.modelForTier(tier);

    // A model picked in the full list may have no tier, or not be its tier's default. Show that
    // one until the slider is moved, and don't highlight a tier that isn't in use.
    final active = store.active;
    final showActive = _tier == null && active != null && store.isDownloaded(active);
    final shown = showActive ? active : tierModel;
    final highlighted = showActive ? active.tier : tier;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (tiers.length > 1) ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  children: [
                    Slider(
                      // Fixed side padding, so the labels below can be put exactly under the stops.
                      padding: const EdgeInsets.symmetric(horizontal: _sliderInset, vertical: 14),
                      value: tiers.indexOf(tier!).toDouble(),
                      min: 0,
                      max: (tiers.length - 1).toDouble(),
                      divisions: tiers.length - 1,
                      onChanged: (v) => _onTier(tiers[v.round()]),
                    ),
                    _TierLabels(tiers: tiers, highlighted: highlighted),
                  ],
                ),
              ),
              IconButton(
                tooltip: _expanded ? 'Hide all models' : 'Show all models',
                icon: AnimatedRotation(
                  turns: _expanded ? 0.5 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: const Icon(Icons.expand_more),
                ),
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
            ],
          ),
        ],
        // Without a slider (one tier or none) the full list below is shown instead.
        if (shown != null && !_expanded && tiers.length > 1) _TierSummary(def: shown, onError: _showError),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          alignment: Alignment.topCenter,
          child: _expanded || tiers.length <= 1
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [for (final def in store.catalog) _ModelTile(def: def, onError: _showError)],
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

const double _sliderInset = 24;

/// Tier names, each centred under its slider stop.
class _TierLabels extends StatelessWidget {
  const _TierLabels({required this.tiers, required this.highlighted});

  final List<String> tiers;
  final String? highlighted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, c) {
        final track = c.maxWidth - 2 * _sliderInset;
        return SizedBox(
          height: 20,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (final (i, t) in tiers.indexed)
                Positioned(
                  left: _sliderInset + track * i / (tiers.length - 1),
                  top: 0,
                  child: FractionalTranslation(
                    translation: const Offset(-0.5, 0),
                    child: Text(
                      modelTierNames[t]!,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: t == highlighted ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                        fontWeight: t == highlighted ? FontWeight.bold : null,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// The slider's current model: what it is, and a download button or progress if needed.
class _TierSummary extends StatelessWidget {
  const _TierSummary({required this.def, required this.onError});

  final ModelDefinition def;
  final void Function(String) onError;

  @override
  Widget build(BuildContext context) {
    final store = ModelStore.instance;
    final theme = Theme.of(context);
    final progress = store.downloading[def.id];
    final facts = [languagesLabel(def), speedLabel(def)].where((s) => s.isNotEmpty).join(' · ');

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(def.name, style: theme.textTheme.titleSmall),
          if (facts.isNotEmpty) Text(facts, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          if (tooSlowHere(def))
            Text('Slower than the audio itself on this phone', style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
          const SizedBox(height: 8),
          if (progress != null)
            _ProgressRow(progress: progress, onCancel: () => store.cancel(def))
          else if (!store.isDownloaded(def))
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: () => store.download(def, onError: onError),
                icon: const Icon(Icons.download_rounded),
                label: Text('Download ${sizeLabel(def)}'.trim()),
              ),
            )
          else if (store.activeId != def.id)
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonal(onPressed: () => store.select(def), child: const Text('Use this model')),
            )
          else
            Row(
              children: [
                Icon(Icons.check_circle_rounded, size: 16, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Text('In use', style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.primary)),
              ],
            ),
        ],
      ),
    );
  }
}

class _ProgressRow extends StatelessWidget {
  const _ProgressRow({required this.progress, required this.onCancel});

  final DownloadProgress progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: progress.fraction, borderRadius: BorderRadius.circular(4)),
              const SizedBox(height: 4),
              Text(progressLabel(progress), style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
        IconButton(tooltip: 'Cancel download', icon: const Icon(Icons.close_rounded), onPressed: onCancel),
      ],
    );
  }
}

/// One model in the full list: name, engine, languages, speed, size and its actions.
class _ModelTile extends StatelessWidget {
  const _ModelTile({required this.def, required this.onError});

  final ModelDefinition def;
  final void Function(String) onError;

  @override
  Widget build(BuildContext context) {
    final store = ModelStore.instance;
    final theme = Theme.of(context);
    final isDownloaded = store.isDownloaded(def);
    final progress = store.downloading[def.id];
    final isActive = store.activeId == def.id;
    final facts = [
      if (def.tier != null) modelTierNames[def.tier]!,
      speedLabel(def),
      sizeLabel(def),
    ].where((s) => s.isNotEmpty).join(' · ');

    // The whole row is the touch target: it selects a downloaded model, or downloads it.
    final VoidCallback? onTap = progress != null || isActive
        ? null
        : isDownloaded
        ? () => store.select(def)
        : () => store.download(def, onError: onError);

    return ListTile(
      onTap: onTap,
      minVerticalPadding: 14,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: Icon(
        isActive ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
        color: isActive ? theme.colorScheme.primary : (isDownloaded ? null : theme.disabledColor),
      ),
      title: Text(def.name, style: TextStyle(fontWeight: isActive ? FontWeight.bold : null)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(facts),
          if (def.languages.isNotEmpty)
            Text(def.languages.join(', '), style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          InkWell(
            onTap: () => launchUrl(Uri.parse(def.repository)),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 8, 12, 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.balance, size: 14),
                  const SizedBox(width: 4),
                  Text(def.license, style: theme.textTheme.labelSmall),
                ],
              ),
            ),
          ),
          if (progress != null) _ProgressRow(progress: progress, onCancel: () => store.cancel(def)),
        ],
      ),
      isThreeLine: true,
      trailing: progress != null
          ? null
          : isDownloaded
          ? IconButton(tooltip: 'Delete', icon: const Icon(Icons.delete_outline), onPressed: () => store.delete(def))
          : IconButton(
              tooltip: 'Download ${sizeLabel(def)}'.trim(),
              icon: const Icon(Icons.download_rounded),
              onPressed: () => store.download(def, onError: onError),
            ),
    );
  }
}

// ─── Settings section ────────────────────────────────────────────────────────

/// Quality slider in the settings; the arrow opens the full model list.
class ModelSettingsPage extends StatelessWidget {
  const ModelSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(leading: Icon(Icons.graphic_eq_rounded), title: Text('Quality')),
        // Indented to sit right of the icon: the title starts at 56 (16 padding + 24 icon + 16
        // gap), and the slider's track and the model details start 24 into the picker.
        Padding(padding: EdgeInsets.only(left: 56 - 24), child: ModelPicker()),
      ],
    );
  }
}

// ─── First-run dialog ────────────────────────────────────────────────────────

/// Shown when no model is downloaded. With a single model in the catalog the download
/// starts right away; otherwise the user picks a quality first.
class ModelDownloadDialog extends StatefulWidget {
  const ModelDownloadDialog({super.key});

  /// Returns the downloaded model, or null if dismissed.
  static Future<ModelDefinition?> show(BuildContext context) {
    return showDialog<ModelDefinition>(context: context, barrierDismissible: false, builder: (_) => const ModelDownloadDialog());
  }

  @override
  State<ModelDownloadDialog> createState() => _ModelDownloadDialogState();
}

class _ModelDownloadDialogState extends State<ModelDownloadDialog> {
  final store = ModelStore.instance;
  String? _error;
  bool _autoStarted = false;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    store.addListener(_changed);
    if (store.catalog.isEmpty) {
      store.load().then((_) => _maybeAutoStart());
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeAutoStart());
    }
  }

  @override
  void dispose() {
    store.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted || _closed) return;
    // Close as soon as a model is downloaded and active. Only once: the store notifies again
    // while the dialog animates out, and a second pop would close the page behind it.
    final active = store.active;
    if (active != null && store.isDownloaded(active)) {
      _closed = true;
      Navigator.of(context).pop(active);
      return;
    }
    setState(() {});
  }

  /// No choice on first start: use a model that is already downloaded, otherwise download the
  /// default one. Other qualities can be picked later in the settings.
  void _maybeAutoStart() {
    if (_autoStarted || !mounted) return;
    final ready = store.catalog.where(store.isDownloaded).firstOrNull;
    if (ready != null) {
      _autoStarted = true;
      store.select(ready);
      return;
    }
    final def = store.defaultModel;
    if (def == null) return;
    _autoStarted = true;
    _download(def);
  }

  Future<void> _download(ModelDefinition def) async {
    setState(() => _error = null);
    await store.download(
      def,
      onError: (e) {
        if (mounted) setState(() => _error = e);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final def = store.defaultModel;

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(0, 24, 0, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: CircleAvatar(
                radius: 28,
                backgroundColor: theme.colorScheme.primaryContainer,
                child: Icon(Icons.graphic_eq_rounded, size: 30, color: theme.colorScheme.onPrimaryContainer),
              ),
            ),
            const SizedBox(height: 16),
            Text('Speech model', textAlign: TextAlign.center, style: theme.textTheme.headlineSmall),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
              child: Text(
                'Transcription runs entirely on your phone, so a speech model is downloaded once. '
                'You can pick another quality later in the settings.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
            if (def != null)
              _TierSummary(def: def, onError: (e) => setState(() => _error = e))
            else if (store.loading)
              const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()))
            else if (store.error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text('Could not load the model list: ${store.error}', style: TextStyle(color: theme.colorScheme.error)),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: Text('Download failed: $_error', style: TextStyle(color: theme.colorScheme.error)),
              ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () {
                      _closed = true;
                      for (final def in store.catalog) {
                        store.cancel(def);
                      }
                      Navigator.of(context).pop(null);
                    },
                    child: const Text('Not now'),
                  ),
                  if (def == null && !store.loading)
                    FilledButton(
                      onPressed: () {
                        _autoStarted = false;
                        store.load().then((_) => _maybeAutoStart());
                      },
                      child: const Text('Retry'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
