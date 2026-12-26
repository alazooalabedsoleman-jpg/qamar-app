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

class _HomePageState extends State<HomePage> {
  int tab = 0;
  late final friends =
      db.collection('friends').where('users', arrayContains: widget.uid).snapshots();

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
        StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: friends,
          builder: (context, snap) {
            final docs = snap.data?.docs ?? [];
            final accepted = docs.where((d) => d.data()['status'] == 'accepted').length;
            final requests = docs
                .where((d) => d.data()['status'] == 'pending' && d.data()['from'] != widget.uid)
                .length;
            return Row(children: [stat('أصدقاء', accepted), stat('طلبات', requests)]);
          },
        ),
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
      soon(Icons.chat_bubble_outline, 'التواصل جاي بالمرحلة الجاية'),
      account(),
    ];
    return Scaffold(
      body: SafeArea(child: pages[tab]),
      bottomNavigationBar: NavigationBar(
        backgroundColor: card,
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), label: 'الرئيسية'),
          NavigationDestination(icon: Icon(Icons.movie_outlined), label: 'المشاهدة'),
          NavigationDestination(icon: Icon(Icons.chat_bubble_outline), label: 'التواصل'),
          NavigationDestination(icon: Icon(Icons.person_outline), label: 'حسابي'),
        ],
      ),
    );
  }
}
