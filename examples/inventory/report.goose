// This independent Goose process calls its own C host adapter. The adapter
// includes only goossql.h and links the already-built public SDK library.
// No goossql source module or generated SDK controller header is imported.
extern fn inventory_public_report() -> i32 = "inventory_public_report";
fn main() { assert(inventory_public_report() == 0); }
