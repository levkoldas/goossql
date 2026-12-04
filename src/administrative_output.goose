import .catalog;
import .host;
import .unicode;
namespace gs_administrative_output;

// RFC 8259 §§7–8: https://www.rfc-editor.org/rfc/rfc8259#section-7
// Strict UTF-8 uses the existing RFC 3629 decoder in unicode.goose. Counting
// and copying run the identical serializer, O(output bytes), O(1) scratch.
// No allocator, native callback, locale, NUL terminator, or retained output.
// raw accepts trusted ASCII syntax only; all metadata strings use string.
struct Writer {
    output: u8[:], required: i64 = 0, status: i32 = 0, copying: bool = false
}
struct Result { status: i32 = 0, required: i64 = 0, written: i64 = 0 }
fn byte<C,Poll>(writer: Writer&, value: u8, meter: gs_work::Meter&, context: C&) {
    if writer.status != 0 { return; }
    if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
    if writer.required == 9223372036854775807 { writer.status = gs_catalog::LIMIT; return; }
    if writer.copying {
        if writer.required >= writer.output.len { writer.status = gs_catalog::LIMIT; return; }
        writer.output[writer.required] = value;
    }
    writer.required += 1;
}
fn raw<C,Poll>(writer: Writer&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) {
    for value in bytes {
        if writer.status != 0 { return; }
        byte(writer,value,meter,context,Poll);
    }
}
fn unsigned<C,Poll>(writer: Writer&, value: u64, meter: gs_work::Meter&, context: C&) {
    if writer.status != 0 { return; }
    var digits: u8[20] = [0;20]; var end: i64 = 20; var remaining = value;
    loop {
        if !gs_work::spend(meter,context,1,Poll) { writer.status = meter.status; return; }
        end -= 1; digits[end] = ('0' as u64 + remaining % 10) as u8; remaining /= 10;
        if remaining == 0 { break; }
    }
    raw(writer,digits[end..],meter,context,Poll);
}
fn signed<C,Poll>(writer: Writer&, value: i64, meter: gs_work::Meter&, context: C&) {
    if value < 0 {
        byte(writer,'-',meter,context,Poll);
        unsigned(writer,(-(value + 1)) as u64 + 1,meter,context,Poll);
    } else { unsigned(writer,value as u64,meter,context,Poll); }
}
fn boolean<C,Poll>(writer: Writer&, value: bool, meter: gs_work::Meter&, context: C&) {
    raw(writer,if value { "true" } else { "false" },meter,context,Poll);
}
fn string<C,Poll>(writer: Writer&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) {
    if writer.status != 0 { return; }
    let valid = goossql::utf8_validate_metered(bytes,meter,context,Poll);
    if valid.status != 0 { writer.status = valid.status; return; }
    byte(writer,'"',meter,context,Poll); let hex = "0123456789abcdef";
    for value in bytes {
        if writer.status != 0 { return; }
        if value == '"' || value == '\\' { byte(writer,'\\',meter,context,Poll); byte(writer,value,meter,context,Poll); }
        else if value < 32 {
            raw(writer,"\\u00",meter,context,Poll);
            byte(writer,hex[value / 16],meter,context,Poll); byte(writer,hex[value % 16],meter,context,Poll);
        } else { byte(writer,value,meter,context,Poll); }
    }
    byte(writer,'"',meter,context,Poll);
}
fn finish(writer: const Writer&) -> Result {
    return Result { status: writer.status, required: writer.required,
        written: if writer.copying && writer.status == 0 { writer.required } else { 0 } };
}
// A copy caller must keep this admitted output lease alive for the entire call.
// The serializers use no dynamic scratch and never charge a second allocation.
fn admitted(broker: const gs_memory::Broker&, lease: gs_host::Lease, output: u8[:]) -> bool {
    return gs_host::lease_valid(broker,lease,output.len as u64);
}
