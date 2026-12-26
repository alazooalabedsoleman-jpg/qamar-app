import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:image_picker/image_picker.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'main.dart';

const chunkSize = 128 * 1024;
const pieceSize = 16 * 1024;

// Film chosen by the host, kept while the app is running.
final Map<String, String> localFilms = {};

const rtcConfig = <String, dynamic>{
  'iceServers': [
    {'urls': 'stun:stun.l.google.com:19302'}
  ]
};

int nowMs() => DateTime.now().millisecondsSinceEpoch;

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
    while (cache.length > 240) {
      cache.remove(cache.keys.first);
    }
    return future;
  }

  Future<Uri> start() async {
    await ready.future.timeout(const Duration(seconds: 60));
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
        for (var i = 1; i <= 8 && (index + i) * chunkSize < size; i++) {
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

class WatchTab extends StatelessWidget {
  const WatchTab({super.key, required this.uid, required this.links});
  final String uid;
  final List<Link> links;

  @override
  Widget build(BuildContext context) {
    final friends = links.where((l) => l.data['status'] == 'accepted').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      const Text('مع مين بدك تحضر؟',
          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: moon)),
      const SizedBox(height: 8),
      if (friends.isEmpty) const Text('ضيف صديق من تبويب التواصل أول'),
      for (final l in friends)
        UserTile(
          key: ValueKey(l.id),
          uid: l.other(uid),
          actions: const [Icon(Icons.play_circle_outline, color: moon, size: 32)],
          onTap: (name) => Navigator.push(context,
              MaterialPageRoute(builder: (_) => WatchPage(pair: l.id, me: uid, name: name))),
        ),
    ]);
  }
}

class WatchPage extends StatefulWidget {
  const WatchPage({super.key, required this.pair, required this.me, required this.name});
  final String pair, me, name;
  @override
  State<WatchPage> createState() => _WatchPageState();
}

class _WatchPageState extends State<WatchPage> {
  late final DocumentReference<Map<String, dynamic>> room = db.doc('watch/${widget.pair}');
  late final Stream<QuerySnapshot<Map<String, dynamic>>> messages = db
      .collection('friends/${widget.pair}/m')
      .orderBy('at', descending: true)
      .limit(30)
      .snapshots();
  final text = TextEditingController();
  StreamSubscription? sub;
  Timer? beat;
  Map<String, dynamic>? data;
  VideoPlayerController? video;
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

  bool get isHost => data?['host'] == widget.me;

  @override
  void initState() {
    super.initState();
    openChat = widget.pair;
    WakelockPlus.enable();
    sub = room.snapshots().listen(changed, onError: (_) {
      if (mounted) setState(() => status = 'ما في صلاحية. تأكد من نشر القواعد الجديدة');
    });
    beat = Timer.periodic(const Duration(seconds: 5), (_) {
      if (isHost && video?.value.isPlaying == true) publish();
    });
  }

  @override
  void dispose() {
    openChat = null;
    WakelockPlus.disable();
    sub?.cancel();
    beat?.cancel();
    video?.dispose();
    sender?.close();
    receiver?.close();
    text.dispose();
    SystemChrome.setPreferredOrientations([]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  Future<void> changed(DocumentSnapshot<Map<String, dynamic>> snap) async {
    if (!mounted) return;
    final d = snap.data();
    setState(() => data = d);
    if (d == null) {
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
        if (mounted) setState(() => status = 'ما زبط الاتصال');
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
    try {
      VideoPlayerController controller;
      if (d['mode'] == 'upload') {
        controller = VideoPlayerController.networkUrl(Uri.parse(d['url'] as String));
      } else if (d['host'] == widget.me) {
        final path = localFilms[widget.pair];
        if (path == null || !File(path).existsSync()) {
          setState(() => status = 'اختار الفيلم من جديد');
          return;
        }
        sender = FilmSender(File(path));
        controller = VideoPlayerController.file(File(path));
      } else {
        setState(() => status = 'عم نتصل بموبايل ${widget.name}... لازم يكون فاتح الصفحة');
        final r = FilmReceiver(d['size'] as int);
        receiver = r;
        final sdp = await r.offer();
        conn = nowMs();
        await room.update({'offer': sdp, 'conn': conn, 'answer': null});
        final uri = await r.start();
        if (!mounted || mine != session) return;
        controller = VideoPlayerController.networkUrl(uri);
      }
      setState(() => status = 'عم يحمّل الفيلم...');
      await controller.initialize();
      if (!mounted || mine != session) {
        await controller.dispose();
        return;
      }
      controller.addListener(() {
        if (mounted) setState(() {});
      });
      setState(() {
        video = controller;
        status = '';
      });
      lastSeq = 0;
      apply();
    } catch (_) {
      if (mounted && mine == session) {
        setState(() => status = 'ما زبط التشغيل. تأكدوا من النت وإنو الفيلم MP4');
      }
    }
  }

  // Follow what the other side did.
  void apply() {
    final d = data;
    final v = video;
    if (d == null || v == null) return;
    final seq = d['seq'] as int? ?? 0;
    final first = lastSeq == 0;
    if (seq == lastSeq || (!first && d['by'] == widget.me)) return;
    lastSeq = seq;
    final target = Duration(milliseconds: d['position'] as int? ?? 0);
    final playing = d['playing'] == true;
    final gap = (v.value.position - target).inMilliseconds.abs();
    final changedState = playing != v.value.isPlaying;
    if (first || (changedState && gap > 700) || (gap > 3000 && !v.value.isBuffering)) {
      v.seekTo(target);
    }
    playing ? v.play() : v.pause();
  }

  Future<void> publish({Duration? position, bool? playing}) async {
    final v = video;
    if (v == null) return;
    try {
      await room.update({
        'position': (position ?? v.value.position).inMilliseconds,
        'playing': playing ?? v.value.isPlaying,
        'by': widget.me,
        'seq': nowMs(),
      });
    } catch (_) {}
  }

  void toggle() {
    final v = video!;
    final play = !v.value.isPlaying;
    play ? v.play() : v.pause();
    publish(playing: play);
  }

  void seek(Duration to) {
    final v = video!;
    final length = v.value.duration;
    final target = to < Duration.zero ? Duration.zero : (to > length ? length : to);
    v.seekTo(target);
    publish(position: target);
  }

  Future<String?> pickFilm() async {
    setState(() {
      busy = true;
      status = 'عم جهّز الفيلم... الملف الكبير بدو وقت';
    });
    final file = await ImagePicker().pickVideo(source: ImageSource.gallery);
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
      'host': widget.me,
      'playing': false,
      'position': 0,
      'by': widget.me,
      'seq': nowMs(),
      'session': nowMs(),
      ...content,
    });
    final now = nowMs();
    await db
        .collection('friends/${widget.pair}/m')
        .add({'from': widget.me, 'text': '🎬 يلا نحضر! افتح تبويب المشاهدة', 'at': now});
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
      if (mounted) say(context, 'ما زبطت العملية');
    }
  }

  Future<void> uploadFilm() async {
    try {
      final path = await pickFilm();
      if (path == null || !mounted) return;
      final file = File(path);
      if (await file.length() > 2 * 1024 * 1024 * 1024) {
        if (mounted) say(context, 'الفيلم أكبر من 2GB');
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
      await file.delete();
    } catch (_) {
      if (mounted) say(context, 'ما زبط الرفع. تأكد إنو Storage مفعّل ومنشورة قواعده');
    }
    if (mounted) {
      setState(() {
        busy = false;
        progress = null;
      });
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
      await room.delete();
      if (path != null) await File(path).delete();
    } catch (_) {
      if (mounted) say(context, 'ما انحذف، جرّب مرة تانية');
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
          .collection('friends/${widget.pair}/m')
          .add({'from': widget.me, 'text': value.trim(), 'at': now});
      await db.doc('friends/${widget.pair}').update({'lastBy': widget.me, 'lastAt': now});
    } catch (_) {
      if (mounted) say(context, 'ما انبعتت الرسالة');
    }
  }

  String clock(Duration d) {
    final s = d.inSeconds;
    final rest = '${(s ~/ 60 % 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
    return s >= 3600 ? '${s ~/ 3600}:$rest' : rest;
  }

  Widget player() {
    final v = video!;
    final position = v.value.position;
    final length = v.value.duration;
    final screen = Stack(alignment: Alignment.center, children: [
      Center(child: AspectRatio(aspectRatio: v.value.aspectRatio, child: VideoPlayer(v))),
      if (v.value.isBuffering) const CircularProgressIndicator(),
    ]);
    final controls = Directionality(
      textDirection: TextDirection.ltr,
      child: Row(children: [
        IconButton(
            icon: const Icon(Icons.replay_10),
            onPressed: () => seek(position - const Duration(seconds: 10))),
        IconButton(
            icon: Icon(v.value.isPlaying ? Icons.pause : Icons.play_arrow), onPressed: toggle),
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

  Widget choices() => Column(children: [
        mainButton('📱 بث من موبايلي', busy ? null : streamFilm),
        const SizedBox(height: 10),
        mainButton('☁️ رفع فيلم', busy ? null : uploadFilm),
      ]);

  Widget setup() => ListView(shrinkWrap: true, padding: const EdgeInsets.all(16), children: [
        if (status.isNotEmpty) Text(status, textAlign: TextAlign.center),
        if (progress != null) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(value: progress),
          Text('${(progress! * 100).round()}%', textAlign: TextAlign.center),
        ],
        const SizedBox(height: 8),
        if (data == null || (isHost && sender == null && data!['mode'] == 'stream')) choices(),
      ]);

  Widget chat() => Column(children: [
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: messages,
            builder: (context, snap) {
              final docs = (snap.data?.docs ?? [])
                  .where((d) => '${d.data()['text'] ?? ''}'.isNotEmpty)
                  .toList();
              return ListView.builder(
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: docs.length,
                itemBuilder: (context, i) {
                  final m = docs[i].data();
                  final who = m['from'] == widget.me ? 'أنا' : widget.name;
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
              hintText: 'اكتب رسالة',
              suffixIcon:
                  IconButton(icon: const Icon(Icons.send), onPressed: () => send(text.text)),
            ),
          ),
        ),
      ]);

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !full && progress == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && full) fullScreen(false);
      },
      child: Scaffold(
        appBar: full
            ? null
            : AppBar(backgroundColor: card, title: Text('مع ${widget.name}'), actions: [
                if (isHost)
                  TextButton.icon(
                      onPressed: busy ? null : end,
                      icon: const Icon(Icons.delete_forever),
                      label: const Text('إنهاء وحذف')),
              ]),
        body: SafeArea(
          child: full && video != null
              ? player()
              : Column(children: [
                  if (video != null) player() else setup(),
                  Expanded(child: chat()),
                ]),
        ),
      ),
    );
  }
}
