import 'dart:convert';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../models/book_models.dart';

class BookRoleMapping {
  final String id;
  final String bookId;
  final String roleName;
  final List<String> aliases;
  final String roleType; // 'narrator' | 'character'
  final String engineKind; // 'kokoro_v11' | 'qwen3_06b'
  final String voiceId;
  final double speed;
  final int updatedAt;

  const BookRoleMapping({
    required this.id,
    required this.bookId,
    required this.roleName,
    this.aliases = const [],
    required this.roleType,
    required this.engineKind,
    required this.voiceId,
    this.speed = 1.0,
    required this.updatedAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'book_id': bookId,
        'role_name': roleName,
        'aliases_json': jsonEncode(aliases),
        'role_type': roleType,
        'engine_kind': engineKind,
        'voice_id': voiceId,
        'speed': speed,
        'updated_at': updatedAt,
      };

  factory BookRoleMapping.fromMap(Map<String, Object?> map) => BookRoleMapping(
        id: map['id'] as String,
        bookId: map['book_id'] as String,
        roleName: map['role_name'] as String,
        aliases: ((jsonDecode((map['aliases_json'] as String?) ?? '[]')) as List)
            .map((e) => e.toString())
            .toList(),
        roleType: map['role_type'] as String,
        engineKind: map['engine_kind'] as String,
        voiceId: map['voice_id'] as String,
        speed: ((map['speed'] as num?) ?? 1.0).toDouble(),
        updatedAt: (map['updated_at'] as int?) ?? 0,
      );
}

class BookPronunciation {
  final String id;
  final String bookId;
  final String sourceText;
  final String replaceText;
  final int updatedAt;

  const BookPronunciation({
    required this.id,
    required this.bookId,
    required this.sourceText,
    required this.replaceText,
    required this.updatedAt,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'book_id': bookId,
        'source_text': sourceText,
        'replace_text': replaceText,
        'updated_at': updatedAt,
      };

  factory BookPronunciation.fromMap(Map<String, Object?> map) =>
      BookPronunciation(
        id: map['id'] as String,
        bookId: map['book_id'] as String,
        sourceText: map['source_text'] as String,
        replaceText: map['replace_text'] as String,
        updatedAt: (map['updated_at'] as int?) ?? 0,
      );
}

class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  Database? _db;

  Future<Database> get database async {
    if (_db != null) return _db!;
    final dir = await getApplicationDocumentsDirectory();
    final dbPath = p.join(dir.path, 'novel_reader_v3.db');
    _db = await openDatabase(
      dbPath,
      version: 4,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
    return _db!;
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 4) {
      await _createPronunciationsTable(db);
    }
  }

  Future<void> _createPronunciationsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS book_pronunciations (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        source_text TEXT NOT NULL,
        replace_text TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
    ''');
    await db.execute('''
      CREATE UNIQUE INDEX IF NOT EXISTS idx_book_pronunciations_unique
        ON book_pronunciations(book_id, source_text);
    ''');
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE books (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        author TEXT,
        format TEXT NOT NULL,
        file_path TEXT NOT NULL,
        total_chapters INTEGER NOT NULL,
        last_chapter_idx INTEGER DEFAULT 0,
        last_paragraph_idx INTEGER DEFAULT 0,
        last_char_offset INTEGER DEFAULT 0,
        last_read_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        is_deleted INTEGER DEFAULT 0
      );
    ''');
    await db.execute('CREATE INDEX idx_books_last_read ON books(last_read_at DESC);');

    await db.execute('''
      CREATE TABLE chapters (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        chapter_idx INTEGER NOT NULL,
        title TEXT NOT NULL,
        content_offset INTEGER DEFAULT 0,
        content_len INTEGER DEFAULT 0,
        content TEXT
      );
    ''');
    await db.execute('CREATE UNIQUE INDEX idx_chapters_book_idx ON chapters(book_id, chapter_idx);');

    await db.execute('''
      CREATE TABLE annotations (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        chapter_idx INTEGER NOT NULL,
        paragraph_idx INTEGER NOT NULL,
        start_offset INTEGER NOT NULL,
        end_offset INTEGER NOT NULL,
        type TEXT NOT NULL,
        color_value INTEGER NOT NULL,
        quote_text TEXT NOT NULL,
        note_text TEXT,
        updated_at INTEGER NOT NULL,
        is_deleted INTEGER DEFAULT 0
      );
    ''');
    await db.execute('CREATE INDEX idx_annotations_book_ch ON annotations(book_id, chapter_idx);');

    await db.execute('''
      CREATE TABLE book_roles (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        role_name TEXT NOT NULL,
        aliases_json TEXT DEFAULT '[]',
        role_type TEXT NOT NULL,
        engine_kind TEXT NOT NULL,
        voice_id TEXT NOT NULL,
        speed REAL DEFAULT 1.0,
        updated_at INTEGER NOT NULL
      );
    ''');
    await db.execute('CREATE UNIQUE INDEX idx_book_roles_unique ON book_roles(book_id, engine_kind, role_name);');

    await db.execute('''
      CREATE TABLE chapter_role_segments (
        id TEXT PRIMARY KEY,
        book_id TEXT NOT NULL,
        chapter_idx INTEGER NOT NULL,
        paragraph_idx INTEGER NOT NULL,
        sentence_idx INTEGER NOT NULL,
        role_name TEXT NOT NULL,
        confidence REAL DEFAULT 1.0,
        source TEXT DEFAULT 'rule'
      );
    ''');

    await db.execute('''
      CREATE TABLE model_packages (
        model_id TEXT PRIMARY KEY,
        version TEXT NOT NULL,
        engine_kind TEXT NOT NULL,
        local_dir TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        status TEXT NOT NULL,
        installed_at INTEGER NOT NULL
      );
    ''');

    await _createPronunciationsTable(db);
  }

  Future<List<Book>> listBooks() async {
    final db = await database;
    final rows = await db.query(
      'books',
      where: 'is_deleted = 0',
      orderBy: 'last_read_at DESC',
    );
    return rows.map(Book.fromMap).toList();
  }

  Future<void> insertBookWithChapters(Book book, List<ChapterRecord> chapters) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert('books', book.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
      final batch = txn.batch();
      for (final ch in chapters) {
        batch.insert('chapters', ch.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> updateBookProgress(
    String bookId,
    int chapterIdx,
    int paragraphIdx,
    int charOffset,
  ) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'books',
      {
        'last_chapter_idx': chapterIdx,
        'last_paragraph_idx': paragraphIdx,
        'last_char_offset': charOffset,
        'last_read_at': now,
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  Future<void> updateBookMetadata({
    required String bookId,
    required String title,
    required String author,
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'books',
      {
        'title': title.trim(),
        'author': author.trim().isEmpty ? '未知作者' : author.trim(),
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  Future<void> softDeleteBook(String bookId) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'books',
      {'is_deleted': 1, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  Future<List<Map<String, Object?>>> listChapterToc(String bookId) async {
    final db = await database;
    return db.query(
      'chapters',
      columns: ['chapter_idx', 'title'],
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'chapter_idx ASC',
    );
  }

  Future<List<ChapterRecord>> listChaptersForSearch(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'chapters',
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'chapter_idx ASC',
    );
    return rows.map(ChapterRecord.fromMap).toList();
  }

  Future<ChapterRecord?> getChapter(String bookId, int chapterIdx) async {
    final db = await database;
    final rows = await db.query(
      'chapters',
      where: 'book_id = ? AND chapter_idx = ?',
      whereArgs: [bookId, chapterIdx],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return ChapterRecord.fromMap(rows.first);
  }

  Future<List<BookAnnotation>> listAnnotations(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'annotations',
      where: 'book_id = ? AND is_deleted = 0',
      whereArgs: [bookId],
      orderBy: 'chapter_idx ASC, paragraph_idx ASC, updated_at DESC',
    );
    return rows.map(BookAnnotation.fromMap).toList();
  }

  Future<void> upsertAnnotation(BookAnnotation ann) async {
    final db = await database;
    await db.insert(
      'annotations',
      ann.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteAnnotation(String id) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'annotations',
      {'is_deleted': 1, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<List<BookRoleMapping>> listBookRoles(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'book_roles',
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'role_type DESC, role_name ASC',
    );
    return rows.map(BookRoleMapping.fromMap).toList();
  }

  Future<void> upsertBookRole(BookRoleMapping role) async {
    final db = await database;
    await db.insert(
      'book_roles',
      role.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteBookRole(String id) async {
    final db = await database;
    await db.delete('book_roles', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> clearCustomBookRoles(String bookId, String engineKind) async {
    final db = await database;
    await db.delete(
      'book_roles',
      where: "book_id = ? AND engine_kind = ? AND role_type != 'narrator'",
      whereArgs: [bookId, engineKind],
    );
  }

  Future<void> clearAllCustomBookRoles(String bookId) async {
    final db = await database;
    await db.delete(
      'book_roles',
      where: "book_id = ? AND role_type != 'narrator'",
      whereArgs: [bookId],
    );
  }

  Future<List<Map<String, Object?>>> listInstalledModels() async {
    final db = await database;
    return db.query('model_packages', where: "status = 'installed'");
  }

  Future<void> upsertModelPackage({
    required String modelId,
    required String version,
    required String engineKind,
    required String localDir,
    required int sizeBytes,
    required String status,
  }) async {
    final db = await database;
    await db.insert(
      'model_packages',
      {
        'model_id': modelId,
        'version': version,
        'engine_kind': engineKind,
        'local_dir': localDir,
        'size_bytes': sizeBytes,
        'status': status,
        'installed_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteModelPackage(String modelId) async {
    final db = await database;
    await db.delete('model_packages', where: 'model_id = ?', whereArgs: [modelId]);
  }

  Future<List<BookPronunciation>> listBookPronunciations(String bookId) async {
    final db = await database;
    final rows = await db.query(
      'book_pronunciations',
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'updated_at DESC',
    );
    return rows.map(BookPronunciation.fromMap).toList();
  }

  Future<void> upsertBookPronunciation(BookPronunciation rule) async {
    final db = await database;
    await db.insert(
      'book_pronunciations',
      rule.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteBookPronunciation(String id) async {
    final db = await database;
    await db.delete('book_pronunciations', where: 'id = ?', whereArgs: [id]);
  }
}
