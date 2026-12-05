namespace gs_error;

// PDF §8: portable category/subcode and transaction effect are separate from
// platform codes. This flat packet owns no message, SQL or callback reference.
// Context-owned byte lanes retain optional diagnostic text independently.
const MAX_MESSAGE_BYTES: i64 = 65536;
const OPEN: u32 = 1;
const PREPARE: u32 = 2;
const BIND: u32 = 3;
const EXECUTE: u32 = 4;
const COMMIT: u32 = 5;
const ROLLBACK: u32 = 6;
const CLEANUP: u32 = 7;
const CLOSE: u32 = 8;
const COPY: u32 = 9;
const SOURCE: u32 = 10;
const ABI_MISMATCH: u32 = 1;
const INVALID_HANDLE: u32 = 2;
const WRONG_THREAD: u32 = 3;
const SYNTAX_INVALID_UTF8: u32 = 1;
const DECIMAL_DIVISION: u32 = 1;
const TYPE_INVALID_JSON: u32 = 1;
const TYPE_INVALID_JSON_POINTER: u32 = 2;
const TYPE_JSON_KIND: u32 = 3;
const TYPE_INVALID_UTF8: u32 = 4;
const CORRUPT_INVALID_UTF8: u32 = 1;
const DIVIDE_BY_ZERO: u32 = 2;
const UNIQUE: u32 = 1;
const FOREIGN_KEY: u32 = 2;
const NOT_NULL: u32 = 3;
const CHECK: u32 = 4;
const GENERATED_CYCLE: u32 = 5;
const MUTATION_CONFLICT: u32 = 6;
const UPSERT_CARDINALITY: u32 = 7;
const GENERATED_COLUMN: u32 = 8;
const QUERY_MEMORY: u32 = 1;
const TRANSACTION_MEMORY: u32 = 2;
const INDEX_KEY: u32 = 3;
const METADATA: u32 = 4;
const ROW_BYTES: u32 = 5;
const VALUE_BYTES: u32 = 6;
const WORK: u32 = 7;
const RECURSION: u32 = 8;
const NATIVE_IO: u32 = 9;
const TEMP_BYTES: u32 = 10;
const TEMP_DESCRIPTORS: u32 = 11;
const INDEX_CELL: u32 = 12;
const ACTIVE_CURSOR: u32 = 1;
const BACKUP: u32 = 2;
const ACTIVE_STATEMENT: u32 = 3;
const LOCK: u32 = 4;
const IO_OPEN: u32 = 1;
const IO_READ: u32 = 2;
const IO_WRITE: u32 = 3;
const IO_SYNC: u32 = 4;
const IO_RENAME: u32 = 5;
const IO_UNLINK: u32 = 6;
const IO_CLOSE: u32 = 7;
struct Info {
    status: i32 = 0, subcode: u32 = 0, phase: u32 = 0, effect: i32 = 0,
    start: i64 = -1, end: i64 = -1, object: u64 = 0, constraint: u64 = 0, row: u64 = 0,
    native_status: i32 = 0, platform_code: u32 = 0, native_cleanup_code: u32 = 0,
    cleanup_status: i32 = 0, rollback_status: i32 = 0, restore_status: i32 = 0, thaw_status: i32 = 0,
    secondary_native_status: i32 = 0, secondary_platform_code: u32 = 0,
    secondary_subcode: u32 = 0, host_code: i32 = 0,
    required: u64 = 0, available: u64 = 0
}
struct Code { status: i32 = 0, subcode: u32 = 0 }
struct CopyResult { status: i32 = 0, bytes: i64 = 0 }
fn message(status: i32, subcode: u32 = 0) -> const u8[:] {
    if status == 0 { return ""; }
    if status == 1001 { return "SQL syntax error"; }
    if status == 1002 {
        return if subcode == DECIMAL_DIVISION { "Use DECIMAL_DIV(a,b,literal_scale) for DECIMAL division" }
            else { "operation is not supported" };
    }
    if status == 1003 { return "name resolution failed"; }
    if status == 1004 { return "value type does not match the declared type"; }
    if status == 1005 { return "value is outside the supported range"; }
    if status == 1006 { return "constraint violation"; }
    if status == 1007 { return "operation is blocked by an active resource"; }
    if status == 1008 { return "database is read-only"; }
    if status == 1009 { return "prepared schema or function registry changed"; }
    if status == 1010 { return "operation was cancelled or its deadline expired"; }
    if status == 1011 { return "operation exceeded an admitted resource or work limit"; }
    if status == 1012 { return "native I/O operation failed"; }
    if status == 1013 { return "database or intermediate data is corrupt"; }
    if status == 1014 { return "database format is not supported by this build"; }
    if status == 1015 { return "connection requires recovery before further SQL"; }
    if status == 1016 { return "API arguments, handle or operation state are invalid"; }
    if status == 1017 { return "durable commit outcome is unknown"; }
    return "invalid engine status";
}
// Reading a bounded diagnostic remains possible after work/cancellation failure.
// This is an ownership-only copy, not a fresh SQL execution budget.
fn copy(source: const u8[:], output: u8[:]) -> CopyResult {
    if source.len > MAX_MESSAGE_BYTES { return CopyResult { status: 1011, bytes: source.len }; }
    if output.len == 0 { return CopyResult { bytes: source.len }; }
    if output.len != source.len { return CopyResult { status: 1016, bytes: source.len }; }
    for i in source.len { output[i] = source[i]; }
    return CopyResult { bytes: source.len };
}
