# sqlite-orbit

> [!IMPORTANT]
> This is entirely agent written and is mainly a prototype.

`sqlite-orbit` is a SQLite application framework for Swift: typed transactions, lazy cursors,
value observation, and cross-process coordination, so several processes can share one database
and react to each other's writes.

```swift
import SQLiteOrbit

let database = try OrbitIPCDatabase(path: databasePath)

try await database.write { transaction in
  try transaction.execute("INSERT INTO reminders (title) VALUES (\(title))")
}

let titles = OrbitValueObservation.tracking { transaction in
  try transaction.fetchAll("SELECT title FROM reminders ORDER BY title") { row in
    row[0].textValue ?? ""
  }
}
for try await titles in titles.values(in: database) {
  render(titles)
}
```

`OrbitDatabaseReader` and `OrbitDatabaseWriter` define the synchronous and asynchronous boundaries
around the native SQLite implementation, which lends distinct `SQLiteReadTransaction` and
`SQLiteWriteTransaction` values. Read transactions can only query, while write transactions can
query and execute mutations. Transactions and rows are nonescapable, so a database-owned SQLite
connection cannot outlive its access closure. `OrbitValueObservation` builds callback and
asynchronous-sequence observation on that transaction boundary, both within one process and across
cooperating processes.

Queries are written as raw `SQL`, and
[swift-structured-queries](https://github.com/pointfreeco/swift-structured-queries) adds a type-safe
query builder on top of it behind the `StructuredQueries` trait, which is on by default.

## Raw SQL

`SQL` is a string literal whose interpolated values are bound as parameters rather than spliced into
the text, so a value can never change what a statement means. Interpolating other `SQL` splices it
in along with its own parameters, which is how a statement is composed from parts:

```swift
let title = "Get milk"
let isCompleted: SQL = "is_completed = \(false)"
try await database.write { transaction in
  try transaction.execute("INSERT INTO reminders (title) VALUES (\(title))")
  try transaction.execute("UPDATE reminders SET priority = \(2) WHERE \(isCompleted)")
}
```

Any `ConvertibleToOrbitDatabaseValue` binds as a parameter: the standard library's numbers, `Bool`,
`String`, `[UInt8]`, `OrbitDatabaseValue`, their optionals, and your own types. An enum whose raw
value converts conforms with no body, as in `enum Priority: Int, OrbitDatabaseValueConvertible`.
`\(quote:)` splices in a quoted identifier, and `\(raw:)` splices in text as it is, for the parts of
a statement that are chosen at runtime but cannot be bound. `+`, `+=`, and
`joined(separator:)` build a statement from pieces. There is deliberately no initializer from a `String` value.

`&&` and `||` join two conditions, and `!` negates one, wrapping each in parentheses so that it keeps
its meaning. Empty `SQL` stands for no condition and is dropped, so a filter can start out empty:

```swift
var filter: SQL = ""
if let listID { filter = filter && "list_id = \(listID)" }
if let search { filter = filter && "title LIKE \("%" + search + "%")" }
let reminders: SQL = "SELECT id, title FROM reminders \(where: filter) ORDER BY id"
```

`\(where:)` splices in a `WHERE` clause, or nothing when the condition is empty. A statement then
applies to every row, so check a condition that could be empty before a `DELETE` or `UPDATE`.

Execution adapters can inspect validated construction parts and reconstruct SQL through public APIs:

```swift
let sql: SQL = "SELECT title FROM reminders WHERE id = \(id)"
let parts = try sql.validatedParts()
let reconstructed = SQL(parts: parts)
let text = reconstructed.text
let bindings = reconstructed.bindings
```

`.text` contains verbatim SQL, `.binding` contributes an anonymous `?` and its value, and
`.statement(text:bindings:)` preserves prebound raw SQL. An adapter concatenates the text and binds
the collected values by index. Raw numbered and named placeholders remain intact and are not
rebased when parts are joined. Failed value conversions throw from `validatedParts()`; syntax and
parameter indices are still checked by the database.

Rows are read by position or by column name, as `OrbitDatabaseValue`s, one of SQLite's five storage
classes:

```swift
let reminders = try await database.read { transaction in
  try transaction.fetchAll("SELECT id, title FROM reminders WHERE list_id = \(listID)") { row in
    (id: row[0].integerValue ?? 0, title: row[column: "title"]?.textValue ?? "")
  }
}

let count = try await database.read { transaction in
  try transaction.fetchOne("SELECT count(*) FROM reminders") { $0[0].integerValue }
}
```

A `ConvertibleFromOrbitDatabaseValue` reads strictly by storage class, so `NULL` only reads as an
optional, and a column that does not convert throws an `OrbitDatabaseColumnDecodingError`:

```swift
let priority = try row[column: "priority", as: Priority?.self]
let titles = try transaction.fetchAll("SELECT title FROM reminders", as: String.self)
```

For a type made from an entire row, use `ConvertibleFromOrbitDatabaseRow`. `@OrbitRow` synthesizes
its initializer for a struct, using property names as result-column names. `@OrbitColumn` overrides
a name:

```swift
@OrbitRow
struct ReminderSummary: Sendable {
  let id: Int
  let title: String
  @OrbitColumn("due_date") let dueDate: String?
}

let summaries = try await database.read { transaction in
  try transaction.fetchAll(
    "SELECT due_date, title, id FROM reminders ORDER BY id",
    as: ReminderSummary.self
  )
}

let titles = try await database.read { transaction in
  try transaction.fetchCursor(
    "SELECT id, title, due_date FROM reminders",
    as: ReminderSummary.self
  )
  .map(\.title)
  .collect()
}
```

`as:` takes any `ConvertibleFromOrbitDatabaseRow`. Every `ConvertibleFromOrbitDatabaseValue` is one
too, reading the first column, so `as: Int.self` and `as: ReminderSummary.self` are the same
overload. A value type that declares its own row initializer uses that instead. Named
reads match UTF-8 bytes exactly, including case, and choose the first duplicate name. Missing
columns throw even for optional properties; SQL `NULL` can produce `nil`. The native cursor
prepares its column-name mapping on the first named read and shares it across subsequent rows.
Reordered and extra columns are supported. Initialized values own their data, while cursors must
be consumed inside their transaction. For `RETURNING` results, collect a
write transaction's `executeRowCursor(_:)` with `collect(as:)` or `first(as:)`.

The row protocol and macros are available without `StructuredQueries` or `Foundation`. Stored
instance properties must have explicit types conforming to `ConvertibleFromOrbitDatabaseValue`.
Computed and static properties are ignored, and memberwise initialization is preserved. Mutable
properties may have defaults, but missing columns still throw. For initialized `let` properties,
lazy properties, property wrappers or other property attributes, conditional members, or custom
initialization, write the conformance yourself:

```swift
struct ReminderSummary: ConvertibleFromOrbitDatabaseRow, Sendable {
  let id: Int
  let title: String

  init<Row: OrbitDatabaseRow & ~Copyable & ~Escapable>(
    orbitDatabaseRow row: borrowing Row
  ) throws {
    id = try row[column: "id", as: Int.self]
    title = try row[column: "title", as: String.self]
  }
}
```

`@OrbitRow` also synthesizes `OrbitDatabaseRowColumns`, mapping stored-property key paths to SQL
result-column names. Typed reads infer the value type from the property and honor `@OrbitColumn`
renames:

```swift
let titles = try await database.read { transaction in
  try transaction.fetchAll("SELECT title, due_date FROM reminders") { row in
    let title: String = try row[column: \ReminderSummary.title]
    let dueDate: String? = try row[column: \ReminderSummary.dueDate]
    let index: Int? = row.columnIndex(for: \ReminderSummary.title)
    return title
  }
}
```

Unmapped properties, including computed properties, and missing result columns throw on a typed
read. `columnIndex(for:)` returns `nil` for either. SQL NULL remains distinct from a missing column.
Key paths check property names and value types at compile time; the SQL projection is checked at
runtime. Named and key-path reads share the same cached column lookup. Handwritten types may
implement `OrbitDatabaseRowColumns` independently of `ConvertibleFromOrbitDatabaseRow`.

A join decodes into the row types of its tables. A property marked `@OrbitColumns` is itself a
row, read from the result columns whose names start with a prefix, under their names with the
prefix removed:

```swift
@OrbitRow
struct ReminderWithList {
  @OrbitColumns let reminder: Reminder
  @OrbitColumns(prefix: "list_") let list: RemindersList?
}

let rows = try await database.read { transaction in
  try transaction.fetchAll(
    """
    SELECT r.id, r.title, l.id AS list_id, l.name AS list_name
    FROM reminders r LEFT JOIN lists l ON l.id = r.list_id
    """,
    as: ReminderWithList.self
  )
}
```

Without a prefix, the property reads the same columns as the enclosing struct. An optional property
is `nil` when every column with the prefix is `NULL`, as in a `LEFT JOIN` that matched nothing; a
matched row whose columns are all `NULL` reads as `nil` too. Prefixes are string literals matched
byte for byte, and a prefix no column has throws, even for an optional property. Nested rows may
nest further, and their prefixes add up. A failure names the column of the outermost row, such as
`list_name`. Outside the macro, `try row[columns: "list_", as: RemindersList?.self]` reads the
same way.

`@OrbitRow` maps SQL result columns into values, including projections, joins, aggregates, and
`RETURNING` results. For typed inserts, updates, and upserts, use Structured Queries' `@Table`
models and write builders with `try Table.insert { ... }.execute(transaction)` or
`try Table.upsert { ... }.execute(transaction)`.

`rowCursor` lends the rows lazily. `rowCursor`, `fetchAll`, and `fetchOne` only ever read, in a
write transaction as much as in a read one. What may write is spelled `execute`: a write
transaction runs `execute`, `execute(_:_:)`, which lends each returned row to a closure,
`executeRowCursor`, and `executeScript`. A cursor's `collect`, `first`, and `forEach` read its rows,
so a `RETURNING` clause can be read:

```swift
let deletedIDs = try await database.write { transaction in
  var cursor = try transaction.executeRowCursor(
    "DELETE FROM reminders WHERE is_completed RETURNING id"
  )
  return try cursor.collect(as: Int.self)
}
```

`execute` and the fetches reuse a compiled statement from the connection's cache, but still build
the SQL and look its statement up every time. A loop that runs one statement many times can prepare
it once instead, and pass each run's values as arguments in place of the parameters written in its
SQL:

```swift
try await database.write { transaction in
  var insert = try transaction.prepare("INSERT INTO items (a, b, c) VALUES (?, ?, ?)")
  for item in items {
    try insert.execute(item.a, item.b, item.c)
  }
}

try await database.read { transaction in
  var byList = try transaction.prepare("SELECT * FROM reminders WHERE list_id = ? ORDER BY title")
  for list in lists {
    groups[list.id] = try byList.fetchAll(list.id, as: Reminder.self)
  }
}
```

A `SQLitePreparedStatement` runs with `execute`, `executeRowCursor`, `fetchAll`, `fetchOne`,
`rowCursor`, and `fetchCursor`, or with a `bindings:` array of `OrbitDatabaseValue`s built at
runtime. As with a transaction, only `execute` and `executeRowCursor` run a statement that may
write; the reading runs refuse it with `.readOnly`. Arguments bind
by position, and a run must pass exactly one for each of the statement's `parameterCount`
parameters: since every run rebinds every parameter, a missing one would otherwise silently keep
the previous run's value, so the run is refused with `.range` instead. For the same reason
`prepare` refuses SQL with values interpolated into it. A read transaction refuses a statement that
may write, as it does any other. The statement lasts until its transaction ends, and dropping it
returns it to the connection's cache, so preparing the same SQL in a later transaction compiles
nothing. Each run reports what it reads and changes to observers, exactly like running the SQL
through the transaction.

With the `StructuredQueries` trait, a write transaction also inserts `@Table` records without
building the query builder's statement for every row. `prepareInsert` builds a table's `INSERT`
once and binds each run's values straight from the row; `insert` and `insert(contentsOf:)` do the
same with a plan kept for each table and a statement from the connection's cache. A prepared
insert's type is generic over its values as a parameter pack, so `prepareInsert` needs iOS 17,
macOS 14, tvOS 17 or watchOS 10; `insert` and `insert(contentsOf:)` run everywhere:

```swift
try await database.write { transaction in
  let id = try transaction.insert(reminder)
  try transaction.insert(contentsOf: reminders)
  try transaction.insert(tag, onConflict: .ignore)

  var insert = try transaction.prepareInsert(Reminder.Draft.self)
  for draft in drafts { try insert.execute(draft) }

  var add = try transaction.prepareInsert(Reminder.self) { ($0.title, $0.listID) }
  try add.execute("Buy milk", listID)

  var save = try transaction.prepareInsert(Reminder.self, onConflict: .update)
  try save.execute(contentsOf: incoming)
}
```

A run writes the same SQL and values `Table.insert` would, and returns the new row's rowid.
`.replace` is `INSERT OR REPLACE`; `.ignore` is `ON CONFLICT DO NOTHING`, which skips a row that
conflicts on a unique column but still fails one that breaks `NOT NULL` or `CHECK`; `.update`
updates the conflicting row's written columns, matched on the primary key, and a partial insert
that updates must list the key. A run that skips or updates a row returns `nil` and leaves
`lastInsertedRowID` as it was. `execute(contentsOf:)` and `insert(contentsOf:)` insert all of their
rows or none, in a savepoint that nests inside the caller's, and return how many rows they inserted
or updated.

`SQL` runs one statement. A script of several, such as a schema, runs with `executeScript`, which
takes a plain `String` and binds nothing:

```swift
try await database.write { transaction in
  try transaction.executeScript(
    """
    CREATE TABLE lists (id INTEGER PRIMARY KEY, title TEXT NOT NULL);
    CREATE TABLE reminders (id INTEGER PRIMARY KEY, listID INTEGER REFERENCES lists (id));
    """
  )
}
```

Raw SQL cannot show that it only reads through its type, so SQL handed to `rowCursor`, `fetchAll`,
or `fetchOne` is checked with `sqlite3_stmt_readonly` when it is prepared, and SQL that may write is
refused with a `SQLiteError` whose code is `.readOnly` before it runs, on every transaction and
connection. That includes pragmas that can change state as well as report it, such as
`PRAGMA journal_mode`; read those through their table-valued form,
`SELECT * FROM pragma_journal_mode`, or with a write transaction's `executeRowCursor`.

## Traits

| Trait | Default | Adds |
| --- | --- | --- |
| `SystemSQLite` | Yes | Links the platform SQLite and vends `SQLiteLibrary.system`. |
| `StructuredQueries` | Yes | The swift-structured-queries query builder, `@FetchAll`, `@FetchOne`, `@Row`, `@SingleRow`, and typed regions and observations. Re-exports `StructuredQueriesSQLite` and enables `Foundation`. |
| `Foundation` | Yes | `Date`, `UUID`, and `Data` conversions to and from `OrbitDatabaseValue`, so they bind in and read from raw SQL, with `OrbitUnixTimeDate` and `OrbitJulianDayDate` to store a date as a number instead of ISO 8601 text, using FoundationEssentials where the toolchain has it. |
| `SQLCipher` | No | Links SQLCipher in place of the system SQLite. |
| `Turso` | No | Links Turso's engine and vends `SQLiteLibrary.turso` and `TursoPool`. |
| `Dependencies` | No | Integrates `OrbitDefaultDatabase` with swift-dependencies. |
| `Vectors` | No | Re-exports SQLite Vec and Turso vector query helpers, adds raw SQL conversions for dense and encoded vectors, and initializes Vec when the library supports extensions. |

Every trait only adds API: SQL that compiles with a trait off compiles, and runs the same, with it
on. `Vectors` also initializes its extension when the selected library supports it; Turso uses
native vector functions. Naming any trait in a manifest leaves the defaults out, so a lean build
lists only what it needs:

```swift
.package(
  url: "https://github.com/your-org/sqlite-orbit",
  from: "0.1.0",
  traits: ["SystemSQLite"]
)
```

With the trait on, `import SQLiteOrbit` re-exports `StructuredQueriesSQLite`, so code that builds
statements needs no import of its own:

```swift
import SQLiteOrbit

@Table struct Reminder {
  let id: Int
  var title = ""
  var isCompleted = false
}

let pending = try await database.read { transaction in
  try Reminder.where { !$0.isCompleted }.fetchAll(transaction)
}
```

A statement converts to raw SQL with `SQL(fragment: statement.query)`, and a query expression can
be interpolated into `SQL` directly. Whether a statement needs a write transaction is read off its
type: every `SELECT`-shaped statement fetches in any transaction, and every other statement only
executes or fetches in a write transaction, so a read transaction cannot be handed an `INSERT`,
`UPDATE`, `DELETE`, or trigger definition at compile time. Statements the query library keeps
private, such as the one behind `union`, are classified too.

## Reminders demo

The [Reminders example](Examples/Reminders/README.md) is an iOS app demonstrating migrations, observed
queries, aggregate counts, transactional forms, FTS5 search, and database-backed view settings.
Open `Examples/Reminders/Reminders.xcodeproj`, select the **Reminders** scheme, and run it on an iOS 17 or later
simulator. The first pass intentionally has no CloudKit synchronization or third-party dependency
management.

## Drivers

The package ships its own SQLite driver, which is the default and needs no third-party dependency:

```swift
import SQLiteOrbit

let database = try OrbitIPCDatabase(path: databasePath)

try await database.write { transaction in
  try transaction.execute("INSERT INTO reminders (title) VALUES (\(title))")
}

let titles = try await database.read { transaction in
  try transaction.fetchAll("SELECT title FROM reminders") { $0[0].textValue ?? "" }
}
```

Two ordinary SQLite drivers provide process-local access, and the multiprocess-capable pool backs
`OrbitIPCDatabase`:

- `SQLitePool` runs the database in WAL mode with one writer and up to a set number of readers,
  each opened the first time a read needs it.
  Reads run alongside one another; a write waits for the reads in flight and holds off the reads
  queued behind it, so a read issued after a write observes it. Waiting suspends rather than
  blocking a thread.
- `SQLiteQueue` serializes every access through a single connection. This is the driver for an
  `OrbitDatabasePath.memory` or `.temporary` database, which is private to the connection that
  opened it and so cannot be pooled at all.

Each connection runs on a serial executor of its own, a dispatch queue on Apple platforms and
Windows and a thread it starts on demand elsewhere, so a query never occupies a cooperative-pool thread.

Connection settings belong to `SQLiteConfiguration`; pool sizes are initializer parameters.
`SQLitePool(path: configuration: readerCount:)` defaults to at most five readers and always uses
one writer.
`TursoPool` accepts both `readerCount` and `writerCount`, defaulting to five readers and four writers.

### Releasing memory

Every driver conforms to `OrbitMemoryReleasing`. `releaseMemory()` finalizes idle cached
statements, frees unused page-cache pages, and closes a pool's readers, which later reads open
again. It holds up no other access. `OrbitIPCDatabase` forwards it to its pool, in this process
only. Nothing calls it automatically:

```swift
NotificationCenter.default.addObserver(
  forName: UIApplication.didReceiveMemoryWarningNotification,
  object: nil,
  queue: nil
) { _ in
  Task { await database.releaseMemory() }
}
```

A database held as `any OrbitDatabaseWriter` can be cast to `any OrbitMemoryReleasing`. The
connection types also have a synchronous `releaseMemory()` for use inside an access.

### Suspending a shared database

An iOS app that is suspended while its SQLite connection holds a write lock on a database shared
with another process can be terminated with `0xDEAD10CC`. `SQLitePool` and the default
`OrbitIPCDatabase` support `suspend()` and `resume()`. Suspension interrupts the active writer and
refuses new write statements until the database resumes; a refused operation throws
`OrbitDatabaseSuspendedError`. Read connections remain available. `suspend()` starts the interruption
but does not wait for an in-flight write to finish rolling back, so database writes should still be
kept short and app lifecycle work should allow them to finish.

In a SwiftUI app on iOS, tvOS, or visionOS, put the modifier on a long-lived root view:

```swift
WindowGroup {
  RemindersRoot()
    .orbitDatabaseSuspension(database)
}
```

For UIKit, retain a controller for the database's lifetime. `.application` observes the whole app;
`.scene(scene)` is for a database exclusively owned by that scene:

```swift
let database = try OrbitIPCDatabase(path: databasePath)
let suspension = OrbitDatabaseSuspensionController(
  database: database,
  observing: .application
)
```

On watchOS the SwiftUI modifier follows `scenePhase`. On macOS it observes AppKit application
activation; an inactive app may have merely lost focus, so use the explicit `isActive:` overload if
that policy is too broad. AppKit apps can likewise use a controller observing `.application`, or
retain a manual controller and drive it from their chosen signal:

```swift
let suspension = OrbitDatabaseSuspensionController(database: database)
suspension.setActive(false)  // The owner is about to be suspended.
suspension.setActive(true)   // The owner is active again.
```

SwiftUI views with their own lifecycle signal can use
`.orbitDatabaseSuspension(database, isActive: isActive)` on any Apple platform. Keep one lifecycle
owner per database; the modifier replaces its controller when the database instance changes. Do not
use a scene scope for a database shared between active scenes.
Custom `OrbitMultiprocessDatabaseWriter` implementations must implement `OrbitSuspendable`
so an `OrbitIPCDatabase` can forward these calls to its writer.

A driver is opened with an `OrbitDatabasePath` rather than a string, so the databases that no second
connection can reach are named outright:

```swift
let onDisk = OrbitDatabasePath.file(url)         // or OrbitDatabasePath("/path/to/db.sqlite")
let inMemory = OrbitDatabasePath.memory          // ":memory:"
let scratch = OrbitDatabasePath.temporary        // ""
```

A file path resolves to an absolute path, so the same database is the same `OrbitDatabasePath`
however it was spelled. String literals convert, so `try SQLiteQueue(path: ":memory:")` still reads
the way it always did.

A little work cannot happen inside a transaction: SQLite ignores `PRAGMA foreign_keys` in one, and
refuses to `VACUUM` in one at all. `readWithoutTransaction` and `writeWithoutTransaction` lend a
connection whose statements each commit on their own, and whose `transaction` groups the ones that
must commit together:

```swift
try await database.writeWithoutTransaction { connection in
  try connection.setForeignKeysEnabled(false)
  try connection.transaction { transaction in
    try Reminder.delete().execute(transaction)
  }
}
```

`setForeignKeysEnabled(_:)` and `setBusyPolicy(_:)` apply changes immediately and throw if they
fail. Their read-only properties report the successfully applied values. Changing foreign keys
during a transaction throws. Both settings are put back to their configured values when the access
ends, even when it throws. Any other pragma stays changed on the connection, so restore it before
returning. Outside `transaction`, statements that
begin or end a transaction or a savepoint are refused, so the connection always knows what has
committed. Observers see each statement as a commit of its own, and an `OrbitIPCDatabase` announces
what committed once the access ends, even when it throws.

## Using your own SQLite build

For synchronous access or a custom driver, `SQLiteConnection` owns a native connection and lends
the same read and write views the built-in drivers use:

```swift
var owner = try SQLiteConnection(path: .memory, configuration: .default)
try owner.withWriteConnection { connection in
  try connection.transaction(mode: .immediate) { transaction in
    try transaction.executeScript("CREATE TABLE reminders (title TEXT NOT NULL)")
  }
}
```

The owner is noncopyable and does not conform to `Sendable`. Lending is synchronous and exclusive;
a driver supplies serialization and chooses when to start a transaction. Read lending refuses
SQL that may write, and enforces `PRAGMA query_only` before lending the raw handle, and both lenders
restore scoped settings and clean up before returning.
Releasing the owner closes the connection.

Observation uses one `OrbitDatabaseTransactionObserver` protocol for scoped access and database
subscriptions. Pass `observer:` to `transaction` to receive its complete write lifecycle:

```swift
let recorder = OrbitDatabaseRegionRecorder()
try owner.withWriteConnection { connection in
  try connection.transaction(observer: recorder) { transaction in
    try transaction.execute("INSERT INTO reminders (title) VALUES (\("Get milk"))")
  }
}
let committed = recorder.committedRegion
```

`withObservation(_:perform:)` observes an arbitrary portion of a borrowed connection or transaction.
Registrations compose with outer observers and end when their closure returns or throws. A scope
inside a transaction body ends before that transaction commits; use `transaction(observer:)` to
include completion. Commit regions describe the whole committed transaction, potentially including
changes made before registration.

`OrbitDatabaseRegionRecorder` accumulates conservative `readRegion`, `changedRegion`, and
`committedRegion` values. Provisional changes remain in `changedRegion` after rollback; committed
regions come from commit events. Keep the recorder outside the operation to inspect partial commits
after an error. `hasCommitted` also distinguishes an empty commit from no observed commit.

`SQLiteSerialConnection` wraps one owner on a serial executor of its own, and lends it
asynchronously or by blocking the calling thread, one access at a time. `SQLiteQueue` is one of
these with an observer registry on top. Cancelling the task awaiting an access interrupts it, and
the access throws `CancellationError`. Setups passed to its initializer are the driver's own: they
run after the configuration's setups and are exempt from its authorization.

```swift
let connection = try SQLiteSerialConnection(path: path, configuration: .default)
let count = try await connection.withReadConnection { connection in
  try connection.fetchOne("SELECT count(*) FROM reminders") { $0[0].integerValue }
}
```

`OrbitCompositeDatabaseTransactionObserver` is the registry the built-in drivers use: it forwards
every callback to the observers subscribed to it, so a custom driver installs it on each access and
implements `subscribe(transactionObserver:region:)` with `subscribe(_:region:)`. It reports every
transaction whatever region an observer was subscribed with.

`SQLiteConnectionPool` provides asynchronous and blocking connection loans without an observer
registry. Its callers choose transactions and install observers using these same public APIs.
Ordinary writer loans form a barrier; explicit concurrent writer loans can overlap readers and
other concurrent writers. Readers are opened read-only and run `PRAGMA query_only = 1`. `SQLitePool`
and `TursoPool` compose this primitive with their journal mode and database-wide subscriptions. A
custom driver can use it directly, choosing the journal mode through the writers' configuration:

```swift
var writerConfiguration = SQLiteConfiguration.default
writerConfiguration.journalMode = .wal
let pool = try SQLiteConnectionPool(
  path: path,
  readerConfiguration: .default,
  writerConfiguration: writerConfiguration,
  readerCount: 4,
  writerCount: 1
)
try await pool.withWriteConnection { connection in
  try connection.transaction(observer: recorder) { transaction in
    try transaction.execute("INSERT INTO reminders (title) VALUES (\("Walk the dog"))")
  }
}
```

Commit values contain only origin and region. `captureActiveWriters()` supplies a separate finite
writer snapshot for refetch coordination: later loans do not extend its wait, and writers finish
only after their entire borrowing closure, including commit publication. Observable database
adapters forward this capability when they permit overlapping writers.

For cancellable owner access, pass a fresh `SQLiteConnectionCancellation` to a lender and call
`cancel()` from another thread. A cancellation after that access ends cannot interrupt the next one.

The core module imports no SQLite header. Every call goes through `SQLiteLibrary`. Its required
entry points are grouped by responsibility, including distinct statement preparation, execution,
and inspection APIs. Authorizers, trusted-schema control, scalar functions, aggregate functions,
collations, and encryption are independent optional operations. The package can therefore drive a
build it was never linked against — SQLCipher, a custom amalgamation, or one with extensions
compiled in:

```swift
let library = #sqliteLibrary(module: "MySQLite")

var configuration = SQLiteConfiguration(library: library)
let database = try OrbitIPCDatabase(path: databasePath, configuration: configuration)
```

Every entry point in the table is a C function pointer, apart from trusted-schema control, so the
package calls the build exactly as C would, without allocating or reference counting. An entry
point you supply yourself is therefore a C function or a closure that captures nothing. A wrapper
around another entry point reaches anything it needs through a global, as it would in C.

The macro takes a static `SQLiteLibrary.APIs` option set describing the symbols that module
exports. `.standard` is the default; add encryption for a module such as SQLCipher:

```swift
let library = #sqliteLibrary(module: "SQLCipher", apis: [.standard, .encryption])
```

The option set only controls macro expansion—it is not retained as runtime capability state. Code
checks the optional operation it needs. For example, a custom library can implement trusted-schema
control as a function over the same primitive connection access used by setup callbacks and
transactions:

```swift
library.trustedSchema = { connection, enabled in
  try connection.execute("PRAGMA trusted_schema = \(raw: enabled ? "1" : "0")")
}
```

`SQLiteConnectionAccess.execute` takes `SQL`, binding its values, and `executeScript` runs a script
of several statements.

`SQLiteLibrary.system` is vended by the `SystemSQLite` trait, which is enabled by default. Disabling
it links no SQLite at all, leaving the library entirely to you:

```swift
.package(
  url: "https://github.com/your-org/sqlite-orbit",
  from: "0.1.0",
  traits: []
)
```

The `SQLCipher` trait links SQLCipher instead and vends `SQLiteLibrary.sqlCipher`. It is mutually
exclusive with `SystemSQLite`: SQLCipher is a fork of SQLite and exports the same `sqlite3_*`
symbols, so enabling both would link two builds under one set of names and leave the link order to
decide which one every call reaches. Naming any trait leaves the defaults out, which is what makes
the traits exclusive in practice. Name `StructuredQueries` as well to keep the query builder:

```swift
.package(
  url: "https://github.com/your-org/sqlite-orbit",
  from: "0.1.0",
  traits: ["SQLCipher", "StructuredQueries"]
)
```

The experimental `Turso` trait downloads Turso's local Rust engine for Apple platforms and Linux
x86-64, drives it
through its SQLite-compatible C API, and vends `SQLiteLibrary.turso`:

```swift
.package(
  url: "https://github.com/your-org/sqlite-orbit",
  from: "0.1.0",
  traits: ["Turso"]
)
```

The package links a release-hosted, indexed SwiftPM artifact bundle built from Turso
`v0.8.4`. `Scripts/build-turso-artifactbundle.sh` reproduces a platform slice from an
upstream Turso checkout; the release workflow merges the slices and partitions them into the
host-family archives referenced by the index.

The trait also vends `TursoPool`, which enables Turso's MVCC journal and runs reads and writes on
separate connection pools. Explicit concurrent writes use `BEGIN CONCURRENT`, while `write` waits
for every pool access ahead of it and uses `BEGIN IMMEDIATE` as a barrier for schema work:

```swift
let driver = try TursoPool(path: databasePath, readerCount: 5, writerCount: 4)

try await driver.concurrentWrite { transaction in
  try Reminder.insert { reminder }.execute(transaction)
}

try await driver.write { transaction in
  try transaction.execute("CREATE TABLE archived_reminders (...)")
}
```

Concurrent write conflicts are rolled back and surfaced as `SQLiteError`; a transaction body is
never replayed implicitly. `readBlocking`, `writeBlocking`, and `concurrentWriteBlocking` use the
same connection pools and admission order as their asynchronous counterparts. `TursoPool` also
supports access outside a transaction, plus transaction and value observation. Each successful
concurrent writer publishes its own committed region; conflicts and rollbacks publish nothing.

For local development, build Turso's `turso_sqlite3` crate and put `libturso_sqlite3.a` on the
linker's search path. `Scripts/build-turso-artifactbundle.sh` turns a Turso checkout into the
SwiftPM static-library artifact bundle intended for release distribution. The checked-in system
module and the bundle both expose the module as `TursoSQLite3`, so publishing the bundle does not
change SQLiteOrbit's Swift source. Turso writes outside a transaction are barriers because they
may contain immediate transactions or schema-oriented statements.

Turso's compatibility surface is still smaller than SQLite's. SQLiteOrbit handles that boundary
explicitly:

- Missing authorizer callbacks broaden observed reads and writes to the whole database, and every
  write invalidates the statement cache. This loses precision, not correctness.
- Reads use the numeric spelling of `PRAGMA query_only`, which both engines accept.
- Trusted-schema hardening, custom scalar and aggregate functions, collations, and ordinary
  multiprocess file access throw `SQLiteFeatureUnavailableError` before SQLiteOrbit calls an
  unimplemented entry point. Use `TursoPool` directly for an observable MVCC database confined to
  one process. It cannot back an `OrbitIPCDatabase` because it does not conform to
  `OrbitMultiprocessDatabaseWriter`.
- Turso currently finishes an executing statement when its C API resets or finalizes it. A lazy
  cursor still returns early to its caller, but cleanup may scan the statement's remaining rows;
  there is no safe client-side substitute for native early finalization.
- Turso enforces foreign keys statement by statement but has no `PRAGMA foreign_key_check`, so
  `foreignKeyViolations()` throws `SQLiteFeatureUnavailableError` rather than report no
  violations. A migration the migrator would check before it commits, which is every migration
  by default, fails the same way before it runs; register migrations with
  `foreignKeyChecks: .immediate`, or set `defersForeignKeyChecks` to `false` first.
- Turso can abort the process when two connections race to make the first write to a new file
  ([tursodatabase/turso#12546](https://github.com/tursodatabase/turso/issues/12546)). SQLiteOrbit
  opens the writable connections to one file in turn and creates its first page as it opens, so set
  `page_size` in a `SQLiteConfiguration` setup, which runs before that. Connections opened outside
  SQLiteOrbit are not covered; open them once a driver has opened the file.

The unavailable operations are `nil` in `SQLiteLibrary.turso`, while its `fileSharing` value is
`.singleProcess` and its `isForeignKeyCheckAvailable` is `false`. As Turso fills in its
compatibility API, each operation can be enabled directly without engine-specific branches
throughout the driver.

Because each member is an ordinary closure, a single entry point can be wrapped without disturbing
the rest — counting statement preparations, or injecting `SQLITE_BUSY` to test how code behaves
under contention.

A transaction also exposes the raw connection and the library it belongs to, for work the package
does not model:

```swift
try await database.read { transaction in
  let library = transaction.sqlite
  var statement: OpaquePointer?
  _ = "SELECT 1".withCString {
    library.statements.preparation.prepare(transaction.sqliteConnection, $0, -1, 0, &statement, nil)
  }
  defer { _ = library.statements.execution.finalize(statement) }
  // ...
}
```

With the `StructuredQueries` trait, a statement runs itself in the transaction it is handed, as
SQLiteData spells it. Statements come in four shapes, and `fetchAll`, `fetchOne`, and `fetchCursor`
cover all of them: a single projected value, a tuple of projected values, an unprojected select
decoding to its table, and a select with joins decoding to a tuple of every table in the row.

```swift
try await database.read { transaction in
  try Reminder.select(\.title).fetchAll(transaction)                  // [String]
  try Reminder.select { ($0.id, $0.title) }.fetchAll(transaction)      // [(Int, String)]
  try Reminder.all.fetchAll(transaction)                               // [Reminder]

  try Reminder.join(RemindersList.all) { $0.listID.eq($1.id) }        // [(Reminder, RemindersList)]
    .fetchAll(transaction)

  try Reminder.where { !$0.isCompleted }.fetchCount(transaction)
  try Reminder.all.find(transaction, key: 42)  // throws OrbitDatabaseRecordNotFoundError
}
```

A select only reads, so it runs in any transaction. Every other statement may write, so only a
write transaction runs it, and one with a `RETURNING` clause fetches the rows it returns:

```swift
let titles = try await database.write { transaction in
  try Reminder.update { $0.isCompleted = true }
    .where { $0.listID.eq(listID) }
    .returning(\.title)
    .fetchAll(transaction)
}
```

When a column does not decode, the failure is an `OrbitDatabaseColumnDecodingError` naming the
column's index and name, the storage class actually found, and the statement's SQL.

For handwritten SQL returning an existing `@Table` or `@Selection`, use Structured Queries' `#sql`
macro to declare the output type:

```swift
@Selection
struct ReminderSummary: Sendable {
  let id: Int
  let title: String
}

let summaries = try await database.read { transaction in
  try #sql("SELECT id, title FROM reminders ORDER BY id", as: ReminderSummary.self)
    .fetchAll(transaction)
}
```

Structured Queries decodes columns positionally using the declared representations, including
`@Column(as:)` and grouped columns. SQL must return the expected projection order and storage
representations. Results have type `Value.QueryOutput`, allowing a table alias to decode to its
underlying model. The same typed statements work with lazy cursors and write `RETURNING` results.

For lazy reads, a statement's `fetchCursor` decodes its statically known output while advancing.
The low-level `rowCursor` API lends raw rows of any SQL, including a statement's own, through
`SQL(fragment: statement.query)`:

```swift
let reminders = try await database.read { transaction in
  var cursor = try Reminder.all.fetchCursor(transaction)
  var reminders: [Reminder] = []

  while let reminder = try cursor.next() {
    reminders.append(reminder)
  }

  return reminders
}
```

Cursors must be consumed inside the transaction that created them. A statement that returns rows
from a write, such as one with a SQLite `RETURNING` clause, has a `fetchCursor` that takes a write
transaction.

Typed cursors can be transformed lazily. Transformations consume their source cursor, so bind the
result when it will be advanced or passed to `forEach`:

```swift
let source = try Reminder.all.fetchCursor(transaction)
var titles = source
  .filter { !$0.isCompleted }
  .compactMap(\.title)
  .map { $0.uppercased() }

try titles.forEach { title in
  print(title)
}
```

To eagerly materialize a cursor, collect it into an array or another known collection type:

```swift
let titles = try Reminder.all.fetchCursor(transaction)
  .filter { !$0.isCompleted }
  .collect()

let uniqueTitles = try Reminder.all.fetchCursor(transaction)
  .map(\.title)
  .collect(as: Set<String>.self)

let incompleteCount = try Reminder.all.fetchCursor(transaction)
  .filter { !$0.isCompleted }
  .count()

let nextReminder = try Reminder.all.fetchCursor(transaction)
  .first { !$0.isCompleted }
```

Terminal operations consume the remaining cursor values. `first` and `contains` stop as soon as
their result is known; reductions visit every remaining value. Ask SQLite for `min`, `max`, and
other aggregates it can compute.

For the highest or lowest few rows, use `ORDER BY` with `LIMIT` so SQLite can use an index
and the cursor only decodes the rows you need. Include a tie-breaker in the ordering when
equal values need a stable order. If the ranking depends on Swift code, use `reduce(into:)`
to keep the best candidates as the cursor advances.

## Encrypted databases

With the `SQLCipher` trait enabled, an encrypted database needs only a key:

```swift
let database = try OrbitIPCDatabase(
  path: databasePath,
  configuration: .sqlCipher(key: .passphrase(secret))
)
```

A build with a codec adds `sqlite3_key_v2` and `sqlite3_rekey_v2`, which stock SQLite does not
have. `SQLiteConfiguration.sqlCipher(key:)` pairs the key with a library that has them, so there is
nothing to get wrong. Supplying your own build with a codec means filling the same two entry points
in yourself:

```swift
var library = myCipherBuild
library.encryption = SQLiteLibrary.Encryption(
  key: sqlite3_key_v2,
  rekey: sqlite3_rekey_v2
)

var configuration = SQLiteConfiguration(library: library)
configuration.key = .passphrase(secret)

let database = try OrbitIPCDatabase(path: databasePath, configuration: configuration)
```

The key is applied before every other thing a connection does — before the first statement, and
before anything reads the file — so nothing can precede it and find the database unreadable. Every
connection a pool opens is keyed, not only its writer.

`SQLiteKey` is handed to the build as bytes rather than run as `PRAGMA key`, so the key is never
prepared, never cached, and never carried by the `sql` of the error a wrong key produces. It holds
its own copy of the material and wipes it when the last reference goes away, and it prints as
`SQLiteKey(redacted)` so that logging a configuration cannot spill it. That wiping limits how long
the key sits in freed memory rather than guaranteeing anything about the process, and it cannot
reach material you hold: the `String` a passphrase was read from stays yours to manage.

`withUnsafeBytes` lends the key out for work the package does not model — calling a build's
`sqlite3_rekey_v2` from a `SQLiteSetup`, or keying a database brought in with `ATTACH`:

```swift
configuration.setups.append(
  SQLiteSetup { connection in
    let code = key.withUnsafeBytes { bytes in
      connection.sqlite.encryption!.rekey(
        connection.sqliteConnection,
        "main",
        bytes.baseAddress,
        Int32(bytes.count)
      )
    }
    guard code == SQLiteResultCode.ok.rawValue else {
      throw SQLiteError(code: SQLiteResultCode(rawValue: code))
    }
  }
)
```

Setting a key on a library with no `encryption` fails the open with a
`SQLiteFeatureUnavailableError` for `.encryption` rather than opening an unencrypted database.
Stock SQLite has no codec, so that is a fact about the build rather than a claim about it.

A codec accepts any key and only reports a wrong one once something reads the file, so a keyed
connection reads the schema while it is being configured. A wrong key fails the open rather than
the first query the caller happens to run.

## Connection setup

`SQLiteConfiguration.setups` is one ordered collection of SQL and callbacks. Each step runs after
standard settings, the journal mode, and authorization have been applied, before the connection is
lent to callers. A thrown error stops setup and closes the connection.

`busyPolicy` decides how a connection waits for a lock another connection or process holds:
`.timeout(_:)`, five seconds by default, `.waitIndefinitely`, or a `.handler` asked on each attempt.
`journalMode` switches the database to a mode, such as `.wal`, on every writable connection before
the setups run, with the driver's own privilege rather than subject to `authorization`; `nil`, the
default, leaves the database's mode alone.

```swift
var configuration = SQLiteConfiguration.default
configuration.busyPolicy = .timeout(.seconds(10))
configuration.journalMode = .wal
```

```swift
configuration.setups = [
  .script("CREATE TEMP TABLE scratch (value TEXT); CREATE INDEX scratch_value ON scratch(value);"),
  .sql("INSERT INTO scratch VALUES (\(initialValue))"),
  SQLiteSetup { connection in
    try connection.register(function: normalize)
  }
]
```

Use `.sql` for a single statement with bindings and `.script` for program-controlled scripts.
Callbacks receive `SQLiteConnectionAccess`, which exposes the opened connection and its library.
Runtime-wide auto-extension registration uses `SQLiteLibrary.registerAutoExtension` explicitly
before opening connections. It is independent of the setup collection.

## SQLite Vec

Enable the opt-in `Vectors` trait to include vector types and the SQLite Vec integration. It
requires Swift 6.3, while the rest of the package supports Swift 6.2:

```swift
.package(
  url: "https://github.com/mhayes853/sqlite-orbit",
  from: "0.1.0",
  traits: ["default", "Vectors"]
)
```

Choose the configuration's library, then explicitly register Vec before opening connections.
The convenience handles runtime registration and per-connection setup for writers, pool readers,
and reopened connections:

```swift
var configuration = SQLiteConfiguration.default
try configuration.registerSQLiteVec()
let database = try SQLiteQueue(path: databasePath, configuration: configuration)
try await database.write { transaction in
  try transaction.executeScript(
    "CREATE VIRTUAL TABLE embeddings USING vec0(embedding float[3])"
  )
  try transaction.execute("INSERT INTO embeddings VALUES (1, vec_f32('[1,2,3]'))")
}
let nearest = try await database.read { transaction in
  try transaction.fetchAll(
    """
    SELECT rowid, distance FROM embeddings
    WHERE embedding MATCH vec_f32('[1,2,3]') AND k = 5
    ORDER BY distance
    """
  ) { row in
    try (row[0, as: Int64.self], row[1, as: Double.self])
  }
}
```

Apple system SQLite uses per-connection initialization, identified by its library capability rather
than its name or version. For other supported runtimes, `registerSQLiteVec()` immediately registers
an automatic initializer. Automatic registration affects every future connection in that SQLite
runtime, including
connections outside Orbit; already opened connections are unaffected.

Custom builds opt into their own automatic registration bindings:

```swift
let library = #sqliteLibrary(module: "MySQLite", apis: [.standard, .autoExtensions])
var configuration = SQLiteConfiguration(library: library)
try configuration.registerSQLiteVec()
let database = try SQLiteQueue(path: databasePath, configuration: configuration)
```

On non-Apple platforms, the runtime must provide the extension API table and virtual-table
registration Vec requires; builds omitting these fail initialization. Vec works with one SQLite
library per process there: once a connection has initialized it, opening one in a second library
that also registered it fails with an error. On Apple platforms, the SDK
compiles Vec against the linked `sqlite3_*` symbols directly, so a custom build must be their sole
provider. Turso and libraries without extension support fail registration with
`SQLiteFeatureUnavailableError`.

On Apple system SQLite, replacing `configuration.setups` removes the Vec initializer; call
`try configuration.registerSQLiteVec()` again to restore it. Select the library before registering
Vec: registration uses the currently selected runtime and is not deferred until opening.
Registration errors are thrown immediately; per-connection initialization errors fail the open.

The general `SQLiteLibrary.registerAutoExtension` and `cancelAutoExtension` APIs are available
without the Vec trait. Cancellation affects future connections and leaves already initialized ones
working. Initializers and their code must remain loaded while SQLite can call them.

With this trait, `import SQLiteOrbit` brings `StructuredQueriesSQLiteVecCore` and
`StructuredQueriesTursoVecCore` into scope, including their shared numeric vector representations.
Builds using `SystemSQLite` also re-export `CSQLiteVec`; custom builds use Orbit's opaque C bridge
to avoid conflicts between their SQLite headers and the platform headers imported by `CSQLiteVec`.
`EmbeddingVector` and `EmbeddingVector64` conform to `OrbitDatabaseValueConvertible`, so raw SQL
can bind and fetch numeric vectors directly:

```swift
let vector = EmbeddingVector<3> { Float($0) }
try await database.write {
  try $0.execute("INSERT INTO embeddings VALUES (2, \(vector))")
}
let stored = try await database.read {
  try $0.fetchOne("SELECT embedding FROM embeddings WHERE rowid = 2", as: EmbeddingVector<3>.self)
}
```

Numeric vectors use SQLite-Vec-data's public `vectorBytes` and `init(vectorBytes:)` APIs: raw
little-endian float32 bytes for `EmbeddingVector` and raw little-endian float64 bytes for
`EmbeddingVector64`. Raw SQL and structured query representations use the same formats. Turso
appends a type byte to float64 vectors and accepts one on float32 vectors, so use
`.TursoFloat64BytesRepresentation` or `.TursoFloat32BytesRepresentation` for those blobs. Both also
conform to `OrbitDatabaseValueConvertible`:

```swift
let tagged = EmbeddingVector64<3>.TursoFloat64BytesRepresentation(queryOutput: vector64)
try await database.write {
  try $0.execute("INSERT INTO embeddings64 VALUES (\(tagged))")
}
```

Decoding rejects other storage classes, invalid format tags, and mismatched dimensions. The vector
types follow upstream's availability on Apple platforms: iOS, macOS, tvOS, and visionOS 26 or
later, and watchOS 26 or later.

SQLiteVec's signed Int8 vectors use `[Int8].Int8BytesRepresentation`, or
`FixedEmbeddingVector<N, Int8>.Int8BytesRepresentation` to validate dimensions. Both conform to
`OrbitDatabaseValueConvertible` and store one raw byte per component, with no scale or shift,
unlike Turso's `TursoQuantized8Vector`. Structured queries bind these codes as `vec_int8(?)`, so
record inserts and query arguments need no explicit tag. Raw SQL binds an untagged blob, so wrap
it in `vec_int8(...)` there. vec0 cannot update Int8 or bit vectors in place
([sqlite-vec#53](https://github.com/asg017/sqlite-vec/issues/53)); delete and reinsert the row.
`Vec.quantizeInt8` produces codes from float32 components in [-1, 1]:

```swift
@Table("int8_embeddings")
struct Int8Embedding: Vec0 {
  @Column(as: [Int8].Int8BytesRepresentation.self)
  var embedding: [Int8]
  var label: String
}

let codes: [Int8].Int8BytesRepresentation = [-128, 0, 127]
try await database.write { transaction in
  try transaction.execute(
    "CREATE VIRTUAL TABLE int8_embeddings USING vec0(embedding int8[3], label text)"
  )
  try Int8Embedding.insert { Int8Embedding(embedding: [-128, 0, 127], label: "example") }
    .execute(transaction)
  try transaction.execute(
    "INSERT INTO int8_embeddings(embedding, label) VALUES (vec_int8(\(codes)), 'raw')"
  )
}
let nearest = try await database.read { transaction in
  try Int8Embedding.where { $0.embedding.match(codes) }.order { $0.distance }.limit(5)
    .fetchAll(transaction)
}
```

`FixedEmbeddingVector<N, Float16>` also converts to and from raw little-endian binary16 blobs.
Neither SQLiteVec nor Turso searches that format; it is only for storage. Float16 is unavailable
on Intel Macs.

Orbit uses the `CSQLiteVec`, `StructuredQueriesSQLiteVecCore`, and `StructuredQueriesTursoVecCore`
products, without building or linking SQLiteData/GRDB. The dependency is temporarily pinned to
commit `3caf401` on sqlite-vec-data's main branch, until a release includes it. SwiftPM does not
let a package required by version depend on a pinned commit, so until then a package that enables
`Vectors` must require Orbit by branch or revision.
Orbit leaves out sqlite-vec-data's default `SQLiteVecStaticAPI` trait, so Vec reaches SQLite through
the API table of the library that opened each connection instead of the linked `sqlite3_*`
symbols. Another package that enables the trait for sqlite-vec-data enables it for Orbit too, and
then a Turso build fails to link. Orbit enables the NEON and AVX distance kernels; AVX runs only
on x86 processors that report support at runtime, and others use the scalar code.
The query-core bindings bring a transitive Foundation dependency even when the general
`StructuredQueries` trait is disabled; that trait still controls Orbit's full query-builder
integration.

### Turso vectors

Enable `Turso`, `StructuredQueries`, and `Vectors` together to use the native vector query helpers
with `TursoPool`:

```swift
.package(
  url: "https://github.com/mhayes853/sqlite-orbit",
  from: "0.1.0",
  traits: ["Turso", "StructuredQueries", "Vectors"]
)
```

```swift
@Table("documents")
struct Document {
  var title: String
  var embedding: EmbeddingVector<3>
}

let database = try TursoPool(path: databasePath)
try await database.write { transaction in
  try transaction.execute("CREATE TABLE documents (title TEXT NOT NULL, embedding F32_BLOB(3) NOT NULL)")
  try Document.insert { ($0.title, $0.embedding) } values: {
    ("Example", TursoVec.vector32("[1,0,0]", as: EmbeddingVector<3>.self))
  }
  .execute(transaction)
}
let vector = EmbeddingVector<3>([1, 0, 0])
let nearest = try await database.read { transaction in
  try Document.order { $0.embedding.turso.distanceCosine(to: vector).asc() }
    .limit(5)
    .select {
      ($0.title, $0.embedding.turso.extract(), $0.embedding.turso.distanceL2(to: vector))
    }
    .fetchAll(transaction)
}
```

Use `TursoVec` for the bundled Rust engine. Distances, `extract`, and `slice` are also methods on a
vector expression's `turso` property, which keeps them apart from SQLiteVec's methods of the same
name: `$0.embedding.turso.distanceL2(to: vector)` is `TursoVec.distanceL2($0.embedding, to: vector)`,
while `$0.embedding.distanceL2(to: vector)` calls SQLiteVec's function. Tables need only
`@Table`; execute the table creation SQL separately. Fixed-size models validate dimensions when
decoding; `F32_BLOB(3)` gives the column BLOB affinity without enforcing dimensions in the engine.
Likewise, `as:` selects a decoder that checks dimensions when fetched; composing the expression
into another function or inserting its result does not run that decoder.
For variable-size models, use `[Float]` with `@Column(as: [Float].VectorBytesRepresentation.self)`.
Convert JSON explicitly before distance
comparisons, for example `TursoVec.distanceL2(column, to: TursoVec.vector32("[1,0,0]"))`.

Numeric L2 and dot distances (including Quantized8), cosine, and Jaccard decode as `Double?`,
since computations that produce NaN become SQL NULL. SQL quantization can produce nonfinite
parameters even from finite inputs, without invoking Swift constructor validation. Binary dot and
Hamming distances remain nonoptional. The native functions reject NULL inputs, so wrap a nullable
column or optional argument in `whenPresent`. Its closure
receives a nonoptional expression, and a `CASE` guard returns NULL without calling the function.
Ascending order puts NULL first, so filter before ranking, and compare against an optional value:

```swift
let candidate: EmbeddingVector<3>? = vector
let near = try await database.read { transaction in
  try Document
    .where { row in
      candidate.whenPresent { TursoVec.distanceL2(row.embedding, to: $0) }.lt(Double?(1.5))
    }
    .select(\.title)
    .fetchAll(transaction)
}
```

`.isNot(nil)` filters out missing or undefined scores, and `.ifnull(_:)` supplies a fallback.
For ascending L2 ranking, use `.ifnull(Double.greatestFiniteMagnitude)` to put undefined scores
last. A zero fallback ranks an undefined score as an exact match. Turso reports a zero-norm cosine
as 1, while SQLiteVec returns NULL.

The bundled Rust Turso engine supports `vector`/`vector32`, `vector64`, `vector8`, `vector1bit`,
`vector32Sparse`, JSON extraction, cosine/L2/dot/Jaccard distances, and dense concatenation and
slicing. Compressed columns store `TursoQuantized8Vector` or `TursoSparseFloat32Vector` directly:

```swift
@Table("encoded_documents")
struct EncodedDocument {
  var embedding: TursoQuantized8Vector
  var lexicalEmbedding: TursoSparseFloat32Vector
}

let compressed = try TursoQuantized8Vector(quantizing: [0, 127.5, 255])
let sparse = try TursoSparseFloat32Vector(dimensions: 6, indices: [2, 5], values: [1.5, 2.5])
let dense = compressed.decodedValues()
let denseSparse = sparse.denseValues()

let embedding = EmbeddingVector<3>([0, 127.5, 255])
let inline = try embedding.quantized8()
let sized = try embedding.sparseFloat32()
```

`TursoQuantized8Vector` preserves its unsigned byte codes, scale, and shift. Quantization happens
only when explicitly requested. `TursoSparseFloat32Vector` preserves its dimension count, indices,
and stored values without allocating a dense array during decoding. For fixed dimensions, use
`FixedTursoQuantized8Vector<N>` or `FixedTursoSparseFloat32Vector<N>`. All four encoded types also
conform to `OrbitDatabaseValueConvertible`: raw SQL binds and reads the original bytes without
requantizing or expanding them. Invalid constructor components throw `TursoVectorError`;
match its extensible `code` (`.invalidQuantization` or `.invalidSparseComponents`) and use `reason`
for diagnostics. Malformed serialized bytes throw `VectorDecodingError.invalidBytes(reason:)`,
whose reason names the length or metadata mismatch.

`BinaryEmbeddingVector<N>` stores packed logical bits. `packedBytes` omits database metadata;
use `.TursoBinaryBytesRepresentation` for Turso or `.PackedBitsRepresentation` for SQLiteVec, which
requires dimensions divisible by eight. `TursoVec.distanceHamming` returns the number of differing
bits as a `Double`, agreeing with the local vector's `hammingDistance(to:)` integer result.
Binary cosine distance uses the same native SQL function. `TursoVec` helpers only accept Turso's
encodings, so structured queries use `.TursoFloat64BytesRepresentation` for `EmbeddingVector64`
and `.TursoBinaryBytesRepresentation` for binary vectors; raw float64, Float16, and packed-bit
representations do not compile with them. Upstream now focuses on SQLiteVec and Rust Turso: libSQL
helpers and the bfloat16 vector type have been removed, and Float16 vectors only serialize.

`TursoVec.concat` accepts two dense float32 or float64 vectors. `TursoVec.slice` also supports
sparse float32 and uses a zero-based inclusive start and exclusive end. Both return array
representations for dense vectors and `TursoSparseFloat32Vector` for sparse vectors by default;
use `as:` for fixed-size results. Binary vectors support cosine, dot,
and Jaccard distances, but not L2.

The bundled engine does not implement libSQL's `vector16`, `vectorb16`, `libsql_vector_idx`, or
`vector_top_k`; executing their raw SQL against `TursoPool` throws `SQLiteError`.
Use distance ordering and `limit` for nearest neighbors in the
local engine.

`TursoVectorTests` exercises conversions, Swift blob bindings, typed columns, sparse storage,
distance ordering, concatenation, slicing, dimension errors, rollback, and connection setup
against real file-backed `TursoPool` instances. It verifies that encoded values retain their
bytes when fetched and rebound, verifies packed binary columns and Hamming distances against
local results, and checks the errors for unavailable libSQL functions.
`TursoVectorValueTests` also validates raw conversions with `StructuredQueries` disabled.
Run the dedicated suites with:

```sh
swift test --disable-default-traits --traits Turso,StructuredQueries,Vectors --filter 'TursoVectorTests|TursoVectorValueTests'
```

## Collations and functions

Functions written in Swift are registered on a `SQLiteConfiguration`, and receive and return
`OrbitDatabaseValue`s. An `argumentCount` of `nil` takes any number of arguments, and an error a
function throws fails the statement that called it:

```swift
var configuration = SQLiteConfiguration.default
configuration.registerFunction("reversed", argumentCount: 1, flags: [.deterministic]) {
  arguments in
  arguments[0].textValue.map { .text(String($0.reversed())) } ?? nil
}
```

An aggregate builds up an accumulator over the rows of each group:

```swift
struct LongestText: SQLiteAggregateAccumulator {
  var longest: String?

  mutating func step(_ arguments: borrowing SQLiteFunctionArguments) throws {
    guard let text = arguments[0].textValue else { return }
    if text.count > longest?.count ?? -1 { longest = text }
  }

  func finish() throws -> OrbitDatabaseValue {
    longest.map(OrbitDatabaseValue.text) ?? nil
  }
}

configuration.registerAggregateFunction("longest", argumentCount: 1, LongestText())
```

The same registration methods are available on `SQLiteConnectionAccess` for installing on one
connection. Configuration registration delegates to these methods for every connection it opens:

```swift
var connection = try SQLiteConnection(path: ":memory:", configuration: .default)
try connection.withConnectionAccess { access in
  try access.registerAggregateFunction("longest", argumentCount: 1, LongestText())
}
```

Installed callbacks live until replacement or connection close. Aggregate expressions are evaluated
once per group. Function flags support `.deterministic`, `.directOnly`, and `.innocuous`; the Swift
bridge supplies UTF-8 encoding. Installation failures throw from connection access, or during opening
when registered through configuration.

With the `StructuredQueries` trait, collating sequences and functions can also be declared with the
`@DatabaseCollation` and `@DatabaseFunction` macros. Their `register(collation:)` and
`register(function:)` helpers work on both configuration and connection access:

```swift
@DatabaseCollation
func localized(_ lhs: String, _ rhs: String) -> CollationOrder {
  CollationOrder(lhs.localizedCompare(rhs))
}

extension Collation where Self == NamedCollation {
  static var localized: Self { Self($localized) }
}

var configuration = SQLiteConfiguration.default
configuration.register(collation: $localized)

let database = try OrbitIPCDatabase(
  path: databasePath,
  configuration: configuration
)

let reminders = try await database.read { transaction in
  try Reminder.order { $0.title.collate(.localized) }.fetchAll(transaction)
}
```

Register through the configuration rather than installing on a connection directly. A collation or
function is only known to the connection it was installed on. The native pool owns several
connections, so installing on one directly would leave queries on every other connection failing
with "no such collation sequence".

These helpers work against any SQLite build. A collation's comparator is handed its own user data
directly, and a function's callbacks read their arguments and write their results through the same
`SQLiteLibrary` the connection was opened with, so a caller-supplied build drives them exactly as
the linked one does.

`OrbitIPCDatabase` is `Identifiable`. Its default identifier is derived from its multiprocess
writer's `path`, and callers can override it when constructing the database. File databases derive a
stable identifier from their resolved filesystem paths. Symbolic links in the file and its existing
parent directories are resolved even before the database file is created, so IPC discovery and
open locks agree across those aliases. `OrbitDatabasePath` keeps its original standardized spelling;
explicit identifiers remain application-defined. Identity is path-based, so hard links with different
names still need an explicit shared identifier. A database private to its connection receives a
unique identifier. Process-local drivers, such as `SQLiteQueue` and `TursoPool`, cannot be passed
to `OrbitIPCDatabase`.

## SQL authorization

Set `SQLiteConfiguration.authorization` to install a policy on every connection opened by a queue
or pool. Authorization receives a typed action with its schema and originating view or trigger:

```swift
var configuration = SQLiteConfiguration.default
configuration.authorization = { event in
  if case .attach = event.action { return .deny }
  return .allow
}
```

Connections and transactions also expose `withAuthorization(_:perform:)` for synchronous scopes:

```swift
try await database.read { transaction in
  try transaction.withAuthorization({ event in
    if case .read(table: "secrets", column: _) = event.action { return .deny }
    return .allow
  }) {
    try transaction.fetchAll("SELECT title FROM reminders") { $0[0].textValue }
  }
}
```

Scoped policies compose with the configured policy and outer scopes: any denial wins, and an
allowance cannot override the library's transaction or read restrictions. `.ignore` uses SQLite's
action-specific behavior, including replacing a read column with NULL; it does not generally
prevent side effects. Ignoring required transaction control or driver settings is treated as denial.
Recovery rollback and restoration of temporary settings bypass application policies.

`SQLiteConnectionAccess.setAuthorization(_:)` replaces the persistent policy on one connection;
read and write connections forward this operation. Pass `nil` to remove it. The change persists
across later loans, so use configuration for a policy that must cover every pool connection.
Policies run during statement preparation, not every cached execution: keep captured permissions
stable and replace the policy to apply changes. Replacement and scoped entry/exit invalidate
prepared statements. Release outstanding cursors before changing policies or entering a scope,
and consume scoped cursors inside that scope. Handlers must not access their connection.
Backends without authorizer support throw `SQLiteFeatureUnavailableError` when a policy is installed.

## Migrations

`OrbitDatabaseMigrator` brings a database's schema up to date, one registered migration at a time.
Register every migration the application has shipped, oldest first, and migrate when the database
opens:

```swift
var migrator = OrbitDatabaseMigrator()
migrator.registerMigration("Create reminders") { transaction in
  try transaction.execute(
    "CREATE TABLE reminders (id INTEGER PRIMARY KEY, title TEXT NOT NULL)"
  )
}
migrator.registerMigration("Add completion") { transaction in
  try transaction.execute(
    "ALTER TABLE reminders ADD COLUMN isCompleted INTEGER NOT NULL DEFAULT 0"
  )
}

let database = try OrbitIPCDatabase(path: databasePath)
try await migrator.migrate(database)
```

Each pending migration runs in a write transaction of its own, which also records its identifier,
so a run that stops part way — on an error, or because its task was cancelled — resumes where it
stopped, and a migration that throws is rolled back with the error rethrown as it was. Whether
anything is pending is read before the write lock is taken: launching with a database that is
already up to date locks nothing and announces nothing to other processes. A migration that has
shipped must never change afterwards; register a new one instead. `migrateBlocking` does the same
from synchronous code.

`upTo:` stops after a given migration, which is how a test checks one migration against the data
the migrations before it left behind:

```swift
try await migrator.migrate(database, upTo: "Create reminders")
try await database.write { transaction in
  try transaction.execute("INSERT INTO reminders (title) VALUES ('Old')")
}
try await migrator.migrate(database, upTo: "Add completion")
```

A target that is not registered, or one that a later migration has already gone past, throws
`OrbitDatabaseMigrationTargetError` before anything is written.

### Foreign keys

A migration runs with foreign keys off by default, and the whole database is checked for violations
just before the migration commits. That is what makes SQLite's procedure for the schema changes
`ALTER TABLE` cannot make safe to follow — create the new table, copy the rows across, drop the old
one, rename the new one — since dropping a table other tables refer to with foreign keys on would
delete, or cascade to, every row that refers to it. A migration that leaves violations is rolled
back with an `OrbitDatabaseForeignKeyViolationError` listing them, and the migrations before it
stay applied.

Register a migration with `foreignKeyChecks: .immediate` to keep foreign keys enforced statement by
statement instead. The check reads every table with a foreign key, which on a large database takes
time. Setting `defersForeignKeyChecks` to `false` skips it for the deferred migrations registered
after that, which still run with foreign keys off, trading the guarantee for that time; the ones
registered earlier keep their check. A connection without foreign keys on has nothing to defer or
check. A rebuild outside the migrator runs the same check itself: `foreignKeyViolations()` is
available on every transaction and connection, and returns each `OrbitDatabaseForeignKeyViolation`.
Turso cannot run the check, so there a migration that would be checked throws
`SQLiteFeatureUnavailableError` before it runs; `.immediate` migrations, which Turso enforces as
they go, and unchecked ones apply as usual.

For explicit behavior independent of the legacy deferred-check settings, use `foreignKeyPolicy:`:

```swift
migrator.registerMigration("Rebuild reminders", foreignKeyPolicy: .validateBeforeCommit) {
  transaction in
  // Rebuild the table with enforcement temporarily disabled.
  // Every foreign key is checked before this migration commits.
}
```

The policies are `.connection` (preserve the connection's enforcement), `.validateBeforeCommit`
(disable enforcement during the migration, then validate even if it was initially disabled), and
`.disabled` (disable enforcement without a final check). The existing `foreignKeyChecks:` overload,
its default, and `defersForeignKeyChecks` keep their original behavior.

### The table of applied migrations

Applied migrations are recorded in a table named `orbit_migrations`, created by the first migration
to run. It has the layout GRDB gives its own table, so a database GRDB's `DatabaseMigrator` has been
migrating can continue its history under the same identifiers. `.grdb` is a migrator that records
it in GRDB's own `grdb_migrations` table:

```swift
var migrator = OrbitDatabaseMigrator.grdb
```

`migrations` lists the registered identifiers. Call `status(in:)` on a read or write transaction
or a connection to read the history once. If the table is missing, the snapshot reports no
applied identifiers and the read leaves the database untouched.

```swift
let status = try await database.read { try migrator.status(in: $0) }
print(status.pendingMigrations)
print(status.isSuperseded)
```

On the `OrbitDatabaseMigrationStatus` snapshot, `appliedIdentifiers` includes identifiers missing
from `registeredIdentifiers`. `appliedMigrations` lists known applied migrations in registration
order. `completedMigrations` stops at the first gap. `isComplete` tells you whether
all registered migrations have run, and `isSuperseded` whether any applied one is unregistered.

### Several processes

Processes that share a database may all migrate it as they launch. Each migration's transaction
checks again, under the write lock, whether another process applied it in the meantime, so every
migration runs once. It waits for the lock as long as the connection's busy policy allows, and
fails with `SQLITE_BUSY` once that gives up. To wait longer, migrate on a connection whose timeout
you raise, which is put back when the access ends:

```swift
try await database.writeWithoutTransaction { connection in
  try connection.setBusyPolicy(.timeout(.seconds(30)))
  try migrator.migrate(connection)
}
```

A migration applied by a newer build of the application is tolerated: an older build migrates the
ones it knows and leaves the rest alone. An older build can check `isSuperseded` to detect
a schema it does not fully know.

```swift
if try await database.read({ try migrator.status(in: $0).isSuperseded }) {
  showUpdateRequiredAlert()
}
```

The migrations a run commits are announced together once it ends, so observations in other
processes fetch again after the schema they read has changed.

### Erasing during development

While migrations are still being designed, editing one that has already run is quicker than
registering another. With `eraseDatabaseOnSchemaChange` on, a migrator that finds a migration it
applied removed or renamed, or the schema no longer what its migrations produce, erases the database
and runs every migration from the first. That destroys data, so keep it out of the application you
ship:

```swift
var migrator = OrbitDatabaseMigrator()
#if DEBUG
migrator.eraseDatabaseOnSchemaChange = true
#endif
```

The migrator finds a change by applying the migrations to a temporary database, opened with the
same configuration, and comparing its schema with the database's; `hasSchemaChanges(_:)` asks the
same question without erasing anything. A database whose migrations have not changed is still
neither locked nor announced. The erase drops everything in one transaction and resets
`user_version` to 0, and observers and other processes see it as a change to the whole database.
With the flag on, an applied migration the migrator does not register counts as removed, so every
process that opens the database must register the same migrations: an older build erases what a
newer one migrated.

## Database regions

`OrbitDatabaseRegion` describes a set of database columns without opening or inspecting a
database. A region can be empty, cover the full database, cover whole tables, or cover selected
columns:

```swift
let everything = OrbitDatabaseRegion.fullDatabase
let reminders = OrbitDatabaseRegion(table: "reminders")
let rawColumns = OrbitDatabaseRegion(columns: ["title", "isCompleted"], in: "reminders")
let archived = OrbitDatabaseRegion(table: "reminders", schema: "archive")
```

With the `StructuredQueries` trait, regions can also be named through a table's type:

```swift
let reminders = OrbitDatabaseRegion(Reminder.self)
let titles = OrbitDatabaseRegion(Reminder.title)
let visibleFields = Reminder.databaseRegion { ($0.title, $0.isCompleted) }
```

Typed table instances produce the region of their entire table; their stored values do not narrow
the region. Raw regions default to `SQLiteSchemaName.main`; use `.temp` or a string literal for a
temporary or attached schema. Regions conform to `SetAlgebra`, supporting union, intersection,
symmetric difference, subtraction, containment, and overlap testing. Subtraction can express
exclusions such as every column in a table except one particular column. Whole-table regions absorb
their column regions, while regions for distinct tables or schemas do not intersect.

A read transaction can derive the region of raw `SQL` by asking SQLite to compile it:

```swift
let region = try await database.read { transaction in
  try OrbitDatabaseRegion("SELECT title FROM reminders WHERE NOT isCompleted", in: transaction)
}
```

Compilation resolves tables, columns, views, and attached schemas without executing the statement
or evaluating its bindings. Region derivation rejects statements that may write and treats
read-only pragmas as full-database reads. Value observations track the same region without
deriving it separately: each statement SQLite prepares records what it reads, and the connection's
statement cache keeps that alongside the statement, so a refetch compiles nothing.

## Observation

`SQLiteQueue`, `SQLitePool`, `TursoPool`, and `OrbitIPCDatabase` are observable databases. A value
observation fetches an initial value, then fetches again after a committed write that may affect
its region.

With `StructuredQueries`, call `observation()` on a statement request to observe a table query,
projection, join, or typed SQL. SQLite resolves the read region through views and subqueries
down to their tables and columns.

```swift
let reminders = Reminder.where { !$0.isCompleted }.allRowsRequest().observation()

let firstReminder = Reminder.order { $0.id }.limit(1).firstRowRequest().observation()

let titles = Reminder.where { !$0.isCompleted }.select(\.title).allRowsRequest().observation()

let incompleteCount = #sql("SELECT count(*) FROM reminders WHERE NOT isCompleted", as: Int.self)
  .firstRowRequest()
  .observation()

for try await reminders in reminders.values(in: database) {
  render(reminders)
}
```

Equal requests share an observation while it is alive. For an independent observation,
use `OrbitValueObservation.tracking { try request.fetch($0) }`. Use `selectStar()` before
building a request for all tables in a join. A first-row request runs the SQL as written,
so add `limit(1)` when the table query should return at most one row.

For a custom fetch, the observation tracks every region read by the closure and updates its region
after each successful fetch. It also tracks properties read from Swift `Observable` values:

```swift
let incompleteCount = OrbitValueObservation.tracking { transaction in
  try Reminder.where { !$0.isCompleted }.fetchCount(transaction)
}
```

`OrbitExternalValue` is a thread-safe observable reference for simple external
state. Dynamic member lookup tracks only the fields the fetch actually reads:

```swift
struct Filters: Sendable {
  var showsCompleted = false
  var ordering = Ordering.date
}

let filters = OrbitExternalValue(Filters())
let reminders = OrbitValueObservation.tracking { transaction in
  if filters.showsCompleted {
    try Reminder.where(\.isCompleted).fetchAll(transaction)
  } else {
    try Reminder.where { !$0.isCompleted }.fetchAll(transaction)
  }
}

filters.ordering = .title       // Does not refetch this observation.
filters.showsCompleted = true   // Refetches with the other branch.
```

Access `.value` when the entire wrapped value is a dependency. Use `update` for an atomic
read-modify-write. Every successful fetch replaces its previous observable and database
dependencies, so conditionals follow only their currently active branch. Other `Observable` types
participate automatically when they can be safely read from the fetch's nonisolated executor;
actor-isolated models cannot be captured and read there directly.

Pass `region:` to use an explicit region instead. A fetch that uses `sqliteConnection` directly can
include those dependencies by calling `transaction.notifyReads(in:)`.

Commits from the observed driver, another database handle, or another process carry regions, so
observations avoid refetching after unrelated writes. A custom observable database that reports a
commit without a region is handled conservatively.

An observation also registers the region it reads with the database it observes, so that an
`OrbitIPCDatabase` whose transport filters by region spares it, and its process, announcements of
unrelated commits altogether. When a fetch reads beyond what was registered while it ran, the
observation widens the registration and then fetches again, so a commit that lands in between is
never missed.

The default refetch controller starts immediately and retries when a newer invalidation supersedes
its read. Turso applications with expensive fetches can wait for only the writers that were active
alongside the triggering commit, then fetch their combined result:

```swift
let reminders = Reminder.all.allRowsRequest().observation()
  .refetching(.coalesced)
```

An isolated commit is not delayed, and writers that begin later do not extend the captured wait.
Use `.once` to perform one fetch for the accumulated database invalidations and publish it even if
it became stale. An observable dependency invalidated during that fetch still schedules separate
work to restore its one-shot registration. Custom
`OrbitValueObservationRefetchController` implementations receive a scoped, noncopyable context whose
snapshot exposes active-writer state, affected and tracked regions, and accumulated refetch
reasons. They build on `waitForActiveWriters()` and `fetch(publishing:)`; a controller owns its
retry loop and must finish with either a published or cancelled result.

Use `updates(in:)` when every accepted fetch matters, including one whose output was suppressed by
`filter`, `compactMap`, or `removeDuplicates`:

```swift
for try await update in reminders.updates(in: database) {
  switch update {
  case .emitted(let change):
    render(change.value)
  case .noEmission(let source):
    logger.debug("No value emitted after \(source)")
  }
}
```

An update counts an accepted fetch, not a database notification: a transaction rejected by
`filterTransactions`, or a fetch superseded before its result was accepted, produces no update.
The `noEmission` case has no value because operators such as `compactMap` may produce no value of
the observation's output type at all.

Use `changes(in:)` when only emitted values and the reason for each fetch matter. An initial fetch
has an `.initial` source; a committed transaction reports whether it came from this process or
another one:

```swift
for try await change in reminders.changes(in: database) {
  switch change.source {
  case .initial:
    initialize(with: change.value)
  case .transaction(.local):
    updateFromLocalWrite(change.value)
  case .transaction(.external):
    updateFromExternalWrite(change.value)
  case .observable:
    updateFromObservableState(change.value)
  }
}
```

All three sequences start observing when iteration begins, and buffer every element a slow consumer
has not taken yet. Pass a `bufferingPolicy` to bound that buffer, which lets a slow loop skip ahead
to the current state of the database rather than working through every intermediate one:

```swift
for try await change in reminders.changes(in: database, bufferingPolicy: .bufferingNewest(1)) {
  await render(change)
}
```

The callback API is the primitive beneath the asynchronous sequences. Use `onChange` for emitted
values only:

```swift
let subscription = try reminders.subscribe(
  to: database,
  onError: report,
  onChange: { change in render(change.value) }
)
```

Use `onUpdate` to receive the same emitted and no-emission outcomes as `updates(in:)`:

```swift
let subscription = try reminders.subscribe(
  to: database,
  onError: report,
  onUpdate: process
)
```

Retain the returned `OrbitSubscription` for as long as changes should be delivered. Multiple
subscribers to the same observation and database share one fetch. Observations support ordered,
non-terminal transformations after each database fetch has ended:

```swift
let titles = reminders
  .filter { !$0.isEmpty }
  .compactMap { $0.first?.title }
  .map { $0.uppercased() }
  .removeDuplicates()
```

`filter` and `compactMap` suppress individual values without ending the observation. A thrown
operator error ends it. Operators run in their written order, and every emitted change keeps the
source metadata of the fetched value. `removeDuplicates(by:)` accepts a custom comparison.

`handleEvents` traces what an observation is doing without changing what it produces, which is the
way to check that a chain is not fetching more often than it needs to:

```swift
let traced = reminders.handleEvents(
  willFetch: { fetchCount.withLock { $0 += 1 } },
  didReceiveValue: { logger.debug("\($0.count) reminders") }
)
```

`didReceiveValue` observes values at that operator's position in the chain, so an upstream `filter`
or `removeDuplicates` hides the values it suppressed. The remaining callbacks belong to the runtime
that subscribers share, not to any one subscriber: `willStart` runs for the fetch the first
subscriber triggers, and `didCancel` runs once the last subscriber goes away. Since a local write
is fetched inside its own transaction, `willFetch` precedes the `databaseDidChange` for that write;
every other fetch follows the commit that prompted it.

Callback delivery is scheduled with Swift concurrency. The default `.async()` scheduler uses the
cooperative executor; `.async(on:)` targets an actor, and `.mainActor` is the main-actor spelling.
An actor scheduler delivers immediately when subscription already starts on that actor, including
its initial value. Starting elsewhere preserves callback order across the asynchronous hop.
`.immediate` introduces no scheduling boundary and performs the initial read before `subscribe`
returns:

```swift
let subscription = try reminders.subscribe(
  to: database,
  scheduling: .mainActor,
  onError: { @MainActor error in report(error) },
  onChange: { @MainActor change in render(change.value) }
)
```

On platforms with SwiftUI, `.animation(_:)` and `.transaction(_:)` deliver on the main actor inside
an `Animation` or a `Transaction` without importing a second package product. Any other main-actor
scheduler can be wrapped the same way, as in `.mainActor.animation(.default)`:

```swift
let subscription = try reminders.subscribe(
  to: database,
  scheduling: .animation(.default),
  onError: { @MainActor error in report(error) },
  onChange: { @MainActor change in render(change.value) }
)
```

When the initial value is immediate, it is delivered directly and does not enter the SwiftUI
transaction; only scheduled callbacks do.

Use `filterTransactions(_:)` to avoid fetching for irrelevant commit notifications. The commit's
origin identifies whether the sender was this process or another one; the initial value is always
fetched:

```swift
let remoteReminders = reminders.filterTransactions { commit in
  commit.origin == .external
}
```

The predicate can also inspect the latest value accepted at that point in the operator chain. It is
`nil` until the first value is produced there, and values suppressed by an earlier operator do not
replace it:

```swift
let staleReminders = reminders.filterTransactions { commit, previousValue in
  commit.origin == .external || previousValue?.contains(where: \.isStale) == true
}
```

Local observations fetch their pending value through the write transaction and publish it only
after SQLite commits. A rollback, including a failed `COMMIT`, discards that value. External commit
announcements trigger a fresh read instead. Fetch failures end the callback subscription or
throwing asynchronous sequence; they never roll back the write whose final state was being fetched.

For transaction lifecycle events that do not produce a value, register an
`OrbitDatabaseTransactionObserver` directly with any `OrbitObservableDatabase`. Its
`databaseDidRead(in:)` hook receives regions read by local transactions.
`databaseDidChange(in:)` receives each provisional region from a directly observed write, or the
aggregate committed region from another handle or a concurrent-write driver.
`databaseWillCommit` receives a read-only view of a pending serial transaction and may throw to
abort the write, and `databaseDidCommit` identifies the transaction's local or external origin.
An observer that only cares about part of the database can say so, and change its mind later:

```swift
let subscription = try database.subscribe(
  transactionObserver: CommitLogger(),
  region: OrbitDatabaseRegion(Reminder.self)
)
try subscription.updateRegion(OrbitDatabaseRegion(Reminder.self).union(OrbitDatabaseRegion(Tag.self)))
```

The region is a lower bound: commits that overlap it are always reported, while commits outside it
made through other handles or by other processes may be skipped. Work performed directly through
`sqliteConnection` can publish its regions explicitly:

```swift
try await database.write { transaction in
  try performDirectSQLiteRead(transaction.sqliteConnection)
  transaction.notifyReads(in: OrbitDatabaseRegion(Reminder.self))

  try performDirectSQLiteWrite(transaction.sqliteConnection)
  transaction.notifyChanges(in: OrbitDatabaseRegion(Reminder.self))
}
```

Read notifications are immediate and remain local to the process. Repeated calls publish repeated
observer events. A rollback follows provisional changes with `databaseDidRollback`.

## Fetch properties

`@FetchAll`, `@FetchOne`, and `@Fetch` are the property wrappers over that observation machinery.
`@Fetch` is always available; `@FetchAll` and `@FetchOne` need the `StructuredQueries` trait.
A property declares the query it wants, and stays current with it:

```swift
@Table struct Reminder { let id: Int; var title: String; var isCompleted = false }

struct RemindersView: View {
  @FetchAll(Reminder.where { !$0.isCompleted }.order(by: \.title)) var reminders
  @FetchOne(Reminder.all.count()) var total = 0

  var body: some View {
    List(reminders, id: \.id) { reminder in Text(reminder.title) }
    Text("\(reminders.count) of \(total)")
  }
}
```

`@FetchAll` produces every row a query returns, and fetches an entire table when declared without
one. `@FetchOne` produces a single value: a count, an aggregate, or a row. A property whose value
is not optional keeps the value it was declared with until the first read finishes, and a query
that returns no row fails it with `OrbitDatabaseRecordNotFoundError`; declaring the value optional
makes an absent row `nil` instead.

```swift
@FetchAll var reminders: [Reminder]                       // Every reminder.
@FetchOne(Reminder.find(id)) var reminder: Reminder?      // One row, or nil.
@FetchOne(Reminder.all.count()) var count = 0             // An aggregate.
```

`@Fetch` takes either an `OrbitFetchKeyRequest` or an `OrbitValueObservation`. A request is how
several queries that must agree with one another are written. Its `fetch` runs in one read
transaction, so the values it assembles come from a single snapshot, and the property refetches
when a write touches any region any of them read:

```swift
struct RemindersOverview: OrbitFetchKeyRequest {
  struct Value: Sendable {
    var incompleteCount = 0
    var newest: [Reminder] = []
  }

  func fetch(_ transaction: borrowing SQLiteReadTransaction) throws -> Value {
    try Value(
      incompleteCount: Reminder.where { !$0.isCompleted }.fetchCount(transaction),
      newest: Reminder.order { $0.createdAt.desc() }.limit(10).fetchAll(transaction)
    )
  }
}

@Fetch(RemindersOverview()) var overview = RemindersOverview.Value()
```

Passing a value observation directly preserves its operators, external dependencies, refetch
controller, and shared runtime:

```swift
let incompleteTitles = Reminder.where { !$0.isCompleted }.order(by: \.title)
  .allRowsRequest()
  .observation()
  .map { $0.map(\.title) }
  .removeDuplicates()

@Fetch(incompleteTitles) var titles = [String]()
```

If `filter` or `compactMap` suppresses the initial value, the property keeps its declared value and
finishes loading normally while it waits for a later value the observation accepts.

Copies of one observation share an identity, so a stored observation survives SwiftUI view
reconstruction. When a declaration constructs a fresh observation each time, give it a stable
identity. Changing that identity replaces the observation:

```swift
@Fetch(makeObservation(for: filter), id: filter) var reminders = [Reminder]()
```

### The database a property reads

A property is created wherever the property it wraps lives, which is rarely somewhere a database is
at hand, so it reads from `OrbitDefaultDatabase.current` unless it is given one:

```swift
@main
struct RemindersApp: App {
  init() { OrbitDefaultDatabase.set(try! appDatabase()) }
  var body: some Scene { WindowGroup { RemindersView() } }
}
```

`OrbitDefaultDatabase.withValue(_:operation:)` overrides it for the duration of an operation, which
is how a test gives itself a database of its own without touching the process-wide one. Accessing
`OrbitDefaultDatabase.current`, or reading a property that cannot find a database, terminates with
detailed setup instructions. `OrbitDefaultDatabase.currentIfConfigured` returns `nil` instead when
no default is available. The default and the SwiftUI environment value both hold an
`any OrbitObservableDatabaseWriter` (an `OrbitDatabaseWriter` that is also an
`OrbitObservableDatabase`), so `Row` and `SingleRow` can always save to the database they resolve.
A read-only observable database can still be handed to a fetch property through its `database:`
argument. A SwiftUI property waits until its environment has been resolved, so providing a database
with `.orbitDatabase(...)` does not require a process-wide default.

Enable the `Dependencies` trait to configure the same default with
[swift-dependencies](https://github.com/pointfreeco/swift-dependencies):

```swift
.package(
  url: "https://github.com/your-org/sqlite-orbit",
  from: "0.1.0",
  traits: ["default", "Dependencies"]
)
```

```swift
import Dependencies
import SQLiteOrbit

prepareDependencies {
  $0.orbitDefaultDatabase = try! appDatabase()
}
```

`OrbitDefaultDatabase.current` and `@Dependency(\.orbitDefaultDatabase)` then resolve the same
database. An `OrbitDefaultDatabase.withValue` scope wins over a dependency override, and a
dependency override wins over the process default installed by `OrbitDefaultDatabase.set`.

The `SQLiteOrbitTestSupport` product supplies a Swift Testing trait that installs a task-local
database for every test case. A database construction expression is evaluated separately for each
case, so tests remain isolated while running in parallel:

```swift
import SQLiteOrbitTestSupport
import Testing

@Suite(.orbitDatabase(try testDatabase()))
struct RemindersTests {
  @Test func loadsReminders() {
    let model = RemindersModel()
    #expect(model.reminders.count == 2)
  }
}
```

A property does not query until something reads it. Reading it the first time performs the fetch
and starts the observation, so a SwiftUI view can be re-created as often as SwiftUI likes without
each rebuilt property costing a query.

### Row mutations

Primary-keyed tables support updating the latest row within an existing write transaction:

```swift
try await database.write { transaction in
  try Reminder.update(id: reminderID, in: transaction) { reminder in
    reminder.title = "Buy milk"
  }
}
```

The mutation can return a result. A missing row or a changed primary key throws; this operation
never inserts a replacement for a deleted row. `Row.update` uses this same public primitive.

For synchronous main-actor callbacks, `Row.updateBlocking` and `SingleRow.updateBlocking` commit
before returning and report failures through both the thrown error and `saveError`. SwiftUI bindings
use them too. Use the asynchronous methods from asynchronous code.

### Reusable requests

Queries can produce requests usable in transactions, observations, and `Fetch`:

```swift
let request = Reminder.order(by: \.title).allRowsRequest()
let rows = try await database.read { try request.fetch($0) }
let observation = request.observation().removeDuplicates()
@Fetch(request) var reminders = [Reminder]()
```

`firstRowRequest()` returns the first row or `nil`; `requiredFirstRowRequest()`
throws `OrbitDatabaseRecordNotFoundError` when no row exists. Table, scalar, selection, and tuple
queries have request helpers. `FetchAll` and `FetchOne` compose the same public `Fetch` lifecycle.
Equal requests share a live observation definition; each database has its own runtime and each
subscriber chooses its own scheduler.

### The projected value

The projected value is the rest of the property: whether a read is in flight, the error one failed
with, a reader for one of its members, and the queries it can be given later.

```swift
@FetchAll(Reminder.all) var reminders

$reminders.isLoading           // Whether a read is in flight.
$reminders.loadError           // The error the last read failed with.
try await $reminders.load()    // Read the same query again.
let count = $reminders.count   // An `OrbitFetchReader<Int>`.

// Every value the property observes, starting with the rows as they stand.
for await reminders in $reminders.values {
  render(reminders)
}
```

A read that fails leaves the value the property last produced in place, reports the error through
`loadError`, and ends the observation; `load()` reads again and resumes it, which is what a retry
button calls.

`load(_:)` replaces the query or value observation the property observes, which is what a filter or
a sort control drives:

```swift
try await $reminders.load(Reminder.where { $0.title.contains(search) })
```

It returns an `OrbitFetchLoad`. Unlike an `OrbitSubscription`, a load is not an ownership token:
the property owns its observation, so discarding the load leaves the query running. Awaiting
`waitUntilFinished()` ties the observation to the lifetime of a SwiftUI view's `task`, so drilling
into a child screen stops the query and popping back restarts it, and `cancel()` stops it early:

```swift
.task { try? await $reminders.load(Reminder.order(by: \.title)).waitUntilFinished() }
```

Explicit cancellation or query replacement finishes the wait normally; an observation failure
propagates its error. Cancelling the waiting task cancels that exact registration and throws
`CancellationError`.

Assigning one projected value to another hands over its query, and a reader projected from a member
stays current with the rest of the property.

### Where values are delivered

By default a property fetches its first value on the thread that first reads it, and delivers later
ones as the observation produces them. Pass a `scheduler:` to move that elsewhere — any
`OrbitValueObservationScheduler`, including `.mainActor` — or, in SwiftUI, `.animation(_:)` or
`.transaction(_:)`, which deliver every change on the main actor inside that animation or
transaction. `load(_:scheduler:)` takes the same argument:

```swift
@FetchAll(Reminder.all, scheduler: .animation(.bouncy)) var reminders
@FetchAll(Reminder.all, scheduler: .mainActor) var reminders

try await $reminders.load(query, scheduler: .transaction(Transaction(animation: .snappy)))
```

Request-backed declaration identity includes the database instance and the request type and value.
Equal requests share underlying observations independently of delivery scheduling. An
observation-backed fetch uses the observation's definition identity, or the explicit `id:` supplied
with it. SwiftUI remembers the declaration's identity separately from the currently loaded source,
so a `load()` or projected-value assignment survives an unchanged declaration being rendered again.
Changing the declaration's request, observation identity, or database replaces the observation; a
value-only declaration leaves it alone.

The scheduler is not part of that identity, so schedulers need not be `Hashable`. A view rendered
again with a different scheduler — a new animation, say — keeps its observation and delivers
through the new scheduler from then on, unless a `load` or assignment has chosen a scheduler since.
Whether the first value arrives before the property's first read returns is decided once, by the
scheduler in effect when the observation starts. A main-actor scheduler never blocks a read for it:
the property starts with its declared value and the first fetched value arrives on the main actor.

### Sections

Section collections can also group values without a database or property wrapper:

```swift
let sections = OrbitFetchSectionCollection(grouping: reminders, by: \.priority)
```

Keys may be any `Hashable` type, including optionals. Sections follow first appearance, rows within
sections retain their input order, and `sections.elements` preserves the original flat array.
The grouping closure may throw; empty input produces no sections.

A Structured Queries statement can produce a reusable request with a typed section key:

```swift
let request = Reminder.order(by: \.title).sectionedRequest(by: \.priority)
let sections = try await database.read { try request.fetch($0) }
let observation = request.observation()
@Fetch(request, database: database) var observedSections = sections
```

`sectionedRequest(by:)` selects the key alongside each element and orders by it before the query's existing
ordering. The closure form accepts ordering terms such as `.desc(nulls: .last)` and, for explicitly
projected joins, can receive every joined table's columns. Keys keep their decoded type and use Swift
`Hashable` equality; sectioning retains result rows rather than introducing SQL `GROUP BY` aggregation.
Limits apply after section ordering. With `DISTINCT`, uniqueness includes the selected section key.
Multi-column elements use an `@Selection` type; plain tuple elements are not supported.

For a statement that already selects `(element, key)`, `OrbitSectionedRequest(statement)` preserves its
ordering. Raw SQL can use the same grouping operation without the Structured Queries trait:

```swift
let sections = try await database.read { transaction in
  try transaction.fetchSections("SELECT title, priority FROM reminders ORDER BY title") { row in
    (element: row[0].textValue, key: row[1].textValue)
  }
}
```

`@FetchAll` can have the database group its rows. The `sectionBy:` expression is selected alongside
each row and ordered ahead of the query's own ordering, so one pass over the result set both
decodes the rows and lays out the sections:

```swift
@FetchAll(Reminder.order(by: \.title), sectionBy: \.priority) var reminders

var body: some View {
  List {
    ForEach($reminders.sections) { section in
      Section(section.name ?? "None") {
        ForEach(section, id: \.id) { reminder in Text(reminder.title) }
      }
    }
  }
}
```

The expression can be an ordering, or any expression of the query's tables:

```swift
@FetchAll(Reminder.all, sectionBy: { $0.priority.desc(nulls: .last) }) var reminders
@FetchAll(
  Reminder.join(RemindersList.all) { $0.listID.eq($1.id) }.select { ... },
  sectionBy: { _, list in list.title }
) var rows
```

`wrappedValue` is still the flat array of rows in the order the query produced them. A property
with no `sectionBy:` expression still projects `sections`: a single section, named `nil`, holding
every row.

## Cross-process transport

The package includes a public, configurable Unix-domain datagram transport. Processes that need to
communicate must use the same coordination directory and database identifier:

```swift
let transport = try UnixDatagramIPCTransport(
  configuration: .init(directory: coordinationDirectory)
)

let databaseIdentifier = OrbitDatabaseIdentifier(rawValue: "example.sqlite")
let subscription = try transport.subscribe(to: databaseIdentifier) { message in
  switch message {
  case .transactionDidCommit:
    refreshObservations()
  @unknown default:
    break
  }
}

try await transport.send(
  .transactionDidCommit(
    .init(databaseIdentifier: databaseIdentifier, region: .fullDatabase)
  )
)
```

Retain the `OrbitRegionSubscription` for as long as messages should be delivered. Cancelling it, or
releasing its final copy, removes the process's registration when it has no other subscriber for
that database.

Pass a `region:` to `subscribe` to hear only about commits that overlap it. Each process advertises
the union of its subscriptions' regions for a database in the coordination directory, and a sender
skips a process that union does not overlap, so an unrelated commit never wakes it. Widening a
region with `updateRegion(_:)` is advertised before the call returns.

Delivery is bounded, at-most-once, and nondurable. Each send broadcasts to the peer processes that
are discoverable at that moment, and never waits for one of them. A successful return means every
discovered peer either accepted the message into its kernel receive queue or is owed it, not that
its handler has already run.

A peer whose receive queue is full, such as a suspended app, is owed the message's region instead.
The regions of every commit it could not take are merged into one region per database, and a later
commit to a peer that is owed anything joins what it is owed rather than overtaking it. Once the
peer has room, the transport sends it one commit per database it is owed. A peer that falls behind
hears about fewer, broader commits, but never misses a change, and no unbounded user-space queue is
kept for it: what it is owed goes once it is sent, once the peer turns out to be dead, or once the
peer stops subscribing to that database. `UnixDatagramIPCTransport.PartialDeliveryError` reports
only peers the message could not be sent to at all.

Messages use a private versioned binary envelope and are decoded from `Span`; callers exchange
`OrbitIPCMessage` values rather than serialized `Data`. `OrbitIPCMessage` is nonexhaustive so
the library can add coordination messages in future versions.

## Opening a database for several processes

`OrbitIPCDatabase(path:)` owns opening the database, which is what lets it coordinate:

```swift
let database = try OrbitIPCDatabase(path: databasePath)
```

The database is opened by `SQLitePool`, so it runs in WAL mode with concurrent readers and a
single writer, and every connection waits by its configuration's `busyPolicy`, a five-second
timeout by default. Without one, a write that overlaps another process's write fails outright
rather than waiting its turn.

Opening is serialized across every process sharing a coordination directory by an exclusive advisory
lock, held only while the database is being opened. Moving a new database into WAL mode briefly
needs an exclusive lock of SQLite's own, so processes that first open the same database at the same
moment would otherwise contend for it. The lock removes that contention between opens; it does not
replace the busy policy, since closing a WAL database checkpoints it under an exclusive lock too,
and closing is not something a database can hold the open lock across.

Processes coordinate only when they share a coordination directory. The default lives in the
temporary directory; sandboxed applications must supply one both processes can reach, such as an App
Group container:

```swift
let database = try OrbitIPCDatabase(
  path: databasePath,
  coordination: .init(directory: appGroupDirectory)
)
```

A database private to its connection cannot be shared between processes, or pooled, so
`SQLitePool` rejects one; use `SQLiteQueue` for those.

A bare `SQLitePool` does not take the open lock. Several processes opening the same new database
with bare pools at the same moment may get `SQLITE_BUSY` while it switches to WAL, so open a
database shared between processes through `OrbitIPCDatabase`.

Constructing an `OrbitMultiprocessDatabaseWriter` yourself remains available for a database you
configure and open on your own. That cannot coordinate opening, so pass a transport explicitly if
the database is also opened elsewhere. Process-local writers such as `SQLiteQueue` and `TursoPool`
do not satisfy that initializer.

## Announcing committed writes

A database announces every write transaction it commits:

```swift
try await database.write { transaction in
  try Reminder.insert { reminder }.execute(transaction)
}
// Peers have now been sent .transactionDidCommit with the transaction's aggregate region.
```

The announcement is sent after the driver releases its write transaction, never inside it: a peer
told about a commit must be able to read it.

By the time a write commits it is already durable, so a failed announcement never fails the write.
Set an `OrbitIPCDatabase.Delegate` to observe an announcement immediately before its transport
attempt and after it either succeeds or fails. Success means every currently discoverable peer
accepted the message into its transport receive queue or will be sent it once it has room, not that
its handlers processed the message. On failure, the delegate receives the message that could not
reach every peer and the transport's error; the database does not retry because a failed send may
already have reached some peers. Announcing is likewise shielded from the writing task's
cancellation, since peers still need to learn about a commit that happened. A write that throws is
rolled back by its driver and is not announced.

An observed `OrbitIPCDatabase` also subscribes to its peers. Incoming announcements are exposed
as external transaction events and cause active value observations to refetch.

## License

SQLiteOrbit is available under the MIT license. See [LICENSE](LICENSE) for details.
