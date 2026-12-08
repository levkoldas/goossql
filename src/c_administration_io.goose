import .budget_io;
import .polling;
namespace gs_c_administration_io;

// Add owner-generation/deadline polling to the existing accounted native port.
// Constructors and cleanup still use its authoritative accounting receipts.
struct Adapter { native: gs_budget_io::Adapter, polling: gs_polling::Native&, protected_file: u64 = 0 }
fn poll(a: Adapter&) -> i32 { return if a.native.budget.mask_cancellation { 0 } else { gs_polling::poll(a.polling) }; }
fn qualified(a: Adapter&, error: gs_native::Error&) -> bool, i32 { return gs_budget_io::qualified(a.native,error); }
fn directory_qualified(a: Adapter&, directory: u64, error: gs_native::Error&) -> bool, i32 {
    return gs_budget_io::directory_qualified(a.native,directory,error);
}
fn read(a: Adapter&, file: u64, output: u8[:], offset: u64) -> gs_native::TransferResult {
    let status = poll(a); if status != 0 { return gs_native::TransferResult { cancelled: status == gs_work::CANCELLED, status: if status == gs_work::CANCELLED { 0 } else { gs_native::IO } }; }
    return gs_budget_io::read(a.native,file,output,offset);
}
fn write(a: Adapter&, file: u64, input: const u8[:], offset: u64) -> gs_native::TransferResult {
    let status = poll(a); if status != 0 { return gs_native::TransferResult { cancelled: status == gs_work::CANCELLED, status: if status == gs_work::CANCELLED { 0 } else { gs_native::IO } }; }
    return gs_budget_io::write(a.native,file,input,offset);
}
fn open(a: Adapter&, directory: u64, name: const u8[:], writable: bool) -> gs_native::OpenResult { return gs_budget_io::open(a.native,directory,name,writable); }
fn create(a: Adapter&, directory: u64, name: const u8[:]) -> gs_native::OpenResult { return gs_budget_io::create(a.native,directory,name); }
fn temp_create(a: Adapter&, directory: u64, name: u8[:], length: i64&) -> gs_native::OpenResult { return gs_budget_io::temp_create(a.native,directory,name,length); }
fn close(a: Adapter&, file: u64&, error: gs_native::Error&) -> i32 {
    // A failed pager detach retains its borrowed image descriptor. The backup
    // kernel must keep that file and its source/destination ownership ledger.
    if file != 0 && file == a.protected_file { error = gs_native::Error { code: gs_native::BUSY }; return gs_native::BUSY; }
    return gs_budget_io::close(a.native,file,error);
}
fn file_info(a: Adapter&, file: u64, info: gs_native::FileInfo&, error: gs_native::Error&) -> i32 { return gs_budget_io::file_info(a.native,file,info,error); }
fn sync_file(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 { return gs_budget_io::sync_file(a.native,file,error); }
fn sync_directory(a: Adapter&, directory: u64, error: gs_native::Error&) -> i32 { return gs_budget_io::sync_directory(a.native,directory,error); }
fn truncate(a: Adapter&, file: u64, bytes: u64, error: gs_native::Error&) -> i32 { return gs_budget_io::truncate(a.native,file,bytes,error); }
fn lock(a: Adapter&, file: u64, error: gs_native::Error&) -> i32 { return gs_budget_io::lock(a.native,file,error); }
fn random(a: Adapter&, output: u8[:], error: gs_native::Error&) -> i32 { return gs_budget_io::random(a.native,output,error); }
fn unlink(a: Adapter&, directory: u64, name: const u8[:], error: gs_native::Error&) -> i32 { return gs_budget_io::unlink(a.native,directory,name,error); }
fn publish(a: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 { return gs_budget_io::publish(a.native,directory,source,destination,error); }
fn replace(a: Adapter&, directory: u64, source: const u8[:], destination: const u8[:], error: gs_native::Error&) -> i32 { return gs_budget_io::replace(a.native,directory,source,destination,error); }
fn mask_cancellation(a: Adapter&, masked: bool) { gs_budget_io::mask_cancellation(a.native,masked); }
