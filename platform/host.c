#include "host.h"
#include "internal.h"

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(gs_host_metadata) == 104, "host metadata ABI");
_Static_assert(offsetof(gs_host_metadata, null_policy) == 20, "host null policy ABI");
_Static_assert(sizeof(gs_host_definition) == 160, "host definition ABI");
_Static_assert(sizeof(gs_host_result) == 144, "host result ABI");

#define HOST_KIND UINT32_C(3)
#define NO_SLOT UINT32_MAX

struct registration {
    gs_host_metadata metadata;
    void *context;
    gs_host_scalar_callback scalar;
    gs_host_begin_callback begin;
    gs_host_next_callback next_batch;
    gs_host_end_callback end;
    uint32_t generation, next_free, live, callbacks;
    uint64_t snapshots;
};
struct snapshot {
    void *host;
    uint32_t registration, generation, next_free, live, terminal;
};
struct host_context {
    struct registration *registrations;
    struct snapshot *snapshots;
    uint8_t *metadata;
    uint64_t retained, metadata_stride, epoch;
    uint64_t registration_count, snapshot_count, callbacks;
    uint64_t retired_registrations, retired_snapshots;
    uint64_t active_executions, active_cursors;
    uint32_t registration_capacity, snapshot_capacity;
    uint32_t free_registration, free_snapshot;
};
struct gs_result_builder {
    gs_host_result *out;
    const gs_host_storage *storage;
    const gs_host_policy *policy;
    gs_type expected;
    uint32_t setters, errors_only;
    int32_t status, declared_error;
};
struct gs_host_batch_builder {
    gs_host_batch_result *out;
    const gs_host_storage *storage;
    const gs_host_metadata *metadata;
    uint64_t max_rows, budget;
    uint32_t setters;
    int32_t status;
};

static _Thread_local uint32_t callback_active;
static _Thread_local gs_result_builder *active_result;
static _Thread_local gs_host_batch_builder *active_batch;
#ifdef GS_HOST_TESTING
static uint64_t allocation_failure;
void gs_host_test_fail_allocation(uint64_t ordinal) { allocation_failure = ordinal; }
#endif

static int header(const void *record, size_t size)
{
    if (record == NULL)
        return 0;
    const uint32_t *words = record;
    return words[0] == size && words[1] == GS_ABI_REVISION;
}
static int region(const void *data, uint64_t count, size_t width, size_t alignment)
{
    if (count > SIZE_MAX / width)
        return 0;
    if (count == 0)
        return 1;
    return data != NULL && (uintptr_t)data % alignment == 0 &&
           (uintptr_t)data <= UINTPTR_MAX - (size_t)count * width;
}
static int bytes_valid(gs_bytes bytes)
{
    return region(bytes.data, bytes.size, 1, 1);
}
static int empty(const void *data, uint64_t size) { return data == NULL && size == 0; }
static int type_equal(gs_type a, gs_type b)
{
    return a.tag == b.tag && a.precision == b.precision && a.scale == b.scale &&
           a.collation == b.collation;
}
static int type_zero(gs_type t)
{
    return t.tag == 0 && t.precision == 0 && t.scale == 0 && t.collation == 0;
}
static int type_valid(gs_type t)
{
    if (t.tag < GS_TYPE_BOOLEAN || t.tag > GS_TYPE_TIMESTAMP)
        return 0;
    if (t.tag == GS_TYPE_DECIMAL)
        return t.precision >= 1 && t.precision <= 18 && t.scale <= t.precision &&
               t.collation == 0;
    return t.precision == 0 && t.scale == 0 &&
           t.collation == (t.tag == GS_TYPE_TEXT ? GS_COLLATION_BINARY : 0);
}
static int real_zero(double value)
{
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits == 0;
}
static int value_valid(const gs_value *value, gs_type expected)
{
    if (value == NULL || !type_equal(value->descriptor, expected) ||
        value->reserved != 0 || value->is_null > 1)
        return 0;
    if (value->is_null)
        return value->integer == 0 && real_zero(value->real) &&
               empty(value->bytes.data, value->bytes.size);
    if (expected.tag == GS_TYPE_TEXT || expected.tag == GS_TYPE_BLOB)
        return value->integer == 0 && real_zero(value->real) && bytes_valid(value->bytes);
    if (expected.tag == GS_TYPE_DOUBLE)
        return value->integer == 0 && empty(value->bytes.data, value->bytes.size);
    return real_zero(value->real) && empty(value->bytes.data, value->bytes.size);
}
static int sql_error(int32_t code) { return code >= GS_SYNTAX && code <= GS_COMMIT_UNKNOWN; }
static int32_t native_status(int32_t code)
{
    if (code == GS_NATIVE_OK) return GS_OK;
    if (code == GS_NATIVE_BUSY) return GS_BUSY;
    if (code == GS_NATIVE_NOMEM || code == GS_NATIVE_EXHAUSTED) return GS_LIMIT;
    if (code == GS_NATIVE_IO) return GS_IO;
    return GS_MISUSE;
}
int32_t gs_host_api_guard(void)
{
    int32_t status = native_status(gs_native_owner_check(NULL));
    if (status != GS_OK)
        return status;
    return callback_active ? GS_MISUSE : GS_OK;
}
static int32_t context_get(uint64_t id, struct host_context **out)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK)
        return status;
    intptr_t value;
    status = native_status(gs_native_lookup(id, HOST_KIND, &value, NULL));
    if (status == GS_OK)
        *out = (struct host_context *)value;
    return status;
}
static uint64_t local_id(uint32_t index, uint32_t generation)
{
    return ((uint64_t)generation << 32) | ((uint64_t)index + 1);
}
static struct registration *registration_get(struct host_context *c, uint64_t id)
{
    uint32_t low = (uint32_t)id;
    if (low == 0 || low > c->registration_capacity)
        return NULL;
    struct registration *r = &c->registrations[low - 1];
    return r->live && r->generation == (uint32_t)(id >> 32) ? r : NULL;
}
static struct snapshot *snapshot_get(struct host_context *c, uint64_t id)
{
    uint32_t low = (uint32_t)id;
    if (low == 0 || low > c->snapshot_capacity)
        return NULL;
    struct snapshot *s = &c->snapshots[low - 1];
    return s->live && s->generation == (uint32_t)(id >> 32) ? s : NULL;
}
static int add_region(uint64_t *size, uint64_t count, size_t width, size_t alignment,
                      uint64_t *offset)
{
    uint64_t padding = (alignment - *size % alignment) % alignment;
    if (*size > SIZE_MAX - padding || count > (SIZE_MAX - *size - padding) / width)
        return 0;
    *size += padding;
    if (offset != NULL)
        *offset = *size;
    *size += count * width;
    return 1;
}
static int config_valid(const gs_host_config *config)
{
    return header(config, sizeof(*config)) && config->reserved == 0 &&
           config->registration_capacity != 0 && config->registration_capacity != UINT32_MAX &&
           config->snapshot_capacity != UINT32_MAX;
}
static int allocation_layout(const gs_host_config *config, uint64_t *bytes,
                              uint64_t *regs, uint64_t *snaps, uint64_t *meta,
                              uint64_t *stride)
{
    uint64_t size = sizeof(struct host_context), slot = config->metadata_bytes_per_registration;
    if (!add_region(&slot, 0, 1, _Alignof(max_align_t), NULL) ||
        !add_region(&size, config->registration_capacity, sizeof(struct registration),
                    _Alignof(struct registration), regs) ||
        !add_region(&size, config->snapshot_capacity, sizeof(struct snapshot),
                    _Alignof(struct snapshot), snaps) ||
        !add_region(&size, 0, 1, _Alignof(max_align_t), meta) ||
        (slot != 0 && config->registration_capacity > (SIZE_MAX - size) / slot))
        return 0;
    size += slot * config->registration_capacity;
    *stride = slot;
    *bytes = size;
    return 1;
}
int32_t gs_host_allocation_size(const gs_host_config *config, uint64_t *bytes)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    if (!config_valid(config) || bytes == NULL) return GS_MISUSE;
    uint64_t regs, snaps, meta, stride;
    if (!allocation_layout(config, bytes, &regs, &snaps, &meta, &stride)) return GS_LIMIT;
    return GS_OK;
}
int32_t gs_host_create(const gs_host_config *config, uint64_t *id, gs_native_error *error)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    if (!config_valid(config) || id == NULL) return GS_MISUSE;
    *id = 0;
    uint64_t size, regs, snaps, meta, stride;
    if (!allocation_layout(config, &size, &regs, &snaps, &meta, &stride) ||
        size > config->memory_budget)
        return GS_LIMIT;
#ifdef GS_HOST_TESTING
    if (allocation_failure != 0 && --allocation_failure == 0) return GS_LIMIT;
#endif
    struct host_context *c = calloc(1, (size_t)size);
    if (c == NULL) return GS_LIMIT;
    status = native_status(gs_native_reserve(id, error));
    if (status != GS_OK) { free(c); return status; }
    c->registrations = (struct registration *)((uint8_t *)c + regs);
    c->snapshots = (struct snapshot *)((uint8_t *)c + snaps);
    c->metadata = (uint8_t *)c + meta;
    c->retained = size;
    c->metadata_stride = stride;
    c->registration_capacity = config->registration_capacity;
    c->snapshot_capacity = config->snapshot_capacity;
    c->free_registration = 0;
    c->free_snapshot = config->snapshot_capacity ? 0 : NO_SLOT;
    c->epoch = 1;
    for (uint32_t i = 0; i < c->registration_capacity; ++i) {
        c->registrations[i].generation = 1;
        c->registrations[i].next_free = i + 1 == c->registration_capacity ? NO_SLOT : i + 1;
    }
    for (uint32_t i = 0; i < c->snapshot_capacity; ++i) {
        c->snapshots[i].generation = 1;
        c->snapshots[i].next_free = i + 1 == c->snapshot_capacity ? NO_SLOT : i + 1;
    }
    gs_native_activate(*id, (intptr_t)c, HOST_KIND);
    return GS_OK;
}
int32_t gs_host_destroy(uint64_t *id)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    if (id == NULL) return GS_MISUSE;
    struct host_context *c;
    status = context_get(*id, &c);
    if (status != GS_OK) return status;
    if (c->registration_count || c->snapshot_count || c->callbacks ||
        c->active_executions || c->active_cursors)
        return GS_BUSY;
    gs_native_forget(*id);
    free(c);
    *id = 0;
    return GS_OK;
}
int32_t gs_host_get_stats(uint64_t id, gs_host_stats *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!header(out, sizeof(*out))) return GS_MISUSE;
    *out = (gs_host_stats){ .struct_size = sizeof(*out), .abi_revision = GS_ABI_REVISION,
        .retained_bytes = c->retained, .peak_bytes = c->retained, .epoch = c->epoch,
        .registrations = c->registration_count, .snapshots = c->snapshot_count,
        .callbacks = c->callbacks, .retired_registrations = c->retired_registrations,
        .retired_snapshots = c->retired_snapshots, .active_executions = c->active_executions,
        .active_cursors = c->active_cursors };
    return GS_OK;
}
int32_t gs_host_epoch(uint64_t id, uint64_t *epoch)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (epoch == NULL) return GS_MISUSE;
    *epoch = c->epoch;
    return GS_OK;
}
int32_t gs_host_set_activity(uint64_t id, uint64_t executions, uint64_t cursors)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    c->active_executions = executions;
    c->active_cursors = cursors;
    return GS_OK;
}

static int name_valid(gs_bytes name)
{
    return name.size != 0 && bytes_valid(name) && memchr(name.data, 0, (size_t)name.size) == NULL;
}
static int metadata_valid(const gs_host_metadata *m)
{
    if (!header(m, sizeof(*m))) return 0;
    if ((m->kind != GS_HOST_SCALAR && m->kind != GS_HOST_PROVIDER) ||
        m->volatility > GS_VOLATILE || m->external_effects > 1 || m->null_policy > GS_STRICT ||
        !name_valid(m->name) ||
        !region(m->arguments, m->argument_count, sizeof(gs_type), _Alignof(gs_type)))
        return 0;
    for (uint64_t i = 0; i < m->argument_count; ++i)
        if (!type_valid(m->arguments[i])) return 0;
    if (m->kind == GS_HOST_SCALAR)
        return type_valid(m->result_type) && empty(m->columns, m->column_count) &&
               m->estimated_rows == 0 && m->estimated_bytes == 0;
    if (m->null_policy != GS_CALL_ON_NULL || !type_zero(m->result_type) || m->column_count == 0 ||
        !region(m->columns, m->column_count, sizeof(gs_field), _Alignof(gs_field)))
        return 0;
    for (uint64_t i = 0; i < m->column_count; ++i) {
        const gs_field *f = &m->columns[i];
        if (!type_valid(f->descriptor) || f->nullable > 1 || f->reserved || !name_valid(f->name))
            return 0;
        for (uint64_t j = 0; j < i; ++j)
            if (f->name.size == m->columns[j].name.size &&
                memcmp(f->name.data, m->columns[j].name.data, (size_t)f->name.size) == 0)
                return 0;
    }
    return 1;
}
static int metadata_layout(const gs_host_metadata *m, uint64_t *size,
                           uint64_t *args, uint64_t *columns, uint64_t *name)
{
    *size = 0;
    if (!add_region(size, m->argument_count, sizeof(gs_type), _Alignof(gs_type), args) ||
        !add_region(size, m->column_count, sizeof(gs_field), _Alignof(gs_field), columns) ||
        !add_region(size, m->name.size, 1, 1, name)) return 0;
    for (uint64_t i = 0; i < m->column_count; ++i)
        if (!add_region(size, m->columns[i].name.size, 1, 1, NULL)) return 0;
    return 1;
}
int32_t gs_host_metadata_required(const gs_host_metadata *m, uint64_t *bytes)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    if (!metadata_valid(m) || bytes == NULL) return GS_MISUSE;
    uint64_t args, columns, name;
    return metadata_layout(m, bytes, &args, &columns, &name) ? GS_OK : GS_LIMIT;
}

static gs_host_metadata metadata_copy(const gs_host_metadata *m, uint8_t *base,
                                      uint64_t args, uint64_t columns, uint64_t name)
{
    gs_host_metadata copied = *m;
    copied.arguments = m->argument_count ? (const gs_type *)(base + args) : NULL;
    copied.columns = m->column_count ? (const gs_field *)(base + columns) : NULL;
    copied.name.data = base + name;
    if (m->argument_count) memcpy(base + args, m->arguments, (size_t)m->argument_count * sizeof(gs_type));
    if (m->column_count) memcpy(base + columns, m->columns, (size_t)m->column_count * sizeof(gs_field));
    memcpy(base + name, m->name.data, (size_t)m->name.size);
    uint64_t cursor = name + m->name.size;
    for (uint64_t i = 0; i < m->column_count; ++i) {
        gs_field *f = (gs_field *)(base + columns) + i;
        memcpy(base + cursor, m->columns[i].name.data, (size_t)m->columns[i].name.size);
        f->name.data = base + cursor;
        cursor += f->name.size;
    }
    return copied;
}
static int signature_equal(const gs_host_metadata *m, uint32_t kind, gs_bytes name,
                            uint64_t count, const gs_type *args)
{
    if (m->kind != kind || m->argument_count != count || m->name.size != name.size ||
        memcmp(m->name.data, name.data, (size_t)name.size) != 0) return 0;
    for (uint64_t i = 0; i < count; ++i)
        if (!type_equal(m->arguments[i], args[i])) return 0;
    return 1;
}
int32_t gs_host_register(uint64_t id, const gs_host_definition *definition, uint64_t *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!header(definition, sizeof(*definition))) return GS_MISUSE;
    const gs_host_metadata *m = &definition->metadata;
    if (!metadata_valid(m) || definition->reserved || out == NULL) return GS_MISUSE;
    if (m->kind == GS_HOST_SCALAR ?
        (definition->scalar == NULL || definition->begin || definition->next_batch || definition->end) :
        (definition->scalar != NULL || !definition->begin || !definition->next_batch || !definition->end))
        return GS_MISUSE;
    if (c->active_executions || c->active_cursors || c->callbacks) return GS_BUSY;
    if (c->epoch == UINT64_MAX || c->free_registration == NO_SLOT) return GS_LIMIT;
    for (uint32_t i = 0; i < c->registration_capacity; ++i)
        if (c->registrations[i].live && signature_equal(&c->registrations[i].metadata,
            m->kind, m->name, m->argument_count, m->arguments)) return GS_NAME;
    uint64_t size, args, columns, name;
    if (!metadata_layout(m, &size, &args, &columns, &name) || size > c->metadata_stride)
        return GS_LIMIT;
    uint32_t index = c->free_registration;
    struct registration *r = &c->registrations[index];
    uint8_t *base = c->metadata + index * c->metadata_stride;
    gs_host_metadata copied = metadata_copy(m, base, args, columns, name);
    c->free_registration = r->next_free;
    r->metadata = copied;
    r->context = definition->context;
    r->scalar = definition->scalar;
    r->begin = definition->begin;
    r->next_batch = definition->next_batch;
    r->end = definition->end;
    r->live = 1;
    ++c->registration_count;
    ++c->epoch;
    *out = local_id(index, r->generation);
    return GS_OK;
}
int32_t gs_host_unregister(uint64_t id, uint64_t registration)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    struct registration *r = registration_get(c, registration);
    if (r == NULL) return GS_MISUSE;
    if (r->callbacks || r->snapshots || c->active_executions || c->active_cursors) return GS_BUSY;
    if (c->epoch == UINT64_MAX) return GS_LIMIT;
    uint32_t index = (uint32_t)registration - 1, generation = r->generation;
    memset(r, 0, sizeof(*r));
    r->generation = generation;
    if (generation == UINT32_MAX) ++c->retired_registrations;
    else {
        ++r->generation;
        r->next_free = c->free_registration;
        c->free_registration = index;
    }
    --c->registration_count;
    ++c->epoch;
    return GS_OK;
}
int32_t gs_host_lookup(uint64_t id, uint32_t kind, gs_bytes name, uint64_t count,
                       const gs_type *args, uint64_t *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if ((kind != GS_HOST_SCALAR && kind != GS_HOST_PROVIDER) || !name_valid(name) ||
        !region(args, count, sizeof(gs_type), _Alignof(gs_type)) || out == NULL) return GS_MISUSE;
    for (uint64_t i = 0; i < count; ++i) if (!type_valid(args[i])) return GS_MISUSE;
    *out = 0;
    for (uint32_t i = 0; i < c->registration_capacity; ++i)
        if (c->registrations[i].live && signature_equal(&c->registrations[i].metadata,
            kind, name, count, args)) {
            *out = local_id(i, c->registrations[i].generation);
            return GS_OK;
        }
    return GS_NAME;
}
int32_t gs_host_describe(uint64_t id, uint64_t registration, gs_host_metadata *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!header(out, sizeof(*out))) return GS_MISUSE;
    struct registration *r = registration_get(c, registration);
    if (r == NULL) return GS_MISUSE;
    *out = r->metadata;
    return GS_OK;
}

static int policy_valid(const gs_host_policy *p)
{
    return header(p, sizeof(*p)) && p->reserved == 0 && p->allow_external_effects <= 1;
}
static int storage_valid(const gs_host_storage *s)
{
    return header(s, sizeof(*s)) && region(s->data, s->capacity, 1, 1);
}
int32_t gs_host_describe_copy(uint64_t id, uint64_t registration,
    const gs_host_storage *storage, gs_host_metadata *out, uint64_t *required)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!storage_valid(storage) || !header(out, sizeof(*out)) || required == NULL ||
        (storage->capacity && (uintptr_t)storage->data % _Alignof(max_align_t))) return GS_MISUSE;
    struct registration *r = registration_get(c, registration);
    if (r == NULL) return GS_MISUSE;
    uint64_t args, columns, name;
    if (!metadata_layout(&r->metadata, required, &args, &columns, &name)) return GS_LIMIT;
    if (*required > storage->capacity) return GS_LIMIT;
    *out = metadata_copy(&r->metadata, storage->data, args, columns, name);
    return GS_OK;
}

static int32_t arguments_check(const gs_host_metadata *m, uint64_t count, const gs_value *args)
{
    if (count != m->argument_count) return GS_TYPE;
    if (!region(args, count, sizeof(gs_value), _Alignof(gs_value))) return GS_MISUSE;
    for (uint64_t i = 0; i < count; ++i)
        if (!value_valid(&args[i], m->arguments[i])) return GS_TYPE;
    return GS_OK;
}
static int32_t permission(const gs_host_metadata *m, const gs_host_policy *p)
{
    return ((m->required_capabilities & ~p->allowed_capabilities) ||
            (m->external_effects && !p->allow_external_effects)) ? GS_READ_ONLY : GS_OK;
}
int32_t gs_host_check_call(uint64_t id, uint64_t registration, uint32_t kind,
    uint64_t count, const gs_value *args, const gs_host_policy *policy, gs_host_metadata *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!policy_valid(policy) || !header(out, sizeof(*out))) return GS_MISUSE;
    struct registration *r = registration_get(c, registration);
    if (r == NULL || r->metadata.kind != kind) return GS_MISUSE;
    status = permission(&r->metadata, policy);
    if (status == GS_OK) status = arguments_check(&r->metadata, count, args);
    if (status == GS_OK) *out = r->metadata;
    return status;
}

static void result_init(gs_host_result *out)
{
    *out = (gs_host_result){ .struct_size = sizeof(*out), .abi_revision = GS_ABI_REVISION };
}
static gs_result_builder result_builder(gs_host_result *out, const gs_host_storage *storage,
                                        const gs_host_policy *policy, gs_type expected,
                                        uint32_t errors_only)
{
    result_init(out);
    return (gs_result_builder){ .out = out, .storage = storage, .policy = policy,
        .expected = expected, .errors_only = errors_only, .status = GS_OK };
}
static int32_t setter_enter(gs_result_builder *builder)
{
    int32_t status = native_status(gs_native_owner_check(NULL));
    if (status != GS_OK) return status;
    if (!callback_active || builder == NULL || builder != active_result) return GS_MISUSE;
    if (builder->setters != 0) { builder->status = GS_MISUSE; return GS_MISUSE; }
    builder->setters = 1;
    return GS_OK;
}
int32_t gs_host_result_value(gs_result_builder *builder, const gs_value *value)
{
    int32_t status = setter_enter(builder);
    if (status != GS_OK) return status;
    if (builder->errors_only || !value_valid(value, builder->expected))
        return builder->status = GS_TYPE;
    uint64_t size = value->is_null ? 0 : value->bytes.size;
    builder->out->required_bytes = size;
    if (size > builder->policy->max_result_bytes || size > builder->storage->capacity)
        return builder->status = GS_LIMIT;
    builder->out->value = *value;
    if (size) memmove(builder->storage->data, value->bytes.data, (size_t)size);
    if (!value->is_null && (value->descriptor.tag == GS_TYPE_TEXT || value->descriptor.tag == GS_TYPE_BLOB))
        builder->out->value.bytes.data = size ? builder->storage->data : NULL;
    return GS_OK;
}
int32_t gs_host_result_null(gs_result_builder *builder, const gs_type *type)
{
    int32_t status = native_status(gs_native_owner_check(NULL));
    if (status != GS_OK) return status;
    if (!callback_active || builder == NULL || builder != active_result) return GS_MISUSE;
    if (type == NULL) {
        status = setter_enter(builder);
        if (status == GS_OK) builder->status = GS_TYPE;
        return status == GS_OK ? GS_TYPE : status;
    }
    gs_value value = { .descriptor = *type, .is_null = 1 };
    return gs_host_result_value(builder, &value);
}
int32_t gs_host_result_error(gs_result_builder *builder, const gs_host_error *error)
{
    int32_t status = setter_enter(builder);
    if (status != GS_OK) return status;
    if (!header(error, sizeof(*error))) return builder->status = GS_MISUSE;
    if (!sql_error(error->code) || error->reserved || !bytes_valid(error->message))
        return builder->status = GS_MISUSE;
    builder->declared_error = error->code;
    builder->out->host_code = error->code;
    builder->out->required_bytes = error->message.size;
    builder->out->subcode = error->subcode;
    builder->out->object_id = error->object_id;
    if (error->message.size > builder->policy->max_error_bytes ||
        error->message.size > builder->storage->capacity)
        return builder->status = GS_LIMIT;
    if (error->message.size)
        memmove(builder->storage->data, error->message.data, (size_t)error->message.size);
    builder->out->message = (gs_bytes){ error->message.size ? builder->storage->data : NULL,
                                      error->message.size };
    return builder->status = error->code;
}
static void callback_enter(struct host_context *c, struct registration *r,
                            gs_result_builder *result, gs_host_batch_builder *batch)
{
    ++c->callbacks;
    ++r->callbacks;
    callback_active = 1;
    active_result = result;
    active_batch = batch;
}
static void callback_leave(struct host_context *c, struct registration *r)
{
    active_batch = NULL;
    active_result = NULL;
    callback_active = 0;
    --r->callbacks;
    --c->callbacks;
}
static int32_t result_finish(gs_result_builder *b, int32_t returned, int require_setter)
{
    int32_t status = b->status;
    if (require_setter && b->setters == 0) status = GS_MISUSE;
    if (b->errors_only) {
        if (sql_error(returned)) b->out->host_code = returned;
        if (returned != GS_OK && !sql_error(returned)) status = GS_MISUSE;
        else if (b->setters == 0) status = returned;
        else if (returned == GS_OK || (b->declared_error && b->declared_error != returned))
            status = GS_MISUSE;
    }
    if (status != GS_OK) memset(&b->out->value, 0, sizeof(b->out->value));
    b->out->code = status;
    return status;
}
int32_t gs_host_invoke(uint64_t id, uint64_t registration, uint64_t count,
                       const gs_value *args, const gs_host_policy *policy,
                       const gs_host_storage *storage, gs_host_result *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!policy_valid(policy) || !storage_valid(storage) || !header(out, sizeof(*out))) return GS_MISUSE;
    struct registration *r = registration_get(c, registration);
    if (r == NULL || r->metadata.kind != GS_HOST_SCALAR) return GS_MISUSE;
    status = permission(&r->metadata, policy);
    if (status != GS_OK) return status;
    status = arguments_check(&r->metadata, count, args);
    if (status != GS_OK) return status;
    gs_result_builder b = result_builder(out, storage, policy, r->metadata.result_type, 0);
    callback_enter(c, r, &b, NULL);
    r->scalar(r->context, count, args, &b);
    callback_leave(c, r);
    return result_finish(&b, GS_OK, 1);
}

static void snapshot_release(struct host_context *c, struct snapshot *s)
{
    uint32_t index = (uint32_t)(s - c->snapshots), generation = s->generation;
    memset(s, 0, sizeof(*s));
    s->generation = generation;
    if (generation == UINT32_MAX) ++c->retired_snapshots;
    else {
        ++s->generation;
        s->next_free = c->free_snapshot;
        c->free_snapshot = index;
    }
}
int32_t gs_host_snapshot_begin(uint64_t id, uint64_t provider, uint64_t count,
    const gs_value *args, const gs_host_policy *policy, const gs_host_storage *storage,
    gs_host_result *out, uint64_t *snapshot)
{
    int32_t status = gs_host_api_guard();
    if (status != GS_OK) return status;
    if (snapshot == NULL) return GS_MISUSE;
    *snapshot = 0;
    struct host_context *c;
    status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!policy_valid(policy) || !storage_valid(storage) || !header(out, sizeof(*out)))
        return GS_MISUSE;
    struct registration *r = registration_get(c, provider);
    if (r == NULL || r->metadata.kind != GS_HOST_PROVIDER) return GS_MISUSE;
    status = permission(&r->metadata, policy);
    if (status != GS_OK) return status;
    status = arguments_check(&r->metadata, count, args);
    if (status != GS_OK) return status;
    if (c->free_snapshot == NO_SLOT) return GS_LIMIT;
    uint32_t index = c->free_snapshot;
    struct snapshot *s = &c->snapshots[index];
    c->free_snapshot = s->next_free;
    s->registration = (uint32_t)provider - 1;
    gs_result_builder b = result_builder(out, storage, policy, (gs_type){0}, 1);
    callback_enter(c, r, &b, NULL);
    int32_t returned = r->begin(r->context, count, args, &s->host, &b);
    callback_leave(c, r);
    status = result_finish(&b, returned, 0);
    if (returned == GS_OK && status != GS_OK) {
        /* Host success acquired an external resource even when its diagnostic
         * protocol is invalid. Cleanup is mandatory before reporting failure,
         * and cannot be denied by subsequently revoked capabilities. */
        uint64_t used = out->message.size;
        gs_host_storage tail = { .struct_size = sizeof(tail), .abi_revision = GS_ABI_REVISION,
            .data = storage->data == NULL ? NULL : storage->data + used,
            .capacity = storage->capacity - used };
        gs_host_result cleanup;
        gs_result_builder end = result_builder(&cleanup, &tail, policy, (gs_type){0}, 1);
        callback_enter(c, r, &end, NULL);
        int32_t end_status = r->end(r->context, s->host, GS_HOST_END_ERROR, &end);
        callback_leave(c, r);
        out->cleanup_code = result_finish(&end, end_status, 0);
        out->cleanup_host_code = cleanup.host_code;
        out->cleanup_subcode = cleanup.subcode;
        out->cleanup_object_id = cleanup.object_id;
        out->cleanup_required_bytes = cleanup.required_bytes;
        out->cleanup_message = cleanup.message;
        snapshot_release(c, s);
    } else if (returned == GS_OK) {
        s->live = 1;
        ++c->snapshot_count;
        ++r->snapshots;
        *snapshot = local_id(index, s->generation);
    } else snapshot_release(c, s);
    return status;
}

static int column_valid(const gs_column_view *v, const gs_field *field, uint64_t rows)
{
    if (!type_equal(v->descriptor, field->descriptor)) return 0;
    uint64_t validity = rows / 8 + (rows % 8 != 0);
    if (v->validity.size == 0) {
        if (v->validity.data != NULL) return 0;
    } else {
        if (v->validity.size != validity || !bytes_valid(v->validity)) return 0;
        if (rows % 8 && (v->validity.data[validity - 1] >> (rows % 8)) != 0) return 0;
        if (!field->nullable) {
            for (uint64_t i = 0; i < rows / 8; ++i)
                if (v->validity.data[i] != UINT8_MAX) return 0;
            if (rows % 8 && v->validity.data[validity - 1] != (uint8_t)((1u << (rows % 8)) - 1)) return 0;
        }
    }
    if (v->descriptor.tag == GS_TYPE_TEXT || v->descriptor.tag == GS_TYPE_BLOB) {
        if (!empty(v->integers.data, v->integers.size) || !empty(v->reals.data, v->reals.size) ||
            rows == UINT64_MAX || v->offsets.size != rows + 1 ||
            !region(v->offsets.data, v->offsets.size, sizeof(uint64_t), _Alignof(uint64_t)) ||
            !bytes_valid(v->bytes) || v->offsets.data[0] != 0 ||
            v->offsets.data[rows] != v->bytes.size) return 0;
        for (uint64_t i = 0; i < rows; ++i)
            if (v->offsets.data[i] > v->offsets.data[i + 1]) return 0;
        return 1;
    }
    if (!empty(v->bytes.data, v->bytes.size) || !empty(v->offsets.data, v->offsets.size)) return 0;
    if (v->descriptor.tag == GS_TYPE_DOUBLE)
        return empty(v->integers.data, v->integers.size) && v->reals.size == rows &&
               region(v->reals.data, rows, sizeof(double), _Alignof(double));
    return empty(v->reals.data, v->reals.size) && v->integers.size == rows &&
           region(v->integers.data, rows, sizeof(int64_t), _Alignof(int64_t));
}
static int batch_layout(const gs_batch_view *batch, uint64_t *size)
{
    *size = 0;
    if (!add_region(size, batch->column_count, sizeof(gs_column_view), _Alignof(gs_column_view), NULL)) return 0;
    for (uint64_t i = 0; i < batch->column_count; ++i) {
        const gs_column_view *v = &batch->columns[i];
        if (!add_region(size, v->integers.size, sizeof(int64_t), _Alignof(int64_t), NULL) ||
            !add_region(size, v->reals.size, sizeof(double), _Alignof(double), NULL) ||
            !add_region(size, v->offsets.size, sizeof(uint64_t), _Alignof(uint64_t), NULL) ||
            !add_region(size, v->bytes.size, 1, 1, NULL) ||
            !add_region(size, v->validity.size, 1, 1, NULL)) return 0;
    }
    return 1;
}
static void *batch_copy_region(uint8_t *base, uint64_t *cursor, const void *source,
                                uint64_t count, size_t width, size_t alignment)
{
    uint64_t offset;
    /* Exact same layout was admitted before the first byte is copied. */
    if (!add_region(cursor, count, width, alignment, &offset)) abort();
    if (count == 0) return NULL;
    memcpy(base + offset, source, (size_t)count * width);
    return base + offset;
}
int32_t gs_host_batch_publish(gs_host_batch_builder *b, const gs_batch_view *batch)
{
    int32_t status = native_status(gs_native_owner_check(NULL));
    if (status != GS_OK) return status;
    if (!callback_active || b == NULL || b != active_batch) return GS_MISUSE;
    if (b->setters != 0) return b->status = GS_MISUSE;
    b->setters = 1;
    if (!header(batch, sizeof(*batch))) return b->status = GS_MISUSE;
    if (batch->rows == 0 || batch->column_count != b->metadata->column_count ||
        !region(batch->columns, batch->column_count, sizeof(gs_column_view), _Alignof(gs_column_view)))
        return b->status = GS_MISUSE;
    for (uint64_t i = 0; i < batch->column_count; ++i)
        if (!column_valid(&batch->columns[i], &b->metadata->columns[i], batch->rows))
            return b->status = GS_TYPE;
    uint64_t size;
    if (!batch_layout(batch, &size)) { b->out->required_bytes = UINT64_MAX; return b->status = GS_LIMIT; }
    b->out->required_bytes = size;
    if (batch->rows > b->max_rows || size > b->budget || size > b->storage->capacity)
        return b->status = GS_LIMIT;
    uint8_t *base = b->storage->data;
    uint64_t cursor = batch->column_count * sizeof(gs_column_view);
    gs_column_view *columns = (gs_column_view *)base;
    for (uint64_t i = 0; i < batch->column_count; ++i) {
        const gs_column_view *v = &batch->columns[i];
        columns[i] = *v;
        columns[i].integers.data = batch_copy_region(base, &cursor, v->integers.data,
            v->integers.size, sizeof(int64_t), _Alignof(int64_t));
        columns[i].reals.data = batch_copy_region(base, &cursor, v->reals.data,
            v->reals.size, sizeof(double), _Alignof(double));
        columns[i].offsets.data = batch_copy_region(base, &cursor, v->offsets.data,
            v->offsets.size, sizeof(uint64_t), _Alignof(uint64_t));
        columns[i].bytes.data = batch_copy_region(base, &cursor, v->bytes.data, v->bytes.size, 1, 1);
        columns[i].validity.data = batch_copy_region(base, &cursor, v->validity.data, v->validity.size, 1, 1);
    }
    b->out->batch = *batch;
    b->out->batch.columns = columns;
    return GS_OK;
}
int32_t gs_host_snapshot_next(uint64_t id, uint64_t snapshot, uint64_t max_rows,
    uint64_t byte_budget, const gs_host_policy *policy, const gs_host_storage *storage,
    gs_host_batch_result *out, const gs_host_storage *error_storage, gs_host_result *error_out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (!policy_valid(policy) || !storage_valid(storage) || !storage_valid(error_storage) ||
        !header(out, sizeof(*out)) || !header(error_out, sizeof(*error_out)) || max_rows == 0 ||
        (storage->capacity && (uintptr_t)storage->data % _Alignof(max_align_t) != 0)) return GS_MISUSE;
    struct snapshot *s = snapshot_get(c, snapshot);
    if (s == NULL || s->terminal) return GS_MISUSE;
    struct registration *r = &c->registrations[s->registration];
    status = permission(&r->metadata, policy);
    if (status != GS_OK) { s->terminal = 1; return status; }
    *out = (gs_host_batch_result){ .struct_size = sizeof(*out), .abi_revision = GS_ABI_REVISION };
    gs_result_builder error = result_builder(error_out, error_storage, policy, (gs_type){0}, 1);
    gs_host_batch_builder batch = { .out = out, .storage = storage, .metadata = &r->metadata,
        .max_rows = max_rows, .budget = byte_budget < policy->max_result_bytes ? byte_budget : policy->max_result_bytes,
        .status = GS_OK };
    callback_enter(c, r, &error, &batch);
    int32_t returned = r->next_batch(r->context, s->host, max_rows, batch.budget, &batch, &error);
    callback_leave(c, r);
    if (returned == GS_ROW) {
        status = error.setters || batch.setters != 1 ? GS_MISUSE : batch.status;
        error_out->code = status;
    } else if (returned == GS_DONE) {
        status = batch.setters || error.setters ? GS_MISUSE : GS_DONE;
        error_out->code = status == GS_DONE ? GS_OK : status;
    } else {
        if (batch.setters && batch.status != GS_OK && returned == batch.status && !error.setters)
            status = batch.status;
        else {
            status = result_finish(&error, returned, 0);
            if (returned == GS_OK || batch.setters) status = GS_MISUSE;
        }
        error_out->code = status;
    }
    if (status != GS_OK) {
        memset(&out->batch, 0, sizeof(out->batch));
        s->terminal = 1;
        return status;
    }
    return GS_ROW;
}
int32_t gs_host_snapshot_end(uint64_t id, uint64_t *snapshot, uint32_t reason,
    int32_t primary_status, const gs_host_policy *policy, const gs_host_storage *storage,
    gs_host_result *out)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (snapshot == NULL || reason < GS_HOST_END_DONE || reason > GS_HOST_END_RESET ||
        (primary_status != GS_OK && !sql_error(primary_status)) || !policy_valid(policy) ||
        !storage_valid(storage) || !header(out, sizeof(*out))) return GS_MISUSE;
    struct snapshot *s = snapshot_get(c, *snapshot);
    if (s == NULL) return GS_MISUSE;
    struct registration *r = &c->registrations[s->registration];
    gs_result_builder b = result_builder(out, storage, policy, (gs_type){0}, 1);
    callback_enter(c, r, &b, NULL);
    int32_t returned = r->end(r->context, s->host, reason, &b);
    callback_leave(c, r);
    status = result_finish(&b, returned, 0);
    --r->snapshots;
    --c->snapshot_count;
    snapshot_release(c, s);
    *snapshot = 0;
    return primary_status == GS_OK ? status : primary_status;
}

#ifdef GS_HOST_TESTING
int32_t gs_host_test_epoch(uint64_t id, uint64_t epoch)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    if (epoch == 0) return GS_MISUSE;
    c->epoch = epoch;
    return GS_OK;
}
int32_t gs_host_test_generation(uint64_t id, uint64_t registration, uint32_t generation,
                                uint64_t *replacement)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    struct registration *r = registration_get(c, registration);
    if (r == NULL || replacement == NULL || generation == 0 || r->snapshots) return GS_MISUSE;
    r->generation = generation;
    *replacement = local_id((uint32_t)registration - 1, generation);
    return GS_OK;
}
int32_t gs_host_test_snapshot_generation(uint64_t id, uint64_t snapshot, uint32_t generation,
                                         uint64_t *replacement)
{
    struct host_context *c;
    int32_t status = context_get(id, &c);
    if (status != GS_OK) return status;
    struct snapshot *s = snapshot_get(c, snapshot);
    if (s == NULL || replacement == NULL || generation == 0) return GS_MISUSE;
    s->generation = generation;
    *replacement = local_id((uint32_t)snapshot - 1, generation);
    return GS_OK;
}
#endif

/* Only fixed carriers are marshalled. The already aligned callback arguments,
 * definition members and batch workspaces keep their existing borrowed lifetime. */
#define FROM_GOOSE(type, name) type name; memcpy(&name, goose_##name, sizeof(name))
#define TO_GOOSE(name) memcpy(goose_##name, &name, sizeof(name))

int32_t goose_sql_host_allocation_size(const void *goose_config, void *goose_bytes)
{
    FROM_GOOSE(gs_host_config, config);
    FROM_GOOSE(uint64_t, bytes);
    int32_t status = gs_host_allocation_size(&config, &bytes);
    TO_GOOSE(bytes);
    return status;
}

int32_t goose_sql_host_create(const void *goose_config, void *goose_id, void *goose_error)
{
    FROM_GOOSE(gs_host_config, config);
    FROM_GOOSE(uint64_t, id);
    FROM_GOOSE(gs_native_error, error);
    int32_t status = gs_host_create(&config, &id, &error);
    TO_GOOSE(id);
    TO_GOOSE(error);
    return status;
}

int32_t goose_sql_host_destroy(void *goose_id)
{
    FROM_GOOSE(uint64_t, id);
    int32_t status = gs_host_destroy(&id);
    if (status == GS_OK) TO_GOOSE(id);
    return status;
}

int32_t goose_sql_host_get_stats(uint64_t id, void *goose_out)
{
    FROM_GOOSE(gs_host_stats, out);
    int32_t status = gs_host_get_stats(id, &out);
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_epoch(uint64_t id, void *goose_epoch)
{
    uint64_t epoch;
    int32_t status = gs_host_epoch(id, &epoch);
    if (status == GS_OK) TO_GOOSE(epoch);
    return status;
}

int32_t goose_sql_host_register(uint64_t id, const void *goose_definition, void *goose_out)
{
    FROM_GOOSE(gs_host_definition, definition);
    uint64_t out;
    int32_t status = gs_host_register(id, &definition, &out);
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_lookup(uint64_t id, uint32_t kind, gs_bytes name, uint64_t count,
    uint64_t args, void *goose_out)
{
    FROM_GOOSE(uint64_t, out);
    int32_t status = gs_host_lookup(id, kind, name, count, (const gs_type *)(uintptr_t)args, &out);
    TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_describe(uint64_t id, uint64_t registration, void *goose_out)
{
    FROM_GOOSE(gs_host_metadata, out);
    int32_t status = gs_host_describe(id, registration, &out);
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_metadata_required(const void *goose_metadata, void *goose_bytes)
{
    FROM_GOOSE(gs_host_metadata, metadata);
    FROM_GOOSE(uint64_t, bytes);
    int32_t status = gs_host_metadata_required(&metadata, &bytes);
    TO_GOOSE(bytes);
    return status;
}

int32_t goose_sql_host_describe_copy(uint64_t id, uint64_t registration,
    const void *goose_storage, void *goose_out, void *goose_required)
{
    FROM_GOOSE(gs_host_storage, storage);
    FROM_GOOSE(gs_host_metadata, out);
    FROM_GOOSE(uint64_t, required);
    int32_t status = gs_host_describe_copy(id, registration, &storage, &out, &required);
    TO_GOOSE(required);
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_check_call(uint64_t id, uint64_t registration, uint32_t kind,
    uint64_t count, uint64_t args, const void *goose_policy, void *goose_out)
{
    FROM_GOOSE(gs_host_policy, policy);
    FROM_GOOSE(gs_host_metadata, out);
    int32_t status = gs_host_check_call(id, registration, kind, count,
        (const gs_value *)(uintptr_t)args, &policy, &out);
    if (status == GS_OK) TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_invoke(uint64_t id, uint64_t registration, uint64_t count,
    uint64_t args, const void *goose_policy, const void *goose_storage, void *goose_out)
{
    FROM_GOOSE(gs_host_policy, policy);
    FROM_GOOSE(gs_host_storage, storage);
    FROM_GOOSE(gs_host_result, out);
    int32_t status = gs_host_invoke(id, registration, count, (const gs_value *)(uintptr_t)args,
        &policy, &storage, &out);
    TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_snapshot_begin(uint64_t id, uint64_t provider, uint64_t count,
    uint64_t args, const void *goose_policy, const void *goose_storage, void *goose_out, void *goose_snapshot)
{
    FROM_GOOSE(gs_host_policy, policy);
    FROM_GOOSE(gs_host_storage, storage);
    FROM_GOOSE(gs_host_result, out);
    FROM_GOOSE(uint64_t, snapshot);
    int32_t status = gs_host_snapshot_begin(id, provider, count, (const gs_value *)(uintptr_t)args,
        &policy, &storage, &out, &snapshot);
    TO_GOOSE(out);
    TO_GOOSE(snapshot);
    return status;
}

int32_t goose_sql_host_snapshot_next(uint64_t id, uint64_t snapshot, uint64_t max_rows,
    uint64_t budget, const void *goose_policy, const void *goose_storage, void *goose_batch,
    const void *goose_error_storage, void *goose_out)
{
    FROM_GOOSE(gs_host_policy, policy);
    FROM_GOOSE(gs_host_storage, storage);
    FROM_GOOSE(gs_host_storage, error_storage);
    FROM_GOOSE(gs_host_batch_result, batch);
    FROM_GOOSE(gs_host_result, out);
    int32_t status = gs_host_snapshot_next(id, snapshot, max_rows, budget,
        &policy, &storage, &batch, &error_storage, &out);
    TO_GOOSE(batch);
    TO_GOOSE(out);
    return status;
}

int32_t goose_sql_host_snapshot_end(uint64_t id, void *goose_snapshot, uint32_t reason,
    int32_t primary, const void *goose_policy, const void *goose_storage, void *goose_out)
{
    FROM_GOOSE(gs_host_policy, policy);
    FROM_GOOSE(gs_host_storage, storage);
    FROM_GOOSE(gs_host_result, out);
    FROM_GOOSE(uint64_t, snapshot);
    int32_t status = gs_host_snapshot_end(id, &snapshot, reason, primary, &policy, &storage, &out);
    TO_GOOSE(out);
    TO_GOOSE(snapshot);
    return status;
}

#undef FROM_GOOSE
#undef TO_GOOSE

/* Sources informing the ownership boundary (not imported implementations):
 * https://sqlite.org/c3ref/result_blob.html -- transient results copied before
 * setter returns; here missing/repeated setters are errors rather than NULL.
 * https://sqlite.org/appfunc.html -- immutable registration metadata and effect
 * disclosure; this implementation deliberately rejects duplicate signatures.
 * https://docs.kernel.org/core-api/idr.html -- reserve identity before acquiring
 * an external resource. Fixed arrays give O(1) generational dispatch/allocation;
 * prepare lookup is O(R*(name bytes + arity)), metadata admission O(columns^2 +
 * bytes + arity), batch validation/copy O(columns + rows*columns + bytes).
 * Registry retained/peak storage is fixed at allocation_size; dispatch allocates
 * nothing and never retains borrowed input, batch, result, or host error bytes. */
