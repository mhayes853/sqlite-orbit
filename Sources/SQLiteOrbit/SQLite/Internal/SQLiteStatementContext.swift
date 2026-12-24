/// What running a statement needs of the connection it runs on.
///
/// A transaction hands this to every cursor and prepared statement it lends. Its pointers are only
/// valid for as long as that transaction, which is why each holder is nonescapable.
struct SQLiteStatementContext {
  let statements: SQLiteStatementCache
  let observations: SQLiteConnectionEvents

  var connection: OpaquePointer { statements.connection }
  var library: UnsafePointer<SQLiteLibrary> { statements.library }
  var authorizer: SQLiteAuthorizerDispatcher { statements.authorizer }
}
