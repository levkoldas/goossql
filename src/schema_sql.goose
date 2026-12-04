import .catalog;
import .cast;
namespace gs_schema_sql;

// Declarative schema trees are rendered for display/export and rename only;
// execution and persistence never reparse this text to evaluate expressions.
// Recursive tree rendering (https://en.wikipedia.org/wiki/Pretty-printing) is
// O(nodes + emitted bytes + referenced-column lookup), bounded depth 256.
// Typed literals use the exact scalar renderer, with explicit CAST preserving
// descriptors (including DOUBLE whole numbers and DECIMAL precision/scale).
struct Writer {
    schema: gs_catalog::View, table: u64, columns: const u8[:], output: u8[:],
    nodes: gs_schema_expression::Node[:], edges: u32[:], scalar: u8[:],
    used: i64 = 0, status: i32 = 0
}
fn text<C,Poll>(w: Writer&, value: const u8[:], meter: gs_work::Meter&, context: C&) {
    if w.status != 0 { return; }
    if value.len > min(w.output.len,1048576) - w.used { w.status = gs_catalog::LIMIT; return; }
    if !gs_work::spend(meter,context,value.len as u64 + 1,Poll) { w.status = meter.status; return; }
    w.output[w.used..w.used + value.len].move_from(value); w.used += value.len;
}
fn quoted<C,Poll>(w: Writer&, value: const u8[:], quote: u8, meter: gs_work::Meter&, context: C&) {
    let mark = [quote]; text(w,mark,meter,context,Poll);
    for byte in value { let one = [byte]; text(w,one,meter,context,Poll); if byte == quote { text(w,one,meter,context,Poll); } if w.status != 0 { return; } }
    text(w,mark,meter,context,Poll);
}
fn integer<C,Poll>(w: Writer&, value: u64, meter: gs_work::Meter&, context: C&) {
    var digits: u8[20] = [0;20]; let count = gs_cast::digits(value); gs_cast::write_digits(digits[..count],value); text(w,digits[..count],meter,context,Poll);
}
fn descriptor<C,Poll>(w: Writer&, value: gs_value::Type, meter: gs_work::Meter&, context: C&) {
    let names: const u8[:][8] = ["BOOLEAN","BIGINT","DOUBLE","DECIMAL","TEXT","BLOB","DATE","TIMESTAMP"];
    if !gs_value::valid_type(value) { w.status = gs_catalog::CORRUPT; return; }
    text(w,names[value.tag - 1],meter,context,Poll);
    if value.tag == gs_value::DECIMAL { text(w,"(",meter,context,Poll); integer(w,value.precision as u64,meter,context,Poll); text(w,",",meter,context,Poll); integer(w,value.scale as u64,meter,context,Poll); text(w,")",meter,context,Poll); }
}
fn name<C,Poll>(w: Writer&, object: u64, column: u64, meter: gs_work::Meter&, context: C&) {
    var columns = w.columns;
    if object != w.table || column == gs_catalog::MAX_ID {
        let bytes = gs_catalog::lookup_id(w.schema,object); if bytes.len == 0 { w.status = gs_catalog::NAME; return; }
        let record = gs_catalog::decode_metered(bytes,meter,context,Poll); if record.status != 0 { w.status = record.status; return; }
        if column == gs_catalog::MAX_ID { quoted(w,gs_catalog::data(bytes,record,1),'"',meter,context,Poll); return; }
        columns = gs_catalog::data(bytes,record,103);
    }
    var cursor = gs_catalog::list(columns,1024); if cursor.status != 0 { w.status = cursor.status; return; }
    for i in cursor.count {
        let span = gs_catalog::next(columns,cursor); if cursor.status != 0 { w.status = cursor.status; return; }
        let item = columns[span.offset..span.offset + span.length]; let col = gs_catalog::decode_column_metered(item,meter,context,Poll);
        if col.status != 0 { w.status = col.status; return; }
        if col.id == column && !col.dropped { quoted(w,item[col.name.offset..col.name.offset + col.name.length],'"',meter,context,Poll); return; }
    }
    w.status = gs_catalog::NAME;
}
fn literal<C,Poll>(w: Writer&, value: gs_value::Value, meter: gs_work::Meter&, context: C&) {
    if w.status != 0 { return; }
    text(w,"CAST(",meter,context,Poll);
    if value.is_null { text(w,"NULL",meter,context,Poll); }
    else if value.descriptor.tag == gs_value::TEXT { quoted(w,value.bytes,'\'',meter,context,Poll); }
    else if value.descriptor.tag == gs_value::BLOB {
        text(w,"X'",meter,context,Poll); let hex = "0123456789ABCDEF";
        for byte in value.bytes { let pair = [hex[byte >> 4],hex[byte & 15]]; text(w,pair,meter,context,Poll); }
        text(w,"'",meter,context,Poll);
    } else {
        if value.descriptor.tag == gs_value::TIMESTAMP && value.integer < 0 {
            if w.scalar.len < 27 { w.status = gs_catalog::LIMIT; return; }
            gs_cast::write_date(w.scalar[..10],gs_cast::timestamp_day(value.integer));
            let time = (value.integer % gs_calendar::DAY_MICROS + gs_calendar::DAY_MICROS) % gs_calendar::DAY_MICROS;
            w.scalar[10] = 'T'; gs_cast::write_digits(w.scalar[11..13],(time / 3600000000) as u64); w.scalar[13] = ':';
            gs_cast::write_digits(w.scalar[14..16],(time / 60000000 % 60) as u64); w.scalar[16] = ':';
            gs_cast::write_digits(w.scalar[17..19],(time / 1000000 % 60) as u64); w.scalar[19] = '.';
            gs_cast::write_digits(w.scalar[20..26],(time % 1000000) as u64); w.scalar[26] = 'Z';
            quoted(w,w.scalar[..27],'\'',meter,context,Poll); text(w," AS ",meter,context,Poll);
            descriptor(w,value.descriptor,meter,context,Poll); text(w,")",meter,context,Poll); return;
        }
        let rendered = gs_cast::render_validated(value,w.scalar); if rendered.status != 0 { w.status = rendered.status; return; }
        // DATE/TIMESTAMP use ordinary explicit text-to-calendar casts. Numeric
        // CAST from shortest text preserves the exact persisted type/value.
        if value.descriptor.tag == gs_value::BOOLEAN { text(w,w.scalar[..rendered.required],meter,context,Poll); }
        else { quoted(w,w.scalar[..rendered.required],'\'',meter,context,Poll); }
    }
    text(w," AS ",meter,context,Poll); descriptor(w,value.descriptor,meter,context,Poll); text(w,")",meter,context,Poll);
}
fn builtin_name(id: u16) -> const u8[:] {
    let names: const u8[:][32] = ["abs","sign","round","decimal_div","length","octet_length","substring","position","lower","upper","trim","replace","concat","hex","unhex","date_add_days","date_diff_days","timestamp_add_micros","timestamp_diff_micros","extract","","like","","json_valid","json_exists","json_type","json_query","json_value_text","json_value_bigint","json_value_decimal","json_value_double","json_value_boolean"];
    return if id >= 1 && id <= 32 { names[id - 1] } else { "" };
}
recursive fn node<C,Poll>(w: Writer&, encoded: const u8[:], index: i64, depth: i64, meter: gs_work::Meter&, context: C&) {
    if w.status != 0 { return; }
    if depth > 256 { w.status = gs_catalog::LIMIT; return; }
    if !gs_work::spend(meter,context,1,Poll) { w.status = meter.status; return; }
    let n = w.nodes[index]; let atom = encoded[n.atom..n.atom + n.atom_length];
    if n.opcode == gs_schema_expression::LITERAL {
        let decoded = gs_schema_expression::decode_default_metered(atom,meter,context,Poll); if decoded.status != 0 { w.status = decoded.status; return; }
        literal(w,decoded.value,meter,context,Poll); return;
    }
    if n.opcode == gs_schema_expression::COLUMN {
        let scope = gs_page::read_u16(atom,16);
        if scope != 0 { text(w,if scope == 1 { "OLD." } else { "NEW." },meter,context,Poll); }
        name(w,gs_page::read_u64(atom,0),gs_page::read_u64(atom,8),meter,context,Poll); return;
    }
    if n.opcode == gs_schema_expression::CAST {
        text(w,"CAST(",meter,context,Poll); node(w,encoded,w.edges[n.children],depth + 1,meter,context,Poll);
        text(w," AS ",meter,context,Poll); descriptor(w,n.descriptor,meter,context,Poll); text(w,")",meter,context,Poll); return;
    }
    if n.opcode == gs_schema_expression::CASE {
        text(w,"CASE",meter,context,Poll);
        for i in (n.child_count - 1) / 2 {
            text(w," WHEN ",meter,context,Poll); node(w,encoded,w.edges[n.children + 2 * i],depth + 1,meter,context,Poll);
            text(w," THEN ",meter,context,Poll); node(w,encoded,w.edges[n.children + 2 * i + 1],depth + 1,meter,context,Poll);
        }
        text(w," ELSE ",meter,context,Poll); node(w,encoded,w.edges[n.children + n.child_count - 1],depth + 1,meter,context,Poll); text(w," END",meter,context,Poll); return;
    }
    if n.opcode == gs_schema_expression::UNARY || n.opcode == gs_schema_expression::BINARY {
        let operation = gs_page::read_u16(atom,0); text(w,"(",meter,context,Poll);
        if n.opcode == gs_schema_expression::UNARY && operation != gs_expression::IS_NULL { text(w,if operation == gs_expression::NEGATE { "-" } else { "NOT " },meter,context,Poll); }
        node(w,encoded,w.edges[n.children],depth + 1,meter,context,Poll);
        if operation == gs_expression::IS_NULL { text(w," IS NULL",meter,context,Poll); }
        if n.opcode == gs_schema_expression::BINARY {
            let names: const u8[:][17] = [" + "," - "," * "," / "," % ",""," = "," <> "," < "," <= "," > "," >= ",""," IS DISTINCT FROM ",""," AND "," OR "];
            if operation < 5 || operation > 21 || names[operation - 5].len == 0 { w.status = gs_catalog::FORMAT_UNSUPPORTED; return; }
            text(w,names[operation - 5],meter,context,Poll); node(w,encoded,w.edges[n.children + 1],depth + 1,meter,context,Poll);
        }
        text(w,")",meter,context,Poll); return;
    }
    let function = if n.opcode == gs_schema_expression::CALL { gs_page::read_u16(atom,0) } else { 0 as u16 };
    if function == gs_expression::FN_LIKE {
        text(w,"(",meter,context,Poll); node(w,encoded,w.edges[n.children],depth + 1,meter,context,Poll);
        text(w," LIKE ",meter,context,Poll); node(w,encoded,w.edges[n.children + 1],depth + 1,meter,context,Poll);
        if n.child_count == 3 { text(w," ESCAPE ",meter,context,Poll); node(w,encoded,w.edges[n.children + 2],depth + 1,meter,context,Poll); }
        text(w,")",meter,context,Poll); return;
    }
    let spelling = if n.opcode == gs_schema_expression::COALESCE { "COALESCE" } else if n.opcode == gs_schema_expression::NULLIF { "NULLIF" } else { builtin_name(function) };
    if spelling.len == 0 { w.status = gs_catalog::FORMAT_UNSUPPORTED; return; }
    text(w,spelling,meter,context,Poll); text(w,"(",meter,context,Poll);
    let immediate = if function != 0 { gs_page::read_u64(atom,8) } else { 0 as u64 };
    if function == gs_expression::FN_EXTRACT {
        let fields: const u8[:][7] = ["YEAR","MONTH","DAY","HOUR","MINUTE","SECOND","MICROSECOND"];
        if immediate < 1 || immediate > 7 { w.status = gs_catalog::CORRUPT; return; }
        text(w,fields[immediate - 1],meter,context,Poll); text(w," FROM ",meter,context,Poll);
    }
    for i in n.child_count { if i > 0 { text(w,", ",meter,context,Poll); } node(w,encoded,w.edges[n.children + i],depth + 1,meter,context,Poll); }
    if function == gs_expression::FN_ROUND || function == gs_expression::FN_DECIMAL_DIV { text(w,", ",meter,context,Poll); integer(w,immediate,meter,context,Poll); }
    if function == gs_expression::FN_JSON_VALUE_DECIMAL { text(w,", ",meter,context,Poll); integer(w,n.descriptor.precision as u64,meter,context,Poll); text(w,", ",meter,context,Poll); integer(w,n.descriptor.scale as u64,meter,context,Poll); }
    text(w,")",meter,context,Poll);
}
fn expression<C,Poll>(w: Writer&, encoded: const u8[:], meter: gs_work::Meter&, context: C&) {
    if w.status != 0 { return; }
    let decoded = gs_schema_expression::decode_metered(encoded,w.nodes,w.edges,meter,context,Poll);
    if decoded.status != 0 { w.status = decoded.status; return; }
    node(w,encoded,decoded.nodes - 1,1,meter,context,Poll);
}
