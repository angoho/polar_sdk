import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'src/foreground.dart';
import 'src/ppg_controller.dart';
import 'src/scheduler.dart';
import 'src/ui/home_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Required before starting the Android foreground service.
  FlutterForegroundTask.initCommunicationPort();
  runApp(const PolarPpgApp());
}

class PolarPpgApp extends StatefulWidget {
  const PolarPpgApp({super.key});

  @override
  State<PolarPpgApp> createState() => _PolarPpgAppState();
}

class _PolarPpgAppState extends State<PolarPpgApp>
    with WidgetsBindingObserver {
  late final RecordingForegroundService _foreground =
      RecordingForegroundService();
  // The controller and the scheduler share one foreground service: manual
  // recordings run under it too, so they survive the app being backgrounded.
  late final PpgController _controller = PpgController(foreground: _foreground);
  late final ScheduleController _schedule = ScheduleController(
    controller: _controller,
    foreground: _foreground,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _schedule.onLifecycleChanged(state);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _schedule.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Polar 176 Hz PPG',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0F766E)),
        useMaterial3: true,
      ),
      home: HomePage(controller: _controller, schedule: _schedule),
    );
  }
}
