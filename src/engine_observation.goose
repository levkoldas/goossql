import .engine_runtime;
namespace gs_engine_observation;

// Event-delta accounting and phase clocks are O(1), own no data, and never
// refresh SQL work/polling/I/O budgets. Nested scopes publish only work not
// already recorded by their children; equal-phase timing intervals do not nest.
struct Started { info: gs_error::Info = gs_error::Info {}, phase: i32 = 0, active: bool = false, timed: bool = false, remaining: u64 = 0, work_count: u64 = 0 }
fn phase_code(phase: i32) -> u32 {
    return if phase == gs_statement_metrics::PREPARE { gs_error::PREPARE }
        else if phase == gs_statement_metrics::CLEANUP { gs_error::CLEANUP }
        else if phase == gs_statement_metrics::SYNC { gs_error::COMMIT } else { gs_error::EXECUTE };
}
fn clock_error(status: i32, error: gs_native::Error, phase: i32) -> gs_error::Info {
    return gs_error::Info { status: gs_host::sql_native(status), phase: phase_code(phase), native_status: status,
        platform_code: error.platform_code, native_cleanup_code: error.cleanup_platform_code };
}
fn begin(h: gs_statement_pool::Handle, phase: i32) -> Started {
    let i = gs_statement_pool::index(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    if i < 0 { return Started { info: gs_error::Info { status: gs_memory::MISUSE, phase: phase_code(phase) } }; }
    let s .= gs_engine_runtime::statements.contexts[i]; var now: u64 = 0; var error = gs_native::Error {};
    if phase < gs_statement_metrics::PREPARE || phase > gs_statement_metrics::CLEANUP {
        return Started { info: gs_error::Info { status: gs_memory::MISUSE, phase: phase_code(phase) } };
    }
    let timed = !s.metrics.value.active[phase];
    if timed {
        let clocked = gs_native::monotonic_clock(now,error);
        if clocked != 0 { return Started { info: clock_error(clocked,error,phase) }; }
    }
    let observed = gs_memory::begin_observation(gs_engine_runtime::broker,h.owner,h.generation,s.metrics.workspace_live,s.metrics.workspace_retained);
    if observed != 0 { return Started { info: gs_error::Info { status: observed, phase: phase_code(phase) } }; }
    if timed {
        let begun = gs_statement_metrics::begin(s.metrics,phase,now);
        if begun != 0 {
            let ended = gs_memory::finish_observation(gs_engine_runtime::broker,h.owner,h.generation);
            return Started { info: gs_error::Info { status: begun, phase: phase_code(phase), cleanup_status: ended.status } };
        }
    }
    return Started { phase: phase, active: true, timed: timed, remaining: s.work.remaining, work_count: s.metrics.value.counters.work_units };
}
fn finish(h: gs_statement_pool::Handle, started: Started, emitted: u64 = 0) -> gs_error::Info {
    if !started.active { return started.info; }
    let i = gs_statement_pool::index(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    if i < 0 { return gs_error::Info { status: gs_memory::MISUSE, phase: phase_code(started.phase) }; }
    let s .= gs_engine_runtime::statements.contexts[i]; var info = gs_error::Info {};
    if started.timed {
        var now: u64 = 0; var error = gs_native::Error {};
        let clocked = gs_native::monotonic_clock(now,error);
        if clocked != 0 { info = clock_error(clocked,error,started.phase); }
        else { info.status = gs_statement_metrics::end(s.metrics,started.phase,now); info.phase = phase_code(started.phase); }
        if info.status != 0 { s.metrics.value.active[started.phase] = false; s.metrics.starts[started.phase] = 0; }
    }
    let observed = gs_memory::finish_observation(gs_engine_runtime::broker,h.owner,h.generation);
    if info.status == 0 { info.status = observed.status; } else { info.cleanup_status = observed.status; }
    if observed.status == 0 {
        s.metrics.workspace_live = observed.value.live; s.metrics.workspace_retained = observed.value.retained;
        gs_statement_metrics::record(s.metrics,gs_statement_metrics::Counters {
            rows_emitted: emitted, peak_live_bytes: observed.value.peak_live, peak_retained_bytes: observed.value.peak_retained,
            work_units: if s.work.remaining <= started.remaining { let total = started.remaining - s.work.remaining;
                let nested = s.metrics.value.counters.work_units - started.work_count; total - min(total,nested) } else { 0 } });
    }
    gs_statement_metrics::drain_work(s.metrics,s.work); gs_statement_metrics::drain_io(s.metrics,s.io); return info;
}
fn retain(primary: gs_error::Info, secondary: gs_error::Info) -> gs_error::Info {
    if secondary.status == 0 { return primary; }
    if primary.status == 0 { var result = secondary; result.effect = primary.effect; return result; }
    var result = primary;
    if result.cleanup_status == 0 { result.cleanup_status = secondary.status; }
    if result.secondary_native_status == 0 {
        result.secondary_native_status = secondary.native_status; result.secondary_platform_code = secondary.platform_code;
        result.secondary_subcode = secondary.subcode;
    }
    return result;
}
fn trace(h: gs_statement_pool::Handle, event: u32, status: i32) -> i32 {
    if !gs_c_trace::registered() { return 0; }
    let i = gs_statement_pool::index(gs_engine_runtime::statements,gs_engine_runtime::broker,h);
    if i < 0 { return gs_memory::MISUSE; }
    let s .= gs_engine_runtime::statements.contexts[i];
    return gs_c_trace::emit(s.public_handle,gs_runtime::STATEMENT,event,status,s.metrics);
}

fn diagnostic(info: gs_error::Info) -> gs_query_execute::Diagnostic {
    return gs_query_execute::Diagnostic { status: info.status, secondary: info.cleanup_status, subcode: info.subcode,
        native_status: info.native_status, error: gs_native::Error { code: info.native_status,
            platform_code: info.platform_code, cleanup_platform_code: info.native_cleanup_code },
        secondary_subcode: info.secondary_subcode, secondary_native_status: info.secondary_native_status,
        secondary_error: gs_native::Error { code: info.secondary_native_status, platform_code: info.secondary_platform_code } };
}
