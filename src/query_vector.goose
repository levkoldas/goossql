import binary;
import .relational;
import .batch;
namespace gs_query_vector;

// Forward-only compiled bytecode. Each PC owns a selection of the lanes that
// reach it; branches transfer lanes, never evaluate the other arm. Flat
// scalar words have validity and definition bitmaps. Byte words reference
// an immutable batch column or plan constant, like a dictionary selection
// (https://duckdb.org/docs/1.4/internals/vector#dictionary-vectors), not copies
// or pointers into scratch. Time O(instructions + registers*lanes/8 + reached
// instructions + compared bytes); space O(instructions + registers*lanes).
const MAX_LANES: i64 = 2048;
const SCRATCH_BYTES: i64 = 65536;
const NO_MATCH: i64 = -1;
struct Layout { entries: i64 = 0, bitmap_bytes: i64 = 0 }

struct Cell { bits: i64 = 0, present: bool = false }
struct Inputs {
    columns: const gs_batch::Vector[:], constants: const gs_relational::Constant[:], bytes: const u8[:]
}
// All registers and output banks use one word per lane. Fixed widths store
// their canonical value bits; variable widths store a batch column (>=0)
// or the complement of an absolute plan constant ordinal.
fn word(value: gs_value::Value) -> i64 {
    return if value.descriptor.tag == gs_value::DOUBLE { binary::bits_of_f64(value.real) as! i64 } else { value.integer };
}
fn value(input: Inputs, physical: i64, descriptor: gs_value::Type, cell: Cell) -> gs_value::ValueResult {
    var result = gs_value::Value { descriptor: descriptor, is_null: !cell.present };
    if cell.present {
        if gs_expression::bytes_type(descriptor.tag) {
            if cell.bits >= 0 {
                let source = gs_batch::at(input.columns[cell.bits],physical);
                if source.status != 0 { return source; }
                result.bytes = source.value.bytes;
            } else {
                let span = input.constants[~cell.bits].bytes;
                if !gs_relational::contains(span,input.bytes.len) { return gs_value::ValueResult { status: gs_expression::MISUSE }; }
                result.bytes = input.bytes[span.start..span.start + span.count];
            }
        } else if descriptor.tag == gs_value::DOUBLE { result.real = binary::f64_of_bits(cell.bits as! u64); }
        else { result.integer = cell.bits; }
    }
    return gs_value::ValueResult { value: result };
}
fn eligible<C,Poll>(plan: const gs_relational::View&, spec: gs_relational::Expression,
    fields: gs_relational::Span, meter: gs_work::Meter&, context: C&) -> bool {
    // Only side-effect-free expressions may run across a validated window.
    // Reached SQL value errors stay attached to the lane that reached them.
    if !gs_value::valid_type(spec.descriptor) || spec.effects.external_effects ||
       spec.effects.volatility != gs_binder::IMMUTABLE || spec.effects.parameter_dependent ||
       !gs_relational::contains(spec.registers,plan.register_types.len) ||
       !gs_relational::contains(spec.instructions,plan.instructions.len) ||
       !gs_relational::contains(spec.constants,plan.constants.len) ||
       !gs_relational::contains(spec.inputs,plan.ids.len) ||
       !gs_relational::contains(fields,plan.ids.len) ||
       layout(spec,1).entries == 0 { return false; }
    for i in spec.registers.count {
        if !gs_work::spend(meter,context,1,Poll) || !gs_value::valid_type(plan.register_types[spec.registers.start + i]) { return false; }
    }
    for pc in spec.instructions.count {
        if !gs_work::spend(meter,context,1,Poll) { return false; }
        let op = plan.instructions[spec.instructions.start + pc];
        if op.opcode == gs_expression::LOAD_COLUMN {
            if op.index < 0 || op.index >= spec.inputs.count { return false; }
            let input = plan.ids[spec.inputs.start + op.index];
            if input < 0 || input >= plan.operands.len || plan.operands[input].kind != gs_relational::COLUMN_INPUT { return false; }
        } else if op.opcode == gs_expression::LOAD_CONSTANT {
            if op.index < 0 || op.index >= spec.constants.count { return false; }
        } else if op.opcode == gs_expression::CAST {
            if op.a < 0 || op.a >= spec.registers.count { return false; }
            // Casting between bytes borrows the original span. Formatting
            // fixed-width values as TEXT would need a different owner.
            let source = plan.register_types[spec.registers.start + op.a].tag;
            if op.descriptor.tag == gs_value::TEXT && !gs_expression::bytes_type(source) { return false; }
        } else if op.opcode >= gs_expression::JUMP && op.opcode <= gs_expression::BRANCH_NOT_NULL {
            if op.target <= pc || op.target >= spec.instructions.count { return false; }
        } else if op.opcode != gs_expression::COPY && op.opcode != gs_expression::RETURN &&
            (op.opcode < gs_expression::ADD || op.opcode > gs_expression::BOOLEAN_OR) { return false; }
        if op.opcode == gs_expression::RETURN && !gs_expression::same(op.descriptor,spec.descriptor) { return false; }
    }
    return true;
}
fn layout(spec: gs_relational::Expression, lanes: i64) -> Layout {
    if lanes < 1 || lanes > MAX_LANES || spec.registers.count < 1 || spec.registers.count > SCRATCH_BYTES / 8 ||
        spec.instructions.count < 1 || spec.instructions.count > SCRATCH_BYTES / 8 { return Layout {}; }
    let cells = spec.registers.count * lanes;
    let entries = spec.instructions.count + lanes * 2 + cells;
    let bitmap = (cells + 7) / 8;
    return if entries * 8 + 2 * bitmap <= SCRATCH_BYTES { Layout { entries,bitmap } } else { Layout {} };
}
fn mark(bits: u8[:], index: i64, present: bool) {
    let at = index / 8; let mask = 1 as u8 << (index % 8);
    bits[at] = if present { bits[at] | mask } else { bits[at] & ~mask };
}
fn read_cell(values: const i64[:], valid: const u8[:], at: i64) -> Cell {
    if !gs_batch::present(valid,at) { return Cell {}; }
    return Cell { bits: values[at], present: true };
}
struct Lanes { first: i64 = 0, count: i64, selection: gs_batch::Selection = gs_batch::Selection {} }
fn physical(lanes: Lanes, lane: i64) -> i64 {
    return if lanes.selection.active { lanes.selection.indices[lane] } else { lanes.first + lane };
}
// The interpreter owns no result storage. The sink receives each lane's
// cell or a reached SQL value error; statement failures never go
// through the sink. The caller retains row order when publishing results.
fn spend_chunks<C,Poll>(meter: gs_work::Meter&, context: C&, total: u64) -> bool {
    var rem = total;
    while rem > 0 {
        let chunk = if rem > 1024 { 1024 as u64 } else { rem };
        if !gs_work::spend(meter,context,chunk,Poll) { return false; }
        rem -= chunk;
    }
    return true;
}
fn execute_metered<C,Emit,Poll>(plan: const gs_relational::View&, spec: gs_relational::Expression,
    columns: const gs_batch::Vector[:], mapping: const i64[:], active: Lanes,
    scratch: i64[:], bitmaps: u8[:], meter: gs_work::Meter&, context: C&) -> i32 {
    let lanes = active.count;
    let size = layout(spec,lanes);
    if size.entries == 0 || active.first < 0 || active.first > gs_batch::MAX_ROWS - lanes ||
       (active.selection.active && active.selection.indices.len != lanes) ||
       size.entries - lanes > scratch.len || size.bitmap_bytes * 2 > bitmaps.len ||
       mapping.len != spec.inputs.count { return gs_expression::MISUSE; }
    let n = spec.instructions.count;
    let cells = spec.registers.count * lanes;
    let heads = scratch[..n];
    let links = scratch[n..n + lanes];
    let values = scratch[n + lanes..n + lanes + cells];
    let defined = bitmaps[..size.bitmap_bytes];
    let valid = bitmaps[size.bitmap_bytes..size.bitmap_bytes * 2];
    let types = plan.register_types[spec.registers.start..spec.registers.start + spec.registers.count];
    let input = Inputs { columns: columns, constants: plan.constants, bytes: plan.bytes };
    var empty: u8[0] = [];
    if !spend_chunks(meter,context,(n + size.bitmap_bytes + lanes) as u64,Poll) { return meter.status; }
    for i in n { heads[i] = -1; }
    for i in size.bitmap_bytes { defined[i] = 0; valid[i] = 0; }
    for lane in lanes { links[lane] = lane - 1; }
    heads[0] = lanes - 1;
    for pc in n {
        if heads[pc] < 0 { continue; }
        if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
        let op = plan.instructions[spec.instructions.start + pc];
        let args = gs_expression::arguments(op);
        if (args >= 1 && (op.a < 0 || op.a >= types.len)) || (args >= 2 && (op.b < 0 || op.b >= types.len)) ||
            (op.opcode < gs_expression::JUMP && (op.destination < 0 || op.destination >= types.len)) {
            return gs_expression::MISUSE;
        }
        if op.opcode == gs_expression::LOAD_CONSTANT {
            let ordinal = spec.constants.start + op.index;
            let constant = plan.constants[ordinal];
            let descriptor = constant.descriptor;
            if !gs_expression::same(descriptor,types[op.destination]) { return gs_expression::TYPE; }
            if pc + 1 >= n { return gs_expression::MISUSE; }
            let c_pres = !constant.is_null;
            let c_bits = if gs_expression::bytes_type(descriptor.tag) { ~ordinal }
                else if descriptor.tag == gs_value::DOUBLE { binary::bits_of_f64(constant.real) as! i64 } else { constant.integer };
            let dest_base = op.destination * lanes; let tgt = pc + 1;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane]; let at = dest_base + lane;
                values[at] = c_bits; mark(defined,at,true); mark(valid,at,c_pres);
                links[lane] = heads[tgt]; heads[tgt] = lane;
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        if op.opcode == gs_expression::LOAD_COLUMN {
            let column = mapping[op.index];
            if column < 0 || column >= columns.len { return gs_expression::MISUSE; }
            let col .= columns[column];
            let ctag = col.descriptor.tag;
            if (ctag == gs_value::BIGINT || ctag == gs_value::BOOLEAN || ctag == gs_value::DATE ||
                ctag == gs_value::TIMESTAMP || ctag == gs_value::DECIMAL) &&
               gs_expression::same(col.descriptor,types[op.destination]) {
                if pc + 1 >= n { return gs_expression::MISUSE; }
                let dest_base = op.destination * lanes; let tgt = pc + 1;
                let has_sel = active.selection.active;
                var lane = heads[pc]; var cnt: u64 = 0;
                while lane >= 0 {
                    let next = links[lane];
                    let phys = if has_sel { active.selection.indices[lane] } else { active.first + lane };
                    if phys < 0 || phys >= col.rows { return gs_expression::MISUSE; }
                    let at = dest_base + lane;
                    let pres = gs_batch::present(col.validity,phys);
                    values[at] = if pres { col.integers[phys] } else { 0 };
                    mark(defined,at,true); mark(valid,at,pres);
                    links[lane] = heads[tgt]; heads[tgt] = lane;
                    lane = next; cnt += 1;
                }
                if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
                continue;
            }
        }
        if op.opcode >= gs_expression::EQUAL && op.opcode <= gs_expression::GREATER_EQUAL &&
           types[op.a].tag == gs_value::BIGINT && types[op.b].tag == gs_value::BIGINT &&
           types[op.destination].tag == gs_value::BOOLEAN {
            if pc + 1 >= n { return gs_expression::MISUSE; }
            let a_base = op.a * lanes; let b_base = op.b * lanes; let d_base = op.destination * lanes;
            let tgt = pc + 1; let code = op.opcode;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane];
                let ia = a_base + lane; let ib = b_base + lane;
                if !gs_batch::present(defined,ia) || !gs_batch::present(defined,ib) { return gs_expression::MISUSE; }
                let at = d_base + lane;
                let pa = gs_batch::present(valid,ia); let pb = gs_batch::present(valid,ib);
                if pa && pb {
                    let va = values[ia]; let vb = values[ib];
                    let res = if code == gs_expression::EQUAL { va == vb }
                        else if code == gs_expression::NOT_EQUAL { va != vb }
                        else if code == gs_expression::LESS { va < vb }
                        else if code == gs_expression::LESS_EQUAL { va <= vb }
                        else if code == gs_expression::GREATER { va > vb }
                        else { va >= vb };
                    values[at] = if res { 1 } else { 0 };
                    mark(valid,at,true);
                } else { mark(valid,at,false); }
                mark(defined,at,true);
                links[lane] = heads[tgt]; heads[tgt] = lane;
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        if (op.opcode == gs_expression::BOOLEAN_AND || op.opcode == gs_expression::BOOLEAN_OR) &&
           types[op.a].tag == gs_value::BOOLEAN && types[op.b].tag == gs_value::BOOLEAN &&
           types[op.destination].tag == gs_value::BOOLEAN {
            if pc + 1 >= n { return gs_expression::MISUSE; }
            let a_base = op.a * lanes; let b_base = op.b * lanes; let d_base = op.destination * lanes;
            let tgt = pc + 1; let is_and = op.opcode == gs_expression::BOOLEAN_AND;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane];
                let ia = a_base + lane; let ib = b_base + lane;
                if !gs_batch::present(defined,ia) || !gs_batch::present(defined,ib) { return gs_expression::MISUSE; }
                let at = d_base + lane;
                let pa = gs_batch::present(valid,ia); let pb = gs_batch::present(valid,ib);
                let va = if pa { values[ia] } else { -1 }; let vb = if pb { values[ib] } else { -1 };
                if is_and {
                    if va == 0 || vb == 0 { values[at] = 0; mark(valid,at,true); }
                    else if va == 1 && vb == 1 { values[at] = 1; mark(valid,at,true); }
                    else { mark(valid,at,false); }
                } else {
                    if va == 1 || vb == 1 { values[at] = 1; mark(valid,at,true); }
                    else if va == 0 && vb == 0 { values[at] = 0; mark(valid,at,true); }
                    else { mark(valid,at,false); }
                }
                mark(defined,at,true);
                links[lane] = heads[tgt]; heads[tgt] = lane;
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        if op.opcode >= gs_expression::JUMP && op.opcode <= gs_expression::BRANCH_NOT_NULL {
            let code = op.opcode; let a_base = op.a * lanes;
            let fall = pc + 1; let jmp = op.target;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane];
                var take = code == gs_expression::JUMP;
                if !take {
                    let ia = a_base + lane;
                    if !gs_batch::present(defined,ia) { return gs_expression::MISUSE; }
                    let pa = gs_batch::present(valid,ia);
                    take = (code == gs_expression::BRANCH_TRUE && pa && values[ia] == 1) ||
                        (code == gs_expression::BRANCH_FALSE && pa && values[ia] == 0) ||
                        (code == gs_expression::BRANCH_NULL && !pa) ||
                        (code == gs_expression::BRANCH_NOT_NULL && pa);
                }
                let tgt = if take { jmp } else { fall };
                if tgt <= pc || tgt >= n { return gs_expression::MISUSE; }
                links[lane] = heads[tgt]; heads[tgt] = lane;
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        if op.opcode == gs_expression::COPY {
            if !gs_expression::same(types[op.a],types[op.destination]) { return gs_expression::TYPE; }
            if pc + 1 >= n { return gs_expression::MISUSE; }
            let a_base = op.a * lanes; let d_base = op.destination * lanes; let tgt = pc + 1;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane]; let ia = a_base + lane;
                if !gs_batch::present(defined,ia) { return gs_expression::MISUSE; }
                let at = d_base + lane; let pa = gs_batch::present(valid,ia);
                values[at] = if pa { values[ia] } else { 0 };
                mark(defined,at,true); mark(valid,at,pa);
                links[lane] = heads[tgt]; heads[tgt] = lane;
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        if op.opcode == gs_expression::RETURN {
            let a_base = op.a * lanes;
            var lane = heads[pc]; var cnt: u64 = 0;
            while lane >= 0 {
                let next = links[lane]; let ia = a_base + lane;
                if !gs_batch::present(defined,ia) { return gs_expression::MISUSE; }
                let pa = gs_batch::present(valid,ia);
                Emit(lane,gs_error::Code {},Cell { bits: if pa { values[ia] } else { 0 }, present: pa });
                lane = next; cnt += 1;
            }
            if !spend_chunks(meter,context,cnt,Poll) { return meter.status; }
            continue;
        }
        var lane = heads[pc];
        while lane >= 0 {
            if !gs_work::spend(meter,context,1,Poll) { return meter.status; }
            let next = links[lane];
            if (args >= 1 && !gs_batch::present(defined,op.a * lanes + lane)) || (args >= 2 && !gs_batch::present(defined,op.b * lanes + lane)) {
                return gs_expression::MISUSE;
            }
            let a = if args >= 1 { read_cell(values,valid,op.a * lanes + lane) } else { Cell {} };
            if op.opcode == gs_expression::RETURN {
                Emit(lane,gs_error::Code {},a);
                lane = next; continue;
            }
            var target = pc + 1;
            if op.opcode >= gs_expression::JUMP {
                let take = op.opcode == gs_expression::JUMP ||
                    (op.opcode == gs_expression::BRANCH_TRUE && a.present && a.bits == 1) ||
                    (op.opcode == gs_expression::BRANCH_FALSE && a.present && a.bits == 0) ||
                    (op.opcode == gs_expression::BRANCH_NULL && !a.present) ||
                    (op.opcode == gs_expression::BRANCH_NOT_NULL && a.present);
                if take { target = op.target; }
            } else {
                var cell = a;
                var descriptor = types[op.destination];
                if op.opcode == gs_expression::LOAD_CONSTANT {
                    let ordinal = spec.constants.start + op.index;
                    let constant = plan.constants[ordinal];
                    descriptor = constant.descriptor;
                    cell.present = !constant.is_null;
                    cell.bits = if gs_expression::bytes_type(descriptor.tag) { ~ordinal }
                        else if descriptor.tag == gs_value::DOUBLE { binary::bits_of_f64(constant.real) as! i64 } else { constant.integer };
                } else if op.opcode == gs_expression::LOAD_COLUMN {
                    let column = mapping[op.index];
                    if column < 0 || column >= columns.len { return gs_expression::MISUSE; }
                    let decoded = gs_batch::at(columns[column],physical(active,lane));
                    if decoded.status != 0 { return decoded.status; }
                    descriptor = decoded.value.descriptor;
                    cell.present = !decoded.value.is_null;
                    cell.bits = if gs_expression::bytes_type(descriptor.tag) { column } else { word(decoded.value) };
                } else if op.opcode == gs_expression::COPY { descriptor = types[op.a]; }
                else {
                    let row = physical(active,lane);
                    let left = value(input,row,types[op.a],a);
                    if left.status != 0 { return left.status; }
                    let right = if args == 2 { value(input,row,types[op.b],read_cell(values,valid,op.b * lanes + lane)) }
                        else { gs_value::ValueResult {} };
                    if right.status != 0 { return right.status; }
                    let result = if op.opcode == gs_expression::CAST {
                        let cast = gs_cast::cast_metered(left.value,op.descriptor,empty,meter,context,Poll);
                        gs_value::ValueResult { status: cast.status, value: cast.value, subcode: cast.subcode }
                    } else if op.opcode <= gs_expression::NEGATE { gs_expression::arithmetic(op,left.value,right.value) }
                        else { gs_expression::predicate(op.opcode,left.value,right.value,meter,context,Poll) };
                    if result.status == gs_expression::RANGE || result.status == gs_expression::TYPE {
                        Emit(lane,gs_error::Code { status: result.status, subcode: result.subcode },Cell {});
                        lane = next; continue;
                    }
                    if result.status != 0 { return result.status; }
                    descriptor = result.value.descriptor;
                    cell = Cell { bits: if gs_expression::bytes_type(descriptor.tag) { a.bits } else { word(result.value) },
                        present: !result.value.is_null };
                }
                if !gs_expression::same(descriptor,types[op.destination]) { return gs_expression::TYPE; }
                let at = op.destination * lanes + lane;
                values[at] = cell.bits;
                mark(defined,at,true); mark(valid,at,cell.present);
            }
            if target <= pc || target >= n { return gs_expression::MISUSE; }
            links[lane] = heads[target]; heads[target] = lane;
            lane = next;
        }
    }
    return 0;
}

// mapping maps local expression input IDs to physical source columns.
// Publish the selected source-order prefix before the first reached SQL
// fault; status is reserved for immediate execution errors.
struct Filtered { status: i32 = 0, rows: i64 = 0, fault: gs_error::Code = gs_error::Code {} }
fn can_select_fast_int(plan: const gs_relational::View&, spec: gs_relational::Expression,
    columns: const gs_batch::Vector[:], mapping: const i64[:], first: i64, lanes: i64) -> bool {
    let n = spec.instructions.count; let regs = spec.registers.count;
    if lanes < 1 || lanes > 128 || first < 0 || first > gs_batch::MAX_ROWS - lanes ||
       regs < 1 || regs > 16 || n < 1 || n > 48 ||
       mapping.len != spec.inputs.count { return false; }
    let types = plan.register_types[spec.registers.start..spec.registers.start + regs];
    for r in regs {
        let t = types[r].tag;
        if t != gs_value::BIGINT && t != gs_value::BOOLEAN { return false; }
    }
    for pc in n {
        let op = plan.instructions[spec.instructions.start + pc];
        let c = op.opcode;
        if c == gs_expression::LOAD_CONSTANT {
            if op.destination < 0 || op.destination >= regs || pc + 1 >= n ||
               op.index < 0 || op.index >= spec.constants.count { return false; }
            let ct = plan.constants[spec.constants.start + op.index].descriptor;
            if !gs_expression::same(ct,types[op.destination]) { return false; }
        } else if c == gs_expression::LOAD_COLUMN {
            if op.destination < 0 || op.destination >= regs || pc + 1 >= n ||
               op.index < 0 || op.index >= spec.inputs.count { return false; }
            let col = mapping[op.index];
            if col < 0 || col >= columns.len { return false; }
            if !gs_expression::same(columns[col].descriptor,types[op.destination]) { return false; }
        } else if c >= gs_expression::EQUAL && c <= gs_expression::GREATER_EQUAL {
            if op.a < 0 || op.a >= regs || op.b < 0 || op.b >= regs || op.destination < 0 || op.destination >= regs || pc + 1 >= n { return false; }
            if types[op.a].tag != gs_value::BIGINT || types[op.b].tag != gs_value::BIGINT || types[op.destination].tag != gs_value::BOOLEAN { return false; }
        } else if c == gs_expression::BOOLEAN_AND || c == gs_expression::BOOLEAN_OR {
            if op.a < 0 || op.a >= regs || op.b < 0 || op.b >= regs || op.destination < 0 || op.destination >= regs || pc + 1 >= n { return false; }
            if types[op.a].tag != gs_value::BOOLEAN || types[op.b].tag != gs_value::BOOLEAN || types[op.destination].tag != gs_value::BOOLEAN { return false; }
        } else if c == gs_expression::BOOLEAN_NOT {
            if op.a < 0 || op.a >= regs || op.destination < 0 || op.destination >= regs || pc + 1 >= n { return false; }
            if types[op.a].tag != gs_value::BOOLEAN || types[op.destination].tag != gs_value::BOOLEAN { return false; }
        } else if c >= gs_expression::JUMP && c <= gs_expression::BRANCH_NOT_NULL {
            if c != gs_expression::JUMP && (op.a < 0 || op.a >= regs) { return false; }
            if op.target <= pc || op.target >= n { return false; }
            if c != gs_expression::JUMP && pc + 1 >= n { return false; }
        } else if c == gs_expression::COPY {
            if op.a < 0 || op.a >= regs || op.destination < 0 || op.destination >= regs || pc + 1 >= n { return false; }
            if !gs_expression::same(types[op.a],types[op.destination]) { return false; }
        } else if c == gs_expression::RETURN {
            if op.a < 0 || op.a >= regs || types[op.a].tag != gs_value::BOOLEAN { return false; }
        } else { return false; }
    }
    return true;
}
fn select_fast_int_buf<C,Poll>(plan: const gs_relational::View&, spec: gs_relational::Expression,
    columns: const gs_batch::Vector[:], mapping: const i64[:], first: i64, lanes: i64,
    selected: i64[:], rval: i64[:], rpres: u8[:], meter: gs_work::Meter&, context: C&,
    all_nonnull: bool = false) -> Filtered {
    let n = spec.instructions.count;
    let regs = spec.registers.count;
    var pc_of: u8[128] = [0;128];
    var active_idx: u8[128] = [0;128];
    var result_flags: u8[128] = [0;128];
    var reg_nonnull: bool[16] = [false;16];
    var reg_is_const: bool[16] = [false;16];
    var reg_cval: i64[16] = [0;16];
    var reg_cpres: u8[16] = [0;16];
    var dense_pc: i64 = 0; // >= 0 means ALL lanes 0..lanes-1 are together at dense_pc
    var total_work: u64 = (n + lanes) as u64;
    fn materialize_reg(reg: i64) {
        let rb = reg * 128;
        if reg_is_const[reg] {
            let cv = reg_cval[reg]; let cp = reg_cpres[reg];
            for i in lanes { rval[rb + i] = cv; rpres[rb + i] = cp; }
            reg_is_const[reg] = false;
        } else if reg_nonnull[reg] {
            for i in lanes { rpres[rb + i] = 1; }
        }
    }
    for pc in n {
        if dense_pc >= 0 {
            if pc != dense_pc { continue; }
            let op = plan.instructions[spec.instructions.start + pc];
            let c = op.opcode;
            total_work += (1 + lanes) as u64;
            if c == gs_expression::LOAD_CONSTANT {
                let constant = plan.constants[spec.constants.start + op.index];
                let d = op.destination;
                reg_is_const[d] = true;
                reg_cval[d] = constant.integer;
                reg_cpres[d] = if constant.is_null { 0 } else { 1 };
                reg_nonnull[d] = !constant.is_null;
                dense_pc = pc + 1;
            } else if c == gs_expression::LOAD_COLUMN {
                let col .= columns[mapping[op.index]];
                if first + lanes > col.rows { return Filtered { status: gs_expression::MISUSE }; }
                let d = op.destination; let db = d * 128;
                reg_is_const[d] = false;
                let src = col.integers;
                if all_nonnull {
                    reg_nonnull[d] = true;
                    for i in lanes { rval[db + i] = src[first + i]; }
                } else {
                    reg_nonnull[d] = false;
                    let vbits = col.validity;
                    for i in lanes {
                        let phys = first + i;
                        let p: u8 = if (vbits[phys / 8] & (1 as u8 << (phys % 8))) != 0 { 1 } else { 0 };
                        rpres[db + i] = p;
                        rval[db + i] = if p != 0 { src[phys] } else { 0 };
                    }
                }
                dense_pc = pc + 1;
            } else if c >= gs_expression::EQUAL && c <= gs_expression::GREATER_EQUAL {
                let a = op.a; let b = op.b; let d = op.destination;
                let ab = a * 128; let bb = b * 128; let db = d * 128;
                if reg_is_const[a] && reg_is_const[b] {
                    reg_is_const[d] = true;
                    let p = reg_cpres[a] & reg_cpres[b];
                    reg_cpres[d] = p; reg_nonnull[d] = p != 0;
                    let va = reg_cval[a]; let vb = reg_cval[b];
                    let res = if c == gs_expression::EQUAL { va == vb }
                        else if c == gs_expression::NOT_EQUAL { va != vb }
                        else if c == gs_expression::LESS { va < vb }
                        else if c == gs_expression::LESS_EQUAL { va <= vb }
                        else if c == gs_expression::GREATER { va > vb }
                        else { va >= vb };
                    reg_cval[d] = if res { 1 } else { 0 };
                } else if !reg_is_const[a] && reg_is_const[b] && reg_nonnull[a] && reg_nonnull[b] {
                    reg_is_const[d] = false; reg_nonnull[d] = true;
                    let vb = reg_cval[b];
                    if c == gs_expression::EQUAL {
                        for i in lanes { rval[db + i] = if rval[ab + i] == vb { 1 } else { 0 }; }
                    } else if c == gs_expression::NOT_EQUAL {
                        for i in lanes { rval[db + i] = if rval[ab + i] != vb { 1 } else { 0 }; }
                    } else if c == gs_expression::LESS {
                        for i in lanes { rval[db + i] = if rval[ab + i] < vb { 1 } else { 0 }; }
                    } else if c == gs_expression::LESS_EQUAL {
                        for i in lanes { rval[db + i] = if rval[ab + i] <= vb { 1 } else { 0 }; }
                    } else if c == gs_expression::GREATER {
                        for i in lanes { rval[db + i] = if rval[ab + i] > vb { 1 } else { 0 }; }
                    } else {
                        for i in lanes { rval[db + i] = if rval[ab + i] >= vb { 1 } else { 0 }; }
                    }
                } else {
                    if reg_is_const[a] { materialize_reg(a); }
                    if reg_is_const[b] { materialize_reg(b); }
                    reg_is_const[d] = false;
                    let both_nn = reg_nonnull[a] && reg_nonnull[b];
                    reg_nonnull[d] = both_nn;
                    if both_nn {
                        if c == gs_expression::EQUAL {
                            for i in lanes { rval[db + i] = if rval[ab + i] == rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::NOT_EQUAL {
                            for i in lanes { rval[db + i] = if rval[ab + i] != rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::LESS {
                            for i in lanes { rval[db + i] = if rval[ab + i] < rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::LESS_EQUAL {
                            for i in lanes { rval[db + i] = if rval[ab + i] <= rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::GREATER {
                            for i in lanes { rval[db + i] = if rval[ab + i] > rval[bb + i] { 1 } else { 0 }; }
                        } else {
                            for i in lanes { rval[db + i] = if rval[ab + i] >= rval[bb + i] { 1 } else { 0 }; }
                        }
                    } else {
                        if reg_nonnull[a] { for i in lanes { rpres[ab + i] = 1; } }
                        if reg_nonnull[b] { for i in lanes { rpres[bb + i] = 1; } }
                        if c == gs_expression::EQUAL {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] == rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::NOT_EQUAL {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] != rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::LESS {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] < rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::LESS_EQUAL {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] <= rval[bb + i] { 1 } else { 0 }; }
                        } else if c == gs_expression::GREATER {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] > rval[bb + i] { 1 } else { 0 }; }
                        } else {
                            for i in lanes { rpres[db + i] = rpres[ab + i] & rpres[bb + i]; rval[db + i] = if rval[ab + i] >= rval[bb + i] { 1 } else { 0 }; }
                        }
                    }
                }
                dense_pc = pc + 1;
            } else if c == gs_expression::BOOLEAN_OR {
                let a = op.a; let b = op.b; let d = op.destination;
                let ab = a * 128; let bb = b * 128; let db = d * 128;
                if reg_nonnull[a] && reg_nonnull[b] && !reg_is_const[a] && !reg_is_const[b] {
                    reg_is_const[d] = false; reg_nonnull[d] = true;
                    for i in lanes { rval[db + i] = rval[ab + i] | rval[bb + i]; }
                } else {
                    if reg_is_const[a] { materialize_reg(a); }
                    if reg_is_const[b] { materialize_reg(b); }
                    if reg_nonnull[a] { for i in lanes { rpres[ab + i] = 1; } }
                    if reg_nonnull[b] { for i in lanes { rpres[bb + i] = 1; } }
                    reg_is_const[d] = false; reg_nonnull[d] = false;
                    for i in lanes {
                        let pa = rpres[ab + i]; let pb = rpres[bb + i];
                        let va = if pa != 0 { rval[ab + i] } else { -1 };
                        let vb = if pb != 0 { rval[bb + i] } else { -1 };
                        if va == 1 || vb == 1 { rval[db + i] = 1; rpres[db + i] = 1; }
                        else if va == 0 && vb == 0 { rval[db + i] = 0; rpres[db + i] = 1; }
                        else { rval[db + i] = 0; rpres[db + i] = 0; }
                    }
                }
                dense_pc = pc + 1;
            } else if c == gs_expression::BOOLEAN_AND {
                let a = op.a; let b = op.b; let d = op.destination;
                let ab = a * 128; let bb = b * 128; let db = d * 128;
                if reg_nonnull[a] && reg_nonnull[b] && !reg_is_const[a] && !reg_is_const[b] {
                    reg_is_const[d] = false; reg_nonnull[d] = true;
                    for i in lanes { rval[db + i] = rval[ab + i] & rval[bb + i]; }
                } else {
                    if reg_is_const[a] { materialize_reg(a); }
                    if reg_is_const[b] { materialize_reg(b); }
                    if reg_nonnull[a] { for i in lanes { rpres[ab + i] = 1; } }
                    if reg_nonnull[b] { for i in lanes { rpres[bb + i] = 1; } }
                    reg_is_const[d] = false; reg_nonnull[d] = false;
                    for i in lanes {
                        let pa = rpres[ab + i]; let pb = rpres[bb + i];
                        let va = if pa != 0 { rval[ab + i] } else { -1 };
                        let vb = if pb != 0 { rval[bb + i] } else { -1 };
                        if va == 0 || vb == 0 { rval[db + i] = 0; rpres[db + i] = 1; }
                        else if va == 1 && vb == 1 { rval[db + i] = 1; rpres[db + i] = 1; }
                        else { rval[db + i] = 0; rpres[db + i] = 0; }
                    }
                }
                dense_pc = pc + 1;
            } else if c == gs_expression::BOOLEAN_NOT {
                let a = op.a; let d = op.destination;
                let ab = a * 128; let db = d * 128;
                if reg_is_const[a] {
                    reg_is_const[d] = true; reg_cpres[d] = reg_cpres[a]; reg_nonnull[d] = reg_nonnull[a];
                    reg_cval[d] = if reg_cpres[a] != 0 && reg_cval[a] == 0 { 1 } else { 0 };
                } else if reg_nonnull[a] {
                    reg_is_const[d] = false; reg_nonnull[d] = true;
                    for i in lanes { rval[db + i] = 1 - rval[ab + i]; }
                } else {
                    reg_is_const[d] = false; reg_nonnull[d] = false;
                    for i in lanes {
                        let p = rpres[ab + i];
                        rpres[db + i] = p;
                        rval[db + i] = if p != 0 && rval[ab + i] == 0 { 1 } else { 0 };
                    }
                }
                dense_pc = pc + 1;
            } else if c == gs_expression::COPY {
                let a = op.a; let d = op.destination;
                if reg_is_const[a] {
                    reg_is_const[d] = true; reg_cval[d] = reg_cval[a]; reg_cpres[d] = reg_cpres[a]; reg_nonnull[d] = reg_nonnull[a];
                } else {
                    reg_is_const[d] = false; reg_nonnull[d] = reg_nonnull[a];
                    let ab = a * 128; let db = d * 128;
                    if reg_nonnull[a] {
                        for i in lanes { rval[db + i] = rval[ab + i]; }
                    } else {
                        for i in lanes { rval[db + i] = rval[ab + i]; rpres[db + i] = rpres[ab + i]; }
                    }
                }
                dense_pc = pc + 1;
            } else if c == gs_expression::JUMP {
                dense_pc = op.target;
            } else if c >= gs_expression::BRANCH_TRUE && c <= gs_expression::BRANCH_NOT_NULL {
                let a = op.a; let ab = a * 128; let fall = (pc + 1) as u8; let jmp = op.target as u8;
                var taken: i64 = 0;
                if reg_is_const[a] {
                    let p = reg_cpres[a] != 0; let v = reg_cval[a];
                    let t = (c == gs_expression::BRANCH_TRUE && p && v == 1) ||
                        (c == gs_expression::BRANCH_FALSE && p && v == 0) ||
                        (c == gs_expression::BRANCH_NULL && !p) ||
                        (c == gs_expression::BRANCH_NOT_NULL && p);
                    dense_pc = if t { op.target } else { pc + 1 };
                    continue;
                }
                if reg_nonnull[a] {
                    if c == gs_expression::BRANCH_TRUE {
                        for i in lanes {
                            let t = rval[ab + i] == 1;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    } else if c == gs_expression::BRANCH_FALSE {
                        for i in lanes {
                            let t = rval[ab + i] == 0;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    } else if c == gs_expression::BRANCH_NULL {
                        taken = 0;
                    } else {
                        taken = lanes;
                    }
                } else {
                    if c == gs_expression::BRANCH_TRUE {
                        for i in lanes {
                            let t = rpres[ab + i] != 0 && rval[ab + i] == 1;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    } else if c == gs_expression::BRANCH_FALSE {
                        for i in lanes {
                            let t = rpres[ab + i] != 0 && rval[ab + i] == 0;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    } else if c == gs_expression::BRANCH_NULL {
                        for i in lanes {
                            let t = rpres[ab + i] == 0;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    } else {
                        for i in lanes {
                            let t = rpres[ab + i] != 0;
                            pc_of[i] = if t { jmp } else { fall };
                            if t { taken += 1; }
                        }
                    }
                }
                if taken == lanes { dense_pc = op.target; }
                else if taken == 0 { dense_pc = pc + 1; }
                else {
                    // Transitioning to split-lane mode: materialize deferred const/nonnull regs.
                    for r in regs { materialize_reg(r); }
                    dense_pc = -1;
                }
            } else {
                // RETURN with all lanes dense!
                if !spend_chunks(meter,context,total_work,Poll) { return Filtered { status: meter.status }; }
                let a = op.a;
                if reg_is_const[a] {
                    if reg_cpres[a] != 0 && reg_cval[a] == 1 {
                        for i in lanes { selected[i] = first + i; }
                        return Filtered { rows: lanes };
                    }
                    return Filtered { rows: 0 };
                }
                let ab = a * 128;
                var kept: i64 = 0;
                if reg_nonnull[a] {
                    for i in lanes {
                        if rval[ab + i] == 1 { selected[kept] = first + i; kept += 1; }
                    }
                } else {
                    for i in lanes {
                        if rpres[ab + i] != 0 && rval[ab + i] == 1 { selected[kept] = first + i; kept += 1; }
                    }
                }
                return Filtered { rows: kept };
            }
            continue;
        }
        // Split-lane mode: gather active lanes at this pc.
        var cnt: i64 = 0;
        let cur_u8 = pc as u8;
        for i in lanes { if pc_of[i] == cur_u8 { active_idx[cnt] = i as u8; cnt += 1; } }
        if cnt == 0 { continue; }
        let op = plan.instructions[spec.instructions.start + pc];
        let c = op.opcode;
        total_work += (1 + cnt) as u64;
        if c == gs_expression::LOAD_CONSTANT {
            let constant = plan.constants[spec.constants.start + op.index];
            let cv = constant.integer; let cp: u8 = if constant.is_null { 0 } else { 1 };
            let db = op.destination * 128; let nxt = (pc + 1) as u8;
            for k in cnt { let i = active_idx[k] as i64; rval[db + i] = cv; rpres[db + i] = cp; pc_of[i] = nxt; }
        } else if c == gs_expression::LOAD_COLUMN {
            let col .= columns[mapping[op.index]];
            if first + lanes > col.rows { return Filtered { status: gs_expression::MISUSE }; }
            let db = op.destination * 128; let nxt = (pc + 1) as u8;
            let src = col.integers; let vbits = col.validity;
            for k in cnt {
                let i = active_idx[k] as i64; let phys = first + i;
                let p: u8 = if (vbits[phys / 8] & (1 as u8 << (phys % 8))) != 0 { 1 } else { 0 };
                rpres[db + i] = p; rval[db + i] = if p != 0 { src[phys] } else { 0 }; pc_of[i] = nxt;
            }
        } else if c >= gs_expression::EQUAL && c <= gs_expression::GREATER_EQUAL {
            let ab = op.a * 128; let bb = op.b * 128; let db = op.destination * 128; let nxt = (pc + 1) as u8;
            for k in cnt {
                let i = active_idx[k] as i64;
                let p = rpres[ab + i] & rpres[bb + i]; rpres[db + i] = p;
                let va = rval[ab + i]; let vb = rval[bb + i];
                let res = if c == gs_expression::EQUAL { va == vb }
                    else if c == gs_expression::NOT_EQUAL { va != vb }
                    else if c == gs_expression::LESS { va < vb }
                    else if c == gs_expression::LESS_EQUAL { va <= vb }
                    else if c == gs_expression::GREATER { va > vb }
                    else { va >= vb };
                rval[db + i] = if res { 1 } else { 0 }; pc_of[i] = nxt;
            }
        } else if c == gs_expression::BOOLEAN_OR || c == gs_expression::BOOLEAN_AND {
            let ab = op.a * 128; let bb = op.b * 128; let db = op.destination * 128; let nxt = (pc + 1) as u8;
            let is_and = c == gs_expression::BOOLEAN_AND;
            for k in cnt {
                let i = active_idx[k] as i64;
                let va = if rpres[ab + i] != 0 { rval[ab + i] } else { -1 };
                let vb = if rpres[bb + i] != 0 { rval[bb + i] } else { -1 };
                if is_and {
                    if va == 0 || vb == 0 { rval[db + i] = 0; rpres[db + i] = 1; }
                    else if va == 1 && vb == 1 { rval[db + i] = 1; rpres[db + i] = 1; }
                    else { rval[db + i] = 0; rpres[db + i] = 0; }
                } else {
                    if va == 1 || vb == 1 { rval[db + i] = 1; rpres[db + i] = 1; }
                    else if va == 0 && vb == 0 { rval[db + i] = 0; rpres[db + i] = 1; }
                    else { rval[db + i] = 0; rpres[db + i] = 0; }
                }
                pc_of[i] = nxt;
            }
        } else if c == gs_expression::BOOLEAN_NOT {
            let ab = op.a * 128; let db = op.destination * 128; let nxt = (pc + 1) as u8;
            for k in cnt {
                let i = active_idx[k] as i64; let p = rpres[ab + i];
                rpres[db + i] = p; rval[db + i] = if p != 0 && rval[ab + i] == 0 { 1 } else { 0 }; pc_of[i] = nxt;
            }
        } else if c == gs_expression::COPY {
            let ab = op.a * 128; let db = op.destination * 128; let nxt = (pc + 1) as u8;
            for k in cnt { let i = active_idx[k] as i64; rval[db + i] = rval[ab + i]; rpres[db + i] = rpres[ab + i]; pc_of[i] = nxt; }
        } else if c == gs_expression::JUMP {
            let jmp = op.target as u8;
            for k in cnt { pc_of[active_idx[k] as i64] = jmp; }
        } else if c >= gs_expression::BRANCH_TRUE && c <= gs_expression::BRANCH_NOT_NULL {
            let ab = op.a * 128; let fall = (pc + 1) as u8; let jmp = op.target as u8;
            for k in cnt {
                let i = active_idx[k] as i64; let p = rpres[ab + i] != 0;
                let t = (c == gs_expression::BRANCH_TRUE && p && rval[ab + i] == 1) ||
                    (c == gs_expression::BRANCH_FALSE && p && rval[ab + i] == 0) ||
                    (c == gs_expression::BRANCH_NULL && !p) ||
                    (c == gs_expression::BRANCH_NOT_NULL && p);
                pc_of[i] = if t { jmp } else { fall };
            }
        } else {
            let ab = op.a * 128;
            for k in cnt {
                let i = active_idx[k] as i64;
                result_flags[i] = if rpres[ab + i] != 0 && rval[ab + i] == 1 { 1 } else { 0 };
                pc_of[i] = 255;
            }
        }
    }
    if !spend_chunks(meter,context,total_work,Poll) { return Filtered { status: meter.status }; }
    var kept: i64 = 0;
    for i in lanes {
        if result_flags[i] != 0 { selected[kept] = first + i; kept += 1; }
    }
    return Filtered { rows: kept };
}
fn select_metered<C,Poll>(plan: const gs_relational::View&, spec: gs_relational::Expression,
    columns: const gs_batch::Vector[:], mapping: const i64[:], first: i64, lanes: i64,
    selected: i64[:], scratch: i64[:], bitmaps: u8[:], meter: gs_work::Meter&, context: C&) -> Filtered {
    if lanes < 1 || lanes > selected.len || spec.descriptor.tag != gs_value::BOOLEAN {
        return Filtered { status: gs_expression::MISUSE };
    }
    if can_select_fast_int(plan,spec,columns,mapping,first,lanes) &&
       scratch.len >= spec.registers.count * 128 {
        var rpres: u8[2048] = [0;2048];
        return select_fast_int_buf(plan,spec,columns,mapping,first,lanes,selected,scratch,rpres,meter,context,Poll);
    }
    var first_fault = lanes;
    var fault = gs_error::Code {};
    fn keep(lane: i64, error: gs_error::Code, cell: Cell) {
        if error.status != 0 && lane < first_fault { first_fault = lane; fault = error; }
        selected[lane] = if error.status == 0 && cell.present && cell.bits == 1 { first + lane } else { NO_MATCH };
    }
    let evaluated = execute_metered(plan,spec,columns,mapping,Lanes { first: first, count: lanes },
        scratch,bitmaps,meter,context,keep,Poll);
    if evaluated != 0 { return Filtered { status: evaluated }; }
    if first_fault > 0 && !spend_chunks(meter,context,first_fault as u64,Poll) { return Filtered { status: meter.status }; }
    var kept: i64 = 0;
    for lane in first_fault {
        let outcome = selected[lane];
        if outcome != NO_MATCH { selected[kept] = outcome; kept += 1; }
    }
    return Filtered { rows: kept, fault: fault };
}
