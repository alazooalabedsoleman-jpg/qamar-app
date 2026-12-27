import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' hide ThumbnailSize;
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'main.dart';

const chunkSize = 128 * 1024;
const pieceSize = 16 * 1024;
const prerollChunks = 60; // ~7.5MB warm-up before playback starts

// Film chosen by the host, kept while the app is running.
final Map<String, String> localFilms = {};

// A video picked in the library, used instead of asking again.
String? presetFilm;

// Only copies made by the app may be deleted, never the person's own videos.
bool isOurCopy(String path) =>
    path.contains('com.qamar.watch') &&
    !path.startsWith('/storage/') &&
    !path.startsWith('/sdcard/');

const rtcConfig = <String, dynamic>{
  'iceServers': [
    {'urls': 'stun:stun.l.google.com:19302'}
  ]
};

int nowMs() => DateTime.now().millisecondsSinceEpoch;

// Turns a sharing link into one the video player can read.
String directLink(String link) {
  final uri = Uri.parse(link);
  if (uri.host.endsWith('dropbox.com')) {
    final query = Map<String, String>.from(uri.queryParameters)
      ..remove('dl')
      ..['raw'] = '1';
    return uri.replace(queryParameters: query).toString();
  }
  if (uri.host == 'drive.google.com') {
    final id = RegExp(r'/file/d/([^/]+)').firstMatch(uri.path)?.group(1) ??
        uri.queryParameters['id'];
    if (id != null) {
      return 'https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t';
    }
  }
  return link;
}

Future<RTCSessionDescription> gathered(
    RTCPeerConnection pc, RTCSessionDescription description) async {
  final done = Completer<void>();
  pc.onIceGatheringState = (state) {
    if (state == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) {
      done.complete();
    }
  };
  await pc.setLocalDescription(description);
  await done.future.timeout(const Duration(seconds: 4), onTimeout: () {});
  return (await pc.getLocalDescription())!;
}

// Host side: answers the viewer's requests for parts of the film.
class FilmSender {
  FilmSender(this.file);
  final File file;
  RTCPeerConnection? pc;
  Future<void> queue = Future.value();

  Future<String> answer(String offer) async {
    await pc?.close();
    final peer = await createPeerConnection(rtcConfig);
    pc = peer;
    peer.onDataChannel = (channel) {
      channel.onMessage = (message) {
        if (message.isBinary) return;
        final r = jsonDecode(message.text) as Map<String, dynamic>;
        queue = queue.then((_) => serve(channel, r)).catchError((_) {});
      };
    };
    await peer.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    final local = await gathered(peer, await peer.createAnswer());
    return local.sdp!;
  }

  Future<void> serve(RTCDataChannel channel, Map<String, dynamic> r) async {
    final id = r['id'] as int;
    final reader = await file.open();
    try {
      await reader.setPosition(r['off'] as int);
      final data = await reader.read(r['len'] as int);
      for (var at = 0; at < data.length; at += pieceSize) {
        final end = min(at + pieceSize, data.length);
        final packet = Uint8List(4 + end - at);
        ByteData.view(packet.buffer).setUint32(0, id);
        packet.setRange(4, packet.length, data, at);
        await channel.send(RTCDataChannelMessage.fromBinary(packet));
      }
    } finally {
      await reader.close();
    }
  }

  Future<void> close() async => pc?.close();
}

class Pending {
  Pending(this.length) : buffer = Uint8List(length);
  final int length;
  final Uint8List buffer;
  int got = 0;
  final done = Completer<Uint8List>();
}

// Viewer side: a small local web server the video player reads from.
class FilmReceiver {
  FilmReceiver(this.size);
  final int size;
  void Function(double)? onPreroll;
  RTCPeerConnection? pc;
  RTCDataChannel? channel;
  HttpServer? server;
  final ready = Completer<void>();
  final Map<int, Pending> waiting = {};
  final Map<int, Future<Uint8List>> cache = {};
  int nextId = 0;
  bool closed = false;

  Future<String> offer() async {
    final peer = await createPeerConnection(rtcConfig);
    pc = peer;
    final ch = await peer.createDataChannel('film', RTCDataChannelInit()..ordered = true);
    channel = ch;
    ch.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen && !ready.isCompleted) {
        ready.complete();
      }
    };
    ch.onMessage = (message) {
      if (!message.isBinary) return;
      final bytes = message.binary;
      final id = ByteData.sublistView(bytes, 0, 4).getUint32(0);
      final p = waiting[id];
      if (p == null) return;
      final n = bytes.length - 4;
      p.buffer.setRange(p.got, p.got + n, bytes, 4);
      p.got += n;
      if (p.got >= p.length) {
        waiting.remove(id);
        p.done.complete(p.buffer);
      }
    };
    final local = await gathered(peer, await peer.createOffer());
    return local.sdp!;
  }

  Future<void> accept(String answer) async =>
      pc?.setRemoteDescription(RTCSessionDescription(answer, 'answer'));

  Future<Uint8List> chunk(int index) {
    final known = cache.remove(index);
    if (known != null) return cache[index] = known;
    final offset = index * chunkSize;
    final length = min(chunkSize, size - offset);
    final id = nextId++;
    final p = Pending(length);
    waiting[id] = p;
    channel!.send(RTCDataChannelMessage(jsonEncode({'id': id, 'off': offset, 'len': length})));
    final future = p.done.future.timeout(const Duration(seconds: 40), onTimeout: () {
      waiting.remove(id);
      cache.remove(index);
      throw TimeoutException('film');
    });
    future.ignore();
    cache[index] = future;
    while (cache.length > 500) {
      cache.remove(cache.keys.first);
    }
    return future;
  }

  Future<Uri> start() async {
    await ready.future.timeout(const Duration(seconds: 60));
    // Warm up a buffer before playback starts, so a later network dip is absorbed
    // by data already sitting on the phone instead of stalling the player.
    final total = min(prerollChunks, (size / chunkSize).ceil());
    for (var i = 0; i < total && !closed; i++) {
      await chunk(i).timeout(const Duration(seconds: 20), onTimeout: () => Uint8List(0));
      onPreroll?.call((i + 1) / total);
    }
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server = s;
    s.listen(handle);
    return Uri.parse('http://127.0.0.1:${s.port}/film.mp4');
  }

  Future<void> handle(HttpRequest request) async {
    final response = request.response;
    try {
      var from = 0;
      var to = size - 1;
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (match != null) {
        from = int.parse(match[1]!);
        if (match[2]!.isNotEmpty) to = min(to, int.parse(match[2]!));
        response.statusCode = 206;
        response.headers.set('content-range', 'bytes $from-$to/$size');
      }
      response.headers.set('accept-ranges', 'bytes');
      response.headers.set('content-type', 'video/mp4');
      response.contentLength = to - from + 1;
      var at = from;
      while (at <= to && !closed) {
        final index = at ~/ chunkSize;
        for (var i = 1; i <= 20 && (index + i) * chunkSize < size; i++) {
          chunk(index + i);
        }
        final data = await chunk(index);
        final begin = at - index * chunkSize;
        final end = min(data.length, to - index * chunkSize + 1);
        response.add(Uint8List.sublistView(data, begin, end));
        await response.flush();
        at = index * chunkSize + end;
      }
      await response.close();
    } catch (_) {
      // The player often drops a request when the viewer seeks.
    }
  }

  Future<void> close() async {
    closed = true;
    await server?.close(force: true);
    await pc?.close();
  }
}

// One face for the two kinds of player: a film file and YouTube.
abstract class Player {
  Duration get position;
  Duration get duration;
  bool get isPlaying;
  bool get isBuffering;
  double get aspect;
  Widget view();
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration to);
  Future<void> dispose();
}

class FilePlayer extends Player {
  FilePlayer(this.c);
  final VideoPlayerController c;
  @override
  Duration get position => c.value.position;
  @override
  Duration get duration => c.value.duration;
  @override
  bool get isPlaying => c.value.isPlaying;
  @override
  bool get isBuffering => c.value.isBuffering;
  @override
  double get aspect => c.value.aspectRatio;
  @override
  Widget view() => VideoPlayer(c);
  @override
  Future<void> play() => c.play();
  @override
  Future<void> pause() => c.pause();
  @override
  Future<void> seekTo(Duration to) => c.seekTo(to);
  @override
  Future<void> dispose() => c.dispose();
}

class TubePlayer extends Player {
  TubePlayer(this.id, this.changed);
  final String id;
  final VoidCallback changed;
  final ready = Completer<void>();
  late final WebViewController web;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;
  @override
  bool isPlaying = false;
  @override
  bool isBuffering = false;
  @override
  double get aspect => 16 / 9;

  static const origin = 'https://alazooalabedsoleman-jpg.github.io';

  Future<void> initialize() async {
    web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('app', onMessageReceived: (message) {
        final m = jsonDecode(message.message) as Map<String, dynamic>;
        if (m['ready'] != null && !ready.isCompleted) ready.complete();
        if (m['error'] != null && !ready.isCompleted) ready.completeError('youtube');
        if (m['t'] != null) {
          position = Duration(milliseconds: ((m['t'] as num) * 1000).round());
          duration = Duration(milliseconds: (((m['d'] ?? 0) as num) * 1000).round());
          isPlaying = m['s'] == 1 || m['s'] == 3;
          isBuffering = m['s'] == 3;
          changed();
        }
      });
    final platform = web.platform;
    if (platform is AndroidWebViewController) {
      await platform.setMediaPlaybackRequiresUserGesture(false);
    }
    await web.loadHtmlString('''
<!DOCTYPE html>
<html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<style>html,body,#p{margin:0;width:100%;height:100%;background:#000}</style></head>
<body><div id="p"></div>
<script src="https://www.youtube.com/iframe_api"></script>
<script>
var player;
function send(x){app.postMessage(JSON.stringify(x));}
function onYouTubeIframeAPIReady(){
  player = new YT.Player('p', {width:'100%', height:'100%', videoId:'$id',
    playerVars:{playsinline:1, controls:0, rel:0, fs:0, origin:'$origin'},
    events:{
      onReady:function(){
        send({ready:1});
        setInterval(function(){
          send({t:player.getCurrentTime(), d:player.getDuration(), s:player.getPlayerState()});
        }, 500);
      },
      onError:function(e){send({error:e.data});}
    }});
}
</script></body></html>
''', baseUrl: '$origin/');
    await ready.future.timeout(const Duration(seconds: 45));
  }

  @override
  Widget view() => WebViewWidget(controller: web);
  @override
  Future<void> play() {
    isPlaying = true;
    return web.runJavaScript('player.playVideo()');
  }

  @override
  Future<void> pause() {
    isPlaying = false;
    return web.runJavaScript('player.pauseVideo()');
  }

  @override
  Future<void> seekTo(Duration to) {
    position = to;
    return web.runJavaScript('player.seekTo(${to.inMilliseconds / 1000}, true)');
  }

  @override
  Future<void> dispose() async {
    try {
      await web.loadHtmlString('');
    } catch (_) {}
  }
}

String? youtubeId(String link) =>
    RegExp(r'(?:youtu\.be/|[?&]v=|shorts/|live/|embed/)([A-Za-z0-9_-]{11})')
        .firstMatch(link)
        ?.group(1);

const panel = Color(0xFF1E2250);

// Twinkling stars behind the main card.
class Stars extends StatefulWidget {
  const Stars({super.key});
  @override
  State<Stars> createState() => _StarsState();
}

class _StarsState extends State<Stars> with SingleTickerProviderStateMixin {
  late final AnimationController clock =
      AnimationController(vsync: this, duration: const Duration(seconds: 4))..repeat();

  @override
  void dispose() {
    clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(painter: StarPainter(clock));
}

class StarPainter extends CustomPainter {
  StarPainter(this.clock) : super(repaint: clock);
  final Animation<double> clock;

  @override
  void paint(Canvas canvas, Size size) {
    final random = Random(7);
    for (var i = 0; i < 90; i++) {
      final at = Offset(random.nextDouble() * size.width, random.nextDouble() * size.height);
      // Each star moves and twinkles to its own fast rhythm so the field feels lively.
      final speed = 1.2 + random.nextDouble() * 2.6;
      final phase = random.nextDouble() * 2 * pi;
      final twinkle = (sin(clock.value * 2 * pi * speed + phase) + 1) / 2;
      final glow = pow(twinkle, 2).toDouble();
      final driftY = sin(clock.value * 2 * pi * 0.6 + phase) * 7;
      final driftX = cos(clock.value * 2 * pi * 0.4 + phase) * 5;
      final radius = 0.6 + random.nextDouble() * 1.8;
      canvas.drawCircle(
        at + Offset(driftX, driftY),
        radius + glow * 1.8,
        Paint()
          ..color = moon.withAlpha((20 + 215 * glow).round())
          ..maskFilter = glow > 0.5
              ? const MaskFilter.blur(BlurStyle.normal, 1.6)
              : null,
      );
      // Occasional brighter flare on the most lit-up stars for extra sparkle.
      if (glow > 0.92) {
        canvas.drawCircle(at + Offset(driftX, driftY), radius + 3.2,
            Paint()..color = Colors.white.withAlpha(((glow - 0.92) * 12 * 255).round().clamp(0, 140)));
      }
    }
  }

  @override
  bool shouldRepaint(StarPainter old) => false;
}

// A large tappable card with an icon, a title and one line under it.
Widget optionCard(IconData icon, String title, String text, VoidCallback onTap) => Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: panel,
        borderRadius: BorderRadius.circular(22),
        child: InkWell(
          borderRadius: BorderRadius.circular(22),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration:
                    BoxDecoration(color: night, borderRadius: BorderRadius.circular(16)),
                child: Icon(icon, color: moon, size: 28),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title,
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  Text(text, style: const TextStyle(color: Colors.white60)),
                ]),
              ),
              const Icon(Icons.arrow_forward, color: Colors.white38),
            ]),
          ),
        ),
      ),
    );

class WatchTab extends StatelessWidget {
  const WatchTab({super.key, required this.uid, required this.myName, required this.links});
  final String uid, myName;
  final List<Link> links;

  List<Link> get friends => links.where((l) => l.data['status'] == 'accepted').toList();

  void open(BuildContext context, String id, String name, bool code, [String? start]) =>
      Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => WatchPage(
                  pair: id,
                  me: uid,
                  name: name,
                  myName: myName,
                  code: code,
                  start: start,
                  links: links)));

  Future<void> createRoom(BuildContext context, [String? start]) async {
    const letters = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final random = Random.secure();
    final code = List.generate(6, (_) => letters[random.nextInt(letters.length)]).join();
    try {
      await db.doc('codes/$code').set({'owner': uid});
      if (context.mounted) open(context, code, code, true, start);
    } catch (_) {
      if (context.mounted) say(context, t('ما زبط. تأكد من نشر القواعد الجديدة', 'Something went wrong. Make sure the new rules are published'));
    }
  }

  Future<void> joinRoom(BuildContext context) async {
    var typed = '';
    final code = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(t('رمز الدعوة', 'Invite code')),
        content: TextField(
          textDirection: TextDirection.ltr,
          textCapitalization: TextCapitalization.characters,
          maxLength: 6,
          onChanged: (value) => typed = value,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(t('إلغاء', 'Cancel'))),
          TextButton(
              onPressed: () => Navigator.pop(dialog, typed.trim().toUpperCase()),
              child: Text(t('دخول', 'Join'))),
        ],
      ),
    );
    if (code == null || !context.mounted) return;
    if (!RegExp(r'^[A-Z0-9]{6}$').hasMatch(code)) {
      say(context, t('الرمز 6 أحرف وأرقام', 'The code is 6 letters/numbers'));
      return;
    }
    try {
      final room = await db.doc('codes/$code').get();
      if (!context.mounted) return;
      if (room.exists) {
        open(context, code, code, true);
      } else {
        say(context, t('ما في غرفة بهالرمز', 'No room with that code'));
      }
    } catch (_) {
      if (context.mounted) say(context, t('ما زبط الدخول', 'Could not join'));
    }
  }

  // Duo watch: pick the video first, then land on the same invite screen as a
  // group room (link / code / invite a friend in-app) so the host can bring a
  // specific friend in before anyone presses play.
  Future<void> duo(BuildContext context) async {
    await createRoom(context, 'ask');
  }

  Future<void> startParty(BuildContext context) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: card,
      builder: (sheet) {
        void pick(String value) => Navigator.pop(sheet, value);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(children: [
              const Icon(Icons.nightlight_round, color: moon, size: 48),
              Text(t('ابدأ سهرة', 'Start a watch party'),
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900)),
              const SizedBox(height: 16),
              optionCard(Icons.video_call_outlined, t('سهرة ثنائية', 'Duo watch'),
                  t('ابعت فيلم من موبايلك لصديق واحد', 'Stream a film from your phone to one friend'), () => pick('duo')),
              optionCard(Icons.groups_outlined, t('غرفة جماعية', 'Group room'), t('غرفة برمز دعوة لكل الشلة', 'A room with an invite code for the whole group'),
                  () => pick('group')),
              optionCard(Icons.link, t('مشاهدة عبر رابط', 'Watch via link'), 'MP4, HLS, Drive, YouTube',
                  () => pick('link')),
              optionCard(Icons.folder_shared_outlined, t('ملف عند الكل', 'Everyone has the file'),
                  t('كل واحد عنده نفس الفيلم، بلا استهلاك نت', 'Everyone already has the film, no data used'), () => pick('local')),
              optionCard(Icons.cloud_upload_outlined, t('رفع فيلم', 'Upload a film'), t('بترفعه مرة وبتحضروه سوا', 'Upload it once and watch together'),
                  () => pick('upload')),
            ]),
          ),
        );
      },
    );
    if (choice == null || !context.mounted) return;
    if (choice == 'duo') {
      await duo(context);
    } else {
      await createRoom(context, choice == 'group' ? null : choice);
    }
  }

  Widget source(IconData icon, String title, String text, VoidCallback onTap) => Padding(
        padding: const EdgeInsetsDirectional.only(end: 10),
        child: Material(
          color: card,
          borderRadius: BorderRadius.circular(20),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Container(
              width: 170,
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(icon, color: moon),
                const Spacer(),
                Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
                Text(text, style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ]),
            ),
          ),
        ),
      );

  // Tapping "from your phone" jumps straight to the phone-video grid; tapping
  // "YouTube / Drive" jumps straight to the link sheet, with a room created
  // to hold whichever is picked.
  Future<void> pickFromHome(BuildContext context) async {
    final asset = await pickPhoneVideo(context);
    if (asset == null || !context.mounted) return;
    final file = await asset.file;
    if (file == null) return;
    presetFilm = file.path;
    await createRoom(context, 'stream');
  }

  @override
  Widget build(BuildContext context) {
    return ListView(padding: const EdgeInsets.all(16), children: [
      Text(t('غرفة السهرة', 'Watch Party'), style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900)),
      const SizedBox(height: 14),
      ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: Container(
          color: card,
          child: Stack(children: [
            const Positioned.fill(child: Stars()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 36),
              child: Center(
                child: Column(children: [
                  Text(t('يلا نسهر سوا', "Let's watch together"),
                      style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900)),
                  const SizedBox(height: 6),
                  Text(t('القمر طالع، ناقصنا الفيلم', 'The moon is up, just need a film'),
                      style: TextStyle(color: Colors.white60)),
                  const SizedBox(height: 22),
                  FilledButton(
                    style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 18)),
                    onPressed: () => startParty(context),
                    child: Text('${t('ابدأ سهرة', 'Start a party')} ✨',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ),
      const SizedBox(height: 18),
      Text(t('من وين فيكم تشاهدوا', 'Where would you like to watch from'), style: TextStyle(color: Colors.white60)),
      const SizedBox(height: 8),
      SizedBox(
        height: 120,
        child: ListView(scrollDirection: Axis.horizontal, children: [
          source(Icons.folder_outlined, t('من موبايلك', 'From your phone'),
              t('بث أو ملف عند الكل', 'Stream or shared file'), () => pickFromHome(context)),
          source(Icons.smart_display_outlined, 'YouTube / Drive', t('روابط عامة', 'Public links'),
              () => createRoom(context, 'link')),
        ]),
      ),
      const SizedBox(height: 10),
      TextButton.icon(
          onPressed: () => joinRoom(context),
          icon: const Icon(Icons.key),
          label: Text(t('معك رمز دعوة؟ ادخل من هون', 'Have an invite code? Enter it here'))),
      const SizedBox(height: 14),
      StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: db.collection('codes').where('members', arrayContains: uid).snapshots(),
        builder: (context, snap) {
          final rooms = snap.data?.docs ?? [];
          if (rooms.isEmpty) return const SizedBox.shrink();
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(t('غرفك المفتوحة حالياً', 'Your open rooms'),
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: moon)),
            const SizedBox(height: 8),
            for (final r in rooms)
              Card(
                color: card,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                child: ListTile(
                  leading: const Icon(Icons.door_back_door_outlined, color: moon),
                  title: Text('${t('غرفة', 'Room')} ${r.id}'),
                  trailing: const Icon(Icons.login, color: moon),
                  onTap: () => open(context, r.id, r.id, true),
                ),
              ),
            const SizedBox(height: 10),
          ]);
        },
      ),
      TextButton.icon(
          onPressed: () => Navigator.push(
              context, MaterialPageRoute(builder: (_) => FriendsPage(uid: uid))),
          icon: const Icon(Icons.group_outlined),
          label: Text(t('الأصدقاء', 'Friends'))),
      if (friends.isNotEmpty) ...[
        const SizedBox(height: 10),
        Text(t('سهراتك مع أصدقائك', 'Your parties with friends'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: moon)),
        const SizedBox(height: 8),
        for (final l in friends)
          UserTile(
            key: ValueKey(l.id),
            uid: l.other(uid),
            actions: const [Icon(Icons.play_circle_outline, color: moon, size: 32)],
            onTap: (name) => open(context, l.id, name, false),
          ),
      ],
    ]);
  }
}

class WatchPage extends StatefulWidget {
  const WatchPage(
      {super.key,
      required this.pair,
      required this.me,
      required this.name,
      required this.myName,
      required this.code,
      this.start,
      this.links = const []});
  final String pair, me, name, myName;
  final bool code;
  // What the person picked before the room opened.
  final String? start;
  final List<Link> links;
  @override
  State<WatchPage> createState() => _WatchPageState();
}

class _WatchPageState extends State<WatchPage> {
  late final DocumentReference<Map<String, dynamic>> room = 
      db.doc('${widget.code ? 'codes' : 'watch'}/${widget.pair}');
  late final String chatPath =
      widget.code ? 'codes/${widget.pair}/m' : 'friends/${widget.pair}/m';
  late final Stream<QuerySnapshot<Map<String, dynamic>>> messages = db
      .collection(chatPath)
      .orderBy('at', descending: true)
      .limit(30)
      .snapshots();
  final text = TextEditingController();
  StreamSubscription? sub;
  Timer? beat;
  Map<String, dynamic>? data;
  Player? video;
  FilmSender? sender;
  FilmReceiver? receiver;
  int? session;
  int lastSeq = 0;
  int? conn;
  int? handled;
  String status = '';
  double? progress;
  bool busy = false;
  bool full = false;
  bool downloading = false;
  bool started = false;
  double? downloaded;
  bool showControls = true;
  Timer? hideTimer;
  int lastBubbleAt = 0;
  String? bubbleText;
  Timer? bubbleTimer;

  bool get isHost => data?['host'] == widget.me;
  bool get canChoose => !widget.code || data?['owner'] == widget.me;
  List<String> get viewers => (data?['viewers'] as List?)?.cast<String>() ?? const [];
  List<String>? lastViewers;

  @override
  void initState() {
    super.initState();
    openChat = widget.pair;
    WakelockPlus.enable();
    unawaited(room
        .update({'viewers': FieldValue.arrayUnion([widget.me]), 'members': FieldValue.arrayUnion([widget.me])})
        .catchError((_) {}));
    sub = room.snapshots().listen(changed, onError: (_) {
      if (mounted) setState(() => status = t('ما في صلاحية. تأكد من نشر القواعد الجديدة', 'No permission. Make sure the new rules are published'));
    });
    beat = Timer.periodic(const Duration(seconds: 5), (_) {
      if (isHost && video?.isPlaying == true) publish();
    });
    messages.listen((snap) {
      if (!mounted || snap.docs.isEmpty) return;
      final m = snap.docs.first.data();
      final at = (m['at'] as num?)?.toInt() ?? 0;
      final text = '${m['text'] ?? ''}';
      if (text.isEmpty || m['from'] == widget.me || at <= lastBubbleAt) return;
      lastBubbleAt = at;
      final who = '${m['name'] ?? widget.name}';
      bubbleTimer?.cancel();
      setState(() => bubbleText = '$who: $text');
      bubbleTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => bubbleText = null);
      });
    });
  }

  @override
  void dispose() {
    openChat = null;
    WakelockPlus.disable();
    unawaited(room.update({'viewers': FieldValue.arrayRemove([widget.me])}).catchError((_) {}));
    sub?.cancel();
    beat?.cancel();
    hideTimer?.cancel();
    bubbleTimer?.cancel();
    video?.dispose();
    sender?.close();
    receiver?.close();
    text.dispose();
    SystemChrome.setPreferredOrientations([]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Future<void> showViewers() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(16),
          children: [
            Text(t('المشاهدين الآن', 'Currently watching'),
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            for (final uid in viewers)
              FutureBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                future: db.doc('users/$uid').get(),
                builder: (context, snap) {
                  final u = snap.data?.data();
                  return ListTile(
                    leading: avatar(u?['photo'], 20),
                    title: Text(uid == widget.me
                        ? t('أنت', 'You')
                        : '${u?['name'] ?? '...'}'),
                    trailing: uid == data?['host']
                        ? Icon(Icons.star, color: moon, size: 18)
                        : null,
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  String copyPath(Object? id) => '${Directory.systemTemp.path}/film_${widget.pair}_$id.mp4';

  // Removes downloaded copies of earlier films.
  void cleanCopies() {
    try {
      for (final f in Directory.systemTemp.listSync()) {
        final name = f.uri.pathSegments.last;
        if (f is File && name.startsWith('film_${widget.pair}_')) f.deleteSync();
      }
    } catch (_) {}
  }

  bool get canDownload {
    final d = data;
    if (d == null || (d['mode'] != 'upload' && d['mode'] != 'link')) return false;
    if ('${d['url']}'.contains('.m3u8')) return false;
    return !File(copyPath(d['session'])).existsSync();
  }

  Future<void> download() async {
    final d = data!;
    final target = copyPath(d['session']);
    final part = File('$target.part');
    final client = HttpClient();
    IOSink? sink;
    setState(() {
      downloading = true;
      downloaded = null;
    });
    try {
      final request = await client.getUrl(Uri.parse(d['url'] as String));
      final response = await request.close();
      if (response.statusCode != 200 || response.headers.contentType?.mimeType == 'text/html') {
        throw const HttpException('not a video');
      }
      final total = response.contentLength;
      var got = 0;
      var shown = 0;
      sink = part.openWrite();
      await for (final bytes in response.timeout(const Duration(seconds: 60))) {
        if (!mounted || data?['session'] != d['session']) throw const HttpException('stopped');
        sink.add(bytes);
        await sink.flush();
        got += bytes.length;
        if (total > 0 && got * 100 ~/ total != shown) {
          shown = got * 100 ~/ total;
          setState(() => downloaded = got / total);
        }
      }
      await sink.close();
      sink = null;
      if (total > 0 && got != total) throw const HttpException('incomplete');
      await part.rename(target);
      if (!mounted) return;
      say(context, t('نزل الفيلم، صار فيكم تحضروه بدون تقطيع', 'The film downloaded, you can now watch it without stutter'));
      final stopped = stopPlayer();
      session = d['session'] as int?;
      await stopped;
      await startPlayer(data ?? d);
    } catch (_) {
      if (mounted) say(context, t('ما زبط التنزيل، جرّب مرة تانية', 'Download failed, try again'));
    } finally {
      client.close(force: true);
      try {
        await sink?.close();
        if (await part.exists()) await part.delete();
      } catch (_) {}
      if (mounted) setState(() => downloading = false);
    }
  }

  Widget downloadBar() {
    if (downloading) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: Column(children: [
          LinearProgressIndicator(value: downloaded),
          Text(downloaded == null
              ? t('عم ينزل... خليك بالصفحة', 'Downloading... stay on this page')
              : t('عم ينزل ${(downloaded! * 100).round()}% ، خليك بالصفحة',
                  'Downloading ${(downloaded! * 100).round()}%... stay on this page')),
        ]),
      );
    }
    if (!canDownload) return const SizedBox.shrink();
    return TextButton.icon(
        onPressed: download,
        icon: const Icon(Icons.download),
        label: Text(t('تنزيل قبل المشاهدة (بدون تقطيع)', 'Download before watching (no stutter)')));
  }

  Future<void> changed(DocumentSnapshot<Map<String, dynamic>> snap) async {
    if (!mounted) return;
    final d = snap.data();
    final nowViewers = (d?['viewers'] as List?)?.cast<String>() ?? const <String>[];
    final before = lastViewers;
    if (before != null) {
      for (final uid in before) {
        if (uid != widget.me && !nowViewers.contains(uid)) {
          unawaited(db.doc('users/$uid').get().then((u) {
            if (!mounted) return;
            final n = u.data()?['name'] ?? t('صاحبك', 'Your friend');
            say(context, t('$n غادر السهرة', '$n left the party'));
          }).catchError((_) {}));
        }
      }
    }
    lastViewers = nowViewers;
    setState(() => data = d);
    if (!started) {
      started = true;
      final start = widget.start;
      if (start == 'ask' && canChoose && d?['mode'] == null) {
        unawaited(chooseSource());
      } else if (start != null && canChoose && d?['mode'] == null) {
        unawaited(act(start));
      } else {
        presetFilm = null;
      }
    }
    if (d == null || d['mode'] == null) {
      cleanCopies();
      await stopPlayer();
      return;
    }
    if (d['session'] != session) {
      final stopped = stopPlayer();
      session = d['session'] as int?;
      await stopped;
      await startPlayer(d);
    }
    if (d['mode'] == 'stream' &&
        d['host'] == widget.me &&
        sender != null &&
        d['offer'] != null &&
        d['conn'] != handled) {
      handled = d['conn'] as int?;
      try {
        final sdp = await sender!.answer(d['offer'] as String);
        await room.update({'answer': sdp, 'answerFor': handled});
      } catch (_) {
        if (mounted) setState(() => status = t('ما زبط الاتصال', 'Connection failed'));
      }
    }
    if (receiver != null && d['answer'] != null && d['answerFor'] == conn && conn != null) {
      conn = null;
      await receiver!.accept(d['answer'] as String);
    }
    apply();
  }

  Future<void> stopPlayer() async {
    final oldVideo = video;
    final oldSender = sender;
    final oldReceiver = receiver;
    video = null;
    sender = null;
    receiver = null;
    session = null;
    conn = null;
    handled = null;
    status = '';
    if (mounted) setState(() {});
    await oldSender?.close();
    await oldReceiver?.close();
    await oldVideo?.dispose();
  }

  Future<void> startPlayer(Map<String, dynamic> d) async {
    final mine = session;
    void refresh() {
      if (mounted) setState(() {});
    }

    try {
      Player player;
      if (d['mode'] == 'youtube') {
        final tube = TubePlayer(d['video'] as String, refresh);
        player = tube;
        setState(() {
          status = t('عم يحمّل يوتيوب...', 'Loading YouTube...');
        });
        // The web view has to be on screen for YouTube to start.
        final starting = tube.initialize();
        setState(() => video = tube);
        await starting;
        if (!mounted || mine != session) return;
      } else {
        VideoPlayerController controller;
        if (d['mode'] == 'local') {
          final path = localFilms[widget.pair];
          if (path == null || !File(path).existsSync()) {
            setState(() => status = t('اختار نفس الفيلم من موبايلك', 'Pick the same film from your phone'));
            return;
          }
        }
        final copy = File(copyPath(d['session']));
        if ((d['mode'] == 'upload' || d['mode'] == 'link') && copy.existsSync()) {
          controller = VideoPlayerController.file(copy);
        } else if (d['mode'] == 'upload' || d['mode'] == 'link') {
          controller = VideoPlayerController.networkUrl(Uri.parse(d['url'] as String));
        } else if (d['mode'] == 'local') {
          controller = VideoPlayerController.file(File(localFilms[widget.pair]!));
        } else if (d['host'] == widget.me) {
          final path = localFilms[widget.pair];
          if (path == null || !File(path).existsSync()) {
            setState(() => status = t('اختار الفيلم من جديد', 'Pick the film again'));
            return;
          }
          sender = FilmSender(File(path));
          controller = VideoPlayerController.file(File(path));
        } else {
          setState(() => status = t('عم نتصل بموبايل صاحب الفيلم... لازم يكون فاتح الصفحة', "Connecting to the owner's phone... they need the page open"));
          final r = FilmReceiver(d['size'] as int);
          receiver = r;
          r.onPreroll = (p) {
            if (mounted) {
              setState(() => status =
                  t('عم يخزّن مؤقتاً... ${(p * 100).round()}%', 'Buffering... ${(p * 100).round()}%'));
            }
          };
          final sdp = await r.offer();
          conn = nowMs();
          await room.update({'offer': sdp, 'conn': conn, 'answer': null});
          final uri = await r.start();
          if (!mounted || mine != session) return;
          controller = VideoPlayerController.networkUrl(uri);
        }
        setState(() => status = t('عم يحمّل الفيلم...', 'Loading the film...'));
        await controller.initialize();
        if (!mounted || mine != session) {
          await controller.dispose();
          return;
        }
        controller.addListener(refresh);
        player = FilePlayer(controller);
      }
      setState(() {
        video = player;
        status = '';
      });
      lastSeq = 0;
      apply();
    } catch (_) {
      if (mounted && mine == session) {
        setState(() {
          video = null;
          status = t('ما زبط التشغيل. تأكدوا من النت، وإنو الرابط لملف فيديو مو لصفحة موقع',
              'Playback failed. Check your internet, and that the link is a video file, not a web page');
        });
      }
    }
  }

  // Follow what the other side did.
  void apply() {
    final d = data;
    final v = video;
    if (d == null || v == null) return;
    if (v is TubePlayer && !v.ready.isCompleted) return;
    final seq = d['seq'] as int? ?? 0;
    final first = lastSeq == 0;
    if (seq == lastSeq || (!first && d['by'] == widget.me)) return;
    lastSeq = seq;
    final target = Duration(milliseconds: d['position'] as int? ?? 0);
    final playing = d['playing'] == true;
    final gap = (v.position - target).inMilliseconds.abs();
    final changedState = playing != v.isPlaying;
    if (first || (changedState && gap > 700) || (gap > 3000 && !v.isBuffering)) {
      v.seekTo(target);
    }
    playing ? v.play() : v.pause();
  }

  Future<void> publish({Duration? position, bool? playing}) async {
    final v = video;
    if (v == null) return;
    if (v is TubePlayer && !v.ready.isCompleted) return;
    try {
      await room.update({
        'position': (position ?? v.position).inMilliseconds,
        'playing': playing ?? v.isPlaying,
        'by': widget.me,
        'seq': nowMs(),
      });
    } catch (_) {}
  }

  void toggle() {
    final v = video!;
    final play = !v.isPlaying;
    play ? v.play() : v.pause();
    publish(playing: play);
  }

  void seek(Duration to) {
    final v = video!;
    final length = v.duration;
    final target = to < Duration.zero ? Duration.zero : (length > Duration.zero && to > length ? length : to);
    v.seekTo(target);
    publish(position: target);
  }

  Future<String?> pickFilm() async {
    final preset = presetFilm;
    if (preset != null) {
      presetFilm = null;
      return preset;
    }
    final asset = await pickPhoneVideo(context);
    if (asset == null || !mounted) return null;
    setState(() {
      busy = true;
      status = t('عم جهّز الفيلم... الملف الكبير بدو وقت', 'Preparing the film... a large file takes time');
    });
    final file = await asset.file;
    if (mounted) {
      setState(() {
        busy = false;
        status = '';
      });
    }
    return file?.path;
  }

  Future<void> create(Map<String, dynamic> content) async {
    await room.set({
      if (widget.code) 'owner': widget.me,
      'host': widget.me,
      'playing': false,
      'position': 0,
      'by': widget.me,
      'seq': nowMs(),
      'session': nowMs(),
      ...content,
    });
    if (widget.code) return;
    final now = nowMs();
    await db
        .collection('friends/${widget.pair}/m')
        .add({'from': widget.me, 'text': t('🎬 يلا نحضر! افتح تبويب المشاهدة', "🎬 Let's watch! Open the Watch tab"), 'at': now});
    await db.doc('friends/${widget.pair}').update({'lastBy': widget.me, 'lastAt': now});
  }

  Future<void> streamFilm() async {
    try {
      final path = await pickFilm();
      if (path == null || !mounted) return;
      final size = await File(path).length();
      localFilms[widget.pair] = path;
      await removeUpload();
      await create({'mode': 'stream', 'size': size});
    } catch (_) {
      if (mounted) say(context, t('ما زبطت العملية', 'That did not work'));
    }
  }

  Future<void> uploadFilm() async {
    try {
      final path = await pickFilm();
      if (path == null || !mounted) return;
      final file = File(path);
      if (await file.length() > 2 * 1024 * 1024 * 1024) {
        if (mounted) say(context, t('الفيلم أكبر من 2GB', 'The film is bigger than 2GB'));
        return;
      }
      final target = 'films/${widget.me}/${widget.pair}.mp4';
      setState(() {
        busy = true;
        progress = 0;
      });
      final ref = FirebaseStorage.instance.ref(target);
      final task = ref.putFile(file, SettableMetadata(contentType: 'video/mp4'));
      final watching = task.snapshotEvents.listen((s) {
        if (mounted && s.totalBytes > 0) {
          setState(() => progress = s.bytesTransferred / s.totalBytes);
        }
      }, onError: (_) {});
      try {
        await task;
      } finally {
        await watching.cancel();
      }
      await create({'mode': 'upload', 'url': await ref.getDownloadURL(), 'path': target});
      if (isOurCopy(file.path)) await file.delete();
    } catch (_) {
      if (mounted) say(context, t('ما زبط الرفع. تأكد إنو Storage مفعّل ومنشورة قواعده', 'Upload failed. Make sure Storage is enabled and its rules are published'));
    }
    if (mounted) {
      setState(() {
        busy = false;
        progress = null;
      });
    }
  }

  Future<void> localFilm() async {
    try {
      final path = await pickFilm();
      if (path == null || !mounted) return;
      final size = await File(path).length();
      localFilms[widget.pair] = path;
      await removeUpload();
      await create({'mode': 'local', 'size': size});
    } catch (_) {
      if (mounted) say(context, t('ما زبطت العملية', 'That did not work'));
    }
  }

  // Someone else chose "everyone has the file": pick this phone's copy.
  Future<void> pickMine() async {
    final d = data;
    if (d == null) return;
    try {
      final path = await pickFilm();
      if (path == null || !mounted) return;
      final size = await File(path).length();
      if (!mounted) return;
      if (size != d['size']) {
        say(context,
            t('انتبه: ملفك مو نفس حجم ملف صاحب الغرفة', "Heads up: your file isn't the same size as the room owner's"));
      }
      localFilms[widget.pair] = path;
      final stopped = stopPlayer();
      session = d['session'] as int?;
      await stopped;
      await startPlayer(data ?? d);
    } catch (_) {
      if (mounted) say(context, t('ما زبط اختيار الملف', 'Could not pick the file'));
    }
  }

  Future<void> linkFilm() async {
    var typed = '';
    final link = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: card,
      builder: (sheet) => Padding(
        padding: EdgeInsets.only(
            left: 20, right: 20, bottom: MediaQuery.of(sheet).viewInsets.bottom + 20),
        child: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              IconButton(
                  onPressed: () => Navigator.pop(sheet),
                  icon: const Icon(Icons.arrow_back)),
              Expanded(
                child: Text(t('مشاهدة عبر رابط', 'Watch via link'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              ),
              const SizedBox(width: 48),
            ]),
            const SizedBox(height: 8),
            Text(t('حط رابط فيديو من موقع، Drive، أو يوتيوب. بتزامن المشاهدة لكل الغرفة.', 'Paste a video link from a site, Drive, or YouTube. It syncs for the whole room.'),
                textAlign: TextAlign.center, style: TextStyle(color: Colors.white60)),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(child: linkSourceCard(Icons.smart_display_outlined, 'YouTube')),
              const SizedBox(width: 10),
              Expanded(child: linkSourceCard(Icons.folder_outlined, 'Drive')),
              const SizedBox(width: 10),
              Expanded(child: linkSourceCard(Icons.link, t('مباشر', 'Direct'))),
            ]),
            const SizedBox(height: 16),
            TextField(
              keyboardType: TextInputType.url,
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.right,
              onChanged: (value) => typed = value,
              decoration: const InputDecoration(hintText: 'https://'),
            ),
            const SizedBox(height: 16),
            mainButton(t('تشغيل', 'Play'), () => Navigator.pop(sheet, typed.trim())),
          ]),
        ),
      ),
    );
    if (link == null || !mounted) return;
    final uri = Uri.tryParse(link);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      say(context, t('الرابط لازم يبدأ بـ https://', 'The link must start with https://'));
      return;
    }
    final youtube = uri.host.endsWith('youtube.com') || uri.host == 'youtu.be';
    final video = youtube ? youtubeId(link) : null;
    if (youtube && video == null) {
      say(context, t('انسخ رابط الفيديو نفسه من يوتيوب', 'Copy the actual video link from YouTube'));
      return;
    }
    try {
      await removeUpload();
      await create(video != null
          ? {'mode': 'youtube', 'video': video}
          : {'mode': 'link', 'url': directLink(link)});
    } catch (_) {
      if (mounted) say(context, t('ما زبطت العملية', 'That did not work'));
    }
  }

  Widget linkSourceCard(IconData icon, String title) => Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(color: night, borderRadius: BorderRadius.circular(16)),
        child: Column(children: [
          Icon(icon, color: moon),
          const SizedBox(height: 6),
          Text(title, style: const TextStyle(fontSize: 12)),
        ]),
      );

  Future<void> chooseSource() async {
    final sources = [
      (Icons.phone_iphone, '📱', t('بث من موبايلي', 'Stream from my phone'), t('عرض مباشر لحظي لصديقك', 'A live stream for your friend')),
      (Icons.cloud_upload_outlined, '☁️', t('رفع فيلم', 'Upload a film'), t('بترفعه مرة وبتحضروه سوا', 'Upload it once and watch together')),
      (Icons.link, '🔗', t('مشاهدة عبر رابط', 'Watch via link'), 'MP4, HLS, Drive, YouTube'),
      (Icons.folder_shared_outlined, '🗂️', t('ملف عند الكل', 'Everyone has the file'), t('كل واحد عنده نفس الفيلم', 'Everyone already has the film')),
    ];
    final values = ['stream', 'upload', 'link', 'local'];
    final source = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: card,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(children: [
            const Icon(Icons.movie_creation_outlined, color: moon, size: 42),
            Text(t('اختار من وين تشاهدوا', 'Choose where to watch from'),
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900)),
            const SizedBox(height: 14),
            for (var i = 0; i < sources.length; i++)
              optionCard(sources[i].$1, sources[i].$3, sources[i].$4,
                  () => Navigator.pop(sheet, values[i])),
          ]),
        ),
      ),
    );
    if (source == null || !mounted) return;
    await act(source);
  }

  Future<void> act(String source) async {
    if (source == 'stream') {
      await streamFilm();
    } else if (source == 'upload') {
      await uploadFilm();
    } else if (source == 'local') {
      await localFilm();
    } else {
      await linkFilm();
    }
  }

  Future<void> removeUpload() async {
    final path = data?['path'];
    if (path is String && isHost) {
      try {
        await FirebaseStorage.instance.ref(path).delete();
      } on FirebaseException catch (e) {
        if (e.code != 'object-not-found') rethrow;
      }
    }
  }

  Future<void> end() async {
    try {
      await removeUpload();
      final path = localFilms.remove(widget.pair);
      if (widget.code) {
        await room.set({'owner': widget.me});
      } else {
        await room.delete();
      }
      if (path != null && isOurCopy(path)) await File(path).delete();
    } catch (_) {
      if (mounted) say(context, t('ما انحذف، جرّب مرة تانية', 'Could not delete, try again'));
    }
  }

  void fullScreen(bool on) {
    setState(() => full = on);
    SystemChrome.setPreferredOrientations(
        on ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : []);
    SystemChrome.setEnabledSystemUIMode(
        on ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
  }

  Future<void> send(String value) async {
    if (value.trim().isEmpty) return;
    text.clear();
    final now = nowMs();
    try {
      await db
          .collection(chatPath)
          .add({'from': widget.me, 'name': widget.myName, 'text': value.trim(), 'at': now});
      if (!widget.code) {
        await db.doc('friends/${widget.pair}').update({'lastBy': widget.me, 'lastAt': now});
      }
    } catch (_) {
      if (mounted) say(context, t('ما انبعتت الرسالة', 'The message was not sent'));
    }
  }

  String clock(Duration d) {
    final s = d.inSeconds;
    final rest = '${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
    return s >= 3600 ? '${s ~/ 3600}:$rest' : rest;
  }

  void revealControls() {
    hideTimer?.cancel();
    setState(() => showControls = true);
    hideTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => showControls = false);
    });
  }

  void toggleControls() {
    if (showControls) {
      hideTimer?.cancel();
      setState(() => showControls = false);
    } else {
      revealControls();
    }
  }

  void nudge(bool forward) {
    if (!isHost) return;
    final v = video!;
    seek(v.position + Duration(seconds: forward ? 3 : -3));
  }

  Widget player() {
    final v = video!;
    final position = v.position;
    final length = v.duration;
    final screen = GestureDetector(
      onTap: toggleControls,
      child: Stack(alignment: Alignment.center, children: [
        Container(color: Colors.black),
        Center(child: AspectRatio(aspectRatio: v.aspect, child: v.view())),
        if (v.isBuffering) const CircularProgressIndicator(),
        // Left half: seek back. Right half: seek forward. Host only.
        Row(children: [
          Expanded(
            child: GestureDetector(
                onDoubleTap: () => nudge(false), behavior: HitTestBehavior.translucent),
          ),
          Expanded(
            child: GestureDetector(
                onDoubleTap: () => nudge(true), behavior: HitTestBehavior.translucent),
          ),
        ]),
        if (bubbleText != null)
          Positioned(
            top: 14,
            right: 14,
            child: AnimatedOpacity(
              opacity: bubbleText == null ? 0 : 1,
              duration: const Duration(milliseconds: 250),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                      color: Colors.black.withAlpha(128), borderRadius: BorderRadius.circular(14)),
                  child: Text(bubbleText!,
                      maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13)),
                ),
              ),
            ),
          ),
      ]),
    );
    final controls = AnimatedOpacity(
      opacity: showControls ? 1 : 0,
      duration: const Duration(milliseconds: 200),
      child: IgnorePointer(
        ignoring: !showControls,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Row(children: [
            IconButton(
                icon: const Icon(Icons.replay_10),
                onPressed: () => seek(position - const Duration(seconds: 10))),
            IconButton(
                icon: Icon(v.isPlaying ? Icons.pause : Icons.play_arrow), onPressed: toggle),
            IconButton(
                icon: const Icon(Icons.forward_10),
                onPressed: () => seek(position + const Duration(seconds: 10))),
            Expanded(
              child: Slider(
                value: min(position.inMilliseconds, length.inMilliseconds).toDouble(),
                max: max(1, length.inMilliseconds).toDouble(),
                onChanged: (x) => v.seekTo(Duration(milliseconds: x.round())),
                onChangeEnd: (x) => seek(Duration(milliseconds: x.round())),
              ),
            ),
            Text(clock(position), style: const TextStyle(fontSize: 12)),
            IconButton(
                icon: Icon(full ? Icons.fullscreen_exit : Icons.fullscreen),
                onPressed: () => fullScreen(!full)),
          ]),
        ),
      ),
    );
    if (full) {
      return Column(children: [Expanded(child: screen), controls]);
    }
    return Column(children: [
      Container(
          color: Colors.black,
          height: MediaQuery.of(context).size.width * 9 / 16,
          child: screen),
      controls,
    ]);
  }

  Widget stepDot(bool active, bool done, String label) => Expanded(
        child: Column(children: [
          CircleAvatar(
            radius: 14,
            backgroundColor: done || active ? moon : Colors.white24,
            child: done
                ? const Icon(Icons.check, size: 16, color: night)
                : Text('', style: const TextStyle(color: night)),
          ),
          const SizedBox(height: 4),
          Text(label,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 11, color: active || done ? Colors.white : Colors.white38)),
        ]),
      );

  // Shown for group rooms while fewer than 2 people are in: room code, an
  // out-of-app invite link, inviting a friend from inside the app, and a
  // 3-step progress tracker. The host's video source is already being
  // picked/prepared in the background while this is on screen (see setup()).
  Widget waitingRoom() {
    final gotFriend = viewers.length > 1;
    final modeReady = data?['mode'] != null && progress == null && !busy;
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(22)),
      child: Column(children: [
        const Icon(Icons.hourglass_top, color: moon, size: 36),
        Text(t('بانتظار صديقك...', 'Waiting for a friend...'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 10),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text(widget.pair,
              style: const TextStyle(
                  fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 3)),
          IconButton(
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: widget.pair));
                say(context, t('انتسخ الرمز', 'Code copied'));
              }),
          IconButton(
              icon: const Icon(Icons.ios_share, size: 18),
              onPressed: () => Share.share(t(
                  'تعال شاهد معي على قمر 🌙\nرمز الدعوة: ${widget.pair}\nhttps://qamar.app/join/${widget.pair}',
                  'Join me on Qamar 🌙\nInvite code: ${widget.pair}\nhttps://qamar.app/join/${widget.pair}'))),
          IconButton(
              icon: const Icon(Icons.person_add_alt, size: 18), onPressed: inviteFriend),
        ]),
        const SizedBox(height: 14),
        Row(children: [
          stepDot(!gotFriend, gotFriend, t('بانتظار', 'Waiting')),
          stepDot(gotFriend && !modeReady, modeReady, t('تحضير الفيديو', 'Loading video')),
          stepDot(gotFriend && modeReady, gotFriend && modeReady, t('جاهزين', 'Ready')),
        ]),
      ]),
    );
  }

  Future<void> inviteFriend() async {
    final friends =
        widget.links.where((l) => l.data['status'] == 'accepted').toList();
    if (friends.isEmpty) {
      say(context, t('ما في أصحاب مضافين', 'No friends added yet'));
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
        for (final l in friends)
          UserTile(
            key: ValueKey(l.id),
            uid: l.other(widget.me),
            onTap: (name) async {
              Navigator.pop(sheet);
              final otherUid = l.other(widget.me);
              await db.collection('friends/${l.id}/m').add({
                'from': widget.me,
                'text': t('🎬 انضم لسهرتنا على قمر، رمز الدعوة: ${widget.pair}',
                    '🎬 Join our Qamar watch party, invite code: ${widget.pair}'),
                'at': nowMs(),
              });
              await db.doc('friends/${l.id}').update({'lastBy': widget.me, 'lastAt': nowMs()});
              if (mounted) {
                say(context, t('انبعتت الدعوة', 'Invite sent'));
              }
            },
          ),
      ]),
    );
  }

  Widget setup() => ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
        if (widget.code && viewers.length < 2) waitingRoom(),
        if (status.isNotEmpty) Text(status, textAlign: TextAlign.center),
        if (progress != null) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(value: progress),
          Text('${(progress! * 100).round()}%', textAlign: TextAlign.center),
        ],
        const SizedBox(height: 8),
        if (canChoose &&
            (data?['mode'] == null || (isHost && sender == null && data!['mode'] == 'stream')))
          mainButton(t('🎬 اختار من وين تشاهدوا', '🎬 Choose where to watch from'), busy ? null : chooseSource),
        if (data?['mode'] == 'local' && video == null)
          mainButton(t('🗂️ اختار نسختك من الفيلم', '🗂️ Pick your copy of the film'), busy ? null : pickMine),
        if (!canChoose && data?['mode'] == null)
          Text(t('استنى صاحب الغرفة يختار الفيلم', 'Wait for the room owner to pick the film'), textAlign: TextAlign.center),
      ]);

  Widget chat() => Column(children: [
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: messages,
            builder: (context, snap) {
              final docs = (snap.data?.docs ?? [])
                  .where((d) =>
                      '${d.data()['text'] ?? ''}'.isNotEmpty &&
                      (widget.code || visibleMessage(d.data(), widget.me)))
                  .toList();
              return ListView.builder(
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: docs.length,
                itemBuilder: (context, i) {
                  final m = docs[i].data();
                  final who = m['from'] == widget.me ? t('أنا', 'Me') : '${m['name'] ?? widget.name}';
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Text('$who: ${m['text']}'),
                  );
                },
              );
            },
          ),
        ),
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          for (final e in ['😂', '❤️', '😮', '😢', '👏', '🔥'])
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(44, 44), padding: EdgeInsets.zero),
              onPressed: () => send(e),
              child: Text(e, style: const TextStyle(fontSize: 22)),
            ),
        ]),
        Padding(
          padding: const EdgeInsets.all(8),
          child: TextField(
            controller: text,
            onSubmitted: send,
            decoration: InputDecoration(
              hintText: t('اكتب رسالة', 'Type a message'),
              suffixIcon:
                  IconButton(icon: const Icon(Icons.send), onPressed: () => send(text.text)),
            ),
          ),
        ),
      ]);

  Future<void> confirmLeave() async {
    if (data?['mode'] == null) {
      Navigator.pop(context);
      return;
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      backgroundColor: card,
      builder: (sheet) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.redAccent, size: 48),
            const SizedBox(height: 10),
            Text(isHost ? t('إنهاء السهرة؟', 'End the party?') : t('مغادرة السهرة؟', 'Leave the party?'),
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(
                isHost
                    ? t('إذا أنهيتها، البث بيوقف وتنحذف الغرفة لكل المشاهدين.',
                        'If you end it, playback stops and the room is deleted for everyone.')
                    : t('السهرة بتضل شغالة للباقين. رجعتك بترجعك على نفس اللحظة.',
                        "The party keeps going for the rest. Coming back just resumes where you left off."),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white60)),
            const SizedBox(height: 18),
            if (isHost)
              FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: Colors.redAccent, minimumSize: const Size.fromHeight(52)),
                onPressed: () => Navigator.pop(sheet, 'end'),
                child: Text(t('إنهاء السهرة', 'End the party')),
              ),
            const SizedBox(height: 8),
            TextButton(
                onPressed: () => Navigator.pop(sheet, 'leave'),
                child: Text(isHost ? t('خروج مؤقت بس', 'Just step out') : t('مغادرة', 'Leave'))),
          ]),
        ),
      ),
    );
    if (choice == 'end') {
      await end();
    }
    if (choice != null && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) async {
        if (popped) return;
        if (full) {
          fullScreen(false);
          return;
        }
        await confirmLeave();
      },
      child: Scaffold(
        appBar: full
            ? null
            : AppBar(backgroundColor: card, title: Text(widget.code
                ? '${t('غرفة', 'Room')} ${widget.pair}'
                : '${t('مع', 'With')} ${widget.name}'), actions: [
                IconButton(
                    tooltip: t('المشاهدين', 'Viewers'),
                    icon: Badge(
                        label: Text('${viewers.length}'),
                        child: const Icon(Icons.people_outline)),
                    onPressed: showViewers),
                if (widget.code)
                  IconButton(
                      icon: const Icon(Icons.copy),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: widget.pair));
                        say(context, t('انتسخ الرمز، ابعته لرفقاتك', 'Code copied, send it to your friends'));
                      }),
                if (isHost && data?['mode'] != null)
                  TextButton.icon(
                      onPressed: busy ? null : end,
                      icon: const Icon(Icons.delete_forever),
                      label: Text(t('إنهاء وحذف', 'End and delete'))),
              ]),
        body: SafeArea(
          child: full && video != null
              ? player()
              : Column(children: [
                  if (video != null) player() else setup(),
                  downloadBar(),
                  Expanded(child: chat()),
                ]),
        ),
      ),
    );
  }
}

// A grid of this phone's own videos (thumbnail, duration, size) used to pick
// a film to stream or share, instead of the generic system gallery picker.
Future<AssetEntity?> pickPhoneVideo(BuildContext context) async {
  final permission = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
          androidPermission: AndroidPermission(type: RequestType.video, mediaLocation: false)));
  if (!permission.hasAccess) {
    if (context.mounted) {
      say(context, t('لازم صلاحية الوصول للفيديوهات', 'Video access permission is needed'));
    }
    return null;
  }
  final albums = await PhotoManager.getAssetPathList(type: RequestType.video);
  if (albums.isEmpty) {
    if (context.mounted) say(context, t('ما في فيديوهات بهالهاتف', 'No videos on this phone'));
    return null;
  }
  final all = albums.firstWhere((a) => a.isAll, orElse: () => albums.first);
  final videos = await all.getAssetListPaged(page: 0, size: 200);
  if (!context.mounted) return null;
  return showModalBottomSheet<AssetEntity>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: card,
    builder: (sheet) => DraggableScrollableSheet(
      initialChildSize: 0.75,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scroll) => videos.isEmpty
          ? Center(child: Text(t('ما في فيديوهات', 'No videos')))
          : GridView.builder(
              controller: scroll,
              padding: const EdgeInsets.all(12),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2, mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: 0.95),
              itemCount: videos.length,
              itemBuilder: (context, i) => PhoneVideoTile(
                  video: videos[i], onTap: () => Navigator.pop(sheet, videos[i])),
            ),
    ),
  );
}

class PhoneVideoTile extends StatefulWidget {
  const PhoneVideoTile({super.key, required this.video, required this.onTap});
  final AssetEntity video;
  final VoidCallback onTap;
  @override
  State<PhoneVideoTile> createState() => _PhoneVideoTileState();
}

class _PhoneVideoTileState extends State<PhoneVideoTile> {
  Uint8List? thumb;

  @override
  void initState() {
    super.initState();
    widget.video.thumbnailDataWithSize(const ThumbnailSize(400, 300)).then((bytes) {
      if (mounted) setState(() => thumb = bytes);
    });
  }

  String clockLen(Duration d) {
    final s = d.inSeconds;
    final rest = '${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
    return s >= 3600 ? '${s ~/ 3600}:$rest' : rest;
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: widget.onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(fit: StackFit.expand, children: [
            Container(
                color: night,
                child: thumb == null
                    ? const Center(child: CircularProgressIndicator())
                    : Image.memory(thumb!, fit: BoxFit.cover)),
            Positioned(
              right: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                    color: Colors.black.withAlpha(160), borderRadius: BorderRadius.circular(8)),
                child: Text(clockLen(widget.video.videoDuration),
                    style: const TextStyle(fontSize: 11)),
              ),
            ),
          ]),
        ),
      );
}
