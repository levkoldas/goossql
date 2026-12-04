import .operation;
import .query_compile;
import .query_source;
import .host_native;
namespace gs_statement_options;

// Reference-free configuration shared by connection defaults, preparation and
// the exact-current C boundary. Execution budgets are initialized once per run.
struct Options {
    operation: gs_operation::Options = gs_operation::Options {},
    compilation_bytes: u64 = 8388608,
    query: gs_query_compile::Options = gs_query_compile::Options {},
    execution: gs_query_execute::Options = gs_query_execute::Options {},
    source: gs_query_source::Options = gs_query_source::Options {},
    policy: gs_host_native::Policy = gs_host_native::Policy {}
}
