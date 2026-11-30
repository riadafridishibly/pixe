package cache

import "core:c"
import "core:strings"

// The few SQLite calls the cache uses, from the system library.

foreign import sqlite "system:sqlite3"

@(private) Db :: distinct rawptr
@(private) Stmt :: distinct rawptr

@(private, default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(path: cstring, db: ^Db, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: Db) -> c.int ---
	sqlite3_exec :: proc(db: Db, sql: cstring, cb: rawptr, arg: rawptr, err: ^cstring) -> c.int ---
	sqlite3_errmsg :: proc(db: Db) -> cstring ---
	sqlite3_busy_timeout :: proc(db: Db, ms: c.int) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: Db, sql: cstring, n: c.int, stmt: ^Stmt, tail: ^cstring) -> c.int ---
	sqlite3_finalize :: proc(stmt: Stmt) -> c.int ---
	sqlite3_reset :: proc(stmt: Stmt) -> c.int ---
	sqlite3_step :: proc(stmt: Stmt) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: Stmt, i: c.int, v: i64) -> c.int ---
	sqlite3_bind_text :: proc(stmt: Stmt, i: c.int, s: [^]u8, n: c.int, destructor: uintptr) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: Stmt, i: c.int) -> i64 ---
	sqlite3_column_text :: proc(stmt: Stmt, i: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: Stmt, i: c.int) -> c.int ---
}

@(private) SQLITE_OK :: 0
@(private) SQLITE_ROW :: 100
@(private) SQLITE_DONE :: 101
@(private) SQLITE_OPEN_READWRITE :: 0x2
@(private) SQLITE_OPEN_CREATE :: 0x4
@(private) SQLITE_OPEN_NOMUTEX :: 0x8000
@(private) SQLITE_TRANSIENT :: ~uintptr(0) // SQLite copies the bound text

@(private)
exec :: proc(db: Db, sql: cstring) -> bool {
	return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
}

@(private)
prepare :: proc(db: Db, sql: cstring) -> Stmt {
	s: Stmt
	if sqlite3_prepare_v2(db, sql, -1, &s, nil) != SQLITE_OK do return nil
	return s
}

// Binds the arguments in order: integers, and strings as text.
@(private)
bind :: proc(s: Stmt, args: ..any) {
	sqlite3_reset(s)
	for a, i in args {
		switch v in a {
		case i64:
			sqlite3_bind_int64(s, c.int(i + 1), v)
		case int:
			sqlite3_bind_int64(s, c.int(i + 1), i64(v))
		case string:
			sqlite3_bind_text(s, c.int(i + 1), raw_data(v), c.int(len(v)), SQLITE_TRANSIENT)
		case:
			panic("unsupported bind type")
		}
	}
}

// Runs a statement that returns no rows.
@(private)
run :: proc(s: Stmt, args: ..any) -> bool {
	bind(s, ..args)
	return sqlite3_step(s) == SQLITE_DONE
}

@(private)
column_int :: proc(s: Stmt, i: int) -> i64 {
	return sqlite3_column_int64(s, c.int(i))
}

// Valid until the next step or reset.
@(private)
column_text :: proc(s: Stmt, i: int) -> string {
	p := sqlite3_column_text(s, c.int(i))
	if p == nil do return ""
	return string(p[:sqlite3_column_bytes(s, c.int(i))])
}

@(private)
errmsg :: proc(db: Db) -> string {
	return strings.clone_from_cstring(sqlite3_errmsg(db), context.temp_allocator)
}
