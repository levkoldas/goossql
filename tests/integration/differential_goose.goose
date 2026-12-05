import binary;
import os;
import goossql from "../../src";
import goossql.api;

fn hex(bytes: const u8[:]) {
    let digits = "0123456789abcdef";
    var chunk: u8[512] = [0;512];
    var offset: i64 = 0;
    while offset < bytes.len {
        let count = min(chunk.len / 2,bytes.len - offset);
        for i in count {
            let byte = bytes[offset + i];
            chunk[2 * i] = digits[byte >> 4]; chunk[2 * i + 1] = digits[byte & 15];
        }
        write_stdout(chunk[..count * 2]); offset += count;
    }
}

fn main() {
    assert(goossql::init().status == goossql::OK);
    let opened = goossql::open_memory(); assert(opened.status == goossql::OK);
    var c = opened.connection;
    var query: i64 = 0;
    var empty: u8[0] = [];
    var bytes: u8[>..] = [];
    let argv = args();
    var a: i64 = 1;
    while a < argv.len {
        let prepare_error = argv[a] == "--observe-prepare-error";
        let observe_error = prepare_error || argv[a] == "--observe-error";
        if observe_error { a += 1; assert(a < argv.len); }
        let sql = argv[a]; a += 1;
        let prepared = goossql::prepare(c,sql);
        var s = prepared.statement;
        if observe_error {
            var status = prepared.status;
            var error = goossql::Error {};
            if prepare_error {
                assert(s.token.object_id == 0);
                error = goossql::error_info(c);
            } else {
                assert(status == goossql::OK);
                status = goossql::step(s);
                error = goossql::error_info(s);
                assert(goossql::finalize(s).status == goossql::OK);
            }
            assert(status != goossql::ROW && status != goossql::DONE && status != goossql::OK && error.status == status);
            write_stdout(str("E\t",status,"\t",error.subcode,"\t",error.phase,"\t",error.effect,"\t",
                error.cleanup_status,"\t",error.rollback_status,"\t",error.restore_status,"\n"));
            continue;
        }
        assert(prepared.status == goossql::OK);
        let columns = goossql::column_count(s); assert(columns.status == goossql::OK);
        if columns.count != 0 {
            write_stdout(str("Q\t",query,"\n")); query += 1;
            for index in columns.count as i64 {
                let info = goossql::column_metadata(s,index,empty); assert(info.status == goossql::OK);
                let t = info.descriptor;
                write_stdout(str("C\t",t.tag,"\t",t.precision,"\t",t.scale,"\t\n"));
            }
        }
        var status = goossql::step(s);
        while status == goossql::ROW {
            assert(columns.count != 0); write_stdout("R");
            for index in columns.count as i64 {
                let cell = goossql::column(s,index); assert(cell.status == goossql::OK);
                if cell.is_null { write_stdout("\tN"); }
                else if cell.descriptor.tag == goossql::TEXT || cell.descriptor.tag == goossql::BLOB {
                    bytes.resize(cell.bytes,0);
                    assert(goossql::column(s,index,bytes).status == goossql::OK);
                    write_stdout("\tX"); hex(bytes);
                } else if cell.descriptor.tag == goossql::DOUBLE {
                    let bits = binary::bits_of_f64(cell.real);
                    var encoded: u8[8] = [0;8];
                    for byte in 8 { encoded[byte] = ((bits >> (8 * (7 - byte))) & 255) as u8; }
                    write_stdout("\tF"); hex(encoded);
                } else {
                    assert(cell.descriptor.tag == goossql::BIGINT || cell.descriptor.tag == goossql::BOOLEAN ||
                        cell.descriptor.tag == goossql::DECIMAL || cell.descriptor.tag == goossql::DATE ||
                        cell.descriptor.tag == goossql::TIMESTAMP);
                    write_stdout(str("\tI",cell.integer));
                }
            }
            write_stdout("\n"); status = goossql::step(s);
        }
        assert(status == goossql::DONE && goossql::finalize(s).status == goossql::OK);
    }
    assert(goossql::close(c).status == goossql::OK && goossql::shutdown().status == goossql::OK);
    flush_stdout();
}
