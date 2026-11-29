import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sembast/sembast.dart';
import 'package:sembast/sembast_io.dart' show databaseFactoryIo;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/note_model.dart';

class StorageService {
  // Database
  Database? _databaseInstance;
  Future<Database>? _databaseOpening;

  final _notesStore = stringMapStoreFactory.store('notes');

  Future<Database> _getDatabase() async {
    if (_databaseInstance != null) {
      return _databaseInstance!;
    }

    if (_databaseOpening != null) {
      return _databaseOpening!;
    }

    _databaseOpening = _openDatabase();

    try {
      _databaseInstance = await _databaseOpening!;
      return _databaseInstance!;
    } finally {
      _databaseOpening = null;
    }
  }

  Future<Database> _openDatabase() async {
    final directory = await getApplicationSupportDirectory();

    await directory.create(recursive: true);

    final databaseFile = path.join(directory.path, 'pawnotes.db');

    return databaseFactoryIo.openDatabase(databaseFile);
  }

  // Storage keys
  static const String _key = 'user_notes';
  static const String _legacyPrivateNotesKey = 'legacy_private_notes';
  static const String _privateVaultKey = 'private_notes_vault';
  static const String _privateDataKey = 'private_notes_encrypted';
  static const String _appLockKey = 'app_lock_credentials';

  static const String _themeKey = 'user_theme';
  static const String _themeImageKey = 'user_theme_image';
  static const String _darkModeKey = 'user_dark_mode';
  static const String _fontKey = 'user_font_family';

  // Encryption
  static const String _verificationText = 'PawNotes private vault v1';

  static const int _kdfIterations = 180000;

  SecretKey? _unlockedKey;

  final AesGcm _cipher = AesGcm.with256bits();

  final Pbkdf2 _kdf = Pbkdf2.hmacSha256(iterations: _kdfIterations, bits: 256);

  // Migrate old notes
  Future<void> _migrateLegacyNotesIfNeeded(SharedPreferences prefs) async {
    final encodedData = prefs.getString(_key);

    if (encodedData == null) return;

    final oldNotes = _decodeNotes(encodedData);

    final publicNotes = oldNotes.where((note) => !note.isPrivate).toList();

    final privateNotes = oldNotes.where((note) => note.isPrivate).toList();

    if (publicNotes.isNotEmpty) {
      final db = await _getDatabase();

      await db.transaction((transaction) async {
        for (final note in publicNotes) {
          await _notesStore.record(note.id).put(transaction, note.toMap());
        }
      });
    }

    if (privateNotes.isNotEmpty) {
      final existingPrivateNotes = _decodeNotes(
        prefs.getString(_legacyPrivateNotesKey) ?? '[]',
      );

      final merged = <String, Note>{
        for (final note in existingPrivateNotes) note.id: note,
        for (final note in privateNotes) note.id: note,
      };

      await prefs.setString(
        _legacyPrivateNotesKey,
        jsonEncode(merged.values.map((note) => note.toMap()).toList()),
      );
    }

    await prefs.remove(_key);
  }

  // Save notes
  Future<void> saveNotes(List<Note> notes) async {
    final prefs = await SharedPreferences.getInstance();

    await _migrateLegacyNotesIfNeeded(prefs);

    final privateNotes = notes.where((note) => note.isPrivate).toList();

    if (privateNotes.isNotEmpty && _unlockedKey == null) {
      throw StateError('Buka folder pribadi sebelum mengubah catatan privat.');
    }

    final publicNotes = notes.where((note) => !note.isPrivate).toList();

    final db = await _getDatabase();

    await db.transaction((transaction) async {
      await _notesStore.delete(transaction);

      for (final note in publicNotes) {
        await _notesStore.record(note.id).put(transaction, note.toMap());
      }
    });

    if (_unlockedKey != null) {
      await prefs.setString(
        _privateDataKey,
        await _encryptText(
          jsonEncode(privateNotes.map((note) => note.toMap()).toList()),
        ),
      );
    }
  }

  // Load notes
  Future<List<Note>> loadNotes() async {
    final prefs = await SharedPreferences.getInstance();

    await _migrateLegacyNotesIfNeeded(prefs);

    final db = await _getDatabase();

    final snapshots = await _notesStore.find(db);

    final notes = snapshots
        .map(
          (snapshot) => Note.fromMap(Map<String, dynamic>.from(snapshot.value)),
        )
        .where((note) => !note.isPrivate)
        .toList();

    notes.sort((first, second) => second.date.compareTo(first.date));

    return notes;
  }

  // Private vault
  Future<bool> hasPrivateVault() async {
    final prefs = await SharedPreferences.getInstance();

    return prefs.getString(_privateVaultKey) != null;
  }

  Future<String?> privateCredentialType() async {
    final prefs = await SharedPreferences.getInstance();

    final encoded = prefs.getString(_privateVaultKey);

    if (encoded == null) return null;

    return (jsonDecode(encoded) as Map<String, dynamic>)['type'] as String?;
  }

  // App lock
  Future<bool> hasAppLock() async {
    final prefs = await SharedPreferences.getInstance();

    return prefs.getString(_appLockKey) != null;
  }

  Future<String?> appLockCredentialType() async {
    final prefs = await SharedPreferences.getInstance();

    final encoded = prefs.getString(_appLockKey);

    if (encoded == null) return null;

    return (jsonDecode(encoded) as Map<String, dynamic>)['type'] as String?;
  }

  Future<void> configureAppLock(
    String credential, {
    required bool isPin,
  }) async {
    if (isPin
        ? !RegExp(r'^\d{4}$').hasMatch(credential)
        : credential.length < 6) {
      throw ArgumentError(
        'PIN harus 4 angka atau kata sandi minimal 6 karakter.',
      );
    }

    final salt = SecretKeyData.random(length: 16).bytes;

    final key = await _deriveKey(credential, salt);

    final verifier = await _encryptText('PawNotes app lock v1', key: key);

    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      _appLockKey,
      jsonEncode({
        'type': isPin ? 'pin' : 'password',
        'salt': base64Encode(salt),
        'verifier': verifier,
      }),
    );
  }

  Future<bool> verifyAppLock(String credential) async {
    final prefs = await SharedPreferences.getInstance();

    final encoded = prefs.getString(_appLockKey);

    if (encoded == null) return true;

    final lock = jsonDecode(encoded) as Map<String, dynamic>;

    final key = await _deriveKey(
      credential,
      base64Decode(lock['salt'] as String),
    );

    try {
      return await _decryptText(lock['verifier'] as String, key: key) ==
          'PawNotes app lock v1';
    } on SecretBoxAuthenticationError {
      return false;
    }
  }

  Future<void> disableAppLock() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(_appLockKey);
  }

  // Create private vault
  Future<List<Note>> createPrivateVault(
    String credential, {
    required bool isPin,
  }) async {
    if (isPin
        ? !RegExp(r'^\d{4}$').hasMatch(credential)
        : credential.length < 6) {
      throw ArgumentError(
        'PIN harus 4 angka atau kata sandi minimal 6 karakter.',
      );
    }

    final prefs = await SharedPreferences.getInstance();

    await _migrateLegacyNotesIfNeeded(prefs);

    if (prefs.getString(_privateVaultKey) != null) {
      throw StateError('Kunci folder pribadi sudah dibuat.');
    }

    final salt = SecretKeyData.random(length: 16).bytes;

    final key = await _deriveKey(credential, salt);

    final verifier = await _encryptText(_verificationText, key: key);

    final oldPrivate = _decodeNotes(
      prefs.getString(_legacyPrivateNotesKey) ?? '[]',
    );

    final encryptedPrivate = await _encryptText(
      jsonEncode(oldPrivate.map((note) => note.toMap()).toList()),
      key: key,
    );

    await prefs.setString(
      _privateVaultKey,
      jsonEncode({
        'type': isPin ? 'pin' : 'password',
        'salt': base64Encode(salt),
        'verifier': verifier,
      }),
    );

    await prefs.setString(_privateDataKey, encryptedPrivate);

    await prefs.remove(_legacyPrivateNotesKey);

    _unlockedKey = key;

    return oldPrivate;
  }

  // Unlock private vault
  Future<List<Note>?> unlockPrivateVault(String credential) async {
    final prefs = await SharedPreferences.getInstance();

    await _migrateLegacyNotesIfNeeded(prefs);

    final encodedVault = prefs.getString(_privateVaultKey);

    if (encodedVault == null) return null;

    final vault = jsonDecode(encodedVault) as Map<String, dynamic>;

    final salt = base64Decode(vault['salt'] as String);

    final key = await _deriveKey(credential, salt);

    try {
      final verifier = await _decryptText(
        vault['verifier'] as String,
        key: key,
      );

      if (verifier != _verificationText) {
        return null;
      }

      final encryptedNotes = prefs.getString(_privateDataKey);

      final storedNotes = encryptedNotes == null
          ? <Note>[]
          : _decodeNotes(await _decryptText(encryptedNotes, key: key));

      final legacyPrivateNotes = _decodeNotes(
        prefs.getString(_legacyPrivateNotesKey) ?? '[]',
      );

      final merged = <String, Note>{
        for (final note in legacyPrivateNotes) note.id: note,
        for (final note in storedNotes) note.id: note,
      };

      _unlockedKey = key;

      if (legacyPrivateNotes.isNotEmpty) {
        await prefs.setString(
          _privateDataKey,
          await _encryptText(
            jsonEncode(merged.values.map((note) => note.toMap()).toList()),
            key: key,
          ),
        );

        await prefs.remove(_legacyPrivateNotesKey);
      }

      return merged.values.toList();
    } on SecretBoxAuthenticationError {
      return null;
    }
  }

  void lockPrivateVault() {
    _unlockedKey = null;
  }

  // Encryption helpers
  Future<SecretKey> _deriveKey(String credential, List<int> salt) =>
      _kdf.deriveKeyFromPassword(password: credential, nonce: salt);

  Future<String> _encryptText(String value, {SecretKey? key}) async {
    final secretKey = key ?? _unlockedKey;

    if (secretKey == null) {
      throw StateError('Folder pribadi belum dibuka.');
    }

    final box = await _cipher.encrypt(utf8.encode(value), secretKey: secretKey);

    return jsonEncode({
      'nonce': base64Encode(box.nonce),
      'cipherText': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
  }

  Future<String> _decryptText(String encoded, {required SecretKey key}) async {
    final box = jsonDecode(encoded) as Map<String, dynamic>;

    final secretBox = SecretBox(
      base64Decode(box['cipherText'] as String),
      nonce: base64Decode(box['nonce'] as String),
      mac: Mac(base64Decode(box['mac'] as String)),
    );

    return utf8.decode(await _cipher.decrypt(secretBox, secretKey: key));
  }

  // Convert JSON
  List<Note> _decodeNotes(String encoded) {
    final decoded = jsonDecode(encoded) as List<dynamic>;

    return decoded
        .map((item) => Note.fromMap(item as Map<String, dynamic>))
        .toList();
  }

  // Theme
  Future<void> saveTheme(int colorValue) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setInt(_themeKey, colorValue);
  }

  Future<int?> loadTheme() async {
    final prefs = await SharedPreferences.getInstance();

    return prefs.getInt(_themeKey);
  }

  Future<void> saveThemeImage(String? imagePath) async {
    final prefs = await SharedPreferences.getInstance();

    if (imagePath == null) {
      await prefs.remove(_themeImageKey);
    } else {
      await prefs.setString(_themeImageKey, imagePath);
    }
  }

  Future<String?> loadThemeImage() async {
    final prefs = await SharedPreferences.getInstance();

    return prefs.getString(_themeImageKey);
  }

  // App settings
  Future<({bool isDarkMode, String? fontFamily})> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();

    return (
      isDarkMode: prefs.getBool(_darkModeKey) ?? false,
      fontFamily: prefs.getString(_fontKey),
    );
  }

  Future<void> saveSettings({
    required bool isDarkMode,
    required String? fontFamily,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setBool(_darkModeKey, isDarkMode);

    if (fontFamily == null) {
      await prefs.remove(_fontKey);
    } else {
      await prefs.setString(_fontKey, fontFamily);
    }
  }
}
