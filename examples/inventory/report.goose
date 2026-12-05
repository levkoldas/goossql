import os;
import goossql from "../../src";
import goossql.api;

const queries = [
    "SELECT id,sku,stock,initial_stock,price_cents,active,category FROM products ORDER BY id",
    "SELECT id,operation_uuid,product_id,quantity,unit_price_cents,total,note,receipt FROM orders ORDER BY id",
    "SELECT id,order_id,product_id,delta,operation_uuid FROM stock_movements ORDER BY id",
    "SELECT o.id,p.sku,o.total,SUM(o.total) OVER (PARTITION BY p.category ORDER BY o.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_total FROM orders o JOIN products p ON p.id=o.product_id ORDER BY o.id"
];

fn hex(bytes: const u8[:]) {
    let digits = "0123456789abcdef";
    var buffer: u8[512] = [0;512];
    var offset: i64 = 0;
    while offset < bytes.len {
        let count = min(buffer.len / 2,bytes.len - offset);
        for i in count {
            let byte = bytes[offset + i];
            buffer[2 * i] = digits[byte >> 4]; buffer[2 * i + 1] = digits[byte & 15];
        }
        write_stdout(buffer[..count * 2]); offset += count;
    }
}

fn report(connection: goossql::Connection) {
    var empty: u8[0] = [];
    var buffer: u8[>..] = [];
    for q in queries.len {
        let prepared = goossql::prepare(connection,queries[q]); assert(prepared.status == goossql::OK);
        var statement = prepared.statement;
        let count = goossql::column_count(statement); assert(count.status == goossql::OK);
        write_stdout(str("Q\t",q,"\n"));
        for i in count.count as i64 {
            let column = goossql::column_metadata(statement,i,empty); assert(column.status == goossql::OK);
            let type_info = column.descriptor;
            write_stdout(str("C\t",type_info.tag,"\t",type_info.precision,"\t",type_info.scale,"\t"));
            buffer.resize(column.name_bytes,0);
            assert(goossql::column_metadata(statement,i,buffer).status == goossql::OK);
            hex(buffer); write_stdout("\n");
        }
        var status = goossql::step(statement);
        while status == goossql::ROW {
            write_stdout("R");
            for i in count.count as i64 {
                let value = goossql::column(statement,i,empty); assert(value.status == goossql::OK);
                if value.is_null { write_stdout("\tN"); }
                else if value.descriptor.tag == goossql::TEXT || value.descriptor.tag == goossql::BLOB {
                    buffer.resize(value.bytes,0);
                    assert(goossql::column(statement,i,buffer).status == goossql::OK);
                    write_stdout("\tX"); hex(buffer);
                } else {
                    assert(value.descriptor.tag == goossql::BOOLEAN || value.descriptor.tag == goossql::BIGINT);
                    write_stdout(str("\tI",value.integer));
                }
            }
            write_stdout("\n");
            status = goossql::step(statement);
        }
        assert(status == goossql::DONE);
        assert(goossql::finalize(statement).status == goossql::OK);
    }
    flush_stdout();
}

fn seed(connection: goossql::Connection) {
    let statements = [
        "CREATE TABLE products(id BIGINT PRIMARY KEY, sku TEXT, stock BIGINT, initial_stock BIGINT, price_cents BIGINT, active BOOLEAN, attrs TEXT, category TEXT GENERATED ALWAYS AS(JSON_VALUE_TEXT(attrs,'/category')) STORED)",
        "CREATE TABLE orders(id BIGINT PRIMARY KEY, operation_uuid TEXT UNIQUE, product_id BIGINT, quantity BIGINT, unit_price_cents BIGINT, total BIGINT GENERATED ALWAYS AS(quantity*unit_price_cents) STORED, note TEXT, receipt BLOB)",
        "CREATE TABLE stock_movements(id BIGINT PRIMARY KEY, order_id BIGINT, product_id BIGINT, delta BIGINT, operation_uuid TEXT)",
        "INSERT INTO products(id,sku,stock,initial_stock,price_cents,active,attrs) VALUES(1,'widget',98,100,1251,TRUE,'{\"category\":\"hardware\"}'),(2,'cable',50,50,201,FALSE,'{\"category\":\"electrical\"}'),(20,'repair',9,10,300,TRUE,'{\"category\":\"repair\"}')",
        "INSERT INTO orders(id,operation_uuid,product_id,quantity,unit_price_cents,note,receipt) VALUES(1,'00000000-0000-0000-0000-000000000001',1,2,1250,NULL,UNHEX('00ff')),(20,'00000000-0000-0000-0000-000000000020',20,1,300,NULL,NULL)",
        "INSERT INTO stock_movements VALUES(1,1,1,-2,'00000000-0000-0000-0000-000000000001'),(20,20,20,-1,'00000000-0000-0000-0000-000000000020')"
    ];
    for sql in statements {
        let prepared = goossql::prepare(connection,sql); assert(prepared.status == goossql::OK);
        var statement = prepared.statement;
        assert(goossql::execute(statement).status == goossql::OK);
        assert(goossql::finalize(statement).status == goossql::OK);
    }
}

fn open_report() -> goossql::ConnectionResult {
    var path: u8[>..] = [];
    assert(env("INVENTORY_DATABASE",path) && path.len != 0);
    var separator: i64 = -1;
    for i in path.len { if path[i] == '/' || path[i] == '\\' { separator = i; } }
    let directory = if separator < 0 { "." } else { path[..separator + 1] };
    return goossql::open_at(directory,path[separator + 1..],goossql::OpenOptions { readonly: true });
}

fn main() {
    let argv = args();
    let memory = argv.len == 2 && argv[1] == "--memory";
    assert(memory || argv.len == 1);
    assert(goossql::init().status == goossql::OK);
    let opened = if memory { goossql::open_memory() } else { open_report() };
    assert(opened.status == goossql::OK);
    var connection = opened.connection;
    if memory { seed(connection); }
    report(connection);
    assert(goossql::close(connection).status == goossql::OK);
    assert(goossql::shutdown().status == goossql::OK);
}
