import .engine_query;
import .engine_mutation;
import .engine_schema_prepare;
import .engine_ddl;
import .analyze;
import .explain;
namespace gs_engine_administration;

// PDF §§21,24: ANALYZE is transactional; EXPLAIN is metadata-only. In the
// grammar EXPLAIN ANALYZE t explains an ANALYZE statement, never executes it.
// Preparation borrows admitted AST/compiler roots, retaining only immutable
// handles and fixed metadata. No source/provider port participates here.
struct Result { status: i32 = 0, cleanup_status: i32 = 0, subcode: u32 = 0, object: u64 = 0, constraint: u64 = 0, row: u64 = 0, statistics_generation: u64 = 0 }
fn retain(result: Result&, status: i32) {
    if status == 0 { return; }
    if result.status == 0 { result.status = status; } else if result.cleanup_status == 0 { result.cleanup_status = status; }
}
fn diagnostic(status: i32) -> gs_binder::Diagnostic { return gs_binder::Diagnostic { status: status }; }
fn resolve_analyze(h: gs_statement_pool::Handle, sql: const u8[:], syntax: const gs_parser::Ast&, node: i64) -> gs_binder::Diagnostic {
    let s .= gs_engine_runtime::statements.contexts[h.index];
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache); let named = gs_schema_binding::child(syntax,node,0);
    s.administration_target = 0; var count: i64 = 0;
    if named >= 0 {
        var name: u8[1024] = [0;1024];
        let length, decoded = gs_schema_binding::name_metered(sql,syntax,named,name,s.work,s.polling,gs_polling::poll);
        if decoded != 0 { return diagnostic(decoded); }
        let found = gs_catalog::resolve_name_metered(schema,gs_catalog::Name { bytes: name[..length],
            quoted: syntax.tokens[syntax.nodes[named].token].kind == gs_lexer::QUOTED_IDENTIFIER },gs_catalog::TABLE,0,s.work,s.polling,gs_polling::poll);
        if found.status != 0 { return diagnostic(found.status); }
        s.administration_target = found.id; count = 1;
    } else {
        // All stable IDs are already resolved in this validated epoch. No name
        // is resolved at execute; a schema-epoch change invalidates this set.
        for entry in schema.entries {
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return diagnostic(s.work.status); }
            if entry.kind == gs_catalog::TABLE { count += 1; }
        }
    }
    s.explain_metadata.object = s.administration_target; s.explain_metadata.target_count = count;
    return diagnostic(0);
}
fn prepare_parsed(h: gs_statement_pool::Handle, sql: const u8[:], hosts: const gs_query_catalog::Hosts&,
    syntax: gs_parser::Ast&, workspace: gs_query_compile::Workspace&, scalar: gs_binder::Plan&, plan: gs_relational::Plan&,
    lease: gs_host::Lease, options: gs_query_compile::Options = gs_query_compile::Options {}) -> gs_binder::Diagnostic {
    let i = gs_engine_query::statement_index(h); if i < 0 { return diagnostic(gs_memory::MISUSE); }
    let s .= gs_engine_runtime::statements.contexts[i]; let outer = syntax.statement;
    if s.state != gs_statement_pool::PREPARED || gs_statement_pool::children(s) || outer < 0 || outer >= syntax.nodes.len ||
       !gs_memory::same(lease.owner,h.owner) || lease.category != gs_memory::METADATA ||
       !gs_host::lease_valid(gs_engine_runtime::broker,lease,gs_parser::storage_bytes(syntax)) ||
       sql.len < 1 || sql.len > options.parse.sql_bytes { return diagnostic(gs_memory::MISUSE); }
    let outer_kind = syntax.nodes[outer].kind;
    if outer_kind != gs_parser::ANALYZE && outer_kind != gs_parser::EXPLAIN { return diagnostic(gs_memory::MISUSE); }
    var status = gs_engine_query::ensure_hosts(s.connection); if status != 0 { return diagnostic(status); }
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if !c.session.initialized || !c.cache.valid || c.session.visibility_dirty { return diagnostic(gs_memory::MISUSE); }
    let hi = gs_host_pool::registry_index(gs_engine_runtime::hosts,gs_engine_runtime::broker,c.hosts);
    if hi < 0 { return diagnostic(gs_memory::MISUSE); }
    s.kind = outer_kind; s.schema_epoch = c.session.schema_epoch; s.function_epoch = gs_engine_runtime::hosts.contexts[hi].epoch;
    s.explain_metadata = gs_explain::ExplainMetadata { options: s.execution_options,
        temporary_bytes_limit: c.quota.limit, schema_epoch: s.schema_epoch, function_epoch: s.function_epoch };
    var inner = outer;
    if outer_kind == gs_parser::EXPLAIN {
        s.explain_format = if (syntax.nodes[outer].flags & 1) != 0 { gs_explain::JSON } else { gs_explain::TEXT };
        while syntax.nodes[inner].kind == gs_parser::EXPLAIN {
            if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return diagnostic(s.work.status); }
            inner = gs_schema_binding::child(syntax,inner,0);
            if inner < 0 || inner >= syntax.nodes.len { return diagnostic(gs_memory::MISUSE); }
            s.explain_metadata.explain_depth += 1;
        }
    }
    let inner_kind = syntax.nodes[inner].kind; var prepared = diagnostic(0);
    s.explain_metadata.statement_kind = inner_kind;
    syntax.statement = inner;
    if inner_kind == gs_parser::ANALYZE { prepared = resolve_analyze(h,sql,syntax,inner); }
    else if inner_kind == gs_parser::QUERY {
        prepared = gs_engine_query::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,lease,options);
    } else if inner_kind == gs_parser::INSERT || inner_kind == gs_parser::UPDATE || inner_kind == gs_parser::DELETE {
        prepared = gs_engine_mutation::prepare_parsed(h,sql,hosts,syntax,workspace,scalar,plan,lease,options);
        if prepared.status == 0 {
            let mi = gs_mutation_store::index(gs_engine_runtime::mutations,gs_engine_runtime::broker,s.mutation);
            if mi < 0 { prepared = diagnostic(gs_memory::MISUSE); }
            else { s.explain_metadata.object = gs_engine_runtime::mutations.slots[mi].prepared.table; s.explain_metadata.target_count = 1; }
        }
    } else if inner_kind == gs_parser::TRANSACTION {
        // Transaction control has no relational operators and is not performed.
        if !gs_work::poll(s.work,s.polling,gs_polling::poll) { prepared = diagnostic(s.work.status); }
    } else {
        prepared = gs_engine_schema_prepare::prepare_parsed(h,sql,hosts,syntax,lease,options);
        if prepared.status == 0 {
            var ddl = gs_ddl_store::empty(gs_engine_runtime::ddl);
            status = gs_ddl_store::view(gs_engine_runtime::ddl,gs_engine_runtime::broker,s.ddl,ddl);
            if status != 0 { prepared = diagnostic(status); }
            else {
                s.explain_metadata.object = ddl.object; s.explain_metadata.target_count = 1;
                s.explain_metadata.columns = ddl.columns.len; s.explain_metadata.constraints = ddl.constraints.len;
                s.explain_metadata.indexes = ddl.indexes.len; s.explain_metadata.allocations = ddl.allocations.len;
                s.explain_metadata.rewrite = ddl.result.rewrite; s.explain_metadata.drop_object = ddl.result.drop;
            }
        }
    }
    if outer < syntax.nodes.len && syntax.nodes[outer].kind == outer_kind { syntax.statement = outer; }
    s.kind = outer_kind;
    if prepared.status == 0 {
        status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
        if status == 0 {
            let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
            status = state.status; s.explain_metadata.statistics_generation = state.state.statistics_generation;
            let operation = gs_pager::operation(gs_engine_runtime::pager,c.database);
            s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
        }
        if status == 0 && s.plan.store != 0 {
            status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan);
            if status == 0 {
                let schema = gs_catalog::view(c.cache);
                let captured = gs_explain::capture(gs_engine_runtime::current_plan,schema,
                    s.explain_metadata.statistics_generation,s.execution_options,c.quota.limit,s.work,s.polling,gs_polling::poll);
                status = captured.status; s.explain_metadata.statistics_absent = captured.statistics_absent;
                s.explain_metadata.statistics_stale = captured.statistics_stale;
            }
        }
        if status != 0 { prepared = diagnostic(status); }
    }
    s.diagnostic.binder = prepared; return prepared;
}
fn preflight(h: gs_statement_pool::Handle, statement: bool = false) -> i32 {
    let i = gs_engine_query::statement_index(h); if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if s.kind != gs_parser::ANALYZE || (s.state != gs_statement_pool::PREPARED && s.state != gs_statement_pool::READY) { return gs_memory::MISUSE; }
    let checked = gs_engine_query::generations(i); if checked != 0 { return checked; }
    if c.native.readonly || c.native.immutable || gs_engine_runtime::pager.databases[c.database].readonly { return gs_analyze::READONLY; }
    if c.native.cursors != 0 { return gs_memory::BUSY; }
    let d .= gs_engine_runtime::pager.databases[c.database];
    if d.frozen || d.cleanup_pending { return gs_memory::BUSY; }
    if statement && (!d.active || !d.statement) { return gs_memory::MISUSE; }
    return 0;
}
fn column_count(h: gs_statement_pool::Handle) -> i64 {
    let i = gs_engine_query::statement_index(h); if i < 0 { return 0; }
    return if gs_engine_runtime::statements.contexts[i].kind == gs_parser::EXPLAIN { 1 } else { 0 };
}
fn column_name(h: gs_statement_pool::Handle, column: i64) -> const u8[:] {
    return if column == 0 && column_count(h) == 1 { "QUERY PLAN" } else { "" };
}
fn column_type(h: gs_statement_pool::Handle, column: i64) -> gs_value::Type {
    return if column == 0 && column_count(h) == 1 { gs_value::Type { tag: gs_value::TEXT, collation: 1 } } else { gs_value::Type { tag: 0 } };
}
fn render(h: gs_statement_pool::Handle, writer: gs_administrative_output::Writer&) -> i32 {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if s.plan.store != 0 {
        let status = gs_plan_store::view(gs_engine_runtime::plans,gs_engine_runtime::broker,s.plan,gs_engine_runtime::current_plan);
        if status != 0 { return status; }
        let schema = gs_catalog::view(c.cache);
        gs_explain::render(writer,gs_engine_runtime::current_plan,schema,s.explain_metadata,s.explain_format,s.work,s.polling,gs_polling::poll);
    } else if s.ddl.pool != 0 {
        var ddl = gs_ddl_store::empty(gs_engine_runtime::ddl);
        let status = gs_ddl_store::view(gs_engine_runtime::ddl,gs_engine_runtime::broker,s.ddl,ddl);
        if status != 0 { return status; }
        let planned_name = gs_schema_ddl::bytes(ddl.pool,ddl.table_name);
        gs_explain::render_statement(writer,gs_catalog::view(c.cache),planned_name,s.explain_metadata,s.explain_format,s.work,s.polling,gs_polling::poll);
    } else {
        gs_explain::render_statement(writer,gs_catalog::view(c.cache),"",s.explain_metadata,s.explain_format,s.work,s.polling,gs_polling::poll);
    }
    return writer.status;
}
fn step_explain(h: gs_statement_pool::Handle) -> gs_engine_query::Result {
    let i = gs_engine_query::statement_index(h);
    if i < 0 { return gs_engine_query::Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } }; }
    let s .= gs_engine_runtime::statements.contexts[i];
    if s.kind != gs_parser::EXPLAIN || s.cursor.pool != 0 || s.spill.pool != 0 || s.schemas.pool != 0 || s.state == gs_statement_pool::ERROR {
        return gs_engine_query::Result { diagnostic: gs_query_execute::Diagnostic { status: gs_memory::MISUSE } };
    }
    if s.state == gs_statement_pool::ROW || s.state == gs_statement_pool::DONE {
        let status = gs_statement_pool::clear_output(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
        if status != 0 { return gs_engine_query::Result { diagnostic: gs_query_execute::Diagnostic { status: status } }; }
        s.state = gs_statement_pool::DONE; return gs_engine_query::close(h);
    }
    var status = gs_engine_query::generations(i); var required: i64 = 0;
    let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    if status == 0 && s.read_counted { status = gs_memory::MISUSE; }
    if status == 0 && c.native.cursors == 18446744073709551615 { status = gs_memory::LIMIT; }
    if status == 0 { c.native.cursors += 1; s.read_counted = true; }
    if status == 0 {
        var empty: u8[0] = []; var count = gs_administrative_output::Writer { output: empty };
        status = render(h,count); required = count.required;
    }
    if status == 0 && required > gs_value::MAX_VALUE_BYTES { status = gs_memory::LIMIT; }
    if status == 0 {
        status = gs_statement_pool::admit_output_metered(gs_engine_runtime::statements,gs_engine_runtime::statement_accounting,
            gs_engine_runtime::broker,h,1,gs_value::row_prefix_size(1) + required,s.work,s.polling,gs_polling::poll);
    }
    if status == 0 {
        let bytes = gs_vector_pool::items(s.bytes); let prefix = gs_value::row_prefix_size(1);
        var writer = gs_administrative_output::Writer { output: bytes[prefix..], copying: true };
        status = render(h,writer);
        if status == 0 && writer.required != required { status = gs_memory::MISUSE; }
        // One nonnull TEXT field, using the production ordinary-row directory.
        // Render directly into its owned payload: no second report allocator or
        // avoidable payload copy. decode_output validates UTF-8 and the framing.
        if status == 0 && !gs_work::spend(s.work,s.polling,prefix as u64,gs_polling::poll) { status = s.work.status; }
        if status == 0 {
            gs_page::write_u16(bytes,0,1); gs_page::write_u16(bytes,2,0); gs_page::write_u32(bytes,4,required as u32);
            gs_page::write_u32(bytes,8,0); gs_page::write_u32(bytes,12,required as u32); bytes[16] = 0;
            let types = [gs_value::Type { tag: gs_value::TEXT, collation: 1 }];
            status = gs_statement_pool::decode_output_metered(gs_engine_runtime::statements,gs_engine_runtime::broker,h,types,s.work,s.polling,gs_polling::poll);
        }
    }
    if status != 0 {
        gs_statement_pool::output_failure(gs_engine_runtime::statements,gs_engine_runtime::broker,h,status);
        s.diagnostic.required = required as u64;
        return gs_engine_query::close(h);
    }
    return gs_engine_query::Result { diagnostic: s.diagnostic.query };
}

fn scan_collector(h: gs_statement_pool::Handle, table: const gs_table_schema::Descriptor&,
    collector: gs_statistics::Collector&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache);
    let measured = gs_engine_ddl::shape(schema,c.database,table.object,gs_engine_runtime::pager,gs_engine_runtime::broker,
        s.work,s.polling,gs_polling::poll);
    if measured.status != 0 { return Result { status: measured.status, object: table.object }; }
    let columns = table.storage.bindings.len; let registers = table.registers;
    let arena_bytes = if table.storage.targets.len == 0 { 0 } else { c.verify.config.value_bytes };
    let row_bytes = max(1,measured.bytes);
    let charge = 65536 as u64 + gs_parser::array_storage(2048,0 as u8) + gs_parser::array_storage(row_bytes,0 as u8) +
        gs_parser::array_storage(arena_bytes,0 as u8) + gs_parser::array_storage(registers,false) +
        gs_parser::array_storage_bytes(columns,gs_query_rows::VALUE_CHARGE) + gs_parser::array_storage_bytes(collector.columns.len,gs_query_rows::VALUE_CHARGE) +
        gs_parser::array_storage_bytes(registers,gs_query_rows::VALUE_CHARGE) +
        columns as u64 * 192 + registers as u64 * 96;
    var lease = gs_host::Lease {}; var result = Result { object: table.object };
    result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::QUERY,charge,lease).status;
    if result.status != 0 { return result; }
    {
        var cell = gs_schema_verify::filled_metered(2048,0 as u8,s.work,s.polling,gs_polling::poll);
        var row = gs_schema_verify::filled_metered(row_bytes,0 as u8,s.work,s.polling,gs_polling::poll);
        var arena = gs_schema_verify::filled_metered(arena_bytes,0 as u8,s.work,s.polling,gs_polling::poll);
        var defined = gs_schema_verify::filled_metered(registers,false,s.work,s.polling,gs_polling::poll);
        var values = gs_schema_verify::filled_metered(columns,gs_value::Value {},s.work,s.polling,gs_polling::poll);
        var selected = gs_schema_verify::filled_metered(collector.columns.len,gs_value::Value {},s.work,s.polling,gs_polling::poll);
        var bank = gs_schema_verify::filled_metered(registers,gs_value::Value {},s.work,s.polling,gs_polling::poll);
        if s.work.status != 0 { result.status = s.work.status; }
        else {
            let policy = gs_analyze::Guard { readonly: c.native.readonly || c.native.immutable,
                active_cursors: c.native.cursors, schema_epoch: s.schema_epoch };
            let scratch = gs_analyze::Scratch { cell: cell, row: row, arena: arena, defined: defined };
            var json = gs_json::Budget { gs_engine_runtime::broker,h.owner };
            let scanned = gs_analyze::scan(gs_engine_runtime::pager,gs_engine_runtime::broker,gs_engine_runtime::slab,
                gs_engine_runtime::programs,table,collector,policy,scratch,values,selected,bank,json,lease,
                s.work,s.polling,gs_polling::poll);
            result.status = scanned.status; result.subcode = scanned.subcode;
            if result.status == 0 {
                let indexes = gs_analyze::scan_indexes(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database,
                    schema,table.object,collector,policy,lease,s.work,s.polling,gs_polling::poll);
                result.status = indexes.status;
            }
        }
    }
    retain(result,gs_host::release(gs_engine_runtime::broker,lease)); return result;
}
fn collect_table(h: gs_statement_pool::Handle, object: u64, collector: gs_statistics::Collector&,
    config: gs_statistics::Config, metadata: gs_host::Lease, columns: i64) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let objects = [object]; var result = Result { object: object };
    let prepared = gs_table_schema_pool::prepare_metered(gs_engine_runtime::table_schemas,gs_engine_runtime::table_schema_accounting,
        gs_engine_runtime::broker,h.owner,gs_catalog::view(c.cache),c.database,s.schema_epoch,objects,gs_engine_runtime::pager,
        gs_engine_runtime::programs,gs_engine_runtime::program_accounting,s.work,s.polling,gs_polling::poll);
    s.schemas = prepared.handle; result.status = prepared.status; result.cleanup_status = prepared.cleanup_status; result.subcode = prepared.subcode;
    retain(result,result.cleanup_status);
    if result.status == 0 {
        var tables = gs_table_schema_pool::empty(gs_engine_runtime::table_schemas);
        result.status = gs_table_schema_pool::view(gs_engine_runtime::table_schemas,gs_engine_runtime::broker,s.schemas,tables);
        if result.status == 0 && tables.descriptors.len != 1 { result.status = gs_memory::MISUSE; }
        if result.status == 0 {
            var definitions = gs_schema_verify::filled_metered(columns,gs_statistics::Definition {},s.work,s.polling,gs_polling::poll);
            let described = gs_analyze::definitions(tables.descriptors[0],definitions,s.work,s.polling,gs_polling::poll);
            result.status = described.status;
            if result.status == 0 {
                result.status = gs_statistics::open(gs_engine_runtime::broker,collector,h.owner,definitions[..described.required],
                    config,metadata,s.work,s.polling,gs_polling::poll);
            }
            if result.status == 0 { result = scan_collector(h,tables.descriptors[0],collector); }
        }
    }
    // No descriptor, catalog or default Value borrow crosses cache publication.
    if s.schemas.pool != 0 {
        retain(result,gs_table_schema_pool::release(gs_engine_runtime::table_schemas,gs_engine_runtime::programs,gs_engine_runtime::broker,s.schemas));
    }
    s.io = gs_pager::operation(gs_engine_runtime::pager,c.database).io; return result;
}
fn publish_collector(h: gs_statement_pool::Handle, object: u64, collector: gs_statistics::Collector&) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache);
    let existing = gs_analyze::statistics_object(schema,object,s.work,s.polling,gs_polling::poll);
    if existing.status != 0 { return Result { status: existing.status, object: object }; }
    let id = if existing.object == 0 { c.session.next_object } else { existing.object };
    let encoded = gs_statistics::payload(gs_engine_runtime::broker,gs_engine_runtime::slab,gs_engine_runtime::administrative_payload,
        collector,s.work,s.polling,gs_polling::poll);
    var result = Result { status: encoded.status, object: object };
    if result.status != 0 { return result; }
    var payload = encoded.handle; var lease = gs_host::Lease {};
    {
        let data = gs_slab::view(gs_engine_runtime::administrative_payload,gs_engine_runtime::broker,payload);
        result.status = data.status;
        if result.status == 0 {
            // analyze.record's nine-TLV format: 81 body-prefix bytes and an
            // 88-byte record header/directory. Allocate exactly once per plane.
            let body_bytes = 81 + data.bytes.len; let record_bytes = body_bytes + 88;
            let charge = gs_parser::array_storage(body_bytes,0 as u8) + gs_parser::array_storage(record_bytes,0 as u8);
            result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::QUERY,charge,lease).status;
            if result.status == 0 {
                var body = gs_schema_verify::filled_metered(body_bytes,0 as u8,s.work,s.polling,gs_polling::poll);
                var record = gs_schema_verify::filled_metered(record_bytes,0 as u8,s.work,s.polling,gs_polling::poll);
                if s.work.status != 0 { result.status = s.work.status; }
                else {
                    let built = gs_analyze::record(id,object,collector.config.collection_sequence,data.bytes,body,record,
                        s.work,s.polling,gs_polling::poll);
                    result.status = built.status;
                    if result.status == 0 {
                        let offsets = [0 as i64,built.required];
                        var context = gs_engine_ddl::Context { connection: s.connection, epoch: c.session.schema_epoch, clock: s.clock, verify: c.verify };
                        let published = gs_engine_ddl::publish(s.connection,record[..built.required],offsets,s.work,s.polling,s.io,context);
                        result.status = published.status; result.cleanup_status = published.cleanup_status; result.subcode = published.subcode;
                        if published.status != 0 { result.object = published.object; result.constraint = published.constraint; result.row = published.row; }
                    }
                }
            }
        }
    }
    if lease.active { retain(result,gs_host::release(gs_engine_runtime::broker,lease)); }
    retain(result,gs_slab::release(gs_engine_runtime::administrative_payload,gs_engine_runtime::broker,payload));
    if result.status == 0 {
        result.status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
        if result.status == 0 {
            let state = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
            result.status = state.status; result.statistics_generation = state.state.statistics_generation;
            let operation = gs_pager::operation(gs_engine_runtime::pager,c.database);
            s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
        }
    }
    return result;
}
fn analyze_table(h: gs_statement_pool::Handle, object: u64, configured: gs_statistics::Config) -> Result {
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    let schema = gs_catalog::view(c.cache);
    let table_bytes = gs_catalog::lookup_id(schema,object);
    let table_record = gs_query_catalog::record_view(table_bytes,s.work,s.polling,gs_polling::poll);
    if table_record.status != 0 { return Result { status: table_record.status, object: object }; }
    let encoded_columns = gs_catalog::data(table_bytes,table_record,103);
    var listed = gs_catalog::list(encoded_columns,1024); var visible: i64 = 0;
    if listed.status != 0 { return Result { status: listed.status, object: object }; }
    for i in listed.count {
        let span = gs_catalog::next(encoded_columns,listed);
        if listed.status != 0 { return Result { status: listed.status, object: object }; }
        let column = gs_query_catalog::column_view(encoded_columns[span.offset..span.offset + span.length],s.work,s.polling,gs_polling::poll);
        if column.status != 0 { return Result { status: column.status, object: object }; }
        if !column.dropped { visible += 1; }
    }
    var config = configured; config.prefix_capacity = 0;
    for entry in schema.entries {
        if !gs_work::spend(s.work,s.polling,1,gs_polling::poll) { return Result { status: s.work.status, object: object }; }
        if entry.kind != gs_catalog::INDEX { continue; }
        let bytes = gs_catalog::lookup_id(schema,entry.id); let record = gs_query_catalog::record_view(bytes,s.work,s.polling,gs_polling::poll);
        if record.status != 0 { return Result { status: record.status, object: entry.id }; }
        if gs_page::read_u64(gs_catalog::data(bytes,record,110),0) != object { continue; }
        let terms = gs_catalog::list(gs_catalog::data(bytes,record,112),32);
        if terms.status != 0 { return Result { status: terms.status, object: entry.id }; }
        config.prefix_capacity += terms.count;
    }
    let charge = gs_statistics::metadata_bytes(visible,config);
    if charge == 0 || charge > config.analysis_bytes { return Result { status: gs_memory::LIMIT, object: object }; }
    var lease = gs_host::Lease {}; var result = Result { object: object };
    result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,
        charge + gs_parser::array_storage(visible,gs_statistics::Definition {}),lease).status;
    if result.status != 0 { return result; }
    {
        var collector = gs_statistics::Collector {};
        result = collect_table(h,object,collector,config,lease,visible);
        if result.status == 0 { result = publish_collector(h,object,collector); }
        if collector.active { retain(result,gs_statistics::close(gs_engine_runtime::broker,gs_engine_runtime::slab,collector)); }
    }
    // The Collector and definition roots have died before their real receipt.
    retain(result,gs_host::release(gs_engine_runtime::broker,lease)); return result;
}
// Vitter Algorithm R: https://doi.org/10.1145/3147.3165 . Sorted B+tree prefix
// census: https://doi.org/10.1007/BF00288683 . Kernels are reused, not repeated.
// Per table O(rows + payload bytes + pages + index_bytes*terms + VM work +
// columns*k*log(k) + columns*k*MCV), O(k*sample_row_bytes + columns*(MCV+H)
// + prefix terms + largest row + VM registers) admitted storage, k<=sample_rows.
// The preliminary physical shape pass bounds row scratch without allocating a
// 32MiB maximum row buffer. All tables share ONE caller-owned pager statement.
fn analyze(h: gs_statement_pool::Handle, config: gs_statistics::Config = gs_statistics::Config {}) -> Result {
    let checked = preflight(h,true); if checked != 0 { return Result { status: checked }; }
    let s .= gs_engine_runtime::statements.contexts[h.index]; let c .= gs_engine_runtime::connections.contexts[s.connection.index];
    var result = Result {}; var lease = gs_host::Lease {}; let count = s.explain_metadata.target_count;
    result.status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
    if result.status != 0 { return result; }
    let before = gs_pager::state(gs_engine_runtime::pager,gs_engine_runtime::broker,c.database);
    let operation = gs_pager::operation(gs_engine_runtime::pager,c.database);
    s.work = operation.work; s.polling = operation.polling; s.io = operation.io;
    result.status = before.status; result.statistics_generation = before.state.statistics_generation;
    if result.status != 0 { return result; }
    result.status = gs_host::admit(gs_engine_runtime::broker,h.owner,gs_memory::METADATA,
        gs_parser::array_storage(count,0 as u64),lease).status;
    if result.status != 0 { return result; }
    {
        var objects = gs_schema_verify::filled_metered(count,0 as u64,s.work,s.polling,gs_polling::poll);
        if s.work.status != 0 { result.status = s.work.status; }
        else if s.administration_target != 0 { objects[0] = s.administration_target; }
        else {
            let schema = gs_catalog::view(c.cache);
            let resolved = gs_analyze::targets(schema,gs_catalog::Name { bytes: "" },false,
                objects,s.work,s.polling,gs_polling::poll);
            if resolved.status != 0 || resolved.required != count {
                result.status = if resolved.status != 0 { resolved.status } else { gs_schema_ddl::SCHEMA_CHANGED };
            }
        }
        if result.status == 0 {
            var configured = config;
            for object in objects {
                // Synchronize before every pager call; never restore an older
                // meter after collecting the preceding table or target list.
                result.status = gs_pager::set_operation(gs_engine_runtime::pager,c.database,s.work,s.polling,s.io);
                if result.status != 0 { break; }
                if result.statistics_generation == 18446744073709551615 { result.status = gs_memory::LIMIT; break; }
                configured.collection_sequence = result.statistics_generation + 1;
                result = analyze_table(h,object,configured); if result.status != 0 { break; }
            }
        }
    }
    retain(result,gs_host::release(gs_engine_runtime::broker,lease));
    s.diagnostic.query = gs_query_execute::retain(s.diagnostic.query,gs_query_execute::Diagnostic {
        status: result.status, secondary: result.cleanup_status, subcode: result.subcode });
    s.diagnostic.object = result.object; s.state = if result.status == 0 { gs_statement_pool::DONE } else { gs_statement_pool::ERROR };
    return result;
}
