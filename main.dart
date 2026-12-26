import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

const moon = Color(0xFFFFD877);
const night = Color(0xFF0D1028);
const card = Color(0xFF181C40);

FirebaseAuth get auth => FirebaseAuth.instance;
FirebaseFirestore get db => FirebaseFirestore.instance;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(
    options: const FirebaseOptions(
      apiKey: 'AIzaSyBIij2cznli3XFdcwQQabQ2u8AhadcOfpA',
      appId: '1:761913340071:android:6c4bcf7f79278014a3ab82',
      messagingSenderId: '761913340071',
      projectId: 'watch-party-bf8c7',
      storageBucket: 'watch-party-bf8c7.firebasestorage.app',
    ),
  );
  await auth.setLanguageCode('ar');
  runApp(const QamarApp());
}

class QamarApp extends StatelessWidget {
  const QamarApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(seedColor: moon, brightness: Brightness.dark)
        .copyWith(primary: moon, onPrimary: night, surface: night);
    return MaterialApp(
      title: 'Qamar',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        scaffoldBackgroundColor: night,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: card,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
        ),
      ),
      builder: (context, child) =>
          Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const Gate(),
    );
  }
}

class Gate extends StatelessWidget {
  const Gate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: auth.userChanges(),
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting) return const Loading();
        final user = snap.data;
        if (user == null) return const LoginPage();
        if (!user.emailVerified) return const VerifyPage();
        return Account(key: ValueKey(user.uid), uid: user.uid);
      },
    );
  }
}

// Refreshes the token first, so the database sees the email as verified.
class Account extends StatefulWidget {
  const Account({super.key, required this.uid});
  final String uid;
  @override
  State<Account> createState() => _AccountState();
}

class _AccountState extends State<Account> {
  Stream<DocumentSnapshot<Map<String, dynamic>>>? stream;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      await auth.currentUser?.getIdToken(true);
    } catch (_) {}
    if (mounted) setState(() => stream = db.doc('users/${widget.uid}').snapshots());
  }

  @override
  Widget build(BuildContext context) {
    if (stream == null) return const Loading();
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: stream,
      builder: (context, doc) {
        if (doc.hasError) {
          return Screen(children: [
            const Text('تعذر تحميل الحساب، تأكد من الإنترنت', textAlign: TextAlign.center),
            TextButton(onPressed: () => auth.signOut(), child: const Text('خروج')),
          ]);
        }
        if (!doc.hasData) return const Loading();
        final data = doc.data!.data();
        if (data == null || data['username'] == null) return const ProfilePage();
        return HomePage(uid: widget.uid, profile: data);
      },
    );
  }
}

class Loading extends StatelessWidget {
  const Loading({super.key});
  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

class Screen extends StatelessWidget {
  const Screen({super.key, required this.children, this.title});
  final List<Widget> children;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: title == null ? null : AppBar(title: Text(title!), backgroundColor: night),
      body: SafeArea(
        child: Center(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(24),
            children: [
              for (final c in children)
                Padding(padding: const EdgeInsets.only(bottom: 12), child: c),
            ],
          ),
        ),
      ),
    );
  }
}

class Logo extends StatelessWidget {
  const Logo({super.key});
  @override
  Widget build(BuildContext context) => const Column(children: [
        Icon(Icons.nightlight_round, size: 90, color: moon),
        SizedBox(height: 8),
        Text('شاهد مع قمر',
            style: TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: moon)),
      ]);
}

Widget mainButton(String text, VoidCallback? onPressed) => FilledButton(
      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
      onPressed: onPressed,
      child: Text(text, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
    );

Widget field(TextEditingController c, String label,
        {String? error, bool secret = false, TextInputType? type}) =>
    TextField(
      controller: c,
      obscureText: secret,
      keyboardType: type,
      decoration: InputDecoration(labelText: label, errorText: error),
    );

String authMessage(Object e) {
  if (e is FirebaseAuthException) {
    switch (e.code) {
      case 'email-already-in-use':
        return 'هالإيميل مسجل من قبل';
      case 'invalid-email':
        return 'الإيميل مكتوب غلط';
      case 'weak-password':
        return 'كلمة السر ضعيفة';
      case 'too-many-requests':
        return 'محاولات كتيرة، استنى شوي';
      case 'network-request-failed':
        return 'ما في اتصال بالإنترنت';
      case 'invalid-credential':
      case 'user-not-found':
      case 'wrong-password':
        return 'الإيميل أو كلمة المرور غير صحيحة';
    }
  }
  return 'صار خطأ: $e';
}

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final email = TextEditingController();
  final pass = TextEditingController();
  String? emailError, passError, error;
  bool busy = false;

  Future<void> login() async {
    setState(() {
      emailError = email.text.trim().isEmpty ? 'يرجى إدخال الإيميل' : null;
      passError = pass.text.isEmpty ? 'يرجى إدخال كلمة السر' : null;
      error = null;
    });
    if (emailError != null || passError != null) return;
    setState(() => busy = true);
    try {
      await auth.signInWithEmailAndPassword(email: email.text.trim(), password: pass.text);
    } catch (e) {
      if (mounted) setState(() => error = authMessage(e));
    }
    if (mounted) setState(() => busy = false);
  }

  void open(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));

  @override
  Widget build(BuildContext context) => Screen(children: [
        const Logo(),
        field(email, 'الإيميل', error: emailError, type: TextInputType.emailAddress),
        field(pass, 'كلمة السر', error: passError, secret: true),
        if (error != null)
          Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent)),
        mainButton('تسجيل الدخول', busy ? null : login),
        OutlinedButton(onPressed: () => open(const RegisterPage()), child: const Text('إنشاء حساب')),
        TextButton(onPressed: () => open(const ResetPage()), child: const Text('نسيت كلمة السر')),
      ]);
}

// Profile chosen during registration, saved once the email is verified.
Map<String, String>? pendingProfile;

Future<String?> pickPhoto() async {
  final file = await ImagePicker()
      .pickImage(source: ImageSource.gallery, maxWidth: 200, maxHeight: 200, imageQuality: 70);
  if (file == null) return null;
  return 'data:image/jpeg;base64,${base64Encode(await file.readAsBytes())}';
}

ImageProvider? photoOf(Object? data) {
  if (data is! String || !data.startsWith('data:image/')) return null;
  return MemoryImage(base64Decode(data.substring(data.indexOf(',') + 1)));
}

Widget avatar(Object? data, double radius) => CircleAvatar(
      radius: radius,
      backgroundColor: card,
      backgroundImage: photoOf(data),
      child: photoOf(data) == null ? Icon(Icons.person, size: radius, color: moon) : null,
    );

final usernameRule = RegExp(r'^[a-z0-9_]{3,20}$');

class RegisterPage extends StatefulWidget {
  const RegisterPage({super.key});
  @override
  State<RegisterPage> createState() => _RegisterPageState();
}

class _RegisterPageState extends State<RegisterPage> {
  final name = TextEditingController();
  final username = TextEditingController();
  final email = TextEditingController();
  final pass = TextEditingController();
  final again = TextEditingController();
  String photo = '';
  String? error;
  bool busy = false;

  Future<void> register() async {
    final user = username.text.trim().toLowerCase();
    String? problem;
    if ([name, username, email, pass, again].any((c) => c.text.trim().isEmpty)) {
      problem = 'يرجى تعبئة كل الخانات';
    } else if (!usernameRule.hasMatch(user)) {
      problem = 'اسم المستخدم: 3 أحرف على الأقل، إنكليزي وأرقام و _';
    } else if (pass.text.length < 6) {
      problem = 'كلمة السر لازم 6 أحرف على الأقل';
    } else if (pass.text != again.text) {
      problem = 'كلمتا السر غير متطابقتين';
    }
    setState(() => error = problem);
    if (problem != null) return;
    setState(() => busy = true);
    try {
      final result = await auth.createUserWithEmailAndPassword(
          email: email.text.trim(), password: pass.text);
      if ((await db.doc('usernames/$user').get()).exists) {
        await result.user!.delete();
        problem = 'اسم المستخدم محجوز، اختار غيره';
      } else {
        pendingProfile = {'name': name.text.trim(), 'username': user, 'photo': photo};
        await result.user!.sendEmailVerification();
      }
    } catch (e) {
      problem = authMessage(e);
    }
    if (!mounted) return;
    if (problem == null) {
      Navigator.pop(context);
    } else {
      setState(() {
        error = problem;
        busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Screen(title: 'حساب جديد', children: [
        Center(child: avatar(photo, 48)),
        TextButton.icon(
          onPressed: () async {
            final picked = await pickPhoto();
            if (picked != null && mounted) setState(() => photo = picked);
          },
          icon: const Icon(Icons.photo_camera_outlined),
          label: const Text('اختار صورة (اختياري)'),
        ),
        field(name, 'الاسم الأول'),
        field(username, 'اسم المستخدم (username)'),
        field(email, 'الإيميل', type: TextInputType.emailAddress),
        field(pass, 'كلمة السر', secret: true),
        field(again, 'تأكيد كلمة السر', secret: true),
        if (error != null) Text(error!, style: const TextStyle(color: Colors.redAccent)),
        mainButton('إنشاء الحساب', busy ? null : register),
      ]);
}

class ResetPage extends StatefulWidget {
  const ResetPage({super.key});
  @override
  State<ResetPage> createState() => _ResetPageState();
}

class _ResetPageState extends State<ResetPage> {
  final email = TextEditingController();
  String? message;

  Future<void> send() async {
    if (email.text.trim().isEmpty) {
      setState(() => message = 'يرجى إدخال الإيميل');
      return;
    }
    String result = 'إذا الإيميل مسجل، بيوصلك رابط. شوف مجلد Spam كمان.';
    try {
      await auth.sendPasswordResetEmail(email: email.text.trim());
    } catch (e) {
      result = authMessage(e);
    }
    if (mounted) setState(() => message = result);
  }

  @override
  Widget build(BuildContext context) => Screen(title: 'نسيت كلمة السر', children: [
        field(email, 'الإيميل', type: TextInputType.emailAddress),
        if (message != null) Text(message!),
        mainButton('ابعت الرابط', send),
      ]);
}

class VerifyPage extends StatefulWidget {
  const VerifyPage({super.key});
  @override
  State<VerifyPage> createState() => _VerifyPageState();
}

class _VerifyPageState extends State<VerifyPage> {
  String? message;

  Future<void> check() async {
    try {
      await auth.currentUser!.reload();
      if (auth.currentUser!.emailVerified) {
        await auth.currentUser!.getIdToken(true);
        await auth.currentUser!.reload();
        return;
      }
      if (mounted) setState(() => message = 'لسا ما تأكد الإيميل');
    } catch (e) {
      if (mounted) setState(() => message = authMessage(e));
    }
  }

  Future<void> resend() async {
    String result = 'انبعت الرابط';
    try {
      await auth.currentUser!.sendEmailVerification();
    } catch (e) {
      result = authMessage(e);
    }
    if (mounted) setState(() => message = result);
  }

  @override
  Widget build(BuildContext context) => Screen(children: [
        const Icon(Icons.mark_email_unread_outlined, size: 80, color: moon),
        const Text('بعتنالك رابط تأكيد على إيميلك.\nإذا ما لقيته شوف مجلد البريد المزعج (Spam).',
            textAlign: TextAlign.center),
        if (message != null) Text(message!, textAlign: TextAlign.center),
        mainButton('أكدت، تابع', check),
        OutlinedButton(onPressed: resend, child: const Text('ابعت الرابط مرة تانية')),
        TextButton(onPressed: () => auth.signOut(), child: const Text('خروج')),
      ]);
}

class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});
  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final name = TextEditingController(text: pendingProfile?['name']);
  final username = TextEditingController(text: pendingProfile?['username']);
  String photo = pendingProfile?['photo'] ?? '';
  String? error;

  @override
  void initState() {
    super.initState();
    if (pendingProfile != null) WidgetsBinding.instance.addPostFrameCallback((_) => save());
  }

  Future<void> save() async {
    final uid = auth.currentUser!.uid;
    final user = username.text.trim().toLowerCase();
    if (name.text.trim().isEmpty || !usernameRule.hasMatch(user)) {
      setState(() => error = 'اكتب اسمك، واسم مستخدم من 3 أحرف على الأقل');
      return;
    }
    try {
      final taken = await db.doc('usernames/$user').get();
      if (taken.exists && taken.data()!['uid'] != uid) {
        if (mounted) setState(() => error = 'اسم المستخدم محجوز');
        return;
      }
      final batch = db.batch();
      if (!taken.exists) batch.set(db.doc('usernames/$user'), {'uid': uid});
      batch.set(db.doc('users/$uid'),
          {'name': name.text.trim(), 'username': user, 'photo': photo}, SetOptions(merge: true));
      await batch.commit();
      pendingProfile = null;
    } catch (e) {
      if (mounted) setState(() => error = authMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) => Screen(children: [
        Center(child: avatar(photo, 48)),
        field(name, 'اسمك'),
        field(username, 'username'),
        if (error != null) Text(error!, style: const TextStyle(color: Colors.redAccent)),
        mainButton('حفظ', save),
        TextButton(onPressed: () => auth.signOut(), child: const Text('خروج')),
      ]);
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.uid, required this.profile});
  final String uid;
  final Map<String, dynamic> profile;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  int tab = 0;
  List<Link> links = [];
  StreamSubscription? sub;
  Timer? timer;
  bool first = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    timer = Timer.periodic(const Duration(seconds: 30), (_) {
      beat();
      if (mounted) setState(() {});
    });
    beat();
    final email = auth.currentUser?.email;
    if (email != null) {
      db.doc('emails/$email').set({'uid': widget.uid}).catchError((_) {});
    }
    sub = db
        .collection('friends')
        .where('users', arrayContains: widget.uid)
        .snapshots()
        .listen((snap) {
      if (!mounted) return;
      if (!first) {
        for (final c in snap.docChanges) {
          final d = c.doc.data();
          if (d == null) continue;
          if (c.type == DocumentChangeType.added &&
              d['status'] == 'pending' &&
              d['from'] != widget.uid) {
            say(context, 'وصلك طلب صداقة');
          }
          if (c.type == DocumentChangeType.modified &&
              d['lastBy'] != null &&
              d['lastBy'] != widget.uid &&
              c.doc.id != openChat) {
            say(context, 'وصلتك رسالة جديدة');
          }
        }
      }
      first = false;
      setState(() => links = snap.docs.map((d) => Link(d.id, d.data())).toList());
    }, onError: (_) {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) beat();
  }

  void beat() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    db
        .doc('users/${widget.uid}')
        .update({'seen': DateTime.now().millisecondsSinceEpoch, 'watching': false})
        .catchError((_) {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    sub?.cancel();
    timer?.cancel();
    super.dispose();
  }

  int get accepted => links.where((l) => l.data['status'] == 'accepted').length;
  int get requests => links
      .where((l) => l.data['status'] == 'pending' && l.data['from'] != widget.uid)
      .length;

  Widget stat(String label, int value) => Expanded(
        child: Card(
          color: card,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(children: [
              Text('$value', style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
              Text(label),
            ]),
          ),
        ),
      );

  Widget tile(IconData icon, String title, String subtitle, int target) => Card(
        color: card,
        child: ListTile(
          contentPadding: const EdgeInsets.all(16),
          leading: Icon(icon, color: moon, size: 34),
          title: Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
          subtitle: Text(subtitle),
          onTap: () => setState(() => tab = target),
        ),
      );

  Widget home() => ListView(padding: const EdgeInsets.all(16), children: [
        Row(children: [
          avatar(widget.profile['photo'], 28),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('@${widget.profile['username']}'),
              Text('${widget.profile['name']}',
                  style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
            ]),
          ),
        ]),
        const SizedBox(height: 16),
        Row(children: [stat('أصدقاء', accepted), stat('طلبات', requests)]),
        const SizedBox(height: 16),
        tile(Icons.movie_outlined, 'المشاهدة', 'مع صديق أو سهرة جماعية', 1),
        tile(Icons.chat_bubble_outline, 'التواصل', 'دردشة ومكالمات', 2),
      ]);

  Widget soon(IconData icon, String text) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 70, color: moon),
          const SizedBox(height: 12),
          Text(text),
        ]),
      );

  Widget account() => Screen(children: [
        Center(child: avatar(widget.profile['photo'], 48)),
        Text('${widget.profile['name']}\n@${widget.profile['username']}',
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 20)),
        mainButton('تسجيل الخروج', () => auth.signOut()),
      ]);

  @override
  Widget build(BuildContext context) {
    final pages = [
      home(),
      soon(Icons.movie_outlined, 'المشاهدة جاية بالمرحلة الجاية'),
      FriendsTab(uid: widget.uid, links: links),
      account(),
    ];
    return Scaffold(
      body: SafeArea(child: pages[tab]),
      bottomNavigationBar: NavigationBar(
        backgroundColor: card,
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: [
          const NavigationDestination(icon: Icon(Icons.home_outlined), label: 'الرئيسية'),
          const NavigationDestination(icon: Icon(Icons.movie_outlined), label: 'المشاهدة'),
          NavigationDestination(
              icon: Badge(
                  isLabelVisible: requests > 0,
                  label: Text('$requests'),
                  child: const Icon(Icons.chat_bubble_outline)),
              label: 'التواصل'),
          const NavigationDestination(icon: Icon(Icons.person_outline), label: 'حسابي'),
        ],
      ),
    );
  }
}

class Link {
  const Link(this.id, this.data);
  final String id;
  final Map<String, dynamic> data;
  String other(String me) => (data['users'] as List).firstWhere((x) => x != me) as String;
}

// The chat on screen, so it does not notify about itself.
String? openChat;

void say(BuildContext context, String text) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

bool isOnline(Map<String, dynamic>? user) {
  final seen = user?['seen'];
  return seen is num && DateTime.now().millisecondsSinceEpoch - seen < 70000;
}

class UserTile extends StatefulWidget {
  const UserTile({super.key, required this.uid, this.actions = const [], this.onTap});
  final String uid;
  final List<Widget> actions;
  final void Function(String name)? onTap;
  @override
  State<UserTile> createState() => _UserTileState();
}

class _UserTileState extends State<UserTile> {
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> stream =
      db.doc('users/${widget.uid}').snapshots();

  @override
  Widget build(BuildContext context) =>
      StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: stream,
        builder: (context, snap) {
          final user = snap.data?.data();
          final name = '${user?['name'] ?? '...'}';
          return Card(
            color: card,
            child: ListTile(
              leading: avatar(user?['photo'], 22),
              title: Text(name),
              subtitle: Text(
                  '@${user?['username'] ?? ''}${isOnline(user) ? '  🟢 متصل' : ''}'),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: widget.actions),
              onTap: widget.onTap == null ? null : () => widget.onTap!(name),
            ),
          );
        },
      );
}

class FriendsTab extends StatefulWidget {
  const FriendsTab({super.key, required this.uid, required this.links});
  final String uid;
  final List<Link> links;
  @override
  State<FriendsTab> createState() => _FriendsTabState();
}

class _FriendsTabState extends State<FriendsTab> {
  final query = TextEditingController();
  String? found;
  late final Stream<QuerySnapshot<Map<String, dynamic>>> blocks =
      db.collection('blocks').where('by', isEqualTo: widget.uid).snapshots();

  String pairWith(String other) => ([widget.uid, other]..sort()).join('_');

  Future<void> run(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (mounted) say(context, 'ما زبطت العملية، تأكد من الإنترنت');
    }
  }

  Future<void> search() async {
    final q = query.text.trim().toLowerCase().replaceFirst(RegExp('^@'), '');
    if (q.isEmpty || q.contains('/')) return;
    setState(() => found = null);
    await run(() async {
      final hit = await db.doc('${q.contains('@') ? 'emails' : 'usernames'}/$q').get();
      if (!mounted) return;
      if (!hit.exists) {
        say(context, 'ما لقينا حدا');
      } else if (hit.data()!['uid'] == widget.uid) {
        say(context, 'هاد إنت 🙂');
      } else {
        setState(() => found = hit.data()!['uid'] as String);
      }
    });
  }

  Future<void> add(String other) async {
    final id = pairWith(other);
    if (widget.links.any((l) => l.id == id)) {
      say(context, 'في طلب أو صداقة من قبل');
      return;
    }
    await run(() async {
      await db.doc('friends/$id').set({
        'users': [widget.uid, other]..sort(),
        'from': widget.uid,
        'status': 'pending',
      });
      if (!mounted) return;
      say(context, 'انبعت الطلب');
      setState(() => found = null);
    });
  }

  Widget head(String text) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Text(text, style: const TextStyle(fontWeight: FontWeight.bold, color: moon)),
      );

  Widget request(Link l) {
    final mine = l.data['from'] == widget.uid;
    return UserTile(key: ValueKey(l.id), uid: l.other(widget.uid), actions: [
      if (!mine)
        IconButton(
            icon: const Icon(Icons.check_circle, color: Colors.greenAccent),
            onPressed: () => run(() => db.doc('friends/${l.id}').update({'status': 'accepted'}))),
      IconButton(
          icon: const Icon(Icons.cancel, color: Colors.redAccent),
          onPressed: () => run(() => db.doc('friends/${l.id}').delete())),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final pending = widget.links.where((l) => l.data['status'] == 'pending').toList();
    final friends = widget.links.where((l) => l.data['status'] == 'accepted').toList();
    return ListView(padding: const EdgeInsets.all(16), children: [
      TextField(
        controller: query,
        onSubmitted: (_) => search(),
        decoration: InputDecoration(
          labelText: 'ابحث: username أو email',
          suffixIcon: IconButton(icon: const Icon(Icons.search), onPressed: search),
        ),
      ),
      if (found != null)
        UserTile(key: ValueKey(found), uid: found!, actions: [
          IconButton(icon: const Icon(Icons.person_add, color: moon), onPressed: () => add(found!)),
        ]),
      if (pending.isNotEmpty) head('طلبات الصداقة'),
      for (final l in pending) request(l),
      head('أصدقائي'),
      if (friends.isEmpty) const Text('ما عندك أصدقاء لسا'),
      for (final l in friends)
        UserTile(
          key: ValueKey(l.id),
          uid: l.other(widget.uid),
          actions: const [Icon(Icons.chat_bubble_outline, color: moon)],
          onTap: (name) => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => ChatPage(
                      pair: l.id, me: widget.uid, other: l.other(widget.uid), name: name))),
        ),
      StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: blocks,
        builder: (context, snap) {
          final docs = snap.data?.docs ?? [];
          if (docs.isEmpty) return const SizedBox.shrink();
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            head('المحظورين'),
            for (final d in docs)
              UserTile(key: ValueKey(d.id), uid: d.data()['user'] as String, actions: [
                TextButton(
                    onPressed: () => run(() => d.reference.delete()),
                    child: const Text('فك الحظر')),
              ]),
          ]);
        },
      ),
    ]);
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage(
      {super.key, required this.pair, required this.me, required this.other, required this.name});
  final String pair, me, other, name;
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final text = TextEditingController();
  late final Stream<QuerySnapshot<Map<String, dynamic>>> messages = db
      .collection('friends/${widget.pair}/m')
      .orderBy('at', descending: true)
      .limit(100)
      .snapshots();

  @override
  void initState() {
    super.initState();
    openChat = widget.pair;
  }

  @override
  void dispose() {
    openChat = null;
    text.dispose();
    super.dispose();
  }

  Future<void> send(Map<String, dynamic> content) async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      await db
          .collection('friends/${widget.pair}/m')
          .add({'from': widget.me, 'text': '', 'at': now, ...content});
      await db.doc('friends/${widget.pair}').update({'lastBy': widget.me, 'lastAt': now});
    } catch (e) {
      if (mounted) say(context, 'ما انبعتت الرسالة');
    }
  }

  void sendText() {
    final value = text.text.trim();
    if (value.isEmpty) return;
    text.clear();
    send({'text': value});
  }

  Future<void> sendImage() async {
    final file = await ImagePicker()
        .pickImage(source: ImageSource.gallery, maxWidth: 900, maxHeight: 900, imageQuality: 60);
    if (file == null) return;
    final data = 'data:image/jpeg;base64,${base64Encode(await file.readAsBytes())}';
    if (data.length > 700000) {
      if (mounted) say(context, 'الصورة كبيرة كتير');
      return;
    }
    await send({'image': data});
  }

  Future<void> remove({required bool block}) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(block ? 'حظر ${widget.name}؟' : 'حذف ${widget.name}؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('لا')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('نعم')),
        ],
      ),
    );
    if (sure != true) return;
    try {
      if (block) {
        await db
            .doc('blocks/${widget.me}_${widget.other}')
            .set({'by': widget.me, 'user': widget.other});
      }
      await db.doc('friends/${widget.pair}').delete();
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) say(context, 'ما زبطت العملية');
    }
  }

  Widget bubble(Map<String, dynamic> m) {
    final mine = m['from'] == widget.me;
    final color = mine ? night : Colors.white;
    final image = m['image'];
    Widget body;
    if (image is String && image.startsWith('data:image/')) {
      body = Image.memory(base64Decode(image.substring(image.indexOf(',') + 1)),
          gaplessPlayback: true);
    } else if (m['audio'] != null) {
      body = Text('🎙️ رسالة صوتية (قريباً بالتطبيق)', style: TextStyle(color: color));
    } else {
      body = Text('${m['text'] ?? ''}', style: TextStyle(color: color, fontSize: 16));
    }
    return Align(
      alignment: mine ? AlignmentDirectional.centerStart : AlignmentDirectional.centerEnd,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.78),
        decoration:
            BoxDecoration(color: mine ? moon : card, borderRadius: BorderRadius.circular(16)),
        child: body,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(backgroundColor: card, title: Text(widget.name), actions: [
        IconButton(icon: const Icon(Icons.block), onPressed: () => remove(block: true)),
        IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => remove(block: false)),
      ]),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: messages,
              builder: (context, snap) {
                final docs = snap.data?.docs ?? [];
                return ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: docs.length,
                  itemBuilder: (context, i) => bubble(docs[i].data()),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(children: [
              IconButton(icon: const Icon(Icons.image_outlined), onPressed: sendImage),
              Expanded(
                child: TextField(
                  controller: text,
                  maxLength: 1000,
                  onSubmitted: (_) => sendText(),
                  decoration: const InputDecoration(hintText: 'اكتب رسالة', counterText: ''),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(icon: const Icon(Icons.send), onPressed: sendText),
            ]),
          ),
        ]),
      ),
    );
  }
}
