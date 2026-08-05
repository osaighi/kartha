import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/nav_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Landscape is what a windscreen mount usually is, but portrait is what a
  // phone in a vent clip is. Allow both rather than guessing.
  SystemChrome.setPreferredOrientations(DeviceOrientation.values);
  runApp(const KarthaApp());
}

class KarthaApp extends StatelessWidget {
  const KarthaApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Kartha',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF2563EB),
            brightness: Brightness.dark,
          ),
          useMaterial3: true,
        ),
        home: const NavScreen(),
      );
}
