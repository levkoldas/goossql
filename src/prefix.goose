namespace gs_prefix;

// Logical prefixes reuse grow-only backing without invalidating borrowed views
// through a shrink. The caller keeps 0 <= used <= backing.len, accounts retained
// capacity, and expires old logical views before resetting used. O(1) per append,
// O(1) auxiliary space; growth writes the supplied element exactly once.
fn append<T>(backing: T[>..]&, used: i64&, value: T) {
    if used == backing.len { backing.push(value); } else { backing[used] = value; }
    used += 1;
}
