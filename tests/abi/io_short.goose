import os;
import goossql from "../../src";
import goossql.budget_io;

fn main() {
    let arguments = args(); assert(arguments.len == 2);
    var error = gs_native::Error {};
    assert(gs_native::init(error) == 0);
    var directory = gs_native::open_directory(arguments[1]); assert(directory.status == 0);
    let name = "staging";
    var file = gs_native::create_exclusive(directory.handle,name); assert(file.status == 0);
    let content = "prefixSUFFIX";
    var broker = gs_memory::Broker {}; var tracker = gs_native_budget::Tracker {};
    var budget = gs_native::IOBudget { calls_left: 2 };
    var io = gs_budget_io::Adapter { broker: broker, tracker: tracker, budget: budget };
    let written = io.write_journal(file.handle,content,4096);
    // This fixture runs only on Linux with ENOSPC injected by the syscall observer.
    assert(written.status == gs_native::IO && written.error.code == gs_native::IO && written.error.platform_code == 28);
    assert(written.bytes == 6 && budget.calls_left == 0);
    assert(budget.native_write_bytes == 6 && budget.journal_bytes_written == 6);
    var recovered: u8[12] = [255;12];
    let read = gs_native::read_all(file.handle,recovered,4096);
    assert(read.status == 0 && read.bytes == 6 && recovered[..6] == "prefix");
    for byte in recovered[6..] { assert(byte == 255); }
    var identity = gs_native::FileInfo {}; assert(gs_native::file_identity(file.handle,identity,error) == 0);
    assert(identity.size == 4102);
    assert(gs_native::close(file.handle,error) == 0);
    assert(gs_native::unlink(directory.handle,name,error) == 0);
    assert(gs_native::close(directory.handle,error) == 0 && gs_native::shutdown(error) == 0);
    print("positioned journal write retained the exact prefix and ENOSPC");
}
