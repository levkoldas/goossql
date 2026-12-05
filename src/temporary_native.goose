import .native_budget;
namespace gs_temporary_native;

// Flat extern carriers only; all constructors pass through the one attached
// native registry tracker. No independently admitted native registry exists.
extern fn mkdir_raw(parent: u64, name: const u8&, length: u64, out: u64&, error: gs_native::Error&) -> i32 = "goose_sql_native_create_private_directory";
extern fn open_raw(parent: u64, name: const u8&, length: u64, out: u64&, error: gs_native::Error&) -> i32 = "goose_sql_native_open_child_directory";
extern fn remove_raw(parent: u64, name: const u8&, length: u64, error: gs_native::Error&) -> i32 = "goose_sql_native_remove_directory";
extern fn next_raw(directory: u64, cursor: u64&, name: u8&, capacity: u64, length: u64&, kind: u32&, error: gs_native::Error&) -> i32 = "goose_sql_native_directory_next";
extern fn process_identity(pid: u64&, birth_high: u64&, birth_low: u64&, error: gs_native::Error&) -> i32 = "goose_sql_native_process_identity";
fn open(b: gs_memory::Broker&, t: gs_native_budget::Tracker&, parent: u64, name: const u8[:], create: bool, out: u64&) -> gs_native_budget::Result {
    out = 0;
    if name.len == 0 { return gs_native_budget::Result { status: gs_native::INVALID }; }
    let admission = gs_native_budget::begin(b,t,1,0);
    if admission.status != 0 { return admission; }
    var error = gs_native::Error {};
    let status = if create { mkdir_raw(parent,name[0],name.len as u64,out,error) }
        else { open_raw(parent,name[0],name.len as u64,out,error) };
    return gs_native_budget::finish(b,t,status,error);
}
fn remove(parent: u64, name: const u8[:], error: gs_native::Error&) -> i32 {
    if name.len == 0 { return gs_native::INVALID; }
    return remove_raw(parent,name[0],name.len as u64,error);
}
fn next(directory: u64, cursor: u64&, name: u8[:], length: u64&, kind: u32&, error: gs_native::Error&) -> i32 {
    if name.len < 1024 { return gs_native::RANGE; }
    return next_raw(directory,cursor,name[0],name.len as u64,length,kind,error);
}
