#include "../include/goossql.h"
#include "native.h"
#include "host.h"
#include "public_records.h"
#include "goossql_generated.h"
#include "goossql_sdk_version.h"

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include <string.h>

/* The generated header is private to this translation unit. All public record
 * transfers are fieldwise; no compiler record aliases a caller's C record. */
static atomic_uint lifecycle;
static atomic_uint_fast64_t owner_thread;
static _Thread_local uint32_t entered;
static uint32_t initialization_failed;
static gs_error_details boundary_error = {
    .struct_size = sizeof(gs_error_details), .abi_revision = GS_ABI_REVISION,
    .span_start = -1, .span_end = -1
};
static void public_error(gs_error_details *, const gs_error_Info_g8 *);

static sl_u8 slice(const void *p, uint64_t size)
{
    return (sl_u8){ (uint8_t *)(uintptr_t)p, (int64_t)size };
}
static int32_t fail(uint32_t subcode)
{
    memset(&boundary_error, 0, sizeof boundary_error);
    boundary_error.struct_size = sizeof boundary_error;
    boundary_error.abi_revision = GS_ABI_REVISION;
    boundary_error.category = GS_MISUSE;
    boundary_error.subcode = subcode;
    boundary_error.span_start = -1;
    boundary_error.span_end = -1;
    return GS_MISUSE;
}
static int32_t enter(void)
{
    if (atomic_load_explicit(&lifecycle, memory_order_acquire) != 2 ||
        atomic_load_explicit(&owner_thread, memory_order_relaxed) != gs_native_thread_identity())
        return GS_MISUSE;
    if (entered != 0 || (!initialization_failed && gs_host_api_guard() != GS_OK)) return fail(0);
    entered = 1;
    return GS_OK;
}
static int32_t leave(int32_t status) { entered = 0; return status; }
static int execution_valid(const gs_execution_options *p)
{
    return record(p, sizeof *p, 0) && p->reserved32 == 0;
}
static int execution_ranges(const gs_execution_options *p)
{
    return p->allow_external_effects <= 1 && p->execution_bytes <= INT64_MAX &&
        p->sql_bytes <= INT64_MAX && p->identifier_bytes <= INT64_MAX &&
        p->parse_tokens <= INT64_MAX && p->parse_nodes <= INT64_MAX && p->parse_edges <= INT64_MAX &&
        p->parse_nesting <= INT64_MAX && p->compilation_work <= INT64_MAX && p->bind_nodes <= INT64_MAX &&
        p->bind_instructions <= INT64_MAX && p->constant_bytes <= INT64_MAX && p->bind_nesting <= INT64_MAX &&
        p->row_bytes <= INT64_MAX && p->expression_bytes <= INT64_MAX && p->execution_nesting <= INT64_MAX &&
        p->merge_fan_in <= INT64_MAX && p->provider_batch_rows <= INT64_MAX && p->provider_batch_bytes <= INT64_MAX &&
        p->provider_error_bytes <= INT64_MAX && p->scalar_arguments <= INT64_MAX;
}
static int limits_valid(const gs_limits *p) { return record(p, sizeof *p, 0); }
static int open_valid(const gs_open_options *p)
{
    return record(p, sizeof *p, GS_OPEN_MEMORY | GS_OPEN_READ_ONLY | GS_OPEN_IMMUTABLE) &&
        limits_valid(&p->limits) && execution_valid(&p->execution);
}
static gs_value_Type_g8 private_type(gs_type t)
{
    return (gs_value_Type_g8){ t.tag, t.precision, t.scale, t.collation };
}
static gs_type public_type(gs_value_Type_g8 t)
{
    return (gs_type){ t.tag_g, t.precision_g, t.scale_g, t.collation_g };
}
static void configure_execution(gs_c_api_OpenConfig_g8 *c, const gs_execution_options *p)
{
    c->work_units_g = p->work_units;
    c->poll_interval_g = p->poll_interval;
    c->io_calls_g = p->io_calls;
    c->cancel_token_g = (uint64_t)(uintptr_t)p->cancel_token;
    c->deadline_ns_g = p->deadline_ns;
    c->compilation_bytes_g = p->compilation_bytes;
    c->execution_bytes_g = (int64_t)p->execution_bytes;
    c->allowed_capabilities_g = p->allowed_capabilities;
    c->allow_external_effects_g = p->allow_external_effects;
    c->sql_bytes_g = (int64_t)p->sql_bytes;
    c->identifier_bytes_g = (int64_t)p->identifier_bytes;
    c->parse_tokens_g = (int64_t)p->parse_tokens;
    c->parse_nodes_g = (int64_t)p->parse_nodes;
    c->parse_edges_g = (int64_t)p->parse_edges;
    c->parse_nesting_g = (int64_t)p->parse_nesting;
    c->compilation_work_g = (int64_t)p->compilation_work;
    c->bind_nodes_g = (int64_t)p->bind_nodes;
    c->bind_instructions_g = (int64_t)p->bind_instructions;
    c->constant_bytes_g = (int64_t)p->constant_bytes;
    c->bind_nesting_g = (int64_t)p->bind_nesting;
    c->row_bytes_g = (int64_t)p->row_bytes;
    c->expression_bytes_g = (int64_t)p->expression_bytes;
    c->execution_nesting_g = (int64_t)p->execution_nesting;
    c->recursive_rows_g = p->recursive_rows;
    c->recursive_iterations_g = p->recursive_iterations;
    c->merge_fan_in_g = (int64_t)p->merge_fan_in;
    c->provider_batch_rows_g = (int64_t)p->provider_batch_rows;
    c->provider_batch_bytes_g = (int64_t)p->provider_batch_bytes;
    c->provider_error_bytes_g = (int64_t)p->provider_error_bytes;
    c->scalar_arguments_g = (int64_t)p->scalar_arguments;
    c->max_result_bytes_g = p->max_result_bytes;
    c->max_error_bytes_g = p->max_error_bytes;
}
static gs_c_api_OpenConfig_g8 configuration(const gs_open_options *p)
{
    gs_c_api_OpenConfig_g8 c;
    c.clean_g = p->limits.clean_bytes;
    c.dirty_g = p->limits.dirty_bytes;
    c.query_g = p->limits.query_bytes;
    c.metadata_g = p->limits.metadata_bytes;
    c.private_db_g = p->limits.private_database_bytes;
    c.total_g = p->limits.total_bytes;
    c.memory_bytes_g = p->memory_bytes;
    c.dirty_bytes_g = p->dirty_bytes;
    c.clean_frames_g = (int64_t)p->clean_frames;
    c.pin_capacity_g = (int64_t)p->pin_capacity;
    c.readonly_g = (p->flags & GS_OPEN_READ_ONLY) != 0;
    c.immutable_g = (p->flags & GS_OPEN_IMMUTABLE) != 0;
    c.catalog_bytes_g = p->catalog_bytes;
    c.temp_bytes_g = p->temporary_bytes;
    c.temp_descriptors_g = p->temporary_descriptors;
    configure_execution(&c, &p->execution);
    return c;
}
int32_t gs_version_info(uint32_t *abi, uint64_t details_bytes, gs_version_details *details)
{
    if (abi == NULL || (details_bytes != 0 && details_bytes != sizeof *details)) return GS_MISUSE;
    if (details_bytes == 0) {
        if (details != NULL) return GS_MISUSE;
    } else {
        if (!record(details, sizeof *details, 0)) return GS_MISUSE;
        gs_native_capabilities native;
        gs_native_build_capabilities(&native);
        *details = gs_sdk_version;
        details->platform = native.platform;
        details->qualified_durable = native.qualified_durable;
        details->qualified_primitives = native.qualified_primitives;
    }
    *abi = GS_ABI_REVISION;
    return GS_OK;
}
int32_t gs_runtime_options_default(gs_runtime_options *out)
{
    if (!record(out, sizeof *out, 0)) return GS_MISUSE;
    *out = (gs_runtime_options){ .struct_size = sizeof *out, .abi_revision = GS_ABI_REVISION,
        .native_metadata_bytes = 33554432, .export_bytes = 33554432 };
    return GS_OK;
}
int32_t gs_execution_options_default(gs_execution_options *out)
{
    if (!record(out, sizeof *out, 0) || out->reserved32 != 0) return GS_MISUSE;
    *out = (gs_execution_options){ .struct_size = sizeof *out, .abi_revision = GS_ABI_REVISION,
        .work_units = 100000000, .poll_interval = 1024, .io_calls = 100000000,
        .compilation_bytes = 8388608, .execution_bytes = 262144,
        .sql_bytes = 1048576, .identifier_bytes = 128, .parse_tokens = 262144, .parse_nodes = 262144,
        .parse_edges = 262144, .parse_nesting = 256, .compilation_work = 16777216,
        .bind_nodes = 262144, .bind_instructions = 1048576, .constant_bytes = 16777216, .bind_nesting = 256,
        .row_bytes = 33554432, .expression_bytes = 65536, .execution_nesting = 128, .recursive_rows = 1000000,
        .recursive_iterations = 1000, .merge_fan_in = 16, .provider_batch_rows = 1024,
        .provider_batch_bytes = 262144, .provider_error_bytes = 65536, .scalar_arguments = 1024,
        .max_result_bytes = 1048576, .max_error_bytes = 65536 };
    return GS_OK;
}
int32_t gs_open_options_default(gs_open_options *out)
{
    if (!record(out, sizeof *out, 0)) return GS_MISUSE;
    *out = (gs_open_options){ .struct_size = sizeof *out, .abi_revision = GS_ABI_REVISION,
        .limits = { .struct_size = sizeof(gs_limits), .abi_revision = GS_ABI_REVISION,
            .clean_bytes = 33554432, .dirty_bytes = 67108864, .query_bytes = 33554432,
            .metadata_bytes = 33554432, .private_database_bytes = 268435456, .total_bytes = 201326592 },
        .execution = { .struct_size = sizeof(gs_execution_options), .abi_revision = GS_ABI_REVISION },
        .memory_bytes = 268435456, .dirty_bytes = 67108864, .clean_frames = 256,
        .pin_capacity = 64, .catalog_bytes = 33554432, .temporary_bytes = 1073741824,
        .temporary_descriptors = 128 };
    return gs_execution_options_default(&out->execution);
}
int32_t gs_init(const gs_runtime_options *options)
{
    if (!record(options, sizeof *options, 0)) return GS_MISUSE;
    unsigned expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&lifecycle, &expected, 1,
            memory_order_acq_rel, memory_order_acquire)) return GS_MISUSE;
    atomic_store_explicit(&owner_thread, gs_native_thread_identity(), memory_order_relaxed);
    entered = 1;
    goose_init(0, NULL);
    gs_error_Info_g8 info;
    int32_t status = goose_sql_initialize(options->runtime_limit, options->native_metadata_bytes, options->export_bytes, &info);
    public_error(&boundary_error, &info);
    initialization_failed = status != GS_OK;
    entered = 0;
    atomic_store_explicit(&lifecycle, 2, memory_order_release);
    return status;
}
int32_t gs_shutdown(void)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    gs_error_Info_g8 info;
    status = goose_sql_shutdown(&info);
    public_error(&boundary_error, &info);
    if (status == GS_OK) {
        /* This is deliberately outside the exported Goose frame. */
        goose_exit();
        atomic_store_explicit(&lifecycle, 3, memory_order_release);
    }
    return leave(status);
}
int32_t gs_capabilities(gs_capability_info *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    gs_native_capabilities native;
    gs_native_error error;
    status = gs_native_get_capabilities(&native, &error);
    if (status == GS_NATIVE_OK) {
        out->platform = native.platform;
        out->qualified_durable = native.qualified_durable;
        out->implemented_primitives = native.implemented_primitives;
        out->qualified_primitives = native.qualified_primitives;
    } else status = status == GS_NATIVE_BUSY ? GS_BUSY : GS_MISUSE;
    return leave(status);
}
struct public_path { sl_u8 directory, name; };
static int split_path(const uint8_t *path, uint64_t length, struct public_path *out)
{
    if (!bytes(path, length) || length == 0 || memchr(path, 0, (size_t)length) != NULL) return 0;
    uint64_t split = length;
    while (split != 0 && path[split - 1] != '/'
#ifdef _WIN32
           && path[split - 1] != '\\'
#endif
    ) --split;
    static const uint8_t dot[] = ".";
    out->directory = split == 0 ? slice(dot, 1) : slice(path, split);
    out->name = slice(path + split, length - split);
    return out->name.len != 0;
}
int32_t gs_open(const uint8_t *path, uint64_t length, const gs_open_options *options, gs_connection *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!open_valid(options)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (out == NULL || out->runtime_id != 0 || out->object_id != 0 || !bytes(path, length) ||
        options->clean_frames > INT64_MAX || options->pin_capacity > INT64_MAX ||
        !execution_ranges(&options->execution)) return leave(fail(0));
    gs_c_api_OpenConfig_g8 c = configuration(options);
    uint64_t runtime = 0, object = 0;
    gs_error_Info_g8 info;
    if ((options->flags & GS_OPEN_MEMORY) != 0) {
        if (length != 0 || (options->flags & (GS_OPEN_READ_ONLY | GS_OPEN_IMMUTABLE)) != 0)
            return leave(fail(0));
        status = goose_sql_open_memory(&c, &runtime, &object, &info);
    } else {
        struct public_path parsed;
        if (!split_path(path, length, &parsed)) return leave(fail(0));
        status = goose_sql_open_at(parsed.directory, parsed.name, &c, &runtime, &object, &info);
    }
    out->runtime_id = runtime; out->object_id = object;
    public_error(&boundary_error, &info);
    return leave(status);
}
int32_t gs_close(gs_connection *connection)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (connection == NULL) return leave(fail(0));
    uint64_t runtime = connection->runtime_id, object = connection->object_id;
    gs_error_Info_g8 info;
    status = goose_sql_close(&runtime, &object, &info);
    public_error(&boundary_error, &info);
    connection->runtime_id = runtime; connection->object_id = object;
    return leave(status);
}
int32_t gs_bind(gs_statement statement, uint32_t index, const gs_value *value)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!value_shape(value)) return leave(fail(0));
    status = goose_sql_bind(statement.runtime_id, statement.object_id, index, private_type(value->descriptor),
        value->is_null, value->integer, value->real, slice(value->bytes.data, value->bytes.size));
    return leave(status);
}
int32_t gs_column(gs_statement statement, uint32_t index, gs_value *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    gs_ffi_Value_g6 value;
    status = goose_sql_column(statement.runtime_id, statement.object_id, index, &value);
    if (status == GS_OK) *out = (gs_value){ public_type(value.descriptor_g), value.is_null_g,
        value.reserved_g, value.integer_g, value.real_g,
        { (const uint8_t *)(uintptr_t)value.bytes_g.data_g, value.bytes_g.size_g } };
    return leave(status);
}
int32_t gs_column_copy(gs_statement statement, uint32_t index, uint8_t *output, uint64_t capacity, uint64_t *required)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (required == NULL || !bytes(output, capacity)) return leave(fail(0));
    gs_ffi_Value_g6 value;
    status = goose_sql_column(statement.runtime_id, statement.object_id, index, &value);
    if (status == GS_OK) {
        if (value.descriptor_g.tag_g != GS_TYPE_TEXT && value.descriptor_g.tag_g != GS_TYPE_BLOB) return leave(GS_TYPE);
        *required = value.bytes_g.size_g;
        if (capacity != 0 && capacity != *required) return leave(fail(0));
        if (capacity != 0) memmove(output, (const void *)(uintptr_t)value.bytes_g.data_g, (size_t)capacity);
    }
    return leave(status);
}
#define STATEMENT_UNARY(public_name, private_name) \
int32_t public_name(gs_statement statement) { \
    int32_t status = enter(); if (status != GS_OK) return status; \
    return leave(private_name(statement.runtime_id, statement.object_id)); \
}
STATEMENT_UNARY(gs_reset, goose_sql_reset)
STATEMENT_UNARY(gs_clear_bindings, goose_sql_clear_bindings)
int32_t gs_finalize(gs_statement *statement)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (statement == NULL) return leave(fail(0));
    uint64_t runtime = statement->runtime_id, object = statement->object_id;
    status = goose_sql_finalize(&runtime, &object);
    statement->runtime_id = runtime; statement->object_id = object;
    return leave(status);
}
#define COUNT(public_name, private_name) \
int32_t public_name(gs_statement statement, uint64_t *out) { \
    int32_t status = enter(); if (status != GS_OK) return status; \
    if (out == NULL) return leave(fail(0)); \
    return leave(private_name(statement.runtime_id, statement.object_id, out)); \
}
COUNT(gs_parameter_count, goose_sql_parameter_count)
COUNT(gs_column_count, goose_sql_column_count)
COUNT(gs_affected_rows, goose_sql_affected_rows)
#define TYPE(public_name, private_name) \
int32_t public_name(gs_statement statement, uint32_t index, gs_type *out) { \
    int32_t status = enter(); if (status != GS_OK) return status; \
    if (out == NULL) return leave(fail(0)); \
    gs_value_Type_g8 type; \
    status = private_name(statement.runtime_id, statement.object_id, index, &type); \
    if (status == GS_OK) *out = public_type(type); \
    return leave(status); \
}
TYPE(gs_parameter_type, goose_sql_parameter_type)
TYPE(gs_column_type, goose_sql_column_type)
#define NAME(public_name, private_name) \
int32_t public_name(gs_statement statement, uint32_t index, uint8_t *out, uint64_t capacity, uint64_t *required) { \
    int32_t status = enter(); if (status != GS_OK) return status; \
    if (required == NULL || !bytes(out, capacity)) return leave(fail(0)); \
    return leave(private_name(statement.runtime_id, statement.object_id, index, slice(out, capacity), required)); \
}
NAME(gs_parameter_name, goose_sql_parameter_name)
NAME(gs_column_name, goose_sql_column_name)
int32_t gs_cancel_token_create(gs_cancel_token **out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL || *out != NULL) return leave(fail(0));
    uint64_t token = 0; status = goose_sql_cancel_create(&token);
    *out = (gs_cancel_token *)(uintptr_t)token; return leave(status);
}
uint64_t gs_cancel_generation(gs_cancel_token *token)
{
    int32_t status = enter(); if (status != GS_OK) return 0;
    uint64_t generation = 0; gs_native_error error;
    status = gs_native_cancel_generation((gs_native_cancel_token *)token, &generation, &error);
    leave(status); return status == GS_NATIVE_OK ? generation : 0;
}
int32_t gs_cancel_reset(gs_cancel_token *token, uint64_t *generation)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (generation == NULL) return leave(fail(0));
    return leave(goose_sql_cancel_reset((uint64_t)(uintptr_t)token, generation));
}
void gs_cancel_request(gs_cancel_token *token, uint64_t generation)
{
    gs_native_cancel_request((gs_native_cancel_token *)token, generation);
}
int32_t gs_cancel_token_destroy(gs_cancel_token **token)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (token == NULL) return leave(fail(0));
    uint64_t raw = (uint64_t)(uintptr_t)*token; status = goose_sql_cancel_destroy(&raw);
    *token = (gs_cancel_token *)(uintptr_t)raw; return leave(status);
}
static int definition_header_valid(const gs_host_definition *d)
{
    return header(d, sizeof *d) && d->reserved == 0 && header(&d->metadata, sizeof d->metadata);
}
static int definition_valid(const gs_host_definition *d)
{
    const gs_host_metadata *m = &d->metadata;
    if (!bytes(m->name.data, m->name.size) ||
        m->argument_count > INT64_MAX / sizeof(gs_type) ||
        !bytes(m->arguments, m->argument_count * sizeof(gs_type)) ||
        m->column_count > INT64_MAX / sizeof(gs_field) ||
        !bytes(m->columns, m->column_count * sizeof(gs_field))) return 0;
    for (uint64_t i = 0; i < m->column_count; ++i)
        if (!bytes(m->columns[i].name.data, m->columns[i].name.size)) return 0;
    return 1;
}
static gs_host_native_Definition_g14 private_definition(const gs_host_definition *d)
{
    gs_host_native_Definition_g14 p = {0};
    p.struct_size_g = sizeof *d; p.abi_revision_g = GS_ABI_REVISION;
    p.metadata_g.struct_size_g = sizeof d->metadata;
    p.metadata_g.abi_revision_g = GS_ABI_REVISION;
    p.metadata_g.kind_g = d->metadata.kind;
    p.metadata_g.volatility_g = d->metadata.volatility;
    p.metadata_g.external_effects_g = d->metadata.external_effects;
    p.metadata_g.null_policy_g = d->metadata.null_policy;
    p.metadata_g.required_capabilities_g = d->metadata.required_capabilities;
    p.metadata_g.name_g.data_g = (uint64_t)(uintptr_t)d->metadata.name.data;
    p.metadata_g.name_g.size_g = d->metadata.name.size;
    p.metadata_g.argument_count_g = d->metadata.argument_count;
    p.metadata_g.arguments_g = (uint64_t)(uintptr_t)d->metadata.arguments;
    p.metadata_g.result_type_g = private_type(d->metadata.result_type);
    p.metadata_g.column_count_g = d->metadata.column_count;
    p.metadata_g.columns_g = (uint64_t)(uintptr_t)d->metadata.columns;
    p.metadata_g.estimated_rows_g = d->metadata.estimated_rows;
    p.metadata_g.estimated_bytes_g = d->metadata.estimated_bytes;
    p.context_g = (uint64_t)(uintptr_t)d->context;
    _Static_assert(sizeof d->scalar == sizeof p.scalar_g, "callback address width");
    _Static_assert(sizeof d->begin == sizeof p.begin_g, "callback address width");
    _Static_assert(sizeof d->next_batch == sizeof p.next_batch_g, "callback address width");
    _Static_assert(sizeof d->end == sizeof p.end_g, "callback address width");
    memcpy(&p.scalar_g, &d->scalar, sizeof p.scalar_g);
    memcpy(&p.begin_g, &d->begin, sizeof p.begin_g);
    memcpy(&p.next_batch_g, &d->next_batch, sizeof p.next_batch_g);
    memcpy(&p.end_g, &d->end, sizeof p.end_g);
    return p;
}
int32_t gs_register_scalar(gs_connection connection, const gs_host_definition *definition, gs_function *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!definition_header_valid(definition)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (!definition_valid(definition) || out == NULL || out->runtime_id != 0 || out->object_id != 0) return leave(fail(0));
    gs_host_native_Definition_g14 d = private_definition(definition);
    return leave(goose_sql_register(connection.runtime_id, connection.object_id,
        slice(definition->metadata.name.data, definition->metadata.name.size), &d, 0, &out->runtime_id, &out->object_id));
}
int32_t gs_register_table_function(gs_connection connection, const gs_host_definition *definition, gs_table_function *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!definition_header_valid(definition)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (!definition_valid(definition) || out == NULL || out->runtime_id != 0 || out->object_id != 0) return leave(fail(0));
    gs_host_native_Definition_g14 d = private_definition(definition);
    return leave(goose_sql_register(connection.runtime_id, connection.object_id,
        slice(definition->metadata.name.data, definition->metadata.name.size), &d, 1, &out->runtime_id, &out->object_id));
}
int32_t gs_unregister_scalar(gs_function *function)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (function == NULL) return leave(fail(0));
    return leave(goose_sql_unregister(&function->runtime_id, &function->object_id, 0));
}
int32_t gs_unregister_table_function(gs_table_function *function)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (function == NULL) return leave(fail(0));
    return leave(goose_sql_unregister(&function->runtime_id, &function->object_id, 1));
}

int32_t gs_runtime_error_info(gs_error_details *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0) || out->reserved32 != 0) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (boundary_error.struct_size == 0) {
        *out = (gs_error_details){ .struct_size = sizeof *out, .abi_revision = GS_ABI_REVISION,
            .span_start = -1, .span_end = -1 };
    } else *out = boundary_error;
    return leave(GS_OK);
}
int32_t gs_runtime_error_message_copy(uint8_t *output, uint64_t capacity, uint64_t *required)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (required == NULL || !bytes(output, capacity)) return leave(fail(0));
    return leave(goose_sql_status_message(boundary_error.category, slice(output, capacity), required));
}
int32_t gs_set_trace(const gs_trace_options *options)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(options, sizeof *options, 0)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (options->callback == NULL && options->context != NULL) return leave(fail(0));
    uint64_t callback = 0;
    _Static_assert(sizeof callback == sizeof options->callback, "trace callback width");
    memcpy(&callback, &options->callback, sizeof callback);
    return leave(goose_sql_set_trace(callback, (uint64_t)(uintptr_t)options->context));
}
int32_t gs_administration_options_default(gs_administration_options *out)
{
    if (!record(out, sizeof *out, 0) || out->reserved32 != 0) return GS_MISUSE;
    *out = (gs_administration_options){ .struct_size = sizeof *out, .abi_revision = GS_ABI_REVISION,
        .execution = { .struct_size = sizeof(gs_execution_options), .abi_revision = GS_ABI_REVISION },
        .integrity = GS_INTEGRITY_FULL, .pages_per_step = 128, .sort_bytes = 262144,
        .bitmap_bytes = 262144, .byte_limit = INT64_MAX };
    return gs_execution_options_default(&out->execution);
}
int32_t gs_create(const uint8_t *path, uint64_t length, const gs_open_options *options, gs_connection *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!open_valid(options)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (out == NULL || out->runtime_id != 0 || out->object_id != 0 || options->flags != 0 ||
        options->clean_frames > INT64_MAX || options->pin_capacity > INT64_MAX ||
        !execution_ranges(&options->execution)) return leave(fail(0));
    struct public_path parsed;
    if (!split_path(path, length, &parsed)) return leave(fail(0));
    gs_c_api_OpenConfig_g8 config = configuration(options);
    gs_error_Info_g8 info;
    status = goose_sql_open_create(parsed.directory, parsed.name, &config, &out->runtime_id, &out->object_id, &info);
    public_error(&boundary_error, &info);
    return leave(status);
}

static gs_c_api_OpenConfig_g8 execution_configuration(const gs_execution_options *p)
{
    gs_c_api_OpenConfig_g8 c = {0};
    configure_execution(&c, p);
    return c;
}
int32_t gs_prepare(gs_connection connection, const uint8_t *sql, uint64_t length, gs_statement *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL || out->runtime_id != 0 || out->object_id != 0 || !bytes(sql, length)) return leave(fail(0));
    return leave(goose_sql_prepare(connection.runtime_id, connection.object_id, slice(sql, length), &out->runtime_id, &out->object_id));
}
int32_t gs_prepare_with_options(gs_connection connection, const uint8_t *sql, uint64_t length,
    const gs_execution_options *options, gs_statement *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!execution_valid(options)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (out == NULL || out->runtime_id != 0 || out->object_id != 0 || !bytes(sql, length) ||
        !execution_ranges(options)) return leave(fail(0));
    gs_c_api_OpenConfig_g8 c = execution_configuration(options);
    return leave(goose_sql_prepare_with_options(connection.runtime_id, connection.object_id, slice(sql, length),
        &c, &out->runtime_id, &out->object_id));
}
STATEMENT_UNARY(gs_step, goose_sql_step)
int32_t gs_bind_name(gs_statement statement, const uint8_t *name, uint64_t length, const gs_value *value)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!bytes(name, length) || length == 0 || !value_shape(value)) return leave(fail(0));
    return leave(goose_sql_bind_name(statement.runtime_id, statement.object_id, slice(name, length),
        private_type(value->descriptor), value->is_null, value->integer, value->real, slice(value->bytes.data, value->bytes.size)));
}
static void public_error(gs_error_details *out, const gs_error_Info_g8 *p)
{
    out->category = p->status_g; out->subcode = p->subcode_g;
    out->phase = p->phase_g; out->effect = p->effect_g;
    out->span_start = p->start_g; out->span_end = p->end_g;
    out->object_id = p->object_g; out->constraint_id = p->constraint_g; out->row = p->row_g;
    out->native_status = p->native_status_g; out->platform_code = p->platform_code_g;
    out->native_cleanup_code = p->native_cleanup_code_g; out->cleanup_status = p->cleanup_status_g;
    out->rollback_status = p->rollback_status_g; out->restore_status = p->restore_status_g;
    out->thaw_status = p->thaw_status_g; out->secondary_native_status = p->secondary_native_status_g;
    out->secondary_platform_code = p->secondary_platform_code_g; out->secondary_subcode = p->secondary_subcode_g;
    out->host_code = p->host_code_g; out->required_bytes = p->required_g; out->available_bytes = p->available_g;
}
static int32_t error_info(uint64_t runtime, uint64_t object, int32_t kind, gs_error_details *out)
{
    if (!record(out, sizeof *out, 0) || out->reserved32 != 0) return fail(GS_SUBCODE_ABI_MISMATCH);
    gs_error_Info_g8 info;
    int32_t status = goose_sql_error_info(runtime, object, kind, &info);
    if (status == GS_OK) public_error(out, &info);
    return status;
}
int32_t gs_error_info(gs_statement statement, gs_error_details *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(error_info(statement.runtime_id, statement.object_id, 2, out));
}
int32_t gs_connection_error_info(gs_connection connection, gs_error_details *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(error_info(connection.runtime_id, connection.object_id, 1, out));
}
static int32_t error_message(uint64_t runtime, uint64_t object, int32_t kind, uint8_t *output, uint64_t capacity, uint64_t *required)
{
    if (required == NULL || !bytes(output, capacity)) return fail(0);
    return goose_sql_error_message_copy(runtime, object, kind, slice(output, capacity), required);
}
int32_t gs_error_message_copy(gs_statement statement, uint8_t *output, uint64_t capacity, uint64_t *required)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(error_message(statement.runtime_id, statement.object_id, 2, output, capacity, required));
}
int32_t gs_connection_error_message_copy(gs_connection connection, uint8_t *output, uint64_t capacity, uint64_t *required)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(error_message(connection.runtime_id, connection.object_id, 1, output, capacity, required));
}
int32_t gs_transaction_state(gs_connection connection, uint32_t *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    return leave(goose_sql_transaction_state(connection.runtime_id, connection.object_id, out));
}
int32_t gs_get_limits(gs_connection connection, gs_limits *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!limits_valid(out)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    gs_memory_Limits_g9 limits;
    status = goose_sql_get_limits(connection.runtime_id, connection.object_id, &limits);
    if (status == GS_OK) {
        out->clean_bytes = limits.clean_g; out->dirty_bytes = limits.dirty_g;
        out->query_bytes = limits.query_g; out->metadata_bytes = limits.metadata_g;
        out->private_database_bytes = limits.private_db_g; out->total_bytes = limits.total_g;
    }
    return leave(status);
}
int32_t gs_set_limits(gs_connection connection, const gs_limits *limits)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!limits_valid(limits)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    gs_memory_Limits_g9 p = { limits->clean_bytes, limits->dirty_bytes, limits->query_bytes,
        limits->metadata_bytes, limits->private_database_bytes, limits->total_bytes };
    return leave(goose_sql_set_limits(connection.runtime_id, connection.object_id, p));
}
static int parameter_sets_valid(const gs_parameter_set *sets, uint64_t count)
{
    if (count > INT64_MAX / sizeof *sets || !bytes(sets, count * sizeof *sets)) return 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (!record(&sets[i], sizeof sets[i], 0)) return -1;
        if (sets[i].count > INT64_MAX / sizeof(gs_value) ||
            !bytes(sets[i].values, sets[i].count * sizeof(gs_value))) return 0;
    }
    return 1;
}
int32_t gs_execute(gs_statement statement, uint64_t *affected)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (affected == NULL) return leave(fail(0));
    return leave(goose_sql_execute(statement.runtime_id, statement.object_id, affected));
}
int32_t gs_query(gs_connection connection, const uint8_t *sql, uint64_t length, const gs_parameter_set *parameters, gs_statement *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!bytes(sql, length) || out == NULL || out->runtime_id != 0 || out->object_id != 0) return leave(fail(0));
    gs_parameter_set empty = { .struct_size = sizeof empty, .abi_revision = GS_ABI_REVISION };
    if (parameters == NULL) parameters = &empty;
    int valid = parameter_sets_valid(parameters, 1);
    if (valid != 1) return leave(fail(valid < 0 ? GS_SUBCODE_ABI_MISMATCH : 0));
    struct public_many_input input = { parameters, 1 };
    return leave(goose_sql_query(connection.runtime_id, connection.object_id, slice(sql, length), (uint64_t)(uintptr_t)&input,
        &out->runtime_id, &out->object_id));
}
int32_t gs_statement_counters(gs_statement statement, gs_statement_counters_info *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0) || out->reserved32 != 0) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    gs_statement_metrics_Snapshot_g20 p;
    status = goose_sql_statement_counters(statement.runtime_id, statement.object_id, &p);
    if (status == GS_OK) {
        out->version = p.version_g; out->epoch = p.epoch_g;
        out->rows_scanned = p.counters_g.rows_scanned_g; out->rows_emitted = p.counters_g.rows_emitted_g;
        out->index_probes = p.counters_g.index_probes_g; out->key_comparisons = p.counters_g.key_comparisons_g;
        out->decoded_bytes = p.counters_g.decoded_bytes_g; out->cache_hits = p.counters_g.cache_hits_g;
        out->cache_misses = p.counters_g.cache_misses_g; out->peak_live_bytes = p.counters_g.peak_live_bytes_g;
        out->peak_retained_bytes = p.counters_g.peak_retained_bytes_g; out->spill_bytes_written = p.counters_g.spill_bytes_written_g;
        out->spill_bytes_read = p.counters_g.spill_bytes_read_g; out->hash_partitions = p.counters_g.hash_partitions_g;
        out->sort_runs = p.counters_g.sort_runs_g; out->work_units = p.counters_g.work_units_g;
        out->native_read_bytes = p.counters_g.native_read_bytes_g; out->native_write_bytes = p.counters_g.native_write_bytes_g;
        out->sync_operations = p.counters_g.sync_operations_g; out->journal_bytes_written = p.counters_g.journal_bytes_written_g;
        out->logical_mutation_bytes = p.counters_g.logical_mutation_bytes_g;
        for (unsigned i = 0; i < 4; ++i) { out->timings_ns[i] = p.timings_ns_g.e[i]; out->active[i] = p.active_g.e[i]; }
    }
    return leave(status);
}
int32_t gs_set_temporary_directory(gs_connection connection, const uint8_t *path, uint64_t length)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!bytes(path, length) || (length != 0 && memchr(path, 0, (size_t)length) != NULL)) return leave(fail(0));
    return leave(goose_sql_set_temporary_directory(connection.runtime_id, connection.object_id, slice(path, length)));
}

static void public_arrow_schema(struct ArrowSchema *out, const gs_arrow_native_Schema_g15 *p)
{
    out->format = (const char *)(uintptr_t)p->format_g;
    out->name = (const char *)(uintptr_t)p->name_g;
    out->metadata = (const char *)(uintptr_t)p->metadata_g;
    out->flags = p->flags_g; out->n_children = p->n_children_g;
    out->children = (struct ArrowSchema **)(uintptr_t)p->children_g;
    out->dictionary = (struct ArrowSchema *)(uintptr_t)p->dictionary_g;
    _Static_assert(sizeof out->release == sizeof p->release_g, "Arrow release address width");
    memcpy(&out->release, &p->release_g, sizeof out->release);
    out->private_data = (void *)(uintptr_t)p->private_data_g;
}
static void public_arrow_array(struct ArrowArray *out, const gs_arrow_native_Array_g15 *p)
{
    out->length = p->length_g; out->null_count = p->null_count_g; out->offset = p->offset_g;
    out->n_buffers = p->n_buffers_g; out->n_children = p->n_children_g;
    out->buffers = (const void **)(uintptr_t)p->buffers_g;
    out->children = (struct ArrowArray **)(uintptr_t)p->children_g;
    out->dictionary = (struct ArrowArray *)(uintptr_t)p->dictionary_g;
    _Static_assert(sizeof out->release == sizeof p->release_g, "Arrow release address width");
    memcpy(&out->release, &p->release_g, sizeof out->release);
    out->private_data = (void *)(uintptr_t)p->private_data_g;
}
int32_t gs_step_batch(gs_statement statement, uint64_t max_rows, uint64_t byte_budget,
    struct ArrowSchema *schema, struct ArrowArray *array)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (schema == NULL || array == NULL || schema->release != NULL || array->release != NULL) return leave(fail(0));
    gs_arrow_native_Schema_g15 private_schema = {0};
    gs_arrow_native_Array_g15 private_array = {0};
    status = goose_sql_step_batch(statement.runtime_id, statement.object_id, max_rows, byte_budget, &private_schema, &private_array);
    struct ArrowSchema owned_schema;
    struct ArrowArray owned_array;
    public_arrow_schema(&owned_schema, &private_schema); public_arrow_array(&owned_array, &private_array);
    if (status == GS_ROW && owned_schema.release != NULL && owned_array.release != NULL) {
        *schema = owned_schema; *array = owned_array;
    } else {
        if (owned_array.release != NULL) owned_array.release(&owned_array);
        if (owned_schema.release != NULL) owned_schema.release(&owned_schema);
        if (status == GS_ROW) status = GS_CORRUPT;
    }
    return leave(status);
}
int32_t gs_export_memory_stats(gs_export_memory_statistics *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    gs_arrow_native_Stats_g15 p = { .struct_size_g = sizeof p, .abi_revision_g = GS_ABI_REVISION };
    status = goose_sql_export_stats(&p);
    if (status == GS_OK) {
        out->retained_bytes = p.retained_bytes_g; out->peak_bytes = p.peak_bytes_g; out->cap_bytes = p.cap_bytes_g;
        out->live_schema_nodes = p.live_schema_nodes_g; out->live_array_nodes = p.live_array_nodes_g; out->export_count = p.export_count_g;
    }
    return leave(status);
}
int32_t gs_set_export_limit(uint64_t limit)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(goose_sql_set_export_limit(limit));
}
int32_t gs_backup_step(gs_backup_job job, uint64_t pages)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    uint64_t runtime = job.runtime_id, object = job.object_id;
    return leave(goose_sql_backup_operation(1, &runtime, &object, pages));
}
int32_t gs_backup_finish(gs_backup_job *job)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (job == NULL) return leave(fail(0));
    return leave(goose_sql_backup_operation(3, &job->runtime_id, &job->object_id, 0));
}
int32_t gs_backup_cancel(gs_backup_job *job)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (job == NULL) return leave(fail(0));
    return leave(goose_sql_backup_operation(4, &job->runtime_id, &job->object_id, 0));
}
int32_t gs_retry_job_cleanup(gs_backup_job *job)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (job == NULL) return leave(fail(0));
    return leave(goose_sql_backup_operation(5, &job->runtime_id, &job->object_id, 0));
}
int32_t gs_retry_cleanup(gs_connection connection, const gs_execution_options *options)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!execution_valid(options)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (!execution_ranges(options)) return leave(fail(0));
    gs_c_api_OpenConfig_g8 config = execution_configuration(options);
    return leave(goose_sql_retry_cleanup(connection.runtime_id, connection.object_id, &config));
}
int32_t gs_execute_many(gs_statement statement, const gs_parameter_set *sets, uint64_t count,
    uint32_t mode, gs_execute_many_result *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    if (mode != GS_EXECUTE_MANY_DEFAULT && mode != GS_ATOMIC && mode != GS_EACH_AUTOCOMMIT) return leave(fail(0));
    int valid = parameter_sets_valid(sets, count);
    if (valid != 1) return leave(fail(valid < 0 ? GS_SUBCODE_ABI_MISMATCH : 0));
    struct public_many_input input = { sets, count };
    out->failed_index = UINT64_MAX; out->completed = 0; out->affected_rows = 0; out->cleanup_status = 0;
    status = goose_sql_execute_many(statement.runtime_id, statement.object_id, (uint64_t)(uintptr_t)&input,
        count, mode, &out->failed_index, &out->completed, &out->affected_rows, &out->cleanup_status);
    out->category = status;
    return leave(status);
}
int32_t gs_memory_stats(gs_connection connection, gs_memory_statistics *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!record(out, sizeof *out, 0)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    return leave(goose_sql_memory_stats(connection.runtime_id, connection.object_id,
        (sl_u64){out->live_bytes, 6}, (sl_u64){out->retained_bytes, 6},
        (sl_u64){out->pending_bytes, 6}, (sl_u64){out->grants, 6},
        &out->runtime_retained_bytes, &out->runtime_peak_bytes, &out->runtime_limit_bytes));
}


static int administration_header_valid(const gs_administration_options *p)
{
    return record(p, sizeof *p, 0) && p->reserved32 == 0 && execution_valid(&p->execution);
}
static int progress_header_valid(const gs_backup_progress_info *p)
{
    return record(p, sizeof *p, 0) && p->reserved32 == 0 && manifest_header_valid(&p->manifest);
}
static int32_t administration(uint32_t action, gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_backup_manifest *manifest, const gs_administration_options *options,
    gs_backup_progress_info *progress, gs_integrity_result *integrity, gs_backup_job *cleanup)
{
    if (!administration_header_valid(options)) return fail(GS_SUBCODE_ABI_MISMATCH);
    if (manifest != NULL && !manifest_header_valid(manifest)) return fail(GS_SUBCODE_ABI_MISMATCH);
    if (progress != NULL && !progress_header_valid(progress)) return fail(GS_SUBCODE_ABI_MISMATCH);
    if (integrity != NULL && (!record(integrity, sizeof *integrity, 0) || integrity->reserved32 != 0))
        return fail(GS_SUBCODE_ABI_MISMATCH);
    if (!execution_ranges(&options->execution) || options->sort_bytes > INT64_MAX || options->bitmap_bytes > INT64_MAX ||
        options->byte_limit > INT64_MAX || cleanup == NULL || cleanup->runtime_id != 0 || cleanup->object_id != 0 ||
        (manifest != NULL && manifest->restored > 1)) return fail(0);
    struct public_path parsed = {0};
    if (action != 6 && !split_path(path, length, &parsed)) return fail(0);
    gs_c_api_OpenConfig_g8 config = execution_configuration(&options->execution);
    return goose_sql_administration(action, connection.runtime_id, connection.object_id, parsed.directory, parsed.name,
        &config, options->integrity, options->pages_per_step, (int64_t)options->sort_bytes, (int64_t)options->bitmap_bytes, options->byte_limit,
        (uint64_t)(uintptr_t)manifest, (uint64_t)(uintptr_t)progress, (uint64_t)(uintptr_t)integrity,
        &cleanup->runtime_id, &cleanup->object_id);
}
int32_t gs_backup_begin(gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_administration_options *options, gs_backup_job *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(administration(1, connection, path, length, NULL, options, NULL, NULL, out));
}
int32_t gs_restore_begin(gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_backup_manifest *manifest, const gs_administration_options *options, gs_backup_job *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    return leave(administration(2, connection, path, length, manifest, options, NULL, NULL, out));
}
int32_t gs_backup_progress(gs_backup_job job, gs_backup_progress_info *out)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (!progress_header_valid(out)) return leave(fail(GS_SUBCODE_ABI_MISMATCH));
    return leave(goose_sql_backup_progress(job.runtime_id, job.object_id, (uint64_t)(uintptr_t)out));
}
int32_t gs_backup(gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_administration_options *options, gs_backup_progress_info *out, gs_backup_job *cleanup)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    return leave(administration(3, connection, path, length, NULL, options, out, NULL, cleanup));
}
int32_t gs_restore(gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_backup_manifest *manifest, const gs_administration_options *options,
    gs_backup_progress_info *out, gs_backup_job *cleanup)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    return leave(administration(4, connection, path, length, manifest, options, out, NULL, cleanup));
}
int32_t gs_compact_to(gs_connection connection, const uint8_t *path, uint64_t length,
    const gs_administration_options *options, gs_backup_progress_info *out, gs_backup_job *cleanup)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    return leave(administration(5, connection, path, length, NULL, options, out, NULL, cleanup));
}
int32_t gs_integrity_check(gs_connection connection, const gs_administration_options *options,
    gs_integrity_result *out, gs_backup_job *cleanup)
{
    int32_t status = enter(); if (status != GS_OK) return status;
    if (out == NULL) return leave(fail(0));
    return leave(administration(6, connection, NULL, 0, NULL, options, NULL, out, cleanup));
}
