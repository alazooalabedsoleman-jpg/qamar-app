import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'main.dart';
import 'watch.dart';

String durationText(Duration d) {
  final s = d.inSeconds;
  final rest = '${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
  return s >= 3600 ? '${s ~/ 3600}:$rest' : rest;
}

class LibraryHome extends StatefulWidget {
  const LibraryHome(
      {super.key,
      required this.uid,
      required this.profile,
      required this.links,
      required this.onAccount,
      required this.onParty});
  final String uid;
  final Map<String, dynamic> profile;
  final List<Link> links;
  final VoidCallback onAccount, onParty;
  @override
  State<LibraryHome> createState() => _LibraryHomeState();
}

class _LibraryHomeState extends State<LibraryHome> {
  SharedPreferences? prefs;
  List<AssetPathEntity> albums = [];
  AssetPathEntity? album;
  List<AssetEntity> videos = [];
  List<AssetEntity> recent = [];
  List<AssetEntity> favorites = [];
  int section = 0;
  String query = '';
  bool loading = true;
  bool allowed = true;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      prefs = await SharedPreferences.getInstance();
      final permission = await PhotoManager.requestPermissionExtend(
          requestOption: const PermissionRequestOption(
              androidPermission:
                  AndroidPermission(type: RequestType.video, mediaLocation: false)));
      allowed = permission.hasAccess;
      if (allowed) {
        albums = await PhotoManager.getAssetPathList(type: RequestType.video);
        if (albums.isNotEmpty) {
          album = albums.firstWhere((a) => a.isAll, orElse: () => albums.first);
          videos = await album!.getAssetListPaged(page: 0, size: 200);
        }
        await loadSaved();
      }
    } catch (_) {
      allowed = false;
    }
    if (mounted) setState(() => loading = false);
  }

  Future<List<AssetEntity>> assets(String key) async {
    final found = <AssetEntity>[];
    for (final id in prefs?.getStringList(key) ?? <String>[]) {
      final asset = await AssetEntity.fromId(id);
      if (asset != null) found.add(asset);
    }
    return found;
  }

  Future<void> loadSaved() async {
    recent = await assets('recent');
    favorites = await assets('favorites');
    if (mounted) setState(() {});
  }

  Future<void> choose(AssetPathEntity next) async {
    final list = await next.getAssetListPaged(page: 0, size: 200);
    if (mounted) {
      setState(() {
        album = next;
        videos = list;
      });
    }
  }

  Future<void> play(AssetEntity video) async {
    final file = await video.file;
    if (file == null || !mounted) return;
    final list = prefs?.getStringList('recent') ?? <String>[];
    list
      ..remove(video.id)
      ..insert(0, video.id);
    await prefs?.setStringList('recent', list.take(20).toList());
    if (!mounted) return;
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) =>
                LocalPlayer(file: file, id: video.id, title: video.title ?? '')));
    await loadSaved();
  }

  Future<void> favorite(AssetEntity video) async {
    final list = prefs?.getStringList('favorites') ?? <String>[];
    list.contains(video.id) ? list.remove(video.id) : list.insert(0, video.id);
    await prefs?.setStringList('favorites', list);
    await loadSaved();
  }

  // Stream this video from the phone to one friend.
  Future<void> watchWith(AssetEntity video) async {
    final friends = widget.links.where((l) => l.data['status'] == 'accepted').toList();
    if (friends.isEmpty) {
      say(context, t('ضيف صديق من تبويب التواصل أول', 'Add a friend from the Chats tab first'));
      return;
    }
    final file = await video.file;
    if (file == null || !mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
        for (final l in friends)
          UserTile(
            key: ValueKey(l.id),
            uid: l.other(widget.uid),
            onTap: (name) {
              Navigator.pop(sheet);
              presetFilm = file.path;
              Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (_) => WatchPage(
                          pair: l.id,
                          me: widget.uid,
                          name: name,
                          myName: '${widget.profile['name']}',
                          code: false,
                          start: 'stream')));
            },
          ),
      ]),
    );
  }

  // Open a group room (invite code + waiting room) preset to this video.
  Future<void> watchGroup(AssetEntity video) async {
    final file = await video.file;
    if (file == null || !mounted) return;
    presetFilm = file.path;
    const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final random = Random(DateTime.now().millisecondsSinceEpoch);
    final code = List.generate(6, (_) => letters[random.nextInt(letters.length)]).join();
    try {
      await db.doc('codes/$code').set({'owner': widget.uid});
      if (!mounted) return;
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => WatchPage(
                  pair: code,
                  me: widget.uid,
                  name: code,
                  myName: '${widget.profile['name']}',
                  code: true,
                  start: 'stream',
                  links: widget.links)));
    } catch (_) {
      if (mounted) {
        say(context, t('ما زبط. تأكد من نشر القواعد الجديدة', 'Something went wrong. Make sure the new rules are published'));
      }
    }
  }

  void menu(AssetEntity video) {
    final liked = favorites.any((v) => v.id == video.id);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
              leading: const Icon(Icons.play_arrow),
              title: Text(t('عرض الفيديو', 'Play video')),
              onTap: () {
                Navigator.pop(sheet);
                play(video);
              }),
          ListTile(
              leading: const Icon(Icons.person_add_alt),
              title: Text(t('مشاهدة مع صديق', 'Watch with a friend')),
              onTap: () {
                Navigator.pop(sheet);
                watchWith(video);
              }),
          ListTile(
              leading: const Icon(Icons.groups_outlined),
              title: Text(t('عرض في غرفة جماعية', 'Open in a group room')),
              onTap: () {
                Navigator.pop(sheet);
                watchGroup(video);
              }),
          ListTile(
              leading: Icon(liked ? Icons.favorite : Icons.favorite_border),
              title: Text(liked ? t('شيل من المفضلة', 'Remove from favorites') : t('ضيف للمفضلة', 'Add to favorites')),
              onTap: () {
                Navigator.pop(sheet);
                favorite(video);
              }),
        ]),
      ),
    );
  }

  Widget tab(String text, int index) => InkWell(
        onTap: () => setState(() => section = index),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(text,
                style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: section == index ? Colors.white : Colors.white54)),
            const SizedBox(height: 4),
            Container(width: 28, height: 3, color: section == index ? moon : Colors.transparent),
          ]),
        ),
      );

  Widget banner() => Material(
        color: panel,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(22),
          onTap: widget.onParty,
          child: Stack(children: [
            const Positioned.fill(child: Stars()),
            Padding(
            padding: const EdgeInsets.all(20),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(t('سهرة مع أصحابك', 'Watch with friends'),
                      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: moon)),
                  const SizedBox(height: 6),
                  Text(t('احضروا سوا من موبايلك أو من رابط', 'Gather together from your phone or a link')),
                  const SizedBox(height: 10),
                  Text('${t('ابدأ سهرة', 'Start a party')} ←', style: const TextStyle(fontWeight: FontWeight.bold)),
                ]),
              ),
              const Icon(Icons.nightlight_round, size: 64, color: moon),
            ]),
            ),
          ]),
        ),
      );

  Widget header() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: TextField(
              onChanged: (value) => setState(() => query = value.trim().toLowerCase()),
              decoration: InputDecoration(
                hintText: t('ابحث عن فيديو...', 'Search videos...'),
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(30), borderSide: BorderSide.none),
              ),
            ),
          ),
          const SizedBox(width: 10),
          GestureDetector(
              onTap: widget.onAccount, child: avatar(widget.profile['photo'], 26)),
        ]),
        const SizedBox(height: 10),
        Row(children: [tab(t('مكتبتي', 'Library'), 0), tab(t('متابعة المشاهدة', 'Continue'), 1), tab(t('المفضلة', 'Favorites'), 2)]),
        const SizedBox(height: 10),
        if (section == 0) ...[
          banner(),
          const SizedBox(height: 14),
          if (albums.length > 1)
            SizedBox(
              height: 42,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (final a in albums)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: ChoiceChip(
                      label: Text(a.isAll ? t('الكل', 'All') : a.name),
                      selected: a.id == album?.id,
                      onSelected: (_) => choose(a),
                    ),
                  ),
              ]),
            ),
          const SizedBox(height: 10),
        ],
      ]);

  @override
  Widget build(BuildContext context) {
    final source = [videos, recent, favorites][section];
    final shown = query.isEmpty
        ? source
        : source.where((v) => (v.title ?? '').toLowerCase().contains(query)).toList();
    return CustomScrollView(slivers: [
      SliverPadding(
          padding: const EdgeInsets.all(14), sliver: SliverToBoxAdapter(child: header())),
      if (loading)
        const SliverToBoxAdapter(child: Center(child: CircularProgressIndicator()))
      else if (!allowed)
        SliverToBoxAdapter(
          child: Column(children: [
            Text(t('اسمح للتطبيق يشوف الفيديوهات مشان تطلع هون', 'Allow the app to see videos so they show up here')),
            TextButton(
                onPressed: () async {
                  await PhotoManager.openSetting();
                },
                child: Text(t('افتح الإعدادات', 'Open settings'))),
          ]),
        )
      else if (shown.isEmpty)
        SliverToBoxAdapter(child: Center(child: Text(t('ما في فيديوهات هون', 'No videos here'))))
      else
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          sliver: SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2, mainAxisSpacing: 12, crossAxisSpacing: 12, childAspectRatio: 1.1),
            itemCount: shown.length,
            itemBuilder: (context, i) => VideoCard(
                key: ValueKey(shown[i].id),
                video: shown[i],
                onTap: () => menu(shown[i]),
                onMenu: () => menu(shown[i])),
          ),
        ),
    ]);
  }
}

class VideoCard extends StatefulWidget {
  const VideoCard({super.key, required this.video, required this.onTap, required this.onMenu});
  final AssetEntity video;
  final VoidCallback onTap, onMenu;
  @override
  State<VideoCard> createState() => _VideoCardState();
}

class _VideoCardState extends State<VideoCard> {
  late final Future<Uint8List?> picture =
      widget.video.thumbnailDataWithSize(const ThumbnailSize(400, 300));

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onMenu,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(fit: StackFit.expand, children: [
                FutureBuilder<Uint8List?>(
                  future: picture,
                  builder: (context, snap) => snap.data == null
                      ? Container(color: card)
                      : Image.memory(snap.data!, fit: BoxFit.cover),
                ),
                PositionedDirectional(
                  top: 0,
                  end: 0,
                  child: IconButton(icon: const Icon(Icons.more_vert), onPressed: widget.onMenu),
                ),
                PositionedDirectional(
                  bottom: 6,
                  end: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    color: Colors.black54,
                    child: Text(durationText(widget.video.videoDuration),
                        style: const TextStyle(fontSize: 12)),
                  ),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 4),
          Text(widget.video.title ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
        ]),
      );
}

// Plays one video from the phone and remembers where it stopped.
class LocalPlayer extends StatefulWidget {
  const LocalPlayer({super.key, required this.file, required this.id, required this.title});
  final File file;
  final String id, title;
  @override
  State<LocalPlayer> createState() => _LocalPlayerState();
}

class _LocalPlayerState extends State<LocalPlayer> {
  late final VideoPlayerController video = VideoPlayerController.file(widget.file);
  SharedPreferences? prefs;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    open();
  }

  Future<void> open() async {
    try {
      prefs = await SharedPreferences.getInstance();
      await video.initialize();
      final at = prefs!.getInt('at_${widget.id}') ?? 0;
      if (at < video.value.duration.inMilliseconds - 5000) {
        await video.seekTo(Duration(milliseconds: at));
      }
      if (!mounted) return;
      video.addListener(refresh);
      video.play();
      setState(() {});
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (video.value.isInitialized) {
      prefs?.setInt('at_${widget.id}', video.value.position.inMilliseconds);
    }
    video.removeListener(refresh);
    video.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final value = video.value;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, title: Text(widget.title)),
      body: SafeArea(
        child: failed
            ? Center(child: Text(t('ما قدرنا نشغّل هالفيديو', "Couldn't play this video")))
            : !value.isInitialized
                ? const Center(child: CircularProgressIndicator())
                : Column(children: [
                    Expanded(
                      child: GestureDetector(
                        onTap: () => value.isPlaying ? video.pause() : video.play(),
                        child: Center(
                            child: AspectRatio(
                                aspectRatio: value.aspectRatio, child: VideoPlayer(video))),
                      ),
                    ),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: Row(children: [
                        IconButton(
                            icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
                            onPressed: () => value.isPlaying ? video.pause() : video.play()),
                        Expanded(child: VideoProgressIndicator(video, allowScrubbing: true)),
                        Padding(
                            padding: const EdgeInsets.all(10),
                            child: Text(durationText(value.position))),
                      ]),
                    ),
                  ]),
      ),
    );
  }
}
