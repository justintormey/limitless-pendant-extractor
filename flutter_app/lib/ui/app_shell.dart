import 'package:flutter/material.dart';

import '../services/limitless_connection.dart';
import '../services/transcript_store.dart';
import '../services/transcription_service.dart';
import 'history_page.dart';
import 'home_page.dart';
import 'settings_page.dart';

/// Root navigation shell with bottom tab bar: Home / History / Settings.
class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.connection,
    required this.transcription,
    required this.store,
  });

  final LimitlessConnection connection;
  final TranscriptionService transcription;
  final TranscriptStore store;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _currentIndex = 0;

  late final List<Widget> _pages;

  @override
  void initState() {
    super.initState();
    _pages = [
      HomePage(
        connection: widget.connection,
        transcription: widget.transcription,
      ),
      HistoryPage(store: widget.store),
      SettingsPage(
        store: widget.store,
        transcription: widget.transcription,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: _pages,
      ),
      bottomNavigationBar: Theme(
        data: Theme.of(context).copyWith(
          splashColor: Colors.transparent,
          highlightColor: Colors.transparent,
        ),
        child: BottomNavigationBar(
          currentIndex: _currentIndex,
          onTap: (index) => setState(() => _currentIndex = index),
          backgroundColor: const Color(0xFF0D0D0D),
          selectedItemColor: Colors.blue,
          unselectedItemColor: Colors.white38,
          type: BottomNavigationBarType.fixed,
          selectedFontSize: 11,
          unselectedFontSize: 11,
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.home_outlined),
              activeIcon: Icon(Icons.home),
              label: 'Home',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.history_outlined),
              activeIcon: Icon(Icons.history),
              label: 'History',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.settings_outlined),
              activeIcon: Icon(Icons.settings),
              label: 'Settings',
            ),
          ],
        ),
      ),
    );
  }
}
