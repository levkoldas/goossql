import .btree;
import .schema_expression;
import .error;
namespace gs_catalog;

const OK: i32 = 0;
const NOT_FOUND: i32 = 1;
const NAME: i32 = 1003;
const CONSTRAINT: i32 = 1006;
const LIMIT: i32 = 1011;
const CORRUPT: i32 = 1013;
const FORMAT_UNSUPPORTED: i32 = 1014;
const MISUSE: i32 = 1016;
const REVISION: u16 = 1;
const TABLE: u16 = 1;
const INDEX: u16 = 2;
const CONSTRAINT_OBJECT: u16 = 3;
const VIEW: u16 = 4;
const TRIGGER: u16 = 5;
const STATISTICS: u16 = 6;
const READ: u32 = 1;
const WRITE: u32 = 2;
const STRUCTURAL: u32 = 4;
const VALIDATE_ROWS: u32 = 1;
const BUILD_INDEX: u32 = 2;
const REWRITE_ROWS: u32 = 4;
const VERIFY_BINDINGS: u32 = 8;
const VERIFY_RENAME: u32 = 16;
const RETIRE_STORAGE: u32 = 32;
const MAX_OBJECTS = 4096;
const MAX_RECORD_BYTES = 33554432;
const MAX_ID: u64 = 18446744073709551615;
const MAX_ROW_ID: u64 = 9223372036854775807;
struct Span { offset: i64 = 0, length: i64 = 0 }
struct Field { tag: u16 = 0, offset: i64 = 0, length: i64 = 0 }
struct Record { status: i32 = 0, kind: u16 = TABLE, id: u64 = 16, fields: Field[16] = [Field {};16], count: i64 = 0 }
struct Result { status: i32 = 0, id: u64 = 0, bytes: i64 = 0 }
struct Validation { status: i32 = 0, subcode: u32 = 0, object: u64 = 0 }
struct Name { bytes: const u8[:], quoted: bool = false }
struct Column {
    status: i32 = 0, id: u64 = 0, dropped: bool = false, descriptor: gs_value::Type = gs_value::Type {},
    name: Span = Span {}, default_value: Span = Span {}, generated: u8 = 0, expression: Span = Span {}
}
struct Entry { id: u64 = 0, kind: u16 = TABLE, offset: i64 = 0, length: i64 = 0 }
// Caller owns flat bounded storage. No root nesting or self-borrowing metadata.
struct Cache { entries: Entry[:], bytes: u8[:], count: i64 = 0, used: i64 = 0, generation: u64 = 0, valid: bool = false }
// Borrowed immutable, structurally/type-validated records for binding and
// prospective-schema checks. Preserve their backing and epoch while borrowed.
// Construct from a successfully reloaded cache or validated DDL candidates;
// a View does not bypass Session.ready or make an invalid Cache SQL-visible.
struct View { entries: const Entry[:], bytes: const u8[:] }
struct Session { db: i64 = -1, schema_epoch: u64 = 0, generation: u64 = 0, next_object: u64 = 16, initialized: bool = false, visibility_dirty: bool = false }
struct List { status: i32 = 0, count: i64 = 0, offset: i64 = 4 }
fn column_id(id: u64) -> bool { return id > 0 && id != MAX_ID; }
fn field(r: const Record&, tag: u16) -> Span {
    for i in r.count { if r.fields[i].tag == tag { return Span { r.fields[i].offset,r.fields[i].length }; } }
    return Span { offset: -1 };
}
fn data(bytes: const u8[:], r: const Record&, tag: u16) -> const u8[:] {
    let f = field(r,tag); return if f.offset < 0 { bytes[..0] } else { bytes[f.offset..f.offset + f.length] };
}
fn allowed(kind: u16, tag: u16) -> bool {
    if tag >= 1 && tag <= 5 { return true; }
    if kind == TABLE { return tag >= 100 && tag <= 105; }
    if kind == INDEX { return tag >= 110 && tag <= 116; }
    if kind == CONSTRAINT_OBJECT { return tag >= 120 && tag <= 123; }
    if kind == VIEW { return tag >= 130 && tag <= 132; }
    if kind == TRIGGER { return tag >= 140 && tag <= 144; }
    return kind == STATISTICS && tag >= 150 && tag <= 153;
}
fn required(kind: u16, tag: u16) -> bool { return allowed(kind,tag) && tag != 115 && tag != 142; }
fn valid_text(bytes: const u8[:], nonempty: bool) -> bool {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return valid_text_metered(bytes,nonempty,meter,context,gs_work::uninterrupted);
}
fn valid_text_metered<C,Poll>(bytes: const u8[:], nonempty: bool, meter: gs_work::Meter&, context: C&) -> bool {
    if (nonempty && bytes.len == 0) || goossql::utf8_validate_metered(bytes,meter,context,Poll).status != 0 { return false; }
    for byte in bytes {
        if !gs_work::spend(meter,context,1,Poll) { return false; }
        if byte == 0 { return false; }
    } return true;
}
fn normalize_name(name: Name, output: u8[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return normalize_name_metered(name,output,meter,context,gs_work::uninterrupted);
}
fn normalize_name_metered<C,Poll>(name: Name, output: u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    if name.bytes.len == 0 || name.bytes.len > 1024 || !valid_text_metered(name.bytes,true,meter,context,Poll) { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: NAME } }; }
    if output.len < name.bytes.len { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: LIMIT, bytes: name.bytes.len } }; }
    for i in name.bytes.len { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        var c = name.bytes[i];
        if !name.quoted {
            let letter = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
            if !letter && (i == 0 || c < '0' || c > '9') { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: NAME } }; }
            if c >= 'A' && c <= 'Z' { c += 32; }
        }
        output[i] = c;
    }
    return if meter.status != 0 { Result { status: meter.status } } else { Result { bytes: name.bytes.len } };
}
fn equal(a: const u8[:], b: const u8[:]) -> bool { return a.len == b.len && gs_bytes::matches(a,0,b); }
fn equal_metered<C,Poll>(a: const u8[:], b: const u8[:], meter: gs_work::Meter&, context: C&) -> bool {
    return a.len == b.len && gs_bytes::matches_metered(a,0,b,meter,context,Poll);
}
fn list(bytes: const u8[:], maximum: i64) -> List {
    if bytes.len < 4 { return List { status: CORRUPT }; }
    let count: i64 = gs_page::read_u32(bytes,0);
    if count > maximum || count > (bytes.len - 4) / 4 { return List { status: CORRUPT }; }
    return List { count: count };
}
fn next(bytes: const u8[:], cursor: List&) -> Span {
    if cursor.status != 0 || !gs_page::contains(bytes,cursor.offset,4) { cursor.status = CORRUPT; return Span {}; }
    let length: i64 = gs_page::read_u32(bytes,cursor.offset); cursor.offset += 4;
    if !gs_page::contains(bytes,cursor.offset,length) { cursor.status = CORRUPT; return Span {}; }
    let result = Span { cursor.offset,length }; cursor.offset += length; return result;
}
fn id_list(bytes: const u8[:], maximum: i64, objects: bool) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return id_list_metered(bytes,maximum,objects,meter,context,gs_work::uninterrupted);
}
fn id_list_metered<C,Poll>(bytes: const u8[:], maximum: i64, objects: bool, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if bytes.len < 4 { return CORRUPT; } let count: i64 = gs_page::read_u32(bytes,0);
    if count > maximum || bytes.len != 4 + 8 * count { return CORRUPT; }
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let id = gs_page::read_u64(bytes,4 + 8 * i);
        if !(if objects { gs_page::valid_object_id(id) } else { column_id(id) }) { return CORRUPT; }
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if id == gs_page::read_u64(bytes,4 + 8 * j) { return CORRUPT; }
        }
    } return 0;
}
fn expression(bytes: const u8[:], expected: gs_value::Type, check_type: bool) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return expression_metered(bytes,expected,check_type,meter,context,gs_work::uninterrupted);
}
fn expression_metered<C,Poll>(bytes: const u8[:], expected: gs_value::Type, check_type: bool,
        meter: gs_work::Meter&, context: C&) -> i32 {
    var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096];
    var edges: u32[4096] = [0;4096];
    let decoded = gs_schema_expression::decode_metered(bytes,nodes,edges,meter,context,Poll);
    if decoded.status != 0 { return decoded.status; }
    return if !check_type || gs_schema_expression::same(nodes[decoded.nodes - 1].descriptor,expected) { 0 } else { CORRUPT };
}
fn decode_column(bytes: const u8[:]) -> Column {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_column_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn decode_column_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> Column {
    if !gs_work::spend(meter,context,1,Poll) { return Column { status: meter.status }; }
    if bytes.len < 36 { return Column { status: CORRUPT }; }
    let id = gs_page::read_u64(bytes,0); let flags = gs_page::read_u32(bytes,8);
    if !column_id(id) { return Column { status: CORRUPT }; }
    if flags > 1 { return Column { status: FORMAT_UNSUPPORTED }; }
    let descriptor, status = gs_value::decode_type(bytes[12..20]); if status != 0 { return Column { status: status }; }
    let name_length: i64 = gs_page::read_u32(bytes,20);
    if name_length < 1 || name_length > 1024 || !gs_page::contains(bytes,24,name_length + 4) ||
       !valid_text_metered(bytes[24..24 + name_length],true,meter,context,Poll) {
        return Column { status: if meter.status != 0 { meter.status } else { CORRUPT } };
    }
    var offset = 24 + name_length; let default_length: i64 = gs_page::read_u32(bytes,offset); offset += 4;
    if !gs_page::contains(bytes,offset,default_length + 8) { return Column { status: CORRUPT }; }
    let default_value = Span { offset,default_length }; offset += default_length;
    let generated = bytes[offset];
    if generated > 2 || !gs_format::zero(bytes[offset + 1..offset + 4]) { return Column { status: FORMAT_UNSUPPORTED }; }
    let generated_length: i64 = gs_page::read_u32(bytes,offset + 4); offset += 8;
    if bytes.len != offset + generated_length || (generated == 0 && generated_length != 0) ||
        (generated != 0 && (default_length != 0 || generated_length == 0)) { return Column { status: CORRUPT }; }
    if default_length != 0 {
        let value = gs_schema_expression::decode_default_metered(bytes[default_value.offset..default_value.offset + default_length],meter,context,Poll);
        if value.status != 0 { return Column { status: value.status }; }
        if !gs_schema_expression::same(descriptor,value.value.descriptor) { return Column { status: CORRUPT }; }
    }
    if generated != 0 {
        let checked = expression_metered(bytes[offset..],descriptor,true,meter,context,Poll); if checked != 0 { return Column { status: checked }; }
    }
    return Column { id: id, dropped: flags == 1, descriptor: descriptor, name: Span { 24,name_length },
        default_value: default_value, generated: generated, expression: Span { offset,generated_length } };
}
fn columns(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return columns_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn columns_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var cursor = list(bytes,1024); if cursor.status != 0 { return cursor.status; }
    var ids: u64[1024] = [0;1024]; var names: Span[1024] = [Span {};1024]; var live: bool[1024] = [false;1024];
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = bytes[span.offset..span.offset + span.length]; let c = decode_column_metered(item,meter,context,Poll); if c.status != 0 { return c.status; }
        ids[i] = c.id; names[i] = Span { span.offset + c.name.offset,c.name.length }; live[i] = !c.dropped;
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let duplicate = ids[j] == c.id || (live[i] && live[j] && equal_metered(bytes[names[i].offset..names[i].offset + names[i].length],bytes[names[j].offset..names[j].offset + names[j].length],meter,context,Poll));
            if meter.status != 0 { return meter.status; }
            if duplicate { return CORRUPT; }
        }
    }
    return if cursor.offset == bytes.len { 0 } else { CORRUPT };
}
fn find_column(bytes: const u8[:], id: u64) -> Column {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return find_column_metered(bytes,id,meter,context,gs_work::uninterrupted);
}
fn find_column_metered<C,Poll>(bytes: const u8[:], id: u64, meter: gs_work::Meter&, context: C&) -> Column {
    if !gs_work::spend(meter,context,1,Poll) { return Column { status: meter.status }; }
    var cursor = list(bytes,1024); if cursor.status != 0 { return Column { status: cursor.status }; }
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return Column { status: meter.status }; }
        let span = next(bytes,cursor); if cursor.status != 0 { return Column { status: cursor.status }; }
        let c = decode_column_metered(bytes[span.offset..span.offset + span.length],meter,context,Poll); if c.status != 0 { return c; }
        if c.id == id { return c; }
    } return Column { status: NOT_FOUND };
}
fn layouts(bytes: const u8[:], column_bytes: const u8[:], current: u32) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return layouts_metered(bytes,column_bytes,current,meter,context,gs_work::uninterrupted);
}
fn layouts_metered<C,Poll>(bytes: const u8[:], column_bytes: const u8[:], current: u32,
        meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var cursor = list(bytes,4096); if cursor.status != 0 { return cursor.status; }
    var versions: u32[4096] = [0;4096]; var found = false;
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = bytes[span.offset..span.offset + span.length];
        if item.len < 8 { return CORRUPT; }
        let version = gs_page::read_u32(item,0); let count: i64 = gs_page::read_u16(item,4);
        if version == 0 || count > 1024 || item.len != 8 + 8 * count { return CORRUPT; }
        if gs_page::read_u16(item,6) != 0 { return FORMAT_UNSUPPORTED; }
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if versions[j] == version { return CORRUPT; }
        } versions[i] = version;
        if version == current { found = true; }
        for j in count {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let id = gs_page::read_u64(item,8 + 8 * j); let c = find_column_metered(column_bytes,id,meter,context,Poll);
            if c.status != 0 || c.generated == 2 || (version == current && c.dropped) {
                return if meter.status != 0 { meter.status } else { CORRUPT };
            }
            for k in j {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                if id == gs_page::read_u64(item,8 + 8 * k) { return CORRUPT; }
            }
        }
        if version == current {
            var cols = list(column_bytes,1024);
            for j in cols.count {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                let cs = next(column_bytes,cols); let c = decode_column_metered(column_bytes[cs.offset..cs.offset + cs.length],meter,context,Poll);
                if c.status != 0 { return c.status; }
                if c.dropped || c.generated == 2 { continue; }
                var present = false;
                for k in count {
                    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                    if c.id == gs_page::read_u64(item,8 + 8 * k) { present = true; }
                }
                if !present { return CORRUPT; }
            }
        }
    }
    return if found && cursor.offset == bytes.len { 0 } else { CORRUPT };
}
fn dependencies(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return dependencies_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn dependencies_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var cursor = list(bytes,MAX_OBJECTS); if cursor.status != 0 { return cursor.status; }
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        if span.length != 24 { return CORRUPT; } let item = bytes[span.offset..span.offset + 24];
        let target = gs_page::read_u64(item,0); let column = gs_page::read_u64(item,8); let access = gs_page::read_u32(item,16);
        if !gs_page::valid_object_id(target) || (column != MAX_ID && !column_id(column)) || access == 0 { return CORRUPT; }
        if access > 7 || gs_page::read_u32(item,20) != 0 { return FORMAT_UNSUPPORTED; }
    } return if cursor.offset == bytes.len { 0 } else { CORRUPT };
}
// Manifest list items: path_count:u16,reserved:u16,path_count child ordinals:u32,
// object:u64,column:u64,expected_type:8. Paths are nonempty and unique.
fn manifest(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return manifest_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn manifest_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var cursor = list(bytes,4096); if cursor.status != 0 { return cursor.status; }
    var paths: Span[4096] = [Span {};4096];
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = bytes[span.offset..span.offset + span.length]; if item.len < 28 { return CORRUPT; }
        let count: i64 = gs_page::read_u16(item,0);
        if count < 1 || count > 256 || item.len != 28 + 4 * count { return CORRUPT; }
        if gs_page::read_u16(item,2) != 0 { return FORMAT_UNSUPPORTED; }
        let base = 4 + 4 * count;
        if !gs_page::valid_object_id(gs_page::read_u64(item,base)) || (gs_page::read_u64(item,base + 8) != MAX_ID && !column_id(gs_page::read_u64(item,base + 8))) { return CORRUPT; }
        let descriptor, status = gs_value::decode_type(item[base + 16..]); if status != 0 { return status; }
        paths[i] = Span { span.offset + 4,4 * count };
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let duplicate = equal_metered(bytes[paths[j].offset..paths[j].offset + paths[j].length],item[4..base],meter,context,Poll);
            if meter.status != 0 { return meter.status; }
            if duplicate { return CORRUPT; }
        }
    } return if cursor.offset == bytes.len { 0 } else { CORRUPT };
}
fn index_terms(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return index_terms_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn index_terms_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var cursor = list(bytes,32); if cursor.status != 0 || cursor.count == 0 { return CORRUPT; }
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = bytes[span.offset..span.offset + span.length]; if item.len < 16 { return CORRUPT; }
        if item[0] > 1 || item[1] > 1 || item[2] != item[1] || item[3] != 0 { return FORMAT_UNSUPPORTED; }
        let descriptor, status = gs_value::decode_type(item[4..12]); if status != 0 { return status; }
        if gs_page::read_u32(item,12) as i64 != item.len - 16 { return CORRUPT; }
        if item[0] == 0 { if item.len != 24 || !column_id(gs_page::read_u64(item,16)) { return CORRUPT; } }
        else { let checked = expression_metered(item[16..],descriptor,true,meter,context,Poll); if checked != 0 { return checked; } }
    } return if cursor.offset == bytes.len { 0 } else { CORRUPT };
}
fn constraint_definition(kind: u16, bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return constraint_definition_metered(kind,bytes,meter,context,gs_work::uninterrupted);
}
fn constraint_definition_metered<C,Poll>(kind: u16, bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if kind < 1 || kind > 5 { return FORMAT_UNSUPPORTED; }
    if kind == 1 { return if bytes.len == 0 { 0 } else { CORRUPT }; }
    if kind == 2 || kind == 3 { return if bytes.len == 8 && gs_page::valid_object_id(gs_page::read_u64(bytes,0)) { 0 } else { CORRUPT }; }
    if kind == 4 { return expression_metered(bytes,gs_value::Type { tag: gs_value::BOOLEAN },true,meter,context,Poll); }
    if bytes.len < 32 { return CORRUPT; }
    for i in 3 { if !gs_page::valid_object_id(gs_page::read_u64(bytes,8 * i)) { return CORRUPT; } }
    let count: i64 = gs_page::read_u32(bytes,24);
    if count < 1 || count > 1024 || bytes.len != 32 + 8 * count { return CORRUPT; }
    let checked = id_list_metered(bytes[24..28 + 8 * count],1024,false,meter,context,Poll); if checked != 0 { return checked; }
    let offset = 28 + 8 * count;
    if bytes[offset] > 3 || bytes[offset + 1] > 3 || bytes[offset + 2] > 1 || bytes[offset + 3] != 0 { return FORMAT_UNSUPPORTED; }
    return 0;
}
// Exact sample group counts: each non-singleton consumes at least two rows.
// Subtraction avoids overflow even for callers supplying full-width counters.
fn statistics_cardinality(sampled: u64, distinct: u64, singletons: u64) -> bool {
    if distinct > sampled || singletons > distinct { return false; }
    if distinct == singletons { return sampled == distinct; }
    return distinct - singletons <= sampled - distinct;
}

fn statistics_column(bytes: const u8[:], sampled: u64) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return statistics_column_metered(bytes,sampled,meter,context,gs_work::uninterrupted);
}
fn statistics_column_metered<C,Poll>(bytes: const u8[:], sampled: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if bytes.len < 56 || !column_id(gs_page::read_u64(bytes,0)) { return CORRUPT; }
    let descriptor, status = gs_value::decode_type(bytes[8..16]); if status != 0 { return status; }
    let nulls = gs_page::read_u64(bytes,16); let distinct = gs_page::read_u64(bytes,24); let singletons = gs_page::read_u64(bytes,32);
    if nulls > sampled || !statistics_cardinality(sampled - nulls,distinct,singletons) { return CORRUPT; }
    var offset: i64 = 40; var minimum = gs_value::Value {}; var maximum = gs_value::Value {};
    for i in 4 {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if !gs_page::contains(bytes,offset,4) { return CORRUPT; }
        let length: i64 = gs_page::read_u32(bytes,offset); offset += 4;
        if !gs_page::contains(bytes,offset,length) { return CORRUPT; } let payload = bytes[offset..offset + length]; offset += length;
        if i < 2 {
            if length == 0 { continue; }
            let v = gs_schema_expression::decode_default_metered(payload,meter,context,Poll); if v.status != 0 { return v.status; }
            if v.value.is_null || !gs_schema_expression::same(v.value.descriptor,descriptor) { return CORRUPT; }
            if i == 0 { minimum = v.value; } else { maximum = v.value; }
        } else {
            var items = list(payload,256); if items.status != 0 { return items.status; }
            if items.count as u64 > distinct { return CORRUPT; }
            var previous = gs_value::Value {}; var frequency_sum: u64 = 0;
            var mcv: Span[256] = [Span {};256];
            for j in items.count {
                if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                let span = next(payload,items); if items.status != 0 { return items.status; }
                let item = payload[span.offset..span.offset + span.length];
                let scalar_length = item.len - (if i == 2 { 8 } else { 0 }); if scalar_length < 24 { return CORRUPT; }
                let v = gs_schema_expression::decode_default_metered(item[..scalar_length],meter,context,Poll); if v.status != 0 { return v.status; }
                if v.value.is_null || !gs_schema_expression::same(v.value.descriptor,descriptor) { return CORRUPT; }
                if i == 2 {
                    let frequency = gs_page::read_u64(item,scalar_length);
                    if frequency == 0 || frequency > sampled - nulls - frequency_sum { return CORRUPT; } frequency_sum += frequency;
                    mcv[j] = Span { span.offset,scalar_length };
                    for k in j {
                        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
                        let old = gs_schema_expression::decode_default_metered(payload[mcv[k].offset..mcv[k].offset + mcv[k].length],meter,context,Poll);
                        if old.status != 0 { return old.status; }
                        let comparison = gs_equivalence::compare_metered(old.value,v.value,meter,context,Poll);
                        if meter.status != 0 { return meter.status; }
                        if comparison.status != 0 || comparison.order == 0 { return CORRUPT; }
                    }
                } else if j > 0 {
                    let comparison = gs_equivalence::compare_metered(previous,v.value,meter,context,Poll);
                    if meter.status != 0 { return meter.status; }
                    if comparison.status != 0 || comparison.order >= 0 { return CORRUPT; }
                }
                previous = v.value;
            }
            if items.offset != payload.len { return CORRUPT; }
        }
    }
    if distinct == 0 && (!minimum.is_null || !maximum.is_null) { return CORRUPT; }
    if !minimum.is_null && !maximum.is_null {
        let comparison = gs_equivalence::compare_metered(minimum,maximum,meter,context,Poll);
        if meter.status != 0 { return meter.status; }
        if comparison.status != 0 || comparison.order > 0 { return CORRUPT; }
    }
    return if offset == bytes.len { 0 } else { CORRUPT };
}
// Current fixed-layout analysis metadata: one bounded, sorted prefix pass.
// The existing catalog/row codecs supply all bounds and endian primitives.
// Validation costs O(prefix records), O(1) auxiliary space; no allocation.
fn statistics_metadata_metered<C,Poll>(bytes: const u8[:], total: u64, sampled: u64,
    meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    if bytes.len < 64 || !equal(bytes[..8],"GSSTAT02") { return CORRUPT; }
    if gs_page::read_u32(bytes,8) != 1 { return FORMAT_UNSUPPORTED; }
    if gs_page::read_u32(bytes,12) != 0 || gs_page::read_u32(bytes,60) != 0 { return CORRUPT; }
    let capacity = gs_page::read_u64(bytes,16); let count: i64 = gs_page::read_u32(bytes,56);
    if capacity == 0 || sampled != min(total,capacity) || count > 32768 || bytes.len != 64 + count * 72 ||
       (total == 0 && gs_page::read_u64(bytes,32) != 0) { return CORRUPT; }
    var previous: u64 = 0; var previous_terms: u32 = 0;
    for i in count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let offset = 64 + i * 72; let index = gs_page::read_u64(bytes,offset);
        let terms = gs_page::read_u32(bytes,offset + 8); let exact = gs_page::read_u32(bytes,offset + 12);
        let population = gs_page::read_u64(bytes,offset + 16); let sample = gs_page::read_u64(bytes,offset + 24);
        let distinct = gs_page::read_u64(bytes,offset + 32); let nulls = gs_page::read_u64(bytes,offset + 40);
        let singletons = gs_page::read_u64(bytes,offset + 48);
        if !gs_page::valid_object_id(index) || terms == 0 || terms > 32 || exact > 1 || (exact == 1) != (sample == population) ||
           population > MAX_ROW_ID || sample > population || nulls > sample || !statistics_cardinality(sample,distinct,singletons) ||
           (population == 0 && gs_page::read_u64(bytes,offset + 64) != 0) ||
           index < previous || (index == previous && terms != previous_terms + 1) || (index != previous && terms != 1) { return CORRUPT; }
        if index == previous {
            let before = offset - 72;
            if population != gs_page::read_u64(bytes,before + 16) || sample != gs_page::read_u64(bytes,before + 24) ||
               gs_page::read_u64(bytes,offset + 56) != gs_page::read_u64(bytes,before + 56) ||
               gs_page::read_u64(bytes,offset + 64) != gs_page::read_u64(bytes,before + 64) ||
               distinct < gs_page::read_u64(bytes,before + 32) || nulls < gs_page::read_u64(bytes,before + 40) { return CORRUPT; }
        }
        previous = index; previous_terms = terms;
    }
    return 0;
}

fn statistics_payload(bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return statistics_payload_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn statistics_payload_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let directory = gs_value::validate_directory_metered(bytes,meter,context,Poll);
    if directory.status != 0 || directory.fields != 4 { return if meter.status != 0 { meter.status } else { CORRUPT }; }
    let total = gs_value::decode_field_metered(bytes,directory,0,gs_value::Type {},meter,context,Poll);
    let sampled = gs_value::decode_field_metered(bytes,directory,1,gs_value::Type {},meter,context,Poll);
    let columns_value = gs_value::decode_field_metered(bytes,directory,2,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
    let metadata = gs_value::decode_field_metered(bytes,directory,3,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
    if total.status != 0 || sampled.status != 0 || columns_value.status != 0 || metadata.status != 0 || total.value.is_null || sampled.value.is_null ||
        columns_value.value.is_null || metadata.value.is_null || total.value.integer < 0 || sampled.value.integer < 0 || sampled.value.integer > total.value.integer {
        return if meter.status != 0 { meter.status } else { CORRUPT };
    }
    let checked_metadata = statistics_metadata_metered(metadata.value.bytes,total.value.integer as u64,sampled.value.integer as u64,meter,context,Poll);
    if checked_metadata != 0 { return checked_metadata; }
    let column_bytes = columns_value.value.bytes; var cursor = list(column_bytes,1024); if cursor.status != 0 { return cursor.status; }
    var ids: u64[1024] = [0;1024];
    for i in cursor.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(column_bytes,cursor); if cursor.status != 0 { return cursor.status; }
        let item = column_bytes[span.offset..span.offset + span.length];
        let checked = statistics_column_metered(item,sampled.value.integer as u64,meter,context,Poll); if checked != 0 { return checked; }
        ids[i] = gs_page::read_u64(item,0);
        for j in i {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            if ids[j] == ids[i] { return CORRUPT; }
        }
    }
    return if cursor.offset == column_bytes.len { 0 } else { CORRUPT };
}
fn validate_field(bytes: const u8[:], r: const Record&, tag: u16) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_field_metered(bytes,r,tag,meter,context,gs_work::uninterrupted);
}
fn validate_field_metered<C,Poll>(bytes: const u8[:], r: const Record&, tag: u16, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let value = data(bytes,r,tag);
    if tag == 1 {
        let valid = value.len <= 1024 && valid_text_metered(value,true,meter,context,Poll);
        return if meter.status != 0 { meter.status } else if valid { 0 } else { CORRUPT };
    }
    if tag == 2 { return if value.len == 8 && gs_page::read_u64(value,0) == r.id - 15 { 0 } else { CORRUPT }; }
    if tag == 3 { return if value.len != 4 { CORRUPT } else if gs_page::read_u32(value,0) != 1 { FORMAT_UNSUPPORTED } else { 0 }; }
    if tag == 4 || tag == 132 || tag == 143 {
        let valid = value.len <= 1048576 && valid_text_metered(value,true,meter,context,Poll);
        return if meter.status != 0 { meter.status } else if valid { 0 } else { CORRUPT };
    }
    if tag == 5 { return dependencies_metered(value,meter,context,Poll); }
    if tag == 100 || tag == 111 { return if value.len == 8 && gs_page::read_u64(value,0) >= 3 && gs_page::read_u64(value,0) != MAX_ID { 0 } else { CORRUPT }; }
    if tag == 101 { return if value.len == 8 && gs_page::read_u64(value,0) >= 1 && gs_page::read_u64(value,0) <= MAX_ROW_ID + 1 { 0 } else { CORRUPT }; }
    if tag == 102 { return if value.len == 4 && gs_page::read_u32(value,0) != 0 { 0 } else { CORRUPT }; }
    if tag == 103 { return columns_metered(value,meter,context,Poll); }
    if tag == 130 {
        let checked = columns_metered(value,meter,context,Poll); if checked != 0 { return checked; } var cursor = list(value,1024);
        if cursor.count == 0 { return CORRUPT; }
        for i in cursor.count {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let span = next(value,cursor); let c = decode_column_metered(value[span.offset..span.offset + span.length],meter,context,Poll);
            if c.status != 0 { return c.status; }
            if c.dropped || c.generated != 0 || c.default_value.length != 0 { return CORRUPT; }
        } return 0;
    }
    if tag == 104 {
        let current = data(bytes,r,102); if current.len != 4 { return CORRUPT; }
        return layouts_metered(value,data(bytes,r,103),gs_page::read_u32(current,0),meter,context,Poll);
    }
    if tag == 105 { return id_list_metered(value,4096,true,meter,context,Poll); }
    if tag == 110 || tag == 121 || tag == 140 || tag == 150 { return if value.len == 8 && gs_page::valid_object_id(gs_page::read_u64(value,0)) { 0 } else { CORRUPT }; }
    if tag == 112 { return index_terms_metered(value,meter,context,Poll); }
    if tag == 113 { return if value.len != 4 { CORRUPT } else if gs_page::read_u32(value,0) > 1 { FORMAT_UNSUPPORTED } else { 0 }; }
    if tag == 114 { return if value.len == 8 && (gs_page::read_u64(value,0) == MAX_ID || gs_page::valid_object_id(gs_page::read_u64(value,0))) { 0 } else { CORRUPT }; }
    if tag == 115 || tag == 142 { return expression_metered(value,gs_value::Type { tag: gs_value::BOOLEAN },true,meter,context,Poll); }
    if tag == 116 || tag == 122 { return id_list_metered(value,1024,false,meter,context,Poll); }
    if tag == 120 { return if value.len != 2 { CORRUPT } else if gs_page::read_u16(value,0) < 1 || gs_page::read_u16(value,0) > 5 { FORMAT_UNSUPPORTED } else { 0 }; }
    if tag == 123 {
        let k = data(bytes,r,120); if k.len != 2 { return CORRUPT; }
        return constraint_definition_metered(gs_page::read_u16(k,0),value,meter,context,Poll);
    }
    if tag == 131 || tag == 144 { return manifest_metered(value,meter,context,Poll); }
    if tag == 141 { return if value.len != 2 { CORRUPT } else if gs_page::read_u16(value,0) < 1 || gs_page::read_u16(value,0) > 3 { FORMAT_UNSUPPORTED } else { 0 }; }
    if tag == 151 { return if value.len != 4 { CORRUPT } else if gs_page::read_u32(value,0) != 2 { FORMAT_UNSUPPORTED } else { 0 }; }
    if tag == 152 { return if value.len == 8 { 0 } else { CORRUPT }; }
    if tag == 153 { return statistics_payload_metered(value,meter,context,Poll); }
    return FORMAT_UNSUPPORTED;
}
fn decode(bytes: const u8[:]) -> Record {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return decode_metered(bytes,meter,context,gs_work::uninterrupted);
}
fn decode_metered<C,Poll>(bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> Record {
    if !gs_work::spend(meter,context,1,Poll) { return Record { status: meter.status }; }
    if bytes.len < 16 || bytes.len > MAX_RECORD_BYTES { return Record { status: CORRUPT }; }
    let revision = gs_page::read_u16(bytes,0); let kind = gs_page::read_u16(bytes,2);
    if revision != REVISION || kind < TABLE || kind > STATISTICS || gs_page::read_u32(bytes,4) != 0 { return Record { status: FORMAT_UNSUPPORTED }; }
    var r = Record { kind: kind, id: gs_page::read_u64(bytes,8) };
    if !gs_page::valid_object_id(r.id) { return Record { status: CORRUPT }; }
    var offset: i64 = 16; var previous: u16 = 0;
    while offset < bytes.len {
        if !gs_work::spend(meter,context,1,Poll) { return Record { status: meter.status }; }
        if !gs_page::contains(bytes,offset,8) || r.count == 16 { return Record { status: CORRUPT }; }
        let tag = gs_page::read_u16(bytes,offset); let flags = gs_page::read_u16(bytes,offset + 2);
        let length: i64 = gs_page::read_u32(bytes,offset + 4); offset += 8;
        if flags != 0 || !allowed(kind,tag) { return Record { status: FORMAT_UNSUPPORTED }; }
        if tag <= previous || !gs_page::contains(bytes,offset,length) { return Record { status: CORRUPT }; }
        r.fields[r.count] = Field { tag,offset,length }; r.count += 1; offset += length; previous = tag;
    }
    for tag in 1..154 {
        if !gs_work::spend(meter,context,1,Poll) { return Record { status: meter.status }; }
        if required(kind,tag as u16) && field(r,tag as u16).offset < 0 { return Record { status: CORRUPT }; }
    }
    for i in r.count {
        let status = validate_field_metered(bytes,r,r.fields[i].tag,meter,context,Poll);
        if status != 0 { return Record { status: status }; }
    }
    return r;
}
// Encode from field spans into a separate caller buffer; validate the complete
// selected current schema before returning. Never dump native structures.
fn encode(kind: u16, id: u64, fields: const Field[:], pool: const u8[:], output: u8[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return encode_metered(kind,id,fields,pool,output,meter,context,gs_work::uninterrupted);
}
fn encode_metered<C,Poll>(kind: u16, id: u64, fields: const Field[:], pool: const u8[:], output: u8[:],
        meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    var size: i64 = 16;
    if fields.len > 16 { return Result { status: LIMIT }; }
    for f in fields {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if !gs_page::contains(pool,f.offset,f.length) || f.length > MAX_RECORD_BYTES - size - 8 { return Result { status: CORRUPT }; }
        size += 8 + f.length;
    }
    if output.len < size { return Result { status: LIMIT, bytes: size }; }
    let overlap = gs_bytes::overlaps_metered(output[..size],pool,meter,context,Poll);
    if meter.status != 0 { return Result { status: meter.status }; }
    if overlap { return Result { status: MISUSE }; }
    if !gs_work::spend(meter,context,16,Poll) { return Result { status: meter.status }; }
    gs_page::write_u16(output,0,REVISION); gs_page::write_u16(output,2,kind); gs_page::write_u32(output,4,0); gs_page::write_u64(output,8,id);
    var offset: i64 = 16;
    for f in fields {
        if !gs_work::spend(meter,context,8,Poll) { return Result { status: meter.status }; }
        gs_page::write_u16(output,offset,f.tag); gs_page::write_u16(output,offset + 2,0); gs_page::write_u32(output,offset + 4,f.length as u32);
        offset += 8;
        for i in f.length {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            output[offset + i] = pool[f.offset + i];
        }
        offset += f.length;
    }
    let checked = decode_metered(output[..size],meter,context,Poll); return Result { status: checked.status, id: id, bytes: size };
}

fn view(cache: const Cache&) -> View { return View { entries: cache.entries[..cache.count], bytes: cache.bytes[..cache.used] }; }
fn view_index(schema: const View&, id: u64) -> i64 {
    var low: i64 = 0; var high = schema.entries.len;
    while low < high { let mid = low + (high - low) / 2; if schema.entries[mid].id < id { low = mid + 1; } else { high = mid; } }
    return if low < schema.entries.len && schema.entries[low].id == id { low } else { -1 };
}
fn lookup_id(schema: View, id: u64) -> const u8[:] {
    let index = view_index(schema,id); if index < 0 { return schema.bytes[..0]; }
    let e = schema.entries[index]; return schema.bytes[e.offset..e.offset + e.length];
}
fn cache_index(cache: const Cache&, id: u64) -> i64 {
    let schema = view(cache); return view_index(schema,id);
}
fn cached(cache: const Cache&, id: u64, candidate: const u8[:]) -> const u8[:] {
    if candidate.len >= 16 && gs_page::read_u64(candidate,8) == id { return candidate; }
    let index = cache_index(cache,id); if index < 0 { return candidate[..0]; }
    let e = cache.entries[index]; return cache.bytes[e.offset..e.offset + e.length];
}
fn reference(cache: const Cache&, candidate: const u8[:], id: u64, kind: u16, column: u64, descriptor: gs_value::Type, typed: bool) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return reference_metered(cache,candidate,id,kind,column,descriptor,typed,meter,context,gs_work::uninterrupted);
}
fn reference_metered<C,Poll>(cache: const Cache&, candidate: const u8[:], id: u64, kind: u16, column: u64, descriptor: gs_value::Type, typed: bool, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let bytes = cached(cache,id,candidate); if bytes.len == 0 { return if meter.status != 0 { meter.status } else { NAME }; }
    let r = decode_metered(bytes,meter,context,Poll); if r.status != 0 { return if meter.status != 0 { meter.status } else { r.status }; }
    if kind != 0 && r.kind != kind { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    if column != MAX_ID {
        if r.kind != TABLE && r.kind != VIEW { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
        let c = find_column_metered(data(bytes,r,if r.kind == TABLE { 103 } else { 130 }),column,meter,context,Poll);
        if c.status != 0 || c.dropped { return if meter.status != 0 { meter.status } else { NAME }; }
        if typed && !gs_schema_expression::same(c.descriptor,descriptor) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    }
    return if meter.status != 0 { meter.status } else { 0 };
}
fn declared_dependency(bytes: const u8[:], r: const Record&, object: u64, column: u64, access: u32) -> bool {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return declared_dependency_metered(bytes,r,object,column,access,meter,context,gs_work::uninterrupted);
}
fn declared_dependency_metered<C,Poll>(bytes: const u8[:], r: const Record&, object: u64, column: u64, access: u32, meter: gs_work::Meter&, context: C&) -> bool {
    if !gs_work::spend(meter,context,1,Poll) { return false; }
    let deps = data(bytes,r,5); var cursor = list(deps,MAX_OBJECTS);
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return false; }
        let span = next(deps,cursor); if cursor.status != 0 { return false; }
        let item = deps[span.offset..span.offset + span.length];
        if gs_page::read_u64(item,0) == object && gs_page::read_u64(item,8) == column &&
            (gs_page::read_u32(item,16) & access) == access { return true; }
    } return false;
}
fn expression_references(cache: const Cache&, candidate: const u8[:], r: const Record&, expression_bytes: const u8[:], own_table: u64) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return expression_references_metered(cache,candidate,r,expression_bytes,own_table,meter,context,gs_work::uninterrupted);
}
fn expression_references_metered<C,Poll>(cache: const Cache&, candidate: const u8[:], r: const Record&, expression_bytes: const u8[:], own_table: u64, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4096] = [0;4096];
    let decoded = gs_schema_expression::decode_metered(expression_bytes,nodes,edges,meter,context,Poll); if decoded.status != 0 { return if meter.status != 0 { meter.status } else { decoded.status }; }
    for i in decoded.nodes { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let n = nodes[i]; if n.opcode != gs_schema_expression::COLUMN { continue; }
        let atom = expression_bytes[n.atom..n.atom + n.atom_length]; let object = gs_page::read_u64(atom,0); let column = gs_page::read_u64(atom,8);
        if own_table != 0 && object != own_table { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
        let scope = gs_page::read_u16(atom,16);
        if r.kind == TRIGGER {
            let event = gs_page::read_u16(data(candidate,r,141),0);
            if scope == 0 || (event == 1 && scope != 2) || (event == 3 && scope != 1) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
        } else if scope != 0 { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
        let status = reference_metered(cache,candidate,object,TABLE,column,n.descriptor,true,meter,context,Poll); if status != 0 { return if meter.status != 0 { meter.status } else { status }; }
        if object != r.id && !declared_dependency_metered(candidate,r,object,column,READ | STRUCTURAL,meter,context,Poll) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    } return if meter.status != 0 { meter.status } else { 0 };
}
fn generated_graph(bytes: const u8[:], r: const Record&) -> Validation {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return generated_graph_metered(bytes,r,meter,context,gs_work::uninterrupted);
}
fn generated_graph_metered<C,Poll>(bytes: const u8[:], r: const Record&, meter: gs_work::Meter&, context: C&) -> Validation {
    if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
    let cols = data(bytes,r,103); var cursor = list(cols,1024);
    var spans: Span[1024] = [Span {};1024]; var ids: u64[1024] = [0;1024]; var generated: bool[1024] = [false;1024];
    var indegree: u16[1024] = [0;1024]; var removed: bool[1024] = [false;1024];
    // Per-column dependency bitmaps avoid repeated expression decoding during
    // Kahn traversal: O(nodes + columns^2), fixed 128 KiB adjacency workspace.
    var adjacency: u64[16384] = [0;16384];
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
        spans[i] = next(cols,cursor); let item = cols[spans[i].offset..spans[i].offset + spans[i].length]; let c = decode_column_metered(item,meter,context,Poll);
        ids[i] = c.id; generated[i] = c.generated != 0 && !c.dropped;
    }
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
        if !generated[i] { continue; }
        let item = cols[spans[i].offset..spans[i].offset + spans[i].length]; let c = decode_column_metered(item,meter,context,Poll);
        let expr = item[c.expression.offset..c.expression.offset + c.expression.length];
        var nodes: gs_schema_expression::Node[4096] = [gs_schema_expression::Node {};4096]; var edges: u32[4096] = [0;4096];
        let decoded = gs_schema_expression::decode_metered(expr,nodes,edges,meter,context,Poll); if decoded.status != 0 { return Validation { status: if meter.status != 0 { meter.status } else { decoded.status } }; }
        for j in decoded.nodes { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            let n = nodes[j]; if n.opcode != gs_schema_expression::COLUMN { continue; }
            if gs_page::read_u64(expr,n.atom) != r.id || gs_page::read_u16(expr,n.atom + 16) != 0 { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            let id = gs_page::read_u64(expr,n.atom + 8); var target: i64 = -1;
            for k in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; } if ids[k] == id { target = k; break; } }
            if target < 0 { return Validation { status: if meter.status != 0 { meter.status } else { NAME } }; }
            let source = cols[spans[target].offset..spans[target].offset + spans[target].length]; let source_column = decode_column_metered(source,meter,context,Poll);
            if source_column.dropped || !gs_schema_expression::same(source_column.descriptor,n.descriptor) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            if generated[target] {
                let word = target * 16 + i / 64; let bit = 1 as u64 << (i % 64);
                if (adjacency[word] & bit) == 0 { adjacency[word] |= bit; indegree[i] += 1; }
            }
        }
    }
    var queue: u16[1024] = [0;1024]; var end: i64 = 0; var head: i64 = 0;
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; } if indegree[i] == 0 { queue[end] = i as u16; end += 1; } }
    while head < end { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
        let index = queue[head]; head += 1; removed[index] = true;
        for j in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            if (adjacency[index as i64 * 16 + j / 64] & (1 as u64 << (j % 64))) != 0 {
                indegree[j] -= 1; if indegree[j] == 0 { queue[end] = j as u16; end += 1; }
            }
        }
    }
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; } if !removed[i] { return Validation { status: CONSTRAINT, subcode: gs_error::GENERATED_CYCLE, object: r.id }; } } return Validation { status: meter.status };
}
fn key_index(cache: const Cache&, candidate: const u8[:], id: u64, table: u64, columns_bytes: const u8[:], unique: bool, prefix: bool) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return key_index_metered(cache,candidate,id,table,columns_bytes,unique,prefix,meter,context,gs_work::uninterrupted);
}
fn key_index_metered<C,Poll>(cache: const Cache&, candidate: const u8[:], id: u64, table: u64, columns_bytes: const u8[:], unique: bool, prefix: bool, meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let bytes = cached(cache,id,candidate); let r = decode_metered(bytes,meter,context,Poll);
    if r.status != 0 { return if meter.status != 0 { meter.status } else { if bytes.len == 0 { NAME } else { r.status } }; }
    if r.kind != INDEX || gs_page::read_u64(data(bytes,r,110),0) != table || field(r,115).offset >= 0 ||
        (unique && gs_page::read_u32(data(bytes,r,113),0) != 1) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    let terms = data(bytes,r,112); var cursor = list(terms,32); let count: i64 = gs_page::read_u32(columns_bytes,0);
    if cursor.count < count || (!prefix && cursor.count != count) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    for i in count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(terms,cursor); let item = terms[span.offset..span.offset + span.length];
        if item[0] != 0 || gs_page::read_u64(item,16) != gs_page::read_u64(columns_bytes,4 + 8 * i) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    } return if meter.status != 0 { meter.status } else { 0 };
}
fn validate_references(cache: const Cache&, bytes: const u8[:]) -> Validation {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_references_metered(cache,bytes,meter,context,gs_work::uninterrupted);
}
fn validate_references_metered<C,Poll>(cache: const Cache&, bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> Validation {
    if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
    let r = decode_metered(bytes,meter,context,Poll); if r.status != 0 { return Validation { status: if meter.status != 0 { meter.status } else { r.status } }; }
    let deps = data(bytes,r,5); var cursor = list(deps,MAX_OBJECTS);
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
        let span = next(deps,cursor); let item = deps[span.offset..span.offset + span.length];
        let status = reference_metered(cache,bytes,gs_page::read_u64(item,0),0,gs_page::read_u64(item,8),gs_value::Type {},false,meter,context,Poll);
        if status != 0 { return Validation { status: if meter.status != 0 { meter.status } else { status } }; }
    }
    if r.kind == TABLE {
        let graph = generated_graph_metered(bytes,r,meter,context,Poll); if graph.status != 0 { return graph; }
        let ids = data(bytes,r,105); let count: i64 = gs_page::read_u32(ids,0);
        for i in count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            let id = gs_page::read_u64(ids,4 + 8 * i); let target = cached(cache,id,bytes); let definition = decode_metered(target,meter,context,Poll);
            if definition.status != 0 || definition.kind != CONSTRAINT_OBJECT || gs_page::read_u64(data(target,definition,121),0) != r.id { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
        }
    }
    if r.kind == INDEX || r.kind == CONSTRAINT_OBJECT || r.kind == TRIGGER {
        let table_tag: u16 = if r.kind == INDEX { 110 } else if r.kind == CONSTRAINT_OBJECT { 121 } else { 140 };
        let table = gs_page::read_u64(data(bytes,r,table_tag),0);
        let status = reference_metered(cache,bytes,table,TABLE,MAX_ID,gs_value::Type {},false,meter,context,Poll); if status != 0 { return Validation { status: if meter.status != 0 { meter.status } else { status } }; }
        if !declared_dependency_metered(bytes,r,table,MAX_ID,STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
        if r.kind == INDEX {
            let terms = data(bytes,r,112); var terms_cursor = list(terms,32);
            var simple: u64[32] = [0;32]; var simple_count: i64 = 0;
            for i in terms_cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                let span = next(terms,terms_cursor); let item = terms[span.offset..span.offset + span.length];
                let descriptor, ignored = gs_value::decode_type(item[4..12]);
                if item[0] == 0 {
                    let id = gs_page::read_u64(item,16);
                    let checked = reference_metered(cache,bytes,table,TABLE,id,descriptor,true,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
                    if !declared_dependency_metered(bytes,r,table,id,READ | STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
                    simple[simple_count] = id; simple_count += 1;
                } else {
                    let checked = expression_references_metered(cache,bytes,r,item[16..],table,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
                }
            }
            let include = data(bytes,r,116); let count: i64 = gs_page::read_u32(include,0);
            for i in count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                let id = gs_page::read_u64(include,4 + 8 * i);
                for j in simple_count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; } if simple[j] == id { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; } }
                let checked = reference_metered(cache,bytes,table,TABLE,id,gs_value::Type {},false,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
                if !declared_dependency_metered(bytes,r,table,id,READ | STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            }
            if field(r,115).offset >= 0 { let checked = expression_references_metered(cache,bytes,r,data(bytes,r,115),table,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; } }
            let owner = gs_page::read_u64(data(bytes,r,114),0);
            if owner != MAX_ID { let checked = reference_metered(cache,bytes,owner,CONSTRAINT_OBJECT,MAX_ID,gs_value::Type {},false,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; } }
        }
        if r.kind == CONSTRAINT_OBJECT {
            let kind = gs_page::read_u16(data(bytes,r,120),0); let ids = data(bytes,r,122); let count: i64 = gs_page::read_u32(ids,0);
            if (kind == 1 && count != 1) || ((kind == 2 || kind == 3 || kind == 5) && count == 0) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            let table_bytes = cached(cache,table,bytes); let table_record = decode_metered(table_bytes,meter,context,Poll); let cols = data(table_bytes,table_record,103);
            for i in count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                let c = find_column_metered(cols,gs_page::read_u64(ids,4 + 8 * i),meter,context,Poll);
                if c.status != 0 || c.dropped || ((kind == 2 || kind == 5) && c.generated != 0) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            }
            let definition = data(bytes,r,123);
            if kind == 4 { let checked = expression_references_metered(cache,bytes,r,definition,table,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; } }
            if kind == 2 || kind == 3 {
                let backing = gs_page::read_u64(definition,0);
                let checked = key_index_metered(cache,bytes,backing,table,ids,true,false,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
                if !declared_dependency_metered(bytes,r,backing,MAX_ID,STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            }
            if kind == 5 {
                let parent = gs_page::read_u64(definition,0); let parent_constraint = gs_page::read_u64(definition,8); let child_index = gs_page::read_u64(definition,16);
                let checked = reference_metered(cache,bytes,parent,TABLE,MAX_ID,gs_value::Type {},false,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
                let pc = cached(cache,parent_constraint,bytes); let pr = decode_metered(pc,meter,context,Poll);
                if pr.status != 0 || pr.kind != CONSTRAINT_OBJECT || gs_page::read_u64(data(pc,pr,121),0) != parent { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
                let pk = gs_page::read_u16(data(pc,pr,120),0);
                if (pk != 2 && pk != 3) || !equal_metered(data(pc,pr,122),definition[24..definition.len - 4],meter,context,Poll) || gs_page::read_u32(definition,24) as i64 != count { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
                let parent_bytes = cached(cache,parent,bytes); let parent_record = decode_metered(parent_bytes,meter,context,Poll); let parent_cols = data(parent_bytes,parent_record,103);
                for i in count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                    let child = find_column_metered(cols,gs_page::read_u64(ids,4 + 8 * i),meter,context,Poll);
                    let target = find_column_metered(parent_cols,gs_page::read_u64(definition,28 + 8 * i),meter,context,Poll);
                    if target.status != 0 || target.dropped || target.generated != 0 || !gs_schema_expression::same(child.descriptor,target.descriptor) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
                }
                let checked_index = key_index_metered(cache,bytes,child_index,table,ids,false,true,meter,context,Poll); if checked_index != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked_index } }; }
                if !declared_dependency_metered(bytes,r,parent,MAX_ID,STRUCTURAL,meter,context,Poll) ||
                    !declared_dependency_metered(bytes,r,parent_constraint,MAX_ID,STRUCTURAL,meter,context,Poll) ||
                    !declared_dependency_metered(bytes,r,child_index,MAX_ID,STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            }
        }
        if r.kind == TRIGGER && field(r,142).offset >= 0 {
            let checked = expression_references_metered(cache,bytes,r,data(bytes,r,142),table,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
        }
    }
    if r.kind == VIEW || r.kind == TRIGGER {
        let items = data(bytes,r,if r.kind == VIEW { 131 } else { 144 }); var manifests = list(items,4096);
        for i in manifests.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            let span = next(items,manifests); let item = items[span.offset..span.offset + span.length]; let base = 4 + 4 * gs_page::read_u16(item,0) as i64;
            let object = gs_page::read_u64(item,base); let column = gs_page::read_u64(item,base + 8);
            let descriptor, ignored = gs_value::decode_type(item[base + 16..]);
            let checked = reference_metered(cache,bytes,object,0,column,descriptor,true,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
            if !declared_dependency_metered(bytes,r,object,column,STRUCTURAL,meter,context,Poll) { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
        }
    }
    if r.kind == STATISTICS {
        let target = gs_page::read_u64(data(bytes,r,150),0);
        let checked = reference_metered(cache,bytes,target,TABLE,MAX_ID,gs_value::Type {},false,meter,context,Poll); if checked != 0 { return Validation { status: if meter.status != 0 { meter.status } else { checked } }; }
        let payload = data(bytes,r,153); let directory = gs_value::validate_directory_metered(payload,meter,context,Poll);
        let values = gs_value::decode_field_metered(payload,directory,2,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
        var items = list(values.value.bytes,1024);
        for i in items.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            let span = next(values.value.bytes,items); let item = values.value.bytes[span.offset..span.offset + span.length];
            let descriptor, ignored = gs_value::decode_type(item[8..16]);
            let valid = reference_metered(cache,bytes,target,TABLE,gs_page::read_u64(item,0),descriptor,true,meter,context,Poll); if valid != 0 { return Validation { status: if meter.status != 0 { meter.status } else { valid } }; }
        }
        let metadata_value = gs_value::decode_field_metered(payload,directory,3,gs_value::Type { tag: gs_value::BLOB },meter,context,Poll);
        if metadata_value.status != 0 { return Validation { status: metadata_value.status }; }
        let metadata = metadata_value.value.bytes; let count: i64 = gs_page::read_u32(metadata,56);
        var previous_index: u64 = 0;
        for i in count {
            if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
            let at = 64 + 72 * i; let index = gs_page::read_u64(metadata,at);
            if index == previous_index { continue; } previous_index = index;
            let index_bytes = cached(cache,index,bytes); let index_record = decode_metered(index_bytes,meter,context,Poll);
            if index_record.status != 0 || index_record.kind != INDEX ||
               gs_page::read_u64(data(index_bytes,index_record,110),0) != target { return Validation { status: if meter.status != 0 { meter.status } else { CONSTRAINT } }; }
            let terms = list(data(index_bytes,index_record,112),32);
            var prefixes: i64 = 1;
            while i + prefixes < count && gs_page::read_u64(metadata,64 + 72 * (i + prefixes)) == index {
                if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                prefixes += 1;
            }
            if terms.status != 0 || prefixes != terms.count { return Validation { status: CORRUPT }; }
        }
    }
    return Validation { status: if meter.status != 0 { meter.status } else { 0 } };
}
fn view_cycles(cache: const Cache&, candidate: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return view_cycles_metered(cache,candidate,meter,context,gs_work::uninterrupted);
}
fn view_cycles_metered<C,Poll>(cache: const Cache&, candidate: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let candidate_id = if candidate.len >= 16 { gs_page::read_u64(candidate,8) } else { 0 };
    let existing = cache_index(cache,candidate_id); let count = cache.count + (if candidate_id != 0 && existing < 0 { 1 } else { 0 });
    if count > MAX_OBJECTS { return if meter.status != 0 { meter.status } else { LIMIT }; }
    var colors: u8[MAX_OBJECTS] = [0;MAX_OBJECTS]; var stack: i64[MAX_OBJECTS] = [0;MAX_OBJECTS]; var offsets: i64[MAX_OBJECTS] = [0;MAX_OBJECTS];
    var dependencies_at: Span[MAX_OBJECTS] = [Span {};MAX_OBJECTS]; var is_view: bool[MAX_OBJECTS] = [false;MAX_OBJECTS];
    for i in count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let id = if i == cache.count { candidate_id } else { cache.entries[i].id };
        let bytes = cached(cache,id,candidate); let r = decode_metered(bytes,meter,context,Poll); if r.status != 0 { return if meter.status != 0 { meter.status } else { r.status }; }
        is_view[i] = r.kind == VIEW; dependencies_at[i] = field(r,5);
    }
    // Iterative three-color DFS: O(V+E) graph visits, O(V) bounded workspace.
    for start in count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if colors[start] != 0 { continue; }
        var depth: i64 = 1; stack[0] = start; offsets[0] = dependencies_at[start].offset + 4;
        while depth > 0 { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let index = stack[depth - 1];
            let id = if index == cache.count { candidate_id } else { cache.entries[index].id };
            if !is_view[index] { colors[index] = 2; depth -= 1; continue; }
            let bytes = cached(cache,id,candidate);
            colors[index] = 1;
            var offset = offsets[depth - 1]; let span = dependencies_at[index];
            if offset >= span.offset + span.length { colors[index] = 2; depth -= 1; continue; }
            let length: i64 = gs_page::read_u32(bytes,offset); offset += 4; offsets[depth - 1] = offset + length;
            let target = gs_page::read_u64(bytes,offset);
            var target_index = cache_index(cache,target);
            if target == candidate_id && existing < 0 { target_index = cache.count; }
            if target_index < 0 { return if meter.status != 0 { meter.status } else { NAME }; }
            if !is_view[target_index] { continue; }
            if colors[target_index] == 1 { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
            if colors[target_index] == 0 {
                if depth == MAX_OBJECTS { return if meter.status != 0 { meter.status } else { LIMIT }; }
                stack[depth] = target_index; offsets[depth] = dependencies_at[target_index].offset + 4; depth += 1;
            }
        }
    }
    return if meter.status != 0 { meter.status } else { 0 };
}

// Bounded copy for transaction-owned catalog payloads: O(bytes), O(1) scratch.
fn copy_metered<C,Poll>(output: u8[:], input: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if output.len != input.len { return MISUSE; }
    var offset: i64 = 0;
    while offset < input.len {
        let count = if input.len - offset < 512 { input.len - offset } else { 512 };
        if !gs_work::spend(meter,context,count as u64,Poll) { return meter.status; }
        output[offset..offset + count].move_from(input[offset..offset + count]); offset += count;
    }
    return 0;
}
fn validate_roots(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, cache: const Cache&) -> i32 {
    if !gs_pager::valid(s,db) { return MISUSE; }
    let operation .= s.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,db,1) { return operation.work.status; }
    for i in cache.count { if !gs_pager::spend(s,db,1) { return operation.work.status; }
        let e = cache.entries[i]; if e.kind != TABLE && e.kind != INDEX { continue; }
        let bytes = cache.bytes[e.offset..e.offset + e.length]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
        let root = gs_page::read_u64(data(bytes,r,if e.kind == TABLE { 100 } else { 111 }),0);
        let t = gs_btree::Tree { db: db, root: root, owner: e.id, kind: if e.kind == TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
        let checked = gs_btree::node(s,b,t,root); if checked.status != 0 { if operation.work.status != 0 { return operation.work.status; } return checked.status; }
    } if operation.work.status != 0 { return operation.work.status; } return 0;
}

fn tree(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64) -> gs_btree::TreeResult {
    if !gs_pager::valid(s,db) { return gs_btree::TreeResult { status: MISUSE }; }
    let operation .= s.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,db,1) { return gs_btree::TreeResult { status: operation.work.status }; }
    let st = gs_pager::state(s,b,db); if st.status != 0 { if operation.work.status != 0 { return gs_btree::TreeResult { status: operation.work.status }; } return gs_btree::TreeResult { status: st.status }; }
    let t = gs_btree::Tree { db: db, root: st.state.catalog_root, owner: 1, kind: gs_page::TREE_CATALOG };
    let checked = gs_btree::node(s,b,t,t.root);
    if operation.work.status != 0 { return gs_btree::TreeResult { status: operation.work.status }; } return gs_btree::TreeResult { status: checked.status, tree: t };
}
fn probe(id: u64, output: u8[:]) {
    for i in 32 { output[i] = 0; } gs_page::write_u64(output,0,id);
    gs_page::write_u64(output,16,MAX_ID); gs_page::write_u32(output,24,1);
}
fn read(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, id: u64, output: u8[:]) -> Result {
    if !gs_pager::valid(s,db) { return Result { status: MISUSE }; }
    let operation .= s.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,db,1) { return Result { status: operation.work.status }; }
    if !gs_page::valid_object_id(id) { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: MISUSE }; }
    let opened = tree(s,b,db); if opened.status != 0 { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: opened.status }; }
    let t = opened.tree; var key: u8[32] = [0;32]; probe(id,key); var cell: u8[1056] = [0;1056];
    let found = gs_btree::lookup(s,b,t,key,cell); if found.status != 0 { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: found.status }; }
    let length, status = gs_btree::read_row(s,b,t,cell[..found.length],output);
    if status != 0 { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: status, bytes: length }; }
    let record = decode_metered(output[..length],operation.work,poller,gs_pager::poll_loader);
    if record.status != 0 { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: record.status }; }
    if record.id != id || gs_page::read_u32(cell,24) != record.kind as u32 { if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { status: CORRUPT }; }
    if operation.work.status != 0 { return Result { status: operation.work.status }; } return Result { id: id, bytes: length };
}
fn names_conflict(a: const u8[:], ar: const Record&, b: const u8[:], br: const Record&) -> bool {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return names_conflict_metered(a,ar,b,br,meter,context,gs_work::uninterrupted);
}
fn names_conflict_metered<C,Poll>(a: const u8[:], ar: const Record&, b: const u8[:], br: const Record&, meter: gs_work::Meter&, context: C&) -> bool {
    if !gs_work::spend(meter,context,1,Poll) { return false; }
    if ar.kind == STATISTICS || br.kind == STATISTICS { return false; }
    let a_relation = ar.kind == TABLE || ar.kind == VIEW || ar.kind == INDEX;
    let b_relation = br.kind == TABLE || br.kind == VIEW || br.kind == INDEX;
    if a_relation != b_relation || (!a_relation && ar.kind != br.kind) { return false; }
    if ar.kind == CONSTRAINT_OBJECT && !equal_metered(data(a,ar,121),data(b,br,121),meter,context,Poll) { return false; }
    return equal_metered(data(a,ar,1),data(b,br,1),meter,context,Poll);
}
fn validate_cache(cache: const Cache&) -> Validation {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return validate_cache_metered(cache,meter,context,gs_work::uninterrupted);
}
struct NameEntry { group: u8 = 0, owner: u64 = 0, start: i64 = 0, length: i64 = 0, hash: u64 = 0 }
fn name_hash(bytes: const u8[:]) -> u64 {
    var h: u64 = 14695981039346656037;
    for b in bytes { h = (h ^ b) * 1099511628211; }
    return h;
}
fn validate_cache_metered<C,Poll>(cache: const Cache&, meter: gs_work::Meter&, context: C&) -> Validation {
    if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
    if cache.count > MAX_OBJECTS { return Validation { status: LIMIT }; }
    let empty: u8[0] = [];
    var names: NameEntry[MAX_OBJECTS] = [NameEntry {};MAX_OBJECTS];
    var name_count: i64 = 0; var has_views = false;
    for i in cache.count { if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
        let e = cache.entries[i]; let bytes = cache.bytes[e.offset..e.offset + e.length]; let r = decode_metered(bytes,meter,context,Poll);
        if r.status != 0 { return Validation { status: if meter.status != 0 { meter.status } else { r.status } }; }
        let checked = validate_references_metered(cache,bytes,meter,context,Poll); if checked.status != 0 { return checked; }
        if r.kind == VIEW { has_views = true; }
        if r.kind != STATISTICS {
            let group: u8 = if r.kind == TABLE || r.kind == VIEW || r.kind == INDEX { 1 } else if r.kind == CONSTRAINT_OBJECT { 2 } else { 3 };
            let owner: u64 = if r.kind == CONSTRAINT_OBJECT { gs_page::read_u64(data(bytes,r,121),0) } else { 0 };
            let span = field(r,1); let start = e.offset + span.offset; let length = span.length;
            let hash = name_hash(cache.bytes[start..start + length]);
            for j in name_count {
                if !gs_work::spend(meter,context,1,Poll) { return Validation { status: meter.status }; }
                if names[j].hash == hash && names[j].group == group && names[j].owner == owner && names[j].length == length &&
                   equal_metered(cache.bytes[start..start + length],cache.bytes[names[j].start..names[j].start + length],meter,context,Poll) {
                    return Validation { status: if meter.status != 0 { meter.status } else { NAME } };
                }
            }
            names[name_count] = NameEntry { group,owner,start,length,hash }; name_count += 1;
        }
    }
    if !has_views { return Validation { status: meter.status }; }
    return Validation { status: if meter.status != 0 { meter.status } else { view_cycles_metered(cache,empty,meter,context,Poll) } };
}
// Structural/typed references and physical roots are checked before the required
// canonical verifier sees each actual record in the complete prospective view.
// Canonical verification is read-only; mutation validation remains separate.
fn reload<C, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, cache: Cache&, context: C&) -> i32 {
    if !gs_pager::valid(s,db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,db,1) { cache.valid = false; return operation.work.status; }
    cache.valid = false; cache.count = 0; cache.used = 0;
    let opened = tree(s,b,db); if opened.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return opened.status; } let t = opened.tree;
    let st = gs_pager::state(s,b,db); if st.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return st.status; }
    let first = gs_btree::edge(s,b,t,false);
    if first.status != 0 && first.status != NOT_FOUND { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return first.status; }
    var cursor = first.cursor; var status = first.status; var previous: u64 = 0; var cell: u8[1056] = [0;1056];
    while status == 0 { if !gs_pager::spend(s,db,1) { cache.valid = false; return operation.work.status; }
        if cache.count == cache.entries.len || cache.count == MAX_OBJECTS { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; }
        let found = gs_btree::current(s,b,t,cursor,cell); if found.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return found.status; }
        let id = gs_page::read_u64(cell,0);
        if id <= previous || id >= st.state.next_object_id { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return CORRUPT; } previous = id;
        let length, decoded = gs_btree::read_row(s,b,t,cell[..found.length],cache.bytes[cache.used..]);
        if decoded != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return decoded; }
        let bytes = cache.bytes[cache.used..cache.used + length]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
        if r.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return r.status; }
        if r.id != id || gs_page::read_u32(cell,24) != r.kind as u32 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return CORRUPT; }
        cache.entries[cache.count] = Entry { id,r.kind,cache.used,length }; cache.count += 1; cache.used += length;
        status = gs_btree::advance(s,b,t,cursor,false);
        if status != 0 && status != NOT_FOUND { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return status; }
    }
    // Stored-schema reload is an i32 Verify workflow; invalid declarative
    // graphs are corruption here, not an executing DDL constraint diagnostic.
    let checked = validate_cache_metered(cache,operation.work,poller,gs_pager::poll_loader);
    if checked.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return if checked.status == NAME || checked.status == CONSTRAINT { CORRUPT } else { checked.status }; }
    let roots = validate_roots(s,b,db,cache); if roots != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return roots; }
    let prospective = view(cache);
    for i in cache.count { if !gs_pager::spend(s,db,1) { cache.valid = false; return operation.work.status; }
        let e = cache.entries[i]; if e.kind == STATISTICS { continue; }
        let bytes = cache.bytes[e.offset..e.offset + e.length];
        let verified = Verify(context,s,b,db,prospective,bytes); if verified != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return verified; }
    }
    cache.generation = st.state.catalog_generation; cache.valid = true; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return 0;
}
fn open<C, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, session: Session&, cache: Cache&, context: C&) -> i32 {
    if !gs_pager::valid(s,db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,db,1) { cache.valid = false; return operation.work.status; }
    if session.initialized { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
    let status = reload(s,b,db,cache,context,Verify); if status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return status; }
    let st = gs_pager::state(s,b,db); if st.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return st.status; }
    session = Session { db: db, schema_epoch: 1, generation: st.state.catalog_generation, next_object: st.state.next_object_id, initialized: true };
    if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return 0;
}
fn ready(s: gs_pager::Store&, b: gs_memory::Broker&, session: const Session&, cache: const Cache&, statement: bool) -> i32 {
    if !gs_pager::valid(s,session.db) { return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { return operation.work.status; }
    if !session.initialized || !cache.valid || session.visibility_dirty || !gs_pager::valid(s,session.db) { if operation.work.status != 0 { return operation.work.status; } return MISUSE; }
    if statement && (!s.databases[session.db].statement || s.databases[session.db].frozen) { if operation.work.status != 0 { return operation.work.status; } return MISUSE; }
    let st = gs_pager::state(s,b,session.db); if st.status != 0 { if operation.work.status != 0 { return operation.work.status; } return st.status; }
    if operation.work.status != 0 { return operation.work.status; } return if st.state.catalog_generation == session.generation && cache.generation == session.generation &&
        st.state.next_object_id == session.next_object { 0 } else { MISUSE };
}
fn lookup_name(cache: const Cache&, name: Name, kind: u16, table_id: u64 = 0) -> Result {
    if !cache.valid { return Result { status: MISUSE }; }
    let schema = view(cache); return resolve_name(schema,name,kind,table_id);
}
fn resolve_name(schema: const View&, name: Name, kind: u16, table_id: u64 = 0) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return resolve_name_metered(schema,name,kind,table_id,meter,context,gs_work::uninterrupted);
}
fn resolve_name_metered<C,Poll>(schema: const View&, name: Name, kind: u16, table_id: u64, meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    var normalized: u8[1024] = [0;1024]; let n = normalize_name_metered(name,normalized,meter,context,Poll); if n.status != 0 { return if meter.status != 0 { Result { status: meter.status } } else { n }; }
    for e in schema.entries { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        if e.kind != kind { continue; }
        let bytes = schema.bytes[e.offset..e.offset + e.length]; let r = decode_metered(bytes,meter,context,Poll);
        if kind == CONSTRAINT_OBJECT && gs_page::read_u64(data(bytes,r,121),0) != table_id { continue; }
        if equal_metered(data(bytes,r,1),normalized[..n.bytes],meter,context,Poll) { return if meter.status != 0 { Result { status: meter.status } } else { Result { id: e.id } }; }
    } return if meter.status != 0 { Result { status: meter.status } } else { Result { status: NOT_FOUND } };
}
fn check_evolution(old: const u8[:], bytes: const u8[:]) -> i32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return check_evolution_metered(old,bytes,meter,context,gs_work::uninterrupted);
}
fn check_evolution_metered<C,Poll>(old: const u8[:], bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
    let r = decode_metered(bytes,meter,context,Poll); if r.status != 0 { return r.status; }
    let previous = decode_metered(old,meter,context,Poll); if previous.status != 0 { return previous.status; }
    if r.kind != previous.kind || r.id != previous.id { return CONSTRAINT; }
    if r.kind != TABLE { return 0; }
    let cols = data(bytes,r,103); let old_cols = data(old,previous,103); var old_cursor = list(old_cols,1024);
    var maximum: u64 = 0;
    for i in old_cursor.count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(old_cols,old_cursor); let item = old_cols[span.offset..span.offset + span.length]; let c = decode_column_metered(item,meter,context,Poll);
        if c.id > maximum { maximum = c.id; } let current = find_column_metered(cols,c.id,meter,context,Poll);
        if current.status != 0 || !gs_schema_expression::same(current.descriptor,c.descriptor) ||
            (c.dropped && !current.dropped) || current.generated != c.generated { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    }
    var current_cursor = list(cols,1024);
    for i in current_cursor.count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(cols,current_cursor); let item = cols[span.offset..span.offset + span.length]; let c = decode_column_metered(item,meter,context,Poll);
        let previous_column = find_column_metered(old_cols,c.id,meter,context,Poll);
        if previous_column.status == NOT_FOUND && c.id <= maximum { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    }
    // Row identities cannot be rewound by DDL. Only page-image rollback restores
    // an earlier value, never caller-authored replacement metadata.
    if gs_page::read_u64(data(bytes,r,101),0) < gs_page::read_u64(data(old,previous,101),0) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
    let old_layouts = data(old,previous,104); let current_layouts = data(bytes,r,104);
    var old_list = list(old_layouts,4096);
    for i in old_list.count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let span = next(old_layouts,old_list); let item = old_layouts[span.offset..span.offset + span.length];
        var new_list = list(current_layouts,4096);
        for j in new_list.count { if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let candidate_span = next(current_layouts,new_list); let candidate = current_layouts[candidate_span.offset..candidate_span.offset + candidate_span.length];
            if gs_page::read_u32(item,0) == gs_page::read_u32(candidate,0) && !equal_metered(item,candidate,meter,context,Poll) { return if meter.status != 0 { meter.status } else { CONSTRAINT }; }
        }
    }
    return if meter.status != 0 { meter.status } else { 0 };
}
fn requirements(kind: u16, old: const u8[:], bytes: const u8[:]) -> u32 {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return requirements_metered(kind,old,bytes,meter,context,gs_work::uninterrupted);
}
fn requirements_metered<C,Poll>(kind: u16, old: const u8[:], bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> u32 {
    if !gs_work::spend(meter,context,1,Poll) { return 0; }
    var flags: u32 = 0;
    if kind == TABLE && old.len != 0 { flags |= VALIDATE_ROWS | REWRITE_ROWS; }
    if kind == INDEX { flags |= VALIDATE_ROWS | BUILD_INDEX; }
    if kind == CONSTRAINT_OBJECT { flags |= VALIDATE_ROWS; }
    if kind == VIEW || kind == TRIGGER { flags |= VERIFY_BINDINGS; }
    if old.len != 0 {
        let a = decode_metered(old,meter,context,Poll); let b = decode_metered(bytes,meter,context,Poll);
        if !equal_metered(data(old,a,1),data(bytes,b,1),meter,context,Poll) { flags |= VERIFY_RENAME; }
        if kind == TABLE {
            let previous = data(old,a,103); let current = data(bytes,b,103); var before = list(previous,1024);
            for i in before.count { if !gs_work::spend(meter,context,1,Poll) { return 0; }
                let span = next(previous,before); let item = previous[span.offset..span.offset + span.length]; let c = decode_column_metered(item,meter,context,Poll);
                var after = list(current,1024);
                for j in after.count { if !gs_work::spend(meter,context,1,Poll) { return 0; }
                    let target_span = next(current,after); let target = current[target_span.offset..target_span.offset + target_span.length]; let tc = decode_column_metered(target,meter,context,Poll);
                    if c.id == tc.id && !equal_metered(item[c.name.offset..c.name.offset + c.name.length],target[tc.name.offset..tc.name.offset + tc.name.length],meter,context,Poll) { flags |= VERIFY_RENAME; }
                }
            }
        }
    }
    return flags;
}
fn in_batch(records: const u8[:], offsets: const i64[:], id: u64) -> bool {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return in_batch_metered(records,offsets,id,meter,context,gs_work::uninterrupted);
}
fn in_batch_metered<C,Poll>(records: const u8[:], offsets: const i64[:], id: u64, meter: gs_work::Meter&, context: C&) -> bool {
    if !gs_work::spend(meter,context,1,Poll) { return false; }
    for i in offsets.len - 1 { if !gs_work::spend(meter,context,1,Poll) { return false; } if gs_page::read_u64(records,offsets[i] + 8) == id { return true; } } return false;
}
// Sorted retirement metadata is copied before cache mutation. Backing indexes
// are owned, external dependents are not. Index removal invalidates its table's
// statistics payload because that payload may contain index-prefix summaries.
fn retirement_metered<C,Poll>(cache: const Cache&, id: u64, output: Entry[:], meter: gs_work::Meter&, context: C&) -> Result {
    let position = cache_index(cache,id); if position < 0 { return Result { status: NOT_FOUND }; }
    let entry = cache.entries[position]; let bytes = cache.bytes[entry.offset..entry.offset + entry.length];
    let record = decode_metered(bytes,meter,context,Poll); if record.status != 0 { return Result { status: record.status }; }
    if record.kind == INDEX && gs_page::read_u64(data(bytes,record,114),0) != MAX_ID { return Result { status: CONSTRAINT }; }
    var statistics_table: u64 = 0;
    if record.kind == TABLE { statistics_table = id; }
    if record.kind == INDEX { statistics_table = gs_page::read_u64(data(bytes,record,110),0); }
    if record.kind == CONSTRAINT_OBJECT {
        for candidate in cache.entries[..cache.count] {
            if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            if candidate.kind != INDEX { continue; }
            let encoded = cache.bytes[candidate.offset..candidate.offset + candidate.length]; let r = decode_metered(encoded,meter,context,Poll);
            if r.status != 0 { return Result { status: r.status }; }
            if gs_page::read_u64(data(encoded,r,114),0) == id { statistics_table = gs_page::read_u64(data(bytes,record,121),0); break; }
        }
    }
    var count: i64 = 0;
    for candidate in cache.entries[..cache.count] {
        if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let encoded = cache.bytes[candidate.offset..candidate.offset + candidate.length]; let r = decode_metered(encoded,meter,context,Poll);
        if r.status != 0 { return Result { status: r.status }; }
        var owned = candidate.id == id;
        if record.kind == TABLE {
            if r.kind == INDEX { owned = owned || gs_page::read_u64(data(encoded,r,110),0) == id; }
            if r.kind == CONSTRAINT_OBJECT { owned = owned || gs_page::read_u64(data(encoded,r,121),0) == id; }
            if r.kind == TRIGGER { owned = owned || gs_page::read_u64(data(encoded,r,140),0) == id; }
        }
        if record.kind == CONSTRAINT_OBJECT && r.kind == INDEX { owned = owned || gs_page::read_u64(data(encoded,r,114),0) == id; }
        if r.kind == STATISTICS && statistics_table != 0 { owned = owned || gs_page::read_u64(data(encoded,r,150),0) == statistics_table; }
        if owned {
            if count >= output.len { return Result { status: LIMIT }; }
            output[count] = candidate; count += 1;
        }
    }
    return Result { bytes: count };
}
fn remove_retiring_metered<C,Poll>(cache: Cache&, retiring: const Entry[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if retiring.len == 0 { return 0; }
    var retained: i64 = 0; var removed: i64 = 0;
    for i in cache.count {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let entry = cache.entries[i];
        if removed < retiring.len && entry.id == retiring[removed].id { removed += 1; }
        else { cache.entries[retained] = entry; retained += 1; }
    }
    if removed != retiring.len { return CORRUPT; }
    cache.count = retained; return 0;
}
fn retirement_dependencies_metered<C,Poll>(cache: const Cache&, retiring: const Entry[:], meter: gs_work::Meter&, context: C&) -> i32 {
    if retiring.len == 0 { return 0; }
    let removed = View { entries: retiring, bytes: cache.bytes };
    for entry in cache.entries[..cache.count] {
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        if view_index(removed,entry.id) >= 0 { continue; }
        let encoded = cache.bytes[entry.offset..entry.offset + entry.length]; let r = decode_metered(encoded,meter,context,Poll);
        if r.status != 0 { return r.status; }
        let dependencies = data(encoded,r,5); var cursor = list(dependencies,MAX_OBJECTS);
        for i in cursor.count {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let span = next(dependencies,cursor);
            if view_index(removed,gs_page::read_u64(dependencies,span.offset)) >= 0 { return NAME; }
        }
    }
    return 0;
}
// Atomic multi-record publication permits real mutually owning table/constraint/
// backing-index metadata. It is not an internal transaction: caller owns the
// statement and MUST roll it back on every failure, including callback failure.
// retire!=0 removes that actual object and its owned storage/statistics in the
// SAME prospective batch, before physical validation and the canonical reload.
// Callback receives actual old/new bytes, pager, broker, database, the complete immutable
// prospective schema and required phases. It must perform row scans/builds/
// rewrites and canonical binding checks before returning success.
fn compact_cache_from_tree(s: gs_pager::Store&, b: gs_memory::Broker&, db: i64, t: const gs_btree::Tree&, cache: Cache&) -> i32 {
    let operation .= s.databases[db];
    cache.count = 0; cache.used = 0;
    let first = gs_btree::edge(s,b,t,false);
    if first.status != 0 && first.status != NOT_FOUND { cache.valid = false; return if operation.work.status != 0 { operation.work.status } else { first.status }; }
    var cursor = first.cursor; var cstatus = first.status; var cell: u8[1056] = [0;1056];
    while cstatus == 0 {
        if !gs_pager::spend(s,db,1) { cache.valid = false; return operation.work.status; }
        let found = gs_btree::current(s,b,t,cursor,cell); if found.status != 0 { cache.valid = false; return if operation.work.status != 0 { operation.work.status } else { found.status }; }
        let id = gs_page::read_u64(cell,0); let kind = gs_page::read_u32(cell,24) as u16;
        let length, decoded = gs_btree::read_row(s,b,t,cell[..found.length],cache.bytes[cache.used..]);
        if decoded != 0 { cache.valid = false; return if operation.work.status != 0 { operation.work.status } else { decoded }; }
        cache.entries[cache.count] = Entry { id,kind,cache.used,length }; cache.count += 1; cache.used += length;
        cstatus = gs_btree::advance(s,b,t,cursor,false);
        if cstatus != 0 && cstatus != NOT_FOUND { cache.valid = false; return if operation.work.status != 0 { operation.work.status } else { cstatus }; }
    }
    return 0;
}
fn publish<C, Validate: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:], const u8[:], u32) -> i32, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, records: const u8[:], offsets: const i64[:], context: C&, retire: u64 = 0) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    let checked = ready(s,b,session,cache,true); if checked != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return checked; }
    if offsets.len < 2 || offsets[0] != 0 || offsets[offsets.len - 1] != records.len || offsets.len > MAX_OBJECTS + 1 ||
        gs_bytes::overlaps_metered(cache.bytes,records,operation.work,poller,gs_pager::poll_loader) { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
    var next_id = session.next_object; var semantic = false; var statistics = false; var needed: i64 = 0; var additions: i64 = 0;
    var old_records: Span[MAX_OBJECTS] = [Span {};MAX_OBJECTS];
    var retiring: Entry[MAX_OBJECTS] = [Entry {};MAX_OBJECTS]; var retired: i64 = 0;
    // Validate every range before any other helper consumes the batch.
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        if offsets[i] < 0 || offsets[i + 1] <= offsets[i] || offsets[i + 1] > records.len { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); if r.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return r.status; }
        for j in i { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; } if gs_page::read_u64(records,offsets[j] + 8) == r.id { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return CONSTRAINT; } }
        let old = cached(cache,r.id,records[..0]);
        if old.len == 0 {
            if next_id == gs_page::OBJECT_ID_EXHAUSTED { return LIMIT; }
            if r.id != next_id { return CONSTRAINT; }
            next_id += 1; additions += 1;
        } else {
            let evolved = check_evolution_metered(old,bytes,operation.work,poller,gs_pager::poll_loader); if evolved != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return evolved; }
            let index = cache_index(cache,r.id); let e = cache.entries[index]; old_records[i] = Span { e.offset,e.length };
        }
        if bytes.len > cache.bytes.len - cache.used - needed { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; } needed += bytes.len;
        if r.kind == STATISTICS { statistics = true; } else { semantic = true; }
    }
    if retire != 0 {
        let selected = retirement_metered(cache,retire,retiring,operation.work,poller,gs_pager::poll_loader);
        if selected.status != 0 { return selected.status; } retired = selected.bytes;
        for i in retired {
            if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
            if in_batch_metered(records,offsets,retiring[i].id,operation.work,poller,gs_pager::poll_loader) { return CONSTRAINT; }
            if retiring[i].kind == STATISTICS { statistics = true; } else { semantic = true; }
        }
    }
    if cache.count + additions - retired > cache.entries.len || cache.count + additions - retired > MAX_OBJECTS { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; }
    let before = gs_pager::state(s,b,session.db); if before.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return before.status; }
    if (semantic && (session.schema_epoch == MAX_ID || before.state.catalog_generation == MAX_ID)) ||
        (statistics && before.state.statistics_generation == MAX_ID) { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; }
    // Dependent canonical SQL must be regenerated in the same batch on rename.
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); let old = cached(cache,r.id,records[..0]);
        let flags = requirements_metered(r.kind,old,bytes,operation.work,poller,gs_pager::poll_loader); if operation.work.status != 0 { cache.valid = false; return operation.work.status; }
        if (flags & VERIFY_RENAME) != 0 {
            for j in cache.count { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
                let e = cache.entries[j]; if e.id == r.id { continue; }
                let dependent = cache.bytes[e.offset..e.offset + e.length]; let dr = decode_metered(dependent,operation.work,poller,gs_pager::poll_loader); let deps = data(dependent,dr,5); var deps_cursor = list(deps,MAX_OBJECTS);
                for k in deps_cursor.count { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
                    let span = next(deps,deps_cursor);
                    if gs_page::read_u64(deps,span.offset) == r.id && !in_batch_metered(records,offsets,e.id,operation.work,poller,gs_pager::poll_loader) { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return NAME; }
                }
            }
        }
    }
    // Append all candidates before validation. Old spans remain genuine because
    // staging never overwrites the previous byte prefix. Sorted insertion costs
    // O(batch * objects + candidate bytes), with bounded O(MAX_OBJECTS) scratch.
    cache.valid = false; session.visibility_dirty = semantic;
    let removed = remove_retiring_metered(cache,retiring[..retired],operation.work,poller,gs_pager::poll_loader);
    if removed != 0 { return removed; }
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
        var index = cache_index(cache,r.id);
        if index < 0 {
            index = cache.count;
            while index > 0 && cache.entries[index - 1].id > r.id { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; } cache.entries[index] = cache.entries[index - 1]; index -= 1; }
            cache.count += 1;
        }
        let copied = copy_metered(cache.bytes[cache.used..cache.used + bytes.len],bytes,operation.work,poller,gs_pager::poll_loader); if copied != 0 { cache.valid = false; return copied; }
        cache.entries[index] = Entry { r.id,r.kind,cache.used,bytes.len }; cache.used += bytes.len;
    }
    let dependencies = retirement_dependencies_metered(cache,retiring[..retired],operation.work,poller,gs_pager::poll_loader);
    if dependencies != 0 { return dependencies; }
    // Publication's generic Validate/Verify ports return i32. Structured SQL
    // staging retains the same validator's full diagnostic before this port.
    let references = validate_cache_metered(cache,operation.work,poller,gs_pager::poll_loader);
    if references.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return references.status; }
    let roots = validate_roots(s,b,session.db,cache); if roots != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return roots; }
    let prospective = view(cache);
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); let previous = old_records[i];
        let old = cache.bytes[previous.offset..previous.offset + previous.length];
        let flags = requirements_metered(r.kind,old,bytes,operation.work,poller,gs_pager::poll_loader); if operation.work.status != 0 { cache.valid = false; return operation.work.status; }
        let validated = Validate(context,s,b,session.db,prospective,old,bytes,flags); if validated != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return validated; }
    }
    for i in retired {
        if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let entry = retiring[i]; let old = cache.bytes[entry.offset..entry.offset + entry.length];
        let flags: u32 = if entry.kind == TABLE || entry.kind == INDEX { RETIRE_STORAGE } else { 0 };
        let validated = Validate(context,s,b,session.db,prospective,old,old[..0],flags);
        if validated != 0 { return if operation.work.status != 0 { operation.work.status } else { validated }; }
    }
    let opened = tree(s,b,session.db); if opened.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return opened.status; } var t = opened.tree;
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); var key: u8[32] = [0;32]; probe(r.id,key);
        let found = gs_btree::seek(s,b,t,key);
        if found.status == 0 {
            let erased, root = gs_btree::erase(s,b,t,key); if erased != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return erased; } t.root = root;
        } else if found.status != NOT_FOUND { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return found.status; }
        var cell: u8[1056] = [0;1056]; let length, built = gs_btree::row_cell(s,b,t,r.id,r.kind as u32,bytes,cell);
        if built != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return built; }
        let inserted, root = gs_btree::insert(s,b,t,cell[..length]); if inserted != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return inserted; } t.root = root;
    }
    for i in retired {
        if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        var key: u8[32] = [0;32]; probe(retiring[i].id,key);
        let erased, root = gs_btree::erase(s,b,t,key); if erased != 0 { return erased; } t.root = root;
    }
    let decoded = gs_pager::state(s,b,session.db); if decoded.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return decoded.status; } var st = decoded.state;
    st.catalog_root = t.root; st.next_object_id = next_id;
    if semantic { st.catalog_generation += 1; } if statistics { st.statistics_generation += 1; }
    let written = gs_pager::put_state(s,b,session.db,st); if written != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return written; }
    if semantic { session.schema_epoch += 1; }
    session.generation = st.catalog_generation; session.next_object = next_id;
    if !semantic {
        let refreshed = reload(s,b,session.db,cache,context,Verify);
        if refreshed != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return refreshed; }
    } else {
        let published_view = view(cache);
        for i in offsets.len - 1 {
            if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
            let bytes = records[offsets[i]..offsets[i + 1]];
            if gs_page::read_u16(bytes,2) == STATISTICS { continue; }
            let verified = Verify(context,s,b,session.db,published_view,bytes);
            if verified != 0 { cache.valid = false; return if operation.work.status != 0 { operation.work.status } else { verified }; }
        }
        if retired > 0 || additions < offsets.len - 1 {
            let compacted = compact_cache_from_tree(s,b,session.db,t,cache);
            if compacted != 0 { return compacted; }
        }
        cache.generation = st.catalog_generation; cache.valid = true;
    }
    session.visibility_dirty = false; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return 0;
}
fn create<C, Validate: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:], const u8[:], u32) -> i32, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, bytes: const u8[:], name: Name, context: C&) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    if session.next_object == gs_page::OBJECT_ID_EXHAUSTED { return LIMIT; }
    let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); if r.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return r.status; }
    var normalized: u8[1024] = [0;1024]; let n = normalize_name_metered(name,normalized,operation.work,poller,gs_pager::poll_loader); if n.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return n.status; }
    if r.id != session.next_object || !equal_metered(data(bytes,r,1),normalized[..n.bytes],operation.work,poller,gs_pager::poll_loader) { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return CONSTRAINT; }
    let offsets = [0 as i64,bytes.len]; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return publish(s,b,session,cache,bytes,offsets,context,Validate,Verify);
}
fn replace<C, Validate: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:], const u8[:], u32) -> i32, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, bytes: const u8[:], context: C&) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); if r.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return r.status; }
    if cache_index(cache,r.id) < 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return NOT_FOUND; }
    let offsets = [0 as i64,bytes.len]; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return publish(s,b,session,cache,bytes,offsets,context,Validate,Verify);
}
fn rename<C, Validate: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:], const u8[:], u32) -> i32, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, records: const u8[:], offsets: const i64[:], id: u64, name: Name, context: C&) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    var normalized: u8[1024] = [0;1024]; let n = normalize_name_metered(name,normalized,operation.work,poller,gs_pager::poll_loader); if n.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return n.status; }
    var found = false;
    if offsets.len < 2 || offsets[0] != 0 || offsets[offsets.len - 1] != records.len { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
    for i in offsets.len - 1 { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        if offsets[i] < 0 || offsets[i + 1] <= offsets[i] || offsets[i + 1] > records.len { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
        let bytes = records[offsets[i]..offsets[i + 1]]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader); if r.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return r.status; }
        if r.id == id { found = equal_metered(data(bytes,r,1),normalized[..n.bytes],operation.work,poller,gs_pager::poll_loader); }
    }
    if !found || cache_index(cache,id) < 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return NAME; }
    if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return publish(s,b,session,cache,records,offsets,context,Validate,Verify);
}
fn dependents(cache: const Cache&, id: u64, column: u64, output: u64[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return dependents_metered(cache,id,column,output,meter,context,gs_work::uninterrupted);
}
fn dependents_metered<C,Poll>(cache: const Cache&, id: u64, column: u64, output: u64[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    if !cache.valid { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: MISUSE } }; } var count: i64 = 0;
    for i in cache.count { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let e = cache.entries[i]; if e.id == id && column == MAX_ID { continue; }
        let bytes = cache.bytes[e.offset..e.offset + e.length]; let r = decode_metered(bytes,meter,context,Poll); let deps = data(bytes,r,5); var cursor = list(deps,MAX_OBJECTS);
        for j in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
            let span = next(deps,cursor);
            if gs_page::read_u64(deps,span.offset) == id && (column == MAX_ID || gs_page::read_u64(deps,span.offset + 8) == column) {
                if count < output.len { output[count] = e.id; } count += 1; break;
            }
        }
    } return if meter.status != 0 { Result { status: meter.status } } else { Result { status: if count > output.len { LIMIT } else { 0 }, bytes: count } };
}
fn drop<C, Validate: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:], const u8[:], u32) -> i32, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, id: u64, context: C&) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    let checked = ready(s,b,session,cache,true); if checked != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return checked; }
    let index = cache_index(cache,id); if index < 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return NOT_FOUND; }
    let entry = cache.entries[index]; let bytes = cache.bytes[entry.offset..entry.offset + entry.length]; let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
    var retiring: Entry[MAX_OBJECTS] = [Entry {};MAX_OBJECTS];
    let selected = retirement_metered(cache,id,retiring,operation.work,poller,gs_pager::poll_loader);
    if selected.status != 0 { return selected.status; } let count = selected.bytes;
    let dependencies = retirement_dependencies_metered(cache,retiring[..count],operation.work,poller,gs_pager::poll_loader);
    if dependencies != 0 { return dependencies; }
    let before = gs_pager::state(s,b,session.db); if before.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return before.status; }
    let semantic = r.kind != STATISTICS; var statistics = !semantic;
    for i in count { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; } if retiring[i].kind == STATISTICS { statistics = true; } }
    if (semantic && (session.schema_epoch == MAX_ID || before.state.catalog_generation == MAX_ID)) ||
        (statistics && before.state.statistics_generation == MAX_ID) { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; }
    cache.valid = false; session.visibility_dirty = semantic;
    let removed = remove_retiring_metered(cache,retiring[..count],operation.work,poller,gs_pager::poll_loader);
    if removed != 0 { return removed; }
    // Drop shares publication's numeric Validate/Verify callback contract.
    let references = validate_cache_metered(cache,operation.work,poller,gs_pager::poll_loader);
    if references.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return references.status; }
    let roots = validate_roots(s,b,session.db,cache); if roots != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return roots; }
    let prospective = view(cache);
    for i in count { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        let e = retiring[i]; let old = cache.bytes[e.offset..e.offset + e.length]; let empty = old[..0];
        let flags: u32 = if e.kind == TABLE || e.kind == INDEX { RETIRE_STORAGE } else { 0 };
        let validated = Validate(context,s,b,session.db,prospective,old,empty,flags); if validated != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return validated; }
    }
    let opened = tree(s,b,session.db); if opened.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return opened.status; } var t = opened.tree;
    for i in count { if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
        var key: u8[32] = [0;32]; probe(retiring[i].id,key);
        let erased, root = gs_btree::erase(s,b,t,key); if erased != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return erased; } t.root = root;
    }
    let decoded = gs_pager::state(s,b,session.db); if decoded.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return decoded.status; } var st = decoded.state; st.catalog_root = t.root;
    if semantic { st.catalog_generation += 1; } if statistics { st.statistics_generation += 1; }
    let written = gs_pager::put_state(s,b,session.db,st); if written != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return written; }
    if semantic { session.schema_epoch += 1; } session.generation = st.catalog_generation;
    let compacted = compact_cache_from_tree(s,b,session.db,t,cache);
    if compacted != 0 { return compacted; }
    cache.generation = st.catalog_generation; cache.valid = true;
    session.visibility_dirty = false; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return 0;
}
// Called after pager statement/savepoint/transaction rollback, never instead of
// rollback. Validates the actual restored pages/references/bindings before making
// metadata usable. Epoch is never copied from persistent state or decremented.
fn restore_visibility<C, Verify: fn(C&, gs_pager::Store&, gs_memory::Broker&, i64, const View&, const u8[:]) -> i32>(
    s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, context: C&) -> i32 {
    if !gs_pager::valid(s,session.db) { cache.valid = false; return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    if !gs_pager::spend(s,session.db,1) { cache.valid = false; return operation.work.status; }
    if !session.initialized || !gs_pager::valid(s,session.db) || s.databases[session.db].statement || s.databases[session.db].frozen { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return MISUSE; }
    let st = gs_pager::state(s,b,session.db); if st.status != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return st.status; }
    let changed = st.state.catalog_generation != session.generation;
    if changed && session.schema_epoch == MAX_ID { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return LIMIT; }
    let checked = reload(s,b,session.db,cache,context,Verify); if checked != 0 { if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return checked; }
    if changed { session.schema_epoch += 1; }
    session.generation = st.state.catalog_generation; session.next_object = st.state.next_object_id; session.visibility_dirty = false; if operation.work.status != 0 { cache.valid = false; return operation.work.status; } return 0;
}
// Only fixed-size fields in an existing validated catalog record use this
// path. B-tree separators, overflow ownership and semantic epochs are stable.
fn patch_storage_u64(s: gs_pager::Store&, b: gs_memory::Broker&, session: const Session&, cache: Cache&, object: u64,
    offset: i64, value: u64, advance_statistics: bool = false) -> i32 {
    let checked = ready(s,b,session,cache,true);
    if checked != 0 { return checked; }
    let index = cache_index(cache,object); if index < 0 { return NOT_FOUND; }
    let e = cache.entries[index];
    if offset < 0 || offset > e.length - 8 || (advance_statistics && e.kind != STATISTICS) { return MISUSE; }
    let previous = gs_page::read_u64(cache.bytes,e.offset + offset);
    if previous == value { return 0; }
    let state = gs_pager::state(s,b,session.db); if state.status != 0 { return state.status; }
    var st = state.state;
    if advance_statistics && st.statistics_generation == MAX_ID { return LIMIT; }
    let t = gs_btree::Tree { db: session.db, root: st.catalog_root, owner: gs_page::SYSTEM_OWNER, kind: gs_page::TREE_CATALOG };
    var key: u8[32] = [0;32]; probe(object,key);
    cache.valid = false;
    let written = gs_btree::patch_catalog_u64(s,b,t,key,object,e.kind,e.length,offset,previous,value);
    if written != 0 { return written; }
    if advance_statistics {
        st.statistics_generation += 1;
        let advanced = gs_pager::put_state(s,b,session.db,st); if advanced != 0 { return advanced; }
    }
    gs_page::write_u64(cache.bytes,e.offset + offset,value);
    cache.valid = true; return 0;
}
// Stable row-ID issuance is metadata DML, not a schema change. The stored
// MAX_ROW_ID+1 sentinel is valid but exhausted. Allocation and its undo use the
// caller's statement, and neither catalog_generation nor schema_epoch changes.
fn allocate_row_id(s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, id: u64) -> Result {
    if !gs_pager::valid(s,session.db) || !cache.valid { return Result { status: MISUSE }; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    let bytes = cached(cache,id,""); if bytes.len == 0 { return Result { status: NOT_FOUND }; }
    let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
    if r.status != 0 { return Result { status: r.status }; }
    if r.kind != TABLE { return Result { status: CONSTRAINT }; }
    let f = field(r,101); let row_id = gs_page::read_u64(bytes,f.offset);
    if row_id > MAX_ROW_ID { return Result { status: LIMIT }; }
    let written = patch_storage_u64(s,b,session,cache,id,f.offset,row_id + 1);
    return if written == 0 { Result { id: row_id } } else { Result { status: written } };
}

fn next_column_id(table_bytes: const u8[:]) -> Result {
    var meter = gs_work::unlimited(); var context = gs_work::Pure {};
    return next_column_id_metered(table_bytes,meter,context,gs_work::uninterrupted);
}
fn next_column_id_metered<C,Poll>(table_bytes: const u8[:], meter: gs_work::Meter&, context: C&) -> Result {
    if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
    let r = decode_metered(table_bytes,meter,context,Poll); if r.status != 0 { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: r.status } }; }
    if r.kind != TABLE { return if meter.status != 0 { Result { status: meter.status } } else { Result { status: CONSTRAINT } }; }
    let cols = data(table_bytes,r,103); var cursor = list(cols,1024); var maximum: u64 = 0;
    for i in cursor.count { if !gs_work::spend(meter,context,1,Poll) { return Result { status: meter.status }; }
        let span = next(cols,cursor); let c = decode_column_metered(cols[span.offset..span.offset + span.length],meter,context,Poll); if c.id > maximum { maximum = c.id; }
    }
    return if meter.status != 0 { Result { status: meter.status } } else { if maximum >= MAX_ID - 1 { Result { status: LIMIT } } else { Result { id: maximum + 1 } } };
}

// Publish an engine-mutated table/index root without a semantic plan change.
// The replacement page must already exist with the exact object owner/kind.
// Old-root disposal belongs to the tree algorithm in this same statement.
fn update_physical_root(s: gs_pager::Store&, b: gs_memory::Broker&, session: Session&, cache: Cache&, id: u64, root: u64) -> i32 {
    if !gs_pager::valid(s,session.db) || !cache.valid { return MISUSE; }
    let operation .= s.databases[session.db];
    var poller = gs_pager::Loader { file: operation.file, budget: operation.budget, polling: operation.polling,
        native_status: operation.native_status, native_error: operation.native_error };
    let bytes = cached(cache,id,""); if bytes.len == 0 { return NOT_FOUND; }
    let r = decode_metered(bytes,operation.work,poller,gs_pager::poll_loader);
    if r.status != 0 { return r.status; }
    if r.kind != TABLE && r.kind != INDEX { return CONSTRAINT; }
    let t = gs_btree::Tree { db: session.db, root: root, owner: id, kind: if r.kind == TABLE { gs_page::TREE_TABLE } else { gs_page::TREE_INDEX } };
    let validated = gs_btree::node(s,b,t,root); if validated.status != 0 { return validated.status; }
    let f = field(r,if r.kind == TABLE { 100 } else { 111 });
    return patch_storage_u64(s,b,session,cache,id,f.offset,root);
}
