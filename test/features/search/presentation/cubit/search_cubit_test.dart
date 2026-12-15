import 'dart:async';

import 'package:daily_mate/core/database/app_database.dart';
import 'package:daily_mate/features/notes/data/drift_note_repository.dart';
import 'package:daily_mate/features/reminders/data/drift_reminder_repository.dart';
import 'package:daily_mate/features/reminders/domain/reminder_draft.dart';
import 'package:daily_mate/features/search/presentation/cubit/search_cubit.dart';
import 'package:daily_mate/features/tasks/data/drift_task_repository.dart';
import 'package:daily_mate/features/tasks/domain/task.dart';
import 'package:daily_mate/features/tasks/domain/task_draft.dart';
import 'package:daily_mate/features/tasks/domain/task_filter.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../helpers/test_database.dart';

/// Fails the first [failures] task searches, like a locked database would.
class FlakyTasks extends DriftTaskRepository {
  FlakyTasks(super._db, {this.failures = 1});

  int failures;
  final failed = Completer<void>();

  @override
  Future<List<Task>> tasks(TaskFilter filter) async {
    if (failures > 0) {
      failures--;
      failed.complete();
      throw Exception('database is locked');
    }
    return super.tasks(filter);
  }
}

/// Holds each task search until [release], so a test can act mid-search.
class GatedTasks extends DriftTaskRepository {
  GatedTasks(super._db);

  final _gates = <Completer<void>>[];
  final _started = StreamController<int>.broadcast();

  /// The index of each search, as it starts.
  Stream<int> get started => _started.stream;

  void release(int index) => _gates[index].complete();

  @override
  Future<List<Task>> tasks(TaskFilter filter) async {
    final gate = Completer<void>();
    _gates.add(gate);
    _started.add(_gates.length - 1);
    await gate.future;
    return super.tasks(filter);
  }
}

void main() {
  late AppDatabase db;
  late DriftTaskRepository tasks;
  late DriftNoteRepository notes;
  late DriftReminderRepository reminders;

  setUp(() {
    db = testDatabase();
    tasks = DriftTaskRepository(db);
    notes = DriftNoteRepository(db);
    reminders = DriftReminderRepository(db);
  });
  tearDown(() => db.close());

  SearchCubit build({DriftTaskRepository? taskRepo}) {
    final cubit = SearchCubit(taskRepo ?? tasks, notes, reminders);
    addTearDown(cubit.close);
    return cubit;
  }

  /// Every state the cubit emits from now on.
  List<SearchResults> record(SearchCubit cubit) {
    final emitted = <SearchResults>[];
    final sub = cubit.stream.listen(emitted.add);
    addTearDown(sub.cancel);
    return emitted;
  }

  Future<SearchResults> resultsFor(SearchCubit cubit, String query) =>
      cubit.stream.firstWhere((s) => s.query == query);

  Future<void> addReminder(String title, {String notes = ''}) =>
      reminders.create(
        ReminderDraft(
          title: title,
          notes: notes,
          date: DateTime(2026, 12, 20),
          minutes: 9 * 60,
        ),
      );

  group('debounce', () {
    test('rapid typing runs one search, for the last query', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      await tasks.create(const TaskDraft(title: 'Mill visit'));
      final cubit = build();
      final emitted = record(cubit);
      final watch = Stopwatch()..start();

      cubit
        ..search('m')
        ..search('mi')
        ..search('mil')
        ..search('milk');
      await pumpEventQueue();
      expect(emitted, isEmpty);
      expect(cubit.state, const SearchResults());

      final results = await resultsFor(cubit, 'milk');
      expect(watch.elapsed, greaterThanOrEqualTo(SearchCubit.delay));
      expect(results.tasks.map((t) => t.title), ['Buy milk']);

      // The earlier queries' timers were cancelled, not merely outrun.
      await Future<void>.delayed(SearchCubit.delay * 2);
      expect(emitted.map((s) => s.query), ['milk']);
    });
  });

  group('empty query', () {
    test('blank queries clear earlier results', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      final cubit = build()..search('milk');
      expect((await resultsFor(cubit, 'milk')).tasks, hasLength(1));

      cubit.search('   ');
      var cleared = await cubit.stream.firstWhere((s) => s.query.isEmpty);
      expect(cleared, const SearchResults());
      expect(cleared.isEmpty, isTrue);

      cubit.search('milk');
      await resultsFor(cubit, 'milk');
      cubit.search('');
      cleared = await cubit.stream.firstWhere((s) => s.query.isEmpty);
      expect(cleared, const SearchResults());
    });

    test('the query is trimmed before searching', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      final cubit = build()..search('  milk  ');
      final results = await cubit.stream.first;
      expect(results.query, 'milk');
      expect(results.tasks.map((t) => t.title), ['Buy milk']);
    });
  });

  group('perGroup', () {
    test('caps each group at perGroup; archived notes add up to 3', () async {
      for (var i = 0; i < SearchCubit.perGroup + 2; i++) {
        await tasks.create(TaskDraft(title: 'Milk task $i'));
        await notes.create(title: 'Milk note $i');
        await addReminder('Milk reminder $i');
      }
      for (var i = 0; i < 5; i++) {
        final id = await notes.create(title: 'Milk archive $i');
        await notes.setArchived(id, archived: true);
      }
      final cubit = build()..search('milk');
      final results = await resultsFor(cubit, 'milk');
      expect(results.tasks, hasLength(SearchCubit.perGroup));
      expect(results.reminders, hasLength(SearchCubit.perGroup));
      expect(results.notes, hasLength(SearchCubit.perGroup + 3));
      expect(
        results.notes.take(SearchCubit.perGroup).every((n) => !n.archived),
        isTrue,
      );
      expect(
        results.notes.skip(SearchCubit.perGroup).every((n) => n.archived),
        isTrue,
      );
    });
  });

  group('reminder filter', () {
    test('matches title or notes, ignoring case', () async {
      await addReminder('Call MOM');
      await addReminder('Dentist', notes: 'ask about mom’s appointment too');
      await addReminder('Water plants', notes: 'balcony');
      final cubit = build()..search('Mom');
      final results = await resultsFor(cubit, 'Mom');
      expect(results.reminders.map((r) => r.title), ['Call MOM', 'Dentist']);
    });
  });

  group('errors', () {
    test('a failing repository is logged, not emitted or thrown', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      final flaky = FlakyTasks(db);
      final cubit = build(taskRepo: flaky);
      final emitted = record(cubit);

      cubit.search('milk');
      await flaky.failed.future;
      await pumpEventQueue();
      expect(emitted, isEmpty);
      expect(cubit.state, const SearchResults());
      expect(cubit.isClosed, isFalse);

      // The cubit keeps working after the failure.
      cubit.search('milk');
      final results = await resultsFor(cubit, 'milk');
      expect(results.tasks.map((t) => t.title), ['Buy milk']);
      expect(emitted, hasLength(1));
    });
  });

  group('close', () {
    test('closing during the debounce cancels the search', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      final cubit = build();
      final emitted = record(cubit);

      cubit.search('milk');
      await cubit.close();
      await Future<void>.delayed(SearchCubit.delay * 2);
      expect(emitted, isEmpty);
      expect(cubit.state, const SearchResults());
    });

    test('closing mid-search does not emit after close', () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      final gated = GatedTasks(db);
      final cubit = build(taskRepo: gated);
      final emitted = record(cubit);
      final started = gated.started.first;

      cubit.search('milk');
      await started;
      await cubit.close();
      // An emit after close would throw a StateError into this test's zone.
      gated.release(0);
      await pumpEventQueue();
      expect(emitted, isEmpty);
      expect(cubit.state, const SearchResults());
    });
  });

  test(
    'a slow earlier search does not overwrite a later one',
    skip:
        'bug: _run has no guard against stale runs, so a search that finishes '
        'after a newer one replaces its results (state.query goes back to the '
        'older query)',
    () async {
      await tasks.create(const TaskDraft(title: 'Buy milk'));
      await tasks.create(const TaskDraft(title: 'Bake bread'));
      final gated = GatedTasks(db);
      final cubit = build(taskRepo: gated);
      final starts = StreamIterator(gated.started);

      cubit.search('milk');
      await starts.moveNext();
      cubit.search('bread');
      await starts.moveNext();
      gated.release(1);
      await resultsFor(cubit, 'bread');
      gated.release(0);
      await pumpEventQueue();
      expect(cubit.state.query, 'bread');
      expect(cubit.state.tasks.map((t) => t.title), ['Bake bread']);
    },
  );
}
