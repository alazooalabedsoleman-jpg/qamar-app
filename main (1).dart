import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:app_links/app_links.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'home.dart';
import 'watch.dart';

const moon = Color(0xFFFFD877);
const night = Color(0xFF0D1028);
const card = Color(0xFF181C40);

FirebaseAuth get auth => FirebaseAuth.instance;
FirebaseFirestore get db => FirebaseFirestore.instance;

final navigatorKey = GlobalKey<NavigatorState>();

// Simple language switch: true = English. Covers the main screens/labels,
// not every string in the app.
final english = ValueNotifier<bool>(false);
// Pass the Arabic text, then its English translation.
String t(String ar, String en) => english.value ? en : ar;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  english.value = prefs.getBool('english') ?? false;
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

Future<void> setEnglish(bool value) async {
  english.value = value;
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool('english', value);
}

class QamarApp extends StatelessWidget {
  const QamarApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(seedColor: moon, brightness: Brightness.dark)
        .copyWith(primary: moon, onPrimary: night, surface: night);
    return ValueListenableBuilder<bool>(
      valueListenable: english,
      builder: (context, isEnglish, _) => MaterialApp(
        navigatorKey: navigatorKey,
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
        builder: (context, child) => Directionality(
            textDirection: isEnglish ? TextDirection.ltr : TextDirection.rtl, child: child!),
        home: const Gate(),
      ),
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
            Text(t('تعذر تحميل الحساب، تأكد من الإنترنت', 'Could not load the account, check your internet'), textAlign: TextAlign.center),
            TextButton(onPressed: () => auth.signOut(), child: Text(t('خروج', 'Sign out'))),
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
  Widget build(BuildContext context) => Column(children: [
        Icon(Icons.nightlight_round, size: 90, color: moon),
        SizedBox(height: 8),
        Text(t('شاهد مع قمر', 'Watch with Qamar'),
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
        return t('هالإيميل مسجل من قبل', 'That email is already registered');
      case 'invalid-email':
        return t('الإيميل مكتوب غلط', 'That email is written wrong');
      case 'weak-password':
        return t('كلمة السر ضعيفة', 'The password is weak');
      case 'too-many-requests':
        return t('محاولات كتيرة، استنى شوي', 'Too many attempts, wait a bit');
      case 'network-request-failed':
        return t('ما في اتصال بالإنترنت', 'No internet connection');
      case 'invalid-credential':
      case 'user-not-found':
      case 'wrong-password':
        return t('الإيميل أو كلمة المرور غير صحيحة', 'The email or password is incorrect');
    }
  }
  return t('صار خطأ: $e', 'An error occurred: $e');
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
      emailError = email.text.trim().isEmpty ? t('يرجى إدخال الإيميل', 'Please enter the email') : null;
      passError = pass.text.isEmpty ? t('يرجى إدخال كلمة السر', 'Please enter the password') : null;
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
        field(email, t('الإيميل', 'Email'), error: emailError, type: TextInputType.emailAddress),
        field(pass, t('كلمة السر', 'Password'), error: passError, secret: true),
        if (error != null)
          Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent)),
        mainButton(t('تسجيل الدخول', 'Log in'), busy ? null : login),
        OutlinedButton(onPressed: () => open(const RegisterPage()), child: Text(t('إنشاء حساب', 'Create account'))),
        TextButton(onPressed: () => open(const ResetPage()), child: Text(t('نسيت كلمة السر', 'Forgot password'))),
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
      problem = t('يرجى تعبئة كل الخانات', 'Please fill in all the fields');
    } else if (!usernameRule.hasMatch(user)) {
      problem = t('اسم المستخدم: 3 أحرف على الأقل، إنكليزي وأرقام و _', 'Username: at least 3 characters, English letters, numbers and _');
    } else if (pass.text.length < 6) {
      problem = t('كلمة السر لازم 6 أحرف على الأقل', 'The password must be at least 6 characters');
    } else if (pass.text != again.text) {
      problem = t('كلمتا السر غير متطابقتين', "The passwords don't match");
    }
    setState(() => error = problem);
    if (problem != null) return;
    setState(() => busy = true);
    try {
      final result = await auth.createUserWithEmailAndPassword(
          email: email.text.trim(), password: pass.text);
      if ((await db.doc('usernames/$user').get()).exists) {
        await result.user!.delete();
        problem = t('اسم المستخدم محجوز، اختار غيره', 'That username is taken, pick another');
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
  Widget build(BuildContext context) => Screen(title: t('حساب جديد', 'New account'), children: [
        Center(child: avatar(photo, 48)),
        TextButton.icon(
          onPressed: () async {
            final picked = await pickPhoto();
            if (picked != null && mounted) setState(() => photo = picked);
          },
          icon: const Icon(Icons.photo_camera_outlined),
          label: Text(t('اختار صورة (اختياري)', 'Choose a photo (optional)')),
        ),
        field(name, t('الاسم الأول', 'First name')),
        field(username, t('اسم المستخدم (username)', 'Username')),
        field(email, t('الإيميل', 'Email'), type: TextInputType.emailAddress),
        field(pass, t('كلمة السر', 'Password'), secret: true),
        field(again, t('تأكيد كلمة السر', 'Confirm password'), secret: true),
        if (error != null) Text(error!, style: const TextStyle(color: Colors.redAccent)),
        mainButton(t('إنشاء الحساب', 'Create account'), busy ? null : register),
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
      setState(() => message = t('يرجى إدخال الإيميل', 'Please enter the email'));
      return;
    }
    String result = t('إذا الإيميل مسجل، بيوصلك رابط. شوف مجلد Spam كمان.', 'If the email is registered, a link will arrive. Check Spam too.');
    try {
      await auth.sendPasswordResetEmail(email: email.text.trim());
    } catch (e) {
      result = authMessage(e);
    }
    if (mounted) setState(() => message = result);
  }

  @override
  Widget build(BuildContext context) => Screen(title: t('نسيت كلمة السر', 'Forgot password'), children: [
        field(email, t('الإيميل', 'Email'), type: TextInputType.emailAddress),
        if (message != null) Text(message!),
        mainButton(t('ابعت الرابط', 'Send the link'), send),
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
      if (mounted) setState(() => message = t('لسا ما تأكد الإيميل', 'The email is not verified yet'));
    } catch (e) {
      if (mounted) setState(() => message = authMessage(e));
    }
  }

  Future<void> resend() async {
    String result = t('انبعت الرابط', 'The link was sent');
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
        mainButton(t('أكدت، تابع', 'Confirmed, continue'), check),
        OutlinedButton(onPressed: resend, child: Text(t('ابعت الرابط مرة تانية', 'Send the link again'))),
        TextButton(onPressed: () => auth.signOut(), child: Text(t('خروج', 'Sign out'))),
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
      setState(() => error = t('اكتب اسمك، واسم مستخدم من 3 أحرف على الأقل', 'Enter your name and a username of at least 3 characters'));
      return;
    }
    try {
      final taken = await db.doc('usernames/$user').get();
      if (taken.exists && taken.data()!['uid'] != uid) {
        if (mounted) setState(() => error = t('اسم المستخدم محجوز', 'That username is taken'));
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
        field(name, t('اسمك', 'Your name')),
        field(username, 'username'),
        if (error != null) Text(error!, style: const TextStyle(color: Colors.redAccent)),
        mainButton(t('حفظ', 'Save'), save),
        TextButton(onPressed: () => auth.signOut(), child: Text(t('خروج', 'Sign out'))),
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
  StreamSubscription? linkSub;
  Timer? timer;
  bool first = true;

  // A tapped invite link (qamar://join/CODE, or a web link to the same path)
  // should open the app straight into that room.
  Future<void> openInviteLink(Uri uri) async {
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final i = segments.indexOf('join');
    if (i == -1 || i + 1 >= segments.length) return;
    final code = segments[i + 1].toUpperCase();
    if (!RegExp(r'^[A-Z0-9]{6}$').hasMatch(code)) return;
    try {
      final room = await db.doc('codes/$code').get();
      if (!room.exists || !mounted) return;
      navigatorKey.currentState?.push(MaterialPageRoute(
          builder: (_) => WatchPage(
              pair: code,
              me: widget.uid,
              name: code,
              myName: '${widget.profile['name']}',
              code: true,
              links: links)));
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final appLinks = AppLinks();
    appLinks.getInitialLink().then((uri) {
      if (uri != null) openInviteLink(uri);
    }).catchError((_) {});
    linkSub = appLinks.uriLinkStream.listen(openInviteLink, onError: (_) {});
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
            say(context, t('وصلك طلب صداقة', 'You got a friend request'));
          }
          if (c.type == DocumentChangeType.modified &&
              d['lastBy'] != null &&
              d['lastBy'] != widget.uid &&
              c.doc.id != openChat) {
            say(context, t('وصلتك رسالة جديدة', 'You have a new message'));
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
    linkSub?.cancel();
    timer?.cancel();
    super.dispose();
  }

  int get accepted => links.where((l) => l.data['status'] == 'accepted').length;
  int get requests => links
      .where((l) => l.data['status'] == 'pending' && l.data['from'] != widget.uid)
      .length;

  @override
  Widget build(BuildContext context) {
    final pages = [
      LibraryHome(
          uid: widget.uid,
          profile: widget.profile,
          links: links,
          onAccount: () => setState(() => tab = 3),
          onParty: () => setState(() => tab = 1)),
      WatchTab(uid: widget.uid, myName: '${widget.profile['name']}', links: links),
      ChatsTab(uid: widget.uid, links: links),
      SettingsTab(uid: widget.uid, profile: widget.profile),
    ];
    return Scaffold(
      body: SafeArea(child: pages[tab]),
      bottomNavigationBar: NavigationBar(
        backgroundColor: card,
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: [
          NavigationDestination(
              icon: const Icon(Icons.home_outlined), label: t('الرئيسية', 'Home')),
          NavigationDestination(
              icon: const Icon(Icons.movie_outlined), label: t('المشاهدة', 'Watch')),
          NavigationDestination(
              icon: Badge(
                  isLabelVisible: requests > 0,
                  label: Text('$requests'),
                  child: const Icon(Icons.chat_bubble_outline)),
              label: t('التواصل', 'Chats')),
          NavigationDestination(
              icon: const Icon(Icons.settings_outlined), label: t('الإعدادات', 'Settings')),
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
                  '@${user?['username'] ?? ''}${isOnline(user) ? '  🟢 ${t('متصل', 'Online')}' : ''}'),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: widget.actions),
              onTap: widget.onTap == null ? null : () => widget.onTap!(name),
            ),
          );
        },
      );
}

const dayMs = 24 * 60 * 60 * 1000;

// A message stays for one day, unless this person removed it for themselves.
bool visibleMessage(Map<String, dynamic> m, String me) =>
    ((m['at'] as num?) ?? 0) > DateTime.now().millisecondsSinceEpoch - dayMs &&
    !((m['hidden'] as List?)?.contains(me) ?? false);

// Erases messages older than a day from the database.
Future<void> purgeOld(String pair) async {
  try {
    final old = await db
        .collection('friends/$pair/m')
        .where('at', isLessThan: DateTime.now().millisecondsSinceEpoch - dayMs - 60000)
        .limit(400)
        .get();
    if (old.docs.isEmpty) return;
    final batch = db.batch();
    for (final d in old.docs) {
      batch.delete(d.reference);
    }
    await batch.commit();
  } catch (_) {}
}

Future<void> deleteConversation(BuildContext context, String pair, String me) async {
  final choice = await showDialog<String>(
    context: context,
    builder: (dialog) => SimpleDialog(title: Text(t('حذف المحادثة', 'Delete the conversation')), children: [
      SimpleDialogOption(
          onPressed: () => Navigator.pop(dialog, 'mine'), child: Text(t('حذف لدي', 'Delete for me'))),
      SimpleDialogOption(
          onPressed: () => Navigator.pop(dialog, 'both'),
          child: Text(t('حذف لدى الطرفين (رسائلي ورسائله)', 'Delete for both (my messages and theirs)'))),
      SimpleDialogOption(onPressed: () => Navigator.pop(dialog), child: Text(t('إلغاء', 'Cancel'))),
    ]),
  );
  if (choice == null) return;
  try {
    final all = await db.collection('friends/$pair/m').limit(450).get();
    final batch = db.batch();
    for (final d in all.docs) {
      // Only the sender may erase a message for both sides.
      if (choice == 'both' && d.data()['from'] == me) {
        batch.delete(d.reference);
      } else {
        batch.update(d.reference, {
          'hidden': FieldValue.arrayUnion([me])
        });
      }
    }
    await batch.commit();
    if (context.mounted && choice == 'both') {
      say(context, t('انحذفت رسائلك عند الطرفين، ورسائله انحذفت عندك', 'Your messages were deleted for both of you'));
    }
  } catch (_) {
    if (context.mounted) say(context, t('ما انحذفت. تأكد من نشر القواعد الجديدة', 'Could not delete. Make sure the new rules are published'));
  }
}

class ChatsTab extends StatelessWidget {
  const ChatsTab({super.key, required this.uid, required this.links});
  final String uid;
  final List<Link> links;

  @override
  Widget build(BuildContext context) {
    final friends = links.where((l) => l.data['status'] == 'accepted').toList()
      ..sort((a, b) =>
          ((b.data['lastAt'] as num?) ?? 0).compareTo((a.data['lastAt'] as num?) ?? 0));
    final requests =
        links.where((l) => l.data['status'] == 'pending' && l.data['from'] != uid).length;
    void openFriends() => Navigator.push(
        context, MaterialPageRoute(builder: (_) => FriendsPage(uid: uid)));
    return Scaffold(
      backgroundColor: Colors.transparent,
      // In a right-to-left layout "start" is the right side.
      floatingActionButtonLocation: FloatingActionButtonLocation.startFloat,
      floatingActionButton: FloatingActionButton(
          backgroundColor: moon,
          foregroundColor: night,
          onPressed: openFriends,
          child: const Icon(Icons.add)),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 90), children: [
        Text(t('المحادثات', 'Chats'), style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900)),
        const SizedBox(height: 8),
        if (requests > 0)
          Card(
            color: card,
            child: ListTile(
              leading: const Icon(Icons.person_add, color: moon),
              title: Text(t('عندك $requests طلب صداقة', 'You have $requests friend request(s)')),
              onTap: openFriends,
            ),
          ),
        for (final l in friends)
          ConversationTile(key: ValueKey(l.id), pair: l.id, me: uid, other: l.other(uid)),
        const SizedBox(height: 16),
        Text(t('اضغط + لتبدأ محادثة. الرسائل بتنحذف بعد 24 ساعة.', 'Tap + to start a conversation. Messages are deleted after 24 hours.'),
            textAlign: TextAlign.center, style: TextStyle(color: Colors.white54)),
      ]),
    );
  }
}

class ConversationTile extends StatefulWidget {
  const ConversationTile(
      {super.key, required this.pair, required this.me, required this.other});
  final String pair, me, other;
  @override
  State<ConversationTile> createState() => _ConversationTileState();
}

class _ConversationTileState extends State<ConversationTile> {
  late final Stream<QuerySnapshot<Map<String, dynamic>>> last = db
      .collection('friends/${widget.pair}/m')
      .orderBy('at', descending: true)
      .limit(30)
      .snapshots();
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> user =
      db.doc('users/${widget.other}').snapshots();

  @override
  void initState() {
    super.initState();
    purgeOld(widget.pair);
  }

  @override
  Widget build(BuildContext context) =>
      StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: last,
        builder: (context, messages) {
          final shown = (messages.data?.docs ?? [])
              .map((d) => d.data())
              .where((m) => visibleMessage(m, widget.me));
          if (shown.isEmpty) return const SizedBox.shrink();
          final m = shown.first;
          final preview = m['image'] != null
              ? t('📷 صورة', '📷 Photo')
              : m['audio'] != null
                  ? t('🎙️ رسالة صوتية', '🎙️ Voice message')
                  : '${m['text'] ?? ''}';
          return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: user,
            builder: (context, snap) {
              final data = snap.data?.data();
              final name = '${data?['name'] ?? '...'}';
              final at = DateTime.fromMillisecondsSinceEpoch((m['at'] as num).toInt());
              final time = '${at.hour}:${at.minute.toString().padLeft(2, '0')}';
              return Card(
                color: card,
                child: ListTile(
                  leading: avatar(data?['photo'], 24),
                  title: Text(isOnline(data) ? '$name 🟢' : name),
                  subtitle: Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: Text(time, style: const TextStyle(color: Colors.white54)),
                  onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => ChatPage(
                              pair: widget.pair,
                              me: widget.me,
                              other: widget.other,
                              name: name))),
                  onLongPress: () => deleteConversation(context, widget.pair, widget.me),
                ),
              );
            },
          );
        },
      );
}

// Search, requests, friends and blocked people, opened from the + button.
class FriendsPage extends StatefulWidget {
  const FriendsPage({super.key, required this.uid});
  final String uid;
  @override
  State<FriendsPage> createState() => _FriendsPageState();
}

class _FriendsPageState extends State<FriendsPage> {
  late final Stream<QuerySnapshot<Map<String, dynamic>>> friends =
      db.collection('friends').where('users', arrayContains: widget.uid).snapshots();

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(backgroundColor: night, title: Text(t('أصدقائي', 'My friends'))),
        body: SafeArea(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: friends,
            builder: (context, snap) => FriendsTab(
                uid: widget.uid,
                links: (snap.data?.docs ?? []).map((d) => Link(d.id, d.data())).toList()),
          ),
        ),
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
      if (mounted) say(context, t('ما زبطت العملية، تأكد من الإنترنت', 'That did not work, check your internet'));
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
        say(context, t('ما لقينا حدا', "Couldn't find anyone"));
      } else if (hit.data()!['uid'] == widget.uid) {
        say(context, t('هاد إنت 🙂', "That's you 🙂"));
      } else {
        setState(() => found = hit.data()!['uid'] as String);
      }
    });
  }

  Future<void> add(String other) async {
    final id = pairWith(other);
    if (widget.links.any((l) => l.id == id)) {
      say(context, t('في طلب أو صداقة من قبل', 'A request or friendship already exists'));
      return;
    }
    await run(() async {
      await db.doc('friends/$id').set({
        'users': [widget.uid, other]..sort(),
        'from': widget.uid,
        'status': 'pending',
      });
      if (!mounted) return;
      say(context, t('انبعت الطلب', 'Request sent'));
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
          labelText: t('ابحث: username أو email', 'Search: username or email'),
          suffixIcon: IconButton(icon: const Icon(Icons.search), onPressed: search),
        ),
      ),
      if (found != null)
        UserTile(key: ValueKey(found), uid: found!, actions: [
          IconButton(icon: const Icon(Icons.person_add, color: moon), onPressed: () => add(found!)),
        ]),
      if (pending.isNotEmpty) head(t('طلبات الصداقة', 'Friend requests')),
      for (final l in pending) request(l),
      head(t('أصدقائي', 'My friends')),
      if (friends.isEmpty) Text(t('ما عندك أصدقاء لسا', 'No friends yet')),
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
            head(t('المحظورين', 'Blocked')),
            for (final d in docs)
              UserTile(key: ValueKey(d.id), uid: d.data()['user'] as String, actions: [
                TextButton(
                    onPressed: () => run(() => d.reference.delete()),
                    child: Text(t('فك الحظر', 'Unblock'))),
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
    purgeOld(widget.pair);
  }

  // Invite messages carry a 6-char room code; tapping one jumps straight in.
  Future<void> openInvite(Map<String, dynamic> m) async {
    final text = '${m['text'] ?? ''}';
    final match = RegExp(r'[A-Z0-9]{6}').firstMatch(text);
    if (match == null) return;
    final code = match.group(0)!;
    try {
      final room = await db.doc('codes/$code').get();
      if (!room.exists || !mounted) return;
      final me = await db.doc('users/${widget.me}').get();
      if (!mounted) return;
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => WatchPage(
                  pair: code,
                  me: widget.me,
                  name: code,
                  myName: '${me.data()?['name'] ?? ''}',
                  code: true)));
    } catch (_) {}
  }

  Future<void> edit(QueryDocumentSnapshot<Map<String, dynamic>> doc) async {
    var typed = '${doc.data()['text']}';
    final value = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(t('تعديل الرسالة', 'Edit message')),
        content: TextFormField(
            initialValue: typed,
            autofocus: true,
            maxLength: 1000,
            onChanged: (v) => typed = v),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: Text(t('إلغاء', 'Cancel'))),
          TextButton(
              onPressed: () => Navigator.pop(dialog, typed.trim()), child: Text(t('حفظ', 'Save'))),
        ],
      ),
    );
    if (value == null || value.isEmpty) return;
    try {
      await doc.reference.update({'text': value, 'edited': true});
    } catch (_) {
      if (mounted) say(context, t('ما زبط التعديل', 'The edit failed'));
    }
  }

  Future<void> options(QueryDocumentSnapshot<Map<String, dynamic>> doc) async {
    final m = doc.data();
    final mine = m['from'] == widget.me;
    final plain = m['image'] == null && m['audio'] == null && m['invite'] == null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (mine && plain)
            ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(t('تعديل', 'Edit')),
                onTap: () => Navigator.pop(sheet, 'edit')),
          ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(t('حذف لدي', 'Delete for me')),
              onTap: () => Navigator.pop(sheet, 'mine')),
          if (mine)
            ListTile(
                leading: const Icon(Icons.delete_forever, color: Colors.redAccent),
                title: Text(t('حذف لدى الطرفين', 'Delete for both')),
                onTap: () => Navigator.pop(sheet, 'both')),
        ]),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'edit') {
      await edit(doc);
      return;
    }
    try {
      if (choice == 'both') {
        await doc.reference.delete();
      } else {
        await doc.reference.update({
          'hidden': FieldValue.arrayUnion([widget.me])
        });
      }
    } catch (_) {
      if (mounted) say(context, t('ما انحذفت. تأكد من نشر القواعد الجديدة', 'Could not delete. Make sure the new rules are published'));
    }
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
      if (mounted) say(context, t('ما انبعتت الرسالة', 'The message was not sent'));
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
      if (mounted) say(context, t('الصورة كبيرة كتير', 'The photo is too big'));
      return;
    }
    await send({'image': data});
  }

  Future<void> remove({required bool block}) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(block
            ? '${t('حظر', 'Block')} ${widget.name}؟'
            : '${t('حذف', 'Remove')} ${widget.name}؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(t('لا', 'No'))),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(t('نعم', 'Yes'))),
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
      if (mounted) say(context, t('ما زبطت العملية', 'That did not work'));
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
      body = Text(t('🎙️ رسالة صوتية (قريباً بالتطبيق)', '🎙️ Voice message (coming soon)'), style: TextStyle(color: color));
    } else {
      body = Text('${m['text'] ?? ''}${m['edited'] == true ? '  (${t('معدلة', 'edited')})' : ''}',
          style: TextStyle(color: color, fontSize: 16));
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
        IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () => deleteConversation(context, widget.pair, widget.me)),
        IconButton(
            icon: const Icon(Icons.person_remove_outlined), onPressed: () => remove(block: false)),
      ]),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: messages,
              builder: (context, snap) {
                final docs = (snap.data?.docs ?? [])
                    .where((d) => visibleMessage(d.data(), widget.me))
                    .toList();
                return ListView.builder(
                  reverse: true,
                  padding: const EdgeInsets.all(12),
                  itemCount: docs.length,
                  itemBuilder: (context, i) => GestureDetector(
                      onLongPress: () => options(docs[i]),
                      onTap: () => openInvite(docs[i].data()),
                      child: bubble(docs[i].data())),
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
                  decoration: InputDecoration(hintText: t('اكتب رسالة', 'Type a message'), counterText: ''),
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

// Videos and pictures the app copied for itself. The person's own files are elsewhere.
List<File> cachedFiles() {
  final base = Directory.systemTemp.parent.path;
  final media = RegExp(r'\.(mp4|mov|mkv|webm|3gp|avi|jpg|jpeg|png|webp|part)$', caseSensitive: false);
  final found = <File>[];
  for (final name in ['cache', 'code_cache']) {
    try {
      found.addAll(Directory('$base/$name')
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((f) => media.hasMatch(f.path)));
    } catch (_) {}
  }
  return found;
}

class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key, required this.uid, required this.profile});
  final String uid;
  final Map<String, dynamic> profile;
  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  int size = 0;

  @override
  void initState() {
    super.initState();
    measure();
  }

  void measure() {
    var total = 0;
    for (final f in cachedFiles()) {
      try {
        total += f.lengthSync();
      } catch (_) {}
    }
    setState(() => size = total);
  }

  Future<void> clearCache() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(t('حذف الكاش؟', 'Clear the cache?')),
        content: Text(t('بتنمسح النسخ المؤقتة والأفلام يلي نزّلها التطبيق. فيديوهاتك ما بتنمسح.', 'The temporary copies and films downloaded by the app will be cleared. Your own videos are not touched.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(t('لا', 'No'))),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(t('احذف', 'Delete'))),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    for (final f in cachedFiles()) {
      try {
        f.deleteSync();
      } catch (_) {}
    }
    measure();
    say(context, t('انمسح الكاش', 'Cache cleared'));
  }

  void open(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));

  Widget item(IconData icon, String title, VoidCallback onTap) => ListTile(
        leading: Icon(icon, color: moon),
        title: Text(title),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      );

  Widget group(List<Widget> items) => Card(
        color: card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        child: Column(children: items),
      );

  @override
  Widget build(BuildContext context) => ListView(padding: const EdgeInsets.all(16), children: [
        Text(t('الإعدادات', 'Settings'),
            style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900)),
        const SizedBox(height: 16),
        Center(child: avatar(widget.profile['photo'], 48)),
        const SizedBox(height: 8),
        Text('${widget.profile['name']}\n@${widget.profile['username']}',
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 19)),
        const SizedBox(height: 16),
        group([
          item(Icons.person_outline, t('إدارة الملف الشخصي', 'Manage profile'),
              () => open(EditProfilePage(uid: widget.uid, profile: widget.profile))),
          item(Icons.lock_outline, t('تغيير كلمة المرور', 'Change password'),
              () => open(const PasswordPage())),
        ]),
        const SizedBox(height: 12),
        group([
          ValueListenableBuilder<bool>(
            valueListenable: english,
            builder: (context, isEnglish, _) => SwitchListTile(
              secondary: const Icon(Icons.language, color: moon),
              title: Text(t('اللغة الإنكليزية', 'English language')),
              value: isEnglish,
              onChanged: setEnglish,
            ),
          ),
        ]),
        const SizedBox(height: 12),
        group([
          item(Icons.delete_outline,
              '${t('حذف الكاش', 'Clear cache')} (${(size / (1024 * 1024)).toStringAsFixed(1)} MB)',
              clearCache),
          item(Icons.logout, t('تسجيل الخروج', 'Sign out'), () => auth.signOut()),
        ]),
      ]);
}

class EditProfilePage extends StatefulWidget {
  const EditProfilePage({super.key, required this.uid, required this.profile});
  final String uid;
  final Map<String, dynamic> profile;
  @override
  State<EditProfilePage> createState() => _EditProfilePageState();
}

class _EditProfilePageState extends State<EditProfilePage> {
  late final name = TextEditingController(text: '${widget.profile['name']}');
  late final username = TextEditingController(text: '${widget.profile['username']}');
  late String current = '${widget.profile['username']}';
  late String photo = '${widget.profile['photo'] ?? ''}';
  String? error;
  bool busy = false;
  bool busyEmail = false;

  // Changing the account's sign-in email needs the current password, and
  // Firebase only applies it once the new address confirms a link it sends.
  Future<void> changeEmail() async {
    final user = auth.currentUser;
    if (user?.email == null) return;
    final emailField = TextEditingController();
    final passField = TextEditingController();
    String? dialogError;
    final typed = await showDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, setDialog) => AlertDialog(
          title: Text(t('تغيير الإيميل', 'Change email')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: emailField,
              textDirection: TextDirection.ltr,
              keyboardType: TextInputType.emailAddress,
              decoration: InputDecoration(labelText: t('الإيميل الجديد', 'New email')),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: passField,
              obscureText: true,
              decoration:
                  InputDecoration(labelText: t('كلمة المرور الحالية', 'Current password')),
            ),
            if (dialogError != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(dialogError!, style: const TextStyle(color: Colors.redAccent)),
              ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialog), child: Text(t('إلغاء', 'Cancel'))),
            TextButton(
              onPressed: () async {
                if (!RegExp(r'^[^@]+@[^@]+\.[^@]+$').hasMatch(emailField.text.trim()) ||
                    passField.text.isEmpty) {
                  setDialog(() => dialogError =
                      t('حط إيميل صحيح وكلمة المرور', 'Enter a valid email and your password'));
                  return;
                }
                Navigator.pop(dialog, emailField.text.trim());
              },
              child: Text(t('تأكيد', 'Confirm')),
            ),
          ],
        ),
      ),
    );
    if (typed == null || !mounted) return;
    setState(() => busyEmail = true);
    try {
      await user!.reauthenticateWithCredential(
          EmailAuthProvider.credential(email: user.email!, password: passField.text));
      await user.verifyBeforeUpdateEmail(typed);
      if (mounted) {
        say(
            context,
            t('بعتنالك رابط تأكيد على الإيميل الجديد. أكده حتى يتغير.',
                'A confirmation link was sent to the new email. Confirm it to apply the change.'));
      }
    } catch (_) {
      if (mounted) {
        say(context,
            t('ما زبط تغيير الإيميل. تأكد من كلمة المرور والإيميل', 'Could not change the email. Check the password and the email'));
      }
    }
    if (mounted) setState(() => busyEmail = false);
  }

  Future<void> save() async {
    final user = username.text.trim().toLowerCase();
    if (name.text.trim().isEmpty || !usernameRule.hasMatch(user)) {
      setState(() => error = t('اكتب اسمك، واسم مستخدم 3 أحرف على الأقل (إنكليزي وأرقام و _)', 'Enter your name and a username of at least 3 characters (English letters, numbers, _)'));
      return;
    }
    setState(() {
      error = null;
      busy = true;
    });
    try {
      final batch = db.batch();
      if (user != current) {
        final taken = await db.doc('usernames/$user').get();
        if (taken.exists && taken.data()!['uid'] != widget.uid) {
          if (mounted) {
            setState(() {
              error = t('اسم المستخدم محجوز', 'That username is taken');
              busy = false;
            });
          }
          return;
        }
        if (!taken.exists) batch.set(db.doc('usernames/$user'), {'uid': widget.uid});
        batch.delete(db.doc('usernames/$current'));
      }
      batch.update(db.doc('users/${widget.uid}'),
          {'name': name.text.trim(), 'username': user, 'photo': photo});
      await batch.commit();
      current = user;
      if (!mounted) return;
      say(context, t('انحفظت التغييرات', 'Changes saved'));
      Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          error = t('ما انحفظ، تأكد من الإنترنت', 'Not saved, check your internet');
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Screen(title: t('الملف الشخصي', 'Profile'), children: [
        Center(child: avatar(photo, 56)),
        TextButton.icon(
          onPressed: () async {
            final picked = await pickPhoto();
            if (picked != null && mounted) setState(() => photo = picked);
          },
          icon: const Icon(Icons.photo_camera_outlined),
          label: Text(t('تغيير الصورة', 'Change photo')),
        ),
        field(name, t('الاسم الشخصي', 'Full name')),
        field(username, t('اسم المستخدم', 'Username')),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            const Icon(Icons.email_outlined, size: 18, color: Colors.white54),
            const SizedBox(width: 8),
            Expanded(
              child: Text('${auth.currentUser?.email ?? ''}',
                  style: const TextStyle(color: Colors.white54)),
            ),
            TextButton(
                onPressed: busyEmail ? null : changeEmail,
                child: Text(t('تغيير', 'Change'))),
          ]),
        ),
        if (error != null) Text(error!, style: const TextStyle(color: Colors.redAccent)),
        mainButton(t('حفظ', 'Save'), busy ? null : save),
      ]);
}

class PasswordPage extends StatefulWidget {
  const PasswordPage({super.key});
  @override
  State<PasswordPage> createState() => _PasswordPageState();
}

class _PasswordPageState extends State<PasswordPage> {
  final old = TextEditingController();
  final next = TextEditingController();
  final again = TextEditingController();
  String? oldError, nextError, againError, message;
  bool busy = false;

  Future<void> change() async {
    setState(() {
      oldError = old.text.isEmpty ? t('يرجى إدخال كلمة المرور القديمة', 'Please enter the old password') : null;
      nextError = next.text.length < 6 ? t('كلمة المرور لازم 6 أحرف على الأقل', 'The password must be at least 6 characters') : null;
      againError = next.text != again.text ? t('كلمتا المرور غير متطابقتين', "The passwords don't match") : null;
      message = null;
    });
    if (oldError != null || nextError != null || againError != null) return;
    setState(() => busy = true);
    try {
      final user = auth.currentUser!;
      await user.reauthenticateWithCredential(
          EmailAuthProvider.credential(email: user.email!, password: old.text));
      await user.updatePassword(next.text);
      if (!mounted) return;
      say(context, t('تغيرت كلمة المرور', 'Password changed'));
      Navigator.pop(context);
      return;
    } on FirebaseAuthException catch (e) {
      if (!mounted) return;
      if (e.code == 'wrong-password' || e.code == 'invalid-credential') {
        setState(() => oldError = t('كلمة المرور القديمة غلط', 'The old password is wrong'));
      } else {
        setState(() => message = authMessage(e));
      }
    } catch (e) {
      if (mounted) setState(() => message = authMessage(e));
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> forgot() async {
    var result = t('بعتنالك رابط على إيميلك. شوف مجلد Spam كمان.', 'We sent a link to your email. Check Spam too.');
    try {
      await auth.sendPasswordResetEmail(email: auth.currentUser!.email!);
    } catch (e) {
      result = authMessage(e);
    }
    if (mounted) setState(() => message = result);
  }

  @override
  Widget build(BuildContext context) => Screen(title: t('تغيير كلمة المرور', 'Change password'), children: [
        field(old, t('كلمة المرور القديمة', 'Old password'), error: oldError, secret: true),
        field(next, t('كلمة المرور الجديدة', 'New password'), error: nextError, secret: true),
        field(again, t('تأكيد كلمة المرور الجديدة', 'Confirm new password'), error: againError, secret: true),
        if (message != null) Text(message!, textAlign: TextAlign.center),
        mainButton(t('تغيير', 'Change'), busy ? null : change),
        TextButton(onPressed: forgot, child: Text(t('نسيت كلمة المرور؟ ابعتلي رابط', 'Forgot the password? Send me a link'))),
      ]);
}
