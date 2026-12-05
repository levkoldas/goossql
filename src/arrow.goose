import binary;
import .value;
import .cast;
import .calendar;
import .work;
import .memory;
namespace gs_arrow;

// Arrow columnar format 1.5 / C Data Interface (v26.0.1):
// https://arrow.apache.org/docs/format/Columnar.html
// https://arrow.apache.org/docs/format/CDataInterface.html
// Two linear passes: validate/measure, then convert. O(cells + payload bytes),
// O(columns) caller-owned metadata, no owning arrays or native allocations.
// Input rows/names stay immutable; output metadata/payload must be disjoint from
// them. Failed output is unpublished scratch. All source + conversion + native
// export capacities remain simultaneously admitted by the caller.
const MISUSE: i32 = 1016;
const LIMIT: i32 = 1011;
const TYPE: i32 = 1004;
const MAX_ROWS: i64 = 2147483647;
const COLUMN_BYTES: u64 = 72;
struct Field { descriptor: gs_value::Type, name: const u8[:], nullable: bool = true }
// Offsets survive growth of the owning byte slab. Borrow both slices only
// after collection, and hold them immutable between measure and pack.
struct Cell {
    descriptor: gs_value::Type = gs_value::Type {}, is_null: bool = true,
    integer: i64 = 0, real: f64 = 0.0, start: i64 = 0, count: i64 = 0
}
struct Input { cells: const Cell[:], data: const u8[:] }
struct Span { offset: i64 = 0, length: i64 = 0 }
struct Column {
    descriptor: gs_value::Type = gs_value::Type {},
    nullable: u32 = 0, reserved: u32 = 0, null_count: u64 = 0,
    validity: Span = Span {}, offsets: Span = Span {}, data: Span = Span {}
}
struct Layout { status: i32 = 0, rows: i64 = 0, fields: i64 = 0, bytes: i64 = 0 }
fn variable(tag: u16) -> bool { return tag == gs_value::TEXT || tag == gs_value::BLOB; }
fn width(tag: u16) -> i64 { return if tag == gs_value::DECIMAL { 16 } else if tag == gs_value::DATE { 4 } else { 8 }; }
fn dimensions(fields: i64, rows: i64, cells: i64) -> i32 {
    if fields < 1 || fields > 1024 || rows > MAX_ROWS { return LIMIT; }
    if rows < 1 || cells != fields * rows { return MISUSE; }
    return 0;
}
fn measure<C,F>(fields: const Field[:], input: Input, rows: i64,
    columns: Column[:], capacity: i64, meter: gs_work::Meter&, context: C&) -> Layout {
    let shape = dimensions(fields.len,rows,input.cells.len);
    if shape != 0 { return Layout { status: shape }; }
    if columns.len != fields.len || capacity < 0 || capacity as u64 > gs_memory::MAX_LIMIT { return Layout { status: MISUSE }; }
    let bitmap = (rows + 7) / 8;
    var total: i64 = 0;
    for c in fields.len {
        if !gs_work::spend(meter,context,1,F) { return Layout { status: meter.status }; }
        let field = fields[c];
        if !gs_value::valid_type(field.descriptor) { return Layout { status: TYPE }; }
        let name = goossql::utf8_validate_metered(field.name,meter,context,F);
        if name.status != 0 { return Layout { status: name.status }; }
        for byte in field.name {
            if !gs_work::spend(meter,context,1,F) { return Layout { status: meter.status }; }
            if byte == 0 { return Layout { status: TYPE }; }
        }
        let tag = field.descriptor.tag;
        var column = Column { descriptor: field.descriptor, nullable: if field.nullable { 1 } else { 0 } };
        column.validity.length = if field.nullable { bitmap } else { 0 };
        column.offsets.length = if variable(tag) { (rows + 1) * 4 } else { 0 };
        column.data.length = if variable(tag) { 0 } else if tag == gs_value::BOOLEAN { bitmap } else { rows * width(tag) };
        total += column.validity.length + column.offsets.length + column.data.length;
        if total > capacity { return Layout { status: LIMIT, bytes: total }; }
        columns[c] = column;
    }
    for row in rows {
        var row_bytes = gs_value::row_prefix_size(fields.len);
        for c in fields.len {
            let cell = input.cells[row * fields.len + c];
            let value = gs_value::Value { descriptor: cell.descriptor, is_null: cell.is_null,
                integer: cell.integer, real: cell.real, bytes: input.data[cell.start..cell.start + cell.count] };
            let valid = gs_value::validate_metered(value,meter,context,F);
            if valid != 0 { return Layout { status: valid }; }
            if !gs_cast::identical(value.descriptor,fields[c].descriptor) { return Layout { status: TYPE }; }
            if value.is_null {
                if !fields[c].nullable { return Layout { status: MISUSE }; }
                columns[c].null_count += 1;
            }
            let size = gs_value::payload_size(value);
            if size > gs_value::MAX_ROW_BYTES - row_bytes { return Layout { status: LIMIT }; }
            row_bytes += size;
            if !value.is_null && variable(value.descriptor.tag) {
                if size > MAX_ROWS - columns[c].data.length { return Layout { status: LIMIT }; }
                columns[c].data.length += size;
                if size > capacity - total { return Layout { status: LIMIT, bytes: total + size }; }
                total += size;
            }
        }
    }
    var offset: i64 = 0;
    for c in columns.len {
        if !gs_work::spend(meter,context,1,F) { return Layout { status: meter.status }; }
        columns[c].validity.offset = offset; offset += columns[c].validity.length;
        columns[c].offsets.offset = offset; offset += columns[c].offsets.length;
        columns[c].data.offset = offset; offset += columns[c].data.length;
    }
    return Layout { rows: rows, fields: fields.len, bytes: total };
}
fn word<C,F>(output: u8[:], offset: i64, size: i64, raw: u64, negative: bool,
    little: bool, meter: gs_work::Meter&, context: C&) -> bool {
    if !gs_work::spend(meter,context,size as u64,F) { return false; }
    for i in size {
        let byte: u8 = if i < 8 { (raw >> (i * 8)) as! u8 } else if negative { 255 } else { 0 };
        output[offset + (if little { i } else { size - 1 - i })] = byte;
    }
    return true;
}
fn bitmap<C,F>(cells: const Cell[:], rows: i64, count: i64, column: i64,
    output: u8[:], offset: i64, validity: bool, meter: gs_work::Meter&, context: C&) -> bool {
    for at in (rows + 7) / 8 {
        let first = at * 8;
        let bits = if rows - first < 8 { rows - first } else { 8 };
        if !gs_work::spend(meter,context,(bits + 1) as u64,F) { return false; }
        var byte: u8 = 0;
        for bit in bits {
            let cell = cells[(first + bit) * count + column];
            if !cell.is_null && (validity || cell.integer != 0) { byte |= 1 as u8 << bit; }
        }
        output[offset + at] = byte;
    }
    return true;
}
fn pack<C,F>(layout: const Layout&, columns: const Column[:], input: Input,
    output: u8[:], little: bool, meter: gs_work::Meter&, context: C&) -> i32 {
    if layout.status != 0 { return layout.status; }
    let shape = dimensions(columns.len,layout.rows,input.cells.len);
    if shape != 0 { return shape; }
    if layout.fields != columns.len || layout.bytes != output.len { return MISUSE; }
    var end: i64 = 0;
    for column in columns {
        if !gs_work::spend(meter,context,1,F) { return meter.status; }
        if !gs_value::valid_type(column.descriptor) || column.nullable > 1 || column.reserved != 0 || column.null_count > layout.rows as u64 { return MISUSE; }
        if column.validity.offset != end || column.validity.length != (if column.nullable != 0 { (layout.rows + 7) / 8 } else { 0 }) { return MISUSE; }
        end += column.validity.length;
        if column.offsets.offset != end || column.offsets.length != (if variable(column.descriptor.tag) { (layout.rows + 1) * 4 } else { 0 }) { return MISUSE; }
        end += column.offsets.length;
        if column.data.offset != end || column.data.length < 0 || column.data.length > output.len - end { return MISUSE; }
        let expected = if column.descriptor.tag == gs_value::BOOLEAN { (layout.rows + 7) / 8 } else { layout.rows * width(column.descriptor.tag) };
        if !variable(column.descriptor.tag) && column.data.length != expected { return MISUSE; }
        end += column.data.length;
    }
    if end != output.len { return MISUSE; }
    for c in columns.len {
        let column = columns[c]; let tag = column.descriptor.tag;
        if column.validity.length != 0 && !bitmap(input.cells,layout.rows,columns.len,c,output,column.validity.offset,true,meter,context,F) { return meter.status; }
        if tag == gs_value::BOOLEAN {
            if !bitmap(input.cells,layout.rows,columns.len,c,output,column.data.offset,false,meter,context,F) { return meter.status; }
        } else if variable(tag) {
            var position = column.data.offset;
            if !word(output,column.offsets.offset,4,0,false,little,meter,context,F) { return meter.status; }
            for row in layout.rows {
                if !gs_work::spend(meter,context,1,F) { return meter.status; }
                let cell = input.cells[row * columns.len + c];
                if !cell.is_null {
                    var at = cell.start; let end = at + cell.count;
                    while at < end {
                        let count = if end - at < 1024 { end - at } else { 1024 };
                        if !gs_work::spend(meter,context,count as u64,F) { return meter.status; }
                        output[position..position + count].move_from(input.data[at..at + count]);
                        position += count; at += count;
                    }
                }
                if !word(output,column.offsets.offset + (row + 1) * 4,4,(position - column.data.offset) as u64,false,little,meter,context,F) { return meter.status; }
            }
        } else {
            let size = width(tag);
            for row in layout.rows {
                if !gs_work::spend(meter,context,1,F) { return meter.status; }
                let cell = input.cells[row * columns.len + c];
                let integer = if cell.is_null { 0 } else if tag == gs_value::DATE { cell.integer - gs_calendar::UNIX_DAY } else { cell.integer };
                let raw = if !cell.is_null && tag == gs_value::DOUBLE { binary::bits_of_f64(cell.real) } else { integer as! u64 };
                if !word(output,column.data.offset + row * size,size,raw,integer < 0,little,meter,context,F) { return meter.status; }
            }
        }
    }
    return 0;
}
