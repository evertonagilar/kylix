// ============================================================================
// Kylix VM - File 2 of 2: BIFs, ETF Codec, MD5, I/O, ETS & Runtime Modules
// Pure Rust std, zero external crates, Erlang/OTP 29 compatible.
// ============================================================================

use crate::*;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::rc::Rc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// ============================================================================
// 1. Main BIF Dispatch
// ============================================================================

/// Processor time used by this program, in microseconds.
fn cpu_time() -> i128 {
    extern "C" { fn clock() -> std::ffi::c_long; }
    unsafe { clock() as i128 }
}

/// What system_info/1 reports.
const SCHEDULERS: usize = 4;

macro_rules! erts_modules {
    ($($name:literal)*) => { &[$(($name, include_bytes!(concat!("../build/otp/lib/erts-17.1.4/ebin/", $name, ".beam")))),*] };
}

/// The modules that ERTS has before anything else, and the one of this VM.
pub const ERTS_MODULES: &[(&str, &[u8])] = erts_modules! {
    "atomics" "counters" "erl_init" "erl_prim_loader" "erl_tracer" "erlang" "erts_code_purger"
    "erts_dirty_process_signal_handler" "erts_internal" "erts_literal_area_collector" "erts_trace_cleaner" "init"
    "persistent_term" "prim_buffer" "prim_eval" "prim_file" "prim_inet" "prim_net" "prim_socket" "prim_zip"
    "socket_registry" "zlib" "kylix_boot" "kylix_helper"
};

/// Those of them, and other NIF modules, whose C functions are here. The rest is their Erlang code.
const PRELOADED: &[&str] = &[
    "erlang", "erts_internal", "erts_code_purger", "prim_socket", "socket_registry", "atomics", "counters", "persistent_term",
];

/// Whether M:F/A is implemented here: an ERTS preload or C code of OTP.
pub fn is_native(vm: &mut Vm, m: AtomId, f: AtomId, arity: usize) -> bool {
    if vm.replaced(m, f, arity) { return false; }
    if m == atom::ERLANG { return true; }
    let atoms = &vm.atoms;
    *vm.native.entry((m, f, arity)).or_insert_with(|| {
        PRELOADED.contains(&atoms.get(m)) || otp_native::is_native(atoms.get(m), original(atoms.get(f)), arity)
    })
}

/// The name of a function that a helper calls as inherited.
fn original(f: &str) -> &str { f.strip_prefix(INHERITED).unwrap_or(f) }

/// Functions of erlang that are instructions, or that the interpreter does itself: no helper can replace them.
pub fn is_instruction(f: &str, arity: usize) -> bool {
    !f.starts_with(|c: char| c.is_ascii_lowercase())
        || f.starts_with("is_") && !matches!(f, "is_process_alive" | "is_builtin")
        || matches!((f, arity), ("exit" | "throw" | "get", 1))
        || matches!(f, "abs" | "and" | "apply" | "band" | "binary_part" | "bit_size" | "bnot" | "bor" | "bsl" | "bsr" | "bxor" | "byte_size"
            | "call_on_load_function" | "ceil" | "div" | "element" | "error" | "float" | "floor" | "hd" | "hibernate" | "length" | "map_get"
            | "map_size" | "max" | "min" | "node" | "not" | "or" | "rem" | "round" | "self" | "size" | "tl" | "trunc" | "tuple_size" | "xor")
}

/// The functions that a loaded module exports, with those that helpers add.
fn exported(vm: &Vm, m: AtomId, id: usize) -> Term {
    let own = vm.modules[id].exports.keys().copied().filter(|(f, _)| !vm.atoms.get(*f).starts_with(INHERITED));
    let added = vm.helpers.iter().filter(|(k, h)| k.0 == m && !h.replace && h.state == HelperState::Active).map(|(k, _)| (k.1, k.2));
    Term::list(own.chain(added).map(|(f, a)| Term::tuple(vec![Term::Atom(f), Term::int(a as i128)])).collect())
}

/// The functions of a module, exported or not.
fn functions(vm: &Vm, m: AtomId, id: usize) -> Term {
    let mut all: Vec<Term> = exported(vm, m, id).cells().map(|x| (*x).clone()).collect();
    let locals = vm.modules[id].locals.keys().filter(|(f, _)| !vm.atoms.get(*f).starts_with(INHERITED));
    all.extend(locals.map(|(f, a)| Term::tuple(vec![Term::Atom(*f), Term::int(*a as i128)])));
    Term::list(all)
}

fn helper_error(vm: &mut Vm, (mfa, why): HelperError) -> Term {
    let mut reason = Term::Atom(vm.intern(why));
    if let Some((m, f, a)) = mfa { reason = Term::tuple(vec![Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::int(a as i128)]), reason]); }
    Term::tuple(vec![Term::Atom(vm.intern("error")), reason])
}

/// kylix_helper:list/0
fn helpers(vm: &mut Vm) -> Term {
    let mut all: Vec<_> = vm.helpers.iter().map(|(k, h)| (*k, h.by, h.replace, h.state)).collect();
    all.sort_by_key(|(k, ..)| (vm.atoms.get(k.0).to_string(), vm.atoms.get(k.1).to_string(), k.2));
    Term::list(all.into_iter().map(|((m, f, a), by, replace, state)| {
        let state = match state {
            HelperState::Active => Term::Atom(vm.intern(if replace { "replaced" } else { "added" })),
            HelperState::Waiting => Term::Atom(vm.intern("waiting")),
            HelperState::Ignored(why) => Term::tuple(vec![Term::Atom(vm.intern("ignored")), Term::Atom(vm.intern(why))]),
        };
        Term::tuple(vec![Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::int(a as i128)]), Term::Atom(by), state])
    }).collect())
}

fn guard_int(n: usize) -> Option<Term> { Some(Term::int(n as i128)) }
fn guard_bool(b: bool) -> Option<Term> { Some(Term::Atom(if b { atom::TRUE } else { atom::FALSE })) }

/// Guard BIFs with one argument. None: another BIF, or an argument for which it fails.
pub fn guard_bif1(f: AtomId, a: &Term) -> Option<Term> {
    match (f, a) {
        (atom::IS_ATOM, _) => guard_bool(matches!(a, Term::Atom(_))),
        (atom::IS_BOOLEAN, _) => guard_bool(matches!(a, Term::Atom(atom::TRUE | atom::FALSE))),
        (atom::IS_INTEGER, _) => guard_bool(a.is_integer()),
        (atom::IS_FLOAT, _) => guard_bool(matches!(a, Term::Float(_))),
        (atom::IS_NUMBER, _) => guard_bool(a.is_number()),
        (atom::IS_LIST, _) => guard_bool(matches!(a, Term::Nil | Term::Cons(_))),
        (atom::IS_TUPLE, _) => guard_bool(matches!(a, Term::Tuple(_))),
        (atom::IS_MAP, _) => guard_bool(matches!(a, Term::Map(_))),
        (atom::IS_BINARY, _) => guard_bool(matches!(a, Term::Bin(b) if b.bit_len() % 8 == 0)),
        (atom::IS_BITSTRING, _) => guard_bool(matches!(a, Term::Bin(_))),
        (atom::IS_PID, _) => guard_bool(matches!(a, Term::Pid(_))),
        (atom::IS_REFERENCE, _) => guard_bool(matches!(a, Term::Ref(_) | Term::Handle(_))),
        (atom::IS_PORT, _) => guard_bool(matches!(a, Term::Port(_))),
        (atom::IS_FUNCTION, _) => guard_bool(matches!(a, Term::Fun(_))),
        (atom::IS_RECORD, _) => guard_bool(matches!(a, Term::NativeRec(_))),
        (atom::SUB, Term::Int(n)) => n.checked_neg().map(Term::Int),
        (atom::NOT, Term::Atom(b @ (atom::TRUE | atom::FALSE))) => guard_bool(*b == atom::FALSE),
        (atom::HD, Term::Cons(c)) => Some(c.head()),
        (atom::TL, Term::Cons(c)) => Some(c.tail()),
        (atom::LENGTH, _) => guard_int(list::length(a)?),
        (atom::TUPLE_SIZE, Term::Tuple(t)) => guard_int(t.len()),
        (atom::MAP_SIZE, Term::Map(m)) => guard_int(m.len()),
        (atom::BYTE_SIZE, Term::Bin(b)) => guard_int(b.bit_len().div_ceil(8)),
        (atom::BIT_SIZE, Term::Bin(b)) => guard_int(b.bit_len()),
        // Of a binary that is being read: what is left. The official compiler uses it to avoid making the rest.
        (atom::BYTE_SIZE, Term::MatchCtx(c)) => { let c = c.borrow(); guard_int((c.bin.bit_len() - c.bit_pos).div_ceil(8)) }
        (atom::BIT_SIZE, Term::MatchCtx(c)) => { let c = c.borrow(); guard_int(c.bin.bit_len() - c.bit_pos) }
        (atom::ABS, Term::Int(n)) => n.checked_abs().map(Term::Int),
        (atom::ABS, Term::Float(x)) => Some(Term::Float(x.abs())),
        (atom::ROUND..=atom::FLOOR, Term::Int(n)) => Some(Term::Int(*n)),
        // The others may need a large integer.
        (atom::ROUND..=atom::FLOOR, Term::Float(x)) if x.abs() < 1e15 => Some(Term::Int(match f { atom::ROUND => x.round(), atom::TRUNC => x.trunc(), atom::CEIL => x.ceil(), _ => x.floor() } as i64)),
        (atom::FLOAT, Term::Int(n)) => Some(Term::Float(*n as f64)),
        (atom::FLOAT, Term::Float(x)) => Some(Term::Float(*x)),
        _ => None,
    }
}

/// Guard BIFs with two arguments, as above.
pub fn guard_bif2(f: AtomId, a: &Term, b: &Term) -> Option<Term> {
    match (f, a, b) {
        (atom::EQ_EXACT, ..) => guard_bool(term_eq_exact(a, b)),
        (atom::NE_EXACT, ..) => guard_bool(!term_eq_exact(a, b)),
        (atom::EQ, ..) => guard_bool(term_eq_arith(a, b)),
        (atom::NE, ..) => guard_bool(!term_eq_arith(a, b)),
        (atom::LT, ..) => guard_bool(term_cmp(a, b, false) == Ordering::Less),
        (atom::LE, ..) => guard_bool(term_cmp(a, b, false) != Ordering::Greater),
        (atom::GT, ..) => guard_bool(term_cmp(a, b, false) == Ordering::Greater),
        (atom::GE, ..) => guard_bool(term_cmp(a, b, false) != Ordering::Less),
        (_, Term::Int(x), Term::Int(y)) => match f {
            atom::ADD => x.checked_add(*y),
            atom::SUB => x.checked_sub(*y),
            atom::MUL => x.checked_mul(*y),
            atom::DIV => x.checked_div(*y),
            atom::REM => x.checked_rem(*y),
            atom::BAND => Some(x & y),
            atom::BOR => Some(x | y),
            atom::BXOR => Some(x ^ y),
            atom::BSL if (0..63).contains(y) => { let v = x << y; if v >> y == *x { Some(v) } else { None } }
            atom::BSR if *y >= 0 => Some(x >> y.min(&63)),
            atom::DIVIDE if *y != 0 => return Some(Term::Float(*x as f64 / *y as f64)),
            _ => None,
        }.map(Term::Int),
        (atom::ADD | atom::SUB | atom::MUL | atom::DIVIDE, Term::Int(_) | Term::Float(_), Term::Int(_) | Term::Float(_)) => {
            let (x, y) = (a.as_f64()?, b.as_f64()?);
            let r = match f { atom::ADD => x + y, atom::SUB => x - y, atom::MUL => x * y, _ => x / y };
            if r.is_finite() { Some(Term::Float(r)) } else { None }
        }
        (atom::IS_FUNCTION, _, Term::Int(n @ 0..)) => guard_bool(match a {
            Term::Fun(f) => f.arity() == *n as usize,
            _ => false,
        }),
        (atom::ELEMENT, Term::Int(i), Term::Tuple(t)) => usize::try_from(*i).ok().and_then(|i| t.get(i.wrapping_sub(1))).cloned(),
        (atom::IS_MAP_KEY, _, Term::Map(m)) => guard_bool(m.contains_key(OrdTerm::of(a))),
        (atom::MAP_GET, _, Term::Map(m)) => m.get(OrdTerm::of(a)).cloned(),
        (atom::AND, Term::Atom(x @ (atom::TRUE | atom::FALSE)), Term::Atom(y @ (atom::TRUE | atom::FALSE))) => guard_bool(x & y == atom::TRUE),
        (atom::OR, Term::Atom(x @ (atom::TRUE | atom::FALSE)), Term::Atom(y @ (atom::TRUE | atom::FALSE))) => guard_bool(x | y == atom::TRUE),
        _ => None,
    }
}

pub fn try_bif(
    vm: &mut Vm,
    proc_idx: usize,
    mod_atom: AtomId,
    fun_atom: AtomId,
    args: &[Term],
) -> Option<Result<Term, Exc>> {
    if mod_atom == atom::ERLANG {
        let value = match args {
            [a] => guard_bif1(fun_atom, a),
            [a, b] => guard_bif2(fun_atom, a, b),
            _ => None,
        };
        if let Some(value) = value { return Some(Ok(value)); }
    } else if !is_native(vm, mod_atom, fun_atom, args.len()) {
        return None;
    }
    let (m, f) = (vm.atoms.get(mod_atom), original(vm.atoms.get(fun_atom)));
    vm.current = Some(proc_idx);
    match m {
        "socket_registry" => match (f, args.len()) {
            ("which_sockets", 1) => Some(Ok(Term::Nil)),
            _ => None,
        },
        "erl_debugger" => match (f, args.len()) {
            ("supported", 0) => Some(Ok(b_atom(vm, false))),
            _ => None,
        },
        "net_kernel" if f == "dflag_unicode_io" && args.len() == 1 => match &args[0] {
            Term::Pid(_) => Some(Ok(b_atom(vm, true))),
            _ => Some(Err(vm.make_error("badarg"))),
        },
        "erlang" => bif_erlang(vm, proc_idx, f, args),
        "erts_internal" => match (f, args.len()) {
            ("cmp_term", 2) => Some(Ok(Term::int(term_cmp(&args[0], &args[1], true) as i128))),
            ("map_next", 3) => Some(map_next(vm, &args[0], &args[1], &args[2])),
            ("list_to_integer", 2) => match args[1] {
                Term::Int(base) if (2..=36).contains(&base) =>
                    Some(Ok(number_prefix(vm, &args[0], Some(base as u32)))),
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("term_type", 1) => Some(Ok(Term::Atom(vm.intern(term_type(&args[0]))))),
            ("perf_counter_unit" | "time_unit", 0) => Some(Ok(Term::Int(1_000_000_000))),
            ("get_creation", 0) | ("get_dflags", 0) | ("new_connection", 1) | ("abort_pending_connection", 2) | ("create_dist_channel", 3) =>
                dist::bif(vm, proc_idx, f, args).or_else(|| Some(Err(vm.make_error("badarg")))),
            ("term_to_string", 2) => { let s = format_term(&args[0], &vm.atoms); Some(Ok(Term::string(&s))) }
            ("map_to_tuple_keys", 1) => Some(match &args[0] {
                Term::Map(m) => Ok(Term::tuple(m.keys().map(|k| k.0.clone()).collect())),
                t => Err(vm.make_error_tuple("badmap", t.clone())),
            }),
            ("map_hashmap_children", 1) => Some(match &args[0] {
                Term::Map(m) => Ok(Term::list(m.iter().map(|(k, v)| Term::cons(k.0.clone(), v.clone())).collect())),
                t => Err(vm.make_error_tuple("badmap", t.clone())),
            }),
            ("dynamic_node_name", 0) => Some(Ok(b_atom(vm, false))),
            ("dynamic_node_name", 1) => match is_true(&vm.atoms, &args[0]) {
                Some(_) => Some(Ok(b_atom(vm, false))),
                None => Some(Err(vm.make_error("badarg"))),
            },
            ("dflag_unicode_io", 1) => Some(Err(vm.make_error("badarg"))),
            ("is_system_process", 1) | ("scheduler_wall_time", 1) => Some(Ok(b_atom(vm, false))),
            ("beamfile_module_md5", 1) => match &args[0] {
                Term::Bin(b) if b.bit_len() % 8 == 0 => {
                    let bytes = b.aligned();
                    let valid = beam_chunk(&bytes, b"Code").is_some();
                    Some(Ok(if valid { Term::Bin(BinVal::from_bytes(module_md5(|tag| beam_chunk(&bytes, tag)))) } else { Term::Atom(vm.intern("undefined")) }))
                }
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("beamfile_chunk", 2) => match (&args[0], args[1].to_vec()) {
                (Term::Bin(b), Some(name)) if b.bit_len() % 8 == 0 => {
                    let name: Vec<u8> = name.iter().filter_map(|c| if let Term::Int(c) = c { u8::try_from(*c).ok() } else { None }).collect();
                    let bytes = b.aligned();
                    Some(Ok(match beam_chunk(&bytes, &name) {
                        Some(chunk) => Term::Bin(BinVal::from_bytes(chunk.to_vec())),
                        None => Term::Atom(vm.intern("undefined")),
                    }))
                }
                _ => Some(Err(vm.make_error("badarg"))),
            },
            ("purge_module", 2) => Some(Ok(b_atom(vm, true))),
            ("spawn_system_process", 3) => bif_erlang(vm, proc_idx, f, args),
            ("spawn_request", 4) => Some(Ok(spawn_request(vm, proc_idx, None, &args[..3], &args[3], true))),
            ("dist_spawn_request", 4) => {
                let Term::Tuple(mfa) = &args[1] else { return Some(Err(vm.make_error("badarg"))) };
                let request = matches!(args[3], Term::Atom(a) if vm.atoms.get(a) == "spawn_request");
                Some(Ok(spawn_request(vm, proc_idx, Some(&args[0]), mfa, &args[2], request)))
            }
            _ => None,
        },
        "erts_code_purger" => match (f, args) {
            ("purge", [Term::Atom(m)]) => { let (was, killed) = vm.purge(*m, proc_idx, true); Some(Ok(Term::tuple(vec![b_atom(vm, was), b_atom(vm, killed)]))) }
            ("soft_purge", [Term::Atom(m)]) => { vm.purge(*m, proc_idx, false); let done = !vm.old_code.contains_key(m); Some(Ok(b_atom(vm, done))) }
            ("purge" | "soft_purge", [_]) => Some(Err(vm.make_error("function_clause"))),
            ("finish_after_on_load", [_, _]) => bif_erlang(vm, proc_idx, f, args),
            _ => None,
        },
        "lists" => bif_lists(vm, f, args),
        "kylix_context" => Some(bif_context(vm, proc_idx, f, args)),
        "kylix_helper" => match (f, args) {
            ("list", []) => Some(Ok(helpers(vm))),
            ("json", [Term::Bin(b)]) => { let ok = is_json(b); Some(Ok(b_atom(vm, ok))) }
            ("is_utf8", [Term::Bin(b)]) => {
                let ok = b.bit_len() % 8 == 0 && std::str::from_utf8(&b.aligned()).is_ok();
                Some(Ok(b_atom(vm, ok)))
            }
            ("is_utf8", [_]) => Some(Ok(b_atom(vm, false))),
            ("use", [Term::Atom(m)]) => {
                let ok = Term::Atom(vm.intern("ok"));
                Some(Ok(vm.use_helper(*m).map_or_else(|e| helper_error(vm, e), |_| ok)))
            }
            ("drop", [Term::Atom(m)]) => {
                Some(Ok(if vm.drop_helper(*m) { Term::Atom(vm.intern("ok")) } else { helper_error(vm, (None, "not_in_use")) }))
            }
            _ => Some(Err(vm.make_error("badarg"))),
        },
        "maps" => bif_maps(vm, f, args),
        "binary" => bif_binary(vm, f, args),
        "unicode" => bif_unicode(vm, f, args),
        "string" => Some(Ok(number_prefix(vm, &args[0], None))), // list_to_float/1
        "io" => Some(Ok(Term::Atom(vm.intern("latin1")))), // printable_range/0
        "file" if f == "native_name_encoding" => Some(Ok(Term::Atom(vm.intern("utf8")))),
        "math" => bif_math(vm, f, args),
        "code" => bif_code(vm, f, args),
        "ets" => ets::call(vm, proc_idx, f, args),
        "os" => bif_os(vm, f, args),
        "re" => bif_re(vm, f, args),
        "persistent_term" => bif_persistent_term(vm, f, args),
        "atomics" | "counters" => bif_atomics(vm, m, f, args),
        "error_logger" => bif_error_logger(vm, f, args),
        "erts_debug" => bif_erts_debug(vm, f, args),
        "records" => bif_records(vm, f, args),
        "erl_ddll" => bif_erl_ddll(vm, f, args),
        "gen_tcp" if f == "relay" && args.len() == 2 => Some(vm.tcp_relay(proc_idx, &args[0], &args[1])),
        _ => None,
    }
}

fn b_atom(_: &mut Vm, b: bool) -> Term {
    Term::Atom(if b { atom::TRUE } else { atom::FALSE })
}

fn is_true(_: &AtomTable, t: &Term) -> Option<bool> {
    match t {
        Term::Atom(atom::TRUE) => Some(true),
        Term::Atom(atom::FALSE) => Some(false),
        _ => None,
    }
}

fn monitor(vm: &mut Vm, proc_idx: usize, args: &[Term]) -> Option<Result<Term, Exc>> {
    let valid_type = matches!(&args[0], Term::Atom(a) if matches!(vm.atoms.get(*a), "process" | "port" | "time_offset"));
    if !valid_type {
        return Some(Err(vm.make_error("badarg")));
    }
    if matches!(&args[0], Term::Atom(a) if vm.atoms.get(*a) == "time_offset") {
        if !matches!(&args[1], Term::Atom(b) if vm.atoms.get(*b) == "clock_service") {
            return Some(Err(vm.make_error("badarg")));
        }
        let r = vm.next_ref;
        vm.next_ref += 1;
        return Some(Ok(Term::Ref(r)));
    }
    let watcher = vm.procs[proc_idx].pid;
    if let (Term::Port(id), Term::Atom(a)) = (&args[1], &args[0]) {
        if vm.atoms.get(*a) == "port" { return Some(Ok(vm.monitor_port(*id, watcher))); }
    }
    let (mut alias, mut tag) = (None, None);
    if args.len() == 3 {
        match monitor_options(vm, &args[2]) { Some(o) => (alias, tag) = o, None => return Some(Err(vm.make_error("badarg"))) }
    }
    let (target, object) = match &args[1] {
        Term::Pid(p) if dist::is_external(*p) => {
            let node = vm.atoms.nodes.parts(*p).0;
            return Some(Ok(Term::Ref(vm.monitor_remote(watcher, node, args[1].clone(), tag, alias))));
        }
        Term::Pid(p) => (Some(*p), args[1].clone()),
        Term::Atom(name) => {
            let object = Term::tuple(vec![args[1].clone(), Term::Atom(vm.atoms.nodes.this)]);
            (vm.registered.get(name).copied(), object)
        }
        Term::Tuple(v) if v.len() == 2 && matches!((&v[0], &v[1]), (Term::Atom(_), Term::Atom(_))) => {
            let (Term::Atom(name), Term::Atom(node)) = (&v[0], &v[1]) else { unreachable!() };
            if *node != vm.atoms.nodes.this {
                if !vm.is_alive() { return Some(Err(vm.make_error("badarg"))); }
                return Some(Ok(Term::Ref(vm.monitor_remote(watcher, *node, args[1].clone(), tag, alias))));
            }
            (vm.registered.get(name).copied(), args[1].clone())
        }
        _ => return Some(Err(vm.make_error("badarg"))),
    };
    Some(Ok(Term::Ref(vm.monitor_proc(watcher, target, object, tag, alias))))
}

fn monitor_nodes(vm: &mut Vm, proc_idx: usize, options: Option<Term>, on: &Term) -> Result<Term, Exc> {
    let Some(on) = is_true(&vm.atoms, on) else { return Err(vm.make_error("badarg")) };
    let me = vm.procs[proc_idx].pid;
    vm.mark_owner(me);
    Ok(Term::int(vm.monitor_nodes(me, options, on) as i128))
}

fn demonitor(vm: &mut Vm, proc_idx: usize, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match &args[0] {
        Term::Ref(r) => {
            let (mut flush, mut info) = (false, false);
            if let Some(opts) = args.get(1) {
                let Some(opts) = opts.to_vec() else { return Some(Err(vm.make_error("badarg"))) };
                for o in opts {
                    match &o {
                        Term::Atom(a) if vm.atoms.get(*a) == "flush" => flush = true,
                        Term::Atom(a) if vm.atoms.get(*a) == "info" => info = true,
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
            }
            let watcher = vm.procs[proc_idx].pid;
            let found = vm.demonitor_proc(watcher, *r);
            if flush && !found {
                // Remove one {_, Ref, _, _, _} message, whatever its tag.
                let down = |m: &Term| matches!(m, Term::Tuple(v) if v.len() == 5 && matches!(v[1], Term::Ref(rr) if rr == *r));
                let p = &mut vm.procs[proc_idx];
                let from = if p.mark.0 == *r { p.mark.1 } else { 0 };
                if let Some(i) = p.mailbox.iter().skip(from).position(down) { p.accept(from + i); }
            }
            Ok(b_atom(vm, !info || found))
        }
        _ => Err(vm.make_error("badarg")),
    })
}

// ============================================================================
// Direct calls: the BIFs programs use most, linked to the code that calls them
// ============================================================================

/// A BIF that owns its arguments, so that it can reuse what nobody else refers to.
/// None: it fails or has something else to do. The arguments are then as they
/// were, and `try_bif` gets them.
pub type Direct = fn(&mut Vm, usize, &mut [Term]) -> Option<Term>;

fn take(t: &mut Term) -> Term { std::mem::replace(t, Term::Nil) }

/// The items of a proper list, or None.
fn items(list: &Term) -> Option<list::Cells<'_>> { list::length(list).map(|_| list.cells()) }

/// The first tuple of a list with a key, for keyfind(Key, At, List) and the like. As in ERTS, the rest of the list is not looked at.
fn found(a: &[Term]) -> Option<Option<Term>> {
    let Term::Int(at @ 1..) = a[1] else { return None };
    // Most keys are known to be equal or not with no more than a look.
    let same = |k: &Term| match (k, &a[0]) { (Term::Int(k), Term::Int(n)) => k == n, (Term::Atom(k), Term::Atom(n)) => k == n, (k, n) => term_eq_arith(k, n) };
    let mut list = a[2].cells();
    let found = list.find(|x| matches!(&**x, Term::Tuple(t) if t.get(at as usize - 1).is_some_and(same))).map(|x| (*x).clone());
    (found.is_some() || list.at_end()).then_some(found)
}

/// A list with elements for more than some microseconds.
fn long_list(t: &Term) -> bool { list::length(t).is_none_or(|n| n > 10_000) }

fn iolist_len(t: &Term) -> Option<usize> {
    let (mut n, mut l) = (0, t.cells());
    let mut i = 0;
    for x in &mut l {
        fiber::each(i, 2);
        i += 1;
        n += match &*x {
            Term::Int(0..=255) => 1,
            Term::Int(_) => return None,
            other => iolist_len(other)?,
        };
    }
    match l.rest() {
        Term::Nil => Some(n),
        Term::Bin(b) if b.bit_len() % 8 == 0 => Some(n + b.bit_len() / 8),
        _ => None,
    }
}

/// The digits of a number.
fn decimal(n: i64, buf: &mut [u8; 20]) -> &[u8] {
    let (mut at, mut rest) = (buf.len(), n.unsigned_abs());
    loop {
        at -= 1;
        buf[at] = b'0' + (rest % 10) as u8;
        rest /= 10;
        if rest == 0 { break; }
    }
    if n < 0 { at -= 1; buf[at] = b'-'; }
    &buf[at..]
}

pub fn send(vm: &mut Vm, _: usize, a: &mut [Term]) -> Option<Term> {
    vm.send_msg(&a[0], a[1].clone()).ok()
}

/// A decimal number that certainly fits
fn short_integer(text: &[u8]) -> Option<Term> {
    let (minus, digits) = match text { [b'-', rest @ ..] => (true, rest), _ => (false, text) };
    if !(1..=18).contains(&digits.len()) || !digits.iter().all(u8::is_ascii_digit) { return None; }
    let n = digits.iter().fold(0, |n, d| n * 10 + (d - b'0') as i64);
    Some(Term::Int(if minus { -n } else { n }))
}

pub fn direct(module: &str, function: &str, arity: usize) -> Option<Direct> {
    // One that does not need its arguments.
    macro_rules! same { ($f:expr) => { |vm, idx, a| { vm.current = Some(idx); $f(vm, idx, a)?.ok() } }; }
    macro_rules! named { ($group:ident, $f:literal) => { |vm, idx, a| { vm.current = Some(idx); $group(vm, $f, a)?.ok() } }; }
    macro_rules! table { ($f:literal) => { |vm, idx, a| { vm.current = Some(idx); ets::call(vm, idx, $f, a)?.ok() } }; }
    let bif: Direct = match (module, function, arity) {
        ("erlang", "send" | "!", 2) => send,
        ("erlang", "send", 3) => |vm, _, a| { vm.send_msg(&a[0], a[1].clone()).ok()?; Some(Term::Atom(vm.intern("ok"))) },
        ("erlang", "monitor", 2 | 3) => same!(monitor),
        ("erlang", "demonitor", 1 | 2) => same!(demonitor),
        ("erlang", "get", 1) => |vm, idx, a| Some(match vm.procs[idx].dict.get(OrdTerm::of(&a[0])) {
            Some(v) => v.clone(),
            None => Term::Atom(vm.intern("undefined")),
        }),
        ("erlang", "put", 2) => |vm, idx, a| {
            let old = vm.procs[idx].dict.insert(OrdTerm(take(&mut a[0])), take(&mut a[1]));
            Some(old.unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        },
        ("erlang", "make_ref", 0) => |vm, idx, _| {
            vm.next_ref += 1;
            let p = &mut vm.procs[idx];
            p.mark = (vm.next_ref - 1, p.mailbox.len());
            Some(Term::Ref(p.mark.0))
        },
        ("erlang", "make_fun", 3) => |vm, _, a| match a {
            [Term::Atom(m), Term::Atom(f), Term::Int(n @ 0..=255)] =>
                Some(vm.export_fun(*m, *f, *n as usize)),
            _ => None,
        },
        ("erlang", "setelement", 3) => |_, _, a| {
            let (Term::Int(i), Term::Tuple(t)) = (&a[0], &a[1]) else { return None };
            let i = usize::try_from(*i).ok()?.checked_sub(1).filter(|i| *i < t.len())?;
            let (mut tuple, v) = (take(&mut a[1]), take(&mut a[2]));
            if let Term::Tuple(t) = &mut tuple { t.make_mut()[i] = v; }
            Some(tuple)
        },
        ("erlang", "tuple_to_list", 1) => |_, _, a| if let Term::Tuple(t) = &a[0] {
            Some(Term::list(t.to_vec()))
        } else { None },
        ("erlang", "list_to_tuple", 1) => |_, _, a| {
            let (n, mut cells) = (list::length(&a[0])?, a[0].cells());
            Some(Term::Tuple(Tuple::with(n, |_| cells.next().map_or(Term::Nil, |x| (*x).clone()))))
        },
        ("erlang", "++", 2) => |_, _, a| {
            list::length(&a[0])?;
            Some(list::append(take(&mut a[0]), take(&mut a[1])))
        },
        ("erlang", "binary_part", 3) => |_, _, a| match a {
            [Term::Bin(b), Term::Int(at @ 0..), Term::Int(n @ 0..)] => {
                let (at, n) = (*at as usize, *n as usize);
                if b.bit_len() % 8 != 0 || at.checked_add(n)? > b.bit_len() / 8 { return None; }
                Some(Term::Bin(b.part(at * 8, n * 8)))
            }
            _ => None,
        },
        ("erlang", "iolist_size", 1) => |_, _, a| if matches!(a[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
            Some(Term::Int(iolist_len(&a[0])? as i64))
        } else { None },
        ("erlang", "iolist_to_binary" | "list_to_binary", 1) => |_, _, a| match &a[0] {
            Term::Nil | Term::Cons(_) => {
                if long_list(&a[0]) { return None; }
                let size = iolist_len(&a[0])?;
                if size > MUCH { return None; }
                let mut bytes = Vec::with_capacity(size);
                collect_iolist(&a[0], &mut bytes).ok()?;
                Some(Term::Bin(BinVal::from_bytes(bytes)))
            }
            _ => None,
        },
        ("erlang", "integer_to_list", 1) => |_, _, a| if let Term::Int(n) = a[0] {
            Some(Term::text(decimal(n, &mut [0; 20]), Term::Nil))
        } else { None },
        ("erlang", "integer_to_binary", 1) => |_, _, a| if let Term::Int(n) = a[0] {
            Some(Term::Bin(BinVal::from_bytes(decimal(n, &mut [0; 20]).to_vec())))
        } else { None },
        ("erlang", "binary_to_integer", 1) => |_, _, a| match &a[0] {
            Term::Bin(b) if b.bit_len() % 8 == 0 && b.bit_offset() % 8 == 0 => {
                let at = b.bit_offset() / 8;
                short_integer(&b.bytes()[at..at + b.bit_len() / 8])
            }
            _ => None,
        },
        ("erlang", "atom_to_list", 1) => |vm, _, a| if let Term::Atom(n) = a[0] { Some(Term::string(vm.atoms.get(n))) } else { None },
        ("erlang", "atom_to_binary", 1) => |vm, _, a| if let Term::Atom(n) = a[0] {
            Some(Term::Bin(BinVal::from_bytes(vm.atoms.get(n).as_bytes().to_vec())))
        } else { None },
        ("erts_internal", "map_next", 3) => |vm, _, a| map_next(vm, &a[0], &a[1], &a[2]).ok(),
        ("lists", "reverse", 2) => |_, _, a| {
            list::length(&a[0])?;
            Some(list::reverse(take(&mut a[0]), take(&mut a[1])))
        },
        ("lists", "member", 2) => |_, _, a| {
            if let Some(is) = list::has(&a[1], &a[0]) { return guard_bool(is); }
            guard_bool(items(&a[1])?.any(|x| term_eq_exact(&x, &a[0])))
        },
        ("lists", "keyfind", 3) => |_, _, a| found(a)?.or(guard_bool(false)),
        ("lists", "keymember", 3) => |_, _, a| guard_bool(found(a)?.is_some()),
        ("lists", "keysearch", 3) => |vm, _, a| match found(a)? { Some(x) => Some(Term::tuple(vec![Term::Atom(vm.intern("value")), x])), None => guard_bool(false) },
        ("maps", "get", 2) => |_, _, a| if let Term::Map(m) = &a[1] { m.get(OrdTerm::of(&a[0])).cloned() } else { None },
        ("maps", "is_key", 2) => |_, _, a| if let Term::Map(m) = &a[1] { guard_bool(m.contains_key(OrdTerm::of(&a[0]))) } else { None },
        ("maps", "find", 2) => |vm, _, a| {
            let Term::Map(m) = &a[1] else { return None };
            Some(match m.get(OrdTerm::of(&a[0])) {
                Some(v) => Term::tuple(vec![Term::Atom(vm.intern("ok")), v.clone()]),
                None => Term::Atom(atom::ERROR),
            })
        },
        ("maps", "put" | "update", 3) => {
            fn insert(a: &mut [Term]) -> Option<Term> {
                let mut map = take(&mut a[2]);
                if let Term::Map(m) = &mut map { Rc::make_mut(m).insert(OrdTerm(take(&mut a[0])), take(&mut a[1])); }
                Some(map)
            }
            if function == "put" { |_, _, a| if matches!(a[2], Term::Map(_)) { insert(a) } else { None } }
            else { |_, _, a| if matches!(&a[2], Term::Map(m) if m.contains_key(OrdTerm::of(&a[0]))) { insert(a) } else { None } }
        }
        ("maps", "remove", 2) => |_, _, a| {
            let Term::Map(m) = &a[1] else { return None };
            let absent = !m.contains_key(OrdTerm::of(&a[0]));
            let mut map = take(&mut a[1]);
            if absent { return Some(map); }
            if let Term::Map(m) = &mut map { Rc::make_mut(m).remove(OrdTerm::of(&a[0])); }
            Some(map)
        },
        ("maps", "from_list", 1) => |_, _, a| {
            let pair = |t: &Term| if let Term::Tuple(t) = t { if let [k, v] = &t[..] { return Some((OrdTerm(k.clone()), v.clone())); } None } else { None };
            Some(Term::Map(Rc::new(items(&a[0])?.map(|item| pair(&item)).collect::<Option<TermMap>>()?)))
        },
        ("maps", "keys", 1) => named!(bif_maps, "keys"),
        ("maps", "values", 1) => named!(bif_maps, "values"),
        ("maps", "merge", 2) => |_, _, a| {
            if !matches!(a, [Term::Map(_), Term::Map(_)]) { return None; }
            let mut map = take(&mut a[0]);
            if let (Term::Map(m), Term::Map(other)) = (&mut map, &a[1]) {
                let m = Rc::make_mut(m);
                for (k, v) in other.iter() { m.insert(k.clone(), v.clone()); }
            }
            Some(map)
        },
        ("persistent_term", "get", 1) => |vm, _, a| vm.persistent_terms.get(OrdTerm::of(&a[0])).cloned(),
        ("persistent_term", "get", 2) => |vm, _, a| match vm.persistent_terms.get(OrdTerm::of(&a[0])) {
            Some(v) => Some(v.clone()),
            None => Some(take(&mut a[1])),
        },
        ("kylix_context", "value", 2) => |vm, _, a| if let [Term::Atom(app), Term::Atom(name)] = a { vm.context(*app, *name).cloned() } else { None },
        ("kylix_context", "principal", 0) => |vm, idx, _| vm.procs[idx].rare.principal.clone(),
        ("ets", "lookup", 2) => |vm, idx, a| ets::lookup(vm, idx, &a[0], &a[1]),
        ("ets", "member", 2) => table!("member"),
        ("ets", "insert", 2) => table!("insert"),
        ("ets", "lookup_element", 3) => table!("lookup_element"),
        ("atomics", "get", 2) | ("counters", "get", 2) => |vm, _, a| bif_atomics(vm, "atomics", "get", a)?.ok(),
        ("atomics", "add", 3) | ("counters", "add", 3) => |vm, _, a| bif_atomics(vm, "atomics", "add", a)?.ok(),
        ("atomics", "add_get", 3) => |vm, _, a| bif_atomics(vm, "atomics", "add_get", a)?.ok(),
        ("atomics", "put", 3) | ("counters", "put", 3) => |vm, _, a| bif_atomics(vm, "atomics", "put", a)?.ok(),
        ("kylix_helper", "is_utf8", 1) => |vm, _, a| match &a[0] {
            Term::Bin(b) if b.bit_len() <= (1 << 20) * 8 => Some(b_atom(vm, b.bit_len() % 8 == 0 && std::str::from_utf8(&b.aligned()).is_ok())),
            Term::Bin(_) => None,
            _ => Some(b_atom(vm, false)),
        },
        _ => return plain(module, function, arity),
    };
    Some(bif)
}

/// Those with nothing of their own here, that only give a value or an error: the machine code does not have to stop for
/// them.
fn plain(module: &str, function: &str, arity: usize) -> Option<Direct> {
    fn erlang(vm: &mut Vm, f: &str, a: &[Term]) -> Option<Result<Term, Exc>> { let idx = vm.current?; bif_erlang(vm, idx, f, a) }
    fn table(vm: &mut Vm, f: &str, a: &[Term]) -> Option<Result<Term, Exc>> { let idx = vm.current?; ets::call(vm, idx, f, a) }
    macro_rules! all { ($($m:literal $group:ident $($f:literal $n:literal),*;)*) => {
        Some(match (module, function, arity) {
            $($(($m, $f, $n) => |vm, idx, a| { vm.current = Some(idx); $group(vm, $f, a)?.ok() },)*)*
            _ => return None,
        })
    }; }
    all! {
        "erlang" erlang "max" 2, "min" 2, "--" 2, "abs" 1, "floor" 1, "ceil" 1, "bsl" 2, "list_to_atom" 1, "list_to_existing_atom" 1,
            "binary_to_atom" 1, "binary_to_atom" 2, "binary_to_existing_atom" 1, "binary_to_existing_atom" 2, "atom_to_binary" 2,
            "list_to_integer" 1, "list_to_integer" 2, "binary_to_integer" 2, "integer_to_list" 2, "integer_to_binary" 2,
            "float_to_list" 1, "float_to_list" 2, "float_to_binary" 1, "float_to_binary" 2, "list_to_float" 1, "binary_to_float" 1,
            "binary_to_list" 1, "binary_to_list" 3, "split_binary" 2, "binary_part" 2, "make_tuple" 2,
            "phash" 2, "phash2" 1, "phash2" 2, "md5" 1, "term_to_binary" 1, "term_to_binary" 2, "binary_to_term" 1, "binary_to_term" 2,
            "monotonic_time" 0, "monotonic_time" 1, "system_time" 0, "system_time" 1, "unique_integer" 0, "unique_integer" 1,
            "whereis" 1, "erase" 1;
        "maps" bif_maps "from_keys" 2, "take" 2;
        "binary" bif_binary "match" 2, "match" 3, "matches" 2, "matches" 3, "compile_pattern" 1, "encode_unsigned" 1, "encode_unsigned" 2,
            "decode_unsigned" 1, "decode_unsigned" 2, "at" 2, "first" 1, "last" 1, "copy" 1, "copy" 2, "part" 2, "part" 3;
        "unicode" bif_unicode "characters_to_list" 1, "characters_to_list" 2, "characters_to_binary" 1, "characters_to_binary" 2;
        "ets" table "delete" 2, "insert_new" 2, "lookup_element" 4, "update_counter" 3, "update_counter" 4, "update_element" 3, "take" 2, "next" 2, "first" 1;
    }
}

/// Functions of OTP that are in Erlang and take much less time here. This does the common case, and for any other, as
/// an error or a list that would keep the other processes waiting, it gives None: the one in Erlang runs then.
pub fn quick(module: &str, function: &str, arity: usize) -> Option<Direct> {
    const MOST: usize = 10_000;
    /// The bytes of a JSON text: some milliseconds.
    const TEXT: usize = 1 << 20;
    fn list(t: &Term) -> Option<Vec<Term>> { if list::length(t)? > MOST { None } else { t.to_vec() } }
    /// The key of `keysort` and the like, from 0.
    fn key(at: &Term, v: &[Term]) -> Option<usize> {
        let Term::Int(at @ 1..) = *at else { return None };
        v.iter().all(|x| matches!(x, Term::Tuple(t) if t.len() >= at as usize)).then_some(at as usize - 1)
    }
    fn of(t: &Term, key: usize) -> &Term { if let Term::Tuple(t) = t { &t[key] } else { unreachable!() } }
    fn cmp(a: &Term, b: &Term) -> Ordering { if let (Term::Int(a), Term::Int(b)) = (a, b) { a.cmp(b) } else { term_cmp(a, b, false) } }
    /// In order, and the same list if it already was.
    fn sorted(whole: &mut Term, mut v: Vec<Term>, once: bool, cmp: impl Fn(&Term, &Term) -> Ordering) -> Option<Term> {
        if v.windows(2).all(|w| { let c = cmp(&w[0], &w[1]); c.is_lt() || !once && c.is_eq() }) { return Some(take(whole)); }
        v.sort_by(&cmp);
        if once { v.dedup_by(|b, a| cmp(a, b).is_eq()); }
        Some(Term::list(v))
    }
    let bif: Direct = match (module, function, arity) {
        ("lists", "reverse", 1) => |_, _, a| {
            list::length(&a[0])?;
            Some(list::reverse(take(&mut a[0]), Term::Nil))
        },
        ("maps", "get", 3) => |_, _, a| if let Term::Map(m) = &a[1] { Some(m.get(OrdTerm::of(&a[0])).cloned().unwrap_or_else(|| take(&mut a[2]))) } else { None },
        ("lists", "sort", 1) => |_, _, a| { let v = list(&a[0])?; sorted(&mut a[0], v, false, cmp) },
        ("lists", "usort", 1) => |_, _, a| { let v = list(&a[0])?; sorted(&mut a[0], v, true, cmp) },
        ("lists", "keysort", 2) => |_, _, a| { let v = list(&a[1])?; let k = key(&a[0], &v)?; sorted(&mut a[1], v, false, |a, b| cmp(of(a, k), of(b, k))) },
        ("lists", "ukeysort", 2) => |_, _, a| { let v = list(&a[1])?; let k = key(&a[0], &v)?; sorted(&mut a[1], v, true, |a, b| cmp(of(a, k), of(b, k))) },
        // What it gives is iodata(): here it is one binary, and there is nothing to join later.
        ("json", "encode", 1) => |vm, _, a| { let mut out = vec![]; write_json(&vm.atoms, &a[0], &mut out, TEXT, 100)?; out.shrink_to_fit(); Some(Term::Bin(BinVal::from_bytes(out))) },
        ("json", "decode", 1) => |_, _, a| match &a[0] { Term::Bin(b) if b.bit_len() <= TEXT * 8 => read_json::<true>(b), _ => None },
        ("lists", "flatten", 1) => |_, _, a| {
            fn flat(t: &Term, out: &mut Vec<Term>, depth: usize) -> Option<()> {
                for x in items(t)? {
                    match &*x { Term::Nil => {} Term::Cons(_) if depth > 0 => flat(&x, out, depth - 1)?, Term::Cons(_) => return None, x => out.push(x.clone()) }
                    if out.len() > MOST { return None; }
                }
                Some(())
            }
            if !items(&a[0])?.any(|x| x.is_list()) { return Some(take(&mut a[0])); }
            let mut out = vec![];
            flat(&a[0], &mut out, 100)?;
            Some(Term::list(out))
        },
        ("kylix_string", "length", 1) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let s = std::str::from_utf8(&bytes).ok()?;
            Some(Term::Int(kstr_cp_count(s) as i64))
        },
        ("kylix_string", "is_blank", 1) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let start = kstr_trim_start_idx(&bytes)?;
            Some(b_atom(vm, start == bytes.len()))
        },
        ("kylix_string", "char_at", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let Term::Int(i) = a[1] else { return None };
            if i < 0 { return Some(Term::Atom(vm.intern("undefined"))); }
            let s = std::str::from_utf8(&bytes).ok()?;
            let idx = i as usize;
            if s.is_ascii() {
                if idx < bytes.len() { Some(Term::Bin(BinVal::copy(&bytes[idx..idx + 1]))) } else { Some(Term::Atom(vm.intern("undefined"))) }
            } else {
                match s.chars().nth(idx) {
                    Some(c) => { let mut buf = [0u8; 4]; Some(Term::Bin(BinVal::copy(c.encode_utf8(&mut buf).as_bytes()))) }
                    None => Some(Term::Atom(vm.intern("undefined"))),
                }
            }
        },
        ("kylix_string", "contains", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            match &a[1] {
                Term::Bin(_) => {
                    let (_, sub) = kstr_bin(&a[1], TEXT)?;
                    Some(b_atom(vm, sub.is_empty() || kstr_find(&bytes, &sub).is_some()))
                }
                Term::Int(c @ 0..=0x10FFFF) => {
                    let ch = char::from_u32(*c as u32)?;
                    let mut buf = [0u8; 4];
                    let pat = ch.encode_utf8(&mut buf).as_bytes();
                    Some(b_atom(vm, kstr_find(&bytes, pat).is_some()))
                }
                _ => None,
            }
        },
        ("kylix_string", "starts_with", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, pat) = kstr_bin(&a[1], TEXT)?;
            Some(b_atom(vm, bytes.starts_with(&pat)))
        },
        ("kylix_string", "ends_with", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, pat) = kstr_bin(&a[1], TEXT)?;
            Some(b_atom(vm, bytes.ends_with(&pat)))
        },
        ("kylix_string", "index_of", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, sub) = kstr_bin(&a[1], TEXT)?;
            if sub.is_empty() { return Some(Term::Int(0)); }
            match kstr_find(&bytes, &sub) {
                Some(pos) => {
                    let prefix = std::str::from_utf8(&bytes[..pos]).ok()?;
                    Some(Term::Int(kstr_cp_count(prefix) as i64))
                }
                None => Some(Term::Atom(vm.intern("undefined"))),
            }
        },
        ("kylix_string", "last_index_of", 2) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, sub) = kstr_bin(&a[1], TEXT)?;
            if sub.is_empty() {
                let s = std::str::from_utf8(&bytes).ok()?;
                return Some(Term::Int(kstr_cp_count(s) as i64));
            }
            match kstr_rfind(&bytes, &sub) {
                Some(pos) => {
                    let prefix = std::str::from_utf8(&bytes[..pos]).ok()?;
                    Some(Term::Int(kstr_cp_count(prefix) as i64))
                }
                None => Some(Term::Atom(vm.intern("undefined"))),
            }
        },
        ("kylix_string", "trim", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let start = kstr_trim_start_idx(&bytes)?;
            let end = kstr_trim_end_idx(&bytes, start)?;
            Some(kstr_slice(b, &bytes, start, end))
        },
        ("kylix_string", "trim_start", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let start = kstr_trim_start_idx(&bytes)?;
            Some(kstr_slice(b, &bytes, start, bytes.len()))
        },
        ("kylix_string", "trim_end", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let end = kstr_trim_end_idx(&bytes, 0)?;
            Some(kstr_slice(b, &bytes, 0, end))
        },
        ("kylix_string", "substring", 2) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let Term::Int(start) = a[1] else { return None };
            let s = std::str::from_utf8(&bytes).ok()?;
            let off = kstr_cp_byte_offset(s, start.max(0) as usize);
            Some(kstr_slice(b, &bytes, off, s.len()))
        },
        ("kylix_string", "substring", 3) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let (Term::Int(start), Term::Int(end)) = (&a[1], &a[2]) else { return None };
            let s = std::str::from_utf8(&bytes).ok()?;
            let s0 = (*start).max(0) as usize;
            if *end <= (*start).max(0) { return Some(Term::Bin(BinVal::copy(&[]))); }
            let e0 = *end as usize;
            let (bs, be) = if s.is_ascii() {
                (s0.min(s.len()), e0.min(s.len()))
            } else {
                let mut bs = s.len();
                let mut be = s.len();
                for (ci, (bi, _)) in s.char_indices().enumerate() {
                    if ci == s0 { bs = bi; }
                    if ci == e0 { be = bi; break; }
                }
                (bs, be)
            };
            Some(kstr_slice(b, &bytes, bs, be))
        },
        ("kylix_string", "take", 2) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let Term::Int(n) = a[1] else { return None };
            if n <= 0 { return Some(Term::Bin(BinVal::copy(&[]))); }
            let s = std::str::from_utf8(&bytes).ok()?;
            let end = kstr_cp_byte_offset(s, n as usize);
            Some(kstr_slice(b, &bytes, 0, end))
        },
        ("kylix_string", "drop", 2) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let Term::Int(n) = a[1] else { return None };
            if n <= 0 { return Some(take(&mut a[0])); }
            let s = std::str::from_utf8(&bytes).ok()?;
            let start = kstr_cp_byte_offset(s, n as usize);
            Some(kstr_slice(b, &bytes, start, s.len()))
        },
        ("kylix_string", "first", 1) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let s = std::str::from_utf8(&bytes).ok()?;
            match s.chars().next() {
                Some(c) => { let mut buf = [0u8; 4]; Some(Term::Bin(BinVal::copy(c.encode_utf8(&mut buf).as_bytes()))) }
                None => Some(Term::Atom(vm.intern("undefined"))),
            }
        },
        ("kylix_string", "last", 1) => |vm, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let s = std::str::from_utf8(&bytes).ok()?;
            match s.chars().next_back() {
                Some(c) => { let mut buf = [0u8; 4]; Some(Term::Bin(BinVal::copy(c.encode_utf8(&mut buf).as_bytes()))) }
                None => Some(Term::Atom(vm.intern("undefined"))),
            }
        },
        ("kylix_string", "tail", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let s = std::str::from_utf8(&bytes).ok()?;
            match s.chars().next() {
                Some(c) => Some(kstr_slice(b, &bytes, c.len_utf8(), s.len())),
                None => Some(Term::Bin(BinVal::copy(&[]))),
            }
        },
        ("kylix_string", "upper", 1) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            if !bytes.is_ascii() { return None; }
            Some(Term::Bin(BinVal::from_bytes(bytes.to_ascii_uppercase())))
        },
        ("kylix_string", "lower", 1) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            if !bytes.is_ascii() { return None; }
            Some(Term::Bin(BinVal::from_bytes(bytes.to_ascii_lowercase())))
        },
        ("kylix_string", "reverse", 1) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            if bytes.is_ascii() {
                let mut out = bytes.to_vec();
                out.reverse();
                Some(Term::Bin(BinVal::from_bytes(out)))
            } else {
                let s = std::str::from_utf8(&bytes).ok()?;
                let mut out = Vec::with_capacity(bytes.len());
                let mut buf = [0u8; 4];
                for c in s.chars().rev() { out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes()); }
                Some(Term::Bin(BinVal::from_bytes(out)))
            }
        },
        ("kylix_string", "replace", 3) | ("kylix_string", "replace_all", 3) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, pat) = kstr_bin(&a[1], TEXT)?;
            let (_, rep) = kstr_bin(&a[2], TEXT)?;
            if pat.is_empty() { return Some(take(&mut a[0])); }
            let s = std::str::from_utf8(&bytes).ok()?;
            let pat_s = std::str::from_utf8(&pat).ok()?;
            let rep_s = std::str::from_utf8(&rep).ok()?;
            Some(Term::Bin(BinVal::from_bytes(s.replace(pat_s, rep_s).into_bytes())))
        },
        ("kylix_string", "replace_first", 3) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, pat) = kstr_bin(&a[1], TEXT)?;
            let (_, rep) = kstr_bin(&a[2], TEXT)?;
            if pat.is_empty() { return Some(take(&mut a[0])); }
            let s = std::str::from_utf8(&bytes).ok()?;
            let pat_s = std::str::from_utf8(&pat).ok()?;
            let rep_s = std::str::from_utf8(&rep).ok()?;
            Some(Term::Bin(BinVal::from_bytes(s.replacen(pat_s, rep_s, 1).into_bytes())))
        },
        ("kylix_string", "lines", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            if bytes.is_empty() { return Some(Term::Nil); }
            let mut parts = Vec::new();
            let mut pos = 0;
            let len = bytes.len();
            while pos < len {
                let mut end = pos;
                while end < len && bytes[end] != b'\n' && bytes[end] != b'\r' { end += 1; }
                parts.push(kstr_slice(b, &bytes, pos, end));
                if end < len {
                    if bytes[end] == b'\r' && end + 1 < len && bytes[end + 1] == b'\n' { pos = end + 2; } else { pos = end + 1; }
                } else {
                    break;
                }
            }
            Some(Term::list(parts))
        },
        ("kylix_string", "words", 1) => |_, _, a| {
            let (b, bytes) = kstr_bin(&a[0], TEXT)?;
            let s = std::str::from_utf8(&bytes).ok()?;
            let base = s.as_ptr() as usize;
            let parts: Vec<Term> = s.split_whitespace().map(|w| {
                let st = w.as_ptr() as usize - base;
                kstr_slice(b, &bytes, st, st + w.len())
            }).collect();
            Some(Term::list(parts))
        },
        ("kylix_string", "count", 2) => |_, _, a| {
            let (_, bytes) = kstr_bin(&a[0], TEXT)?;
            let (_, sub) = kstr_bin(&a[1], TEXT)?;
            if sub.is_empty() { return Some(Term::Int(0)); }
            let mut count = 0i64;
            let mut pos = 0;
            while let Some(rel) = kstr_find(&bytes[pos..], &sub) {
                count += 1;
                pos += rel + sub.len();
            }
            Some(Term::Int(count))
        },
        _ => return None,
    };
    Some(bif)
}

#[inline]
fn kstr_bin<'a>(t: &'a Term, max_bytes: usize) -> Option<(&'a BinVal, std::borrow::Cow<'a, [u8]>)> {
    let Term::Bin(b) = t else { return None };
    if b.bit_len() % 8 != 0 || b.bit_len() > max_bytes * 8 { return None; }
    Some((b, b.aligned()))
}

#[inline]
fn kstr_slice(b: &BinVal, bytes: &[u8], start: usize, end: usize) -> Term {
    let len = end - start;
    if len == 0 { return Term::Bin(BinVal::copy(&[])); }
    if b.is_byte_aligned() && !(bytes.len() > 4096 && len * 4 < bytes.len()) {
        Term::Bin(b.part(start * 8, len * 8))
    } else {
        Term::Bin(BinVal::copy(&bytes[start..end]))
    }
}

#[inline]
fn kstr_cp_count(s: &str) -> usize {
    if s.is_ascii() { s.len() } else { s.as_bytes().iter().filter(|&&c| (c & 0xC0) != 0x80).count() }
}

#[inline]
fn kstr_cp_byte_offset(s: &str, cp_idx: usize) -> usize {
    if s.is_ascii() { cp_idx.min(s.len()) } else { s.char_indices().nth(cp_idx).map_or(s.len(), |(i, _)| i) }
}

#[inline]
fn kstr_find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let nlen = needle.len();
    if nlen == 0 { return Some(0); }
    if nlen > haystack.len() { return None; }
    let first = needle[0];
    let mut i = 0;
    let limit = haystack.len() - nlen;
    while i <= limit {
        let Some(rel) = haystack[i..=limit].iter().position(|&b| b == first) else { return None };
        let pos = i + rel;
        if &haystack[pos..pos + nlen] == needle { return Some(pos); }
        i = pos + 1;
    }
    None
}

#[inline]
fn kstr_rfind(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    let nlen = needle.len();
    if nlen == 0 { return Some(haystack.len()); }
    if nlen > haystack.len() { return None; }
    let first = needle[0];
    let mut end = haystack.len() - nlen + 1;
    while end > 0 {
        let Some(pos) = haystack[..end].iter().rposition(|&b| b == first) else { return None };
        if &haystack[pos..pos + nlen] == needle { return Some(pos); }
        end = pos;
    }
    None
}

#[inline]
fn kstr_trim_start_idx(bytes: &[u8]) -> Option<usize> {
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b < 0x80 {
            if matches!(b, b' ' | b'\t' | b'\n' | 0x0B | 0x0C | b'\r') { i += 1; continue; }
            return Some(i);
        }
        let end = (i + 4).min(bytes.len());
        let s = match std::str::from_utf8(&bytes[i..end]) {
            Ok(s) => s,
            Err(e) if e.valid_up_to() > 0 => std::str::from_utf8(&bytes[i..i + e.valid_up_to()]).ok()?,
            Err(_) => return None,
        };
        let c = s.chars().next()?;
        if c.is_whitespace() { i += c.len_utf8(); } else { return Some(i); }
    }
    Some(i)
}

#[inline]
fn kstr_trim_end_idx(bytes: &[u8], start: usize) -> Option<usize> {
    let mut end = bytes.len();
    while end > start {
        let b = bytes[end - 1];
        if b < 0x80 {
            if matches!(b, b' ' | b'\t' | b'\n' | 0x0B | 0x0C | b'\r') { end -= 1; continue; }
            return Some(end);
        }
        let mut s_idx = end - 1;
        while s_idx > start && (bytes[s_idx] & 0xC0) == 0x80 { s_idx -= 1; }
        let s = std::str::from_utf8(&bytes[s_idx..end]).ok()?;
        let c = s.chars().next()?;
        if c.is_whitespace() { end = s_idx; } else { return Some(end); }
    }
    Some(end)
}

// ============================================================================
// 2. erlang:* BIFs
// ============================================================================

#[derive(Default)]
struct SpawnOptions {
    link: bool,
    monitor: Option<(Option<AliasMode>, Option<Term>)>,
    /// spawn_request/4: tag of the reply, and whether to send it on success and on error.
    reply_tag: Option<Term>,
    no_reply: (bool, bool),
    priority: Option<AtomId>,
}

impl SpawnOptions {
    fn parse(vm: &Vm, opts: &Term, request: bool) -> Option<Self> {
        let mut o = SpawnOptions::default();
        for opt in opts.to_vec()? {
            match &opt {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "link" => o.link = true,
                    "monitor" => o.monitor = Some((None, None)),
                    _ => return None,
                },
                Term::Tuple(t) if t.len() == 2 => {
                    let Term::Atom(key) = t[0] else { return None };
                    let word = if let Term::Atom(a) = t[1] { vm.atoms.get(a) } else { "" };
                    let size = matches!(t[1], Term::Int(n) if n >= 0);
                    match vm.atoms.get(key) {
                        "monitor" => o.monitor = Some(monitor_options(vm, &t[1])?),
                        "priority" => { priority(word)?; o.priority = vm.atoms.lookup(word); }
                        "message_queue_data" if matches!(word, "on_heap" | "off_heap") => {}
                        "async_dist" if matches!(word, "true" | "false") => {}
                        "fullsweep_after" | "min_heap_size" | "min_bin_vheap_size" | "scheduler" if size => {}
                        "max_heap_size" if size || matches!(t[1], Term::Map(_)) => {}
                        "reply_tag" if request => o.reply_tag = Some(t[1].clone()),
                        "reply" if request => o.no_reply = match word {
                            "yes" => (false, false),
                            "no" => (true, true),
                            "error_only" => (true, false),
                            "success_only" => (false, true),
                            _ => return None,
                        },
                        _ => return None,
                    }
                }
                _ => return None,
            }
        }
        Some(o)
    }

    /// The reply to spawn_request/4 for the request `reference`.
    fn reply(&self, vm: &mut Vm, to: u64, reference: u64, result: Result<u64, &str>) {
        if if result.is_ok() { self.no_reply.0 } else { self.no_reply.1 } { return; }
        let tag = self.reply_tag.clone().unwrap_or_else(|| Term::Atom(vm.intern("spawn_reply")));
        let (status, value) = match result { Ok(pid) => ("ok", Term::Pid(pid)), Err(e) => ("error", Term::Atom(vm.intern(e))) };
        let message = Term::tuple(vec![tag, Term::Ref(reference), Term::Atom(vm.intern(status)), value]);
        let _ = vm.send_msg(&Term::Pid(to), message);
    }
}

/// Spawn `[Fun]` or `[M, F, Args]`; also returns the reference of the monitor.
fn spawn(vm: &mut Vm, proc_idx: usize, what: &[Term], opts: SpawnOptions) -> Result<(u64, Option<u64>), Exc> {
    let pid = match what {
        [fun] => vm.spawn_fun(fun)?,
        [Term::Atom(m), Term::Atom(f), args] => match args.to_vec() {
            Some(args) => vm.spawn_mfa(*m, *f, &args)?,
            None => return Err(vm.make_error("badarg")),
        },
        _ => return Err(vm.make_error("badarg")),
    };
    let me = vm.procs[proc_idx].pid;
    if let Some(name) = opts.priority { vm.prioritize(vm.pid_to_idx[&pid], name, priority(vm.atoms.get(name)).unwrap_or(1)); }
    if opts.link { vm.link_procs(me, pid); }
    Ok((pid, opts.monitor.map(|(alias, tag)| vm.monitor_proc(me, Some(pid), Term::Pid(pid), tag, alias))))
}

fn spawned(pid: u64, reference: Option<u64>) -> Term {
    match reference {
        Some(r) => Term::tuple(vec![Term::Pid(pid), Term::Ref(r)]),
        None => Term::Pid(pid),
    }
}

/// erts_internal:spawn_request/4 and dist_spawn_request/4.
fn spawn_request(vm: &mut Vm, proc_idx: usize, node: Option<&Term>, what: &[Term], options: &Term, request: bool) -> Term {
    let me = vm.procs[proc_idx].pid;
    let valid = matches!(what, [Term::Atom(_), Term::Atom(_), args] if args.to_vec().is_some()) && options.to_vec().is_some()
        && node.is_none_or(|n| matches!(n, Term::Atom(_)));
    if !valid { return Term::Atom(vm.intern("badarg")); }
    let new_ref = |vm: &mut Vm| { vm.next_ref += 1; vm.next_ref - 1 };
    let Some(mut opts) = SpawnOptions::parse(vm, options, request) else {
        let r = new_ref(vm);
        SpawnOptions::default().reply(vm, me, r, Err("badopt"));
        return if request { Term::Ref(r) } else { Term::tuple(vec![Term::Ref(r), b_atom(vm, false)]) };
    };
    if let Some(Term::Atom(node)) = node {
        let r = new_ref(vm);
        let monitored = opts.monitor.is_some();
        vm.spawn_remote(*node, me, r, what, options, opts);
        return if request { Term::Ref(r) } else { Term::tuple(vec![Term::Ref(r), b_atom(vm, monitored)]) };
    }
    let start = SpawnOptions { link: opts.link, monitor: opts.monitor.take(), priority: opts.priority, ..Default::default() };
    match spawn(vm, proc_idx, what, start) {
        Ok((pid, monitor)) => {
            let r = monitor.unwrap_or_else(|| new_ref(vm));
            opts.reply(vm, me, r, Ok(pid));
            Term::Ref(r)
        }
        Err(_) => Term::Atom(vm.intern("badarg")),
    }
}

/// The items of erlang:fun_info/1.
fn fun_items(vm: &mut Vm, proc_idx: usize, fun: &FunVal) -> Vec<(&'static str, Term)> {
    let int = |n: usize| Term::int(n as i128);
    let kind = Term::Atom(vm.intern(if matches!(fun, FunVal::Export { .. }) { "external" } else { "local" }));
    match fun {
        FunVal::Export { module, func, arity } =>
            vec![("module", Term::Atom(*module)), ("name", Term::Atom(*func)), ("arity", int(*arity)), ("env", Term::Nil), ("type", kind)],
        FunVal::Local { module, code, entry_label, arity, env } => {
            let code = &vm.modules[*code];
            let entry = code.lambdas.iter().find(|l| l.label == *entry_label);
            let (name, index, uniq) = entry.map_or((*module, 0, 0), |l| (l.func, l.index, l.uniq));
            vec![
                ("pid", Term::Pid(vm.procs[proc_idx].pid)), ("module", Term::Atom(*module)), ("new_index", int(index)),
                ("new_uniq", Term::Bin(BinVal::from_bytes(code.md5.clone()))), ("index", int(index)), ("uniq", Term::int(uniq as i128)),
                ("name", Term::Atom(name)), ("arity", int(*arity)), ("env", Term::list(env.clone())), ("type", kind),
            ]
        }
        FunVal::Unknown { module, arity, index, uniq, md5, env } => vec![
            ("pid", Term::Pid(vm.procs[proc_idx].pid)), ("module", Term::Atom(*module)), ("new_index", int(*index)),
            ("new_uniq", Term::Bin(BinVal::from_bytes(md5.clone()))), ("index", int(*index)), ("uniq", Term::Int(*uniq as _)),
            ("name", Term::Nil), ("arity", int(*arity)), ("env", Term::list(env.clone())), ("type", kind),
        ],
    }
}

fn bif_erlang(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("pre_loaded", 0) => Ok(Term::list(ERTS_MODULES.iter().filter(|m| !m.0.starts_with("kylix_")).map(|m| Term::Atom(vm.intern(m.0))).collect())),
        // Unary arithmetic & logic
        ("+", 1) => {
            if args[0].is_number() { Ok(args[0].clone()) } else { Err(vm.make_error("badarith")) }
        }
        ("-", 1) => match &args[0] {
            Term::Int(n) => Ok(n.checked_neg().map(Term::Int).unwrap_or_else(|| Term::from_bigint(BigInt::from_i128(*n as i128).neg()))),
            Term::BigInt(b) => Ok(Term::from_bigint(b.neg())),
            Term::Float(x) => Ok(Term::Float(-x)),
            _ => Err(vm.make_error("badarith")),
        },
        ("bnot", 1) => match &args[0] {
            Term::Int(n) => Ok(Term::Int(!n)),
            Term::BigInt(b) => Ok(Term::from_bigint(b.neg().sub(&BigInt::from_i128(1)))),
            _ => Err(vm.make_error("badarith")),
        },
        ("not", 1) => match is_true(&vm.atoms, &args[0]) {
            Some(b) => Ok(b_atom(vm, !b)),
            None => Err(vm.make_error("badarg")),
        },

        // Binary arithmetic
        ("+", 2) => arith_bin(vm, &args[0], &args[1], '+'),
        ("-", 2) => arith_bin(vm, &args[0], &args[1], '-'),
        ("*", 2) => arith_bin(vm, &args[0], &args[1], '*'),
        ("/", 2) => match (args[0].as_f64(), args[1].as_f64()) {
            (Some(a), Some(b)) if b != 0.0 => {
                let r = a / b;
                if r.is_finite() { Ok(Term::Float(r)) } else { Err(vm.make_error("badarith")) }
            }
            _ => Err(vm.make_error("badarith")),
        },
        ("div", 2) => match (args[0].as_bigint(), args[1].as_bigint()) {
            (Some(a), Some(b)) => match a.div_rem(&b) {
                Some((q, _)) => Ok(Term::from_bigint(q)),
                None => Err(vm.make_error("badarith")),
            },
            _ => Err(vm.make_error("badarith")),
        },
        ("rem", 2) => match (args[0].as_bigint(), args[1].as_bigint()) {
            (Some(a), Some(b)) => match a.div_rem(&b) {
                Some((_, r)) => Ok(Term::from_bigint(r)),
                None => Err(vm.make_error("badarith")),
            },
            _ => Err(vm.make_error("badarith")),
        },
        ("band", 2) => bitwise_bin(vm, &args[0], &args[1], '&'),
        ("bor", 2) => bitwise_bin(vm, &args[0], &args[1], '|'),
        ("bxor", 2) => bitwise_bin(vm, &args[0], &args[1], '^'),
        ("bsl", 2) => bitshift(vm, &args[0], &args[1], true),
        ("bsr", 2) => bitshift(vm, &args[0], &args[1], false),

        // Boolean operators
        ("and", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a && b)),
            _ => Err(vm.make_error("badarg")),
        },
        ("or", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a || b)),
            _ => Err(vm.make_error("badarg")),
        },
        ("xor", 2) => match (is_true(&vm.atoms, &args[0]), is_true(&vm.atoms, &args[1])) {
            (Some(a), Some(b)) => Ok(b_atom(vm, a ^ b)),
            _ => Err(vm.make_error("badarg")),
        },

        // Comparisons

        // List operators ++ and --
        ("++", 2) => match list::length(&args[0]) {
            Some(_) => Ok(list::append(args[0].clone(), args[1].clone())),
            None => Err(vm.make_error("badarg")),
        },
        ("--", 2) => match (args[0].to_vec(), args[1].to_vec()) {
            (Some(mut lhs), Some(rhs)) => {
                for r in rhs {
                    if let Some(pos) = lhs.iter().position(|x| term_eq_exact(x, &r)) {
                        lhs.remove(pos);
                    }
                }
                Ok(Term::list(lhs))
            }
            _ => Err(vm.make_error("badarg")),
        },

        // Type tests (including OTP 29 is_integer/3 & is_record/1,2,3)
        ("is_integer", 3) => {
            if args[0].is_integer() && args[1].is_integer() && args[2].is_integer() {
                let ok = cmp_numbers(&args[0], &args[1]) != Ordering::Less
                    && cmp_numbers(&args[0], &args[2]) != Ordering::Greater;
                Ok(b_atom(vm, ok))
            } else if !args[1].is_integer() || !args[2].is_integer() {
                Err(vm.make_error("badarg"))
            } else {
                Ok(b_atom(vm, false))
            }
        }
        ("is_function", 2) => match (&args[0], &args[1]) {
            (Term::Fun(fv), Term::Int(n)) if *n >= 0 => {
                Ok(b_atom(vm, fv.arity() == *n as usize))
            }
            (_, Term::Int(n)) if *n >= 0 => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_record", 1) => Ok(b_atom(vm, matches!(args[0], Term::NativeRec(_)))),
        ("is_record", 2) => match (&args[0], &args[1]) {
            (Term::Tuple(v), Term::Atom(a)) => Ok(b_atom(vm, !v.is_empty() && matches!(v[0], Term::Atom(t) if t == *a))),
            (Term::NativeRec(r), Term::Atom(a)) => Ok(b_atom(vm, r.name == *a)),
            (_, Term::Atom(_)) => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },
        ("is_record", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Tuple(v), Term::Atom(a), Term::Int(sz)) if *sz >= 0 => {
                Ok(b_atom(vm, v.len() == *sz as usize && !v.is_empty() && matches!(v[0], Term::Atom(t) if t == *a)))
            }
            (Term::NativeRec(r), Term::Atom(m), Term::Atom(n)) => {
                Ok(b_atom(vm, r.module == *m && r.name == *n))
            }
            (_, Term::Atom(_), Term::Int(sz)) if *sz >= 0 => Ok(b_atom(vm, false)),
            (_, Term::Atom(_), Term::Atom(_)) => Ok(b_atom(vm, false)),
            _ => Err(vm.make_error("badarg")),
        },

        // Numeric BIFs
        ("abs", 1) => match &args[0] {
            Term::Int(n) => Ok(n.checked_abs().map(Term::Int).unwrap_or_else(|| Term::from_bigint(BigInt::from_i128(*n as i128).abs()))),
            Term::BigInt(b) => Ok(Term::from_bigint(b.abs())),
            Term::Float(x) => Ok(Term::Float(x.abs())),
            _ => Err(vm.make_error("badarg")),
        },
        ("float", 1) => match args[0].as_f64() {
            Some(f) if f.is_finite() => Ok(Term::Float(f)),
            _ => Err(vm.make_error("badarg")),
        },
        ("round" | "trunc" | "ceil" | "floor", 1) => match &args[0] {
            Term::Int(_) | Term::BigInt(_) => Ok(args[0].clone()),
            Term::Float(x) => Ok(float_to_int(match f { "round" => x.round(), "trunc" => x.trunc(), "ceil" => x.ceil(), _ => x.floor() })),
            _ => Err(vm.make_error("badarg")),
        },
        ("min", 2) => {
            if term_cmp(&args[0], &args[1], false) != Ordering::Greater { Ok(args[0].clone()) } else { Ok(args[1].clone()) }
        }
        ("max", 2) => {
            if term_cmp(&args[0], &args[1], false) != Ordering::Less { Ok(args[0].clone()) } else { Ok(args[1].clone()) }
        }

        // List / Tuple / Map / Binary structural BIFs
        ("hd", 1) => match &args[0] {
            Term::Cons(p) => Ok(p.head()),
            _ => Err(vm.make_error("badarg")),
        },
        ("tl", 1) => match &args[0] {
            Term::Cons(p) => Ok(p.tail()),
            _ => Err(vm.make_error("badarg")),
        },
        ("length", 1) => list::length(&args[0]).map(|n| Term::Int(n as i64)).ok_or_else(|| vm.make_error("badarg")),
        ("tuple_size", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::int(v.len() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("element", 2) => match (&args[0], &args[1]) {
            (Term::Int(idx), Term::Tuple(v)) if *idx >= 1 && (*idx as usize) <= v.len() => {
                Ok(v[*idx as usize - 1].clone())
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("setelement", 3) => match (&args[0], &args[1]) {
            (Term::Int(idx), Term::Tuple(v)) if *idx >= 1 && (*idx as usize) <= v.len() => {
                let mut nv = v.to_vec();
                nv[*idx as usize - 1] = args[2].clone();
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("tuple_to_list", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::list(v.to_vec())),
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_tuple", 1) => match args[0].to_vec() {
            Some(v) => Ok(Term::tuple(v)),
            None => Err(vm.make_error("badarg")),
        },
        ("map_size", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::int(m.len() as i128)),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("is_map_key", 2) => match &args[1] {
            Term::Map(m) => Ok(b_atom(vm, m.contains_key(&OrdTerm(args[0].clone())))),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("map_get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error_tuple("badkey", args[0].clone())),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("byte_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::int(((b.bit_len() + 7) / 8) as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("bit_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::int(b.bit_len() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("size", 1) => match &args[0] {
            Term::Tuple(v) => Ok(Term::int(v.len() as i128)),
            Term::Bin(b) => Ok(Term::int((b.bit_len() / 8) as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_part", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Tuple(t)) if t.len() == 2 => {
                binary_part_impl(vm, b, &t[0], &t[1])
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_part", 3) => match &args[0] {
            Term::Bin(b) => binary_part_impl(vm, b, &args[1], &args[2]),
            _ => Err(vm.make_error("badarg")),
        },
        ("split_binary", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(n)) if b.bit_len() % 8 == 0 && *n >= 0 && (*n as usize) * 8 <= b.bit_len() => {
                let split_bits = (*n as usize) * 8;
                let left = b.part(0, split_bits);
                let right = b.part(split_bits, b.bit_len() - split_bits);
                Ok(Term::tuple(vec![Term::Bin(left), Term::Bin(right)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("iolist_to_binary", 1) => {
            match &args[0] {
                // The same one, with no copy.
                Term::Bin(b) if b.bit_len() % 8 == 0 => return Some(Ok(args[0].clone())),
                Term::Bin(_) | Term::Nil | Term::Cons(_) => {}
                _ => return Some(Err(vm.make_error("badarg"))),
            }
            fiber::long(vm, args, iolist_binary)
        }
        ("list_to_binary", 1) => {
            if !matches!(args[0], Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            fiber::long(vm, args, iolist_binary)
        }
        ("iolist_size", 1) => {
            if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) {
                return Some(Err(vm.make_error("badarg")));
            }
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::int(buf.len() as i128)),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("list_to_bitstring", 1) => {
            match collect_bitlist(&args[0]) {
                Ok(b) => Ok(Term::Bin(b)),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("make_tuple", 2) => match args[0] {
            Term::Int(n) if (0..=0xffffff).contains(&n) => Ok(Term::tuple(vec![args[1].clone(); n as usize])),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_list", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Bin(b), Term::Int(i), Term::Int(j)) if b.bit_len() % 8 == 0
                && *i > 0 && *j >= *i && *j <= (b.bit_len() / 8) as i64 => {
                let bytes = b.aligned();
                Ok(Term::list(bytes[*i as usize - 1..*j as usize].iter().map(|&c| Term::int(c as i128)).collect()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_list", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len() % 8 == 0 => {
                let bytes = b.aligned();
                Ok(Term::list(bytes.iter().map(|x| Term::int(*x as i128)).collect()))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("atom_to_list", 1) => match &args[0] {
            Term::Atom(a) => Ok(Term::string(vm.atoms.get(*a))),
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_atom" | "list_to_existing_atom", 1) => {
            let name = args[0].to_string_lossy();
            to_atom(vm, name, f == "list_to_atom")
        }
        ("atom_to_binary", 1) | ("atom_to_binary", 2) => match &args[0] {
            Term::Atom(a) => Ok(Term::Bin(BinVal::from_bytes(vm.atoms.get(*a).as_bytes().to_vec()))),
            _ => Err(vm.make_error("badarg")),
        },
        ("binary_to_atom" | "binary_to_existing_atom", 1 | 2) => {
            let name = match (&args[0], args.get(1).map(|e| if let Term::Atom(e) = e { vm.atoms.get(*e) } else { "" })) {
                (Term::Bin(b), None | Some("utf8" | "unicode")) if b.bit_len() % 8 == 0 => String::from_utf8(b.to_bytes_aligned()).ok(),
                (Term::Bin(b), Some("latin1")) if b.bit_len() % 8 == 0 => Some(b.aligned().iter().map(|&c| c as char).collect()),
                _ => None,
            };
            to_atom(vm, name, f == "binary_to_atom")
        }
        ("integer_to_list", 1) => match args[0].as_bigint() {
            Some(bi) => Ok(Term::string(&bi.to_radix_string(10))),
            None => Err(vm.make_error("badarg")),
        },
        ("integer_to_list", 2) => match (args[0].as_bigint(), &args[1]) {
            (Some(bi), Term::Int(base)) if *base >= 2 && *base <= 36 => {
                Ok(Term::string(&bi.to_radix_string(*base as u32)))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("integer_to_binary", 1) => match args[0].as_bigint() {
            Some(bi) => Ok(Term::Bin(BinVal::from_bytes(bi.to_radix_string(10).into_bytes()))),
            None => Err(vm.make_error("badarg")),
        },
        ("integer_to_binary", 2) => match (args[0].as_bigint(), &args[1]) {
            (Some(bi), Term::Int(base)) if *base >= 2 && *base <= 36 => {
                Ok(Term::Bin(BinVal::from_bytes(bi.to_radix_string(*base as u32).into_bytes())))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("list_to_integer", 1 | 2) => {
            let base = match args.get(1) { None => 10, Some(Term::Int(b)) if (2..=36).contains(b) => *b as u32, _ => return Some(Err(vm.make_error("badarg"))) };
            match args[0].to_string_lossy() {
                Some(s) if BigInt::too_long(s.len(), base) => Err(vm.make_error("system_limit")),
                s => s.and_then(|s| BigInt::parse(s.as_bytes(), base)).ok_or_else(|| vm.make_error("badarg")),
            }
        }
        ("binary_to_integer", 1 | 2) => match (&args[0], args.get(1).unwrap_or(&Term::Int(10))) {
            (Term::Bin(b), Term::Int(base)) if b.bit_len() % 8 == 0 && (2..=36).contains(base) => {
                if BigInt::too_long(b.bit_len() / 8, *base as u32) { return Some(Err(vm.make_error("system_limit"))); }
                let n = if b.bit_offset() % 8 == 0 { let at = b.bit_offset() / 8; BigInt::parse(&b.bytes()[at..at + b.bit_len() / 8], *base as u32) }
                    else { BigInt::parse(&b.aligned(), *base as u32) };
                n.ok_or_else(|| vm.make_error("badarg"))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unique_integer", 0) => {
            let n = vm.next_ref as i128;
            vm.next_ref += 1;
            Ok(Term::int(n))
        }
        ("unique_integer", 1) => match args[0].to_vec() {
            Some(opts) => {
                for o in &opts {
                    match o {
                        Term::Atom(a) if matches!(vm.atoms.get(*a), "positive" | "monotonic") => {}
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                let n = vm.next_ref as i128;
                vm.next_ref += 1;
                Ok(Term::int(n))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("pid_to_list", 1) => match &args[0] {
            Term::Pid(p) => Ok(Term::string(&vm.atoms.nodes.pid_text(*p))),
            _ => Err(vm.make_error("badarg")),
        },
        ("fun_to_list", 1) => match &args[0] {
            Term::Fun(f) => {
                let text = match &**f {
                    FunVal::Export { .. } => format_term(&args[0], &vm.atoms),
                    FunVal::Local { module, code, entry_label, .. } => {
                        let entry = vm.modules[*code].lambdas.iter().find(|l| l.label == *entry_label);
                        let (index, uniq) = entry.map_or((0, 0), |l| (l.index, l.uniq));
                        format!("#Fun<{}.{index}.{uniq}>", vm.atoms.get(*module))
                    }
                    FunVal::Unknown { module, index, uniq, .. } => format!("#Fun<{}.{index}.{uniq}>", vm.atoms.get(*module)),
                };
                Ok(Term::string(&text))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_to_list", 1) => match &args[0] {
            Term::Port(p) => Ok(Term::string(&format!("#Port<{}>", vm.atoms.nodes.text(*p)))),
            _ => Err(vm.make_error("badarg")),
        },
        ("ref_to_list", 1) => match &args[0] {
            t @ (Term::Ref(_) | Term::Handle(_)) => Ok(Term::string(&format_term(t, &vm.atoms))),
            _ => Err(vm.make_error("badarg")),
        },
        ("float_to_list" | "float_to_binary", 1 | 2) => {
            let text = match (&args[0], args.get(1)) {
                (Term::Float(x), None) => Some(scientific(*x, 20)),
                (Term::Float(x), Some(options)) => float_text(vm, *x, options),
                _ => None,
            };
            match text {
                Some(s) if f == "float_to_list" => Ok(Term::string(&s)),
                Some(s) => Ok(Term::Bin(BinVal::from_bytes(s.into_bytes()))),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("list_to_float", 1) => match args[0].to_string_lossy().and_then(|s| strict_float(&s)) {
            Some(f) if f.is_finite() => Ok(Term::Float(f)),
            _ => Err(vm.make_error("badarg")),
        },

        // Crypto & ETF
        ("md5", 1) => {
            let mut buf = Vec::new();
            match collect_iolist(&args[0], &mut buf) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(md5_bytes(&buf).to_vec()))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("term_to_binary" | "external_size" | "term_to_iovec", 1 | 2) => {
            let options = match args.get(1) { Some(o) => etf_options(vm, o), None => Some(EtfOptions::default()) };
            let Some(mut options) = options else { return Some(Err(vm.make_error("badarg"))) };
            if f == "external_size" { options.level = 0; }
            let what = ["external_size", "term_to_iovec", ""].into_iter().find(|n| *n == f).unwrap_or("");
            let work = move |vm: &mut Vm, args: &[Term]| { let bytes = encode_etf_with(&args[0], vm, options); Ok(match what {

                "external_size" => Term::int(bytes.len() as i128),
                "term_to_iovec" => Term::list(vec![Term::Bin(BinVal::from_bytes(bytes))]),
                _ => Term::Bin(BinVal::from_bytes(bytes)),
            }) };
            if heavy(&args[0], &mut 100) { fiber::long(vm, args, work) } else { work(vm, args) }
        }
        ("binary_to_term", 1 | 2) => {
            let (mut safe, mut used, mut valid) = (false, false, true);
            for option in args.get(1).map_or(Some(vec![]), Term::to_vec).unwrap_or_else(|| vec![Term::Nil]) {
                match option {
                    Term::Atom(a) if vm.atoms.get(a) == "safe" => safe = true,
                    Term::Atom(a) if vm.atoms.get(a) == "used" => used = true,
                    _ => valid = false,
                }
            }
            let work = move |vm: &mut Vm, args: &[Term]| {
                let term = match &args[0] {
                    Term::Bin(b) if valid && b.bit_len() % 8 == 0 =>
                        EtfReader { data: &b.aligned(), at: 0, atoms: &mut vm.atoms, modules: &vm.modules, safe }.read_all(),
                    _ => None,
                };
                match term {
                    Some((t, n)) if used => Ok(Term::tuple(vec![t, Term::int(n as i128)])),
                    Some((t, _)) => Ok(t),
                    None => Err(vm.make_error("badarg")),
                }
            };
            if matches!(&args[0], Term::Bin(b) if b.bit_len() > MUCH / 8) { fiber::long(vm, args, work) } else { work(vm, args) }
        }

        // Funs & Apply
        ("make_fun", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Atom(m), Term::Atom(fn_a), Term::Int(a)) if *a >= 0 => {
                Ok(vm.export_fun(*m, *fn_a, *a as usize))
            }
            _ => Err(vm.make_error("badarg")),
        },
        // Calls with a proper argument list never get here.
        ("apply", 2 | 3) => Err(vm.make_error("badarg")),

        // Exceptions
        ("error", 1) | ("nif_error", 1 | 2) => Err(Exc::new(vm.intern("error"), args[0].clone())),
        ("error", 2 | 3) => {
            // Options of error/3: [{error_info, Map}]
            let info = args.get(2).and_then(|o| o.to_vec()).and_then(|o| {
                o.into_iter().find(|o| matches!(o, Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "error_info")))
            });
            let mut e = Exc::new(vm.intern("error"), args[0].clone());
            e.trace = match &args[1] {
                Term::Nil | Term::Cons(_) => Trace::Args(Some(args[1].clone()), info),
                _ => Trace::Args(None, info),
            };
            Err(e)
        }
        ("exit", 1) => Err(Exc::new(vm.intern("exit"), args[0].clone())),
        ("throw", 1) => Err(Exc::new(vm.intern("throw"), args[0].clone())),
        ("raise", 3) => {
            let trace = args[2].to_vec().and_then(|t| t.into_iter().map(|entry| match &entry {
                Term::Tuple(e) if e.len() == 3 && matches!(e[0], Term::Atom(_)) => {
                    Some(Term::tuple(vec![e[0].clone(), e[1].clone(), e[2].clone(), Term::Nil]))
                }
                Term::Tuple(e) if (2..=4).contains(&e.len()) => Some(entry.clone()),
                _ => None,
            }).take(8).collect::<Option<Vec<_>>>());
            match (&args[0], trace) {
                (Term::Atom(c), Some(t)) if matches!(vm.atoms.get(*c), "error" | "exit" | "throw") => {
                    Err(Exc { class: *c, reason: args[1].clone(), trace: Trace::Full(Term::list(t)) })
                }
                _ => Ok(Term::Atom(vm.intern("badarg"))),
            }
        }

        // Processes & Process Dictionary
        ("self", 0) => Ok(Term::Pid(vm.procs[proc_idx].pid)),
        ("make_ref", 0) => {
            let r = vm.next_ref;
            vm.next_ref += 1;
            Ok(Term::Ref(r))
        }
        ("spawn", 1) if !matches!(&args[0], Term::Fun(f) if matches!(**f, FunVal::Local { arity: 0, .. } | FunVal::Export { arity: 0, .. })) => return None,
        ("spawn" | "spawn_link" | "spawn_monitor", 1 | 3) | ("spawn_system_process", 3) => spawn(vm, proc_idx, args, SpawnOptions {
            link: f == "spawn_link",
            monitor: (f == "spawn_monitor").then_some((None, None)),
            ..Default::default()
        }).map(|(pid, reference)| spawned(pid, reference)),
        ("spawn_opt", 2 | 4) => {
            let (what, opts) = args.split_at(args.len() - 1);
            let Some(opts) = SpawnOptions::parse(vm, &opts[0], false) else { return Some(Err(vm.make_error("badarg"))) };
            spawn(vm, proc_idx, what, opts).map(|(pid, reference)| spawned(pid, reference))
        }
        ("register", 2) => match (&args[0], &args[1]) {
            (Term::Atom(name), Term::Pid(pid)) => {
                if vm.atoms.get(*name) == "undefined" || vm.registered.contains_key(name) {
                    return Some(Err(vm.make_error("badarg")));
                }
                if let Some(&idx) = vm.pid_to_idx.get(pid) {
                    if matches!(vm.procs[idx].state, ProcState::Exited(_)) || vm.procs[idx].name.is_some() {
                        return Some(Err(vm.make_error("badarg")));
                    }
                    vm.registered.insert(*name, *pid);
                    vm.procs[idx].name = Some(*name);
                    Ok(b_atom(vm, true))
                } else {
                    Err(vm.make_error("badarg"))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("whereis", 1) => match &args[0] {
            Term::Atom(name) => match vm.registered.get(name) {
                Some(&pid) => Ok(Term::Pid(pid)),
                None => Ok(Term::Atom(vm.intern("undefined"))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("unregister", 1) => match &args[0] {
            Term::Atom(name) => {
                if let Some(pid) = vm.registered.remove(name) {
                    if let Some(&idx) = vm.pid_to_idx.get(&pid) {
                        if vm.procs[idx].name == Some(*name) {
                            vm.procs[idx].name = None;
                        }
                    }
                    Ok(b_atom(vm, true))
                } else {
                    Err(vm.make_error("badarg"))
                }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("registered", 0) => {
            let names: Vec<Term> = vm.registered.keys().map(|&a| Term::Atom(a)).collect();
            Ok(Term::list(names))
        }
        ("put", 2) => {
            let prev = vm.procs[proc_idx].dict.insert(OrdTerm(args[0].clone()), args[1].clone());
            Ok(prev.unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("get", 0) => {
            let items: Vec<Term> = vm.procs[proc_idx].dict.iter()
                .map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
            Ok(Term::list(items))
        }
        ("get", 1) => {
            Ok(vm.procs[proc_idx].dict.get(&OrdTerm(args[0].clone())).cloned()
                .unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("erase", 0) => {
            let old = std::mem::take(&mut vm.procs[proc_idx].dict);
            let items: Vec<Term> = old.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
            Ok(Term::list(items))
        }
        ("erase", 1) => {
            let prev = vm.procs[proc_idx].dict.remove(&OrdTerm(args[0].clone()));
            Ok(prev.unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
        }
        ("halt", 0) => { vm.halted = Some(0); Ok(Term::Atom(vm.intern("ok"))) }
        ("halt", 1 | 2) => {
            let kept = args.get(1).and_then(Term::to_vec).unwrap_or_default().iter().any(|o| matches!(o, Term::Tuple(v)
                if matches!(v[..], [Term::Atom(k), Term::Atom(b)] if vm.atoms.get(k) == "flush" && vm.atoms.get(b) == "false")));
            vm.flush_at_end = !kept;
            vm.halted = Some(match &args[0] {
                Term::Int(n) if *n >= 0 => *n as i32 & 255,
                Term::Atom(a) if vm.atoms.get(*a) == "abort" => std::process::abort(),
                slogan => match term_to_utf8_string(slogan) {
                    Ok(text) => { eprintln!("{text}"); 1 }
                    Err(_) => return Some(Err(vm.make_error("badarg"))),
                }
            });
            Ok(Term::Atom(vm.intern("ok")))
        }

        // module_info
        ("get_module_info", 1) => match &args[0] {
            Term::Atom(m) => {
                if let Some(mid) = vm.mod_by_name.get(m).copied() {
                    let mod_a = vm.intern("module");
                    let exp_a = vm.intern("exports");
                    let attr_a = vm.intern("attributes");
                    let comp_a = vm.intern("compile");
                    let md5_a = vm.intern("md5");
                    let exps = exported(vm, *m, mid);
                    let attrs = vm.modules[mid].attrs.clone();
                    let cinf = vm.modules[mid].compile_info.clone();
                    let md5 = Term::Bin(BinVal::from_bytes(vm.modules[mid].md5.clone()));
                    Ok(Term::list(vec![
                        Term::tuple(vec![Term::Atom(mod_a), Term::Atom(*m)]),
                        Term::tuple(vec![Term::Atom(exp_a), exps]),
                        Term::tuple(vec![Term::Atom(attr_a), attrs]),
                        Term::tuple(vec![Term::Atom(comp_a), cinf]),
                        Term::tuple(vec![Term::Atom(md5_a), md5]),
                    ]))
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("get_module_info", 2) => match (&args[0], &args[1]) {
            (Term::Atom(m), Term::Atom(key)) => {
                if let Some(mid) = vm.mod_by_name.get(m).copied() {
                    match vm.atoms.get(*key) {
                        "module" => Ok(Term::Atom(*m)),
                        "exports" => Ok(exported(vm, *m, mid)),
                        "functions" => Ok(functions(vm, *m, mid)),
                        // What is native is in the VM, not in a library that the module loaded.
                        "nifs" => Ok(Term::Nil),
                        "attributes" => Ok(vm.modules[mid].attrs.clone()),
                        "compile" => Ok(vm.modules[mid].compile_info.clone()),
                        "md5" => Ok(Term::Bin(BinVal::from_bytes(vm.modules[mid].md5.clone()))),
                        _ => Err(vm.make_error("badarg")),
                    }
                } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("function_exported", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Atom(m), Term::Atom(fun), Term::Int(ar)) if *ar >= 0 => {
                // Those of ERTS are always there, and are loaded when first used.
                vm.ensure_module(*m);
                let exported = vm.resolve_export(*m, *fun, *ar as usize).is_some() || otp_native::is_native(vm.atoms.get(*m), vm.atoms.get(*fun), *ar as usize);
                Ok(b_atom(vm, exported))
            }
            _ => Err(vm.make_error("badarg")),
        },
        // Process links, monitors, flags, timers, distribution
        ("link", 1) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.link_procs(me, *target);
                Ok(b_atom(vm, true))
            }
            Term::Port(id) => {
                let me = vm.procs[proc_idx].pid;
                if !vm.link_port(*id, me) {
                    let noproc = Term::Atom(vm.intern("noproc"));
                    vm.deliver_exit_signal(args[0].clone(), me, noproc, true);
                }
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("unlink", 1) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                vm.unlink_procs(me, *target);
                Ok(b_atom(vm, true))
            }
            Term::Port(id) => { let me = vm.procs[proc_idx].pid; vm.unlink_port(*id, me); Ok(b_atom(vm, true)) }
            _ => Err(vm.make_error("badarg")),
        },
        ("monitor", 2 | 3) => return monitor(vm, proc_idx, args),
        ("alias", 0) | ("alias", 1) => {
            let mut mode = AliasMode::Explicit;
            if args.len() == 1 {
                let Some(opts) = args[0].to_vec() else { return Some(Err(vm.make_error("badarg"))) };
                for o in opts {
                    match &o {
                        Term::Atom(a) if vm.atoms.get(*a) == "reply" => mode = AliasMode::Reply,
                        Term::Atom(a) if vm.atoms.get(*a) == "explicit_unalias" => mode = AliasMode::Explicit,
                        Term::Atom(a) if vm.atoms.get(*a) == "priority" => {}
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
            }
            let r = vm.next_ref;
            vm.next_ref += 1;
            let me = vm.procs[proc_idx].pid;
            vm.mark(me, r);
            vm.add_alias(r, me, mode);
            Ok(Term::Ref(r))
        }
        ("unalias", 1) => match args[0] {
            Term::Ref(r) => {
                let me = vm.procs[proc_idx].pid;
                let mine = vm.aliases.get(&r).is_some_and(|(owner, _)| *owner == me);
                if mine { vm.remove_alias(r); }
                Ok(b_atom(vm, mine))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("demonitor", 1 | 2) => return demonitor(vm, proc_idx, args),
        ("hibernate", 0) => {
            if vm.procs[proc_idx].mailbox.is_empty() { vm.procs[proc_idx].state = ProcState::Waiting(None); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("exit", 2) => match &args[0] {
            Term::Pid(target) => {
                let me = vm.procs[proc_idx].pid;
                if dist::is_external(*target) { vm.exit_remote(me, *target, args[1].clone(), false); return Some(Ok(b_atom(vm, true))); }
                vm.deliver_exit_signal(Term::Pid(me), *target, args[1].clone(), false);
                Ok(b_atom(vm, true))
            }
            Term::Port(id) if !dist::is_external(*id) => {
                let kill = matches!(args[1], Term::Atom(a) if vm.atoms.get(a) == "kill");
                let reason = if kill { Term::Atom(vm.intern("killed")) } else { args[1].clone() };
                vm.close_port(*id, reason);
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("process_flag", 2) => match &args[0] {
            Term::Atom(k) if vm.atoms.get(*k) == "trap_exit" => {
                let old = vm.procs[proc_idx].trap_exit;
                if let Some(b) = is_true(&vm.atoms, &args[1]) {
                    vm.procs[proc_idx].trap_exit = b;
                    Ok(b_atom(vm, old))
                } else { Err(vm.make_error("badarg")) }
            }
            Term::Atom(k) if vm.atoms.get(*k) == "monitor_nodes" => monitor_nodes(vm, proc_idx, None, &args[1]),
            Term::Tuple(v) if v.len() == 2 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "monitor_nodes") =>
                monitor_nodes(vm, proc_idx, Some(v[1].clone()), &args[1]),
            Term::Atom(flag) => match process_flag_default(vm.atoms.get(*flag)) {
                Some(default) => {
                    if vm.atoms.get(*flag) == "priority" {
                        let Some(n) = priority(if let Term::Atom(a) = args[1] { vm.atoms.get(a) } else { "" }) else { return Some(Err(vm.make_error("badarg"))) };
                        vm.procs[proc_idx].priority = n;
                    }
                    let default = match default { Ok(n) => Term::int(n), Err(name) => Term::Atom(vm.intern(name)) };
                    Ok(vm.procs[proc_idx].rare.flags.insert(*flag, args[1].clone()).unwrap_or(default))
                }
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("is_process_alive", 1) => match &args[0] {
            Term::Pid(p) => {
                let alive = vm.pid_to_idx.get(p)
                    .map(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)))
                    .unwrap_or(false);
                Ok(b_atom(vm, alive))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("is_alive" | "node" | "nodes" | "setnode" | "monitor_node", 0..=3) => match dist::bif(vm, proc_idx, f, args) {
            Some(r) => r,
            None if f == "setnode" => return None,
            None => Err(vm.make_error("badarg")),
        },
        ("processes", 0) => {
            let mut pids: Vec<u64> = vm.procs.iter().filter(|p| !matches!(p.state, ProcState::Exited(_))).map(|p| p.pid).collect();
            pids.sort_unstable();
            Ok(Term::list(pids.into_iter().map(Term::Pid).collect()))
        }
        ("list_to_pid", 1) => match term_to_utf8_string(&args[0]) {
            Ok(s) => {
                let inner = s.strip_prefix('<').and_then(|x| x.strip_suffix('>'));
                let parts: Vec<&str> = inner.map(|x| x.split('.').collect()).unwrap_or_default();
                if parts.len() == 3 {
                    if let (Ok(node), Ok(n), Ok(serial)) = (parts[0].parse(), parts[1].parse(), parts[2].parse()) {
                        if let Some(pid) = vm.atoms.nodes.pid_from_text(node, n, serial) { return Some(Ok(Term::Pid(pid))); }
                    }
                }
                Err(vm.make_error("badarg"))
            }
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("memory", 0) => {
            let all = memory(vm).map(|(k, n)| Term::tuple(vec![Term::Atom(vm.intern(k)), Term::int(n as i128)]));
            Ok(Term::list(all.to_vec()))
        }
        ("memory", 1) => {
            let all = memory(vm);
            let find = |vm: &Vm, t: &Term| if let Term::Atom(a) = t { all.iter().find(|m| m.0 == vm.atoms.get(*a)).map(|m| Term::int(m.1 as i128)) } else { None };
            let answer = match args[0].to_vec() {
                Some(names) => names.into_iter().map(|k| find(vm, &k).map(|n| Term::tuple(vec![k, n]))).collect::<Option<Vec<_>>>().map(Term::list),
                None => find(vm, &args[0]),
            };
            answer.ok_or_else(|| vm.make_error("badarg"))
        }
        ("port_info", 1) => match &args[0] {
            Term::Port(id) => {
                let items: Vec<_> = ["name", "links", "id", "connected", "input", "output", "os_pid"]
                    .iter().filter_map(|k| vm.driver_port_info(*id, k)).collect();
                Ok(if items.is_empty() { Term::Atom(vm.intern("undefined")) } else { Term::list(items) })
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_info", 2) => match (&args[0], &args[1]) {
            (Term::Port(id), Term::Atom(a)) => {
                let item = vm.atoms.get(*a).to_string();
                if !inet_drv::PORT_ITEMS.contains(&item.as_str()) { return Some(Err(vm.make_error("badarg"))); }
                Ok(vm.driver_port_info(*id, &item).unwrap_or_else(|| Term::Atom(vm.intern("undefined"))))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("process_display", 2) => match (&args[0], &args[1]) {
            (Term::Pid(p), Term::Atom(a)) if vm.pid_to_idx.contains_key(p) && vm.atoms.get(*a) == "backtrace" =>
                Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("process_info", 1 | 2) => {
            let Term::Pid(pid) = args[0] else { return Some(Err(vm.make_error("badarg"))) };
            let index = vm.pid_to_idx.get(&pid).copied().filter(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)));
            let items = match args.get(1) {
                None => INFO_ITEMS.iter().map(|n| Term::Atom(vm.intern(n))).collect(),
                Some(list @ (Term::Nil | Term::Cons(_))) => match list.to_vec() { Some(l) => l, None => return Some(Err(vm.make_error("badarg"))) },
                Some(item) => vec![item.clone()],
            };
            let mut out = vec![];
            for item in &items {
                let Some(value) = process_item(vm, index.unwrap_or(proc_idx), item) else { return Some(Err(vm.make_error("badarg"))) };
                out.push(Term::tuple(vec![item.clone(), value]));
            }
            if index.is_none() { return Some(Ok(Term::Atom(vm.intern("undefined")))); }
            let unnamed = |t: &Term| matches!(t, Term::Tuple(t) if matches!((&t[0], &t[1]), (Term::Atom(a), Term::Nil) if vm.atoms.get(*a) == "registered_name"));
            if args.len() == 1 { out.retain(|t| !unnamed(t)); }
            match args.get(1) {
                None | Some(Term::Nil | Term::Cons(_)) => Ok(Term::list(out)),
                _ if unnamed(&out[0]) => Ok(Term::Nil),
                _ => Ok(out.remove(0)),
            }
        }
        ("send_after" | "start_timer", 3 | 4) => {
            let mut absolute = false;
            let known = args.get(3).is_none_or(|o| options(vm, o, &mut [("abs", &mut absolute)]));
            let deadline = match args[0] {
                // As many as fit in nanoseconds.
                Term::Int(ms) if known && (ms >= 0 || absolute) && ms <= i64::MAX / 1_000_000 => {
                    let after = Duration::from_millis(ms.max(0) as u64);
                    if absolute { vm.start_time + after } else { Instant::now() + after }
                }
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            if !matches!(args[1], Term::Pid(_) | Term::Atom(_)) { return Some(Err(vm.make_error("badarg"))); }
            let timer = VmTimer { dest: args[1].clone(), msg: args[2].clone(), is_timer_msg: f == "start_timer" };
            Ok(Term::Ref(vm.add_timer(deadline, timer)))
        }
        ("read_timer" | "cancel_timer", 1 | 2) => {
            let (mut later, mut info) = (false, true);
            let known = args.get(1).is_none_or(|o| options(vm, o, &mut [("async", &mut later), ("info", &mut info)]));
            let Term::Ref(r) = args[0] else { return Some(Err(vm.make_error("badarg"))) };
            if !known { return Some(Err(vm.make_error("badarg"))); }
            let deadline = if f == "read_timer" { vm.timer_time.get(&r).copied() } else { vm.cancel_timer(r) };
            let result = match deadline {
                Some(d) => Term::int(d.saturating_duration_since(Instant::now()).as_millis() as i128),
                None => b_atom(vm, false),
            };
            if info && !later { return Some(Ok(result)); }
            if info {
                let message = Term::tuple(vec![Term::Atom(vm.intern(f)), args[0].clone(), result]);
                let _ = vm.send_msg(&Term::Pid(vm.procs[proc_idx].pid), message);
            }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("send" | "!", 2) => {
            if let Err(e) = vm.send_msg(&args[0], args[1].clone()) { return Some(Err(e)); }
            Ok(args[1].clone())
        }
        ("send", 3) => {
            let node = match &args[0] {
                Term::Tuple(v) => match v.get(1) { Some(Term::Atom(n)) => Some(*n), _ => None },
                to => vm.atoms.nodes.node(to),
            };
            let noconnect = Term::Atom(vm.intern("noconnect"));
            if node.is_some_and(|n| n != vm.atoms.nodes.this && !vm.is_connected(n)) && args[2].to_vec().is_some_and(|o| o.iter().any(|o| term_eq_exact(o, &noconnect))) {
                return Some(Ok(noconnect));
            }
            if let Err(e) = vm.send_msg(&args[0], args[1].clone()) { return Some(Err(e)); }
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("iolist_to_iovec", 1) => {
            fiber::long(vm, args, |vm, args| {
                let (mut buf, mut out) = (vec![], list::Pile::default());
                if matches!(args[0], Term::Int(_)) || iovec(&args[0], &mut buf, &mut out).is_err() { return Err(vm.make_error("badarg")); }
                if !buf.is_empty() { out.push(Term::Bin(BinVal::from_bytes(buf))); }
                Ok(out.list(Term::Nil))
            })
        }
        ("dflag_unicode_io", 1) => Err(vm.make_error("badarg")),
        ("port_set_data", 2) => match &args[0] {
            Term::Port(id) if vm.sockets.contains_key(id) => {
                vm.port_data.insert(*id, args[1].clone());
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_get_data", 1) => match &args[0] {
            Term::Port(id) if vm.sockets.contains_key(id) => Ok(vm.port_data.get(id).cloned().unwrap_or_else(|| Term::Atom(vm.intern("undefined")))),
            _ => Err(vm.make_error("badarg")),
        },
        ("yield", 0) => Ok(b_atom(vm, true)),
        ("prepare_loading", 2) => prepare_loading(vm, &args[0], &args[1]),
        ("has_prepared_code_on_load", 1) => match &args[0] {
            Term::Ref(r) if vm.prepared.contains_key(r) => { let b = vm.prepared[r].on_load; Ok(b_atom(vm, b)) }
            _ => Err(vm.make_error("badarg")),
        },
        ("finish_loading", 1) => {
            let refs = args[0].to_vec().map(|l| l.iter().map(|r| match r { Term::Ref(r) if vm.prepared.contains_key(r) => Some(*r), _ => None }).collect::<Option<Vec<u64>>>());
            let Some(Some(refs)) = refs else { return Some(Err(vm.make_error("badarg"))) };
            let mut on_load = vec![];
            let twice: Vec<Term> = refs.iter().map(|r| vm.prepared[r].name).filter(|m| vm.mod_by_name.contains_key(m) && vm.old_code.contains_key(m)).map(Term::Atom).collect();
            if !twice.is_empty() { return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("not_purged")), Term::list(twice)]))); }
            for r in refs {
                let Some(module) = vm.prepared.remove(&r) else { return Some(Err(vm.make_error("badarg"))) };
                if module.on_load { on_load.push(Term::Atom(module.name)); }
                vm.install(module);
            }
            if on_load.is_empty() { return Some(Ok(Term::Atom(vm.intern("ok")))); }
            Ok(Term::tuple(vec![Term::Atom(vm.intern("on_load")), Term::list(on_load)]))
        }
        ("load_module", 2) => match prepare_loading(vm, &args[0], &args[1]) {
            Ok(Term::Ref(r)) => {
                let module = vm.prepared.remove(&r).unwrap();
                if vm.mod_by_name.contains_key(&module.name) && vm.old_code.contains_key(&module.name) {
                    return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("not_purged"))])));
                }
                vm.install(module);
                Ok(Term::tuple(vec![Term::Atom(vm.intern("module")), args[0].clone()]))
            }
            other => other,
        },
        // A module whose on_load function failed is not kept, and the one before it is the current one again.
        ("finish_after_on_load", 2) => match (&args[0], is_true(&vm.atoms, &args[1])) {
            (Term::Atom(m), Some(keep)) => {
                if !keep {
                    let before = vm.old_code.remove(m);
                    vm.uninstall(*m);
                    vm.purge(*m, proc_idx, true);
                    if let Some(id) = before { vm.mod_by_name.insert(*m, id); vm.code_version += 1; }
                }
                Ok(b_atom(vm, true))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete_module", 1) => match &args[0] {
            Term::Atom(m) if vm.mod_by_name.contains_key(m) && vm.old_code.contains_key(m) => {
                vm.report(proc_idx, "Module ~p must be purged before deleting~n", vec![args[0].clone()]);
                Err(vm.make_error("badarg"))
            }
            Term::Atom(m) => Ok(Term::Atom(if vm.uninstall(*m) { atom::TRUE } else { vm.intern("undefined") })),
            _ => Err(vm.make_error("badarg")),
        },
        ("check_process_code", 3) if args[2].to_vec().is_none_or(|o| !o.iter().all(|o| matches!(o, Term::Tuple(v) if v.len() == 2))) => Err(vm.make_error("badarg")),
        ("check_process_code", 2 | 3) => match (&args[0], &args[1]) {
            (Term::Pid(p), Term::Atom(m)) if !dist::is_external(*p) => {
                let runs = match (vm.pid_to_idx.get(p), vm.old_code.get(m)) { (Some(&i), Some(&id)) => vm.runs(i, id), _ => false };
                let tag = args.get(2).and_then(Term::to_vec).unwrap_or_default().into_iter().find_map(|o| match o {
                    Term::Tuple(t) if matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "async") => Some(t[1].clone()),
                    _ => None,
                });
                let runs = b_atom(vm, runs);
                let Some(tag) = tag else { return Some(Ok(runs)) };
                let (me, name) = (Term::Pid(vm.procs[proc_idx].pid), Term::Atom(vm.intern("check_process_code")));
                let _ = vm.send_msg(&me, Term::tuple(vec![name, tag, runs]));
                Ok(Term::Atom(vm.intern("async")))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("check_old_code", 1) => match &args[0] {
            Term::Atom(m) => { let old = vm.old_code.contains_key(m); Ok(b_atom(vm, old)) }
            _ => Err(vm.make_error("badarg")),
        },
        ("purge_module", 1) => match &args[0] {
            Term::Atom(m) if vm.old_code.contains_key(m) => { vm.purge(*m, proc_idx, true); Ok(b_atom(vm, true)) }
            _ => Err(vm.make_error("badarg")),
        },
        ("loaded", 0) => {
            let mut all: Vec<AtomId> = vm.mod_by_name.keys().copied().collect();
            for m in ERTS_MODULES { let a = vm.intern(m.0); if !all.contains(&a) { all.push(a); } }
            Ok(Term::list(all.into_iter().map(Term::Atom).collect()))
        }
        ("module_loaded", 1) => match &args[0] {
            Term::Atom(m) => Ok(b_atom(vm, vm.mod_by_name.contains_key(m) || ERTS_MODULES.iter().any(|e| e.0 == vm.atoms.get(*m)))),
            _ => Err(vm.make_error("badarg")),
        },
        ("system_flag", 2) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "system_logger" => {
                let old = vm.system_logger.replace(args[1].clone());
                Ok(old.unwrap_or_else(|| Term::Atom(vm.intern("logger"))))
            }
            Term::Atom(a) if vm.atoms.get(*a) == "sequential_tracer" => Ok(b_atom(vm, false)),
            Term::Atom(a) if vm.atoms.get(*a) == "reset_seq_trace" && is_true(&vm.atoms, &args[1]) == Some(true) => Ok(b_atom(vm, true)),
            Term::Atom(_) => Ok(Term::Atom(vm.intern("undefined"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("group_leader", 0) => Ok(Term::Pid(vm.procs[proc_idx].group_leader)),
        ("group_leader", 2) => match (&args[0], &args[1]) {
            (Term::Pid(leader), Term::Pid(pid)) if dist::is_external(*pid) => { vm.group_leader_remote(*leader, *pid); Ok(b_atom(vm, true)) }
            (Term::Pid(leader), Term::Pid(pid)) => match vm.pid_to_idx.get(pid) {
                Some(&i) => { vm.procs[i].group_leader = *leader; Ok(b_atom(vm, true)) }
                None => Err(vm.make_error("badarg")),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("date", 0) => match local_datetime(now_secs()) {
            Term::Tuple(v) if v.len() == 2 => Ok(v[0].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("time", 0) => match local_datetime(now_secs()) {
            Term::Tuple(v) if v.len() == 2 => Ok(v[1].clone()),
            _ => Err(vm.make_error("badarg")),
        },
        ("dt_spread_tag", 1) => Ok(b_atom(vm, true)),
        ("dt_restore_tag", 1) => match &args[0] {
            Term::Atom(a) if vm.atoms.get(*a) == "true" => Ok(b_atom(vm, true)),
            _ => Err(vm.make_error("badarg")),
        },
        ("dt_get_tag", 0) | ("dt_put_tag", 1) => Ok(Term::Atom(vm.intern("undefined"))),
        ("display", 1) => {
            let s = format_term(&args[0], &vm.atoms);
            println!("{}", s);
            Ok(b_atom(vm, true))
        }
        ("display_nl", 0) => {
            println!();
            Ok(b_atom(vm, true))
        }
        ("load_nif", 2) => {
            // The Rust versions were linked when the module was loaded.
            let Ok(path) = term_to_utf8_string(&args[0]) else { return Some(Err(vm.make_error("badarg"))) };
            let name = Path::new(&path).file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name == "crypto" && !crypto_nif::available() {
                let text = Term::string("Failed to load NIF library: libcrypto.so.3 (OpenSSL 3) not found");
                let reason = Term::tuple(vec![Term::Atom(vm.intern("load_failed")), text]);
                return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), reason])));
            }
            if name == "zstd" && !zstd_nif::available() {
                let text = Term::string("Failed to load NIF library: libzstd.so.1 not found");
                let reason = Term::tuple(vec![Term::Atom(vm.intern("load_failed")), text]);
                return Some(Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), reason])));
            }
            if matches!(name, "erl_tracer" | "prim_socket" | "net") || NIF_LIBS.iter().any(|l| name == l.0) {
                return Some(Ok(Term::Atom(vm.intern("ok"))));
            }
            let text = Term::string(&format!("Failed to load NIF library {path}: the Kylix VM has no C interface"));
            let reason = Term::tuple(vec![Term::Atom(vm.intern("load_failed")), text]);
            Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), reason]))
        }
        ("display_string", 1) => {
            let mut buf = Vec::new();
            if collect_iolist(&args[0], &mut buf).is_ok() {
                print!("{}", String::from_utf8_lossy(&buf));
                Ok(b_atom(vm, true))
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("display_string", 2) => {
            let dev = match &args[0] {
                Term::Atom(a) if matches!(vm.atoms.get(*a), "stdout" | "stderr") => vm.atoms.get(*a),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let mut buf = Vec::new();
            if collect_iolist(&args[1], &mut buf).is_ok() {
                if dev == "stderr" {
                    eprint!("{}", String::from_utf8_lossy(&buf));
                } else {
                    print!("{}", String::from_utf8_lossy(&buf));
                }
                Ok(b_atom(vm, true))
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("system_info", 1) => match &args[0] {
            Term::Atom(k) => match vm.atoms.get(*k) {
                "otp_release" => Ok(Term::string("29")),
                "sequential_tracer" => { let no = b_atom(vm, false); Ok(Term::tuple(vec![args[0].clone(), no])) }
                "os_type" => Ok(Term::tuple(vec![Term::Atom(vm.intern(if cfg!(windows) { "win32" } else { "unix" })), Term::Atom(vm.intern(match std::env::consts::OS { "macos" => "darwin", "windows" => "nt", os => os }))])),
                "os_version" => {
                    let version = fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
                    let parts: Vec<_> = version.split(|c: char| !c.is_ascii_digit()).take(3).filter_map(|n| n.parse().ok().map(Term::Int)).collect();
                    Ok(if parts.len() == 3 { Term::tuple(parts) } else { Term::string(version.trim()) })
                }
                "version" => Ok(Term::string("17.1.4")),
                "machine" => Ok(Term::string("BEAM")),
                "alloc_util_allocators" | "allocated_areas" | "dist_ctrl" | "heap_sizes" | "multi_scheduling_blockers" | "normal_multi_scheduling_blockers"
                    | "os_monotonic_time_source" | "os_system_time_source" => Ok(Term::Nil),
                "system_version" => Ok(Term::string("Erlang/OTP 29 [erts-17.1.4] [64-bit] [smp:4:4] [kylix]\n")),
                "schedulers" | "schedulers_online" => Ok(Term::int(SCHEDULERS as i128)),
                // The machine, and for "available" the affinity. The CPU quota of a container does not count, as in the official one.
                "logical_processors" | "logical_processors_available" | "logical_processors_online" => {
                    let list = if vm.atoms.get(*k).ends_with("available") {
                        fs::read_to_string("/proc/self/status").ok().and_then(|s| s.lines().find_map(|l| l.strip_prefix("Cpus_allowed_list:").map(str::to_string)))
                    } else {
                        fs::read_to_string("/sys/devices/system/cpu/online").ok()
                    };
                    // "0-3,8,10-11"
                    let count = |l: String| l.trim().split(',').filter_map(|r| {
                        let (a, b) = r.split_once('-').unwrap_or((r, r));
                        Some(b.parse::<i128>().ok()? - a.parse::<i128>().ok()? + 1)
                    }).sum();
                    Ok(Term::int(list.map_or(SCHEDULERS as i128, count).max(1)))
                }
                "process_count" => Ok(Term::int(vm.procs.iter().filter(|p| !matches!(p.state, ProcState::Exited(_))).count() as i128)),
                "process_limit" => Ok(Term::Int(1048576)),
                "port_count" => Ok(Term::int(vm.sockets.len() as i128)),
                "port_limit" => Ok(Term::Int(65536)),
                "endian" => Ok(Term::Atom(vm.atoms.intern("little"))),
                "wordsize" => Ok(Term::Int(8)),
                "system_architecture" => Ok(Term::string("x86_64-pc-linux-gnu")),
                "smp_support" | "threads" | "break_ignored" | "kernel_poll" | "eager_check_io" | "time_correction" => Ok(b_atom(vm, true)),
                "debug_compiled" | "lock_checking" | "lock_counting" | "check_io_debug" | "async_dist" | "dynamic_trace_probes" | "port_parallelism" => Ok(b_atom(vm, false)),
                "dirty_cpu_schedulers" | "dirty_cpu_schedulers_online" => Ok(Term::int(SCHEDULERS as i128)),
                "dirty_io_schedulers" => Ok(Term::Int(10)),
                "thread_pool_size" | "scheduler_id" => Ok(Term::Int(1)),
                "multi_scheduling" => Ok(Term::Atom(vm.intern("enabled"))),
                "scheduler_bind_type" => Ok(Term::Atom(vm.intern("unbound"))),
                "build_type" | "emu_type" => Ok(Term::Atom(vm.intern("opt"))),
                "emu_flavor" => Ok(Term::Atom(vm.intern("emu"))),
                "outstanding_system_requests_limit" => Ok(Term::Int(32)),
                "compat_rel" => Ok(Term::Int(29)),
                // Programs look here for the limit of open files.
                "check_io" => {
                    extern "C" { fn sysconf(name: i32) -> i64; }
                    let name = vm.intern("max_fds");
                    let limit = Term::Int(unsafe { sysconf(4) });
                    Ok(Term::list(vec![Term::list(vec![Term::tuple(vec![Term::Atom(name), limit])])]))
                }
                "atom_count" => Ok(Term::int(vm.atoms.by_id.len() as i128)),
                "ets_count" => Ok(Term::int(vm.ets_tables.len() as i128)),
                "dist_buf_busy_limit" => Ok(Term::Int(1048576)),
                "delayed_node_table_gc" => Ok(Term::Int(60)),
                "trace_control_word" => Ok(Term::Int(0)),
                "end_time" => Ok(Term::Int(8646911283000000000)),
                "message_queue_data" => Ok(Term::Atom(vm.intern("on_heap"))),
                "heap_type" => Ok(Term::Atom(vm.intern("private"))),
                "dynamic_trace" => Ok(Term::Atom(vm.intern("none"))),
                "time_offset" => Ok(Term::Atom(vm.intern("volatile"))),
                "time_warp_mode" => Ok(Term::Atom(vm.intern("multi_time_warp"))),
                "tolerant_timeofday" => Ok(Term::Atom(vm.intern("disabled"))),
                "update_cpu_info" => Ok(Term::Atom(vm.intern("unchanged"))),
                "info" | "loaded" | "procs" | "dist" => Ok(Term::Bin(BinVal::from_bytes(vec![]))),
                "scheduler_bindings" => { let unbound = Term::Atom(vm.intern("unbound")); Ok(Term::tuple(vec![unbound; SCHEDULERS])) }
                "system_logger" => { let logger = vm.intern("logger"); Ok(vm.registered.get(&logger).map_or(Term::Atom(logger), |p| Term::Pid(*p))) }
                "max_heap_size" => {
                    let (yes, no) = (b_atom(vm, true), b_atom(vm, false));
                    let mut m = TermMap::new();
                    for (name, value) in [("size", Term::Int(0)), ("kill", yes.clone()), ("error_logger", yes), ("include_shared_binaries", no)] {
                        m.insert(OrdTerm(Term::Atom(vm.intern(name))), value);
                    }
                    Ok(Term::Map(Rc::new(m)))
                }
                // What the garbage collector of the official one goes by: here there is none.
                k @ ("fullsweep_after" | "min_heap_size" | "min_bin_vheap_size" | "garbage_collection") => {
                    let values = [("max_heap_size", 0), ("min_bin_vheap_size", 46422), ("min_heap_size", 233), ("fullsweep_after", 65535)];
                    let k = k.to_string();
                    let mut all: Vec<Term> = values.iter().filter(|v| k == "garbage_collection" || k == v.0)
                        .map(|(name, n)| Term::tuple(vec![Term::Atom(vm.intern(name)), Term::Int(*n)])).collect();
                    Ok(if k == "garbage_collection" { Term::list(all) } else { all.remove(0) })
                }
                "start_time" => Ok(Term::Int(0)),
                "creation" => Ok(Term::int(vm.atoms.nodes.creation as i128)),
                "atom_limit" => Ok(Term::Int(1048576)),
                "ets_limit" => Ok(Term::Int(8192)),
                "driver_version" => Ok(Term::string("3.3")),
                "nif_version" => Ok(Term::string("2.18")),
                "allocator" | "modified_timing_level" | "c_compiler_used" | "cpu_topology" | "cpu_quota" => Ok(Term::Atom(vm.intern("undefined"))),
                _ => Err(vm.make_error("badarg")),
            },
            Term::Tuple(v) if matches!(&v[..], [Term::Atom(a), Term::Atom(b)] if vm.atoms.get(*a) == "wordsize" && matches!(vm.atoms.get(*b), "internal" | "external")) => Ok(Term::Int(8)),
            // Rust's allocator keeps no statistics.
            Term::Tuple(v) if matches!(&v[..], [Term::Atom(a), Term::Nil] if vm.atoms.get(*a) == "allocator_sizes") => Ok(Term::Nil),
            _ => Err(vm.make_error("badarg")),
        },
        ("timestamp", 0) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let secs = d.as_secs() as i128;
            let mega = secs / 1_000_000;
            let rem_s = secs % 1_000_000;
            let micro = d.subsec_micros() as i128;
            Ok(Term::tuple(vec![Term::int(mega), Term::int(rem_s), Term::int(micro)]))
        }
        ("system_time", 0) => {
            let ns = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            Ok(Term::int(ns))
        }
        ("system_time", 1) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => d.as_secs() as i128,
                    "millisecond" | "milli_seconds" => d.as_millis() as i128,
                    "microsecond" | "micro_seconds" => d.as_micros() as i128,
                    _ => d.as_nanos() as i128,
                },
                Term::Int(n) if *n > 0 => (d.as_nanos() as i128 * (*n as i128)) / 1_000_000_000,
                _ => d.as_nanos() as i128,
            };
            Ok(Term::int(v))
        }
        ("time_offset", 0) => {
            let sys = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            let mono = vm.start_time.elapsed().as_nanos() as i128;
            Ok(Term::int(sys - mono))
        }
        ("time_offset", 1) => {
            let sys = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as i128;
            let mono = vm.start_time.elapsed().as_nanos() as i128;
            let diff = sys - mono;
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => diff / 1_000_000_000,
                    "millisecond" | "milli_seconds" => diff / 1_000_000,
                    "microsecond" | "micro_seconds" => diff / 1_000,
                    "nanosecond" | "nano_seconds" | "native" | "perf_counter" => diff,
                    _ => return Some(Err(vm.make_error("badarg"))),
                },
                Term::Int(n) if *n > 0 => (diff * (*n as i128)) / 1_000_000_000,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::int(v))
        }
        ("monotonic_time", 0) => {
            Ok(Term::int(vm.start_time.elapsed().as_nanos() as i128))
        }
        ("monotonic_time", 1) => {
            let d = vm.start_time.elapsed();
            let v = match &args[0] {
                Term::Atom(u) => match vm.atoms.get(*u) {
                    "second" | "seconds" => d.as_secs() as i128,
                    "millisecond" | "milli_seconds" => d.as_millis() as i128,
                    "microsecond" | "micro_seconds" => d.as_micros() as i128,
                    _ => d.as_nanos() as i128,
                },
                Term::Int(n) if *n > 0 => (d.as_nanos() as i128 * (*n as i128)) / 1_000_000_000,
                _ => d.as_nanos() as i128,
            };
            Ok(Term::int(v))
        }
        ("localtime_to_universaltime", 1 | 2) | ("universaltime_to_localtime", 1) => {
            let dst = match args.get(1).map(|t| if let Term::Atom(a) = t { vm.atoms.get(*a) } else { "" }) {
                Some("true") => 1,
                Some("false") => 0,
                None | Some("undefined") => -1,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let secs = datetime_to_gregorian_secs(&args[0]).map(|g| (g - 62167219200) as i64);
            // A date that does not exist comes back as another.
            match secs.filter(|s| term_eq_exact(&epoch_secs_to_datetime(*s), &args[0])) {
                Some(s) if f == "universaltime_to_localtime" => Ok(local_datetime(s)),
                Some(s) => Ok(epoch_secs_to_datetime(local_to_epoch(s, dst))),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("localtime", 0) => Ok(local_datetime(now_secs())),
        ("universaltime", 0) => Ok(epoch_secs_to_datetime(now_secs())),
        ("posixtime_to_universaltime", 1) => match &args[0] {
            Term::Int(s) => Ok(epoch_secs_to_datetime(*s as i64)),
            _ => Err(vm.make_error("badarg")),
        },
        ("universaltime_to_posixtime", 1) => match datetime_to_gregorian_secs(&args[0]) {
            Some(g) => Ok(Term::int(g - 62167219200)),
            None => Err(vm.make_error("badarg")),
        },
        ("statistics", 1) => {
            let kind = if let Term::Atom(a) = args[0] { vm.atoms.get(a) } else { "" };
            let ms = |us: i128| us / 1000;
            // Time or count so far, and since the previous call.
            let total = match kind {
                "wall_clock" => ms(vm.start_time.elapsed().as_micros() as i128),
                "runtime" => ms(cpu_time()),
                "reductions" | "exact_reductions" => vm.reductions as i128 + vm.done as i128,
                "context_switches" => return Some(Ok(Term::tuple(vec![Term::int(cpu_time()), Term::Int(0)]))),
                "garbage_collection" => return Some(Ok(Term::tuple(vec![Term::Int(0), Term::Int(0), Term::Int(0)]))),
                "run_queue" | "total_run_queue_lengths" | "total_active_tasks" => return Some(Ok(Term::int(vm.run_queue.len() as i128))),
                "io" => {
                    let (input, output) = vm.traffic();
                    let mut item = |name: &str, n: u64| Term::tuple(vec![Term::Atom(vm.intern(name)), Term::int(n as i128)]);
                    return Some(Ok(Term::tuple(vec![item("input", input), item("output", output)])));
                }
                "run_queue_lengths" | "active_tasks" => return Some(Ok(Term::list(vec![Term::int(vm.run_queue.len() as i128)]))),
                "scheduler_wall_time" | "scheduler_wall_time_all" | "microstate_accounting" => return Some(Ok(Term::Atom(vm.intern("undefined")))),
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            let since = total - vm.statistics.insert(kind, total).unwrap_or(0);
            Ok(Term::tuple(vec![Term::int(total), Term::int(since)]))
        }
        ("garbage_collect", 0) | ("garbage_collect", 2) => Ok(b_atom(vm, true)),
        ("phash", 2) | ("phash2", 1 | 2) => {
            let range = match args.get(1) {
                None => 1 << 27,
                Some(Term::Int(n)) if (1..=1 << 32).contains(n) => *n,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            Ok(Term::int(if f == "phash" { 1 + phash(&vm.atoms, &args[0]) as i128 % (range as i128) } else { phash2(&vm.atoms, &args[0]) as i128 % (range as i128) }))
        }
        ("get_keys", 0) => {
            let ks: Vec<Term> = vm.procs[proc_idx].dict.iter().map(|(k, _)| k.0.clone()).collect();
            Ok(Term::list(ks))
        }
        ("get_keys", 1) => {
            let ks: Vec<Term> = vm.procs[proc_idx].dict.iter()
                .filter(|(_, v)| term_eq_exact(v, &args[0]))
                .map(|(k, _)| k.0.clone()).collect();
            Ok(Term::list(ks))
        }
        ("append_element", 2) => match &args[0] {
            Term::Tuple(v) => {
                let mut nv = v.to_vec();
                nv.push(args[1].clone());
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("delete_element", 2) => match (&args[0], &args[1]) {
            (Term::Int(i), Term::Tuple(v)) if *i >= 1 && (*i as usize) <= v.len() => {
                let mut nv = v.to_vec();
                nv.remove(*i as usize - 1);
                Ok(Term::tuple(nv))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("fun_info_mfa", 1) => match &args[0] {
            Term::Fun(fv) => {
                let (m, f_atom, ar) = match &**fv {
                    FunVal::Export { module, func, arity } => (*module, *func, *arity),
                    FunVal::Local { module, entry_label, arity, .. } => (
                        *module,
                        vm.intern(&format!("-fun/{}-", entry_label)),
                        *arity,
                    ),
                    FunVal::Unknown { module, index, arity, .. } => (*module, vm.intern(&format!("-fun/{index}-")), *arity),
                };
                Ok(Term::tuple(vec![Term::Atom(m), Term::Atom(f_atom), Term::int(ar as i128)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("ports", 0) => {
            let mut ids: Vec<u64> = vm.sockets.keys().copied().collect();
            ids.sort_unstable();
            ids.dedup();
            Ok(Term::list(ids.into_iter().map(Term::Port).collect()))
        }
        ("fun_info", 1 | 2) => {
            let Term::Fun(fun) = &args[0] else { return Some(Err(vm.make_error("badarg"))) };
            let items = fun_items(vm, proc_idx, fun);
            let pair = |vm: &mut Vm, k: &str, v: Term| Term::tuple(vec![Term::Atom(vm.intern(k)), v]);
            match args.get(1) {
                None => Ok(Term::list(items.into_iter().map(|(k, v)| pair(vm, k, v)).collect())),
                Some(Term::Atom(k)) => {
                    let k = vm.atoms.get(*k);
                    let local = matches!(k, "pid" | "new_index" | "new_uniq" | "index" | "uniq" | "refc");
                    match items.into_iter().find(|i| i.0 == k) {
                        Some((_, v)) => Ok(pair(vm, k, v)),
                        None if local => { let v = Term::Atom(vm.intern("undefined")); Ok(pair(vm, k, v)) }
                        None => Err(vm.make_error("badarg")),
                    }
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("port_control", 3) | ("port_command", 2 | 3) => {
            let Term::Port(id) = args[0] else {return Some(Err(vm.make_error("badarg")))};
            let mut bytes = Vec::new();
            if collect_iolist(&args[if f=="port_control" {2} else {1}], &mut bytes).is_err() {
                return Some(Err(vm.make_error("badarg")));
            }
            let pid = vm.procs[proc_idx].pid;
            if f == "port_command" {
                let nosuspend = args.get(2).and_then(Term::to_vec).unwrap_or_default().iter()
                    .any(|o| matches!(o, Term::Atom(a) if vm.atoms.get(*a) == "nosuspend"));
                match vm.inet_send(pid, id, &bytes, nosuspend) {
                    Ok(sent) => Ok(b_atom(vm, sent.is_some())),
                    Err(e) => Err(e),
                }
            } else if let Term::Int(cmd) = args[1] {
                vm.inet_control(pid, id, cmd as i128, &bytes)
            } else {
                Err(vm.make_error("badarg"))
            }
        }
        ("open_port", 2) => {
            let pid = vm.procs[proc_idx].pid;
            match args[1].to_vec() {
                Some(opts) => vm.open_port(pid, &args[0], &opts),
                None => Err(vm.make_error("badarg")),
            }
        }
        ("port_connect", 2) => match (&args[0], &args[1]) {
            (Term::Port(port), Term::Pid(pid)) => {
                let alive = vm.pid_to_idx.get(pid)
                    .map(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)))
                    .unwrap_or(false);
                if alive && vm.connect_port(*port, *pid) { Ok(b_atom(vm, true)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("port_close", 1) => match &args[0] {
            Term::Port(id) => {
                let normal = Term::Atom(vm.intern("normal"));
                if vm.close_port(*id, normal) { Ok(b_atom(vm, true)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("trace", 3) | ("trace_pattern", 3) => Ok(Term::Int(0)),
        ("trace_info", 2) => {
            // Nothing is traced.
            let value = if matches!(args[0], Term::Tuple(_)) { b_atom(vm, false) } else { Term::Nil };
            Ok(Term::tuple(vec![args[1].clone(), value]))
        }
        ("decode_packet", 3) => crate::packet_parser::decode_packet(vm, &args[0], &args[1], &args[2]),
        _ => return bif_erlang_rest(vm, proc_idx, f, args),
    })
}

fn arith_bin(vm: &mut Vm, a: &Term, b: &Term, op: char) -> Result<Term, Exc> {
    if matches!(a, Term::Float(_)) || matches!(b, Term::Float(_)) {
        match (a.as_f64(), b.as_f64()) {
            (Some(x), Some(y)) => {
                let r = match op { '+' => x + y, '-' => x - y, '*' => x * y, _ => 0.0 };
                if r.is_finite() { Ok(Term::Float(r)) } else { Err(vm.make_error("badarith")) }
            }
            _ => Err(vm.make_error("badarith")),
        }
    } else if let (Term::Int(x), Term::Int(y)) = (a, b) {
        let opt = match op {
            '+' => x.checked_add(*y),
            '-' => x.checked_sub(*y),
            '*' => x.checked_mul(*y),
            _ => None,
        };
        // The result of two 64-bit integers fits in 128 bits.
        Ok(opt.map(Term::Int).unwrap_or_else(|| {
            let (x, y) = (*x as i128, *y as i128);
            Term::int(match op { '+' => x + y, '-' => x - y, _ => x * y })
        }))
    } else if let (Some(bx), Some(by)) = (a.as_bigint(), b.as_bigint()) {
        let r = match op {
            '+' => bx.add(&by),
            '-' => bx.sub(&by),
            _ if bx.bit_len() + by.bit_len() > BigInt::MOST + 1 => return Err(vm.make_error("system_limit")),
            _ => bx.mul(&by),
        };
        big(vm, r)
    } else {
        Err(vm.make_error("badarith"))
    }
}

fn bitwise_bin(vm: &mut Vm, a: &Term, b: &Term, op: char) -> Result<Term, Exc> {
    if let (Term::Int(x), Term::Int(y)) = (a, b) {
        Ok(Term::Int(match op { '&' => x & y, '|' => x | y, _ => x ^ y }))
    } else if let (Some(x), Some(y)) = (a.as_i128(), b.as_i128()) {
        Ok(Term::int(match op { '&' => x & y, '|' => x | y, _ => x ^ y }))
    } else if let (Some(bx), Some(by)) = (a.as_bigint(), b.as_bigint()) {
        Ok(Term::from_bigint(match op { '&' => bx.bits(&by, |x, y| x & y), '|' => bx.bits(&by, |x, y| x | y), _ => bx.bits(&by, |x, y| x ^ y) }))
    } else {
        Err(vm.make_error("badarith"))
    }
}

/// Read options such as `{abs, true}`. False if there is any other.
fn options(vm: &Vm, list: &Term, known: &mut [(&str, &mut bool)]) -> bool {
    list.to_vec().is_some_and(|l| l.iter().all(|o| {
        let Term::Tuple(o) = o else { return false };
        let [Term::Atom(name), value] = &o[..] else { return false };
        match (known.iter_mut().find(|k| k.0 == vm.atoms.get(*name)), is_true(&vm.atoms, value)) { (Some(k), Some(b)) => { *k.1 = b; true } _ => false }
    }))
}

/// The atom with a name, that is new only if `create`.
fn to_atom(vm: &mut Vm, name: Option<String>, create: bool) -> Result<Term, Exc> {
    match name {
        Some(name) if name.len() <= 255 || name.chars().count() <= 255 =>
            if create { Ok(vm.intern(&name)) } else { vm.atoms.lookup(&name).ok_or_else(|| vm.make_error("badarg")) }.map(Term::Atom),
        Some(_) if create => Err(vm.make_error("system_limit")),
        _ => Err(vm.make_error("badarg")),
    }
}

/// The integer of a float with no fraction.
fn float_to_int(x: f64) -> Term {
    if x.abs() < (1u64 << 63) as f64 { return Term::Int(x as i64); }
    let mantissa = (x.to_bits() & ((1 << 52) - 1) | 1 << 52) as i128;
    Term::from_bigint(BigInt::from_i128(if x < 0.0 { -mantissa } else { mantissa }).shl((x.to_bits() >> 52 & 0x7ff) as usize - 1075))
}

fn bitshift(vm: &mut Vm, a: &Term, b: &Term, left: bool) -> Result<Term, Exc> {
    if !a.is_integer() || !b.is_integer() { return Err(vm.make_error("badarith")); }
    // More than any number may have is as much as the most.
    let shift = match b { Term::Int(n) => *n, Term::BigInt(n) if n.neg => -i64::MAX, _ => i64::MAX };
    let s = if left { shift } else { shift.saturating_neg() };
    if let Term::Int(n) = a {
        if s <= 0 || *n == 0 { return Ok(Term::Int(n >> s.unsigned_abs().min(63))); }
        if s < 64 { return Ok(Term::int((*n as i128) << s)); }
    }
    let n = a.as_bigint().unwrap();
    if s >= 0 {
        if s as u64 > BigInt::MOST as u64 { return Err(vm.make_error("system_limit")); }
        return big(vm, n.shl(s as usize));
    }
    let s = s.unsigned_abs() as usize;
    let q = n.shr_trunc(s);
    // Of a negative one, to the lower side.
    let lost = n.neg && (0..s.min(n.bit_len())).any(|i| n.get_bit(i));
    Ok(Term::from_bigint(if lost { q.sub(&BigInt::from_i128(1)) } else { q }))
}

/// The result of an operation, if it is not too large.
fn big(vm: &mut Vm, n: BigInt) -> Result<Term, Exc> {
    if n.bit_len() > BigInt::MOST { Err(vm.make_error("system_limit")) } else { Ok(Term::from_bigint(n)) }
}

fn binary_part_impl(vm: &mut Vm, b: &BinVal, pos_t: &Term, len_t: &Term) -> Result<Term, Exc> {
    if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
    let byte_len = (b.bit_len() / 8) as i128;
    let (pos, len) = match (pos_t, len_t) {
        (Term::Int(p), Term::Int(l)) => (*p as i128, *l as i128),
        _ => return Err(vm.make_error("badarg")),
    };
    let (start, size) = if len < 0 { (pos + len, -len) } else { (pos, len) };
    if start < 0 || start + size > byte_len {
        return Err(vm.make_error("badarg"));
    }
    Ok(Term::Bin(b.part((start as usize) * 8, (size as usize) * 8)))
}

fn iolist_binary(vm: &mut Vm, args: &[Term]) -> Result<Term, Exc> {
    let mut buf = Vec::with_capacity(iolist_len(&args[0]).ok_or_else(|| vm.make_error("badarg"))?);
    match collect_iolist(&args[0], &mut buf) {
        Ok(()) => Ok(Term::Bin(BinVal::from_bytes(buf))),
        Err(()) => Err(vm.make_error("badarg")),
    }
}

/// The same in binaries: the big ones as they are, and the others together.
fn iovec(t: &Term, buf: &mut Vec<u8>, out: &mut list::Pile) -> Result<(), ()> {
    if fiber::deep() { return fiber::there(|| iovec(t, buf, out)); }
    match t {
        Term::Bin(b) if b.bit_len() % 8 == 0 && b.bit_len() >= 8 << 12 => {
            if !buf.is_empty() { out.push(Term::Bin(BinVal::from_bytes(std::mem::take(buf)))); }
            out.push(t.clone());
            Ok(())
        }
        Term::Cons(_) => {
            let mut l = t.cells();
            for x in &mut l { iovec(&x, buf, out)?; }
            if matches!(l.rest(), Term::Int(_)) { return Err(()); }
            iovec(l.rest(), buf, out)
        }
        t => collect_iolist(t, buf),
    }
}

pub fn collect_iolist(t: &Term, out: &mut Vec<u8>) -> Result<(), ()> {
    if fiber::deep() { return fiber::there(|| collect_iolist(t, out)); }
    match t {
        Term::Nil => Ok(()),
        Term::Bin(b) => {
            if b.bit_len() % 8 != 0 { return Err(()); }
            let bytes = b.aligned();
            for part in bytes.chunks(256 << 10) { out.extend_from_slice(part); fiber::work(part.len() / 4); }
            Ok(())
        }
        Term::Int(n) if *n >= 0 && *n <= 255 => {
            out.push(*n as u8);
            Ok(())
        }
        Term::Cons(_) => {
            let mut l = t.cells();
            let mut n = 0;
            for x in &mut l { fiber::each(n, 5); n += 1; collect_iolist(&x, out)?; }
            fiber::work((n & 63) * 5);
            // The last tail can only be a binary.
            if matches!(l.rest(), Term::Int(_)) { return Err(()); }
            collect_iolist(l.rest(), out)
        }
        _ => Err(()),
    }
}

fn collect_bitlist(t: &Term) -> Result<BinVal, ()> {
    fn walk(t: &Term, to: &mut crate::BitWriter) -> Result<(), ()> {
        match t {
            Term::Nil => {}
            Term::Int(n) if *n >= 0 && *n <= 255 => to.push_bits(*n as u64, 8),
            Term::Bin(b) => to.push_bin(b, b.bit_len()),
            Term::Cons(_) => { let mut l = t.cells(); for x in &mut l { walk(&x, to)?; } walk(l.rest(), to)?; }
            _ => return Err(()),
        }
        Ok(())
    }
    let mut to = crate::BitWriter { bytes: vec![], bit_len: 0 };
    walk(t, &mut to)?;
    Ok(BinVal::new(to.bytes, to.bit_len))
}

// ============================================================================
// 3. Stdlib Runtime BIFs (lists, maps, sets, binary, unicode, string, file...)
// ============================================================================

fn bif_lists(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("reverse", 2) => match args[0].to_vec() {
            Some(v) => {
                let mut acc = args[1].clone();
                for item in v { acc = Term::cons(item, acc); }
                Ok(acc)
            }
            None => Err(vm.make_error("badarg")),
        },
        ("member", 2) => match args[1].to_vec() {
            Some(v) => Ok(b_atom(vm, v.iter().any(|x| term_eq_exact(x, &args[0])))),
            None => Err(vm.make_error("badarg")),
        },
        ("keymember" | "keyfind" | "keysearch", 3) => match (found(args), f) {
            (Some(x), "keymember") => Ok(b_atom(vm, x.is_some())),
            (Some(Some(x)), "keysearch") => Ok(Term::tuple(vec![Term::Atom(vm.intern("value")), x])),
            (Some(x), _) => Ok(x.unwrap_or(Term::Atom(atom::FALSE))),
            (None, _) => Err(vm.make_error("badarg")),
        },
        _ => return None,
    })
}

// OTP maps:next/1 requests a chain of triples followed by 'none' or a
// continuation [Path | Map]. Bound the chain size for large maps.
fn map_next(vm: &mut Vm, path: &Term, map: &Term, mode: &Term) -> Result<Term, Exc> {
    let Term::Map(entries) = map else { return Err(vm.make_error("badarg")); };
    if matches!(mode, Term::Nil | Term::Cons(_)) {
        let Term::Int(i) = path else { return Err(vm.make_error("badarg")); };
        if *i < 0 || *i > entries.len() as i64 { return Err(vm.make_error("badarg")); }
        let pairs: Vec<Term> = entries.iter_from(*i as usize).map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect();
        return Ok(Term::list_with(pairs, mode.clone()));
    }
    if !matches!(mode, Term::Atom(a) if vm.atoms.get(*a) == "iterator") {
        return Err(vm.make_error("badarg"));
    }
    let mut items = Vec::new();
    let mut tail = Term::Atom(vm.intern("none"));
    const BATCH: usize = 32;
    if let Term::Int(i) = path {
        if *i < 0 || *i > entries.len() as i64 { return Err(vm.make_error("badarg")); }
        for (k,v) in entries.iter_from(*i as usize).take(BATCH) {
            items.push((k.0.clone(),v.clone()));
        }
        let next = *i as usize + items.len();
        if next < entries.len() { tail = Term::cons(Term::int(next as i128),map.clone()); }
    } else {
        let mut keys = path.cells();
        for key in keys.by_ref().take(BATCH) {
            let Some(v) = entries.get(OrdTerm::of(&key)) else { return Err(vm.make_error("badarg")); };
            items.push(((*key).clone(), v.clone()));
        }
        if !keys.rest().is_list() { return Err(vm.make_error("badarg")); }
        if !keys.at_end() { tail = Term::cons(keys.rest().clone(), map.clone()); }
    }
    for (k,v) in items.into_iter().rev() { tail = Term::tuple(vec![k,v,tail]); }
    Ok(tail)
}

fn bif_maps(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("get", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(v.clone()),
                None => Err(vm.make_error_tuple("badkey", args[0].clone())),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("find", 2) => match &args[1] {
            Term::Map(m) => match m.get(&OrdTerm(args[0].clone())) {
                Some(v) => Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), v.clone()])),
                None => Ok(Term::Atom(vm.intern("error"))),
            },
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("from_keys", 2) => match args[0].to_vec() {
            Some(keys) => Ok(Term::Map(Rc::new(keys.into_iter()
                .map(|k| (OrdTerm(k),args[1].clone())).collect()))),
            None => Err(vm.make_error("badarg")),
        },
        ("update", 3) if matches!(&args[2], Term::Map(m) if !m.contains_key(&OrdTerm(args[0].clone()))) =>
            Err(vm.make_error_tuple("badkey", args[0].clone())),
        ("put" | "update", 3) => match &args[2] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.insert(OrdTerm(args[0].clone()), args[1].clone());
                Ok(Term::Map(Rc::new(nm)))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("remove", 2) => match &args[1] {
            Term::Map(m) => {
                let mut nm = (**m).clone();
                nm.remove(&OrdTerm(args[0].clone()));
                Ok(Term::Map(Rc::new(nm)))
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("is_key", 2) => match &args[1] {
            Term::Map(m) => Ok(b_atom(vm, m.contains_key(&OrdTerm(args[0].clone())))),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("keys", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.keys().map(|k| k.0.clone()).collect())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("values", 1) => match &args[0] {
            Term::Map(m) => Ok(Term::list(m.values().cloned().collect())),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("from_list", 1) => match args[0].to_vec() {
            Some(items) => {
                let mut m = TermMap::new();
                for it in items {
                    match it {
                        Term::Tuple(t) if t.len() == 2 => { m.insert(OrdTerm(t[0].clone()), t[1].clone()); }
                        _ => return Some(Err(vm.make_error("badarg"))),
                    }
                }
                Ok(Term::Map(Rc::new(m)))
            }
            None => Err(vm.make_error("badarg")),
        },
        ("merge", 2) => match (&args[0], &args[1]) {
            (Term::Map(a), Term::Map(b)) => {
                let mut nm = (**a).clone();
                for (k, v) in b.iter() { nm.insert(k.clone(), v.clone()); }
                Ok(Term::Map(Rc::new(nm)))
            }
            (Term::Map(_), bad) | (bad, _) => Err(vm.make_error_tuple("badmap", bad.clone())),
        },
        ("take", 2) => match &args[1] {
            Term::Map(m) => {
                if !m.contains_key(OrdTerm::of(&args[0])) { return Some(Ok(Term::Atom(vm.intern("error")))); }
                let mut nm = (**m).clone();
                match nm.remove(&OrdTerm(args[0].clone())) {
                    Some(v) => Ok(Term::tuple(vec![v, Term::Map(Rc::new(nm))])),
                    None => Ok(Term::Atom(vm.intern("error"))),
                }
            }
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        _ => return None,
    })
}

// Shared binary search primitives used by the OTP binary and string modules.
fn binary_search_bif(vm: &mut Vm, f: &str, args: &[Term]) -> Result<Term, Exc> {
    let compiled = |t: &Term, name: &str| match t {
        Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == name) => Some(t[1].clone()),
        _ => None,
    };
    let pattern = &args[if f == "compile_pattern" { 0 } else { 1 }];
    // The bytes that begin a pattern. Patterns of one byte each are only this, and compile to it.
    let mut first = [0u8; 32];
    let has = |first: &[u8; 32], b: u8| first[b as usize / 8] >> (b % 8) & 1 != 0;
    let mut items = vec![];
    if let Some(Term::Bin(set)) = compiled(pattern, "kylix_bytes") { first.copy_from_slice(set.as_slice()); } else {
        let raw = compiled(pattern, "kylix_pattern").unwrap_or_else(|| pattern.clone());
        items = match raw {
            Term::Bin(_) => vec![raw],
            _ => raw.to_vec().filter(|l| !l.is_empty()).ok_or_else(|| vm.make_error("badarg"))?,
        };
    }
    let mut patterns = Vec::with_capacity(items.len());
    for item in &items {
        match item {
            Term::Bin(b) if b.bit_len() > 0 && b.bit_len() % 8 == 0 => {
                let b = b.aligned();
                first[b[0] as usize / 8] |= 1 << (b[0] % 8);
                patterns.push(b);
            }
            _ => return Err(vm.make_error("badarg")),
        }
    }
    let single = patterns.iter().all(|p| p.len() == 1);
    if f == "compile_pattern" {
        let (name, value) = if single { ("kylix_bytes", Term::Bin(BinVal::copy(&first))) } else { ("kylix_pattern", Term::list(items.clone())) };
        return Ok(Term::tuple(vec![Term::Atom(vm.intern(name)), value]));
    }
    let whole = match &args[0] {
        Term::Bin(b) if b.bit_len() % 8 == 0 => b,
        _ => return Err(vm.make_error("badarg")),
    };
    if whole.bit_len() > MUCH && !fiber::inside() {
        let name = match f { "split" => "split", "matches" => "matches", _ => "match" };
        return fiber::long(vm, args, move |vm, args| binary_search_bif(vm, name, args));
    }
    let data = whole.aligned();
    let (mut start, mut end) = (0, data.len());
    let mut global = f == "matches";
    let (mut trim,mut trim_all) = (false,false);
    if let Some(options) = args.get(2) {
        for opt in options.to_vec().ok_or_else(|| vm.make_error("badarg"))? {
            match opt {
                Term::Atom(a) if f == "split" => match vm.atoms.get(a) {
                    "global" => global = true,
                    "trim" => trim = true,
                    "trim_all" => trim_all = true,
                    _ => return Err(vm.make_error("badarg")),
                },
                Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "scope") => {
                    if let Term::Tuple(range) = &t[1] {
                        if let [Term::Int(pos), Term::Int(len)] = &range[..] {
                            if let Some(last) = pos.checked_add(*len) {
                                let (a,b) = ((*pos).min(last),(*pos).max(last));
                                if a >= 0 && b <= data.len() as i64 {
                                    (start,end) = (a as usize,b as usize);
                                    continue;
                                }
                            }
                        }
                    }
                    return Err(vm.make_error("badarg"));
                }
                _ => return Err(vm.make_error("badarg")),
            }
        }
    }
    let mut out = list::Pile::default();
    let mut prev = 0;
    let bin = |from: usize, to: usize| Term::Bin(whole.part(from * 8, (to - from) * 8));
    while start < end {
        let part = &data[start..end.min(start + (64 << 10))];
        let next = match &patterns[..] {
            [pat] => part.iter().position(|b| *b == pat[0]),
            _ => part.iter().position(|b| has(&first, *b)),
        };
        fiber::work(20 + next.unwrap_or(part.len()) / 2);
        match next { Some(n) => start += n, None => { start += part.len(); continue; } }
        let size = if single { 1 } else { patterns.iter().filter(|pat| data[start..end].starts_with(pat)).map(|p| p.len()).max().unwrap_or(0) };
        if size == 0 { start += 1; continue; }
        if f == "split" {
            if !trim_all || start > prev { out.push(bin(prev, start)); }
        } else {
            let position = Term::tuple(vec![Term::int(start as i128), Term::int(size as i128)]);
            if f == "match" { return Ok(position); }
            out.push(position);
        }
        start += size;
        prev = start;
        if !global { break; }
    }
    if f == "match" { return Ok(Term::Atom(vm.intern("nomatch"))); }
    if f == "split" {
        if !trim_all || prev < data.len() { out.push(bin(prev, data.len())); }
        if trim {
            while out.pop_if(|t| matches!(t, Term::Bin(b) if b.bit_len() == 0)) {}
        }
    }
    Ok(out.list(Term::Nil))
}

/// `n` copies of some bytes, by parts.
fn repeat(b: &[u8], n: usize) -> Vec<u8> {
    let (size, part) = (b.len() * n, MUCH / 8);
    let mut out = Vec::with_capacity(size);
    while out.len() < b.len() { let at = out.len(); out.extend_from_slice(&b[at..b.len().min(at + part)]); fiber::work(part / 2); }
    while out.len() < size {
        // From the start, whole copies.
        let from = out.len() % b.len();
        let most = (out.len() - from).min(part).min(size - out.len());
        out.extend_from_within(from..from + most);
        fiber::work(part / 2);
    }
    out
}

fn bif_binary(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("list_to_bin", 1) => {
            let mut bytes = Vec::new();
            match collect_iolist(&args[0], &mut bytes) {
                Ok(()) => Ok(Term::Bin(BinVal::from_bytes(bytes))),
                Err(()) => Err(vm.make_error("badarg")),
            }
        }
        ("referenced_byte_size", 1) => match &args[0] {
            Term::Bin(b) => Ok(Term::int(b.bytes().len() as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("encode_unsigned" | "decode_unsigned", 1 | 2) => {
            let little = match args.get(1) {
                None => false,
                Some(Term::Atom(a)) if vm.atoms.get(*a) == "big" => false,
                Some(Term::Atom(a)) if vm.atoms.get(*a) == "little" => true,
                _ => return Some(Err(vm.make_error("badarg"))),
            };
            if f == "encode_unsigned" {
                match args[0].as_bigint() {
                    Some(n) if !n.neg => Ok(Term::Bin(BinVal::from_bytes(
                        if little { n.to_le_bytes() } else { n.to_be_unsigned_bytes() }))),
                    _ => Err(vm.make_error("badarg")),
                }
            } else {
                match &args[0] {
                    Term::Bin(b) if b.bit_len() % 8 == 0 => {
                        let mut bytes = b.to_bytes_aligned();
                        if little { bytes.reverse(); }
                        Ok(Term::from_bigint(BigInt::from_be_unsigned(&bytes)))
                    }
                    _ => Err(vm.make_error("badarg")),
                }
            }
        }
        ("longest_common_prefix" | "longest_common_suffix", 1) => {
            let bins = args[0].to_vec().and_then(|items| items.iter().map(|v| match v {
                Term::Bin(b) if b.bit_len() % 8 == 0 => Some(b.to_bytes_aligned()),
                _ => None,
            }).collect::<Option<Vec<_>>>());
            match bins {
                Some(mut bins) if !bins.is_empty() => {
                    if f == "longest_common_suffix" { for b in &mut bins { b.reverse(); } }
                    let n = bins[1..].iter().fold(bins[0].len(), |n,b|
                        bins[0][..n].iter().zip(b).take_while(|(x,y)| x == y).count());
                    Ok(Term::int(n as i128))
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        // It serves to let go of a big binary of which this one is a part.
        ("copy", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len() % 8 == 0 && b.bit_len() > 8 * MUCH => fiber::long(vm, args, |_, args| {
                let Term::Bin(b) = &args[0] else { unreachable!() };
                Ok(Term::Bin(BinVal::from_bytes(repeat(&b.aligned(), 1))))
            }),
            Term::Bin(b) if b.bit_len() % 8 == 0 => Ok(Term::Bin(BinVal::from_bytes(b.to_bytes_aligned()))),
            _ => Err(vm.make_error("badarg")),
        },
        ("copy", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(n)) if b.bit_len() % 8 == 0 && *n >= 0 => {
                let src = b.aligned();
                let room = src.len().checked_mul(*n as usize).is_some_and(|size| Vec::<u8>::new().try_reserve_exact(size).is_ok());
                if !room { return Some(Err(vm.make_error("system_limit"))); }
                if src.len() * *n as usize > MUCH {
                    return Some(fiber::long(vm, args, |_, args| {
                        let (Term::Bin(b), Term::Int(n)) = (&args[0], &args[1]) else { unreachable!() };
                        Ok(Term::Bin(BinVal::from_bytes(repeat(&b.aligned(), *n as usize))))
                    }));
                }
                Ok(Term::Bin(BinVal::from_bytes(src.repeat(*n as usize))))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("at", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Int(i)) if b.bit_len() % 8 == 0 && *i >= 0 => {
                let bytes = b.aligned();
                if (*i as usize) < bytes.len() { Ok(Term::int(bytes[*i as usize] as i128)) } else { Err(vm.make_error("badarg")) }
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("first", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len() >= 8 => Ok(Term::int(b.aligned()[0] as i128)),
            _ => Err(vm.make_error("badarg")),
        },
        ("last", 1) => match &args[0] {
            Term::Bin(b) if b.bit_len() >= 8 && b.bit_len() % 8 == 0 => {
                let bytes = b.aligned();
                Ok(Term::int(*bytes.last().unwrap() as i128))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("part", 2) => match (&args[0], &args[1]) {
            (Term::Bin(b), Term::Tuple(t)) if t.len() == 2 => binary_part_impl(vm,b,&t[0],&t[1]),
            _ => Err(vm.make_error("badarg")),
        },
        ("part", 3) => match (&args[0], &args[1], &args[2]) {
            (Term::Bin(b), pos, len) => binary_part_impl(vm, b, pos, len),
            _ => Err(vm.make_error("badarg")),
        },
        ("compile_pattern", 1) | ("match" | "matches" | "split", 2 | 3) =>
            binary_search_bif(vm, f, args),
        _ => return None,
    })
}

/// Reads text. A character may begin in a binary and end in the next one: `part` has what there is of it.
#[derive(Default)]
struct Chars { latin1: bool, text: String, part: Vec<u8> }

impl Chars {
    /// The error is what was not read, from the first thing that is wrong. None: it is not text at all.
    fn read(&mut self, t: &Term) -> Result<(), Option<Term>> {
        match t {
            Term::Nil => Ok(()),
            Term::Bin(b) if b.bit_len() % 8 == 0 => {
                let mut bytes = b.aligned();
                if self.latin1 { self.text.extend(bytes.iter().map(|b| char::from(*b))); return Ok(()); }
                if !self.part.is_empty() { bytes = [&self.part[..], &bytes].concat().into(); self.part.clear(); }
                let Err(e) = std::str::from_utf8(&bytes).map(|s| self.text.push_str(s)) else { return Ok(()) };
                let (good, rest) = bytes.split_at(e.valid_up_to());
                self.text.push_str(std::str::from_utf8(good).unwrap_or(""));
                if e.error_len().is_some() { return Err(Some(Term::Bin(BinVal::from_bytes(rest.to_vec())))); }
                self.part = rest.to_vec();
                Ok(())
            }
            Term::Cons(_) => {
                let mut l = t.cells();
                while let Some(x) = l.next() {
                    let e = match &*x {
                        _ if self.breaks(&x) => {
                            let from = Term::cons(x.clone(), l.rest().clone());
                            return Err(Some(Term::list(vec![self.rest(), from])));
                        }
                        Term::Int(n) => match u32::try_from(*n).ok().filter(|n| !self.latin1 || *n < 256).and_then(char::from_u32) {
                            Some(c) => { self.text.push(c); continue }
                            None => x.clone(),
                        },
                        Term::Bin(_) | Term::Cons(_) | Term::Nil => match self.read(&x) { Ok(()) => continue, Err(e) => match e { Some(e) => e, None => return Err(None) } },
                        Term::BigInt(_) => x.clone(),
                        _ => return Err(None),
                    };
                    return Err(Some(Term::cons(e, l.rest().clone())));
                }
                self.read(l.rest())
            }
            _ => Err(None),
        }
    }

    /// Whether something that is not the rest of a character comes after a part of one.
    fn breaks(&self, t: &Term) -> bool {
        !self.part.is_empty() && match t {
            Term::Int(_) => true,
            Term::Bin(b) if b.bit_len() % 8 == 0 => std::str::from_utf8(&[&self.part[..], &b.aligned()].concat()).is_err_and(|e| e.valid_up_to() == 0 && e.error_len().is_some()),
            _ => false,
        }
    }

    fn rest(&self) -> Term { Term::Bin(BinVal::from_bytes(self.part.clone())) }
}

fn bif_unicode(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    // Those of an atom. The others are done in Erlang.
    let encoding = |t: &Term| match t { Term::Atom(a) => match vm.atoms.get(*a) { "latin1" => Some(true), "utf8" | "unicode" => Some(false), _ => None }, _ => None };
    if f == "bin_is_7bit" { return Some(Ok(b_atom(vm, matches!(&args[0], Term::Bin(b) if b.bit_len() % 8 == 0 && b.aligned().is_ascii())))); }
    let latin1 = args.get(1).map_or(Some(false), encoding)?;
    let to_latin1 = args.get(2).map_or(Some(false), encoding)?;
    if !matches!(args[0], Term::Bin(_) | Term::Nil | Term::Cons(_)) { return Some(Err(vm.make_error("badarg"))); }
    let mut chars = Chars { latin1, ..Chars::default() };
    let result = chars.read(&args[0]);
    let done = |text: String| if f == "characters_to_list" { Term::string(&text) } else { Term::Bin(BinVal::from_bytes(text.into_bytes())) };
    let (tag, rest) = match result {
        Ok(()) if to_latin1 => return chars.text.chars().map(|c| u8::try_from(c as u32).ok()).collect::<Option<Vec<u8>>>().filter(|_| chars.part.is_empty()).map(|b| Ok(Term::Bin(BinVal::from_bytes(b)))),
        Ok(()) if chars.part.is_empty() => return Some(Ok(done(chars.text))),
        _ if args.len() == 3 => return None,
        Ok(()) => ("incomplete", chars.rest()),
        Err(None) => return Some(Err(vm.make_error("badarg"))),
        Err(Some(rest)) => ("error", rest),
    };
    Some(Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), done(chars.text), rest])))
}

/// The JSON of a value, after what is in `out`. None if it has more than `most` bytes, and for what json:encode/1 does not
/// take: the one in Erlang tells the error.
fn write_json(atoms: &AtomTable, t: &Term, out: &mut Vec<u8>, most: usize, depth: usize) -> Option<()> {
    fn text(b: &[u8], out: &mut Vec<u8>) -> Option<()> {
        std::str::from_utf8(b).ok()?;
        out.push(b'"');
        let mut from = 0;
        for (i, &c) in b.iter().enumerate() {
            if c >= 32 && c != b'"' && c != b'\\' { continue; }
            out.extend_from_slice(&b[from..i]);
            from = i + 1;
            match c {
                b'"' | b'\\' => out.extend_from_slice(&[b'\\', c]),
                8 | 9 | 10 | 12 | 13 => out.extend_from_slice(&[b'\\', b"btn\0fr"[c as usize - 8]]),
                _ => out.extend_from_slice(&[b'\\', b'u', b'0', b'0', b'0' + (c >> 4), b"0123456789ABCDEF"[c as usize & 15]]),
            }
        }
        out.extend_from_slice(&b[from..]);
        out.push(b'"');
        Some(())
    }
    if out.len() > most || depth == 0 { return None; }
    match t {
        Term::Atom(atom::TRUE | atom::FALSE | atom::NULL) => if let Term::Atom(a) = t { out.extend_from_slice(atoms.get(*a).as_bytes()) },
        Term::Atom(a) => text(atoms.get(*a).as_bytes(), out)?,
        Term::Bin(b) if b.bit_len() % 8 == 0 => text(&b.aligned(), out)?,
        Term::Int(n) => out.extend_from_slice(decimal(*n, &mut [0; 20])),
        Term::Float(x) => out.extend_from_slice(short_float(*x).as_bytes()),
        Term::Nil => out.extend_from_slice(b"[]"),
        Term::Cons(_) => {
            let (mut l, mut before) = (t.cells(), b'[');
            for x in &mut l {
                out.push(before);
                before = b',';
                write_json(atoms, &x, out, most, depth - 1)?;
            }
            if !matches!(l.rest(), Term::Nil) { return None; }
            out.push(b']');
        }
        Term::Map(m) => {
            let mut before = b'{';
            for (k, v) in m.iter() {
                out.push(before);
                before = b',';
                match &k.0 {
                    Term::Atom(a) => text(atoms.get(*a).as_bytes(), out)?,
                    k @ Term::Bin(_) => write_json(atoms, k, out, most, 1)?,
                    k @ (Term::Int(_) | Term::Float(_)) => { out.push(b'"'); write_json(atoms, k, out, most, 1)?; out.push(b'"'); }
                    _ => return None,
                }
                out.push(b':');
                write_json(atoms, v, out, most, depth - 1)?;
            }
            if before == b'{' { out.push(b'{'); }
            out.push(b'}');
        }
        _ => return None,
    }
    Some(())
}

/// Whether json:decode/1 takes this text. No value is made.
fn is_json(b: &BinVal) -> bool { read_json::<false>(b).is_some() }

/// What json:decode/1 gives, or None for what it does not take. When the values are made, None is also for an integer of
/// more than 18 digits: the one in Erlang knows what to do with all of these, and what to tell of an error.
fn read_json<const MAKE: bool>(whole: &BinVal) -> Option<Term> {
    if whole.bit_len() % 8 != 0 { return None; }
    let b = &*whole.aligned();
    let at = |i: usize| b.get(i).copied().unwrap_or(0);
    let space = |i: &mut usize| while matches!(at(*i), b' ' | b'\t' | b'\n' | b'\r') { *i += 1 };
    let digits = |i: &mut usize| { let from = *i; while at(*i).is_ascii_digit() { *i += 1 } *i > from };
    let hex = |i: usize| b.get(i..i + 4).filter(|h| h.iter().all(u8::is_ascii_hexdigit)).map(|h| h.iter().fold(0, |n, c| n << 4 | (*c as char).to_digit(16).unwrap()));
    // The end of a text without its quotes, that begins at i, and what it is if it has escapes.
    let string = |i: &mut usize| -> Option<(usize, Vec<u8>)> {
        if at(*i) != b'"' { return None; }
        *i += 1;
        let (mut from, mut made) = (*i, vec![]);
        loop {
            while !matches!(at(*i), b'"' | b'\\' | 0..=31) { *i += 1; }
            if at(*i) == b'"' {
                if MAKE && !made.is_empty() { made.extend_from_slice(&b[from..*i]); }
                *i += 1;
                return Some((*i - 1, made));
            }
            if at(*i) != b'\\' { return None; }
            let start = *i;
            let c = match at(*i + 1) {
                c @ (b'"' | b'\\' | b'/') => c as u32,
                b'b' => 8, b'f' => 12, b'n' => 10, b'r' => 13, b't' => 9,
                b'u' => {
                    let mut c = hex(*i + 2)?;
                    *i += 4;
                    if let 0xD800..=0xDFFF = c {
                        let low = hex(*i + 4).filter(|low| c < 0xDC00 && at(*i + 2) == b'\\' && at(*i + 3) == b'u' && matches!(low, 0xDC00..=0xDFFF))?;
                        c = 0x10000 + ((c - 0xD800) << 10) + (low - 0xDC00);
                        *i += 6;
                    }
                    c
                }
                _ => return None,
            };
            *i += 2;
            if MAKE {
                made.extend_from_slice(&b[from..start]);
                made.extend_from_slice(char::from_u32(c)?.encode_utf8(&mut [0; 4]).as_bytes());
                from = *i;
            }
        }
    };
    let text = |from: usize, (end, made): (usize, Vec<u8>)| if made.is_empty() { whole.part(from * 8, (end - from) * 8) } else { BinVal::from_bytes(made) };
    std::str::from_utf8(b).ok()?;
    // Of each value that is open, whether it is an object and where its values begin. An object has its keys among them.
    let (mut open, mut values, mut i) = (Vec::new(), Vec::new(), 0);
    // The keys are few and come many times: the same one is only once in the memory.
    let mut known: [Option<BinVal>; 64] = [const { None }; 64];
    let mut key = |i: &mut usize, values: &mut Vec<Term>| {
        space(i);
        let from = *i + 1;
        let (end, made) = string(i)?;
        space(i);
        *i += 1;
        if at(*i - 1) != b':' { return None; }
        if MAKE {
            values.push(Term::Bin(if made.is_empty() && end > from && end - from <= 32 {
                let k = &b[from..end];
                let slot = &mut known[(k.len() * 7 + k[0] as usize * 5 + k[k.len() - 1] as usize * 3 + k[k.len() / 2] as usize) % 64];
                match slot { Some(same) if same.bytes() == k => same.clone(), _ => slot.insert(BinVal::copy(k)).clone() }
            } else { text(from, (end, made)) }));
        }
        Some(())
    };
    loop {
        space(&mut i);
        let value = match at(i) {
            c @ (b'{' | b'[') => {
                i += 1;
                space(&mut i);
                if at(i) != c + 2 {
                    open.push((c == b'{', values.len()));
                    if c == b'{' { key(&mut i, &mut values)?; }
                    continue;
                }
                i += 1;
                if c == b'[' || !MAKE { Term::Nil } else { Term::Map(Rc::new(TermMap::new())) }
            }
            b'"' => {
                let from = i + 1;
                let found = string(&mut i)?;
                if MAKE { Term::Bin(text(from, found)) } else { Term::Nil }
            }
            b'-' | b'0'..=b'9' => {
                let from = i;
                i += (at(i) == b'-') as usize;
                if at(i) == b'0' { i += 1 } else if !digits(&mut i) { return None; }
                let end = i;
                if at(i) == b'.' { i += 1; if !digits(&mut i) { return None; } }
                if at(i) | 32 == b'e' { i += 1; i += matches!(at(i), b'+' | b'-') as usize; if !digits(&mut i) { return None; } }
                if i > end { Term::Float(std::str::from_utf8(&b[from..i]).ok()?.parse().ok().filter(|f: &f64| f.is_finite())?) }
                else if MAKE { short_integer(&b[from..i])? } else { Term::Nil }
            }
            _ => {
                let (word, atom) = [(&b"true"[..], atom::TRUE), (b"false", atom::FALSE), (b"null", atom::NULL)].into_iter().find(|w| b[i..].starts_with(w.0))?;
                i += word.len();
                Term::Atom(atom)
            }
        };
        if MAKE { values.push(value); }
        loop {
            space(&mut i);
            let Some(&(object, from)) = open.last() else { return if i != b.len() { None } else { Some(values.pop().unwrap_or(Term::Nil)) } };
            i += 1;
            match at(i - 1) {
                b',' => { if object { key(&mut i, &mut values)?; } break; }
                b'}' if object => if MAKE {
                    // Of two with the same key, the first one stays.
                    let mut pairs = Vec::with_capacity((values.len() - from) / 2);
                    let mut all = values.drain(from..).rev();
                    while let (Some(v), Some(k)) = (all.next(), all.next()) { pairs.push((OrdTerm(k), v)); }
                    drop(all);
                    values.push(Term::Map(Rc::new(pairs.into_iter().collect())));
                },
                b']' if !object => if MAKE { let items = values.split_off(from); values.push(Term::list(items)); },
                _ => return None,
            }
            open.pop();
        }
    }
}

pub fn term_to_utf8_string(t: &Term) -> Result<String, ()> {
    let mut s = String::new();
    fn walk(t: &Term, out: &mut String) -> Result<(), ()> {
        match t {
            Term::Nil => Ok(()),
            Term::Int(n) => {
                let ch = u32::try_from(*n).ok().and_then(char::from_u32).ok_or(())?;
                out.push(ch);
                Ok(())
            }
            Term::Bin(b) => {
                if b.bit_len() % 8 != 0 { return Err(()); }
                let st = String::from_utf8(b.to_bytes_aligned()).map_err(|_| ())?;
                out.push_str(&st);
                Ok(())
            }
            Term::Cons(_) => { let mut l = t.cells(); for x in &mut l { walk(&x, out)?; } walk(l.rest(), out) }
            _ => Err(()),
        }
    }
    if matches!(t, Term::Int(_)) { return Err(()); }
    walk(t, &mut s)?;
    Ok(s)
}

// OTP's string module consumes a numeric prefix and keeps the unparsed tail.
fn number_prefix(vm: &mut Vm, input: &Term, radix: Option<u32>) -> Term {
    let error = |vm: &mut Vm, name| {
        let reason = Term::Atom(vm.intern(name));
        if radix.is_some() { reason } else { Term::tuple(vec![Term::Atom(vm.intern("error")),reason]) }
    };
    let Some(chars) = input.to_vec() else { return error(vm,"not_a_list"); };
    let text: String = chars.iter().map_while(|t| match t {
        Term::Int(n) if (0..128).contains(n) => Some(*n as u8 as char),
        _ => None,
    }).collect();
    let bytes = text.as_bytes();
    let sign = |i| usize::from(matches!(bytes.get(i),Some(b'+' | b'-')));
    let mut end = sign(0);
    let first = end;
    let base = radix.unwrap_or(10);
    while end < bytes.len() && (bytes[end] as char).is_digit(base) { end += 1; }
    if first == end { return error(vm, if radix.is_some() { "no_integer" } else { "no_float" }); }
    let value = if radix.is_some() {
        Term::from_bigint(BigInt::from_radix_str(&text[..end],base).unwrap())
    } else {
        if !matches!(bytes.get(end),Some(b'.' | b',')) { return error(vm,"no_float"); }
        end += 1;
        let frac = end;
        while end < bytes.len() && bytes[end].is_ascii_digit() { end += 1; }
        if frac == end { return error(vm,"no_float"); }
        if matches!(bytes.get(end),Some(b'e' | b'E')) {
            let exp = end + 1 + sign(end + 1);
            let mut next = exp;
            while next < bytes.len() && bytes[next].is_ascii_digit() { next += 1; }
            if next > exp { end = next; }
        }
        match text[..end].replace(',',".").parse::<f64>() {
            Ok(v) if v.is_finite() => Term::Float(v),
            _ => return error(vm,"no_float"),
        }
    };
    Term::tuple(vec![value,Term::list(chars[end..].to_vec())])
}

#[cfg(unix)]
#[link(name = "m")]
extern "C" {
    fn erf(x: f64) -> f64;
    fn erfc(x: f64) -> f64;
}

// x % y would ask for a new version of the C library, and with it the executable would not start in the
// distributions of a few years ago.
#[cfg(all(target_arch = "x86_64", target_env = "gnu"))]
std::arch::global_asm!(".symver fmod, fmod@GLIBC_2.2.5");
extern "C" { fn fmod(x: f64, y: f64) -> f64; }
// For the same reason: the standard library looks for these two, only for programs started with a pidfd,
// which the VM does not do.
#[cfg(target_env = "gnu")]
mod no_pidfd {
    #[no_mangle] extern "C" fn pidfd_spawnp() -> i32 { 38 } // ENOSYS
    #[no_mangle] extern "C" fn pidfd_getpid() -> i32 { -1 }
}

fn bif_math(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let unary: fn(f64) -> f64 = match (f, args.len()) {
        ("pi", 0) => return Some(Ok(Term::Float(std::f64::consts::PI))),
        ("tau", 0) => return Some(Ok(Term::Float(std::f64::consts::TAU))),
        ("pow" | "atan2" | "fmod", 2) => {
            let (Some(x),Some(y)) = (args[0].as_f64(),args[1].as_f64()) else {
                return Some(Err(vm.make_error("badarg")));
            };
            let result = match f {
                "pow" => x.powf(y),
                "atan2" => x.atan2(y),
                _ => unsafe { fmod(x, y) },
            };
            return Some(if result.is_finite() { Ok(Term::Float(result)) } else { Err(vm.make_error("badarith")) });
        }
        ("acos", 1) => f64::acos,
        ("acosh", 1) => f64::acosh,
        ("asin", 1) => f64::asin,
        ("asinh", 1) => f64::asinh,
        ("atan", 1) => f64::atan,
        ("atanh", 1) => f64::atanh,
        ("ceil", 1) => f64::ceil,
        ("cos", 1) => f64::cos,
        ("cosh", 1) => f64::cosh,
        // SAFETY: these libm functions accept all double values by value.
        #[cfg(unix)]
        ("erf", 1) => |x| unsafe { erf(x) },
        #[cfg(unix)]
        ("erfc", 1) => |x| unsafe { erfc(x) },
        ("exp", 1) => f64::exp,
        ("floor", 1) => f64::floor,
        ("log", 1) => f64::ln,
        ("log2", 1) => f64::log2,
        ("log10", 1) => f64::log10,
        ("sin", 1) => f64::sin,
        ("sinh", 1) => f64::sinh,
        ("sqrt", 1) => f64::sqrt,
        ("tan", 1) => f64::tan,
        ("tanh", 1) => f64::tanh,
        _ => return None,
    };
    Some(match args[0].as_f64().map(unary) {
        Some(x) if x.is_finite() => Ok(Term::Float(x)),
        Some(_) => Err(vm.make_error("badarith")),
        None => Err(vm.make_error("badarg")),
    })
}

fn bif_code(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("coverage_support", 0) => Ok(b_atom(vm, true)),
        ("set_coverage_mode", 1) => match &args[0] {
            Term::Atom(a) if matches!(vm.atoms.get(*a), "none" | "function" | "function_counters" | "line" | "line_counters") =>
                Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_coverage_mode", 0) => Ok(Term::Atom(vm.intern("none"))),
        ("get_coverage_mode", 1) => match &args[0] {
            Term::Atom(_) => Ok(Term::Atom(vm.intern("none"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("reset_coverage", 1) | ("get_coverage", 2) | ("get_chunk", 2) => Err(vm.make_error("badarg")),
        ("get_debug_info", 1) => Ok(Term::Atom(vm.intern("none"))),
        _ => return None,
    })
}

fn is_variable(name: &str) -> bool { !name.is_empty() && !name.contains(['=', '\0']) }

fn bif_os(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("env", 0) => {
            Ok(Term::list(vm.env.iter().map(|(k, v)| Term::tuple(vec![Term::string(&k.to_string_lossy()), Term::string(&v.to_string_lossy())])).collect()))
        }
        ("putenv", 2) | ("unsetenv", 1) => {
            let value = args.get(1).map(term_to_utf8_string);
            match (term_to_utf8_string(&args[0]), value) {
                (Ok(k), None) if is_variable(&k) => { vm.env.remove(std::ffi::OsStr::new(&k)); Ok(b_atom(vm, true)) }
                (Ok(k), Some(Ok(v))) if is_variable(&k) && !v.contains('\0') => { vm.env.insert(k.into(), v.into()); Ok(b_atom(vm, true)) }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("perf_counter", 0) => {
            let ns = vm.start_time.elapsed().as_nanos() as i128;
            Ok(Term::int(ns))
        }
        ("set_signal", 2) => match (&args[0], &args[1]) {
            (Term::Atom(s), Term::Atom(o)) if signals::set_signal(vm.atoms.get(*s), vm.atoms.get(*o)) => Ok(Term::Atom(vm.intern("ok"))),
            _ => Err(vm.make_error("badarg")),
        },
        ("getenv", 1 | 2) => match term_to_utf8_string(&args[0]) {
            Ok(k) if k.contains('\0') => Err(vm.make_error("badarg")),
            Ok(k) => match vm.env.get(std::ffi::OsStr::new(&k)) {
                Some(v) => Ok(Term::string(&v.to_string_lossy())),
                None => Ok(args.get(1).cloned().unwrap_or_else(|| b_atom(vm, false))),
            },
            Err(()) => Err(vm.make_error("badarg")),
        },
        ("system_time", 0 | 1) => return bif_erlang(vm, 0, f, args),
        ("getpid", 0) => Ok(Term::string(&std::process::id().to_string())),
        ("timestamp", 0) => {
            let d = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            let secs = d.as_secs() as i128;
            let mega = secs / 1_000_000;
            let rem_s = secs % 1_000_000;
            let us = d.subsec_micros() as i128;
            Ok(Term::tuple(vec![Term::int(mega), Term::int(rem_s), Term::int(us)]))
        }
        _ => return None,
    })
}

// ============================================================================
// 4. Erlang External Term Format (ETF) Encoder & Decoder (OTP 29 Deterministic)
// ============================================================================

/// Options of term_to_binary/2.
#[derive(Clone, Copy)]
pub struct EtfOptions { minor: u8, local: bool, level: i32 }
impl Default for EtfOptions { fn default() -> Self { Self { minor: 2, local: false, level: 0 } } }

fn etf_options(vm: &Vm, t: &Term) -> Option<EtfOptions> {
    let mut o = EtfOptions::default();
    for option in t.to_vec()? {
        match &option {
            Term::Atom(a) => match vm.atoms.get(*a) { "compressed" => o.level = 6, "local" => o.local = true, "deterministic" => {} _ => return None },
            Term::Tuple(v) => match &v[..] {
                [Term::Atom(k), Term::Int(n)] => match (vm.atoms.get(*k), n) {
                    ("minor_version", 0..=2) => o.minor = *n as u8,
                    ("compressed", 0..=9) => o.level = *n as i32,
                    _ => return None,
                },
                _ => return None,
            },
            _ => return None,
        }
    }
    Some(o)
}

pub fn encode_etf(term: &Term, vm: &Vm) -> Vec<u8> { encode_etf_with(term, vm, EtfOptions::default()) }

/// The bits of a binary that are too many for one turn.
const MUCH: usize = 8 << 16;

/// Whether a term has more than `left` parts.
fn heavy(t: &Term, left: &mut usize) -> bool {
    let mut one = |t: &Term| { if *left == 0 { return true; } *left -= 1; matches!(t, Term::Cons(_) | Term::Tuple(_) | Term::Map(_)) && heavy(t, left) };
    match t {
        Term::Cons(_) => t.cells().any(|x| one(&x)),
        Term::Tuple(v) => v.iter().any(one),
        Term::Map(m) => m.iter().any(|(k, v)| one(&k.0) || one(v)),
        Term::Bin(b) => b.bit_len() > MUCH,
        _ => false,
    }
}

fn encode_etf_with(term: &Term, vm: &Vm, o: EtfOptions) -> Vec<u8> {
    let mut out = vec![131u8];
    if o.local { out.extend([121, 0, 0, 0, 0]); }
    encode_etf_inner(term, vm, o, &mut out);
    if o.level > 0 {
        let data = zlib_nif::compress(&out[1..], o.level);
        if data.len() + 5 <= out.len() - 1 {
            let size = (out.len() as u32 - 1).to_be_bytes();
            return [&[131, 80], &size[..], &data].concat();
        }
    }
    out
}

fn encode_etf_atom(a: AtomId, vm: &Vm, o: EtfOptions, out: &mut Vec<u8>) {
    let s = vm.atoms.get(a);
    if o.minor < 2 && s.chars().all(|c| (c as u32) < 256) {
        out.push(100); // ATOM_EXT, in Latin-1
        out.extend((s.chars().count() as u16).to_be_bytes());
        out.extend(s.chars().map(|c| c as u8));
    } else if s.len() <= 255 {
        out.extend([119, s.len() as u8]); // SMALL_ATOM_UTF8_EXT
        out.extend(s.as_bytes());
    } else {
        out.push(118); // ATOM_UTF8_EXT
        out.extend((s.len() as u16).to_be_bytes());
        out.extend(s.as_bytes());
    }
}

fn encode_etf_inner(term: &Term, vm: &Vm, o: EtfOptions, out: &mut Vec<u8>) {
    if fiber::deep() { return fiber::there(|| encode_etf_inner(term, vm, o, out)); }
    let size = |out: &mut Vec<u8>, tag: u8, n: usize| { let [a, b, c, d] = (n as u32).to_be_bytes(); out.extend_from_slice(&[tag, a, b, c, d]); };
    match term {
        Term::Int(n) => match (u8::try_from(*n), i32::try_from(*n)) {
            (Ok(n), _) => out.extend_from_slice(&[97, n]), // SMALL_INTEGER_EXT
            (_, Ok(n)) => size(out, 98, n as usize), // INTEGER_EXT
            _ => encode_etf_bigint(&BigInt::from_i128(*n as i128), out),
        },
        Term::BigInt(n) => encode_etf_bigint(n, out),
        Term::Float(f) if o.minor == 0 => {
            // FLOAT_EXT: "%.20e" in 31 bytes. All digits of a double are exact.
            let text = format!("{f:.20e}");
            let (digits, exponent) = text.split_once('e').unwrap_or((&text, "0"));
            let exponent: i32 = exponent.parse().unwrap_or(0);
            let mut text = format!("{digits}e{}{:02}", if exponent < 0 { '-' } else { '+' }, exponent.abs()).into_bytes();
            text.resize(31, 0);
            out.push(99);
            out.extend(text);
        }
        Term::Float(f) => { out.push(70); out.extend(f.to_be_bytes()); } // NEW_FLOAT_EXT
        Term::Atom(a) => encode_etf_atom(*a, vm, o, out),
        Term::Nil => out.push(106), // NIL_EXT
        Term::Cons(_) => {
            let (mut n, mut text, mut l) = (0usize, true, term.cells());
            for x in &mut l {
                n += 1;
                fiber::each(n, 1);
                text &= matches!(*x, Term::Int(0..=255));
            }
            let text = text && n <= 65535 && l.at_end();
            if text { out.push(107); out.extend((n as u16).to_be_bytes()); } else { size(out, 108, n); } // STRING_EXT, LIST_EXT
            for (i, x) in term.cells().enumerate() { fiber::each(i, 10); match *x { Term::Int(b) if text => out.push(b as u8), _ => encode_etf_inner(&x, vm, o, out) } }
            fiber::work((n & 63) * 10);
            if !text { encode_etf_inner(l.rest(), vm, o, out); }
        }
        Term::Tuple(v) => {
            if v.len() <= 255 { out.extend_from_slice(&[104, v.len() as u8]); } else { size(out, 105, v.len()); } // SMALL_, LARGE_TUPLE_EXT
            for (i, e) in v.iter().enumerate() { fiber::each(i, 10); encode_etf_inner(e, vm, o, out); }
            fiber::work((v.len() & 63) * 10);
        }
        Term::Bin(b) => {
            let bytes = b.aligned();
            if b.bit_len() % 8 == 0 { size(out, 109, bytes.len()); } else { size(out, 77, bytes.len()); out.push((b.bit_len() % 8) as u8); } // (BIT_)BINARY_EXT
            out.extend_from_slice(&bytes);
        }
        Term::Map(m) => {
            size(out, 116, m.len()); // MAP_EXT
            for (i, (k, v)) in m.iter().enumerate() { fiber::each(i, 30); encode_etf_inner(&k.0, vm, o, out); encode_etf_inner(v, vm, o, out); }
            fiber::work((m.len() & 63) * 30);
        }
        Term::Pid(id) => {
            let (node, creation, id, serial) = vm.atoms.nodes.parts(*id);
            out.push(88); // NEW_PID_EXT
            encode_etf_atom(node, vm, o, out);
            for word in [id as u32, serial, creation] { out.extend(word.to_be_bytes()); }
        }
        Term::Handle(h) if matches!(h.resource, Resource::Remote(..)) => {
            let Resource::Remote(node, words) = &h.resource else { unreachable!() };
            let (node, creation) = vm.atoms.nodes.node_at(*node);
            out.extend([90, 0, words.len() as u8]);
            encode_etf_atom(node, vm, o, out);
            for word in std::iter::once(&creation).chain(words) { out.extend(word.to_be_bytes()); }
        }
        Term::Ref(_) | Term::Handle(_) => {
            let id = &term.ref_id().unwrap();
            out.extend([90, 0, 3]); // NEWER_REFERENCE_EXT
            encode_etf_atom(vm.atoms.nodes.this, vm, o, out);
            for word in [vm.atoms.nodes.creation, *id as u32, (*id >> 32) as u32, 0] { out.extend(word.to_be_bytes()); }
        }
        Term::Port(id) => {
            let (node, creation, number, serial) = vm.atoms.nodes.parts(*id);
            out.push(120); // V4_PORT_EXT
            encode_etf_atom(node, vm, o, out);
            out.extend((number | (serial as u64) << 32).to_be_bytes());
            out.extend(creation.to_be_bytes());
        }
        Term::Fun(f) => match &**f {
            FunVal::Export { module, func, arity } => {
                out.push(113); // EXPORT_EXT
                encode_etf_atom(*module, vm, o, out);
                encode_etf_atom(*func, vm, o, out);
                out.extend([97, *arity as u8]);
            }
            FunVal::Local { module, arity, env, .. } | FunVal::Unknown { module, arity, env, .. } => {
                let (md5, index, uniq) = match &**f {
                    FunVal::Local { code, entry_label, .. } => {
                        let code = &vm.modules[*code];
                        let (index, uniq) = code.lambdas.iter().find(|l| l.label == *entry_label).map_or((0, 0), |l| (l.index, l.uniq as i64));
                        (&code.md5, index, uniq)
                    }
                    FunVal::Unknown { md5, index, uniq, .. } => (md5, *index, *uniq),
                    FunVal::Export { .. } => unreachable!(),
                };
                let start = out.len();
                size(out, 112, 0); // NEW_FUN_EXT, its size is filled in below
                out.push(*arity as u8);
                out.extend(md5.iter().copied().chain(std::iter::repeat(0)).take(16));
                out.extend((index as u32).to_be_bytes());
                out.extend((env.len() as u32).to_be_bytes());
                encode_etf_atom(*module, vm, o, out);
                for n in [index as i128, uniq.into()] { encode_etf_inner(&Term::int(n), vm, o, out); }
                encode_etf_inner(&Term::Pid(vm.current.map_or(0, |i| vm.procs[i].pid)), vm, o, out);
                for t in env { encode_etf_inner(t, vm, o, out); }
                let len = (out.len() - start - 1) as u32;
                out[start + 1..start + 5].copy_from_slice(&len.to_be_bytes());
            }
        },
        _ => out.push(106),
    }
}

fn encode_etf_bigint(bi: &BigInt, out: &mut Vec<u8>) {
    let digits = bi.to_le_bytes();
    if digits.len() <= 255 { out.extend([110, digits.len() as u8]); } else { out.push(111); out.extend((digits.len() as u32).to_be_bytes()); }
    out.push(bi.neg as u8);
    out.extend(digits);
}

/// Decode a term. Also returns the number of bytes used.
pub fn decode_etf(data: &[u8], atoms: &mut AtomTable) -> Result<(Term, usize), String> {
    const NONE: &Vec<BeamModule> = &Vec::new();
    EtfReader { data, at: 0, atoms, modules: NONE, safe: false }.read_all().ok_or_else(|| "invalid external term".into())
}

/// The same, with the modules of the funs in it.
fn decode_etf_with(data: &[u8], vm: &mut Vm) -> Option<(Term, usize)> {
    EtfReader { data, at: 0, atoms: &mut vm.atoms, modules: &vm.modules, safe: false }.read_all()
}

struct EtfReader<'a> { data: &'a [u8], at: usize, atoms: &'a mut AtomTable, modules: &'a Vec<BeamModule>, safe: bool }

impl EtfReader<'_> {
    fn read_all(mut self) -> Option<(Term, usize)> {
        if self.byte()? != 131 { return None; }
        if self.data.get(1) != Some(&80) { return Some((self.term()?, self.at)); }
        self.at = 2;
        let size = self.int()?;
        let (data, used) = zlib_nif::uncompress(self.data.get(self.at..)?, size).ok()?;
        let end = self.at + used;
        if data.len() != size { return None; }
        let term = EtfReader { data: &data, at: 0, atoms: self.atoms, modules: self.modules, safe: self.safe }.term()?;
        Some((term, end))
    }

    fn bytes(&mut self, n: usize) -> Option<&[u8]> {
        let b = self.data.get(self.at..self.at.checked_add(n)?)?;
        self.at += n;
        Some(b)
    }
    fn byte(&mut self) -> Option<u8> { self.bytes(1).map(|b| b[0]) }
    fn short(&mut self) -> Option<usize> { self.bytes(2).map(|b| u16::from_be_bytes([b[0], b[1]]) as usize) }
    fn int(&mut self) -> Option<usize> { self.bytes(4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize) }
    fn terms(&mut self, n: usize) -> Option<Vec<Term>> {
        // Every term takes at least one byte.
        if n > self.data.len() - self.at { return None; }
        let mut out = Vec::with_capacity(n.min(4096));
        for i in 0..n { fiber::each(i, 10); out.push(self.next()?); }
        fiber::work((n & 63) * 10);
        Some(out)
    }
    fn tuple(&mut self, n: usize) -> Option<Term> {
        if n > self.data.len() - self.at { return None; }
        let mut all = Tuple::with(n, |_| Term::Nil);
        for (i, t) in all.make_mut().iter_mut().enumerate() { fiber::each(i, 10); *t = self.next()?; }
        fiber::work((n & 63) * 10);
        Some(Term::Tuple(all))
    }
    /// A term, with no call for the small integers.
    #[inline(always)]
    fn next(&mut self) -> Option<Term> {
        match self.data[self.at..] {
            [97, n, ..] => { self.at += 2; Some(Term::Int(n as i64)) }
            [98, a, b, c, d, ..] => { self.at += 5; Some(Term::Int(i32::from_be_bytes([a, b, c, d]) as i64)) }
            _ => self.term(),
        }
    }
    fn atom(&mut self) -> Option<AtomId> { match self.term()? { Term::Atom(a) => Some(a), _ => None } }

    fn term(&mut self) -> Option<Term> {
        if fiber::deep() { return fiber::there(|| self.term()); }
        Some(match self.byte()? {
            97 => Term::Int(self.byte()?.into()),
            98 => Term::Int((self.int()? as u32 as i32).into()),
            70 => {
                let f = f64::from_be_bytes(self.bytes(8)?.try_into().ok()?);
                if !f.is_finite() { return None; }
                Term::Float(f)
            }
            99 => {
                let text = self.bytes(31)?.split(|b| *b == 0).next()?;
                Term::Float(std::str::from_utf8(text).ok()?.trim().parse().ok().filter(|f: &f64| f.is_finite())?)
            }
            tag @ (100 | 115 | 118 | 119) => {
                let n = if tag == 115 || tag == 119 { self.byte()? as usize } else { self.short()? };
                let bytes = self.bytes(n)?;
                // Nearly always it is known.
                if bytes.is_ascii() && n <= 255 {
                    let end = self.at;
                    let name = std::str::from_utf8(&self.data[end - n..end]).ok()?;
                    return Some(Term::Atom(if self.safe { self.atoms.lookup(name)? } else { self.atoms.intern(name) }));
                }
                let name = if tag >= 118 { std::str::from_utf8(bytes).ok()?.to_string() } else { bytes.iter().map(|b| *b as char).collect() };
                if name.chars().count() > 255 { return None; }
                Term::Atom(if self.safe { self.atoms.lookup(&name)? } else { self.atoms.intern(&name) })
            }
            106 => Term::Nil,
            107 => { let n = self.short()?; Term::text(self.bytes(n)?, Term::Nil) }
            108 => {
                let n = self.int()?;
                if n > self.data.len() - self.at { return None; }
                if n <= 4096 { let items = self.terms(n)?; let tail = self.term()?; return Some(Term::list_with(items, tail)); }
                let mut items = list::Pile::default();
                for i in 0..n { fiber::each(i, 10); items.push(self.next()?); }
                items.list(self.term()?)
            }
            104 => { let n = self.byte()? as usize; self.tuple(n)? }
            105 => { let n = self.int()?; self.tuple(n)? }
            109 => { let n = self.int()?; Term::Bin(BinVal::copy_of(self.bytes(n)?)) }
            77 => {
                let (n, bits) = (self.int()?, self.byte()? as usize);
                if n == 0 && bits > 0 || n > 0 && !(1..=8).contains(&bits) || n == 0 { return None; }
                Term::Bin(BinVal::new(self.bytes(n)?.to_vec(), (n - 1) * 8 + bits))
            }
            tag @ (110 | 111) => {
                let n = if tag == 110 { self.byte()? as usize } else { self.int()? };
                let negative = self.byte()? != 0;
                Term::from_bigint(BigInt::from_le_unsigned(negative, self.bytes(n)?))
            }
            tag @ (88 | 103) => {
                let node = self.atom()?;
                let (id, serial) = (self.int()? as u32, self.int()? as u32);
                let creation = if tag == 88 { self.int()? as u32 } else { self.byte()?.into() };
                Term::Pid(self.atoms.nodes.pid(node, creation, id, serial))
            }
            tag @ (90 | 114) => {
                let n = self.short()?;
                let node = self.atom()?;
                let creation = if tag == 90 { self.int()? as u32 } else { self.byte()?.into() };
                if n == 0 || n > 5 { return None; }
                let words = (0..n).map(|_| self.int().map(|w| w as u32)).collect::<Option<Vec<_>>>()?;
                self.atoms.nodes.reference(node, creation, words)
            }
            tag @ (120 | 89 | 102) => {
                let node = self.atom()?;
                let high = if tag == 120 { self.int()? } else { 0 };
                let id = (high as u64) << 32 | self.int()? as u64;
                let creation = if tag == 102 { self.byte()?.into() } else { self.int()? as u32 };
                Term::Port(self.atoms.nodes.port(node, creation, id))
            }
            116 => {
                let n = self.int()?;
                let mut m = TermMap::new();
                for i in 0..n {
                    fiber::each(i, 100);
                    let k = self.next()?;
                    let v = self.next()?;
                    if m.insert(OrdTerm(k), v).is_some() { return None; }
                }
                Term::Map(Rc::new(m))
            }
            113 => {
                let (module, func) = (self.atom()?, self.atom()?);
                let Term::Int(arity @ 0..=255) = self.term()? else { return None };
                Term::Fun(Rc::new(FunVal::Export { module, func, arity: arity as usize }))
            }
            112 => {
                self.int()?;
                let arity = self.byte()? as usize;
                let md5 = self.bytes(16)?.to_vec();
                let (index, free) = (self.int()?, self.int()?);
                let module = self.atom()?;
                let old = self.terms(3)?; // index, uniq and creator
                let env = self.terms(free)?;
                let here = self.modules.iter().rposition(|m| m.name == module && m.md5 == md5)
                    .and_then(|code| Some((code, self.modules[code].lambdas.iter().find(|l| l.index == index)?.label)));
                Term::Fun(Rc::new(match here {
                    Some((code, entry_label)) => FunVal::Local { module, code, entry_label, arity, env },
                    None => FunVal::Unknown { module, arity, index, uniq: if let Term::Int(n) = old[1] { n as i64 } else { 0 }, md5, env },
                }))
            }
            121 => { self.int()?; self.term()? }
            _ => return None,
        })
    }
}

// ============================================================================
// 5. Pure Rust RFC 1321 MD5
// ============================================================================

/// Digest of the chunks that make up the code, as in beam_lib:md5/1.
pub fn module_md5<'a>(chunk: impl Fn(&[u8; 4]) -> Option<&'a [u8]>) -> Vec<u8> {
    let mut input = vec![];
    for tag in [b"Atom", b"AtU8", b"Code", b"StrT", b"ImpT", b"ExpT", b"FunT", b"LitT", b"Meta", b"Recs", b"DbgB"] {
        let Some(data) = chunk(tag) else { continue };
        let start = input.len();
        input.extend(data);
        // The last word of each fun is derived from the digest itself.
        if tag == b"FunT" { input[start + 4..].chunks_exact_mut(24).for_each(|fun| fun[20..].fill(0)); }
    }
    md5_bytes(&input).to_vec()
}

pub fn md5_bytes(input: &[u8]) -> [u8; 16] {
    const S: [u32; 64] = [
        7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
        5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
        6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21,
    ];
    const K: [u32; 64] = [
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
        0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
        0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
        0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391,
    ];
    let mut msg = input.to_vec();
    let bit_len = (input.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while msg.len() % 64 != 56 { msg.push(0); }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let (mut a0, mut b0, mut c0, mut d0): (u32, u32, u32, u32) = (0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476);
    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for i in 0..16 {
            m[i] = u32::from_le_bytes([chunk[4*i], chunk[4*i+1], chunk[4*i+2], chunk[4*i+3]]);
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let f = f.wrapping_add(a).wrapping_add(K[i]).wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(f.rotate_left(S[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    out
}

// ============================================================================
// 6. Erlang Term Formatter & io:format
// ============================================================================

pub fn format_term(t: &Term, atoms: &AtomTable) -> String {
    match t {
        Term::Int(n) => n.to_string(),
        Term::BigInt(b) => b.to_radix_string(10),
        Term::Float(f) => short_float(*f),
        Term::Atom(a) => {
            let s = atoms.get(*a);
            if s.chars().next().map(|c| c.is_ascii_lowercase()).unwrap_or(false)
                && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '@')
            {
                s.to_string()
            } else {
                format!("'{}'", s)
            }
        }
        Term::Nil => "[]".into(),
        Term::Cons(_) => {
            if let Some(s) = t.to_string_lossy() {
                if !s.is_empty() && s.chars().all(|c| (32..=126).contains(&(c as u32))) {
                    return format!("\"{}\"", s);
                }
            }
            let mut out = String::from("[");
            let mut l = t.cells();
            out.push_str(&l.by_ref().map(|x| format_term(&x, atoms)).collect::<Vec<_>>().join(","));
            if !l.at_end() {
                out.push('|');
                out.push_str(&format_term(l.rest(), atoms));
            }
            out.push(']');
            out
        }
        Term::Tuple(v) => {
            let inner: Vec<String> = v.iter().map(|e| format_term(e, atoms)).collect();
            format!("{{{}}}", inner.join(","))
        }
        Term::Bin(b) => {
            if b.bit_len() == 0 {
                "<<>>".into()
            } else if b.bit_len() % 8 == 0 {
                let bytes = b.aligned();
                let printable = bytes.iter().all(|&x| (32..=126).contains(&x) || matches!(x, b'\n' | b'\r' | b'\t'));
                if printable {
                    let mut out = String::from("<<\"");
                    for &x in bytes.iter() {
                        match x {
                            b'"' => out.push_str("\\\""),
                            b'\\' => out.push_str("\\\\"),
                            b'\n' => out.push_str("\\n"),
                            b'\r' => out.push_str("\\r"),
                            b'\t' => out.push_str("\\t"),
                            _ => out.push(x as char),
                        }
                    }
                    out.push_str("\">>");
                    out
                } else {
                    let parts: Vec<String> = bytes.iter().map(|x| x.to_string()).collect();
                    format!("<<{}>>", parts.join(","))
                }
            } else {
                let bytes = b.aligned();
                let parts: Vec<String> = bytes.iter().map(|x| x.to_string()).collect();
                format!("<<{}>>", parts.join(","))
            }
        }
        Term::Map(m) => {
            let parts: Vec<String> = m.iter()
                .map(|(k, v)| format!("{} => {}", format_term(&k.0, atoms), format_term(v, atoms)))
                .collect();
            format!("#{{{}}}", parts.join(","))
        }
        Term::NativeRec(r) => {
            let parts: Vec<String> = r.fields.iter()
                .map(|(k, v)| format!("{} = {}", atoms.get(*k), format_term(v, atoms)))
                .collect();
            format!("#{}:{}{{{}}}", atoms.get(r.module), atoms.get(r.name), parts.join(","))
        }
        Term::Pid(p) => atoms.nodes.pid_text(*p),
        Term::Port(p) => format!("#Port<{}>", atoms.nodes.text(*p)),
        Term::Handle(h) if matches!(h.resource, Resource::Remote(..)) => {
            let Resource::Remote(node, words) = &h.resource else { unreachable!() };
            words.iter().rev().fold(format!("#Ref<{}", node + 1), |s, w| format!("{s}.{w}")) + ">"
        }
        Term::Ref(_) | Term::Handle(_) => format!("#Ref<0.0.0.{}>", t.ref_id().unwrap()),
        Term::Fun(f) => match &**f {
            FunVal::Local { module, .. } | FunVal::Unknown { module, .. } => format!("#Fun<{}>", atoms.get(*module)),
            FunVal::Export { module, func, arity } =>
                format!("fun {}:{}/{arity}", format_term(&Term::Atom(*module), atoms), format_term(&Term::Atom(*func), atoms)),
        },
        _ => "#Internal".into(),
    }
}

// ============================================================================
// 7. ETS/Mnesia Match-Spec Evaluator & Date/Time Helpers
// ============================================================================

fn epoch_secs_to_datetime(secs: i64) -> Term {
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    // Civil from days (Howard Hinnant algorithm)
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    Term::tuple(vec![
        Term::tuple(vec![Term::int(year as i128), Term::int(m as i128), Term::int(d as i128)]),
        Term::tuple(vec![Term::int(hour as i128), Term::int(min as i128), Term::int(sec as i128)]),
    ])
}

fn now_secs() -> i64 { SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64 }

/// `struct tm`: seconds, minutes, hours, day, month, year, week day, year day and summer time.
#[repr(C)]
struct Tm { fields: [i32; 9], offset: std::ffi::c_long, zone: *const u8 }

// The time zone is the one of the C library: TZ or /etc/localtime.
extern "C" {
    fn localtime_r(time: *const i64, tm: *mut Tm) -> *mut Tm;
    fn mktime(tm: *mut Tm) -> i64;
    fn tzset();
}

fn local_datetime(secs: i64) -> Term {
    let mut tm = Tm { fields: [0; 9], offset: 0, zone: std::ptr::null() };
    // SAFETY: both pointers are to live values of the types the C library expects.
    unsafe { tzset(); localtime_r(&secs, &mut tm); }
    epoch_secs_to_datetime(secs + tm.offset as i64)
}

/// The instant of a local time, given as if it were universal.
fn local_to_epoch(local: i64, dst: i32) -> i64 {
    // Days and seconds out of their range are valid for mktime: 1970-01-01 plus the rest.
    let (days, rest) = (local.div_euclid(86400) as i32, local.rem_euclid(86400) as i32);
    let mut tm = Tm { fields: [rest % 60, rest / 60 % 60, rest / 3600, 1 + days, 0, 70, 0, 0, dst], offset: 0, zone: std::ptr::null() };
    // SAFETY: as above.
    unsafe { mktime(&mut tm) }
}

fn datetime_to_gregorian_secs(dt: &Term) -> Option<i128> {
    if let Term::Tuple(v) = dt {
        if v.len() == 2 {
            if let (Term::Tuple(d), Term::Tuple(t)) = (&v[0], &v[1]) {
                if d.len() == 3 && t.len() == 3 {
                    if let (Term::Int(y), Term::Int(mo), Term::Int(da), Term::Int(h), Term::Int(mi), Term::Int(s)) =
                        (&d[0], &d[1], &d[2], &t[0], &t[1], &t[2])
                    {
                        let y2 = if *mo <= 2 { *y - 1 } else { *y };
                        let era = if y2 >= 0 { y2 } else { y2 - 399 } / 400;
                        let yoe = y2 - era * 400;
                        let doy = (153 * (if *mo > 2 { *mo - 3 } else { *mo + 9 }) + 2) / 5 + *da - 1;
                        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
                        let days = era * 146097 + doe - 719468 + 719528; // from year 0
                        return Some((days * 86400 + *h * 3600 + *mi * 60 + *s) as i128);
                    }
                }
            }
        }
    }
    None
}

// ============================================================================
// 8. OTP Behaviors: application, gen_server, supervisor, proc_lib
// ============================================================================

// ============================================================================
// 9. Networking: gen_tcp, inet, inet_parse
// ============================================================================

// ============================================================================
// 10. Mnesia (in-memory table engine)
// ============================================================================

// ============================================================================
// 11. Additional Stdlib & OTP Modules (calendar, base64, crypto, re, etc.)
// ============================================================================

/// Drivers are part of the VM: none can be loaded or unloaded.
fn bif_erl_ddll(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    const LINKED_IN: [&str; 4] = ["tcp_inet", "udp_inet", "sctp_inet", "ram_file_drv"];
    let name = |vm: &Vm, t: &Term| match t {
        Term::Atom(a) => Some(vm.atoms.get(*a).to_string()),
        t => t.to_vec().and_then(|_| term_to_utf8_string(t).ok()),
    };
    let atom = |vm: &mut Vm, s: &str| Term::Atom(vm.intern(s));
    let option = |vm: &Vm, t: &Term, flag: &str| match t {
        Term::Atom(a) => vm.atoms.get(*a) == flag,
        Term::Tuple(v) => match &v[..] {
            [Term::Atom(k), Term::Atom(v)] => matches!((vm.atoms.get(*k), vm.atoms.get(*v)), ("monitor" | "reload", "pending" | "pending_driver")),
            [Term::Atom(k), Term::Nil | Term::Cons(_)] => vm.atoms.get(*k) == "driver_options",
            _ => false,
        },
        _ => false,
    };
    let result = match (f, args) {
        ("loaded_drivers", []) => Some(Term::tuple(vec![atom(vm, "ok"), Term::list(LINKED_IN.iter().map(|d| Term::string(d)).collect())])),
        ("try_load", [path, driver, opts]) => {
            let valid = opts.to_vec().is_some_and(|o| o.iter().all(|o| option(vm, o, "")));
            term_to_utf8_string(path).ok().and(name(vm, driver)).filter(|_| valid).map(|driver| {
                let reason = if LINKED_IN.contains(&driver.as_str()) { atom(vm, "linked_in_driver") }
                    else if opts.to_vec().is_some_and(|o| o.iter().any(|o| matches!(o, Term::Tuple(v) if matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "reload")))) { atom(vm, "not_loaded") }
                    else { Term::tuple(vec![atom(vm, "open_error"), Term::Int(-10)]) };
                Term::tuple(vec![atom(vm, "error"), reason])
            })
        }
        ("try_unload", [driver, opts]) => {
            let valid = opts.to_vec().is_some_and(|o| o.iter().all(|o| option(vm, o, "kill_ports")));
            name(vm, driver).filter(|_| valid).map(|driver| {
                let reason = if LINKED_IN.contains(&driver.as_str()) { "linked_in_driver" } else { "not_loaded" };
                Term::tuple(vec![atom(vm, "error"), atom(vm, reason)])
            })
        }
        ("format_error_int", [reason]) => match reason {
            Term::Tuple(v) => matches!((&v[0], v.get(1)), (Term::Atom(a), Some(Term::Int(-10))) if vm.atoms.get(*a) == "open_error")
                .then_some("cannot open shared object file: No such file or directory"),
            Term::Atom(a) => match vm.atoms.get(*a) {
                "inconsistent" => Some("Driver name and/or driver options are inconsistent with currently loaded driver"),
                "linked_in_driver" => Some("Driver is statically linked and cannot be loaded/unloaded"),
                "permanent" => Some("DDLL driver is permanent an cannot be unloaded/loaded"),
                "not_loaded" => Some("DDLL driver is not loaded"),
                "not_loaded_by_this_process" => Some("DDLL driver was not loaded by this process"),
                _ => None,
            },
            _ => None,
        }.map(Term::string),
        ("info", [driver, item]) => name(vm, driver).filter(|d| LINKED_IN.contains(&d.as_str())).and_then(|_| match item {
            Term::Atom(a) => match vm.atoms.get(*a) {
                "linked_in_driver" => Some(b_atom(vm, true)),
                "permanent" => Some(b_atom(vm, false)),
                "processes" | "driver_options" | "port_count" | "awaiting_load" | "awaiting_unload" => Some(atom(vm, "linked_in_driver")),
                _ => None,
            },
            _ => None,
        }),
        ("demonitor", [_]) | ("monitor", [_, _]) => None,
        _ => return None,
    };
    Some(result.ok_or_else(|| vm.make_error("badarg")))
}

/// Options of re:compile and re:run.
#[derive(Default)]
struct ReOptions {
    compile: regex::Options, run: regex::RunOptions, offset: usize, capture: Option<Term>, kind: ReCapture,
    global: bool, report_errors: bool, export: bool,
    /// Has options that only make sense when compiling, or when running.
    only_compile: bool, only_run: bool,
}
#[derive(Default, Clone, Copy, PartialEq)]
enum ReCapture { #[default] Index, List, Binary }

fn re_options(vm: &Vm, t: &Term) -> Option<ReOptions> {
    let mut o = ReOptions::default();
    let name = |t: &Term| if let Term::Atom(a) = t { Some(vm.atoms.get(*a).to_string()) } else { None };
    for option in t.to_vec()? {
        if let Term::Tuple(v) = &option {
            let number = |t: &Term| t.as_i128().and_then(|n| u64::try_from(n).ok());
            match (name(&v[0])?.as_str(), &v[1..]) {
                ("newline", [nl]) => {
                    o.compile.newline = match name(nl)?.as_str() {
                        "cr" => regex::Newline::Cr, "lf" => regex::Newline::Lf, "crlf" => regex::Newline::CrLf, "nul" => regex::Newline::Nul,
                        "anycrlf" => regex::Newline::AnyCrLf, "any" => regex::Newline::Any, _ => return None,
                    };
                    o.run.newline = Some(o.compile.newline);
                    continue;
                }
                ("offset", [n]) => o.offset = number(n)? as usize,
                ("match_limit", [n]) => o.run.match_limit = Some(number(n)?),
                ("match_limit_recursion", [n]) => { number(n)?; }
                ("capture", [what]) => o.capture = Some(what.clone()),
                ("capture", [what, kind]) => {
                    o.capture = Some(what.clone());
                    o.kind = match name(kind)?.as_str() { "index" => ReCapture::Index, "list" => ReCapture::List, "binary" => ReCapture::Binary, _ => return None };
                }
                _ => return None,
            }
            o.only_run = true;
            continue;
        }
        let (c, r) = (&mut o.compile, &mut o.run);
        let run = match name(&option)?.as_str() {
            "anchored" => { c.anchored = true; r.anchored = true; continue; }
            "global" => &mut o.global, "report_errors" => &mut o.report_errors, "notbol" => &mut r.notbol, "noteol" => &mut r.noteol,
            "notempty" => &mut r.notempty, "notempty_atstart" => &mut r.notempty_atstart,
            option => {
                *match option {
                    "unicode" => &mut c.utf, "caseless" => &mut c.caseless, "dollar_endonly" => &mut c.dollar_endonly, "dotall" => &mut c.dotall,
                    "extended" => &mut c.extended, "firstline" => &mut c.firstline, "multiline" => &mut c.multiline, "ucp" => &mut c.ucp,
                    "no_auto_capture" => &mut c.no_auto_capture, "dupnames" => &mut c.dupnames, "ungreedy" => &mut c.ungreedy,
                    "never_utf" => &mut c.never_utf, "bsr_anycrlf" => &mut c.bsr_anycrlf, "export" => &mut o.export,
                    "bsr_unicode" => { c.bsr_anycrlf = false; o.only_compile = true; continue; }
                    "no_start_optimize" => { o.only_compile = true; continue; }
                    _ => return None,
                } = true;
                o.only_compile = true;
                continue;
            }
        };
        *run = true;
        o.only_run = true;
    }
    Some(o)
}

fn re_text(t: &Term, utf: bool) -> Option<Vec<u8>> {
    if utf && !matches!(t, Term::Bin(_)) { return term_to_utf8_string(t).ok().map(String::into_bytes); }
    let mut bytes = vec![];
    collect_iolist(t, &mut bytes).ok()?;
    (!utf || std::str::from_utf8(&bytes).is_ok()).then_some(bytes)
}

/// Compile through the cache. The reference is only given to compiled patterns.
fn re_compile(vm: &mut Vm, pattern: Vec<u8>, options: &regex::Options) -> Result<Rc<regex::Regex>, Term> {
    let key = (pattern, options.clone());
    if let Some(re) = vm.regex_cache.get(&key) { return Ok(re.clone()); }
    match regex::Regex::new(&key.0, options.clone()) {
        Ok(re) => {
            let re = Rc::new(re);
            if vm.regex_cache.len() >= 1000 { vm.regex_cache.clear(); }
            vm.regex_cache.insert(key, re.clone());
            Ok(re)
        }
        Err((text, at)) => Err(Term::tuple(vec![Term::string(&text), Term::int(at as i128)])),
    }
}

fn re_pattern(vm: &mut Vm, re: &Rc<regex::Regex>) -> Term {
    let reference = vm.make_handle(Resource::Regex(re.clone()));
    let crlf = matches!(re.options.newline, regex::Newline::CrLf | regex::Newline::Any | regex::Newline::AnyCrLf);
    Term::tuple(vec![Term::Atom(vm.intern("re_pattern")), Term::int(re.groups as i128), Term::int(re.unicode as i128), Term::int(crlf as i128), reference])
}

fn re_compiled(vm: &Vm, t: &Term) -> Option<Rc<regex::Regex>> {
    let Term::Tuple(v) = t else { return None };
    match (&v[..], v.len()) {
        ([Term::Atom(a), _, _, _, Term::Handle(h)], 5) if vm.atoms.get(*a) == "re_pattern" => match &h.resource { Resource::Regex(re) => Some(re.clone()), _ => None },
        _ => None,
    }
}

/// re:run/3 with `global` continues in re:grun/3. Gives the arguments for it.
pub fn re_global(vm: &mut Vm, args: &[Term]) -> Option<Vec<Term>> {
    let o = re_options(vm, &args[2]).filter(|o| o.global && !o.export)?;
    let clean = b_atom(vm, o.only_compile);
    if let Term::Tuple(_) = &args[1] {
        re_compiled(vm, &args[1]).filter(|_| !o.only_compile)?;
        return Some(vec![args[0].clone(), args[1].clone(), Term::tuple(vec![args[2].clone(), clean])]);
    }
    let pattern = re_text(&args[1], o.compile.utf)?;
    let re = re_compile(vm, pattern, &o.compile).ok()?;
    let compiled = re_pattern(vm, &re);
    Some(vec![args[0].clone(), compiled, Term::tuple(vec![args[2].clone(), clean, args[1].clone()])])
}

fn bif_re(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("version", 0) => Ok(Term::Bin(BinVal::from_bytes(b"10.48 2026-08-31".to_vec()))),
        ("compile", 1 | 2) => {
            // Invalid UTF-8 in a binary is an error in the pattern.
            let Some(o) = re_options(vm, args.get(1).unwrap_or(&Term::Nil)).filter(|o| !o.only_run) else { return Some(Err(vm.error_cause("badarg", "badopt"))) };
            let utf = o.compile.utf && !matches!(args[0], Term::Bin(_));
            let Some(pattern) = re_text(&args[0], utf) else { return Some(Err(vm.make_error("badarg"))) };
            let (tag, value) = match re_compile(vm, pattern.clone(), &o.compile) {
                Err(e) => ("error", e),
                Ok(_) if o.export => {
                    // Self-contained: importing compiles the source again.
                    let tag = Term::Atom(vm.intern("re_exported_pattern"));
                    let bin = |b: &[u8]| Term::Bin(BinVal::from_bytes(b.to_vec()));
                    ("ok", Term::tuple(vec![tag, bin(b"re-kylix"), bin(&pattern), args[1].clone(), bin(b"")]))
                }
                Ok(re) => ("ok", re_pattern(vm, &re)),
            };
            Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), value]))
        }
        ("import", 1) => {
            // Patterns exported by another VM hold their source too.
            let parts = match &args[0] { Term::Tuple(v) if v.len() == 5 && matches!(v[0], Term::Atom(a) if vm.atoms.get(a) == "re_exported_pattern") => Some((v[2].clone(), v[3].clone())), _ => None };
            let re = parts.and_then(|(source, options)| {
                let o = re_options(vm, &options)?;
                re_compile(vm, re_text(&source, false)?, &o.compile).ok()
            });
            match re { Some(re) => Ok(re_pattern(vm, &re)), None => Err(vm.make_error("badarg")) }
        }
        ("inspect", 2) => match (re_compiled(vm, &args[0]), &args[1]) {
            (Some(re), Term::Atom(a)) if vm.atoms.get(*a) == "namelist" => {
                let mut names: Vec<&String> = re.names.iter().map(|n| &n.0).collect();
                names.dedup();
                let names = names.into_iter().map(|n| Term::Bin(BinVal::from_bytes(re_name_bytes(&re, n)))).collect();
                Ok(Term::tuple(vec![args[1].clone(), Term::list(names)]))
            }
            _ => Err(vm.make_error("badarg")),
        },
        ("run", 2 | 3) | ("internal_run", 4) => match re_run(vm, args, true) {
            Ok(None) => fiber::long(vm, args, |vm, args| re_run(vm, args, false).map(|t| t.unwrap())),
            r => r.map(|t| t.unwrap()),
        },
        _ => return None,
    })
}

fn re_name_bytes(re: &regex::Regex, name: &str) -> Vec<u8> {
    if re.options.utf { name.as_bytes().to_vec() } else { name.chars().map(|c| c as u8).collect() }
}

/// `quick` is to try it with a short text and a few steps. None: it needs more.
fn re_run(vm: &mut Vm, args: &[Term], quick: bool) -> Result<Option<Term>, Exc> {
    if quick && !matches!(&args[0], Term::Bin(b) if b.bit_len() < 8 << 12) { return Ok(None); }
    let Some(o) = re_options(vm, args.get(2).unwrap_or(&Term::Nil)).filter(|o| !o.export) else { return Err(vm.error_cause("badarg", "badopt")) };
    let error = |vm: &mut Vm, reason: Term| Term::tuple(vec![Term::Atom(vm.intern("error")), reason]);
    let re = if let Term::Tuple(_) = &args[1] {
        match re_compiled(vm, &args[1]) {
            Some(_) if o.only_compile => return Err(vm.error_cause("badarg", "badopt")),
            Some(re) => re,
            None => return Err(vm.make_error("badarg")),
        }
    } else {
        let Some(pattern) = re_text(&args[1], o.compile.utf) else { return Err(vm.make_error("badarg")) };
        match re_compile(vm, pattern, &o.compile) {
            Ok(re) => re,
            Err(e) if o.report_errors => { let e = Term::tuple(vec![Term::Atom(vm.intern("compile")), e]); return Ok(Some(error(vm, e))); }
            Err(_) => return Err(vm.make_error("badarg")),
        }
    };
    let utf = re.options.utf;
    // A binary is read where it is: to look for many matches in one costs no copies.
    let subject: std::borrow::Cow<[u8]> = match &args[0] {
        Term::Bin(b) if b.bit_len() % 8 == 0 && (!utf || std::str::from_utf8(&b.aligned()).is_ok()) => b.aligned(),
        Term::Bin(_) => return Err(vm.make_error("badarg")),
        text => match re_text(text, utf) { Some(bytes) => bytes.into(), None => return Err(vm.make_error("badarg")) },
    };
    if o.offset > subject.len() || utf && subject.get(o.offset).is_some_and(|b| b & 0xc0 == 0x80) { return Err(vm.make_error("badarg")); }
    let mut options = o.run;
    let quick = quick && options.match_limit.is_none();
    if quick { options.match_limit = Some(5000); }
    let caps = match re.run(&subject, o.offset, options) {
        Ok(Some(caps)) => caps,
        Err(()) if quick => return Ok(None),
        Err(()) if o.report_errors => { let limit = Term::Atom(vm.intern("match_limit")); return Ok(Some(error(vm, limit))); }
        _ => return Ok(Some(Term::Atom(vm.intern("nomatch")))),
    };
    let matched = caps.iter().rposition(Option::is_some).unwrap_or(0) + 1;
    let by_name = |name: &str| {
        let mut groups = re.names.iter().filter(|(n, _)| n == name).map(|(_, i)| caps[*i]);
        groups.find(Option::is_some).flatten()
    };
    let what = o.capture.clone().unwrap_or(Term::Atom(vm.intern("all")));
    let picked: Vec<Option<(usize, usize)>> = if let Term::Atom(a) = what {
        match vm.atoms.get(a) {
            "all" => caps[..matched].to_vec(),
            "all_but_first" => caps[1..matched].to_vec(),
            "first" => vec![caps[0]],
            "none" => return Ok(Some(Term::Atom(vm.intern("match")))),
            "all_names" if re.names.is_empty() => return Ok(Some(Term::Atom(vm.intern("match")))),
            "all_names" => {
                let mut names: Vec<&String> = re.names.iter().map(|n| &n.0).collect();
                names.dedup();
                names.into_iter().map(|n| by_name(n)).collect()
            }
            _ => return Err(vm.error_cause("badarg", "badopt")),
        }
    } else {
        let mut picked = vec![];
        if matches!(what, Term::Nil) { return Ok(Some(Term::Atom(vm.intern("match")))); }
        for item in what.to_vec().unwrap_or(vec![Term::Float(0.0)]) {
            picked.push(match &item {
                Term::Int(n) if *n >= 0 => caps.get(*n as usize).copied().flatten(),
                Term::Atom(a) => by_name(vm.atoms.get(*a)),
                t => match term_to_utf8_string(t) { Ok(name) => by_name(&name), Err(()) => return Err(vm.error_cause("badarg", "badopt")) },
            });
        }
        picked
    };
    let captured = picked.into_iter().map(|c| match (o.kind, c) {
        (ReCapture::Index, Some((from, to))) => Term::tuple(vec![Term::int(from as i128), Term::int(to as i128 - from as i128)]),
        (ReCapture::Index, None) => Term::tuple(vec![Term::Int(-1), Term::Int(0)]),
        (kind, c) => {
            let text = c.map_or(&[][..], |(from, to)| &subject[from.min(to)..to]);
            if kind == ReCapture::Binary {
                match (&args[0], c) {
                    (Term::Bin(b), Some((from, _))) if text.len() > 64 => Term::Bin(b.part(from * 8, text.len() * 8)),
                    _ => Term::Bin(BinVal::from_bytes(text.to_vec())),
                }
            }
            else if utf { Term::string(&String::from_utf8_lossy(text)) }
            else { Term::text(text, Term::Nil) }
        }
    }).collect();
    Ok(Some(Term::tuple(vec![Term::Atom(vm.intern("match")), Term::list(captured)])))
}

fn bif_records(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("get_module", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::Atom(r.module)),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_name", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::Atom(r.name)),
            _ => Err(vm.make_error("badarg")),
        },
        ("get_field_names", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(Term::list(r.fields.keys().map(|&k| Term::Atom(k)).collect())),
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
        },
        ("is_exported", 1) => match &args[0] {
            Term::NativeRec(r) => Ok(b_atom(vm, r.exported)),
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
        },
        ("get", 2) => match (&args[0], &args[1]) {
            (Term::Atom(k), Term::NativeRec(r)) => match r.fields.get(k) {
                Some(v) => Ok(v.clone()),
                None => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(*k)]))),
            },
            _ => Err(vm.make_error("badarg")),
        },
        ("get_definition", 2) => Err(vm.make_error("badarg")),
        ("create", 4) => {
            if !matches!(args[3], Term::Map(_)) {
                return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]))));
            }
            if !matches!(args[2], Term::Map(_)) {
                return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[2].clone()]))));
            }
            match (&args[0], &args[1], &args[2]) {
                (Term::Atom(m), Term::Atom(n), Term::Map(fs)) => {
                    let mut fields = BTreeMap::new();
                    for (k, v) in fs.iter() {
                        match k.0 {
                            Term::Atom(ka) => { fields.insert(ka, v.clone()); }
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                    Ok(Term::NativeRec(Rc::new(NativeRecVal { module: *m, name: *n, exported: false, fields })))
                }
                _ => Err(vm.make_error("badarg")),
            }
        }
        ("update", 4) => match &args[0] {
            Term::NativeRec(r) => {
                if !matches!(args[3], Term::Map(_)) {
                    return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badmap")), args[3].clone()]))));
                }
                let mut fields = r.fields.clone();
                if let Term::Map(fs) = &args[3] {
                    for (k, v) in fs.iter() {
                        match k.0 {
                            Term::Atom(ka) if fields.contains_key(&ka) => { fields.insert(ka, v.clone()); }
                            Term::Atom(ka) => return Some(Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badkey")), Term::Atom(ka)])))),
                            _ => return Some(Err(vm.make_error("badarg"))),
                        }
                    }
                }
                Ok(Term::NativeRec(Rc::new(NativeRecVal { module: r.module, name: r.name, exported: r.exported, fields })))
            }
            other => Err(Exc::new(vm.intern("error"), Term::tuple(vec![Term::Atom(vm.intern("badrecord")), other.clone()]))),
        },
        _ => return None,
    })
}

/// The contexts of the applications, that are installed once and never change, and who is asking in the process that calls.
/// Only the module that loads the configuration installs, only the one that authenticates says who asks, and only the one of the
/// sessions gives another value to the session.
fn bif_context(vm: &mut Vm, idx: usize, f: &str, args: &[Term]) -> Result<Term, Exc> {
    let ok = Term::Atom(vm.intern("ok"));
    let writer = match f { "install" | "remove" => "kylix_config", "bind" | "unbind" => "kylix_flash", "bound" | "rebind" => "kylix_session", _ => "" };
    if !writer.is_empty() && vm.atoms.get(vm.modules[vm.procs[idx].mod_id].name) != writer { return Err(vm.make_error("not_allowed")); }
    match (f, args) {
        ("value", [app, name]) => {
            let what = Term::tuple(vec![app.clone(), name.clone()]);
            Err(vm.make_error_tuple("no_context", what))
        }
        ("install", [Term::Atom(app), values]) => {
            if vm.contexts.iter().any(|c| c.0 == *app) { return Err(vm.make_error("installed")); }
            let pair = |t: &Term| if let Term::Tuple(t) = t { if let [Term::Atom(name), v] = &t[..] { Some((*app, *name, v.clone())) } else { None } } else { None };
            let Some(new) = values.to_vec().and_then(|l| l.iter().map(pair).collect::<Option<Vec<_>>>()) else { return Err(vm.make_error("badarg")) };
            vm.contexts.extend(new);
            Ok(ok)
        }
        ("remove", [Term::Atom(app)]) => { vm.contexts.retain(|c| c.0 != *app); Ok(ok) }
        ("is_installed", [Term::Atom(app)]) => { let is = vm.contexts.iter().any(|c| c.0 == *app); Ok(b_atom(vm, is)) }
        ("principal", []) => { let what = Term::Atom(vm.intern("principal")); Err(vm.make_error_tuple("no_context", what)) }
        ("bind", [who, session]) => {
            vm.procs[idx].rare.principal = Some(who.clone());
            vm.procs[idx].rare.session = matches!(session, Term::Tuple(_)).then(|| session.clone());
            Ok(ok)
        }
        ("session" | "bound", []) => match &vm.procs[idx].rare.session {
            Some(both) if f == "bound" => Ok(both.clone()),
            Some(Term::Tuple(both)) => Ok(both[0].clone()),
            _ => { let what = Term::Atom(vm.intern("session")); Err(vm.make_error_tuple("no_context", what)) }
        },
        ("rebind", [session]) if vm.procs[idx].rare.session.is_some() => { vm.procs[idx].rare.session = Some(session.clone()); Ok(ok) }
        ("unbind", []) => {
            let session = vm.procs[idx].rare.session.clone();
            vm.procs[idx].rare.clear_principal();
            Ok(session.unwrap_or_else(|| Term::Atom(vm.intern("none"))))
        }
        _ => Err(vm.make_error("badarg")),
    }
}

fn bif_persistent_term(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("put", 2) => {
            vm.persistent_terms.insert(OrdTerm(args[0].clone()), args[1].clone());
            Ok(Term::Atom(vm.intern("ok")))
        }
        ("put_new", 2) => match vm.persistent_terms.get(&OrdTerm(args[0].clone())) {
            Some(old) if !term_eq_exact(old, &args[1]) => Err(vm.make_error("badarg")),
            _ => return bif_persistent_term(vm, "put", args),
        },
        ("get", 0) => {
            let items: Vec<Term> = vm.persistent_terms.iter()
                .map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()]))
                .collect();
            Ok(Term::list(items))
        }
        ("get", 1) => match vm.persistent_terms.get(&OrdTerm(args[0].clone())).cloned() {
            Some(v) => Ok(v),
            None => Err(vm.make_error("badarg")),
        },
        ("get", 2) => {
            Ok(vm.persistent_terms.get(&OrdTerm(args[0].clone())).cloned().unwrap_or_else(|| args[1].clone()))
        }
        ("erase", 1) => {
            let removed = vm.persistent_terms.remove(&OrdTerm(args[0].clone())).is_some();
            Ok(b_atom(vm, removed))
        }
        ("info", 0) => {
            let cnt = vm.persistent_terms.len() as i128;
            let mut m = TermMap::new();
            m.insert(OrdTerm(Term::Atom(vm.intern("count"))), Term::int(cnt));
            m.insert(OrdTerm(Term::Atom(vm.intern("memory"))), Term::int(cnt * 64));
            Ok(Term::Map(Rc::new(m)))
        }
        _ => return None,
    })
}

/// A float as Erlang writes it: digits on both sides of the point.
fn strict_float(s: &str) -> Option<f64> {
    let (mantissa, exponent) = s.split_once(['e', 'E']).unwrap_or((s, "0"));
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    let (whole, fraction) = mantissa.trim_start_matches(['+', '-']).split_once('.')?;
    let signs = mantissa.len() - mantissa.trim_start_matches(['+', '-']).len();
    let exponent = exponent.strip_prefix(['+', '-']).unwrap_or(exponent);
    if signs > 1 || !digits(whole) || !digits(fraction) || !digits(exponent) { return None; }
    s.parse().ok().filter(|f: &f64| f.is_finite())
}

/// The format of printf's %.*e.
fn scientific(x: f64, decimals: usize) -> String {
    let s = format!("{x:.decimals$e}");
    let (mantissa, exponent) = s.split_once('e').unwrap();
    let (sign, digits) = exponent.strip_prefix('-').map_or(('+', exponent), |d| ('-', d));
    format!("{mantissa}e{sign}{digits:0>2}")
}

/// The shortest text that reads back as the same float, in the shorter notation.
fn short_float(x: f64) -> String {
    let s = format!("{x:e}");
    let (mantissa, exponent) = s.split_once('e').unwrap();
    let scientific = format!("{mantissa}{}e{exponent}", if mantissa.contains('.') { "" } else { ".0" });
    let plain = format!("{x:?}");
    if x != 0.0 && (plain.contains('e') || plain.len() > scientific.len() || x.abs() >= 9007199254740992.0) { scientific } else { plain }
}

/// Options of float_to_list/2.
fn float_text(vm: &Vm, x: f64, options: &Term) -> Option<String> {
    let mut format = ("scientific", 20);
    let mut compact = false;
    for option in options.to_vec()? {
        match &option {
            Term::Atom(a) if vm.atoms.get(*a) == "compact" => compact = true,
            Term::Atom(a) if vm.atoms.get(*a) == "short" => format = ("short", 0),
            Term::Tuple(v) => match (&v[..], &v.first()) {
                ([Term::Atom(a), Term::Int(n)], _) => match (vm.atoms.get(*a), *n) {
                    ("decimals", 0..=253) => format = ("decimals", *n as usize),
                    ("scientific", 0..=249) => format = ("scientific", *n as usize),
                    _ => return None,
                },
                _ => return None,
            },
            _ => return None,
        }
    }
    Some(match format {
        ("short", _) => short_float(x),
        ("decimals", n) => {
            let mut s = format!("{x:.n$}");
            // Unlike printf, exact halves are rounded away from zero.
            let exact = format!("{x:.1100}");
            let cut = exact.find('.').unwrap() + 1 + n;
            if exact[cut..].trim_end_matches('0') == "5" { s = format!("{:.n$}", f64::from_bits(x.to_bits() + 1)); }
            if compact && n > 0 {
                let kept = s.trim_end_matches('0');
                if kept.ends_with('.') { format!("{kept}0") } else { kept.to_string() }
            } else { s }
        }
        (_, n) => scientific(x, n),
    })
}

fn mix(mut a: u32, mut b: u32, mut c: u32) -> (u32, u32, u32) {
    for (x, y, z) in [(13, 8, 13), (12, 16, 5), (3, 10, 15)] {
        a = a.wrapping_sub(b).wrapping_sub(c) ^ (c >> x);
        b = b.wrapping_sub(c).wrapping_sub(a) ^ (a << y);
        c = c.wrapping_sub(a).wrapping_sub(b) ^ (b >> z);
    }
    (a, b, c)
}

/// The n-th constant of erl_term_hashing.c, a multiple of the golden ratio.
const fn hconst(n: u32) -> u32 { 0x9e37_79b9u32.wrapping_mul(n) }

fn hash_words(hash: u32, x: u32, y: u32, constant: u32) -> u32 {
    mix(constant.wrapping_add(x), constant.wrapping_add(y), hash).2
}

fn hash_block(bytes: &[u8], seed: u32) -> u32 {
    let (mut a, mut b, mut c) = (hconst(1), hconst(1), seed);
    let word = |k: &[u8]| (0..4).fold(0u32, |w, i| w | (*k.get(i).unwrap_or(&0) as u32) << (8 * i));
    let chunks = bytes.chunks_exact(12);
    let rest = chunks.remainder();
    for k in chunks {
        (a, b, c) = mix(a.wrapping_add(word(k)), b.wrapping_add(word(&k[4..])), c.wrapping_add(word(&k[8..])));
    }
    // The first byte of c is reserved for the length.
    let part = |from: usize| word(rest.get(from..).unwrap_or(&[]));
    mix(a.wrapping_add(part(0)), b.wrapping_add(part(4)), c.wrapping_add(bytes.len() as u32).wrapping_add(part(8) << 8)).2
}

fn hash_atom(atoms: &AtomTable, a: AtomId) -> u32 {
    let mut h = 0u32;
    let mut add = |b: u8| {
        h = (h << 4).wrapping_add(b as u32);
        let high = h & 0xf000_0000;
        h ^= high | (high >> 24);
    };
    for c in atoms.get(a).chars() {
        if (c as u32) < 256 { add(c as u8); } else { c.encode_utf8(&mut [0; 4]).bytes().for_each(&mut add); }
    }
    h
}

/// Sign and magnitude of an integer, in 64-bit digits.
fn hash_digits(t: &Term) -> (bool, Vec<u64>) {
    let n = t.as_bigint().unwrap();
    let digits = n.limbs.chunks(2).map(|l| l[0] as u64 | (*l.get(1).unwrap_or(&0) as u64) << 32).collect::<Vec<_>>();
    (n.neg, if digits.is_empty() { vec![0] } else { digits })
}

/// The bytes of a bitstring and the value and size of the bits after them.
fn hash_bits(b: &BinVal) -> (Vec<u8>, u32, u32) {
    let (mut bytes, bits) = (b.to_bytes_aligned(), b.bit_len() as u32 % 8);
    let last = if bits > 0 { bytes.pop().unwrap() as u32 >> (8 - bits) } else { 0 };
    (bytes, last, bits)
}

/// erlang:phash2/1 (make_hash2): files of dets and mnesia depend on it.
fn phash2(atoms: &AtomTable, t: &Term) -> u32 {
    // The terms are parts of `t`, without a reference of their own.
    enum Todo { Term(std::mem::ManuallyDrop<Term>), Pair, MapEnd(u32, u32) }
    let (mut hash, mut pairs, mut todo) = (0u32, 0u32, vec![Todo::Term(t.shallow())]);
    while let Some(next) = todo.pop() {
        let t = match next {
            Todo::Term(t) => t,
            Todo::Pair => { pairs ^= std::mem::take(&mut hash); continue; }
            Todo::MapEnd(outer, outer_pairs) => { (hash, pairs) = (hash_words(outer, pairs, 0, hconst(19)), outer_pairs); continue; }
        };
        let t = &*t;
        match t {
            Term::Cons(_) => {
                // Bytes are taken four at a time.
                let (mut l, mut word, mut count) = (t.cells(), 0u32, 0);
                let other = loop {
                    let Some(x) = l.next() else { break None };
                    let Term::Int(b @ 0..=255) = *x else { break Some(x) };
                    (word, count) = (word << 8 | b as u32, count + 1);
                    if count == 4 { hash = hash_words(hash, word, 0, hconst(4)); (word, count) = (0, 0); }
                };
                if count > 0 { hash = hash_words(hash, word, 0, hconst(4)); }
                todo.push(Todo::Term(l.rest().shallow()));
                todo.extend(other.map(|x| Todo::Term(x.shallow())));
            }
            Term::Tuple(v) => {
                hash = hash_words(hash, v.len() as u32, 0, hconst(9));
                todo.extend(v.iter().rev().map(|t| Todo::Term(t.shallow())));
            }
            Term::NativeRec(r) => {
                hash = hash_words(hash, r.fields.len() as u32, hash_atom(atoms, r.name), hconst(23));
                todo.extend(r.fields.values().rev().map(|t| Todo::Term(t.shallow())));
            }
            Term::Map(m) => {
                hash = hash_words(hash, m.len() as u32, 0, hconst(16));
                if m.is_empty() { continue; }
                todo.push(Todo::MapEnd(hash, pairs));
                (hash, pairs) = (0, 0);
                for (k, v) in m.iter() { todo.extend([Todo::Pair, Todo::Term(v.shallow()), Todo::Term(k.0.shallow())]); }
            }
            Term::Fun(f) => match &**f {
                FunVal::Local { module, entry_label, env, .. } => {
                    hash = hash_words(hash, env.len() as u32, hash_atom(atoms, *module), hconst(1));
                    hash = hash_words(hash, *entry_label as u32, 0, hconst(1));
                    todo.extend(env.iter().rev().map(|t| Todo::Term(t.shallow())));
                }
                FunVal::Unknown { module, index, env, .. } => {
                    hash = hash_words(hash, env.len() as u32, hash_atom(atoms, *module), hconst(1));
                    hash = hash_words(hash, *index as u32, 0, hconst(1));
                    todo.extend(env.iter().rev().map(|t| Todo::Term(t.shallow())));
                }
                FunVal::Export { module, func, arity } => {
                    hash = hash_words(hash, *arity as u32, hash_atom(atoms, *module), hconst(1));
                    hash = hash_words(hash, hash_atom(atoms, *func), 0, hconst(14));
                }
            },
            Term::Bin(b) => {
                let (bytes, last, bits) = hash_bits(b);
                hash = hash.wrapping_add(hconst(13));
                if b.bit_len() > 0 { hash = hash_block(&bytes, hash); }
                if bits > 0 { hash = hash_words(hash, bits, last, hconst(15)); }
            }
            Term::Int(n) if (-(1 << 27)..1 << 27).contains(n) => {
                if *n < 0 { hash = hash_words(hash, -*n as u32, 0, hconst(1)); }
                hash = hash_words(hash, *n as u32, 0, hconst(1));
            }
            Term::Int(_) | Term::BigInt(_) => {
                let (negative, digits) = hash_digits(t);
                for d in digits { hash = hash_words(hash, d as u32, (d >> 32) as u32, hconst(if negative { 10 } else { 11 })); }
            }
            Term::Float(x) => {
                let bits = if *x == 0.0 { 0 } else { x.to_bits() };
                hash = hash_words(hash, (bits >> 32) as u32, bits as u32, hconst(12));
            }
            Term::Atom(a) => {
                let h = hash_atom(atoms, *a);
                hash = if hash == 0 { h } else { hash_words(hash, h, 0, hconst(3)) };
            }
            Term::Nil => hash = if hash == 0 { 3_468_870_702 } else { hash_words(hash, 2, 0, hconst(2)) },
            Term::Ref(_) | Term::Handle(_) => hash = hash_words(hash, t.ref_id().unwrap() as u32, 0, hconst(7)),
            Term::Pid(n) => hash = hash_words(hash, *n as u32, 0, hconst(5)),
            Term::Port(n) => hash = hash_words(hash, *n as u32, (*n >> 32) as u32, hconst(6)),
            Term::CatchTag { .. } | Term::MatchCtx(_) => {}
        }
    }
    hash
}

/// erlang:phash/2 without the range (make_hash).
fn phash(atoms: &AtomTable, t: &Term) -> u32 {
    const P: [u32; 15] = [268440163, 268439161, 268435459, 268436141, 268438633, 268437017, 268438039, 268437511,
        268439627, 268440479, 268440577, 268440581, 268440593, 268440611, 268440629];
    enum Todo { Term(std::mem::ManuallyDrop<Term>), Tail(std::mem::ManuallyDrop<Term>), End(u32, u32) }
    let (mut hash, mut todo) = (0u32, vec![Todo::Term(t.shallow())]);
    let step = |hash: u32, prime: usize, add: u32| hash.wrapping_mul(P[prime - 1]).wrapping_add(add);
    let bytes = |hash: u32, prime: usize, n: u32| n.to_le_bytes().iter().fold(hash, |h, b| step(h, prime, *b as u32));
    while let Some(next) = todo.pop() {
        let t = match next {
            Todo::Term(t) => t,
            Todo::Tail(t) if matches!(*t, Term::Cons(_)) => t,
            Todo::Tail(t) => { todo.push(Todo::End(P[7], 0)); t }
            Todo::End(prime, add) => { hash = hash.wrapping_mul(prime).wrapping_add(add); continue; }
        };
        let t = &*t;
        match t {
            Term::Nil => hash = step(hash, 3, 1),
            Term::Atom(a) => hash = step(hash, 1, hash_atom(atoms, *a)),
            Term::Int(_) | Term::BigInt(_) => {
                let (negative, digits) = hash_digits(t);
                for (i, d) in digits.iter().enumerate() {
                    hash = bytes(hash, 2, *d as u32);
                    if i + 1 < digits.len() || d >> 32 != 0 { hash = bytes(hash, 2, (d >> 32) as u32); }
                }
                hash = step(hash, if negative { 4 } else { 3 }, 0);
            }
            Term::Bin(b) => {
                let (whole, last, bits) = hash_bits(b);
                for b in &whole { hash = step(hash, 1, *b as u32); }
                if bits > 0 { hash = step(step(hash, 1, last), 12, bits); }
                hash = step(hash, 4, whole.len() as u32);
            }
            Term::Float(x) => {
                let b = if *x == 0.0 { 0 } else { x.to_bits() };
                hash = step(hash, 6, b as u32 ^ (b >> 32) as u32);
            }
            Term::Cons(_) => {
                let mut l = t.cells();
                let other = loop {
                    let Some(x) = l.next() else { break None };
                    let Term::Int(b @ 0..=255) = *x else { break Some(x) };
                    hash = step(hash, 2, b as u32);
                };
                todo.push(Todo::Tail(l.rest().shallow()));
                todo.extend(other.map(|x| Todo::Term(x.shallow())));
            }
            Term::Tuple(v) => {
                todo.push(Todo::End(P[8], v.len() as u32));
                todo.extend(v.iter().rev().map(|t| Todo::Term(t.shallow())));
            }
            Term::NativeRec(r) => {
                todo.push(Todo::End(P[14], r.fields.len() as u32));
                todo.extend(r.fields.values().rev().map(|t| Todo::Term(t.shallow())));
            }
            Term::Map(_) => hash = step(hash, 13, P[13]).wrapping_add(phash2(atoms, t)),
            Term::Fun(f) => match &**f {
                FunVal::Local { module, entry_label, env, .. } => {
                    hash = step(step(hash, 10, env.len() as u32), 1, hash_atom(atoms, *module));
                    hash = step(step(hash, 2, *entry_label as u32), 2, 0);
                    todo.extend(env.iter().rev().map(|t| Todo::Term(t.shallow())));
                }
                FunVal::Unknown { module, index, env, .. } => {
                    hash = step(step(hash, 10, env.len() as u32), 1, hash_atom(atoms, *module));
                    hash = step(step(hash, 2, *index as u32), 2, 0);
                    todo.extend(env.iter().rev().map(|t| Todo::Term(t.shallow())));
                }
                FunVal::Export { module, func, arity } =>
                    hash = step(step(step(hash, 11, *arity as u32), 1, hash_atom(atoms, *module)), 1, hash_atom(atoms, *func)),
            },
            Term::Pid(n) => hash = step(bytes(hash, 5, *n as u32), 6, 0),
            Term::Handle(h) => hash = step(bytes(hash, 9, h.id as u32), 10, 0),
            Term::Port(n) | Term::Ref(n) => hash = step(bytes(hash, 9, *n as u32), 10, 0),
            Term::CatchTag { .. } | Term::MatchCtx(_) => {}
        }
    }
    hash
}

fn crc32(crc: u32, bytes: &[u8]) -> u32 {
    const TABLE: [u32; 256] = {
        let mut table = [0; 256];
        let mut n = 0;
        while n < 256 {
            let (mut c, mut k) = (n as u32, 0);
            while k < 8 { c = if c & 1 == 1 { c >> 1 ^ 0xedb88320 } else { c >> 1 }; k += 1; }
            table[n] = c;
            n += 1;
        }
        table
    };
    !bytes.iter().fold(!crc, |crc, b| crc >> 8 ^ TABLE[(crc as u8 ^ b) as usize])
}

/// Advance a CRC over `len` zero bytes: multiply by x^(8 len) modulo the polynomial.
fn crc32_shift(crc: u32, mut len: u64) -> u32 {
    let times = |a: u32, mut b: u32| {
        let mut p = 0;
        for i in (0..32).rev() {
            if a >> i & 1 == 1 { p ^= b; }
            b = if b & 1 == 1 { b >> 1 ^ 0xedb88320 } else { b >> 1 };
        }
        p
    };
    // 0x80000000 is 1 and 0x00800000 is x^8.
    let (mut result, mut power) = (crc, 0x0080_0000);
    while len > 0 {
        if len & 1 == 1 { result = times(power, result); }
        power = times(power, power);
        len >>= 1;
    }
    result
}

fn adler32(adler: u32, bytes: &[u8]) -> u32 {
    let (mut a, mut b) = (adler & 0xffff, adler >> 16);
    // The largest number of bytes before the sums can overflow.
    for part in bytes.chunks(5552) {
        for x in part { a += *x as u32; b += a; }
        (a, b) = (a % 65521, b % 65521);
    }
    b << 16 | a
}

/// What erlang:memory/0 tells. The parts of `system` are known, and the rest is of the processes: they
/// share terms, so there is no exact number for each one.
fn memory(vm: &Vm) -> [(&'static str, usize); 9] {
    let (atom, atom_used) = vm.atoms.memory();
    let code = vm.modules.iter().map(|m| m.memory()).sum::<usize>();
    let (binary, ets) = (SHARED_BYTES.get(), ets::memory(vm));
    let system = atom + code + binary + ets;
    let total = crate::memory::taken().max(system);
    [("total", total), ("processes", total - system), ("processes_used", total - system), ("system", system),
     ("atom", atom), ("atom_used", atom_used), ("binary", binary), ("code", code), ("ets", ets)]
}

/// The words that a process has. Terms with parts in common may be seen many times, so it ends after some.
fn process_words(p: &Process) -> usize {
    const MOST: usize = 1 << 18;
    let roots = p.x.iter().chain(&p.y_stack).chain(&p.mailbox).chain(p.dict.iter().flat_map(|(k, v)| [&k.0, v]));
    let own = std::mem::size_of::<Process>() + p.frames.capacity() * std::mem::size_of::<Frame>()
        + (p.x.capacity() + p.y_stack.capacity() + p.mailbox.capacity()) * std::mem::size_of::<Term>();
    own / 8 + words_within(roots.filter(|t| !t.is_plain()).cloned().collect(), MOST)
}

/// Heap words of a term.
fn term_words(t: &Term) -> usize { words_within(vec![t.clone()], usize::MAX) }

/// Heap words of a term, counting shared heap subterms (maps, tuples, funs, bigints, handles) once.
fn term_words_shared(root: &Term) -> usize {
    let mut seen: std::collections::HashSet<usize> = std::collections::HashSet::new();
    let mut pending = vec![root.clone()];
    let mut words = 0usize;
    while let Some(t) = pending.pop() {
        words += match &t {
            Term::Int(n) if (-(1i128 << 59)..1 << 59).contains(&(*n as i128)) => 0,
            Term::Int(_) => 2,
            Term::Float(_) => 2,
            Term::Cons(_) => {
                let (mut n, mut l) = (0, t.cells());
                for x in &mut l { n += 2; if !x.is_plain() { pending.push((*x).clone()); } }
                pending.push(l.rest().clone());
                n
            }
            Term::Tuple(v) => {
                if v.is_empty() || !seen.insert(v.as_ptr() as usize) { 0 } else {
                    pending.extend(v.iter().cloned());
                    v.len() + 1
                }
            }
            Term::Map(m) => {
                if !seen.insert(Rc::as_ptr(m) as usize) { 0 } else {
                    for (k, v) in m.iter() {
                        if !k.0.is_plain() { pending.push(k.0.clone()); }
                        if !v.is_plain() { pending.push(v.clone()); }
                    }
                    if m.len() <= 32 { 4 + 2 * m.len() - (m.is_empty() as usize) } else { 2 + 3 * m.len() }
                }
            }
            Term::Bin(b) => if b.bit_len() <= 512 { 2 + b.bit_len().div_ceil(64) } else { 8 },
            Term::Ref(_) => 3,
            Term::Handle(h) => if seen.insert(Rc::as_ptr(h) as usize) { 3 } else { 0 },
            Term::Fun(f) => if seen.insert(Rc::as_ptr(f) as usize) { 3 } else { 0 },
            Term::BigInt(b) => if seen.insert(Rc::as_ptr(b) as usize) { 4 } else { 0 },
            _ => 0,
        };
    }
    words
}

/// Heap words of some terms, until there are `most`.
fn words_within(mut pending: Vec<Term>, most: usize) -> usize {
    let mut words = 0;
    while let Some(t) = pending.pop() {
        if words >= most { break; }
        words += match &t {
            Term::Int(n) if (-(1i128 << 59)..1 << 59).contains(&(*n as i128)) => 0,
            Term::Int(_) => 2,
            Term::Float(_) => 2,
            Term::Cons(_) => {
                let (mut n, mut l) = (0, t.cells());
                for x in &mut l { n += 2; if words + n >= most { return most; } if !x.is_plain() { pending.push((*x).clone()); } }
                pending.push(l.rest().clone());
                n
            }
            Term::Tuple(v) => { pending.extend(v.iter().cloned()); if v.is_empty() { 0 } else { v.len() + 1 } }
            Term::Map(m) => {
                for (k, v) in m.iter() { pending.push(k.0.clone()); pending.push(v.clone()); }
                // Small maps have a tuple of keys and an array of values.
                if m.len() <= 32 { 4 + 2 * m.len() - (m.is_empty() as usize) } else { 2 + 3 * m.len() }
            }
            Term::Bin(b) => if b.bit_len() <= 512 { 2 + b.bit_len().div_ceil(64) } else { 8 },
            Term::Ref(_) | Term::Handle(_) => 3,
            Term::Fun(_) => 3,
            Term::BigInt(_) => 4,
            _ => 0,
        };
    }
    words
}

fn term_type(t: &Term) -> &'static str {
    match t {
        Term::Int(n) if (-(1i128 << 59)..1 << 59).contains(&(*n as i128)) => "fixnum",
        Term::Int(_) | Term::BigInt(_) => "bignum",
        Term::Float(_) => "hfloat",
        Term::Atom(_) => "atom",
        Term::Nil => "nil",
        Term::Cons(_) => "list",
        Term::Tuple(_) => "tuple",
        Term::Bin(b) => if b.bit_len() <= 512 { "heap_binary" } else { "sub_binary" },
        Term::Map(m) => if m.len() <= 32 { "flatmap" } else { "hashmap" },
        Term::Pid(_) => "pid",
        Term::Port(_) => "port",
        Term::Ref(_) | Term::Handle(_) => "reference",
        Term::Fun(f) => if matches!(**f, FunVal::Export { .. }) { "export" } else { "fun" },
        #[allow(unreachable_patterns)]
        _ => "tuple",
    }
}

/// BIFs of the erlang module that are seldom used.
fn bif_erlang_rest(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let me = vm.procs[proc_idx].pid;
    let bytes = |t: &Term| { let mut out = vec![]; collect_iolist(t, &mut out).ok().map(|_| out) };
    let word = |t: &Term| if let Term::Int(n) = t { u32::try_from(*n).ok() } else { None };
    let number = |t: &Term| t.as_i128().and_then(|n| u64::try_from(n).ok());
    let text = |t: &Term| term_to_utf8_string(t).ok();
    // Badarg unless every option is known.
    let options = |vm: &Vm, t: &Term, known: &[&str]| t.to_vec()?.iter().map(|o| match o {
        Term::Atom(a) => known.iter().find(|k| **k == vm.atoms.get(*a)).map(|k| k.to_string()),
        Term::Tuple(v) => match v.first() { Some(Term::Atom(a)) => known.iter().find(|k| **k == vm.atoms.get(*a)).map(|k| k.to_string()), _ => None },
        _ => None,
    }).collect::<Option<Vec<String>>>();
    let alive = |vm: &Vm, t: &Term| match t {
        Term::Pid(p) => vm.pid_to_idx.get(p).copied().filter(|i| !matches!(vm.procs[*i].state, ProcState::Exited(_))),
        _ => None,
    };
    let int = |n: u32| Term::int(n as i128);
    let yes = b_atom(vm, true);
    let answer: Option<Term> = match (f, args) {
        ("adler32", [t]) => bytes(t).map(|b| int(adler32(1, &b))),
        ("adler32", [a, t]) => word(a).zip(bytes(t)).map(|(a, b)| int(adler32(a, &b))),
        ("adler32_combine", [a, b, n]) => word(a).zip(word(b)).zip(number(n)).map(|((a, b), n)| {
            let (m, n) = (65521u64, n % 65521);
            let (a1, a2, b1, b2) = ((a & 0xffff) as u64, (b & 0xffff) as u64, (a >> 16) as u64, (b >> 16) as u64);
            let low = (a1 + a2 + m - 1) % m;
            let high = (n * a1 + b1 + b2 + m - n) % m;
            int((high << 16 | low) as u32)
        }),
        ("crc32", [t]) => bytes(t).map(|b| int(crc32(0, &b))),
        ("crc32", [a, t]) => word(a).zip(bytes(t)).map(|(a, b)| int(crc32(a, &b))),
        ("crc32_combine", [a, b, n]) => word(a).zip(word(b)).zip(number(n)).map(|((a, b), n)| int(crc32_shift(a, n) ^ b)),
        ("append", [_, _]) => return bif_erlang(vm, proc_idx, "++", args),
        ("subtract", [_, _]) => return bif_erlang(vm, proc_idx, "--", args),
        ("binary_to_float", [Term::Bin(b)]) if b.bit_len() % 8 == 0 =>
            std::str::from_utf8(&b.aligned()).ok().and_then(strict_float).map(Term::Float),
        ("bitstring_to_list", [Term::Bin(b)]) => {
            let whole = b.bit_len() / 8;
            let data = b.aligned();
            let mut items: Vec<Term> = data[..whole].iter().map(|b| Term::int(*b as i128)).collect();
            if b.bit_len() % 8 > 0 {
                items.push(Term::Bin(BinVal::new(vec![data[whole]], b.bit_len() % 8)));
            }
            Some(Term::list(items))
        }
        ("bump_reductions", [Term::Int(n)]) if *n > 0 => Some(yes),
        ("insert_element", [Term::Int(i), Term::Tuple(v), t]) if (1..=v.len() as i128 + 1).contains(&(*i as i128)) => {
            let mut v = v.to_vec();
            v.insert(*i as usize - 1, t.clone());
            Some(Term::tuple(v))
        }
        ("make_tuple", [Term::Int(n), default, init]) if (0..1 << 24).contains(n) => {
            let mut v = vec![default.clone(); *n as usize];
            let filled = init.to_vec().and_then(|items| items.into_iter().try_for_each(|item| {
                let Term::Tuple(pair) = &item else { return None };
                let [Term::Int(i), value] = &pair[..] else { return None };
                *v.get_mut(usize::try_from(*i).ok()?.checked_sub(1)?)? = value.clone();
                Some(())
            }));
            filled.map(|_| Term::tuple(v))
        }
        ("is_builtin", [Term::Atom(m), Term::Atom(f), Term::Int(a)]) => {
            // Those of erlang are the ones that the module declares.
            let own = matches!(vm.atoms.get(*m), "erlang" | "erts_internal" | "persistent_term" | "atomics") && vm.resolve_export(*m, *f, *a as usize).is_some();
            Some(b_atom(vm, own || otp_native::is_native(vm.atoms.get(*m), vm.atoms.get(*f), *a as usize)))
        }
        ("list_to_ref", [t]) => text(t).and_then(|s| s.strip_prefix("#Ref<0.0.0.")?.strip_suffix('>')?.parse().ok()).map(Term::Ref),
        ("list_to_port", [t]) => text(t).and_then(|s| s.strip_prefix("#Port<0.")?.strip_suffix('>')?.parse().ok()).map(Term::Port),
        // The context of an unfinished digest is the data so far.
        ("md5_init", []) => Some(Term::Bin(BinVal::from_bytes(b"md5:".to_vec()))),
        ("md5_update", [c, t]) => bytes(c).filter(|c| c.starts_with(b"md5:")).zip(bytes(t)).map(|(c, t)| Term::Bin(BinVal::from_bytes([c, t].concat()))),
        ("md5_final", [c]) => bytes(c).and_then(|c| Some(Term::Bin(BinVal::from_bytes(md5_bytes(c.strip_prefix(b"md5:")?).to_vec())))),
        ("match_spec_test", [t, spec, Term::Atom(kind)]) => {
            let table = vm.atoms.get(*kind) == "table";
            if spec.to_vec().is_none_or(|s| s.is_empty()) {
                let e = Term::Atom(vm.intern("error"));
                let why = Term::tuple(vec![e.clone(), Term::string("Match programs are not in a list.")]);
                return Some(Ok(Term::tuple(vec![e, Term::list(vec![why])])));
            }
            if !table && t.to_vec().is_none() || table && !matches!(t, Term::Tuple(_)) { return Some(Err(vm.make_error("badarg"))); }
            let Ok(result) = ets::test_spec(vm, proc_idx, t, spec) else {
                let e = Term::Atom(vm.intern("error"));
                let why = Term::tuple(vec![e.clone(), Term::string("Invalid match specification")]);
                return Some(Ok(Term::tuple(vec![e, Term::list(vec![why])])));
            };
            let result = result.unwrap_or_else(|| b_atom(vm, false));
            Some(Term::tuple(vec![Term::Atom(vm.intern("ok")), result, Term::Nil, Term::Nil]))
        }
        ("suspend_process", [t, rest @ ..]) if rest.len() < 2 => {
            let known = rest.first().map_or(Some(vec![]), |o| options(vm, o, &["unless_suspending", "asynchronous"]));
            match (alive(vm, t).filter(|i| *i != proc_idx), known) {
                (Some(i), Some(o)) => {
                    let p = &mut vm.procs[i];
                    let again = p.rare.suspended > 0 && o.iter().any(|o| o == "unless_suspending");
                    if !again { p.rare.suspended += 1; }
                    Some(b_atom(vm, !again))
                }
                _ => None,
            }
        }
        ("resume_process", [t]) => alive(vm, t).filter(|i| vm.procs[*i].rare.suspended > 0).map(|i| {
            vm.procs[i].rare.suspended -= 1;
            if vm.procs[i].rare.suspended == 0 && matches!(vm.procs[i].state, ProcState::Runnable) { vm.resume(i); }
            yes
        }),
        // Tokens cannot be set, so there is never one.
        ("seq_trace", [_, value]) => match (value, is_true(&vm.atoms, value)) {
            (Term::Nil, _) | (_, Some(false)) => Some(Term::Nil),
            _ => return Some(Err(vm.make_error("notsup"))),
        },
        ("seq_trace_info", [_]) => Some(Term::Nil),
        ("seq_trace_print", [_] | [_, _]) => Some(b_atom(vm, false)),
        // The settings are kept, but no event is ever reported.
        ("system_monitor", []) => Some(vm.system_monitor.clone().unwrap_or(Term::Atom(vm.intern("undefined")))),
        ("system_monitor", [Term::Tuple(v)]) if v.len() == 2 => return bif_erlang_rest(vm, proc_idx, f, v),
        ("system_monitor", [Term::Atom(a)]) if vm.atoms.get(*a) == "undefined" => {
            let old = vm.system_monitor.take();
            Some(old.unwrap_or(args[0].clone()))
        }
        ("system_monitor", [pid, list]) => {
            let known = options(vm, list, &["long_gc", "long_message_queue", "long_schedule", "large_heap", "busy_port", "busy_dist_port"]);
            if alive(vm, pid).is_none() || known.is_none() { return Some(Err(vm.make_error("badarg"))); }
            let undefined = Term::Atom(vm.intern("undefined"));
            Some(vm.system_monitor.replace(Term::tuple(args.to_vec())).unwrap_or(undefined))
        }
        ("system_profile", [] | [_, _]) => Some(Term::Atom(vm.intern("undefined"))),
        ("spawn_request_abandon", [Term::Ref(_)]) => Some(b_atom(vm, false)),
        ("link" | "exit", [rest @ .., list]) if rest.len() == if f == "link" { 1 } else { 2 } => {
            if options(vm, list, &["priority"]).is_none() { return Some(Err(vm.make_error("badarg"))); }
            return bif_erlang(vm, proc_idx, f, rest);
        }
        ("exit_signal", [_, _]) => return bif_erlang(vm, proc_idx, "exit", args),
        ("exit_signal", [_, _, _]) => return bif_erlang_rest(vm, proc_idx, "exit", args),
        ("trace_delivered", [_]) => {
            let id = vm.next_ref;
            vm.next_ref += 1;
            let msg = Term::tuple(vec![Term::Atom(vm.intern("trace_delivered")), args[0].clone(), Term::Ref(id)]);
            let _ = vm.send_msg(&Term::Pid(me), msg);
            Some(Term::Ref(id))
        }
        ("processes_iterator", []) => Some(Term::tuple(vec![Term::Int(0), Term::Nil])),
        ("processes_next", [Term::Tuple(v)]) if v.len() == 2 => match (&v[0], &v[1]) {
            (Term::Int(0), Term::Nil) => {
                let all = bif_erlang(vm, proc_idx, "processes", &[])?;
                return Some(all.and_then(|all| bif_erlang_rest(vm, proc_idx, f, &[Term::tuple(vec![Term::Int(1), all])]).unwrap()));
            }
            (Term::Int(_), Term::Nil) => Some(Term::Atom(vm.intern("none"))),
            (Term::Int(n), Term::Cons(c)) => Some(Term::tuple(vec![c.head(), Term::tuple(vec![Term::Int(*n), c.tail()])])),
            _ => None,
        },
        ("process_flag", [t, Term::Atom(a), Term::Int(n)]) if vm.atoms.get(*a) == "save_calls" && (0..=10000).contains(n) => alive(vm, t).map(|_| Term::Int(0)),
        ("garbage_collect", [Term::Pid(_)]) => { let is = alive(vm, &args[0]).is_some(); Some(b_atom(vm, is)) }
        ("now", []) => {
            let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_micros());
            vm.last_now = now.max(vm.last_now + 1);
            let us = vm.last_now as i128;
            Some(Term::tuple(vec![Term::int(us / 1_000_000_000_000), Term::int(us / 1_000_000 % 1_000_000), Term::int(us % 1_000_000)]))
        }
        ("binary_to_float" | "bitstring_to_list" | "garbage_collect" | "now" | "system_monitor" | "spawn_request_abandon" | "processes_next", [_])
        | ("bump_reductions", [_]) | ("insert_element" | "make_tuple" | "is_builtin" | "match_spec_test" | "hibernate" | "process_flag", [_, _, _]) => None,
        _ => return None,
    };
    Some(answer.ok_or_else(|| vm.make_error("badarg")))
}

/// atomics and counters, two views of an array of 64-bit integers.
fn bif_atomics(vm: &mut Vm, module: &str, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    let ok = Term::Atom(vm.intern("ok"));
    let counters = module == "counters";
    if (f, args.len()) == ("new", 2) {
        let mut signed = true;
        let known = if counters { args[1].to_vec().is_some_and(|l| l.iter().all(|o| matches!(o, Term::Atom(a) if matches!(vm.atoms.get(*a), "atomics" | "write_concurrency")))) }
            else { options(vm, &args[1], &mut [("signed", &mut signed)]) };
        let mut array = vec![];
        return Some(match args[0] {
            Term::Int(n) if known && n > 0 => if n < 1 << 32 && array.try_reserve_exact(n as usize).is_ok() {
                array.resize(n as usize, 0);
                Ok(vm.make_handle(Resource::Atomics(RefCell::new(array), signed)))
            } else { Err(vm.make_error("system_limit")) },
            _ => Err(vm.make_error("badarg")),
        });
    }
    let known = match args.len() {
        1 => f == "info",
        2 => f == "get",
        3 => matches!(f, "put" | "add" | "sub") || !counters && matches!(f, "add_get" | "sub_get" | "exchange"),
        4 => !counters && f == "compare_exchange",
        _ => false,
    };
    if !known { return None; }
    let Term::Handle(handle) = &args[0] else { return Some(Err(vm.make_error("badarg"))) };
    let Resource::Atomics(array, signed) = &handle.resource else { return Some(Err(vm.make_error("badarg"))) };
    let (mut array, signed) = (array.borrow_mut(), *signed);
    let show = |n: i64| Term::int(if signed { n as i128 } else { n as u64 as i128 });
    if f == "info" {
        let size = array.len() as i128;
        let (max, min) = if signed { (i64::MAX as i128, i64::MIN as i128) } else { (u64::MAX as i128, 0) };
        let mut pairs = vec![("size", size), ("memory", size * 8 + 40)];
        if !counters { pairs.extend([("max", max), ("min", min)]); }
        return Some(Ok(Term::Map(Rc::new(pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), Term::int(v))).collect()))));
    }
    let slot = if let Term::Int(i) = args[1] { usize::try_from(i).ok().and_then(|i| array.get_mut(i.checked_sub(1)?)) } else { None };
    // Unsigned values are stored with the same bits. To add or subtract, both kinds are taken.
    let sum = matches!(f, "add" | "sub" | "add_get" | "sub_get");
    let value = |t: &Term| match t {
        Term::Int(n) if signed || sum || *n >= 0 => Some(*n),
        Term::BigInt(b) if !signed || sum => b.to_i128().and_then(|n| u64::try_from(n).ok()).map(|n| n as i64),
        _ => None,
    };
    let operands: Option<Vec<i64>> = args[2..].iter().map(value).collect();
    let (Some(slot), Some(operands)) = (slot, operands) else { return Some(Err(vm.make_error("badarg"))) };
    let old = *slot;
    Some(Ok(match f {
        "get" => show(old),
        "put" => { *slot = operands[0]; ok }
        "add" => { *slot = old.wrapping_add(operands[0]); ok }
        "sub" => { *slot = old.wrapping_sub(operands[0]); ok }
        "add_get" => { *slot = old.wrapping_add(operands[0]); show(*slot) }
        "sub_get" => { *slot = old.wrapping_sub(operands[0]); show(*slot) }
        "exchange" => { *slot = operands[0]; show(old) }
        _ if old == operands[0] => { *slot = operands[1]; ok }
        _ => show(old),
    }))
}

fn bif_error_logger(vm: &mut Vm, f: &str, _args: &[Term]) -> Option<Result<Term, Exc>> {
    match f {
        "warning_map" => Some(Ok(Term::Atom(vm.intern("warning")))),
        "error_report" | "info_msg" | "info_report" | "warning_msg" | "error_msg" => {
            Some(Ok(Term::Atom(vm.intern("ok"))))
        }
        _ => None,
    }
}

fn priority(name: &str) -> Option<u8> { ["low", "normal", "high", "max"].iter().position(|n| *n == name).map(|n| n as u8) }

/// Default value of the process flags that the VM records but does not act on.
fn process_flag_default(flag: &str) -> Option<Result<i128, &'static str>> {
    Some(match flag {
        "priority" => Err("normal"),
        "message_queue_data" => Err("on_heap"),
        "error_handler" => Err("error_handler"),
        "min_heap_size" => Ok(233),
        "min_bin_vheap_size" => Ok(46422),
        "max_heap_size" | "save_calls" => Ok(0),
        "fullsweep_after" => Ok(65535),
        "sensitive" | "async_dist" => Err("false"),
        "label" => Err("undefined"),
        _ => return None,
    })
}

/// What process_info/1 returns, in its order.
const INFO_ITEMS: &[&str] = &[
    "registered_name", "current_function", "initial_call", "status", "message_queue_len", "links", "dictionary", "trap_exit",
    "error_handler", "priority", "group_leader", "total_heap_size", "heap_size", "stack_size", "reductions",
    "garbage_collection", "suspending",
];

/// One process_info/2 value, or None for an unknown item.
fn process_item(vm: &mut Vm, i: usize, item: &Term) -> Option<Term> {
    let pair = |vm: &mut Vm, k: &str, v: Term| Term::tuple(vec![Term::Atom(vm.intern(k)), v]);
    let name = match item {
        Term::Atom(a) => vm.atoms.get(*a).to_string(),
        Term::Tuple(t) if t.len() == 2 && matches!(t[0], Term::Atom(a) if vm.atoms.get(a) == "dictionary") => {
            return Some(vm.procs[i].dict.get(&OrdTerm(t[1].clone())).cloned().unwrap_or_else(|| Term::Atom(vm.intern("undefined"))));
        }
        _ => return None,
    };
    let mfa = |(m, f, a): (AtomId, AtomId, usize)| Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::int(a as i128)]);
    let p = &vm.procs[i];
    Some(match name.as_str() {
        "registered_name" => p.name.map_or(Term::Nil, Term::Atom),
        "message_queue_len" => Term::int(p.mailbox.len() as i128),
        "messages" => Term::list(p.mailbox.iter().cloned().collect()),
        "trap_exit" => { let t = p.trap_exit; b_atom(vm, t) }
        "links" => {
            let mut links: Vec<Term> = p.links.iter().map(|&x| Term::Pid(x)).collect();
            links.extend(vm.linked_ports(p.pid).into_iter().map(Term::Port));
            Term::list(links)
        }
        "monitors" => {
            let targets: Vec<u64> = p.rare.monitors.values().copied().collect();
            Term::list(targets.into_iter().map(|t| pair(vm, "process", Term::Pid(t))).collect())
        }
        "monitored_by" => Term::list(p.rare.monitored_by.values().map(|m| Term::Pid(m.watcher)).collect()),
        "dictionary" => Term::list(p.dict.iter().map(|(k, v)| Term::tuple(vec![k.0.clone(), v.clone()])).collect()),
        "initial_call" => mfa(p.initial_call),
        "current_function" => { let at = vm.code_addresses(i)[0]; vm.code_location(at.0, at.1).map(|l| mfa(l.0))? }
        "current_location" | "current_stacktrace" => {
            let mut trace = vec![];
            for (m, pc) in vm.code_addresses(i) {
                if let Some(((m, f, a), location)) = vm.code_location(m, pc) {
                    trace.push(Term::tuple(vec![Term::Atom(m), Term::Atom(f), Term::int(a as i128), location]));
                }
            }
            if name == "current_location" { trace.swap_remove(0) } else { Term::list(trace) }
        }
        "sequential_trace_token" => Term::Nil,
        "status" if p.rare.suspended > 0 => Term::Atom(vm.intern("suspended")),
        "status" => {
            let status = if vm.current == Some(i) { "running" } else if matches!(p.state, ProcState::Runnable) { "runnable" } else { "waiting" };
            Term::Atom(vm.intern(status))
        }
        "group_leader" => Term::Pid(p.group_leader),
        "parent" => match p.parent { Some(pid) => Term::Pid(pid), None => Term::Atom(vm.intern("undefined")) },
        "reductions" => Term::int(p.reductions as i128 + if vm.current == Some(i) { vm.done as i128 } else { 0 }),
        "memory" => Term::int(process_words(p) as i128 * 8),
        "total_heap_size" | "heap_size" => Term::Int(233),
        "stack_size" => Term::int(p.y_stack.len() as i128),
        "garbage_collection" => {
            let mut v = vec![];
            for flag in ["max_heap_size", "min_bin_vheap_size", "min_heap_size", "fullsweep_after"] {
                let a = Term::Atom(vm.intern(flag));
                let value = process_item(vm, i, &a)?;
                v.push(Term::tuple(vec![a, value]));
            }
            v.push(pair(vm, "minor_gcs", Term::Int(0)));
            Term::list(v)
        }
        "suspending" | "binary" | "backtrace" => Term::Nil,
        "catchlevel" => Term::Int(0),
        flag => {
            let default = process_flag_default(flag)?;
            let Term::Atom(key) = item else { return None };
            match (p.rare.flags.get(key).cloned(), default) {
                (Some(v), _) => v,
                (None, Ok(n)) => Term::int(n),
                (None, Err(a)) => Term::Atom(vm.intern(a)),
            }
        }
    })
}

/// Options of monitor/3 and spawn_opt's {monitor, Options}: alias mode and message tag.
fn monitor_options(vm: &Vm, opts: &Term) -> Option<(Option<AliasMode>, Option<Term>)> {
    let (mut alias, mut tag) = (None, None);
    for o in opts.to_vec()? {
        // Priority messages are delivered in order, like any other.
        if matches!(o, Term::Atom(a) if vm.atoms.get(a) == "priority") { continue; }
        let Term::Tuple(t) = &o else { return None };
        let [Term::Atom(key), value] = &t[..] else { return None };
        match (vm.atoms.get(*key), value) {
            ("tag", v) => tag = Some(v.clone()),
            ("alias", Term::Atom(a)) => alias = Some(match vm.atoms.get(*a) {
                "explicit_unalias" => AliasMode::Explicit,
                "demonitor" => AliasMode::Demonitor,
                "reply_demonitor" => AliasMode::ReplyDemonitor,
                _ => return None,
            }),
            _ => return None,
        }
    }
    Some((alias, tag))
}

/// The contents of a chunk of a BEAM file.
fn beam_chunk<'a>(bytes: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    if bytes.get(..4)? != b"FOR1" || bytes.get(8..12)? != b"BEAM" { return None; }
    let mut p = 12;
    loop {
        let size = u32::from_be_bytes(bytes.get(p + 4..p + 8)?.try_into().ok()?) as usize;
        let data = bytes.get(p + 8..p + 8 + size)?;
        if &bytes[p..p + 4] == name { return Some(data); }
        p += 8 + size.div_ceil(4) * 4;
    }
}

/// erlang:prepare_loading/2: check the code and keep it until finish_loading/1.
fn prepare_loading(vm: &mut Vm, module: &Term, code: &Term) -> Result<Term, Exc> {
    let (Term::Atom(name), Term::Bin(code)) = (module, code) else { return Err(vm.make_error("badarg")) };
    let mut bytes = code.to_bytes_aligned();
    if bytes.starts_with(&[0x1f, 0x8b]) { if let Ok((b, _)) = zlib_nif::uncompress(&bytes, usize::MAX) { bytes = b; } }
    let loaded = if beam_chunk(&bytes, b"Code").is_some() { load_beam_bytes(&bytes, &mut vm.atoms).ok() } else { None };
    let Some(loaded) = loaded.filter(|m| m.name == *name) else {
        return Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern("badfile"))]));
    };
    if let Err(e) = vm.check_new_helper(&loaded) { return Ok(helper_error(vm, e)); }
    let id = vm.next_ref;
    vm.next_ref += 1;
    vm.prepared.insert(id, loaded);
    Ok(Term::Ref(id))
}

/// NIFs of asn1rt_nif: the BER codec. A failed decode gives the reason and the
/// position reached, as in OTP. PER is not supported.
pub const ASN1_STUBS: &[(&str, usize)] = &[("decode_ber_tlv_raw", 1), ("encode_ber_tlv", 1), ("encode_per_complete_raw", 1)];

pub fn asn1_nif(vm: &mut Vm, _: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
    let error = Term::Atom(vm.intern("error"));
    match ASN1_STUBS[index].0 {
        "decode_ber_tlv_raw" => {
            // An iolist, as in OTP: eldap has its packets as lists.
            let (mut bytes, mut at) = (vec![], 0);
            if matches!(args[0], Term::Int(_)) || collect_iolist(&args[0], &mut bytes).is_err() { return Err(vm.make_error("badarg")); }
            Ok(match ber_decode(&bytes, &mut at) {
                Ok(tlv) => Term::tuple(vec![tlv, Term::Bin(BinVal::from_bytes(bytes[at..].to_vec()))]),
                Err(reason) => Term::tuple(vec![error, Term::tuple(vec![Term::Atom(vm.intern(reason)), Term::int(at as i128)])]),
            })
        }
        "encode_ber_tlv" => {
            let mut out = vec![];
            Ok(match ber_encode(&args[0], &mut out) {
                Some(()) => Term::Bin(BinVal::from_bytes(out)),
                None => Term::tuple(vec![error, Term::Int(-1)]),
            })
        }
        _ => Err(vm.make_error("notsup")),
    }
}

fn ber_decode(b: &[u8], at: &mut usize) -> Result<Term, &'static str> {
    if *at + 2 > b.len() { return Err("invalid_value"); }
    let first = b[*at];
    let (mut tag, constructed) = (((first & 0xc0) as i128) << 10, first & 0x20 != 0);
    if first & 31 < 31 { tag |= (first & 31) as i128; } else {
        // At most two bytes of tag number, then the length.
        if *at + 3 > b.len() { return Err("invalid_value"); }
        *at += 1;
        if b[*at] >= 128 { tag |= ((b[*at] & 127) as i128) << 7; *at += 1; }
        if b[*at] >= 128 { return Err("invalid_tag"); }
        tag |= b[*at] as i128;
    }
    *at += 1;
    let mut items = vec![];
    let done = |v: Term| Ok(Term::tuple(vec![Term::int(tag), v]));
    let Some(&short) = b.get(*at) else { return Err("invalid_length") };
    let mut len = short as usize;
    if short == 0x80 {
        *at += 1;
        if *at + 1 >= b.len() || !constructed { return Err("invalid_length"); }
        while b[*at..*at + 2] != [0, 0] {
            items.push(ber_decode(b, at)?);
            if *at + 1 >= b.len() { return Err("invalid_length"); }
        }
        *at += 2;
        return done(Term::list(items));
    }
    if short > 0x80 {
        let n = (short & 127) as usize;
        if n > b.len() - (*at + 1) { return Err("invalid_length"); }
        len = 0;
        for _ in 0..n {
            *at += 1;
            if len >= 1 << 24 { return Err("invalid_length"); }
            len = len << 8 | b[*at] as usize;
        }
    }
    if len > b.len() - (*at + 1) { return Err("invalid_value"); }
    *at += 1;
    let (from, end) = (*at, *at + len);
    if constructed {
        while *at < end { items.push(ber_decode(b, at)?); }
        return done(Term::list(items));
    }
    *at = end;
    done(Term::Bin(BinVal::from_bytes(b[from..end].to_vec())))
}

fn ber_encode(t: &Term, out: &mut Vec<u8>) -> Option<()> {
    let Term::Tuple(v) = t else { return None };
    let [Term::Int(tag), value] = &v[..] else { return None };
    let mut body = vec![];
    let constructed = match value {
        Term::Nil | Term::Cons(_) => { for item in value.to_vec()? { ber_encode(&item, &mut body)?; } 0x20 }
        Term::Bin(b) if b.bit_len() % 8 == 0 => { body = b.to_bytes_aligned().to_vec(); 0 }
        _ => return None,
    };
    let (first, number) = (((tag >> 16) as u8 & 3) << 6 | constructed, (tag & 0xffff) as usize);
    // Base 128, the most significant digit first.
    let digits = |n: usize, bits: usize| (0..8).rev().map(move |i| n >> (i * bits) & ((1 << bits) - 1)).skip_while(|d| *d == 0).map(|d| d as u8).collect::<Vec<u8>>();
    if number < 31 { out.push(first | number as u8); } else {
        out.push(first | 31);
        let d = digits(number, 7);
        out.extend(d.iter().enumerate().map(|(i, b)| if i + 1 < d.len() { b | 0x80 } else { *b }));
    }
    if body.len() < 128 { out.push(body.len() as u8); } else {
        let d = digits(body.len(), 8);
        out.push(0x80 | d.len() as u8);
        out.extend(d);
    }
    out.extend(body);
    Some(())
}

fn bif_erts_debug(vm: &mut Vm, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
    Some(match (f, args.len()) {
        ("flat_size", 1) => Ok(Term::int(term_words(&args[0]) as i128)),
        ("size" | "size_shared", 1) => Ok(Term::int(term_words_shared(&args[0]) as i128)),
        ("same", 2) => Ok(b_atom(vm, term_cmp(&args[0], &args[1], true) == std::cmp::Ordering::Equal)),
        ("map_info", 1) => match &args[0] {
            Term::Map(_) => Err(vm.make_error("badarg")),
            other => Err(vm.make_error_tuple("badmap", other.clone())),
        },
        ("copy_shared", 2) => match is_true(&vm.atoms, &args[1]) {
            Some(_) => Ok(args[0].clone()),
            None => Err(vm.make_error("badarg")),
        },
        // Only lc_graph/0 asks: there is no lock checker.
        ("set_internal_state", 2) => Ok(b_atom(vm, false)),
        ("get_internal_state", 1) => Ok(Term::Atom(vm.intern("notsup"))),
        ("disassemble", 1) => Ok(b_atom(vm, false)),
        ("lcnt_clear", 0) | ("lcnt_collect", 0) => Ok(Term::Atom(vm.intern("error"))),
        ("interpreter_size", 0) => Ok(Term::Int(65536)),
        ("instructions", 0) => Ok(Term::list(vec![Term::Atom(vm.intern("move")), Term::Atom(vm.intern("return"))])),
        ("breakpoint", 2) | ("dirty", 3) | ("dirty_cpu", 2) | ("dirty_io", 2)
        | ("dist_ext_to_term", 2) | ("lcnt_control", 1 | 2) | ("unaligned_bitstring", 2) =>
            Err(vm.make_error("badarg")),
        _ => return None,
    })
}

// OTP 29.2.1 exported BIFs and NIF entry points in the bundled applications.
// Ordinary Erlang functions always go through the BEAM loader.
/// The C functions of prim_file.erl and prim_buffer.erl (prim_file_nif.c, prim_buffer_nif.c).
pub mod file_nif {
    use crate::*;
    use std::collections::VecDeque;
    use std::ffi::{c_char, c_int, CString, OsStr};
    use std::fs::{self, OpenOptions, Permissions};
    use std::io::{Error, Read, Seek, SeekFrom, Write};
    use std::os::fd::AsRawFd;
    use std::rc::Weak;
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    use std::os::unix::fs::{chown, symlink, FileExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};

    /// Functions whose bodies are erlang:nif_error/1.
    pub const STUBS: &[(&str, usize)] = &[
        ("open_nif", 2), ("close_nif", 1), ("read_nif", 2), ("write_nif", 2), ("pread_nif", 3), ("pwrite_nif", 3),
        ("seek_nif", 3), ("sync_nif", 2), ("truncate_nif", 1), ("allocate_nif", 3), ("advise_nif", 4),
        ("read_handle_info_nif", 1), ("make_hard_link_nif", 2), ("make_soft_link_nif", 2), ("rename_nif", 2),
        ("read_info_nif", 2), ("set_permissions_nif", 2), ("set_owner_nif", 3), ("set_time_nif", 4), ("read_link_nif", 1),
        ("list_dir_nif", 1), ("make_dir_nif", 1), ("del_file_nif", 1), ("del_dir_nif", 1), ("get_device_cwd_nif", 1),
        ("set_cwd_nif", 1), ("get_cwd_nif", 0), ("ipread_s32bu_p32bu_nif", 3), ("read_file_nif", 1), ("get_handle_nif", 1),
        ("delayed_close_nif", 1), ("altname_nif", 1), ("file_desc_to_ref_nif", 1), ("internal_name2native", 1),
        ("internal_native2name", 1), ("internal_normalize_utf8", 1), ("is_translatable", 1),
    ];
    pub const BUFFER_STUBS: &[(&str, usize)] = &[
        ("new", 0), ("size", 1), ("peek_head", 1), ("copying_read", 2), ("write", 2), ("skip", 2), ("find_byte_index", 2),
        ("try_lock", 1), ("unlock", 1),
    ];

    extern "C" {
        fn access(path: *const c_char, mode: c_int) -> c_int;
        fn memfd_create(name: *const c_char, flags: u32) -> c_int;
        fn utime(path: *const c_char, times: *const [i64; 2]) -> c_int;
        fn fallocate(fd: c_int, mode: c_int, offset: i64, len: i64) -> c_int;
        fn posix_fadvise(fd: c_int, offset: i64, len: i64, advice: c_int) -> c_int;
        fn preadv64v2(fd: c_int, v: *const (*mut u8, usize), n: c_int, offset: i64, flags: c_int) -> isize;
    }
    const ENOMEM: i32 = 12;
    const EINVAL: i32 = 22;
    const EISDIR: i32 = 21;
    const EROFS: i32 = 30;
    const EAGAIN: i32 = 11;
    const ENOTEMPTY: i32 = 39;
    const ENOTSUP: i32 = 95;
    const O_CREAT: i32 = 0o100;
    const O_EXCL: i32 = 0o200;
    const O_TRUNC: i32 = 0o1000;
    const O_APPEND: i32 = 0o2000;
    const O_SYNC: i32 = 0o4010000;
    const O_DIRECTORY: i32 = 0o200000;

    /// The files that each process opened. The file itself is in its reference, and closes with
    /// the last copy of it, or before that when the process ends.
    #[derive(Default)]
    pub struct Files(HashMap<u64, Vec<Weak<Handle>>>);
    /// A queue of bytes that keeps the binaries it is given.
    #[derive(Default)]
    pub struct Buffer { locked: bool, pub size: usize, pub parts: VecDeque<BinVal> }

    impl Files {
        pub fn owner_exited(&mut self, pid: u64) {
            for handle in self.0.remove(&pid).iter().flatten().filter_map(Weak::upgrade) {
                if let Resource::File(file) = &handle.resource { file.take(); }
            }
        }
    }
    fn file_handle(vm: &mut Vm, pid: u64, file: bundle::OpenFile) -> Term {
        let term = vm.make_handle(Resource::File(RefCell::new(Some(file))));
        vm.mark_owner(pid);
        let own = vm.files.0.entry(pid).or_default();
        // Those that closed already go away before the list grows.
        if own.len() == own.capacity() { own.retain(|h| h.strong_count() > 0); }
        if let Term::Handle(h) = &term { own.push(Rc::downgrade(h)); }
        term
    }
    fn file_cell(t: &Term) -> Res<&RefCell<Option<bundle::OpenFile>>> {
        match t {
            Term::Handle(h) => match &h.resource { Resource::File(file) => Ok(file), _ => Err(Badarg) },
            _ => Err(Badarg),
        }
    }

    /// Why a call fails: badarg, or {error, Posix}.
    enum Fail { Badarg, Posix(i32) }
    impl From<Error> for Fail {
        fn from(e: Error) -> Self { Fail::Posix(e.raw_os_error().unwrap_or(EINVAL)) }
    }
    type Res<T> = Result<T, Fail>;
    use Fail::{Badarg, Posix};

    fn binary(b: Vec<u8>) -> Term { Term::Bin(BinVal::from_bytes(b)) }

    /// A NUL-terminated name from internal_name2native/1.
    fn path(t: &Term) -> Res<Vec<u8>> {
        let Term::Bin(b) = t else { return Err(Posix(EINVAL)) };
        let mut b = b.to_bytes_aligned();
        if b.pop() != Some(0) || b.contains(&0) { return Err(Posix(EINVAL)); }
        Ok(b)
    }
    fn number(t: &Term) -> Res<i64> {
        match t {
            Term::Int(n) => i64::try_from(*n).map_err(|_| Posix(EINVAL)),
            _ if t.is_number() => Err(Posix(EINVAL)),
            _ => Err(Badarg),
        }
    }
    fn natural(t: &Term) -> Res<u64> { number(t)?.try_into().map_err(|_| Posix(EINVAL)) }
    fn exact<T: TryFrom<i128>>(t: &Term) -> Res<T> {
        t.as_i128().and_then(|n| T::try_from(n).ok()).ok_or(Badarg)
    }
    fn iovec(t: &Term) -> Res<Data> {
        let parts = t.to_vec().ok_or(Badarg)?.into_iter().map(|part| match part { Term::Bin(b) => Ok(b), _ => Err(Badarg) });
        Data::new(parts.collect::<Res<_>>()?).ok_or(Badarg)
    }

    use aside::{Data, MUCH};

    /// A slow call (see `aside::Job` for what it may use): a thread does `work`, and with its result the VM makes the answer.
    fn aside<T: Send + 'static>(vm: &mut Vm, work: impl FnOnce() -> Res<T> + Send + 'static, answer: impl FnOnce(&mut Vm, T) -> Res<Term> + Send + 'static) -> Res<Term> {
        vm.slow = Some(memory::outside(|| -> Slow { Box::new(move || {
            let r = work();
            Box::new(move |vm: &mut Vm| { let r = r.and_then(|t| answer(vm, t)); finish(vm, r) })
        }) }));
        Ok(Term::Nil)
    }

    /// Reads only what the system has in memory. WouldBlock is for the rest: a thread waits for the disk, or for the
    /// other side of a pipe.
    fn ready(file: &File, b: &mut [u8], at: Option<u64>) -> std::io::Result<usize> {
        const NOWAIT: c_int = 8;
        let n = unsafe { preadv64v2(file.as_raw_fd(), &(b.as_mut_ptr(), b.len()), 1, at.map_or(-1, |n| n as i64), NOWAIT) };
        if n >= 0 { return Ok(n as usize); }
        let e = Error::last_os_error();
        // Not every kind of file knows this flag.
        if !matches!(e.raw_os_error(), Some(ENOTSUP | EINVAL | 38)) { return Err(e); }
        wait(file, b, at)
    }
    fn wait(mut file: &File, b: &mut [u8], at: Option<u64>) -> std::io::Result<usize> {
        match at { Some(at) => file.read_at(b, at), None => file.read(b) }
    }
    struct Ready<'a>(&'a File);
    impl Read for Ready<'_> { fn read(&mut self, b: &mut [u8]) -> std::io::Result<usize> { ready(self.0, b, None) } }

    fn bytes(vm: &mut Vm, b: Vec<u8>) -> Res<Term> { Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), binary(b)])) }
    fn bytes_or_eof(vm: &mut Vm, b: Vec<u8>) -> Res<Term> { if b.is_empty() { Ok(Term::Atom(vm.intern("eof"))) } else { bytes(vm, b) } }

    fn read(vm: &mut Vm, file: &File, at: Option<u64>, size: u64) -> Res<Term> {
        let answer = if size == 0 { bytes } else { bytes_or_eof };
        let mut buf = vec![];
        match fill(&mut buf, size, |b, n| ready(file, b, at.map(|at| at + n))) {
            Err(Posix(EAGAIN)) => read_on(vm, file.try_clone()?, at, size, buf, answer),
            r => { r?; answer(vm, buf) }
        }
    }

    /// The rest of a file, one part at a time.
    fn read_on(vm: &mut Vm, file: File, at: Option<u64>, size: u64, buf: Vec<u8>, answer: fn(&mut Vm, Vec<u8>) -> Res<Term>) -> Res<Term> {
        let step = (size - buf.len() as u64).min(MUCH as u64);
        let at_part = at.map(|at| at + buf.len() as u64);
        aside(vm, move || {
            let mut part = vec![];
            let r = fill(&mut part, step, |b, n| wait(&file, b, at_part.map(|at| at + n)));
            Ok((file, buf, r.map(|()| part)))
        }, move |vm, (file, mut buf, part)| {
            let part = part?;
            buf.try_reserve(part.len()).map_err(|_| Posix(ENOMEM))?;
            buf.extend_from_slice(&part);
            if (part.len() as u64) < step || buf.len() as u64 == size { buf.shrink_to_fit(); answer(vm, buf) } else { read_on(vm, file, at, size, buf, answer) }
        })
    }

    fn write(vm: &mut Vm, file: &File, at: Option<u64>, mut data: Data) -> Res<Term> {
        if data.left >= MUCH { return write_on(vm, file.try_clone()?, at, data); }
        write_all(file, at, &data.take(MUCH))?;
        Ok(Term::Atom(vm.intern("ok")))
    }
    fn write_all(mut file: &File, at: Option<u64>, data: &[u8]) -> std::io::Result<()> {
        match at { Some(at) => file.write_all_at(data, at), None => file.write_all(data) }
    }
    fn write_on(vm: &mut Vm, file: File, at: Option<u64>, mut data: Data) -> Res<Term> {
        if data.left == 0 { return Ok(Term::Atom(vm.intern("ok"))); }
        let part = memory::outside(|| data.take(MUCH));
        let next = at.map(|at| at + part.len() as u64);
        aside(vm, move || { let r = write_all(&file, at, &part); Ok((file, data, r)) },
            move |vm, (file, data, r)| { r?; write_on(vm, file, next, data) })
    }

    fn read_block(size: u64, read: impl FnMut(&mut [u8], u64) -> std::io::Result<usize>) -> Res<Vec<u8>> {
        let mut buf = vec![];
        fill(&mut buf, size, read)?;
        Ok(buf)
    }

    /// Fill a buffer from `read` until it is full or the file ends. After an error, it has what came before.
    fn fill(buf: &mut Vec<u8>, size: u64, mut read: impl FnMut(&mut [u8], u64) -> std::io::Result<usize>) -> Res<()> {
        let size = usize::try_from(size).map_err(|_| Posix(ENOMEM))?;
        while buf.len() < size {
            // Grow step by step: callers may ask for far more than the file has.
            let at = buf.len();
            let step = (size - at).min(at.max(1 << 16));
            buf.try_reserve(step).map_err(|_| Posix(ENOMEM))?;
            buf.resize(at + step, 0);
            let n = loop {
                match read(&mut buf[at..], at as u64) {
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(e) => { buf.truncate(at); return Err(e.into()); }
                    Ok(n) => break n,
                }
            };
            buf.truncate(at + n);
            if n == 0 { break; }
        }
        buf.shrink_to_fit();
        Ok(())
    }

    /// Opening a pipe waits for its other side, and a device may take long.
    fn waits(path: &[u8]) -> bool {
        fs::metadata(OsStr::from_bytes(path)).is_ok_and(|m| !m.is_file() && !m.is_dir())
    }

    fn open(path: &[u8], modes: &[&str]) -> Res<File> {
        let has = |m| modes.contains(&m);
        let write = has("write") || has("append") || has("exclusive");
        let read = has("read") || !write;
        let mut flags = if write { O_CREAT } else { 0 };
        if write && !read && !has("append") { flags |= O_TRUNC; }
        for (mode, flag) in [("append", O_APPEND), ("exclusive", O_EXCL), ("sync", O_SYNC), ("directory", O_DIRECTORY)] {
            if has(mode) { flags |= flag; }
        }
        let permissions = if has("directory") { 0o777 } else { 0o666 };
        let file = OpenOptions::new().read(read).write(write).custom_flags(flags).mode(permissions).open(OsStr::from_bytes(path))?;
        if !has("skip_type_check") && !has("directory") && file.metadata().is_ok_and(|m| m.is_dir()) { return Err(Posix(EISDIR)); }
        Ok(file)
    }

    fn file_info(vm: &mut Vm, m: &fs::Metadata, access: &str) -> Term {
        let t = m.file_type();
        let kind = if t.is_char_device() || t.is_block_device() { "device" } else if t.is_dir() { "directory" }
            else if t.is_file() { "regular" } else if t.is_symlink() { "symlink" } else { "other" };
        // Dates that calendar functions can represent.
        let time = |t: i64| t.clamp(-62_167_219_200, 253_402_300_799).into();
        let mut v = vec![Term::Atom(vm.intern("file_info")), Term::int(m.size().into()), Term::Atom(vm.intern(kind)), Term::Atom(vm.intern(access))];
        v.extend([time(m.atime()), time(m.mtime()), time(m.ctime()), m.mode().into(), m.nlink() as u32 as i128, m.dev() as u32 as i128,
            m.rdev() as u32 as i128, m.ino() as u32 as i128, m.uid().into(), m.gid().into()].map(Term::int));
        Term::tuple(v)
    }
    fn access_name(read: bool, write: bool) -> &'static str {
        match (read, write) { (true, true) => "read_write", (true, _) => "read", (_, true) => "write", _ => "none" }
    }

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let r = run(vm, pid, STUBS[index].0, args);
        finish(vm, r)
    }
    fn finish(vm: &mut Vm, r: Res<Term>) -> Result<Term, Exc> {
        match r {
            Ok(t) => Ok(t),
            Err(Badarg) => Err(vm.make_error("badarg")),
            Err(Posix(e)) => Ok(Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(inet_drv::posix(e)))])),
        }
    }

    fn run(vm: &mut Vm, pid: u64, name: &str, args: &[Term]) -> Res<Term> {
        let atom = |vm: &mut Vm, a: &str| Term::Atom(vm.intern(a));
        let ok = |vm: &mut Vm, t: Term| Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), t]));
        let on_file = matches!(name, "read_nif" | "write_nif" | "pread_nif" | "pwrite_nif" | "seek_nif" | "sync_nif" | "truncate_nif"
            | "allocate_nif" | "advise_nif" | "read_handle_info_nif" | "ipread_s32bu_p32bu_nif" | "get_handle_nif");
        if on_file {
            let mut open = file_cell(&args[0])?.borrow_mut();
            let entry = open.as_mut().ok_or(Posix(EINVAL))?;
            if let bundle::OpenFile::Vfs(vfs) = entry {
                return match name {
                    "read_nif" => {
                        let size = natural(&args[1])?;
                        let data = bundle::read_handle(vfs, None, size)?;
                        if size == 0 { bytes(vm, data) } else { bytes_or_eof(vm, data) }
                    }
                    "pread_nif" => {
                        let (offset, size) = (number(&args[1]), number(&args[2]));
                        if matches!(offset, Err(Badarg)) || matches!(size, Err(Badarg)) { return Err(Badarg); }
                        let (offset, size) = (natural(&args[1])?, natural(&args[2])?);
                        if size == 0 { Ok(atom(vm, "eof")) } else { bytes_or_eof(vm, bundle::read_handle(vfs, Some(offset), size)?) }
                    }
                    "ipread_s32bu_p32bu_nif" => {
                        let (offset, max) = (natural(&args[1])?, number(&args[2])?);
                        if max >= 1 << 31 { return Err(Posix(EINVAL)); }
                        let head = bundle::read_handle(vfs, Some(offset), 8)?;
                        let Ok(head) = <[u8; 8]>::try_from(head) else { return Ok(atom(vm, "eof")) };
                        let head = u64::from_be_bytes(head);
                        let (size, at) = (head >> 32, head & 0xffff_ffff);
                        if size as i64 > max { return Ok(atom(vm, "eof")); }
                        let data = bundle::read_handle(vfs, Some(at), size)?;
                        let data = if data.is_empty() { atom(vm, "eof") } else { binary(data) };
                        ok(vm, Term::tuple(vec![Term::int(size.into()), Term::int(at.into()), data]))
                    }
                    "seek_nif" => {
                        let offset = exact::<i64>(&args[2])?;
                        let Term::Atom(from) = args[1] else { return Err(Badarg) };
                        let base: i128 = match vm.atoms.get(from) {
                            "bof" => 0,
                            "cur" => vfs.pos as i128,
                            "eof" => vfs.raw_size as i128,
                            _ => return Err(Badarg),
                        };
                        let next = base + offset as i128;
                        if next < 0 { return Err(Posix(EINVAL)); }
                        vfs.pos = next as u64;
                        ok(vm, Term::int(vfs.pos.into()))
                    }
                    "read_handle_info_nif" => {
                        let Term::Tuple(info) = file_info(vm, &fs::metadata("/proc/self/exe")?, "read") else { return Err(Badarg) };
                        let mut info = info.to_vec();
                        (info[1], info[2]) = (Term::int(vfs.raw_size as i128), Term::Atom(vm.intern("regular")));
                        info[7] = Term::int(0o100444);
                        Ok(Term::tuple(info))
                    }
                    "sync_nif" | "advise_nif" => Ok(atom(vm, "ok")),
                    "write_nif" | "pwrite_nif" | "truncate_nif" | "allocate_nif" => Err(Posix(EROFS)),
                    _ => Err(Posix(ENOTSUP)),
                };
            }
            let bundle::OpenFile::Os(file) = entry else { unreachable!() };
            let raw = file.as_raw_fd();
            return match name {
                "read_nif" => read(vm, file, None, natural(&args[1])?),
                "pread_nif" => {
                    let (offset, size) = (number(&args[1]), number(&args[2]));
                    if matches!(offset, Err(Badarg)) || matches!(size, Err(Badarg)) { return Err(Badarg); }
                    let (offset, size) = (natural(&args[1])?, natural(&args[2])?);
                    // Of nothing, eof too.
                    if size == 0 { Ok(atom(vm, "eof")) } else { read(vm, file, Some(offset), size) }
                }
                "ipread_s32bu_p32bu_nif" => {
                    let (offset, max) = (natural(&args[1])?, number(&args[2])?);
                    if max >= 1 << 31 { return Err(Posix(EINVAL)); }
                    let head = read_block(8, |b, at| file.read_at(b, offset + at))?;
                    let Ok(head) = <[u8; 8]>::try_from(head) else { return Ok(atom(vm, "eof")) };
                    let head = u64::from_be_bytes(head);
                    let (size, offset) = (head >> 32, head & 0xffff_ffff);
                    if size as i64 > max { return Ok(atom(vm, "eof")); }
                    let data = read_block(size, |b, at| file.read_at(b, offset + at))?;
                    let data = if data.is_empty() { atom(vm, "eof") } else { binary(data) };
                    ok(vm, Term::tuple(vec![Term::int(size.into()), Term::int(offset.into()), data]))
                }
                "write_nif" => write(vm, file, None, iovec(&args[1])?),
                "pwrite_nif" => {
                    let data = iovec(&args[2])?;
                    write(vm, file, Some(natural(&args[1])?), data)
                }
                "seek_nif" => {
                    let offset = exact::<i64>(&args[2])?;
                    let Term::Atom(from) = args[1] else { return Err(Badarg) };
                    let to = match vm.atoms.get(from) {
                        "bof" => SeekFrom::Start(offset.try_into().map_err(|_| Posix(EINVAL))?),
                        "cur" => SeekFrom::Current(offset),
                        "eof" => SeekFrom::End(offset),
                        _ => return Err(Badarg),
                    };
                    let at = file.seek(to)?;
                    ok(vm, Term::int(at.into()))
                }
                "sync_nif" => {
                    let (data, file) = (exact::<i32>(&args[1])? != 0, file.try_clone()?);
                    aside(vm, move || Ok(if data { file.sync_data() } else { file.sync_all() }?), |vm, ()| Ok(Term::Atom(vm.intern("ok"))))
                }
                "truncate_nif" => { let at = file.stream_position()?; file.set_len(at)?; Ok(atom(vm, "ok")) }
                "allocate_nif" | "advise_nif" => {
                    let (offset, len) = (number(&args[1]), number(&args[2]));
                    if matches!(offset, Err(Badarg)) || matches!(len, Err(Badarg)) { return Err(Badarg); }
                    let (offset, len) = (natural(&args[1])? as i64, natural(&args[2])? as i64);
                    if name == "allocate_nif" {
                        if unsafe { fallocate(raw, 0, offset, len) } < 0 { return Err(Error::last_os_error().into()); }
                    } else {
                        let kinds = ["normal", "random", "sequential", "will_need", "dont_need", "no_reuse"];
                        let kind = match args[3] { Term::Atom(a) => kinds.iter().position(|k| *k == vm.atoms.get(a)), _ => None };
                        unsafe { posix_fadvise(raw, offset, len, kind.ok_or(Posix(EINVAL))? as c_int); }
                    }
                    Ok(atom(vm, "ok"))
                }
                "read_handle_info_nif" => {
                    let m = file.metadata()?;
                    let own = fs::metadata("/proc/self")?;
                    let shift = if m.uid() == own.uid() { 6 } else if m.gid() == own.gid() { 3 } else { 0 };
                    let mode = m.mode() >> shift;
                    Ok(file_info(vm, &m, access_name(mode & 4 != 0, mode & 2 != 0)))
                }
                _ => Ok(binary(raw.to_ne_bytes().to_vec())),
            };
        }
        let done = |vm: &mut Vm, r: std::io::Result<()>| r.map(|()| Term::Atom(vm.intern("ok"))).map_err(Fail::from);
        match name {
            "open_nif" => {
                let modes = args[1].to_vec().ok_or(Badarg)?;
                let modes: Vec<&str> = modes.iter().filter_map(|m| match m { Term::Atom(a) => Some(vm.atoms.get(*a)), _ => None }).collect();
                let path = path(&args[0])?;
                if let Some(name) = bundle::name(&path) {
                    if modes.iter().any(|m| matches!(*m, "write" | "append" | "exclusive")) { return Err(Posix(EROFS)); }
                    let handle = file_handle(vm, pid, bundle::OpenFile::Vfs(bundle::open_handle(&name)?));
                    return ok(vm, handle);
                }
                let made = move |vm: &mut Vm, file| { let handle = file_handle(vm, pid, bundle::OpenFile::Os(file)); Ok(Term::tuple(vec![Term::Atom(vm.intern("ok")), handle])) };
                if !waits(&path) { return made(vm, open(&path, &modes)?); }
                let (path, modes) = memory::outside(|| (path.clone(), modes.iter().map(|m| m.to_string()).collect::<Vec<_>>()));
                aside(vm, move || open(&path, &modes.iter().map(|m| &m[..]).collect::<Vec<_>>()), made)
            }
            "file_desc_to_ref_nif" => {
                let fd: i32 = exact(&args[0])?;
                if fd < 0 || fs::symlink_metadata(format!("/proc/self/fd/{fd}")).is_err() { return Err(Posix(9)); }
                let file = unsafe { <File as std::os::fd::FromRawFd>::from_raw_fd(fd) };
                let handle = file_handle(vm, pid, bundle::OpenFile::Os(file));
                ok(vm, handle)
            }
            "close_nif" | "delayed_close_nif" => {
                file_cell(&args[0])?.take().ok_or(Posix(EINVAL))?;
                Ok(atom(vm, "ok"))
            }
            "read_file_nif" => {
                let p = path(&args[0])?;
                if let Some(name) = bundle::name(&p) { let data = bundle::read(&name)?; return ok(vm, binary(data)); }
                if waits(&p) {
                    let p = memory::outside(|| p.clone());
                    return aside(vm, move || open(&p, &["read"]), |vm, file| read_on(vm, file, None, u64::MAX, vec![], bytes));
                }
                let file = open(&p, &["read"])?;
                let mut data = vec![];
                let size = file.metadata()?.len();
                if size >= MUCH as u64 { let _ = data.try_reserve_exact(size as usize); } else {
                    match Ready(&file).read_to_end(&mut data) {
                        Err(e) if e.raw_os_error() == Some(EAGAIN) => {}
                        r => { r?; return bytes(vm, data); }
                    }
                }
                read_on(vm, file, None, u64::MAX, data, bytes)
            }
            "read_info_nif" => {
                let follow = exact::<i32>(&args[1])? != 0;
                let p = path(&args[0])?;
                if let Some(name) = bundle::name(&p) {
                    // Of the date and owner of the executable.
                    let size = bundle::size(&name)?;
                    let Term::Tuple(info) = file_info(vm, &fs::metadata("/proc/self/exe")?, "read") else { return Err(Badarg) };
                    let mut info = info.to_vec();
                    (info[1], info[2]) = (Term::int(size.unwrap_or(0) as i128), Term::Atom(vm.intern(if size.is_some() { "regular" } else { "directory" })));
                    info[7] = Term::int(if size.is_some() { 0o100444 } else { 0o40555 });
                    return Ok(Term::tuple(info));
                }
                let m = if follow { fs::metadata(OsStr::from_bytes(&p)) } else { fs::symlink_metadata(OsStr::from_bytes(&p)) }?;
                let p = CString::new(p).map_err(|_| Posix(EINVAL))?;
                let can = |mode| unsafe { access(p.as_ptr(), mode) } == 0;
                Ok(file_info(vm, &m, access_name(can(4), can(2))))
            }
            "set_permissions_nif" => {
                let mode = exact::<u32>(&args[1])? & 0o6777;
                let p = path(&args[0])?;
                let set = |mode| fs::set_permissions(OsStr::from_bytes(&p), Permissions::from_mode(mode));
                let r = set(mode).or_else(|_| set(mode & 0o777));
                done(vm, r)
            }
            "set_owner_nif" => {
                let (uid, gid): (i32, i32) = (exact(&args[1])?, exact(&args[2])?);
                let r = chown(OsStr::from_bytes(&path(&args[0])?), Some(uid as u32), Some(gid as u32));
                done(vm, r)
            }
            "set_time_nif" => {
                let (accessed, modified, _): (i64, i64, i64) = (exact(&args[1])?, exact(&args[2])?, exact(&args[3])?);
                let p = CString::new(path(&args[0])?).map_err(|_| Posix(EINVAL))?;
                if unsafe { utime(p.as_ptr(), &[accessed, modified]) } < 0 { return Err(Error::last_os_error().into()); }
                Ok(atom(vm, "ok"))
            }
            "read_link_nif" => { let to = fs::read_link(OsStr::from_bytes(&path(&args[0])?))?; ok(vm, binary(to.into_os_string().into_vec())) }
            "list_dir_nif" => {
                let p = path(&args[0])?;
                if let Some(name) = bundle::name(&p) {
                    let names = bundle::list(&name)?.into_iter().map(|n| binary(n.into_bytes())).collect();
                    return ok(vm, Term::list(names));
                }
                let names = fs::read_dir(OsStr::from_bytes(&p))?;
                let mut names: Vec<Term> = names.flatten().map(|e| binary(e.file_name().into_vec())).collect();
                names.reverse();
                ok(vm, Term::list(names))
            }
            "make_dir_nif" => { let r = fs::create_dir(OsStr::from_bytes(&path(&args[0])?)); done(vm, r) }
            "set_cwd_nif" => { let r = std::env::set_current_dir(OsStr::from_bytes(&path(&args[0])?)); done(vm, r) }
            "get_cwd_nif" => { let cwd = std::env::current_dir()?; ok(vm, binary(cwd.into_os_string().into_vec())) }
            "del_file_nif" => {
                match done(vm, fs::remove_file(OsStr::from_bytes(&path(&args[0])?))) { Err(Posix(EISDIR)) => Err(Posix(1)), r => r }
            }
            "del_dir_nif" => {
                let p = path(&args[0])?;
                match done(vm, fs::remove_dir(OsStr::from_bytes(&p))) {
                    Err(Posix(ENOTEMPTY | 17)) => {
                        let id = |p: &OsStr| fs::metadata(p).map(|m| (m.dev(), m.ino())).ok();
                        let dir = id(OsStr::from_bytes(&p));
                        Err(Posix(if dir.is_some() && dir == id(OsStr::new(".")) { EINVAL } else { 17 }))
                    }
                    r => r,
                }
            }
            "make_hard_link_nif" | "make_soft_link_nif" | "rename_nif" => {
                let (from, to) = (path(&args[0])?, path(&args[1])?);
                let (a, b) = (OsStr::from_bytes(&from), OsStr::from_bytes(&to));
                match name {
                    "make_hard_link_nif" => done(vm, fs::hard_link(a, b)),
                    "make_soft_link_nif" => done(vm, symlink(a, b)),
                    _ => match done(vm, fs::rename(a, b)) {
                        Err(Posix(ENOTEMPTY)) => Err(Posix(17)),
                        Err(_) if from == b"/" => Err(Posix(EINVAL)),
                        r => r,
                    },
                }
            }
            "get_device_cwd_nif" => { exact::<i32>(&args[0])?; Err(Posix(ENOTSUP)) }
            "altname_nif" => { path(&args[0])?; Err(Posix(ENOTSUP)) }
            "internal_name2native" => {
                let mut out = vec![];
                match &args[0] {
                    Term::Bin(b) if b.bit_len() % 8 == 0 => out = b.to_bytes_aligned(),
                    t @ (Term::Nil | Term::Cons(_)) => name_bytes(t, &mut out)?,
                    _ => return Err(Badarg),
                }
                if out.contains(&0) { return Err(Badarg); }
                out.push(0);
                Ok(binary(out))
            }
            _ => { // internal_native2name, internal_normalize_utf8 and is_translatable
                let Term::Bin(b) = &args[0] else { return Err(Badarg) };
                if b.bit_len() % 8 != 0 { return Err(Badarg); }
                match String::from_utf8(b.to_bytes_aligned()) {
                    r if name == "is_translatable" => Ok(Term::Atom(if r.is_ok() { atom::TRUE } else { atom::FALSE })),
                    Ok(s) => Ok(Term::string(&s)),
                    Err(_) if name == "internal_native2name" => Ok(Term::tuple(vec![atom(vm, "error"), atom(vm, "warning")])),
                    Err(_) => Err(Badarg),
                }
            }
        }
    }

    /// Encode a deep list of characters.
    fn name_bytes(t: &Term, out: &mut Vec<u8>) -> Res<()> {
        for part in t.to_vec().ok_or(Badarg)? {
            match part {
                Term::Int(c) => {
                    let c = u32::try_from(c).ok().and_then(char::from_u32).ok_or(Badarg)?;
                    out.extend(c.encode_utf8(&mut [0; 4]).as_bytes());
                }
                Term::Nil | Term::Cons(_) => name_bytes(&part, out)?,
                _ => return Err(Badarg),
            }
        }
        Ok(())
    }

    pub fn buffer(vm: &mut Vm, _: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        buffer_op(vm, BUFFER_STUBS[index].0, args).ok_or_else(|| vm.make_error("badarg"))
    }

    fn buffer_op(vm: &mut Vm, name: &str, args: &[Term]) -> Option<Term> {
        if name == "new" { return Some(vm.make_handle(Resource::Buffer(Default::default()))); }
        let Term::Handle(handle) = &args[0] else { return None };
        let Resource::Buffer(buffer) = &handle.resource else { return None };
        let b = &mut *buffer.borrow_mut();
        let count = |b: &Buffer| match args[1] { Term::Int(n) => usize::try_from(n).ok().filter(|n| *n <= b.size), _ => None };
        Some(match name {
            "size" => Term::int(b.size as i128),
            "peek_head" => Term::Bin(b.parts.front()?.clone()),
            "copying_read" => { let n = count(b)?; binary(b.take(n)) }
            "skip" => { let n = count(b)?; b.skip(n, |_| {}); Term::Atom(vm.intern("ok")) }
            "write" => { b.write(&args[1])?; Term::Atom(vm.intern("ok")) }
            "find_byte_index" => {
                let Term::Int(needle @ 0..=255) = args[1] else { return None };
                let mut before = 0;
                let found = b.parts.iter().find_map(|p| {
                    let i = p.as_slice().iter().position(|c| *c == needle as u8);
                    if i.is_none() { before += p.bit_len() / 8; }
                    i
                });
                match found {
                    Some(i) => Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::int((before + i) as i128)]),
                    None => Term::Atom(vm.intern("not_found")),
                }
            }
            "try_lock" => { let busy = std::mem::replace(&mut b.locked, true); Term::Atom(vm.intern(if busy { "busy" } else { "acquired" })) }
            _ => { if !std::mem::take(&mut b.locked) { return None; } Term::Atom(vm.intern("ok")) }
        })
    }

    impl Buffer {
        /// Add a list of binaries.
        pub fn write(&mut self, iovec: &Term) -> Option<()> {
            let parts = iovec.to_vec()?;
            if !parts.iter().all(|p| matches!(p, Term::Bin(b) if b.bit_len() % 8 == 0)) { return None; }
            for part in parts {
                let Term::Bin(part) = part else { continue };
                if part.bit_len() == 0 { continue; }
                self.size += part.bit_len() / 8;
                self.parts.push_back(if part.is_byte_aligned() { part } else { BinVal::from_bytes(part.to_bytes_aligned()) });
            }
            Some(())
        }
        /// Drop n bytes from the front, showing each piece first.
        pub fn skip(&mut self, mut n: usize, mut see: impl FnMut(&[u8])) {
            self.size -= n;
            while n > 0 {
                let head = &mut self.parts[0];
                let k = n.min(head.bit_len() / 8);
                see(&head.as_slice()[..k]);
                *head = head.part(k * 8, head.bit_len() - k * 8);
                if head.bit_len() == 0 { self.parts.pop_front(); }
                n -= k;
            }
        }
        fn take(&mut self, n: usize) -> Vec<u8> {
            let mut out = Vec::with_capacity(n);
            self.skip(n, |b| out.extend(b));
            out
        }
    }
}

/// The C functions of zlib.erl (zlib_nif.c) and zlib itself. Compression makes the same
/// decisions as zlib 1.3, so its output is identical byte for byte.
pub mod zlib_nif {
    use super::file_nif::Buffer;
    use super::{adler32, crc32};
    use crate::*;
    use std::sync::OnceLock;

    /// Functions whose bodies are erlang:nif_error/1.
    pub const STUBS: &[(&str, usize)] = &[
        ("close_nif", 1), ("open_nif", 0), ("set_controller_nif", 2), ("deflateInit_nif", 6), ("deflateSetDictionary_nif", 2),
        ("deflateReset_nif", 1), ("deflateEnd_nif", 1), ("deflateParams_nif", 3), ("deflate_nif", 4), ("inflateInit_nif", 3),
        ("inflateSetDictionary_nif", 2), ("inflateGetDictionary_nif", 1), ("inflateReset_nif", 1), ("inflateEnd_nif", 1),
        ("inflate_nif", 4), ("getStash_nif", 1), ("clearStash_nif", 1), ("setStash_nif", 2), ("enqueue_nif", 2),
    ];

    #[derive(Clone, Copy, PartialEq)]
    enum Code { Ok, StreamEnd, NeedDict, StreamError, DataError, BufError }

    enum Codec { None, Deflate(Box<Deflate>), Inflate(Box<Inflate>) }
    impl Codec {
        fn run(&mut self, io: &mut Io, flush: i32) -> Code {
            match self { Codec::Deflate(d) => d.run(io, flush), Codec::Inflate(i) => i.run(io), Codec::None => Code::StreamError }
        }
    }
    pub struct Stream { owner: u64, codec: Codec, input: Buffer, stash: Option<Term>, eos_behavior: i32, eos_seen: bool }

    // ---- NIFs ---------------------------------------------------------------

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        if index == 1 {
            let id = vm.next_ref;
            vm.next_ref += 1;
            vm.mark_owner(pid);
            vm.zlib.insert(id, Stream { owner: pid, codec: Codec::None, input: Buffer::default(), stash: None, eos_behavior: 2, eos_seen: false });
            return Ok(Term::Ref(id));
        }
        let Term::Ref(id) = args[0] else { return Err(vm.make_error("badarg")) };
        let Some(mut z) = vm.zlib.remove(&id) else {
            let init = matches!(STUBS[index].0, "deflateInit_nif" | "inflateInit_nif");
            return Err(vm.make_error(if init { "already_initialized" } else { "not_initialized" }));
        };
        let result = if z.owner != pid { Err("not_on_controlling_process") } else { run(vm, &mut z, STUBS[index].0, args) };
        if index != 0 || result.is_err() { vm.zlib.insert(id, z); }
        result.map_err(|e| vm.make_error(e))
    }

    fn reply(vm: &mut Vm, code: Code) -> Result<Term, &'static str> {
        Ok(Term::Atom(vm.intern(match code {
            Code::StreamError => return Err("stream_error"),
            Code::DataError => return Err("data_error"),
            Code::Ok => "ok", Code::StreamEnd => "stream_end", Code::BufError => "buf_error", Code::NeedDict => "unknown_error",
        })))
    }

    fn run(vm: &mut Vm, z: &mut Stream, name: &str, args: &[Term]) -> Result<Term, &'static str> {
        let mut int = [0i32; 6];
        if !matches!(name, "setStash_nif" | "set_controller_nif" | "enqueue_nif") && !name.ends_with("SetDictionary_nif") {
            for (n, a) in int.iter_mut().zip(args).skip(1) {
                let Term::Int(a) = a else { return Err("badarg") };
                *n = i32::try_from(*a).map_err(|_| "badarg")?;
            }
        }
        let ok = Term::Atom(vm.intern("ok"));
        match (name, &mut z.codec) {
            ("close_nif", _) => Ok(ok),
            ("set_controller_nif", _) => { let Term::Pid(p) = args[1] else { return Err("badarg") }; z.owner = p; vm.mark_owner(p); Ok(ok) }
            ("getStash_nif", _) => Ok(match &z.stash { Some(t) => Term::tuple(vec![ok, t.clone()]), None => Term::Atom(vm.intern("empty")) }),
            ("clearStash_nif", _) => z.stash.take().map(|_| ok).ok_or("error"),
            ("setStash_nif", _) => { if z.stash.is_some() { return Err("error"); } z.stash = Some(args[1].clone()); Ok(ok) }
            ("deflateInit_nif" | "inflateInit_nif", Codec::Deflate(_) | Codec::Inflate(_)) => Err("already_initialized"),
            ("deflateInit_nif", _) => {
                z.codec = Codec::Deflate(Box::new(Deflate::new(int[1], int[2], int[3], int[4], int[5]).ok_or("stream_error")?));
                z.eos_seen = false;
                Ok(ok)
            }
            ("inflateInit_nif", _) => {
                z.codec = Codec::Inflate(Box::new(Inflate::new(int[1]).ok_or("stream_error")?));
                (z.eos_behavior, z.eos_seen) = (int[2], false);
                Ok(ok)
            }
            ("enqueue_nif", Codec::Deflate(_) | Codec::Inflate(_)) => z.input.write(&args[1]).map(|()| ok).ok_or("badarg"),
            ("deflateSetDictionary_nif", Codec::Deflate(d)) => {
                let mut dictionary = vec![];
                kylix_bif::collect_iolist(&args[1], &mut dictionary).map_err(|_| "badarg")?;
                if !d.set_dictionary(&dictionary) { return Err("stream_error"); }
                Ok(Term::Int(if d.wrap == 0 { adler32(0, &dictionary) } else { d.check }.into()))
            }
            ("deflateReset_nif", Codec::Deflate(d)) => { d.reset(); z.eos_seen = false; z.reset_input(); Ok(ok) }
            ("deflateEnd_nif", Codec::Deflate(d)) => {
                let failed = d.status == Status::Busy || z.input.size > 0;
                z.reset_input();
                z.codec = Codec::None;
                if failed { Err("data_error") } else { Ok(ok) }
            }
            ("deflateParams_nif", Codec::Deflate(d)) => {
                let mut io = Io { input: &[], pos: 0, out: vec![], room: 1 };
                let code = d.params(&mut io, int[1], int[2]);
                reply(vm, if io.room == 0 { Code::StreamError } else { code })
            }
            ("inflateSetDictionary_nif", Codec::Inflate(i)) => {
                let mut dictionary = vec![];
                kylix_bif::collect_iolist(&args[1], &mut dictionary).map_err(|_| "badarg")?;
                reply(vm, i.set_dictionary(&dictionary))
            }
            ("inflateGetDictionary_nif", Codec::Inflate(i)) => Ok(Term::Bin(BinVal::from_bytes(i.history().to_vec()))),
            ("inflateReset_nif", Codec::Inflate(i)) => { i.reset(); z.eos_seen = false; z.reset_input(); Ok(ok) }
            ("inflateEnd_nif", Codec::Inflate(_)) => {
                let failed = !z.eos_seen || z.input.size > 0;
                z.reset_input();
                z.codec = Codec::None;
                if failed { Err("data_error") } else { Ok(ok) }
            }
            ("inflate_nif", Codec::Inflate(i)) => {
                if z.eos_seen && z.input.size > 0 {
                    match z.eos_behavior {
                        0 => return Err("data_error"),
                        1 => { i.reset(); z.eos_seen = false; }
                        _ => z.reset_input(),
                    }
                }
                z.step(vm, int[1], int[2], int[3])
            }
            ("deflate_nif", Codec::Deflate(_)) => z.step(vm, int[1], int[2], int[3]),
            _ => Err("not_initialized"),
        }
    }

    impl Stream {
        pub fn owned_by(&self, pid: u64) -> bool { self.owner == pid }
        fn reset_input(&mut self) { self.input = Buffer::default(); self.stash = None; }

        /// Work on at most `limit` bytes of queued input, for at most `room` bytes of output.
        fn step(&mut self, vm: &mut Vm, limit: i32, room: i32, flush: i32) -> Result<Term, &'static str> {
            let (limit, room) = (usize::try_from(limit).map_err(|_| "badarg")?, usize::try_from(room).map_err(|_| "badarg")?);
            let mut io = Io { input: &[], pos: 0, out: vec![], room };
            let (mut code, mut consumed) = (Code::Ok, 0);
            for part in &self.input.parts {
                if code != Code::Ok || consumed >= limit { break; }
                let part = part.as_slice();
                let mut io2 = Io { input: &part[..part.len().min(limit)], pos: 0, out: std::mem::take(&mut io.out), room: io.room };
                code = self.codec.run(&mut io2, 0);
                let (used, given) = (io2.pos, io2.input.len());
                (io.out, io.room) = (io2.out, io2.room);
                consumed += used;
                if used < given { break; }
            }
            self.input.skip(consumed, |_| {});
            // The end of the input: flush the state of zlib.
            if code == Code::Ok && self.input.size == 0 && io.room > 0 { code = self.codec.run(&mut io, flush); }
            let (left, produced) = (self.input.size, io.out.len());
            match code {
                Code::StreamError => return Err("stream_error"),
                Code::DataError => return Err("data_error"),
                Code::StreamEnd => self.eos_seen = true,
                _ => {}
            }
            if consumed == 0 && produced == 0 && left != 0 { return Err("data_error"); }
            let out = if produced > 0 { Term::list(vec![Term::Bin(BinVal::from_bytes(io.out))]) } else { Term::Nil };
            Ok(Term::tuple(match (code, &self.codec) {
                _ if left == 0 && produced < room => vec![Term::Atom(vm.intern("finished")), out],
                (Code::NeedDict, Codec::Inflate(i)) => vec![Term::Atom(vm.intern("need_dictionary")), Term::Int(i.dictionary.into()), out],
                _ => vec![Term::Atom(vm.intern("continue")), out],
            }))
        }
    }

    /// Compress with a zlib header, as compress2() does.
    pub fn compress(data: &[u8], level: i32) -> Vec<u8> {
        let mut io = Io { input: data, pos: 0, out: vec![], room: usize::MAX };
        if let Some(mut d) = Deflate::new(level, 8, 15, 8, 0) { d.run(&mut io, FINISH); }
        io.out
    }

    /// Decompress data with a zlib or gzip header, and stop if it has more than `most` bytes. Also returns the number of bytes used.
    pub fn uncompress(data: &[u8], most: usize) -> Result<(Vec<u8>, usize), String> {
        let mut io = Io { input: data, pos: 0, out: vec![], room: most.saturating_add(1) };
        match Inflate::new(47).unwrap().run(&mut io) {
            Code::StreamEnd => Ok((io.out, io.pos)),
            _ => Err("invalid compressed data".into()),
        }
    }

    // ---- Tables -------------------------------------------------------------

    const LENGTH_BASE: [u16; 29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
    const LENGTH_EXTRA: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
    const DIST_BASE: [u16; 30] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
        4097, 6145, 8193, 12289, 16385, 24577];
    const DIST_EXTRA: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
    const CODE_EXTRA: [u8; 19] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 7];
    const CODE_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];
    fn fixed_lengths() -> [u8; 288] {
        std::array::from_fn(|n| match n { 0..=143 => 8, 144..=255 => 9, 256..=279 => 7, _ => 8 })
    }

    /// Input and output of one call.
    struct Io<'a> { input: &'a [u8], pos: usize, out: Vec<u8>, room: usize }

    // ---- Compression (deflate.c, trees.c) -------------------------------------

    const FINISH: i32 = 4;
    const MIN_MATCH: usize = 3;
    const MAX_MATCH: usize = 258;
    const MIN_LOOKAHEAD: usize = MAX_MATCH + MIN_MATCH + 1;
    const HEAP_SIZE: usize = 2 * 286 + 1;
    const LITERALS: usize = 256;
    /// Per level: good match, lazy match, nice match, chain length.
    const CONFIG: [[usize; 4]; 10] = [[0; 4], [4, 4, 8, 4], [4, 5, 16, 8], [4, 6, 32, 32], [4, 4, 16, 16], [8, 16, 32, 32],
        [8, 16, 128, 128], [8, 32, 128, 256], [32, 128, 258, 1024], [32, 258, 258, 4096]];

    #[derive(Clone, Copy, PartialEq)]
    enum Status { Init, Gzip, Busy, Finish }
    #[derive(PartialEq)]
    enum Block { More, Done, FinishStarted, FinishDone }

    /// A node of a Huffman tree: frequency then code, parent then length.
    #[derive(Clone, Copy, Default)]
    struct Node { code: u16, len: u16 }

    struct Static { literals: [Node; 288], distances: [Node; 30], length_code: [u8; 256], dist_code: [u8; 512] }
    fn tables() -> &'static Static {
        static TABLES: OnceLock<Static> = OnceLock::new();
        TABLES.get_or_init(|| {
            let mut literals = fixed_lengths().map(|len| Node { code: 0, len: len.into() });
            gen_codes(&mut literals, 287);
            let mut distances = [Node { code: 0, len: 5 }; 30];
            for (n, d) in distances.iter_mut().enumerate() { d.code = reverse(n as u16, 5); }
            let find = |base: &[u16], n: usize| (base.iter().rposition(|b| *b as usize <= n).unwrap()) as u8;
            Static {
                literals, distances,
                length_code: std::array::from_fn(|n| find(&LENGTH_BASE, n + MIN_MATCH)),
                // Distances up to 256, and after that in steps of 128.
                dist_code: std::array::from_fn(|n| find(&DIST_BASE, if n < 256 { n + 1 } else { ((n - 256) << 7) + 1 })),
            }
        })
    }
    fn dist_code(dist: usize) -> usize { tables().dist_code[if dist < 256 { dist } else { 256 + (dist >> 7) }] as usize }
    fn reverse(code: u16, len: u32) -> u16 { code.reverse_bits() >> (16 - len) }

    /// Assign the codes of a tree from its lengths.
    fn gen_codes(tree: &mut [Node], max_code: usize) {
        let mut count = [0u16; 16];
        for n in &tree[..=max_code] { count[n.len as usize] += 1; }
        count[0] = 0;
        let mut next = [0u16; 16];
        for bits in 1..16 { next[bits] = (next[bits - 1].wrapping_add(count[bits - 1])) << 1; }
        for n in &mut tree[..=max_code] {
            if n.len == 0 { continue; }
            n.code = reverse(next[n.len as usize], n.len.into());
            next[n.len as usize] = next[n.len as usize].wrapping_add(1);
        }
    }

    pub struct Deflate {
        status: Status, wrap: u8, trailer: bool, check: u32, total_in: u32, level: usize, strategy: i32, last_flush: i32,
        pending: Vec<u8>, pending_out: usize, bits: u64, bit_count: u32,
        window: Vec<u8>, w_size: usize, prev: Vec<u16>, head: Vec<u16>, hash_shift: usize, hash: usize,
        block_start: isize, start: usize, lookahead: usize, insert: usize,
        match_len: usize, match_start: usize, match_available: bool, prev_length: usize, matches: usize,
        symbols: Vec<(u16, u8)>, max_symbols: usize,
        literals: [Node; HEAP_SIZE], distances: [Node; 61], codes: [Node; 39],
    }

    impl Deflate {
        fn new(level: i32, method: i32, bits: i32, mem: i32, strategy: i32) -> Option<Self> {
            let level = if level == -1 { 6 } else { level };
            let (wrap, bits) = match bits { -15..=-1 => (0, -bits), 16.. => (2, bits - 16), _ => (1, bits) };
            if !(1..=9).contains(&mem) || method != 8 || !(8..=15).contains(&bits) || !(0..=9).contains(&level)
                || !(0..=4).contains(&strategy) || bits == 8 && wrap != 1 { return None; }
            let w_size = 1 << bits.max(9);
            let mut d = Self {
                status: Status::Init, wrap, trailer: true, check: 1, total_in: 0, level: level as usize, strategy, last_flush: -2,
                pending: vec![], pending_out: 0, bits: 0, bit_count: 0,
                window: vec![0; 2 * w_size], w_size, prev: vec![0; w_size], head: vec![0; 1 << (mem + 7)],
                hash_shift: (mem as usize + 9) / 3, hash: 0, block_start: 0, start: 0, lookahead: 0, insert: 0,
                match_len: 2, match_start: 0, match_available: false, prev_length: 2, matches: 0,
                symbols: vec![], max_symbols: (1 << (mem + 6)) - 1,
                literals: [Node::default(); HEAP_SIZE], distances: [Node::default(); 61], codes: [Node::default(); 39],
            };
            d.reset();
            Some(d)
        }

        fn reset(&mut self) {
            (self.status, self.check) = if self.wrap == 2 { (Status::Gzip, 0) } else { (Status::Init, 1) };
            (self.trailer, self.total_in, self.last_flush) = (true, 0, -2);
            self.pending.clear();
            (self.pending_out, self.bits, self.bit_count) = (0, 0, 0);
            self.init_block();
            self.head.fill(0);
            (self.start, self.block_start, self.lookahead, self.insert, self.hash) = (0, 0, 0, 0, 0);
            (self.match_len, self.prev_length, self.match_available) = (2, 2, false);
        }

        fn params(&mut self, io: &mut Io, level: i32, strategy: i32) -> Code {
            let level = if level == -1 { 6 } else { level };
            if !(0..=9).contains(&level) || !(0..=4).contains(&strategy) { return Code::StreamError; }
            let (level, kind) = (level as usize, |l: usize| (l > 0) as u8 + (l > 3) as u8);
            if (strategy != self.strategy || kind(level) != kind(self.level)) && self.last_flush != -2 {
                if self.run(io, 5) == Code::StreamError { return Code::StreamError; }
                if io.pos < io.input.len() || self.start as isize - self.block_start + self.lookahead as isize != 0 { return Code::BufError; }
            }
            if self.level != level {
                if self.level == 0 && self.matches != 0 {
                    if self.matches == 1 { self.slide_hash(); } else { self.head.fill(0); }
                    self.matches = 0;
                }
                self.level = level;
            }
            self.strategy = strategy;
            Code::Ok
        }

        fn set_dictionary(&mut self, mut dictionary: &[u8]) -> bool {
            let wrap = self.wrap;
            if wrap == 2 || wrap == 1 && self.status != Status::Init || self.lookahead != 0 { return false; }
            if wrap == 1 { self.check = adler32(self.check, dictionary); }
            self.wrap = 0;
            if dictionary.len() >= self.w_size {
                if wrap == 0 {
                    self.head.fill(0);
                    (self.start, self.block_start, self.insert) = (0, 0, 0);
                }
                dictionary = &dictionary[dictionary.len() - self.w_size..];
            }
            let mut io = Io { input: dictionary, pos: 0, out: vec![], room: 0 };
            self.fill_window(&mut io);
            while self.lookahead >= MIN_MATCH {
                for at in self.start..self.start + self.lookahead - 2 { self.insert_string(at); }
                self.start += self.lookahead - 2;
                self.lookahead = 2;
                self.fill_window(&mut io);
            }
            self.start += self.lookahead;
            self.block_start = self.start as isize;
            (self.insert, self.lookahead) = (self.lookahead, 0);
            (self.match_len, self.prev_length, self.match_available) = (2, 2, false);
            self.wrap = wrap;
            true
        }

        fn run(&mut self, io: &mut Io, flush: i32) -> Code {
            let finish = flush == FINISH;
            if !(0..=5).contains(&flush) || self.status == Status::Finish && !finish { return Code::StreamError; }
            if io.room == 0 { return Code::BufError; }
            let old = std::mem::replace(&mut self.last_flush, flush);
            let rank = |f: i32| f * 2 - if f > 4 { 9 } else { 0 };
            let starved = io.pos == io.input.len();
            if self.pending.len() > self.pending_out {
                self.flush_pending(io);
                if io.room == 0 { self.last_flush = -1; return Code::Ok; }
            } else if starved && rank(flush) <= rank(old) && !finish { return Code::BufError; }
            if self.status == Status::Finish && !starved { return Code::BufError; }
            if self.status == Status::Init || self.status == Status::Gzip {
                let quick = self.strategy >= 2 || self.level < 2;
                if self.status == Status::Gzip {
                    self.check = 0;
                    self.pending.extend([31, 139, 8, 0, 0, 0, 0, 0, if self.level == 9 { 2 } else if quick { 4 } else { 0 }, 3]);
                } else if self.wrap != 0 {
                    let level = if quick { 0 } else if self.level < 6 { 1 } else if self.level == 6 { 2 } else { 3 };
                    let mut header = (8 + ((self.w_size.trailing_zeros() as u16 - 8) << 4)) << 8 | level << 6;
                    if self.start != 0 { header |= 0x20; }
                    header += 31 - header % 31;
                    self.pending.extend(header.to_be_bytes());
                    if self.start != 0 { self.pending.extend(self.check.to_be_bytes()); }
                    self.check = 1;
                }
                let header = self.status == Status::Gzip || self.wrap != 0;
                self.status = Status::Busy;
                if header {
                    self.flush_pending(io);
                    if !self.pending.is_empty() { self.last_flush = -1; return Code::Ok; }
                }
            }
            if io.pos < io.input.len() || self.lookahead != 0 || flush != 0 && self.status != Status::Finish {
                let block = match (self.level, self.strategy) {
                    (0, _) => self.stored(io, flush),
                    (_, 2) => self.huffman_only(io, flush),
                    (_, 3) => self.run_lengths(io, flush),
                    (1..=3, _) => self.fast(io, flush),
                    _ => self.slow(io, flush),
                };
                if matches!(block, Block::FinishStarted | Block::FinishDone) { self.status = Status::Finish; }
                if matches!(block, Block::More | Block::FinishStarted) {
                    if io.room == 0 { self.last_flush = -1; }
                    return Code::Ok;
                }
                if block == Block::Done {
                    if flush == 1 {
                        self.send(2, 3);
                        self.send_node(tables().literals[LITERALS]);
                    } else if flush != 5 {
                        self.stored_block(0, 0, false);
                        if flush == 3 {
                            self.head.fill(0);
                            if self.lookahead == 0 { (self.start, self.block_start, self.insert) = (0, 0, 0); }
                        }
                    }
                    self.flush_pending(io);
                    if io.room == 0 { self.last_flush = -1; return Code::Ok; }
                }
            }
            if !finish { return Code::Ok; }
            if self.wrap == 0 || !self.trailer { return Code::StreamEnd; }
            if self.wrap == 2 {
                self.pending.extend(self.check.to_le_bytes());
                self.pending.extend(self.total_in.to_le_bytes());
            } else {
                self.pending.extend(self.check.to_be_bytes());
            }
            self.flush_pending(io);
            self.trailer = false;
            if self.pending.is_empty() { Code::StreamEnd } else { Code::Ok }
        }

        // ---- Input and window

        fn read(&mut self, io: &mut Io, len: usize) -> std::ops::Range<usize> {
            let from = io.pos;
            io.pos += len.min(io.input.len() - from);
            let data = &io.input[from..io.pos];
            if self.wrap == 1 { self.check = adler32(self.check, data); } else if self.wrap == 2 { self.check = crc32(self.check, data); }
            self.total_in = self.total_in.wrapping_add(data.len() as u32);
            fiber::work(data.len() * 20);
            from..io.pos
        }

        fn update_hash(&mut self, c: u8) { self.hash = (self.hash << self.hash_shift ^ c as usize) & (self.head.len() - 1); }

        /// Add the string at `at` to the dictionary and return the previous one with its hash.
        fn insert_string(&mut self, at: usize) -> usize {
            self.update_hash(self.window[at + 2]);
            let old = std::mem::replace(&mut self.head[self.hash], at as u16);
            self.prev[at & (self.w_size - 1)] = old;
            old as usize
        }

        fn slide_hash(&mut self) {
            let w = self.w_size as u16;
            for p in self.head.iter_mut().chain(&mut self.prev) { *p = p.saturating_sub(w); }
        }

        fn fill_window(&mut self, io: &mut Io) {
            let w = self.w_size;
            loop {
                let mut more = self.window.len() - self.lookahead - self.start;
                if self.start >= w + w - MIN_LOOKAHEAD {
                    self.window.copy_within(w..2 * w - more, 0);
                    self.match_start = self.match_start.wrapping_sub(w);
                    self.start -= w;
                    self.block_start -= w as isize;
                    self.insert = self.insert.min(self.start);
                    self.slide_hash();
                    more += w;
                }
                if io.pos == io.input.len() { break; }
                let data = self.read(io, more);
                let at = self.start + self.lookahead;
                self.lookahead += data.len();
                self.window[at..at + data.len()].copy_from_slice(&io.input[data]);
                if self.lookahead + self.insert >= MIN_MATCH {
                    let mut at = self.start - self.insert;
                    self.hash = self.window[at] as usize;
                    self.update_hash(self.window[at + 1]);
                    while self.insert > 0 {
                        self.insert_string(at);
                        at += 1;
                        self.insert -= 1;
                        if self.lookahead + self.insert < MIN_MATCH { break; }
                    }
                }
                if self.lookahead >= MIN_LOOKAHEAD || io.pos == io.input.len() { break; }
            }
        }

        fn longest_match(&mut self, mut candidate: usize) -> usize {
            let [good, _, nice, mut chain] = CONFIG[self.level];
            let (w, scan) = (&self.window[..], self.start);
            let mut best = self.prev_length;
            let limit = scan.saturating_sub(self.w_size - MIN_LOOKAHEAD);
            if self.prev_length >= good { chain >>= 2; }
            let nice = nice.min(self.lookahead);
            loop {
                if w[candidate + best] == w[scan + best] && w[candidate + best - 1] == w[scan + best - 1]
                    && w[candidate] == w[scan] && w[candidate + 1] == w[scan + 1] {
                    let len = w[candidate..].iter().zip(&w[scan..scan + MAX_MATCH]).take_while(|(a, b)| a == b).count();
                    if len > best {
                        self.match_start = candidate;
                        best = len;
                        if len >= nice { break; }
                    }
                }
                candidate = self.prev[candidate & (self.w_size - 1)] as usize;
                chain -= 1;
                if candidate <= limit || chain == 0 { break; }
            }
            best.min(self.lookahead)
        }

        // ---- Strategies

        /// Make sure there is enough lookahead. Some: leave the block loop with this, or None at the end of the input.
        fn refill(&mut self, io: &mut Io, flush: i32, wanted: usize) -> Option<Option<Block>> {
            if self.lookahead < wanted {
                self.fill_window(io);
                if self.lookahead < wanted && flush == 0 { return Some(Some(Block::More)); }
                if self.lookahead == 0 { return Some(None); }
            }
            None
        }

        /// Record a literal (distance 0) or a match. True when the block is full.
        fn tally(&mut self, dist: usize, c: usize) -> bool {
            self.symbols.push((dist as u16, c as u8));
            if dist == 0 { self.literals[c].code += 1; } else {
                self.matches += 1;
                self.literals[tables().length_code[c] as usize + LITERALS + 1].code += 1;
                self.distances[dist_code(dist - 1)].code += 1;
            }
            self.symbols.len() == self.max_symbols
        }

        fn flush_block(&mut self, io: &mut Io, last: bool) {
            self.end_block(last);
            self.block_start = self.start as isize;
            self.flush_pending(io);
        }

        /// The last block of this call.
        fn close(&mut self, io: &mut Io, flush: i32, insert: usize) -> Block {
            self.insert = insert;
            if flush == FINISH {
                self.flush_block(io, true);
                return if io.room == 0 { Block::FinishStarted } else { Block::FinishDone };
            }
            if !self.symbols.is_empty() {
                self.flush_block(io, false);
                if io.room == 0 { return Block::More; }
            }
            Block::Done
        }

        fn fast(&mut self, io: &mut Io, flush: i32) -> Block {
            let max_insert = CONFIG[self.level][1];
            loop {
                match self.refill(io, flush, MIN_LOOKAHEAD) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                let head = if self.lookahead >= MIN_MATCH { self.insert_string(self.start) } else { 0 };
                if head != 0 && self.start - head <= self.w_size - MIN_LOOKAHEAD { self.match_len = self.longest_match(head); }
                let full;
                if self.match_len >= MIN_MATCH {
                    full = self.tally(self.start - self.match_start, self.match_len - MIN_MATCH);
                    self.lookahead -= self.match_len;
                    if self.match_len <= max_insert && self.lookahead >= MIN_MATCH {
                        for _ in 1..self.match_len { self.start += 1; self.insert_string(self.start); }
                        self.start += 1;
                        self.match_len = 0;
                    } else {
                        self.start += std::mem::take(&mut self.match_len);
                        self.hash = self.window[self.start] as usize;
                        self.update_hash(self.window[self.start + 1]);
                    }
                } else {
                    full = self.literal();
                }
                if full {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, self.start.min(2))
        }

        fn slow(&mut self, io: &mut Io, flush: i32) -> Block {
            let max_lazy = CONFIG[self.level][1];
            loop {
                match self.refill(io, flush, MIN_LOOKAHEAD) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                let head = if self.lookahead >= MIN_MATCH { self.insert_string(self.start) } else { 0 };
                self.prev_length = self.match_len;
                let prev_match = self.match_start;
                self.match_len = 2;
                if head != 0 && self.prev_length < max_lazy && self.start - head <= self.w_size - MIN_LOOKAHEAD {
                    self.match_len = self.longest_match(head);
                    if self.match_len <= 5 && (self.strategy == 1 || self.match_len == MIN_MATCH && self.start - self.match_start > 4096) {
                        self.match_len = 2;
                    }
                }
                if self.prev_length >= MIN_MATCH && self.match_len <= self.prev_length {
                    let max_insert = self.start + self.lookahead - MIN_MATCH;
                    let full = self.tally(self.start - 1 - prev_match, self.prev_length - MIN_MATCH);
                    self.lookahead -= self.prev_length - 1;
                    for _ in 0..self.prev_length - 2 {
                        self.start += 1;
                        if self.start <= max_insert { self.insert_string(self.start); }
                    }
                    self.prev_length = 0;
                    (self.match_available, self.match_len) = (false, 2);
                    self.start += 1;
                    if full {
                        self.flush_block(io, false);
                        if io.room == 0 { return Block::More; }
                    }
                } else {
                    let available = std::mem::replace(&mut self.match_available, true);
                    if available && self.tally(0, self.window[self.start - 1] as usize) { self.flush_block(io, false); }
                    self.start += 1;
                    self.lookahead -= 1;
                    if available && io.room == 0 { return Block::More; }
                }
            }
            if std::mem::take(&mut self.match_available) { self.tally(0, self.window[self.start - 1] as usize); }
            self.close(io, flush, self.start.min(2))
        }

        fn run_lengths(&mut self, io: &mut Io, flush: i32) -> Block {
            loop {
                match self.refill(io, flush, MAX_MATCH + 1) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                self.match_len = 0;
                if self.lookahead >= MIN_MATCH && self.start > 0 {
                    let previous = self.window[self.start - 1];
                    let run = self.window[self.start..].iter().take(MAX_MATCH).take_while(|c| **c == previous).count();
                    if run >= MIN_MATCH { self.match_len = run.min(self.lookahead); }
                }
                let full = if self.match_len >= MIN_MATCH {
                    let full = self.tally(1, self.match_len - MIN_MATCH);
                    self.lookahead -= self.match_len;
                    self.start += std::mem::take(&mut self.match_len);
                    full
                } else { self.literal() };
                if full {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, 0)
        }

        fn huffman_only(&mut self, io: &mut Io, flush: i32) -> Block {
            loop {
                match self.refill(io, flush, 1) { Some(Some(b)) => return b, Some(None) => break, None => {} }
                self.match_len = 0;
                if self.literal() {
                    self.flush_block(io, false);
                    if io.room == 0 { return Block::More; }
                }
            }
            self.close(io, flush, 0)
        }

        fn literal(&mut self) -> bool {
            let full = self.tally(0, self.window[self.start] as usize);
            self.lookahead -= 1;
            self.start += 1;
            full
        }

        fn stored(&mut self, io: &mut Io, flush: i32) -> Block {
            const MAX_STORED: usize = 65535;
            let (w, pending_size) = (self.w_size, (self.max_symbols + 1) * 4);
            let mut min_block = w.min(pending_size - 5);
            let (first, mut last) = (io.pos, false);
            // Copy straight from the input to the output while there is room for whole blocks.
            while !last {
                let header = (self.bit_count as usize + 42) >> 3;
                if io.room < header { break; }
                let left = (self.start as isize - self.block_start) as usize;
                let all = left + io.input.len() - io.pos;
                let mut len = MAX_STORED.min(all).min(io.room - header);
                if len < min_block && (len == 0 && flush != FINISH || flush == 0 || len != all) { break; }
                last = flush == FINISH && len == all;
                self.stored_block(0, 0, last);
                let at = self.pending.len() - 4;
                self.pending[at..at + 2].copy_from_slice(&(len as u16).to_le_bytes());
                self.pending[at + 2..].copy_from_slice(&(!len as u16).to_le_bytes());
                self.flush_pending(io);
                let from_window = left.min(len);
                if from_window > 0 {
                    let at = self.block_start as usize;
                    io.out.extend(&self.window[at..at + from_window]);
                    self.block_start += from_window as isize;
                    len -= from_window;
                }
                let data = self.read(io, len);
                io.out.extend(&io.input[data]);
                io.room -= from_window + len;
            }
            // Keep the window as the other levels need it.
            let used = io.pos - first;
            if used >= w {
                self.matches = 2;
                self.window[..w].copy_from_slice(&io.input[io.pos - w..io.pos]);
                (self.start, self.insert) = (w, w);
            } else if used > 0 {
                if self.window.len() - self.start <= used { self.slide_stored(); }
                self.window[self.start..self.start + used].copy_from_slice(&io.input[first..io.pos]);
                self.start += used;
                self.insert += used.min(w - self.insert);
            }
            if used > 0 { self.block_start = self.start as isize; }
            if last { return Block::FinishDone; }
            let mut left_in = io.input.len() - io.pos;
            if flush != 0 && flush != FINISH && left_in == 0 && self.start as isize == self.block_start { return Block::Done; }
            if left_in > self.window.len() - self.start && self.block_start >= w as isize {
                self.block_start -= w as isize;
                self.slide_stored();
            }
            let have = left_in.min(self.window.len() - self.start);
            if have > 0 {
                let data = self.read(io, have);
                self.window[self.start..self.start + have].copy_from_slice(&io.input[data]);
                self.start += have;
                self.insert += have.min(w - self.insert);
                left_in -= have;
            }
            let have = MAX_STORED.min(pending_size - ((self.bit_count as usize + 42) >> 3));
            min_block = have.min(w);
            let left = (self.start as isize - self.block_start) as usize;
            if left >= min_block || (left > 0 || flush == FINISH) && flush != 0 && left_in == 0 && left <= have {
                let len = left.min(have);
                last = flush == FINISH && left_in == 0 && len == left;
                self.stored_block(self.block_start as usize, len, last);
                self.block_start += len as isize;
                self.flush_pending(io);
            }
            if last { Block::FinishStarted } else { Block::More }
        }

        fn slide_stored(&mut self) {
            self.start -= self.w_size;
            self.window.copy_within(self.w_size..self.w_size + self.start, 0);
            if self.matches < 2 { self.matches += 1; }
            self.insert = self.insert.min(self.start);
        }

        // ---- Bits and blocks

        fn send(&mut self, value: u32, len: u32) {
            self.bits |= (value as u64) << self.bit_count;
            self.bit_count += len;
            while self.bit_count >= 16 { self.pending.extend((self.bits as u16).to_le_bytes()); self.bits >>= 16; self.bit_count -= 16; }
        }
        fn send_node(&mut self, n: Node) { self.send(n.code.into(), n.len.into()); }
        fn align(&mut self) { self.send(0, (8 - self.bit_count % 8) % 8); self.flush_bits(); }
        fn flush_bits(&mut self) {
            if self.bit_count >= 8 { self.pending.push(self.bits as u8); self.bits >>= 8; self.bit_count -= 8; }
        }
        fn flush_pending(&mut self, io: &mut Io) {
            self.flush_bits();
            let n = io.room.min(self.pending.len() - self.pending_out);
            io.out.extend(&self.pending[self.pending_out..self.pending_out + n]);
            io.room -= n;
            self.pending_out += n;
            if self.pending_out == self.pending.len() { self.pending.clear(); self.pending_out = 0; }
        }

        fn stored_block(&mut self, at: usize, len: usize, last: bool) {
            self.send(last as u32, 3);
            self.align();
            self.pending.extend((len as u16).to_le_bytes());
            self.pending.extend((!len as u16).to_le_bytes());
            self.pending.extend(&self.window[at..at + len]);
        }

        fn init_block(&mut self) {
            for tree in [&mut self.literals[..286], &mut self.distances[..30], &mut self.codes[..19]] { for n in tree { n.code = 0; } }
            self.literals[LITERALS].code = 1;
            self.matches = 0;
            self.symbols.clear();
        }

        fn end_block(&mut self, last: bool) {
            let fixed = tables();
            let len = (self.start as isize - self.block_start) as usize;
            let (mut max_l, mut max_d, mut max_code) = (0, 0, 0);
            let (mut best, fixed_len);
            if self.level > 0 {
                let mut sizes = [0i64; 2];
                max_l = build_tree(&mut self.literals, 286, Some(&fixed.literals), &LENGTH_EXTRA, LITERALS + 1, 15, &mut sizes);
                max_d = build_tree(&mut self.distances, 30, Some(&fixed.distances), &DIST_EXTRA, 0, 15, &mut sizes);
                for (tree, max) in [(&mut self.literals[..], max_l), (&mut self.distances[..], max_d)] {
                    runs(tree, max, |code, count, _| self.codes[code].code += count);
                }
                build_tree(&mut self.codes, 19, None, &CODE_EXTRA, 0, 7, &mut sizes);
                max_code = (3..19).rev().find(|c| self.codes[CODE_ORDER[*c]].len != 0).unwrap_or(2);
                sizes[0] += 3 * (max_code as i64 + 1) + 14;
                fixed_len = (sizes[1] + 10) >> 3;
                best = (sizes[0] + 10) >> 3;
                if fixed_len <= best || self.strategy == 4 { best = fixed_len; }
            } else {
                fixed_len = len as i64 + 5;
                best = fixed_len;
            }
            if len as i64 + 4 <= best && self.block_start >= 0 {
                self.stored_block(self.block_start as usize, len, last);
            } else if fixed_len == best {
                self.send(2 + last as u32, 3);
                self.symbols(&fixed.literals, &fixed.distances);
            } else {
                self.send(4 + last as u32, 3);
                self.send(max_l as u32 - 256, 5);
                self.send(max_d as u32, 5);
                self.send(max_code as u32 - 3, 4);
                for c in &CODE_ORDER[..=max_code] { self.send(self.codes[*c].len.into(), 3); }
                let (mut literals, mut distances) = (self.literals, self.distances);
                for (tree, max) in [(&mut literals[..], max_l), (&mut distances[..], max_d)] {
                    runs(tree, max, |code, count, extra| for _ in 0..count {
                        self.send_node(self.codes[code]);
                        if let Some((value, len)) = extra { self.send(value, len); }
                    });
                }
                self.symbols(&literals, &distances);
            }
            self.init_block();
            if last { self.align(); }
        }

        fn symbols(&mut self, literals: &[Node], distances: &[Node]) {
            for (dist, c) in std::mem::take(&mut self.symbols) {
                if dist == 0 { self.send_node(literals[c as usize]); continue; }
                let code = tables().length_code[c as usize] as usize;
                self.send_node(literals[code + LITERALS + 1]);
                self.send(c as u32 + 3 - LENGTH_BASE[code] as u32, LENGTH_EXTRA[code].into());
                let code = dist_code(dist as usize - 1);
                self.send_node(distances[code]);
                self.send((dist - DIST_BASE[code]).into(), DIST_EXTRA[code].into());
            }
            self.send_node(literals[LITERALS]);
        }
    }

    /// Describe the code lengths of a tree: (code, times, extra bits).
    fn runs(tree: &mut [Node], max_code: usize, mut emit: impl FnMut(usize, u16, Option<(u32, u32)>)) {
        let (mut previous, mut next, mut count) = (u16::MAX, tree[0].len, 0u32);
        let limits = |len: u16, same: bool| if len == 0 { (138, 3) } else if same { (6, 3) } else { (7, 4) };
        let (mut max, mut min) = limits(next, false);
        tree[max_code + 1].len = u16::MAX;
        for n in 0..=max_code {
            let len = std::mem::replace(&mut next, tree[n + 1].len);
            count += 1;
            if count < max && len == next { continue; }
            if count < min { emit(len.into(), count as u16, None); } else if len != 0 {
                if len != previous { emit(len.into(), 1, None); count -= 1; }
                emit(16, 1, Some((count - 3, 2)));
            } else if count <= 10 { emit(17, 1, Some((count - 3, 3))); } else { emit(18, 1, Some((count - 11, 7))); }
            (count, previous) = (0, len);
            (max, min) = limits(next, len == next);
        }
    }

    /// Give the nodes of a tree their optimal lengths and codes. Adds its size in bits to
    /// `sizes`, with these codes and with the fixed ones. Returns the largest code used.
    fn build_tree(tree: &mut [Node], elems: usize, fixed: Option<&[Node]>, extra: &[u8], base: usize, max_len: usize, sizes: &mut [i64; 2]) -> usize {
        let mut heap = [0usize; HEAP_SIZE];
        let mut depth = [0u8; HEAP_SIZE];
        let (mut size, mut top, mut max_code) = (0, HEAP_SIZE, -1isize);
        for n in 0..elems {
            if tree[n].code != 0 { size += 1; heap[size] = n; max_code = n as isize; } else { tree[n].len = 0; }
        }
        while size < 2 {
            let node = if max_code < 2 { max_code += 1; max_code as usize } else { 0 };
            size += 1;
            heap[size] = node;
            tree[node].code = 1;
            sizes[0] -= 1;
            if let Some(f) = fixed { sizes[1] -= f[node].len as i64; }
        }
        let max_code = max_code as usize;
        fn sift(tree: &[Node], heap: &mut [usize], depth: &[u8], size: usize, mut k: usize) {
            let smaller = |a: usize, b: usize| (tree[a].code, depth[a]) <= (tree[b].code, depth[b]);
            let v = heap[k];
            let mut j = k * 2;
            while j <= size {
                if j < size && smaller(heap[j + 1], heap[j]) { j += 1; }
                if smaller(v, heap[j]) { break; }
                heap[k] = heap[j];
                k = j;
                j *= 2;
            }
            heap[k] = v;
        }
        for n in (1..=size / 2).rev() { sift(tree, &mut heap, &depth, size, n); }
        let mut node = elems;
        loop {
            let n = heap[1];
            heap[1] = heap[size];
            size -= 1;
            sift(tree, &mut heap, &depth, size, 1);
            let m = heap[1];
            top -= 2;
            (heap[top + 1], heap[top]) = (n, m);
            tree[node].code = tree[n].code.wrapping_add(tree[m].code);
            depth[node] = depth[n].max(depth[m]) + 1;
            (tree[n].len, tree[m].len) = (node as u16, node as u16);
            heap[1] = node;
            node += 1;
            sift(tree, &mut heap, &depth, size, 1);
            if size < 2 { break; }
        }
        top -= 1;
        heap[top] = heap[1];
        // Lengths: one more than the parent, within the limit.
        let mut count = [0i32; 16];
        let mut overflow = 0;
        tree[heap[top]].len = 0;
        for h in top + 1..HEAP_SIZE {
            let n = heap[h];
            let mut len = tree[tree[n].len as usize].len as usize + 1;
            if len > max_len { len = max_len; overflow += 1; }
            tree[n].len = len as u16;
            if n > max_code { continue; }
            count[len] += 1;
            let more = if n >= base { extra[n - base] as i64 } else { 0 };
            sizes[0] += tree[n].code as i64 * (len as i64 + more);
            if let Some(f) = fixed { sizes[1] += tree[n].code as i64 * (f[n].len as i64 + more); }
        }
        if overflow > 0 {
            while overflow > 0 {
                let len = (1..max_len).rev().find(|l| count[*l] != 0).unwrap();
                count[len] -= 1;
                count[len + 1] += 2;
                count[max_len] -= 1;
                overflow -= 2;
            }
            let mut h = HEAP_SIZE;
            for len in (1..=max_len).rev() {
                let mut n = count[len];
                while n != 0 {
                    h -= 1;
                    let m = heap[h];
                    if m > max_code { continue; }
                    sizes[0] += (len as i64 - tree[m].len as i64) * tree[m].code as i64;
                    tree[m].len = len as u16;
                    n -= 1;
                }
            }
        }
        gen_codes(tree, max_code);
        max_code
    }

    // ---- Decompression (inflate.c) ----------------------------------------------

    enum Mode { Header, Dictionary, Type, Stored(usize), Codes(Rc<[Huffman; 2]>), Trailer, Done, Bad }
    enum Stop { Input, Bad }

    pub struct Inflate {
        mode: Mode, wbits: i32, max_bits: u32, w_size: usize, last: bool, gzip: bool, dictionary: u32, has_dictionary: bool,
        /// Input that did not complete a step, and bits not used yet.
        tail: Vec<u8>, hold: u64, bits: u32,
        window: Vec<u8>, check: u32, total: u32,
        /// What is left of a match: length and distance.
        copy: (usize, usize),
    }

    #[derive(Clone, Copy)]
    struct Bits<'a> { data: &'a [u8], pos: usize, hold: u64, count: u32 }
    impl Bits<'_> {
        fn need(&mut self, n: u32) -> Result<(), Stop> {
            while self.count < n {
                self.hold |= (*self.data.get(self.pos).ok_or(Stop::Input)? as u64) << self.count;
                self.pos += 1;
                self.count += 8;
            }
            Ok(())
        }
        fn drop(&mut self, n: u32) { self.hold >>= n; self.count -= n; }
        fn take(&mut self, n: u32) -> Result<u32, Stop> {
            self.need(n)?;
            let v = self.hold & ((1 << n) - 1);
            self.drop(n);
            Ok(v as u32)
        }
        fn align(&mut self) { self.drop(self.count % 8); }
        /// Give back whole bytes that were not used.
        fn finish(&mut self) {
            self.pos -= (self.count / 8) as usize;
            self.count %= 8;
            self.hold &= (1 << self.count) - 1;
        }
    }

    const FAST: u32 = 10;
    /// Codes of up to FAST bits are in a table as symbol << 4 | length.
    struct Huffman { fast: Vec<u16>, count: [u16; 16], symbols: Vec<u16>, max: u32 }
    impl Huffman {
        /// `strict` codes must be complete.
        fn new(lengths: &[u8], strict: bool) -> Result<Self, Stop> {
            let mut count = [0u16; 16];
            for l in lengths { count[*l as usize] += 1; }
            count[0] = 0;
            let max = (1..16).rev().find(|l| count[*l] != 0).unwrap_or(0) as u32;
            let mut left = 1i32;
            for n in &count[1..] { left = left * 2 - *n as i32; if left < 0 { return Err(Stop::Bad); } }
            if left > 0 && max != 0 && (strict || max != 1) || max == 0 && strict { return Err(Stop::Bad); }
            let (mut at, mut code) = ([0usize; 16], [0u16; 16]);
            for l in 1..15 {
                at[l + 1] = at[l] + count[l] as usize;
                code[l + 1] = (code[l] + count[l]) << 1;
            }
            let mut symbols = vec![0; count.iter().map(|n| *n as usize).sum()];
            let mut fast = vec![0u16; 1 << FAST];
            for (symbol, l) in lengths.iter().enumerate().filter(|(_, l)| **l > 0) {
                let l = *l as usize;
                symbols[at[l]] = symbol as u16;
                at[l] += 1;
                if l as u32 <= FAST {
                    let first = reverse(code[l], l as u32) as usize;
                    for i in (first..1 << FAST).step_by(1 << l) { fast[i] = (symbol as u16) << 4 | l as u16; }
                }
                code[l] += 1;
            }
            Ok(Self { fast, count, symbols, max })
        }

        fn decode(&self, b: &mut Bits) -> Result<usize, Stop> {
            while b.count < 15 && b.pos < b.data.len() { let n = b.count + 1; b.need(n)?; }
            let entry = self.fast[b.hold as usize & ((1 << FAST) - 1)];
            let len = (entry & 15) as u32;
            if len != 0 && len <= b.count { b.drop(len); return Ok((entry >> 4) as usize); }
            let (mut code, mut first, mut index) = (0usize, 0usize, 0usize);
            for len in 1..=self.max {
                if b.count < len { return Err(Stop::Input); }
                code |= (b.hold >> (len - 1)) as usize & 1;
                let n = self.count[len as usize] as usize;
                if code < first + n { b.drop(len); return Ok(self.symbols[index + code - first] as usize); }
                index += n;
                first = (first + n) << 1;
                code <<= 1;
            }
            Err(Stop::Bad)
        }
    }

    fn fixed_codes() -> Rc<[Huffman; 2]> {
        let codes = [Huffman::new(&fixed_lengths(), true), Huffman::new(&[5; 32], true)];
        Rc::new(codes.map(|c| c.unwrap_or_else(|_| unreachable!())))
    }

    fn dynamic_codes(b: &mut Bits) -> Result<Rc<[Huffman; 2]>, Stop> {
        let (literals, distances, codes) = (b.take(5)? as usize + 257, b.take(5)? as usize + 1, b.take(4)? as usize + 4);
        if literals > 286 || distances > 30 { return Err(Stop::Bad); }
        let mut lengths = [0u8; 19];
        for c in &CODE_ORDER[..codes] { lengths[*c] = b.take(3)? as u8; }
        let codes = Huffman::new(&lengths, true)?;
        let mut lengths = vec![];
        while lengths.len() < literals + distances {
            let (len, times) = match codes.decode(b)? {
                16 => (*lengths.last().ok_or(Stop::Bad)?, 3 + b.take(2)?),
                17 => (0, 3 + b.take(3)?),
                18 => (0, 11 + b.take(7)?),
                len => (len as u8, 1),
            };
            lengths.extend(std::iter::repeat(len).take(times as usize));
        }
        if lengths.len() > literals + distances || lengths[LITERALS] == 0 { return Err(Stop::Bad); }
        Ok(Rc::new([Huffman::new(&lengths[..literals], false)?, Huffman::new(&lengths[literals..], false)?]))
    }

    impl Inflate {
        fn new(bits: i32) -> Option<Self> {
            let size = if bits < 0 { -bits } else if bits < 48 { bits & 15 } else { bits };
            if size != 0 && !(8..=15).contains(&size) { return None; }
            let mut i = Self {
                mode: Mode::Header, wbits: bits, max_bits: size as u32, w_size: 0, last: false, gzip: false, dictionary: 0, has_dictionary: false,
                tail: vec![], hold: 0, bits: 0, window: vec![], check: 1, total: 0, copy: (0, 0),
            };
            i.reset();
            Some(i)
        }

        fn reset(&mut self) {
            self.mode = if self.wbits < 0 { Mode::Type } else { Mode::Header };
            self.w_size = 1 << if self.max_bits == 0 { 15 } else { self.max_bits };
            (self.last, self.gzip, self.has_dictionary, self.hold, self.bits, self.check, self.total) = (false, false, false, 0, 0, 1, 0);
            self.copy = (0, 0);
            self.tail.clear();
            self.window.clear();
        }

        fn history(&self) -> &[u8] { &self.window[self.window.len().saturating_sub(self.w_size)..] }

        fn set_dictionary(&mut self, dictionary: &[u8]) -> Code {
            if self.wbits >= 0 {
                if !matches!(self.mode, Mode::Dictionary) { return Code::StreamError; }
                if adler32(1, dictionary) != self.dictionary { return Code::DataError; }
            }
            self.window.extend(dictionary);
            self.has_dictionary = true;
            Code::Ok
        }

        fn run(&mut self, io: &mut Io) -> Code {
            let kept = self.tail.len();
            let joined = if kept > 0 { [&std::mem::take(&mut self.tail)[..], &io.input[io.pos..]].concat() } else { vec![] };
            let data = if kept > 0 { &joined[..] } else { &io.input[io.pos..] };
            if self.window.len() > self.w_size + (1 << 16) { self.window.drain(..self.window.len() - self.w_size); }
            let start = self.window.len();
            let mut b = Bits { data, pos: 0, hold: self.hold, count: self.bits };
            let code = loop {
                let before = b;
                match self.step(&mut b, start, io.room) {
                    Ok(None) => {}
                    Ok(Some(code)) => break code,
                    Err(Stop::Input) => {
                        // Start this step again with more input.
                        if !matches!(self.mode, Mode::Codes(_) | Mode::Stored(_)) { b = before; }
                        b.finish();
                        self.tail = data[b.pos..].to_vec();
                        b.pos = data.len();
                        break if data.len() > kept || self.window.len() > start { Code::Ok } else { Code::BufError };
                    }
                    Err(Stop::Bad) => { self.mode = Mode::Bad; break Code::DataError; }
                }
            };
            b.finish();
            (self.hold, self.bits) = (b.hold, b.count);
            if b.pos < kept { self.tail = joined[b.pos..kept].to_vec(); }
            io.pos += b.pos.saturating_sub(kept);
            let produced = &self.window[start..];
            io.room -= produced.len();
            io.out.extend(produced);
            if !matches!(self.mode, Mode::Trailer | Mode::Done) { self.update_check(start); }
            code
        }

        fn update_check(&mut self, start: usize) {
            let data = &self.window[start..];
            if self.wbits < 0 { return; }
            self.check = if self.gzip { crc32(self.check, data) } else { adler32(self.check, data) };
            self.total = self.total.wrapping_add(data.len() as u32);
        }

        /// One step of the stream. Some: stop with this code.
        fn step(&mut self, b: &mut Bits, start: usize, room: usize) -> Result<Option<Code>, Stop> {
            match &mut self.mode {
                Mode::Header => {
                    let word = { b.need(16)?; b.hold as u32 & 0xffff };
                    if self.wbits >= 16 && word == 0x8b1f { self.gzip_header(b)?; self.mode = Mode::Type; return Ok(None); }
                    let (method, flags) = (word & 0xff, word >> 8);
                    let bits = (method >> 4) + 8;
                    if (16..32).contains(&self.wbits) || (method << 8 | flags) % 31 != 0 || method & 15 != 8 || bits > 15
                        || self.max_bits != 0 && bits > self.max_bits { return Err(Stop::Bad); }
                    b.drop(16);
                    if flags & 0x20 != 0 { self.dictionary = b.take(32)?.swap_bytes(); self.mode = Mode::Dictionary; } else { self.mode = Mode::Type; }
                    if self.max_bits == 0 { self.w_size = 1 << bits; }
                }
                Mode::Dictionary if self.has_dictionary => self.mode = Mode::Type,
                Mode::Dictionary => return Ok(Some(Code::NeedDict)),
                Mode::Type if self.last => { b.align(); self.update_check(start); self.mode = Mode::Trailer; }
                Mode::Type => {
                    let last = b.take(1)? == 1;
                    self.mode = match b.take(2)? {
                        0 => {
                            b.align();
                            let word = b.take(32)?;
                            if word & 0xffff != !word >> 16 { return Err(Stop::Bad); }
                            Mode::Stored(word as usize & 0xffff)
                        }
                        1 => Mode::Codes(fixed_codes()),
                        2 => Mode::Codes(dynamic_codes(b)?),
                        _ => return Err(Stop::Bad),
                    };
                    self.last = last;
                }
                Mode::Stored(0) => self.mode = Mode::Type,
                Mode::Stored(left) => {
                    b.finish();
                    let n = (*left).min(room - (self.window.len() - start)).min(b.data.len() - b.pos);
                    if n == 0 { return if b.pos == b.data.len() { Err(Stop::Input) } else { Ok(Some(Code::Ok)) }; }
                    self.window.extend(&b.data[b.pos..b.pos + n]);
                    b.pos += n;
                    *left -= n;
                }
                Mode::Codes(codes) => {
                    let codes = codes.clone();
                    let limit = start.saturating_add(room);
                    let history = start.min(self.w_size);
                    loop {
                        fiber::work(8);
                        let at = self.window.len();
                        if self.copy.0 > 0 {
                            let (n, dist) = (self.copy.0.min(limit - at), self.copy.1);
                            if n == 0 { return Ok(Some(Code::Ok)); }
                            if dist >= n { self.window.extend_from_within(at - dist..at - dist + n); }
                            else { for i in 0..n { self.window.push(self.window[at - dist + i]); } }
                            self.copy.0 -= n;
                            continue;
                        }
                        let before = *b;
                        let step = |b: &mut Bits| -> Result<(usize, usize), Stop> {
                            let symbol = codes[0].decode(b)?;
                            if symbol <= LITERALS { return Ok((symbol, 0)); }
                            let i = symbol - LITERALS - 1;
                            let len = *LENGTH_BASE.get(i).ok_or(Stop::Bad)? as usize + b.take(LENGTH_EXTRA[i].into())? as usize;
                            let i = codes[1].decode(b)?;
                            Ok((len, *DIST_BASE.get(i).ok_or(Stop::Bad)? as usize + b.take(DIST_EXTRA[i].into())? as usize))
                        };
                        let (n, dist) = step(b).inspect_err(|_| *b = before)?;
                        if dist == 0 && n == LITERALS { self.mode = Mode::Type; return Ok(None); }
                        if dist == 0 {
                            if at >= limit { *b = before; return Ok(Some(Code::Ok)); }
                            self.window.push(n as u8);
                        } else if dist > history + at - start { return Err(Stop::Bad); } else { self.copy = (n, dist); }
                    }
                }
                Mode::Trailer => {
                    if self.wbits >= 0 {
                        let check = b.take(32)?;
                        if self.check != if self.gzip { check } else { check.swap_bytes() } { return Err(Stop::Bad); }
                        if self.gzip && b.take(32)? != self.total { return Err(Stop::Bad); }
                    }
                    self.mode = Mode::Done;
                }
                Mode::Done => return Ok(Some(Code::StreamEnd)),
                Mode::Bad => return Err(Stop::Bad),
            }
            Ok(None)
        }

        fn gzip_header(&mut self, b: &mut Bits) -> Result<(), Stop> {
            let from = b.pos - (b.count / 8) as usize;
            b.drop(16);
            let (method, flags) = (b.take(8)?, b.take(8)?);
            if method != 8 || flags & 0xe0 != 0 { return Err(Stop::Bad); }
            b.take(32)?;
            b.take(16)?;
            if flags & 4 != 0 { for _ in 0..b.take(16)? { b.take(8)?; } }
            for flag in [8, 16] { if flags & flag != 0 { while b.take(8)? != 0 {} } }
            if flags & 2 != 0 {
                let crc = crc32(0, &b.data[from..b.pos - (b.count / 8) as usize]);
                if b.take(16)? != crc & 0xffff { return Err(Stop::Bad); }
            }
            (self.gzip, self.check) = (true, 0);
            Ok(())
        }
    }
}

/// ETS tables and match specifications (erl_db*.c).
pub mod ets {
    use super::*;
    use std::ops::Bound;

    /// The first key and the last one, if they are known.
    type Limits<'a> = (Option<&'a Term>, Option<&'a Term>);

    /// Where a table keeps its rows, by key. The rows of a key stay together, and the keys are in the
    /// order of terms. To add a way: implement the trait and put it in `rows_for`. KYLIX_ETS=name
    /// chooses it for a run.
    trait Rows {
        fn keys(&self) -> usize;
        fn clear(&mut self);
        fn has(&self, k: &Term) -> bool;
        fn get(&self, k: &Term) -> Vec<Term>;
        /// The element at `at` of the rows of a key.
        fn element(&self, k: &Term, at: usize) -> Vec<Option<Term>> {
            self.get(k).iter().map(|r| if let Term::Tuple(r) = r { r.get(at).cloned() } else { None }).collect()
        }
        /// The row becomes the only one of its key. Whether the key is new.
        fn put(&mut self, key: &Term, row: Term) -> bool;
        /// Change the rows of a key, none if it is new. A key left without rows disappears.
        fn edit(&mut self, key: &Term, change: &mut dyn FnMut(&mut Vec<Term>));
        fn remove(&mut self, k: &Term) -> Vec<Term>;
        /// The rows of the first key after (or before) `from`; of the first (or last) without it.
        fn step(&self, from: Option<&Term>, back: bool) -> Vec<Term>;
        /// The rows of each key within the limits, until `f` is false. Those that no pattern matches may be
        /// left out, and the elements without their bit in `columns` may be [].
        fn visit(&self, limits: Limits, back: bool, patterns: &[&Pattern], columns: u64, f: &mut dyn FnMut(&[Term]) -> bool);
        /// The size that ets:info/2 tells, in words. Programs limit their caches by it, some of them
        /// asking before each row goes in: it is about what the table takes, and known without looking.
        fn words(&self) -> usize;
        /// Called once a second.
        fn cool(&mut self) {}
    }

    fn rows_for(keypos: usize, exact: bool) -> Box<dyn Rows> {
        static NAME: std::sync::OnceLock<String> = std::sync::OnceLock::new();
        match NAME.get_or_init(|| std::env::var("KYLIX_ETS").unwrap_or_default()).as_str() {
            "" | "packed" => Box::new(packed::Packed::new(keypos, exact)),
            "terms" => Box::new(Terms { exact, rows: BTreeMap::new() }),
            name => { eprintln!("KYLIX_ETS: no tables {name:?}"); std::process::exit(1) }
        }
    }

    /// The bytes of all the tables.
    pub fn memory(vm: &Vm) -> usize { vm.ets_tables.values().map(|t| (300 + t.rows.words()) * 8).sum() }

    pub fn cool(vm: &mut Vm) { for tab in vm.ets_tables.values_mut() { tab.rows.cool(); } }

    /// Key of a table: ordered_set compares 1 and 1.0 as equal, the others do not.
    #[derive(Clone)]
    struct Key(Term, bool);
    impl PartialEq for Key { fn eq(&self, other: &Self) -> bool { self.cmp(other) == Ordering::Equal } }
    impl Eq for Key {}
    impl PartialOrd for Key { fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) } }
    impl Ord for Key { fn cmp(&self, other: &Self) -> Ordering { term_cmp(&self.0, &other.0, self.1) } }

    /// The rows as terms, always ready to use.
    struct Terms { exact: bool, rows: BTreeMap<Key, Vec<Term>> }

    impl Terms { fn key(&self, k: &Term) -> Key { Key(k.clone(), self.exact) } }

    impl Rows for Terms {
        fn keys(&self) -> usize { self.rows.len() }
        fn clear(&mut self) { self.rows.clear(); }
        fn has(&self, k: &Term) -> bool { self.rows.contains_key(&self.key(k)) }
        fn get(&self, k: &Term) -> Vec<Term> { self.rows.get(&self.key(k)).cloned().unwrap_or_default() }
        fn put(&mut self, key: &Term, row: Term) -> bool {
            let key = self.key(key);
            // An equal key of an ordered_set may be another term.
            let old = if self.exact { None } else { self.rows.remove(&key) };
            self.rows.insert(key, vec![row]).or(old).is_none()
        }
        fn edit(&mut self, key: &Term, change: &mut dyn FnMut(&mut Vec<Term>)) {
            let key = self.key(key);
            let rows = self.rows.entry(key.clone()).or_default();
            change(rows);
            if rows.is_empty() { self.rows.remove(&key); }
        }
        fn remove(&mut self, k: &Term) -> Vec<Term> { self.rows.remove(&self.key(k)).unwrap_or_default() }
        fn step(&self, from: Option<&Term>, back: bool) -> Vec<Term> {
            let at = from.map_or(Bound::Unbounded, |k| Bound::Excluded(self.key(k)));
            let found = if back { self.rows.range((Bound::Unbounded, at)).next_back() } else { self.rows.range((at, Bound::Unbounded)).next() };
            found.map(|(_, rows)| rows.clone()).unwrap_or_default()
        }
        fn visit(&self, limits: Limits, back: bool, _: &[&Pattern], _: u64, f: &mut dyn FnMut(&[Term]) -> bool) {
            let at = |k: Option<&Term>| k.map_or(Bound::Unbounded, |k| Bound::Included(self.key(k)));
            let mut range = self.rows.range((at(limits.0), at(limits.1)));
            let f = &mut |rows: &[Term]| { fiber::work(30); f(rows) };
            if back { range.rev().all(|(_, r)| f(r)); } else { range.all(|(_, r)| f(r)); }
        }
        fn words(&self) -> usize { self.rows.values().flatten().map(|r| 4 + term_words(r)).sum() }
    }

    /// Rows as bytes, one block for those of a key. A row is packed when it enters the table. One that
    /// is read twice or changed becomes a term again, and is packed when it goes a second without use.
    mod packed {
        use super::*;
        use std::cell::{Cell, RefCell};
        use std::collections::btree_map::Entry;

        // First byte of a term. Small integers, tuples, binaries and atoms have their value in it.
        const INT: u8 = 0x80;
        const FLOAT: u8 = 0x81;
        const ATOM: u8 = 0x82;
        const NIL: u8 = 0x83;
        const PID: u8 = 0x84;
        const PORT: u8 = 0x85;
        const REF: u8 = 0x86;
        /// A term as it is, for what is big or has no other form.
        const RAW: u8 = 0x87;
        const MAP: u8 = 0x88;
        const TUPLE: u8 = 0x89;
        const LIST: u8 = 0x8a;
        /// A list of bytes.
        const TEXT: u8 = 0x8b;
        const BITS: u8 = 0x8c;
        const BIN: u8 = 0x8d;
        const TUPLES: u8 = 0x90;
        const BINS: u8 = 0xa0;
        const ATOMS: u8 = 0xe0;

        /// The most bytes of a part of a row: when others share it too, and when not. A bigger one
        /// stays as a term, so that using the row costs little.
        const SHARED: usize = 256;
        const OWN: usize = 16 << 10;
        const RAW_SIZE: usize = std::mem::size_of::<Term>();
        /// The most rows ready to use, and the most of one key to pack.
        const HOT: usize = 256;
        const GROUP: usize = 32;

        #[derive(Default)]
        struct Writer { out: Vec<u8>, raws: Vec<(usize, Term)> }

        impl Writer {
            fn number(&mut self, mut n: u64) {
                while n > 127 { self.out.push(n as u8 | 128); n >>= 7; }
                self.out.push(n as u8);
            }
            fn tagged(&mut self, tag: u8, n: u64) { self.out.push(tag); self.number(n); }

            fn raw(&mut self, t: &Term) {
                self.out.push(RAW);
                self.raws.push((self.out.len(), t.clone()));
                self.out.extend([0; RAW_SIZE]);
            }

            /// Write something with parts. If it takes too many bytes it goes as it is.
            fn parts(&mut self, t: &Term, owners: usize, write: impl FnOnce(&mut Self, usize) -> bool) {
                let (start, raws) = (self.out.len(), self.raws.len());
                if write(self, start + if owners > 1 { SHARED } else { OWN }) { return; }
                self.out.truncate(start);
                self.raws.truncate(raws);
                self.raw(t);
            }

            fn tuple(&mut self, v: &[Term]) {
                if v.len() < 16 { self.out.push(TUPLES + v.len() as u8); } else { self.tagged(TUPLE, v.len() as u64); }
            }

            fn term(&mut self, t: &Term) {
                match t {
                    Term::Int(n @ 0..=127) => self.out.push(*n as u8),
                    Term::Int(n) => self.tagged(INT, ((n << 1) ^ (n >> 63)) as u64),
                    Term::Float(f) => { self.out.push(FLOAT); self.out.extend(f.to_le_bytes()); }
                    Term::Atom(a @ 0..=31) => self.out.push(ATOMS + *a as u8),
                    Term::Atom(a) => self.tagged(ATOM, *a as u64),
                    Term::Nil => self.out.push(NIL),
                    Term::Pid(n) => self.tagged(PID, *n),
                    Term::Port(n) => self.tagged(PORT, *n),
                    Term::Ref(n) => self.tagged(REF, *n),
                    Term::Bin(b) if b.bit_offset() % 8 == 0 && b.bit_len() <= SHARED * 8 => {
                        let n = b.bit_len().div_ceil(8);
                        if b.bit_len() % 8 != 0 { self.tagged(BITS, b.bit_len() as u64); }
                        else if n < 64 { self.out.push(BINS + n as u8); }
                        else { self.tagged(BIN, n as u64); }
                        self.out.extend(&b.bytes()[b.bit_offset() / 8..][..n]);
                    }
                    Term::Tuple(v) => self.parts(t, v.owners(), |w, end| {
                        w.tuple(v);
                        v.iter().all(|t| { w.term(t); w.out.len() <= end })
                    }),
                    Term::Map(m) => self.parts(t, Rc::strong_count(m), |w, end| {
                        w.tagged(MAP, m.len() as u64);
                        m.iter().all(|(k, v)| { w.term(&k.0); w.term(v); w.out.len() <= end })
                    }),
                    Term::Cons(c) => self.parts(t, c.owners(), |w, end| {
                        let (mut n, mut text, mut l) = (0, true, t.cells());
                        for x in &mut l {
                            n += 1;
                            text &= matches!(*x, Term::Int(0..=255));
                            if w.out.len() + n > end { return false; }
                        }
                        text &= l.at_end();
                        w.tagged(if text { TEXT } else { LIST }, n as u64);
                        for x in t.cells() {
                            match &*x { Term::Int(b) if text => w.out.push(*b as u8), h => w.term(h) }
                            if w.out.len() > end { return false; }
                        }
                        if !text { w.term(l.rest()); }
                        true
                    }),
                    _ => self.raw(t),
                }
            }
        }

        /// Reads what `Writer` wrote.
        #[derive(Clone, Copy)]
        struct Reader<'a>(&'a [u8]);

        impl<'a> Reader<'a> {
            fn byte(&mut self) -> u8 { let b = self.0[0]; self.0 = &self.0[1..]; b }
            fn take(&mut self, n: usize) -> &'a [u8] { let (a, b) = self.0.split_at(n); self.0 = b; a }
            fn number(&mut self) -> u64 {
                let (mut n, mut shift) = (0, 0);
                loop {
                    let b = self.byte();
                    n |= ((b & 127) as u64) << shift;
                    if b < 128 { return n; }
                    shift += 7;
                }
            }

            /// The number of elements of the tuple here.
            fn tuple(&mut self) -> usize { match self.byte() { TUPLE => self.number() as usize, b => (b - TUPLES) as usize } }

            fn raw(&mut self) -> Term {
                let at = self.take(RAW_SIZE).as_ptr() as *const Term;
                // SAFETY: `block` put a term here, which the block owns: this makes a copy.
                unsafe { (*std::mem::ManuallyDrop::new(at.read_unaligned())).clone() }
            }

            fn term(&mut self) -> Term {
                let tag = self.byte();
                match tag {
                    0..=0x7f => Term::Int(tag as i64),
                    INT => { let n = self.number(); Term::Int((n >> 1) as i64 ^ -((n & 1) as i64)) }
                    FLOAT => Term::Float(f64::from_le_bytes(self.take(8).try_into().unwrap())),
                    ATOM => Term::Atom(self.number() as AtomId),
                    NIL => Term::Nil,
                    PID => Term::Pid(self.number()),
                    PORT => Term::Port(self.number()),
                    REF => Term::Ref(self.number()),
                    RAW => self.raw(),
                    MAP => { let n = self.number(); Term::Map(Rc::new((0..n).map(|_| (OrdTerm(self.term()), self.term())).collect())) }
                    TUPLE => { let n = self.number(); Term::tuple((0..n).map(|_| self.term()).collect()) }
                    LIST => {
                        let n = self.number();
                        let items: Vec<Term> = (0..n).map(|_| self.term()).collect();
                        let tail = self.term();
                        Term::list_with(items, tail)
                    }
                    TEXT => { let n = self.number() as usize; Term::text(self.take(n), Term::Nil) }
                    BITS => { let n = self.number() as usize; Term::Bin(BinVal::new(self.take(n.div_ceil(8)).to_vec(), n)) }
                    BIN => { let n = self.number() as usize; Term::Bin(BinVal::copy(self.take(n))) }
                    TUPLES..=0x9f => Term::Tuple(Tuple::with((tag - TUPLES) as usize, |_| self.term())),
                    BINS..=0xdf => Term::Bin(BinVal::copy(self.take((tag - BINS) as usize))),
                    ATOMS..=0xff => Term::Atom((tag - ATOMS) as AtomId),
                    0x8e..=0x8f => unreachable!(),
                }
            }

            /// A row with some of its elements, and [] for the others.
            fn row(&mut self, columns: u64) -> Term {
                if columns == u64::MAX { return self.term(); }
                Term::tuple((0..self.tuple()).map(|i| {
                    if i >= 64 || columns >> i & 1 != 0 { self.term() } else { self.skip(&mut |_| {}); Term::Nil }
                }).collect())
            }

            /// Go past a term. `raw` gets the place of each one written as it is.
            fn skip(&mut self, raw: &mut dyn FnMut(*const u8)) {
                let tag = self.byte();
                let parts = match tag {
                    INT | ATOM | PID | PORT | REF => { self.number(); 0 }
                    FLOAT => { self.take(8); 0 }
                    RAW => { raw(self.take(RAW_SIZE).as_ptr()); 0 }
                    MAP => 2 * self.number(),
                    TUPLE => self.number(),
                    LIST => self.number() + 1,
                    TEXT | BIN => { let n = self.number() as usize; self.take(n); 0 }
                    BITS => { let n = self.number() as usize; self.take(n.div_ceil(8)); 0 }
                    TUPLES..=0x9f => (tag - TUPLES) as u64,
                    BINS..=0xdf => { self.take((tag - BINS) as usize); 0 }
                    _ => 0,
                };
                for _ in 0..parts { self.skip(raw); }
            }

            /// Compare a term with the one here. If they are equal, it goes past it.
            fn cmp(&mut self, t: &Term, exact: bool) -> Ordering {
                match (t, self.0[0]) {
                    (Term::Int(a), b @ 0..=0x7f) => { self.byte(); a.cmp(&(b as i64)) }
                    (Term::Bin(a), b @ BINS..=0xdf) if a.is_byte_aligned() => { self.byte(); a.as_slice().cmp(self.take((b - BINS) as usize)) }
                    (Term::Tuple(a), TUPLE | TUPLES..=0x9f) => {
                        let n = self.tuple();
                        if a.len() != n { return a.len().cmp(&n); }
                        a.iter().map(|t| self.cmp(t, exact)).find(|c| c.is_ne()).unwrap_or(Ordering::Equal)
                    }
                    _ => term_cmp(t, &self.term(), exact),
                }
            }

            /// Whether the term here may match a pattern. It goes past it if so.
            fn may_match(&mut self, p: &Pattern) -> bool {
                match (p, self.0[0]) {
                    (Pattern::Const(t), _) => return self.cmp(t, true).is_eq(),
                    (Pattern::Tuple(v), TUPLE | TUPLES..=0x9f) => return self.tuple() == v.len() && v.iter().all(|p| self.may_match(p)),
                    (Pattern::Tuple(_), tag) => if tag != RAW { return false; },
                    (Pattern::Map(_), tag) => if !matches!(tag, MAP | RAW) { return false; },
                    (Pattern::Cons(_), tag) => if !matches!(tag, LIST | TEXT | RAW) { return false; },
                    _ => {}
                }
                self.skip(&mut |_| {});
                true
            }
        }

        // The rows of a key are behind a word whose low bits tell what it is: a block of bytes, a `Ready`
        // or, only to look for a key, a `Probe`. Rows with few bytes, as those of an index, have no
        // block: they are in the word itself and in the next ones.
        const READY: usize = 1;
        const PROBE: usize = 2;
        const SMALL: usize = 3;
        const WHAT: usize = 3;

        /// `words` is what the rows took when they were packed, until they are again. `stale`: something
        /// other than small integers and atoms changed since then.
        struct Ready { keypos: usize, exact: bool, used: Cell<bool>, words: usize, stale: bool, rows: Vec<Term> }
        struct Probe<'a> { key: &'a Term, exact: bool }

        /// A block has its size, the position of the key, flags, the number of rows and the rows. With
        /// terms as they are, their size in words is at the end.
        const HEAD: usize = 6;
        const EXACT: u8 = 1;
        const HAS_RAW: u8 = 2;

        /// A key in the tree: numbers in the order of the keys, which often are enough, and its rows.
        #[repr(C)]
        struct Slot { order: u64, word: Cell<usize>, more: Cell<[usize; 2]> }
        /// Of the bytes of a small one, the first has its size too, the next ones the position of the key
        /// and the flags.
        const FEW: usize = 21;

        /// The first bits of a key, written so that they compare as the keys do. If they differ, nothing
        /// else has to be read, and rows of other pages stay where they are.
        struct Order { bits: u64, left: u32, exact: bool }

        impl Order {
            fn add(&mut self, value: u64, n: u32) {
                if n >= self.left { return self.end(value, n); }
                self.left -= n;
                self.bits |= value << self.left;
            }
            /// The last ones: what follows can not be known from these.
            fn end(&mut self, value: u64, n: u32) {
                if self.left > 0 { self.bits |= if n > self.left { value >> (n - self.left) } else { value << (self.left - n) }; }
                self.left = 0;
            }
            /// This is more than all that starts with the same bits.
            fn most(&mut self) { if self.left > 0 { self.bits |= u64::MAX >> (64 - self.left); } self.left = 0; }

            /// A float has the bits of the integer below. What goes after is `most` if it is more than it.
            fn number(&mut self, t: &Term) {
                let (n, f) = match t {
                    Term::Int(n) => (*n, *n as f64),
                    Term::Float(f) => (*f as i64, *f),
                    _ => { let f = if cmp_numbers(t, &Term::Int(0)).is_lt() { f64::NEG_INFINITY } else { f64::INFINITY }; (0, f) }
                };
                if f < 0.0 || f >= (1 << 30) as f64 {
                    self.add(if f < 0.0 { 0 } else { 3 }, 2);
                    // Big integers are beyond these.
                    let most = (1u64 << 63) as f64;
                    let f = f.clamp(-most, most);
                    let bits = f.to_bits() ^ ((f.to_bits() as i64 >> 63) as u64 >> 1);
                    return self.end(bits, 64);
                }
                if n < 1 << 14 { self.add(1 << 14 | n as u64, 16); } else { self.add(2 << 30 | n as u64, 32); }
                if matches!(t, Term::Float(_)) && (self.exact || f.fract() != 0.0) { self.most(); }
            }

            fn term(&mut self, t: &Term) {
                if self.left == 0 { return; }
                self.add(t.type_rank() as u64, 4);
                match t {
                    Term::Int(_) | Term::Float(_) | Term::BigInt(_) => self.number(t),
                    Term::Nil => {}
                    Term::Tuple(v) => {
                        self.add(v.len().min(15) as u64, 4);
                        if v.len() >= 15 { self.left = 0; }
                        for t in v.iter() { if self.left == 0 { return; } self.term(t); }
                    }
                    Term::Cons(_) => {
                        // 0 is for the end, 1 for less than 0 and 255 for what is more than a byte.
                        let mut cells = t.cells();
                        for x in &mut cells {
                            match &*x {
                                Term::Int(n @ 0..=252) => self.add(*n as u64 + 2, 8),
                                x => {
                                    let low = x.is_number() && cmp_numbers(x, &Term::Int(253)).is_lt();
                                    if !low { return self.end(255, 8); }
                                    let Term::Float(f) = x else { return self.end(1, 8) };
                                    if *f < 0.0 { return self.end(1, 8); }
                                    self.add(*f as u64 + 2, 8);
                                    if self.exact || f.fract() != 0.0 { return self.most(); }
                                }
                            }
                            if self.left == 0 { return; }
                        }
                        match cells.rest() { Term::Nil => self.add(0, 8), Term::Bin(_) | Term::NativeRec(_) | Term::CatchTag { .. } => self.most(), _ => self.left = 0 }
                    }
                    Term::Atom(a) => self.end(atom_order(*a), 64),
                    Term::Bin(b) => {
                        let (at, n) = (b.bit_offset(), b.bit_len().min(64));
                        let mut first = 0u128;
                        for i in 0..9 { first = first << 8 | b.bytes().get(at / 8 + i).filter(|_| i * 8 < n + at % 8).copied().unwrap_or(0) as u128; }
                        let first = (first >> (8 - at % 8)) as u64;
                        self.end(if n == 0 { 0 } else { first & u64::MAX << (64 - n) }, 64);
                    }
                    _ => self.left = 0,
                }
            }
        }

        fn order(t: &Term, exact: bool) -> u64 {
            let mut o = Order { bits: 0, left: 64, exact };
            o.term(t);
            o.bits
        }

        /// Whether the order says all of the key: a small integer, or an equal float if they are the same key.
        fn complete(order: u64) -> bool { matches!(order >> 58, 1 | 2) && order.trailing_zeros() >= 28 }

        impl Slot {
            fn what(&self) -> usize { self.word.get() & WHAT }
            fn address(&self) -> *mut u8 { (self.word.get() & !WHAT) as *mut u8 }
            fn probe(p: &Probe) -> Slot { Slot { order: order(p.key, p.exact), word: Cell::new(p as *const Probe as usize | PROBE), more: Cell::default() } }

            fn ready(&self) -> Option<&Ready> {
                // SAFETY: the word says that it is a Ready, which only `clear` takes from here.
                (self.what() == READY).then(|| unsafe { &*(self.address() as *const Ready) })
            }

            /// The bytes of a block.
            fn block(&self) -> &[u8] {
                // SAFETY: a block starts with its size.
                unsafe { let at = self.address(); std::slice::from_raw_parts(at, *(at as *const u32) as usize) }
            }

            /// The position of the key, the flags and the bytes with the rows.
            fn packed(&self) -> (u8, u8, &[u8]) {
                if self.what() == SMALL {
                    // SAFETY: the words after `order` have these bytes, and do not change while they are read.
                    let b = unsafe { &*(self as *const Slot as *const [u8; 32]) };
                    return (b[9], b[10], &b[11..11 + (b[8] >> 2) as usize]);
                }
                let b = self.block();
                (b[4], b[5], &b[HEAD..])
            }

            /// The number of packed rows, and where they are.
            fn packed_rows(&self) -> (usize, Reader<'_>) {
                let mut r = Reader(self.packed().2);
                (r.number() as usize, r)
            }

            fn rows(&self, to: &mut Vec<Term>) {
                match self.ready() {
                    Some(r) => to.extend_from_slice(&r.rows),
                    None => { let (n, mut r) = self.packed_rows(); to.extend((0..n).map(|_| r.term())); }
                }
            }

            /// The key as a term, or where it is in the block, and whether 1 and 1.0 are different.
            fn key(&self) -> (Result<&Term, Reader<'_>>, bool) {
                match self.what() {
                    // SAFETY: a probe lives as long as the search.
                    PROBE => unsafe { let p = &*(self.address() as *const Probe); (Ok(p.key), p.exact) },
                    READY => {
                        let r = self.ready().unwrap();
                        let Term::Tuple(row) = &r.rows[0] else { unreachable!() };
                        (Ok(&row[r.keypos - 1]), r.exact)
                    }
                    _ => {
                        let (keypos, flags, b) = self.packed();
                        let mut r = Reader(b);
                        r.number();
                        r.tuple();
                        for _ in 1..keypos { r.skip(&mut |_| {}); }
                        (Err(r), flags & EXACT != 0)
                    }
                }
            }

            /// What it takes, in words.
            fn words(&self) -> usize {
                match self.what() {
                    READY => self.ready().unwrap().words,
                    SMALL => 4,
                    PROBE => 0,
                    _ => {
                        let b = self.block();
                        let raws = if b[5] & HAS_RAW != 0 { u64::from_ne_bytes(b[b.len() - 8..].try_into().unwrap()) } else { 0 };
                        4 + b.len().div_ceil(8) + raws as usize
                    }
                }
            }

            fn clear(&self) {
                match self.what() {
                    // SAFETY: it was a Box, and the word that had it gets another value.
                    READY => drop(unsafe { Box::from_raw(self.address() as *mut Ready) }),
                    PROBE | SMALL => {}
                    _ => {
                        let size = self.block().len();
                        if self.block()[5] & HAS_RAW != 0 {
                            let (n, mut r) = self.packed_rows();
                            // SAFETY: each one is a term that the block owns.
                            for _ in 0..n { r.skip(&mut |at| drop(unsafe { (at as *const Term).read_unaligned() })); }
                        }
                        // SAFETY: `pack` got it with this layout.
                        unsafe { std::alloc::dealloc(self.address(), layout(size)); }
                    }
                }
                self.word.set(PROBE);
            }

            fn set_ready(&self, r: Ready) { self.clear(); self.word.set(Box::into_raw(Box::new(r)) as usize | READY); }

            /// `known`: the words of these rows, if they were packed before.
            fn pack(&self, rows: &[Term], keypos: usize, exact: bool, known: Option<usize>) {
                let mut w = Writer::default();
                w.out.reserve(64);
                w.out.extend([0; HEAD]);
                w.number(rows.len() as u64);
                for row in rows {
                    let Term::Tuple(row) = row else { unreachable!() };
                    w.tuple(row);
                    for t in row.iter() { w.term(t); }
                }
                if !w.raws.is_empty() {
                    let own = 4 + (w.out.len() + 8).div_ceil(8);
                    let raws = known.map_or_else(|| w.raws.iter().map(|(_, t)| term_words(t)).sum(), |n| n.saturating_sub(own));
                    w.out.extend((raws as u64).to_ne_bytes());
                }
                let size = w.out.len();
                let exact = if exact { EXACT } else { 0 };
                if size <= HEAD + FEW && w.raws.is_empty() {
                    let mut b = [0u8; 24];
                    (b[0], b[1], b[2]) = (SMALL as u8 | ((size - HEAD) as u8) << 2, keypos as u8, exact);
                    b[3..3 + size - HEAD].copy_from_slice(&w.out[HEAD..]);
                    let word = |i: usize| usize::from_le_bytes(b[i * 8..][..8].try_into().unwrap());
                    self.clear();
                    self.word.set(word(0));
                    return self.more.set([word(1), word(2)]);
                }
                w.out[..4].copy_from_slice(&(size as u32).to_ne_bytes());
                w.out[4] = keypos as u8;
                w.out[5] = exact | if w.raws.is_empty() { 0 } else { HAS_RAW };
                // SAFETY: the block has the size of what goes in, and each raw term has its place there.
                unsafe {
                    let block = std::alloc::alloc(layout(size));
                    if block.is_null() { std::alloc::handle_alloc_error(layout(size)); }
                    std::ptr::copy_nonoverlapping(w.out.as_ptr(), block, size);
                    for (at, t) in w.raws { (block.add(at) as *mut Term).write_unaligned(t); }
                    self.clear();
                    self.word.set(block as usize);
                }
            }
        }

        fn layout(size: usize) -> std::alloc::Layout { std::alloc::Layout::from_size_align(size, 8).unwrap() }

        impl Drop for Slot { fn drop(&mut self) { self.clear(); } }
        impl PartialEq for Slot { fn eq(&self, other: &Self) -> bool { self.cmp(other).is_eq() } }
        impl Eq for Slot {}
        impl PartialOrd for Slot { fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) } }
        impl Ord for Slot {
            #[inline(always)]
            fn cmp(&self, other: &Self) -> Ordering {
                if self.order != other.order { return self.order.cmp(&other.order); }
                if complete(self.order) { Ordering::Equal } else { self.cmp_keys(other) }
            }
        }
        impl Slot {
            #[inline(never)]
            fn cmp_keys(&self, other: &Self) -> Ordering {
                match (self.key(), other.key()) {
                    ((Ok(a), exact), (Ok(b), _)) => term_cmp(a, b, exact),
                    ((Ok(a), exact), (Err(mut b), _)) => b.cmp(a, exact),
                    ((Err(mut a), exact), (Ok(b), _)) => a.cmp(b, exact).reverse(),
                    ((Err(mut a), exact), (Err(mut b), _)) => b.cmp(&a.term(), exact),
                }
            }
        }

        pub struct Packed {
            keypos: usize,
            exact: bool,
            rows: BTreeMap<Slot, ()>,
            /// The keys of the rows that are ready to use, the oldest first.
            hot: RefCell<VecDeque<Term>>,
            /// Blocks read a short time ago.
            recent: [Cell<usize>; 8],
            words: Cell<usize>,
        }

        /// Whether the rows are the same, but for small integers and atoms.
        fn alike(a: &Term, b: &Term) -> bool {
            // SAFETY: the kind is the first byte, and those that are not plain have a pointer or a number in the last eight.
            let kind = |t: &Term| unsafe { *(t as *const Term as *const u8) };
            let same = |a: &Term, b: &Term| !a.is_plain() && kind(a) == kind(b) && unsafe { *(a as *const Term as *const u64).add(1) == *(b as *const Term as *const u64).add(1) };
            let (Term::Tuple(a), Term::Tuple(b)) = (a, b) else { return false };
            a.len() == b.len() && a.iter().zip(b.iter()).all(|(a, b)| a.is_plain() && b.is_plain() || same(a, b))
        }

        impl Packed {
            pub fn new(keypos: usize, exact: bool) -> Self {
                Packed { keypos, exact, rows: BTreeMap::new(), hot: RefCell::default(), recent: Default::default(), words: Cell::default() }
            }

            fn find(&self, key: &Term) -> Option<&Slot> {
                self.rows.get_key_value(&Slot::probe(&Probe { key, exact: self.exact })).map(|(s, _)| s)
            }

            /// Whether it was read a short time ago, and from now on it was.
            fn again(&self, slot: &Slot) -> bool {
                let word = slot.word.get();
                if slot.what() == SMALL { return false; }
                self.recent[word >> 4 & 7].replace(word) == word
            }

            /// The words of a slot were `before`.
            fn count(&self, before: usize, slot: &Slot) { self.words.set((self.words.get() + slot.words()).saturating_sub(before)); }

            fn warm(&self, slot: &Slot, key: &Term, rows: Vec<Term>) {
                let was = slot.what() == READY;
                slot.set_ready(Ready { keypos: self.keypos, exact: self.exact, used: Cell::new(false), words: slot.words(), stale: false, rows });
                if !was { self.hot.borrow_mut().push_back(key.clone()); }
            }

            /// Pack the ready rows without use, from the oldest, while there are more than `most`.
            fn pack_idle(&self, most: usize) {
                let count = self.hot.borrow().len();
                for _ in 0..count {
                    if self.hot.borrow().len() <= most { return; }
                    let key = self.hot.borrow_mut().pop_front().unwrap();
                    let Some(slot) = self.find(&key) else { continue };
                    let Some(r) = slot.ready() else { continue };
                    if r.used.replace(false) { self.hot.borrow_mut().push_back(key); continue; }
                    // Many rows of a key stay as they are: a change to one would pack them all again.
                    if r.rows.len() > GROUP || self.keypos > 255 { continue; }
                    let (rows, before) = (r.rows.clone(), r.words);
                    slot.pack(&rows, self.keypos, self.exact, (!r.stale).then_some(before));
                    self.count(before, slot);
                }
            }

            fn range(&self, first: Bound<&Term>, last: Bound<&Term>, back: bool) -> Box<dyn Iterator<Item = &Slot> + '_> {
                // The slots point to these, and are needed only to find where the range starts and ends.
                let probe = |key| Probe { key, exact: self.exact };
                let (first, last) = (first.map(probe), last.map(probe));
                let range = self.rows.range((first.as_ref().map(Slot::probe), last.as_ref().map(Slot::probe)));
                if back { Box::new(range.rev().map(|(s, _)| s)) } else { Box::new(range.map(|(s, _)| s)) }
            }
        }

        impl Rows for Packed {
            fn keys(&self) -> usize { self.rows.len() }
            fn clear(&mut self) { self.rows.clear(); self.hot.borrow_mut().clear(); self.words.set(0); }
            fn has(&self, k: &Term) -> bool { self.find(k).is_some() }

            fn get(&self, k: &Term) -> Vec<Term> {
                let mut rows = vec![];
                let Some(slot) = self.find(k) else { return rows };
                slot.rows(&mut rows);
                if let Some(r) = slot.ready() { r.used.set(true); }
                else if self.again(slot) {
                    self.warm(slot, k, rows.clone());
                    self.pack_idle(HOT);
                }
                rows
            }

            fn element(&self, k: &Term, at: usize) -> Vec<Option<Term>> {
                let Some(slot) = self.find(k) else { return vec![] };
                let pick = |r: &Term| if let Term::Tuple(r) = r { r.get(at).cloned() } else { None };
                if let Some(r) = slot.ready() { r.used.set(true); return r.rows.iter().map(pick).collect(); }
                if self.again(slot) { return self.get(k).iter().map(pick).collect(); }
                let (n, mut r) = slot.packed_rows();
                (0..n).map(|_| {
                    let mut found = None;
                    for i in 0..r.tuple() { if i == at { found = Some(r.term()); } else { r.skip(&mut |_| {}); } }
                    found
                }).collect()
            }

            fn put(&mut self, key: &Term, row: Term) -> bool {
                let (keypos, exact) = (self.keypos, self.exact);
                let probe = Probe { key, exact };
                let again = match self.rows.entry(Slot::probe(&probe)) {
                    Entry::Vacant(e) => {
                        if keypos > 255 { e.key().set_ready(Ready { keypos, exact, used: Cell::new(false), words: 4 + term_words(&row), stale: false, rows: vec![row] }); }
                        else { e.key().pack(&[row], keypos, exact, None); }
                        self.words.set(self.words.get() + e.key().words());
                        e.insert(());
                        return true;
                    }
                    Entry::Occupied(e) => {
                        let slot = e.key();
                        // To pack a few bytes again takes less than to have them ready.
                        if slot.what() == SMALL {
                            slot.pack(&[row], keypos, exact, None);
                            self.words.set((self.words.get() + slot.words()).saturating_sub(4));
                            return false;
                        }
                        let ready = slot.what() == READY;
                        slot.set_ready(Ready { keypos, exact, used: Cell::new(ready), words: slot.words(), stale: true, rows: vec![row] });
                        ready
                    }
                };
                if !again { self.hot.borrow_mut().push_back(key.clone()); self.pack_idle(HOT); }
                false
            }

            fn edit(&mut self, key: &Term, change: &mut dyn FnMut(&mut Vec<Term>)) {
                let probe = Probe { key, exact: self.exact };
                let Some(slot) = self.find(key) else {
                    let mut rows = vec![];
                    change(&mut rows);
                    if rows.is_empty() { return; }
                    let slot = Slot::probe(&probe);
                    if self.keypos > 255 { self.warm(&slot, key, rows); } else { slot.pack(&rows, self.keypos, self.exact, None); }
                    self.count(0, &slot);
                    self.rows.insert(slot, ());
                    return;
                };
                if slot.what() != READY {
                    let mut rows = vec![];
                    slot.rows(&mut rows);
                    self.warm(slot, key, rows);
                }
                // SAFETY: nobody else has the rows: this has the table for itself, and `change` does not see it.
                let ready = unsafe { &mut *(slot.address() as *mut Ready) };
                ready.used.set(true);
                let (first, many) = (ready.rows[0].clone(), ready.rows.len());
                change(&mut ready.rows);
                let now = ready.rows.len();
                if now != many || many > 1 || !alike(&first, &ready.rows[0]) { ready.stale = true; }
                // Many rows are not packed again: the others say how much each one takes.
                let words = ready.words * now / many;
                self.words.set((self.words.get() + words).saturating_sub(ready.words));
                ready.words = words;
                if ready.rows.is_empty() {
                    // The key is in the first row, and the place in the tree is found by it.
                    ready.rows.push(first);
                    self.rows.remove(&Slot::probe(&probe));
                }
                self.pack_idle(HOT);
            }

            fn remove(&mut self, k: &Term) -> Vec<Term> {
                let mut rows = vec![];
                if let Some((slot, _)) = self.rows.remove_entry(&Slot::probe(&Probe { key: k, exact: self.exact })) {
                    self.words.set(self.words.get().saturating_sub(slot.words()));
                    slot.rows(&mut rows);
                }
                rows
            }

            fn step(&self, from: Option<&Term>, back: bool) -> Vec<Term> {
                let mut rows = vec![];
                let from = from.map_or(Bound::Unbounded, Bound::Excluded);
                let (first, last) = if back { (Bound::Unbounded, from) } else { (from, Bound::Unbounded) };
                if let Some(slot) = self.range(first, last, back).next() { slot.rows(&mut rows); }
                rows
            }

            fn visit(&self, limits: Limits, back: bool, patterns: &[&Pattern], columns: u64, f: &mut dyn FnMut(&[Term]) -> bool) {
                let mut rows = vec![];
                let (first, last) = (limits.0.map_or(Bound::Unbounded, Bound::Included), limits.1.map_or(Bound::Unbounded, Bound::Included));
                for slot in self.range(first, last, back) {
                    fiber::work(30);
                    let go = if let Some(r) = slot.ready() { f(&r.rows) } else {
                        let (n, mut r) = slot.packed_rows();
                        if n == 1 && !patterns.iter().any(|p| { let mut r = r; r.may_match(p) }) { continue; }
                        rows.clear();
                        rows.extend((0..n).map(|_| r.row(columns)));
                        f(&rows)
                    };
                    if !go { return; }
                }
            }

            fn words(&self) -> usize { self.words.get() }

            fn cool(&mut self) { self.pack_idle(0); }
        }
    }

    #[derive(Clone, Copy, PartialEq)]
    pub enum Kind { Set, OrderedSet, Bag, DuplicateBag }

    pub struct Table {
        name: AtomId,
        named: bool,
        owner: u64,
        heir: Option<(u64, Term)>,
        keypos: usize,
        kind: Kind,
        /// public, protected or private
        protection: &'static str,
        compressed: bool,
        read: bool,
        write: Term,
        rows: Box<dyn Rows>,
        size: usize,
        /// When it was first fixed, and by which processes.
        fixed: (Term, Vec<u64>),
    }

    impl Table {
        fn key_of<'a>(&self, row: &'a Term) -> Option<&'a Term> { if let Term::Tuple(t) = row { t.get(self.keypos - 1) } else { None } }
        fn set(&self) -> bool { matches!(self.kind, Kind::Set | Kind::OrderedSet) }
        /// Insert a row, which has a key.
        fn insert(&mut self, row: Term) {
            let Term::Tuple(t) = &row else { unreachable!() };
            let key = t[self.keypos - 1].clone();
            if self.set() { self.size += self.rows.put(&key, row) as usize; return; }
            let bag = self.kind == Kind::Bag;
            self.edit(&key, &mut |rows| if !(bag && rows.iter().any(|r| term_eq_exact(r, &row))) { rows.push(row.clone()); });
        }
        fn edit(&mut self, key: &Term, change: &mut dyn FnMut(&mut Vec<Term>)) {
            let (mut before, mut after) = (0, 0);
            self.rows.edit(key, &mut |rows| { before = rows.len(); change(rows); after = rows.len(); });
            self.size = self.size + after - before;
        }
        fn remove(&mut self, k: &Term) -> Vec<Term> {
            let rows = self.rows.remove(k);
            self.size -= rows.len();
            rows
        }
    }

    enum Pattern { Any, Var(usize), Const(Term), Tuple(Vec<Pattern>), Cons(Box<(Pattern, Pattern)>), Map(Vec<(Term, Pattern)>) }
    enum Expr { Row, Vars, Var(usize), Const(Term), Tuple(Vec<Expr>), Cons(Box<(Expr, Expr)>), Map(Vec<(Expr, Expr)>), Call(AtomId, Vec<Expr>) }
    struct Clause { vars: Vec<usize>, pattern: Pattern, guards: Vec<Expr>, body: Vec<Expr> }
    type Spec = Vec<Clause>;

    const GUARDS: &[(&str, usize)] = &[
        ("is_atom", 1), ("is_float", 1), ("is_integer", 1), ("is_list", 1), ("is_number", 1), ("is_pid", 1), ("is_port", 1),
        ("is_reference", 1), ("is_tuple", 1), ("is_map", 1), ("is_binary", 1), ("is_bitstring", 1), ("is_boolean", 1),
        ("is_function", 1), ("is_function", 2), ("is_record", 2), ("is_record", 3), ("is_map_key", 2), ("map_get", 2), ("map_size", 1),
        ("abs", 1), ("element", 2), ("hd", 1), ("tl", 1), ("length", 1), ("node", 1), ("node", 0), ("self", 0), ("round", 1), ("trunc", 1),
        ("ceil", 1), ("floor", 1), ("float", 1), ("size", 1), ("byte_size", 1), ("bit_size", 1), ("tuple_size", 1),
        ("binary_part", 2), ("binary_part", 3), ("min", 2), ("max", 2),
        ("+", 1), ("-", 1), ("+", 2), ("-", 2), ("*", 2), ("/", 2), ("div", 2), ("rem", 2), ("band", 2), ("bor", 2), ("bxor", 2),
        ("bnot", 1), ("bsl", 2), ("bsr", 2), ("not", 1), ("xor", 2),
        (">", 2), (">=", 2), ("<", 2), ("=<", 2), ("=:=", 2), ("==", 2), ("=/=", 2), ("/=", 2),
    ];

    fn variable(atoms: &AtomTable, a: AtomId) -> Option<usize> {
        atoms.get(a).strip_prefix('$').filter(|d| d.bytes().all(|b| b.is_ascii_digit()))?.parse().ok()
    }

    fn pattern(atoms: &AtomTable, t: &Term, vars: &mut Vec<usize>) -> Pattern {
        let compound = match t {
            Term::Atom(a) if atoms.get(*a) == "_" => return Pattern::Any,
            Term::Atom(a) => match variable(atoms, *a) {
                Some(n) => {
                    let slot = vars.iter().position(|v| *v == n).unwrap_or_else(|| { vars.push(n); vars.len() - 1 });
                    return Pattern::Var(slot);
                }
                None => return Pattern::Const(t.clone()),
            },
            Term::Tuple(v) => Pattern::Tuple(v.iter().map(|t| pattern(atoms, t, vars)).collect()),
            Term::Cons(c) => { let (h, t) = c.peek(); Pattern::Cons(Box::new((pattern(atoms, &h, vars), pattern(atoms, &t, vars)))) }
            Term::Map(m) => Pattern::Map(m.iter().map(|(k, v)| (k.0.clone(), pattern(atoms, v, vars))).collect()),
            _ => return Pattern::Const(t.clone()),
        };
        let constant = |p: &Pattern| matches!(p, Pattern::Const(_));
        let ground = match &compound {
            Pattern::Tuple(v) => v.iter().all(constant),
            Pattern::Cons(c) => constant(&c.0) && constant(&c.1),
            _ => false,
        };
        if ground { Pattern::Const(t.clone()) } else { compound }
    }

    fn expr(atoms: &AtomTable, t: &Term, vars: &[usize]) -> Option<Expr> {
        let all = |v: &[Term]| v.iter().map(|t| expr(atoms, t, vars)).collect::<Option<Vec<_>>>();
        Some(match t {
            Term::Atom(a) => match atoms.get(*a) {
                "$_" => Expr::Row,
                "$$" => Expr::Vars,
                _ => match variable(atoms, *a) {
                    Some(n) => Expr::Var(vars.iter().position(|v| *v == n)?),
                    None => Expr::Const(t.clone()),
                },
            },
            Term::Cons(c) => { let (h, t) = c.peek(); Expr::Cons(Box::new((expr(atoms, &h, vars)?, expr(atoms, &t, vars)?))) }
            Term::Map(m) => Expr::Map(m.iter().map(|(k, v)| Some((expr(atoms, &k.0, vars)?, expr(atoms, v, vars)?))).collect::<Option<_>>()?),
            Term::Tuple(v) => match &v[..] {
                [Term::Tuple(v)] => Expr::Tuple(all(v)?),
                [Term::Atom(f), args @ ..] => match (atoms.get(*f), args) {
                    ("const", [value]) => Expr::Const(value.clone()),
                    ("and" | "or" | "andalso" | "orelse", [_, ..]) => Expr::Call(*f, all(args)?),
                    (name, _) if GUARDS.contains(&(name, args.len())) => Expr::Call(*f, all(args)?),
                    _ => return None,
                },
                _ => return None,
            },
            _ => Expr::Const(t.clone()),
        })
    }

    fn compile(atoms: &AtomTable, spec: &Term) -> Option<Spec> {
        let clauses = spec.to_vec()?;
        clauses.iter().map(|c| {
            let Term::Tuple(c) = c else { return None };
            let [head, guards, body] = &c[..] else { return None };
            let mut vars = vec![];
            let pattern = pattern(atoms, head, &mut vars);
            let list = |t: &Term| t.to_vec()?.iter().map(|t| expr(atoms, t, &vars)).collect::<Option<Vec<_>>>();
            let (guards, body) = (list(guards)?, list(body).filter(|b| !b.is_empty())?);
            Some(Clause { guards, body, vars, pattern })
        }).collect()
    }

    /// Compile a pattern of match/2 or match_object/2.
    fn compile_pattern(atoms: &AtomTable, head: &Term, whole: bool) -> Spec {
        let mut vars = vec![];
        let pattern = pattern(atoms, head, &mut vars);
        vec![Clause { vars, pattern, guards: vec![], body: vec![if whole { Expr::Row } else { Expr::Vars }] }]
    }

    fn matches(p: &Pattern, t: &Term, binds: &mut [Option<Term>]) -> bool {
        match (p, t) {
            (Pattern::Any, _) => true,
            (Pattern::Var(slot), _) => match &binds[*slot] {
                Some(bound) => term_eq_exact(bound, t),
                None => { binds[*slot] = Some(t.clone()); true }
            },
            (Pattern::Const(c), _) => term_eq_exact(c, t),
            (Pattern::Tuple(p), Term::Tuple(t)) => p.len() == t.len() && p.iter().zip(t.iter()).all(|(p, t)| matches(p, t, binds)),
            (Pattern::Cons(p), Term::Cons(t)) => { let (h, t) = t.peek(); matches(&p.0, &h, binds) && matches(&p.1, &t, binds) }
            (Pattern::Map(p), Term::Map(m)) => p.iter().all(|(k, p)| m.get(&OrdTerm(k.clone())).is_some_and(|t| matches(p, t, binds))),
            _ => false,
        }
    }

    struct Env<'a> { row: &'a Term, vars: &'a [usize], binds: Vec<Option<Term>>, proc_idx: usize }

    /// None when a function fails.
    fn eval(vm: &mut Vm, e: &Expr, env: &Env) -> Option<Term> {
        let bound = |slot: usize| env.binds[slot].clone().unwrap_or(Term::Nil);
        Some(match e {
            Expr::Row => env.row.clone(),
            Expr::Vars => {
                let mut slots: Vec<usize> = (0..env.vars.len()).collect();
                slots.sort_by_key(|s| env.vars[*s]);
                Term::list(slots.into_iter().map(bound).collect())
            }
            Expr::Var(slot) => bound(*slot),
            Expr::Const(t) => t.clone(),
            Expr::Tuple(v) => Term::tuple(v.iter().map(|e| eval(vm, e, env)).collect::<Option<_>>()?),
            Expr::Cons(c) => Term::cons(eval(vm, &c.0, env)?, eval(vm, &c.1, env)?),
            Expr::Map(m) => Term::Map(Rc::new(m.iter().map(|(k, v)| Some((OrdTerm(eval(vm, k, env)?), eval(vm, v, env)?))).collect::<Option<_>>()?)),
            Expr::Call(f, args) => match (vm.atoms.get(*f), args.len()) {
                (op @ ("andalso" | "orelse" | "and" | "or"), _) => {
                    let (stop, lazy) = (op.starts_with('o'), op.len() > 3);
                    let mut result = !stop;
                    for a in args {
                        let Term::Atom(b @ (atom::TRUE | atom::FALSE)) = eval(vm, a, env)? else { return None };
                        if (b == atom::TRUE) == stop {
                            result = stop;
                            if lazy { break; }
                        }
                    }
                    guard_bool(result)?
                }
                _ => {
                    let args = args.iter().map(|a| eval(vm, a, env)).collect::<Option<Vec<_>>>()?;
                    try_bif(vm, env.proc_idx, atom::ERLANG, *f, &args)?.ok()?
                }
            },
        })
    }

    /// The result of the first clause that matches.
    fn run(vm: &mut Vm, proc_idx: usize, spec: &Spec, row: &Term) -> Option<Term> {
        for c in spec {
            let mut env = Env { row, vars: &c.vars, binds: vec![None; c.vars.len()], proc_idx };
            if !matches(&c.pattern, row, &mut env.binds) { continue; }
            if !c.guards.iter().all(|g| matches!(eval(vm, g, &env), Some(Term::Atom(atom::TRUE)))) { continue; }
            let mut result = None;
            for e in &c.body { result = eval(vm, e, &env); }
            return Some(result.unwrap_or_else(|| Term::Atom(vm.intern("EXIT"))));
        }
        None
    }

    /// erlang:match_spec_test/3 with a table or a trace specification.
    pub fn test_spec(vm: &mut Vm, proc_idx: usize, t: &Term, spec: &Term) -> Result<Option<Term>, ()> {
        let spec = compile(&vm.atoms, spec).ok_or(())?;
        Ok(run(vm, proc_idx, &spec, t))
    }

    fn end(vm: &mut Vm) -> Term { Term::Atom(vm.intern("$end_of_table")) }

    /// A bit for each element of a row that a clause looks at. All if it uses the row itself.
    fn columns(c: &Clause) -> u64 {
        fn uses_row(e: &Expr) -> bool {
            match e {
                Expr::Row => true,
                Expr::Tuple(v) | Expr::Call(_, v) => v.iter().any(uses_row),
                Expr::Cons(c) => uses_row(&c.0) || uses_row(&c.1),
                Expr::Map(m) => m.iter().any(|(k, v)| uses_row(k) || uses_row(v)),
                Expr::Vars | Expr::Var(_) | Expr::Const(_) => false,
            }
        }
        match &c.pattern {
            Pattern::Tuple(v) if v.len() <= 63 && !c.guards.iter().chain(&c.body).any(uses_row) =>
                v.iter().enumerate().filter(|(_, p)| !matches!(p, Pattern::Any)).fold(0, |c, (i, _)| c | 1 << i),
            _ => u64::MAX,
        }
    }

    /// Before and after all the terms that a table may have.
    const FIRST: Term = Term::Float(f64::NEG_INFINITY);
    const LAST: Term = Term::CatchTag { is_try: false, mod_id: 0, fail_pc: 0 };

    /// The first term that a pattern may match, or the last one if `limit` is LAST. After the first part that is not
    /// known, the others do not matter.
    fn edge(p: &Pattern, limit: &Term, open: &mut bool) -> Term {
        match p {
            _ if *open => limit.clone(),
            Pattern::Const(t) => t.clone(),
            Pattern::Tuple(v) => Term::tuple(v.iter().map(|p| edge(p, limit, open)).collect()),
            Pattern::Cons(c) => { let h = edge(&c.0, limit, open); Term::cons(h, edge(&c.1, limit, open)) }
            _ => { *open = true; limit.clone() }
        }
    }

    /// Traverse a table, from the row `from.1` of the key `from.0`, until `limit` results. `visit` gets each row with
    /// its result. Returns where to continue.
    fn traverse(vm: &mut Vm, proc_idx: usize, tab: &Table, spec: &Spec, from: Option<(Term, usize)>, back: bool, limit: usize, whole: bool,
        visit: &mut dyn FnMut(&Term, Term)) -> Option<(Term, usize)>
    {
        let mut found = 0;
        let (mut first, mut last) = (None, None);
        // Only the rows of one key can match when every clause names it. If it tells how the key starts, as the
        // indexes of Mnesia do with {Value, '_'}, they are together.
        if let [Clause { pattern: Pattern::Tuple(p), .. }] = &spec[..] {
            match (p.get(tab.keypos - 1), &from) {
                (Some(Pattern::Const(key)), None) => {
                    for row in tab.rows.get(key) {
                        if let Some(r) = run(vm, proc_idx, spec, &row) { visit(&row, r); }
                    }
                    return None;
                }
                (Some(key @ (Pattern::Tuple(_) | Pattern::Cons(_))), _) => {
                    first = Some(edge(key, &FIRST, &mut false));
                    last = Some(edge(key, &LAST, &mut false));
                }
                _ => {}
            }
        }
        if let Some((key, _)) = &from { *(if back { &mut last } else { &mut first }) = Some(key.clone()); }
        // The key of a continuation may be any term.
        if let (Some(a), Some(b)) = (&first, &last) { if term_cmp(a, b, tab.kind != Kind::OrderedSet).is_gt() { return None; } }
        let mut skip = from.as_ref().map_or(0, |f| f.1);
        let patterns: Vec<&Pattern> = spec.iter().map(|c| &c.pattern).collect();
        let mut next = None;
        let columns = if whole { u64::MAX } else { spec.iter().fold(1 << (tab.keypos - 1).min(63), |c, clause| c | columns(clause)) };
        tab.rows.visit((first.as_ref(), last.as_ref()), back, &patterns, columns, &mut |rows| {
            for (i, row) in rows.iter().enumerate().skip(std::mem::take(&mut skip)) {
                let Some(result) = run(vm, proc_idx, spec, row) else { continue };
                visit(row, result);
                found += 1;
                if found == limit { next = Some((tab.key_of(row).unwrap().clone(), i + 1)); return false; }
            }
            true
        });
        next
    }

    /// The table `t` when the process may do `access` (r, w or info) with it.
    fn find(vm: &mut Vm, proc_idx: usize, t: &Term, access: char) -> Result<u64, Exc> {
        let Some(id) = resolve_ets_id(vm, t) else {
            return Err(vm.error_cause("badarg", if matches!(t, Term::Atom(_) | Term::Ref(_)) { "id" } else { "type" }));
        };
        let tab = &vm.ets_tables[&id];
        let allowed = access == 'i' || tab.owner == vm.procs[proc_idx].pid || tab.protection == "public"
            || access == 'r' && tab.protection == "protected";
        if allowed { Ok(id) } else { Err(vm.error_cause("badarg", "access")) }
    }

    pub fn resolve_ets_id(vm: &Vm, t: &Term) -> Option<u64> {
        match t {
            Term::Ref(id) => Some(*id).filter(|id| vm.ets_tables.contains_key(id)),
            Term::Atom(name) => vm.ets_by_name.get(name).copied(),
            _ => None,
        }
    }

    /// ets:lookup/2, or None if it is an error.
    pub fn lookup(vm: &mut Vm, proc_idx: usize, t: &Term, key: &Term) -> Option<Term> {
        let tab = &vm.ets_tables[&resolve_ets_id(vm, t)?];
        if tab.protection == "private" && tab.owner != vm.procs[proc_idx].pid { return None; }
        Some(Term::list(tab.rows.get(key)))
    }

    fn delete(vm: &mut Vm, id: u64) {
        if let Some(tab) = vm.ets_tables.remove(&id) {
            if tab.named { vm.ets_by_name.remove(&tab.name); }
        }
    }

    fn transfer(vm: &mut Vm, id: u64, from: u64, to: u64, gift: Term) {
        let tab = vm.ets_tables.get_mut(&id).unwrap();
        tab.owner = to;
        let t = if tab.named { Term::Atom(tab.name) } else { Term::Ref(id) };
        let message = Term::tuple(vec![Term::Atom(vm.intern("ETS-TRANSFER")), t, Term::Pid(from), gift]);
        let _ = vm.send_msg(&Term::Pid(to), message);
        vm.mark_owner(to);
    }

    fn alive(vm: &Vm, pid: u64) -> bool {
        vm.pid_to_idx.get(&pid).is_some_and(|i| !matches!(vm.procs[*i].state, ProcState::Exited(_)))
    }

    /// The tables of a process that exits go to their heirs or disappear.
    pub fn owner_exited(vm: &mut Vm, pid: u64) {
        if !vm.fibers.is_empty() { free_table(vm, "internal_request_all", &[]); }
        for tab in vm.ets_tables.values_mut() { tab.fixed.1.retain(|p| *p != pid); }
        let mut owned: Vec<u64> = vm.ets_tables.iter().filter(|(_, t)| t.owner == pid).map(|(id, _)| *id).collect();
        owned.sort_unstable();
        for id in owned {
            match vm.ets_tables[&id].heir.clone() {
                Some((heir, gift)) if heir != pid && alive(vm, heir) => transfer(vm, id, pid, heir, gift),
                _ => delete(vm, id),
            }
        }
    }

    /// {heir, none} or {heir, Pid, Data}, as an option.
    fn heir(vm: &Vm, t: &[Term]) -> Option<Option<(u64, Term)>> {
        match t {
            [Term::Atom(k), Term::Atom(none)] if vm.atoms.get(*k) == "heir" && vm.atoms.get(*none) == "none" => Some(None),
            [Term::Atom(k), Term::Pid(p), data] if vm.atoms.get(*k) == "heir" => Some(Some((*p, data.clone()))),
            _ => None,
        }
    }

    fn create(vm: &mut Vm, proc_idx: usize, name: AtomId, opts: &Term) -> Option<Table> {
        let mut tab = Table {
            name, named: false, owner: vm.procs[proc_idx].pid, heir: None, keypos: 1, kind: Kind::Set, protection: "protected",
            compressed: false, read: false, write: Term::Atom(atom::FALSE), rows: rows_for(1, true), size: 0, fixed: (Term::Nil, vec![]),
        };
        for o in opts.to_vec()? {
            match &o {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "named_table" => tab.named = true,
                    "set" => tab.kind = Kind::Set,
                    "ordered_set" => tab.kind = Kind::OrderedSet,
                    "bag" => tab.kind = Kind::Bag,
                    "duplicate_bag" => tab.kind = Kind::DuplicateBag,
                    p @ ("public" | "protected" | "private") => tab.protection = p,
                    "compressed" => tab.compressed = true,
                    _ => return None,
                },
                Term::Tuple(t) => {
                    if let Some(h) = heir(vm, t) { tab.heir = h; continue; }
                    let [Term::Atom(k), value] = &t[..] else { return None };
                    let word = if let Term::Atom(a) = value { vm.atoms.get(*a) } else { "" };
                    match (vm.atoms.get(*k), value) {
                        ("keypos", Term::Int(n)) if *n > 0 => tab.keypos = usize::try_from(*n).ok()?,
                        ("read_concurrency", _) if matches!(word, "true" | "false") => tab.read = word == "true",
                        ("write_concurrency", _) if matches!(word, "true" | "false" | "auto") => tab.write = value.clone(),
                        ("decentralized_counters", _) if matches!(word, "true" | "false") => {}
                        _ => return None,
                    }
                }
                _ => return None,
            }
        }
        tab.rows = rows_for(tab.keypos, tab.kind != Kind::OrderedSet);
        Some(tab)
    }

    fn info(vm: &mut Vm, id: u64, item: &str) -> Option<Term> {
        let tab = &vm.ets_tables[&id];
        let word = match item {
            "id" => return Some(Term::Ref(id)),
            "size" => return guard_int(tab.size),
            "memory" => return guard_int(300 + tab.rows.words()),
            "owner" => return Some(Term::Pid(tab.owner)),
            "heir" => match &tab.heir { Some((p, _)) => return Some(Term::Pid(*p)), None => "none" },
            "name" => return Some(Term::Atom(tab.name)),
            "node" => vm.atoms.get(vm.atoms.nodes.this),
            "keypos" => return guard_int(tab.keypos),
            "named_table" => return guard_bool(tab.named),
            "compressed" => return guard_bool(tab.compressed),
            "read_concurrency" => return guard_bool(tab.read),
            "write_concurrency" => return Some(tab.write.clone()),
            "decentralized_counters" => return guard_bool(false),
            "binary" => return Some(Term::Nil),
            "fixed" => return guard_bool(!tab.fixed.1.is_empty()),
            "safe_fixed" | "safe_fixed_monotonic_time" => {
                let mut pids = tab.fixed.1.clone();
                pids.sort_unstable();
                if pids.is_empty() { return guard_bool(false); }
                let counts = pids.chunk_by(|a, b| a == b).map(|g| Term::tuple(vec![Term::Pid(g[0]), Term::int(g.len() as i128)])).collect();
                return Some(Term::tuple(vec![tab.fixed.0.clone(), Term::list(counts)]));
            }
            "protection" => tab.protection,
            "type" => match tab.kind { Kind::Set => "set", Kind::OrderedSet => "ordered_set", Kind::Bag => "bag", Kind::DuplicateBag => "duplicate_bag" },
            _ => return None,
        };
        Some(Term::Atom(vm.intern(word)))
    }

    /// The operations of update_counter and update_element, as lists of terms.
    fn operations(t: &Term) -> Option<Vec<Vec<Term>>> {
        let one = |t: &Term| if let Term::Tuple(t) = t { Some(t.to_vec()) } else { None };
        match t { Term::Tuple(_) => Some(vec![one(t)?]), _ => t.to_vec()?.iter().map(one).collect() }
    }

    fn update(vm: &mut Vm, id: u64, counter: bool, key: &Term, ops: &Term, default: Option<&Term>) -> Result<Term, Exc> {
        let tab = &vm.ets_tables[&id];
        let keypos = tab.keypos;
        if !tab.set() { return Err(if counter { vm.error_cause("badarg", "table_type") } else { vm.make_error("badarg") }); }
        let row = match (tab.rows.get(key).pop(), default) {
            (Some(row), _) => row,
            (None, Some(Term::Tuple(d))) if d.len() >= keypos => {
                let mut d = d.to_vec();
                d[keypos - 1] = key.clone();
                Term::tuple(d)
            }
            (None, Some(_)) => return Err(vm.make_error("badarg")),
            (None, None) if counter => return Err(vm.error_cause("badarg", "badkey")),
            (None, None) => {
                let valid = operations(ops).is_some_and(|o| o.iter().all(|o| matches!(o[..], [Term::Int(p), _] if p > 0 && p != keypos as i64)));
                return if valid { Ok(b_atom(vm, false)) } else { Err(vm.make_error("badarg")) };
            }
        };
        let Term::Tuple(row) = row else { unreachable!() };
        let mut row = row.to_vec();
        let single = counter && !matches!(ops, Term::Nil | Term::Cons(_));
        let ops = if ops.is_integer() && counter { Some(vec![vec![Term::int(keypos as i128 + 1), ops.clone()]]) } else { operations(ops) };
        let Some(ops) = ops else { return Err(vm.make_error("badarg")) };
        let mut results = vec![];
        for op in ops {
            let Some(Term::Int(pos)) = op.first() else { return Err(vm.make_error("badarg")) };
            if *pos == keypos as i64 { return Err(vm.error_cause("badarg", "keypos")); }
            let Some(at) = usize::try_from(*pos).ok().and_then(|p| p.checked_sub(1)).filter(|p| *p < row.len()) else {
                return Err(vm.error_cause("badarg", "position"));
            };
            let value = match &op[1..] {
                [value] if !counter => value.clone(),
                [incr, limit @ ..] if counter && matches!(limit.len(), 0 | 2) && op[1..].iter().all(Term::is_integer) => {
                    if !row[at].is_integer() { return Err(vm.make_error("badarg")); }
                    let sum = arith_bin(vm, &row[at], incr, '+')?;
                    match limit {
                        [threshold, reset] => {
                            let up = cmp_numbers(incr, &Term::Int(0)) != Ordering::Less;
                            let over = cmp_numbers(&sum, threshold) == if up { Ordering::Greater } else { Ordering::Less };
                            if over { reset.clone() } else { sum }
                        }
                        _ => sum,
                    }
                }
                _ => return Err(vm.make_error("badarg")),
            };
            row[at] = value.clone();
            results.push(value);
        }
        let tab = vm.ets_tables.get_mut(&id).unwrap();
        tab.insert(Term::tuple(row));
        Ok(if !counter { b_atom(vm, true) } else if single { results.remove(0) } else { Term::list(results) })
    }

    /// {Results, Continuation} of a traversal with a limit. The continuation is
    /// {Table, Function, Pattern or specification, Limit, {Key, Rows}}.
    fn select_limit(vm: &mut Vm, proc_idx: usize, f: &str, table: &Term, what: &Term, limit: &Term, from: Option<(Term, usize)>) -> Result<Term, Exc> {
        let id = find(vm, proc_idx, table, 'r')?;
        let (spec, Term::Int(max)) = (specification(vm, f, what)?, limit) else { return Err(vm.make_error("badarg")) };
        if *max < 1 { return Err(vm.make_error("badarg")); }
        let mut results = vec![];
        let tab = vm.ets_tables.remove(&id).unwrap();
        let back = f == "select_reverse" && tab.kind == Kind::OrderedSet;
        let next = traverse(vm, proc_idx, &tab, &spec, from, back, *max as usize, false, &mut |_, r| results.push(r));
        vm.ets_tables.insert(id, tab);
        let next = match next {
            None if results.is_empty() => return Ok(end(vm)),
            None => end(vm),
            Some((key, n)) => {
                let place = Term::tuple(vec![key, Term::int(n as i128)]);
                Term::tuple(vec![table.clone(), Term::Atom(vm.intern(f)), what.clone(), limit.clone(), place])
            }
        };
        Ok(Term::tuple(vec![Term::list(results), next]))
    }

    fn specification(vm: &mut Vm, f: &str, what: &Term) -> Result<Spec, Exc> {
        if f.starts_with("match") { return Ok(compile_pattern(&vm.atoms, what, f == "match_object")); }
        compile(&vm.atoms, what).ok_or_else(|| vm.make_error("badarg"))
    }

    pub fn call(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
        dispatch(vm, proc_idx, f, args).transpose()
    }

    /// The rows that are too many for one turn, and the functions that go through all of them.
    const MANY: usize = 1000;
    const LONG: [&str; 7] = ["select", "select_reverse", "match", "match_object", "select_count", "internal_select_delete", "select_replace"];

    /// A function that stopped has its table, and does all that is left if another process wants to use the table. So what it
    /// does is still seen as one thing.
    #[cold]
    fn free_table(vm: &mut Vm, f: &str, args: &[Term]) {
        let t = match args.first() { Some(Term::Tuple(c)) => c.first(), t => t };
        let id = match t { Some(Term::Ref(id)) => Some(*id), Some(Term::Atom(name)) => vm.ets_by_name.get(name).copied(), _ => None };
        for i in 0..vm.fibers.len() {
            let table = vm.fibers[i].table;
            if table.is_some() && (table == id || f == "internal_request_all") { vm.finish_fiber(i); }
        }
    }

    fn insert_long(vm: &mut Vm, id: u64, f: &str, rows: &Term) -> Result<Term, Exc> {
        let mut tab = vm.ets_tables.remove(&id).unwrap();
        fiber::takes(Some(id));
        let (mut valid, mut new) = (true, true);
        for row in rows.cells() {
            fiber::work(20);
            match tab.key_of(&row) { Some(k) => new &= f == "insert" || !tab.rows.has(k), None => { valid = false; break; } }
        }
        if valid && new { for row in rows.cells() { tab.insert((*row).clone()); fiber::work(300); } }
        fiber::takes(None);
        vm.ets_tables.insert(id, tab);
        if valid { Ok(Term::Atom(if new { atom::TRUE } else { atom::FALSE })) } else { Err(vm.make_error("badarg")) }
    }

    fn dispatch(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Result<Option<Term>, Exc> {
        if !vm.fibers.is_empty() { free_table(vm, f, args); }
        let me = vm.procs[proc_idx].pid;
        let badarg = |vm: &mut Vm| Err(vm.make_error("badarg"));
        let yes = Term::Atom(atom::TRUE);
        // Functions whose first argument is not a table.
        match (f, args) {
            ("new", [Term::Atom(name), opts]) => {
                let Some(tab) = create(vm, proc_idx, *name, opts) else { return badarg(vm) };
                if tab.named && vm.ets_by_name.contains_key(name) { return Err(vm.error_cause("badarg", "already_exists")); }
                // Identifiers are references.
                let id = vm.next_ref;
                vm.next_ref += 1;
                let t = if tab.named { vm.ets_by_name.insert(*name, id); Term::Atom(*name) } else { Term::Ref(id) };
                vm.ets_tables.insert(id, tab);
                vm.mark_owner(me);
                return Ok(Some(t));
            }
            ("new", _) => return badarg(vm),
            ("internal_request_all", []) => {
                let mut ids: Vec<u64> = vm.ets_tables.keys().copied().collect();
                ids.sort_unstable();
                let tables = Term::list(ids.iter().map(|id| { let t = &vm.ets_tables[id]; if t.named { Term::Atom(t.name) } else { Term::Ref(*id) } }).collect());
                let r = Term::Ref(vm.next_ref);
                vm.next_ref += 1;
                // ets:all/0 waits for one answer from each scheduler.
                for part in std::iter::once(tables).chain(std::iter::repeat_n(Term::Nil, SCHEDULERS - 1)) {
                    vm.send_msg(&Term::Pid(me), Term::tuple(vec![r.clone(), part]))?;
                }
                return Ok(Some(r));
            }
            ("whereis", [t]) => {
                if !matches!(t, Term::Atom(_) | Term::Ref(_)) { return badarg(vm); }
                let id = resolve_ets_id(vm, t);
                return Ok(Some(id.map_or_else(|| Term::Atom(vm.intern("undefined")), Term::Ref)));
            }
            ("is_compiled_ms", [t]) => return Ok(Some(b_atom(vm, compiled(vm, t).is_some()))),
            ("match_spec_compile", [spec]) => {
                if compile(&vm.atoms, spec).is_none() { return badarg(vm); }
                return Ok(Some(Term::tuple(vec![Term::Atom(vm.intern("$compiled_ms")), spec.clone()])));
            }
            ("match_spec_run_r", [list, spec, acc]) => {
                let spec = compiled(vm, spec).and_then(|s| compile(&vm.atoms, &s));
                let (Some(list), Some(spec)) = (list.to_vec(), spec) else { return badarg(vm) };
                let results: Vec<Term> = list.iter().filter_map(|t| run(vm, proc_idx, &spec, t)).collect();
                return Ok(Some(results.into_iter().fold(acc.clone(), |acc, r| Term::cons(r, acc))));
            }
            ("select" | "select_reverse" | "match" | "match_object", [cont]) => {
                if matches!(cont, Term::Atom(a) if vm.atoms.get(*a) == "$end_of_table") { return Ok(Some(cont.clone())); }
                let Term::Tuple(c) = cont else { return badarg(vm) };
                let [t, Term::Atom(kind), what, limit, Term::Tuple(place)] = &c[..] else { return badarg(vm) };
                let [key, Term::Int(n)] = &place[..] else { return badarg(vm) };
                let kind = vm.atoms.get(*kind);
                return select_limit(vm, proc_idx, kind, t, what, limit, Some((key.clone(), *n as usize))).map(Some);
            }
            _ => {}
        }
        let Some(t) = args.first() else { return Ok(None) };
        if args.len() == 1 && (f.starts_with("select") || f.starts_with("match")) { return badarg(vm); }
        let access = match f {
            "info" => {
                let Some(id) = resolve_ets_id(vm, t) else {
                    return if matches!(t, Term::Atom(_) | Term::Ref(_)) { Ok(Some(Term::Atom(vm.intern("undefined")))) } else { badarg(vm) };
                };
                if let [_, item] = args {
                    let item = if let Term::Atom(a) = item { vm.atoms.get(*a) } else { "" };
                    return match info(vm, id, item) { Some(v) => Ok(Some(v)), None => badarg(vm) };
                }
                let items = ["id", "decentralized_counters", "read_concurrency", "write_concurrency", "compressed", "memory", "owner", "heir",
                    "name", "size", "node", "named_table", "type", "keypos", "protection"];
                return Ok(Some(Term::list(items.iter().map(|i| {
                    let value = info(vm, id, i).unwrap();
                    Term::tuple(vec![Term::Atom(vm.intern(i)), value])
                }).collect())));
            }
            "give_away" | "setopts" | "insert" | "insert_new" | "delete" | "delete_object" | "internal_delete_all" | "internal_select_delete" | "rename" | "select_replace"
                | "take" | "update_counter" | "update_element" => 'w',
            _ => 'r',
        };
        let id = find(vm, proc_idx, t, access)?;
        macro_rules! table { () => { vm.ets_tables.get_mut(&id).unwrap() }; }
        Ok(Some(match (f, &args[1..]) {
            ("insert" | "insert_new", [rows]) => {
                if list::length(rows).is_some_and(|n| n > MANY) && !fiber::inside() {
                    let name = if f == "insert" { "insert" } else { "insert_new" };
                    return fiber::long(vm, args, move |vm, args| insert_long(vm, id, name, &args[1])).map(Some);
                }
                let tab = table!();
                let rows = if matches!(rows, Term::Tuple(_)) { Some(vec![rows.clone()]) } else { rows.to_vec() };
                let Some(rows) = rows.filter(|r| r.iter().all(|r| tab.key_of(r).is_some())) else { return badarg(vm) };
                if f == "insert_new" && rows.iter().any(|r| tab.rows.has(tab.key_of(r).unwrap())) { return Ok(guard_bool(false)); }
                for row in rows { tab.insert(row); }
                yes
            }
            ("lookup", [k]) => Term::list(table!().rows.get(k)),
            ("member", [k]) => return Ok(guard_bool(table!().rows.has(k))),
            ("lookup_element", [k, pos, default @ ..]) => {
                let tab = table!();
                let Some(at) = (if let Term::Int(p) = pos { usize::try_from(*p).ok().and_then(|p| p.checked_sub(1)) } else { None }) else { return badarg(vm) };
                let values = tab.rows.element(k, at);
                if values.is_empty() {
                    return match default.first() { Some(d) => Ok(Some(d.clone())), None => Err(vm.error_cause("badarg", "badkey")) };
                }
                match values.into_iter().collect::<Option<Vec<Term>>>() {
                    Some(mut v) if tab.set() => v.remove(0),
                    Some(v) => Term::list(v),
                    None => return badarg(vm),
                }
            }
            ("take", [k]) => Term::list(table!().remove(k)),
            ("delete", []) => { delete(vm, id); yes }
            ("delete", [k]) => { table!().remove(k); yes }
            ("delete_object", [row]) => {
                let tab = table!();
                let Term::Tuple(_) = row else { return badarg(vm) };
                if let Some(key) = tab.key_of(row) { tab.edit(key, &mut |rows| rows.retain(|r| !term_eq_exact(r, row))); }
                yes
            }
            ("internal_delete_all", [_]) => {
                let tab = table!();
                tab.rows.clear();
                Term::int(std::mem::take(&mut tab.size) as i128)
            }
            ("update_counter", [k, ops, default @ ..]) => update(vm, id, true, k, ops, default.first())?,
            ("update_element", [k, ops, default @ ..]) => update(vm, id, false, k, ops, default.first())?,
            ("first" | "last" | "next" | "prev" | "first_lookup" | "last_lookup" | "next_lookup" | "prev_lookup", from) => {
                let tab = table!();
                let ordered = tab.kind == Kind::OrderedSet;
                if let ([k], false) = (from, ordered || !tab.fixed.1.is_empty()) {
                    if !tab.rows.has(k) { return badarg(vm); }
                }
                let back = ordered && (f.starts_with("last") || f.starts_with("prev"));
                let rows = tab.rows.step(from.first(), back);
                match rows.first() {
                    Some(row) => {
                        let key = tab.key_of(row).unwrap().clone();
                        if f.ends_with("_lookup") { Term::tuple(vec![key, Term::list(rows)]) } else { key }
                    }
                    None => end(vm),
                }
            }
            ("slot", [Term::Int(n)]) => {
                let tab = table!();
                match usize::try_from(*n) {
                    Ok(n) if n < tab.rows.keys() => {
                        let (mut left, mut found) = (n, vec![]);
                        tab.rows.visit((None, None), false, &[&Pattern::Any], u64::MAX, &mut |rows| { if left == 0 { found = rows.to_vec(); return false; } left -= 1; true });
                        Term::list(found)
                    }
                    Ok(n) if n == tab.rows.keys() => end(vm),
                    _ => return badarg(vm),
                }
            }
            ("select" | "select_reverse" | "match" | "match_object", [what, limit]) => select_limit(vm, proc_idx, f, t, what, limit, None)?,
            ("select" | "select_reverse" | "match" | "match_object" | "select_count" | "internal_select_delete" | "select_replace", [what]) => {
                if table!().rows.keys() > MANY && !fiber::inside() {
                    let name = LONG.iter().find(|n| **n == f).unwrap();
                    return fiber::long(vm, args, move |vm, args| dispatch(vm, proc_idx, name, args).map(|r| r.unwrap())).map(Some);
                }
                let spec = specification(vm, f, what)?;
                if f == "select_replace" && table!().kind == Kind::Bag { return Err(vm.error_cause("badarg", "table_type")); }
                let mut tab = vm.ets_tables.remove(&id).unwrap();
                fiber::takes(Some(id));
                let back = f == "select_reverse" && tab.kind == Kind::OrderedSet;
                let (mut found, mut all, mut count) = (vec![], list::Pile::default(), 0);
                let is_true = |t: &Term| matches!(t, Term::Atom(atom::TRUE));
                let keep_row = f.starts_with("internal") || f == "select_replace";
                traverse(vm, proc_idx, &tab, &spec, None, back, usize::MAX, keep_row, &mut |row, r| {
                    if f == "select_count" { count += is_true(&r) as usize; } else if f == "internal_select_delete" { if is_true(&r) { all.push(row.clone()); } } else if keep_row { found.push((row.clone(), r)); } else { all.push(r); }
                });
                let result = match f {
                    "select_count" => guard_int(count),
                    "internal_select_delete" => {
                        let mut n = 0;
                        for row in all.parts().flatten() {
                            let row = &row;
                            n += 1;
                            fiber::work(300);
                            let key = tab.key_of(row).unwrap();
                            if tab.set() { tab.remove(key); } else { tab.edit(key, &mut |rows| { rows.remove(rows.iter().position(|r| term_eq_exact(r, row)).unwrap()); }); }
                        }
                        guard_int(n)
                    }
                    "select_replace" => {
                        let same = |(old, new): &(Term, Term)| tab.key_of(new).is_some_and(|k| term_cmp(k, tab.key_of(old).unwrap(), tab.kind != Kind::OrderedSet).is_eq());
                        if found.iter().all(same) {
                            for (old, new) in &found {
                                fiber::work(300);
                                tab.edit(tab.key_of(old).unwrap(), &mut |rows| { let at = rows.iter().position(|r| term_eq_exact(r, old)).unwrap(); rows[at] = new.clone(); });
                            }
                            guard_int(found.len())
                        } else { None }
                    }
                    _ => Some(all.list(Term::Nil)),
                };
                fiber::takes(None);
                vm.ets_tables.insert(id, tab);
                match result { Some(r) => r, None => return badarg(vm) }
            }
            ("safe_fixtable", [Term::Atom(on @ (atom::TRUE | atom::FALSE))]) => {
                let now = Term::int(vm.start_time.elapsed().as_nanos() as i128);
                let tab = table!();
                if *on == atom::TRUE {
                    if tab.fixed.1.is_empty() { tab.fixed.0 = now; }
                    tab.fixed.1.push(me);
                    vm.mark_owner(me);
                } else if let Some(i) = tab.fixed.1.iter().position(|p| *p == me) { tab.fixed.1.remove(i); }
                yes
            }
            ("rename", [Term::Atom(name)]) => {
                let (old, named) = (table!().name, table!().named);
                if named {
                    if *name != old && vm.ets_by_name.contains_key(name) { return Err(vm.error_cause("badarg", "already_exists")); }
                    vm.ets_by_name.remove(&old);
                    vm.ets_by_name.insert(*name, id);
                }
                table!().name = *name;
                if named { Term::Atom(*name) } else { Term::Ref(id) }
            }
            ("give_away", [Term::Pid(to), gift]) => {
                if table!().owner != me { return Err(vm.error_cause("badarg", "not_owner")); }
                if *to == me { return Err(vm.error_cause("badarg", "owner")); }
                if !alive(vm, *to) { return badarg(vm); }
                transfer(vm, id, me, *to, gift.clone());
                yes
            }
            ("setopts", [opts]) => {
                let opts = if matches!(opts, Term::Tuple(_)) { Some(vec![opts.clone()]) } else { opts.to_vec() };
                let mut change = (None, None);
                for o in opts.unwrap_or_else(|| vec![Term::Nil]) {
                    let Term::Tuple(o) = &o else { return badarg(vm) };
                    match (heir(vm, o), &o[..]) {
                        (Some(h), _) => change.0 = Some(h),
                        (_, [Term::Atom(k), Term::Atom(p)]) if vm.atoms.get(*k) == "protection" && matches!(vm.atoms.get(*p), "public" | "protected" | "private") =>
                            change.1 = Some(vm.atoms.get(*p)),
                        _ => return badarg(vm),
                    }
                }
                if table!().owner != me { return Err(vm.error_cause("badarg", "not_owner")); }
                let tab = table!();
                if let Some(h) = change.0 { tab.heir = h; }
                if let Some(p) = change.1 { tab.protection = p; }
                yes
            }
            _ => return badarg(vm),
        }))
    }

    fn compiled(vm: &Vm, t: &Term) -> Option<Term> {
        match t {
            Term::Tuple(t) => match &t[..] { [Term::Atom(a), spec] if vm.atoms.get(*a) == "$compiled_ms" => Some(spec.clone()), _ => None },
            _ => None,
        }
    }
}

pub mod otp_native {
    pub fn is_native(module: &str, function: &str, arity: usize) -> bool {
        match module {
            "binary" => matches!((function, arity),
                ("at", 2)
                | ("compile_pattern", 1)
                | ("copy", 1)
                | ("copy", 2)
                | ("decode_unsigned", 1)
                | ("decode_unsigned", 2)
                | ("encode_unsigned", 1)
                | ("encode_unsigned", 2)
                | ("first", 1)
                | ("last", 1)
                | ("list_to_bin", 1)
                | ("longest_common_prefix", 1)
                | ("longest_common_suffix", 1)
                | ("match", 2)
                | ("match", 3)
                | ("matches", 2)
                | ("matches", 3)
                | ("part", 2)
                | ("part", 3)
                | ("referenced_byte_size", 1)
                | ("split", 2)
                | ("split", 3)),
            "code" => matches!((function, arity),
                ("coverage_support", 0)
                | ("get_coverage", 2)
                | ("get_coverage_mode", 0)
                | ("get_coverage_mode", 1)
                | ("get_debug_info", 1)
                | ("reset_coverage", 1)
                | ("set_coverage_mode", 1)),
            "erl_ddll" => matches!((function, arity),
                ("demonitor", 1)
                | ("format_error_int", 1)
                | ("info", 2)
                | ("loaded_drivers", 0)
                | ("monitor", 2)
                | ("try_load", 3)
                | ("try_unload", 2)),
            "erl_debugger" => matches!((function, arity),
                ("breakpoint", 3)
                | ("breakpoints", 1)
                | ("breakpoints", 3)
                | ("instrumentations", 0)
                | ("peek_stack_frame_slot", 4)
                | ("peek_xreg", 3)
                | ("register", 1)
                | ("stack_frames", 2)
                | ("supported", 0)
                | ("toggle_instrumentations", 1)
                | ("unregister", 2)
                | ("whereis", 0)
                | ("xregs_count", 1)),
            "kylix_helper" => matches!((function, arity), ("list", 0) | ("use" | "drop" | "json" | "is_utf8", 1)),
            "kylix_context" => matches!((function, arity), ("value" | "install" | "bind", 2) | ("remove" | "is_installed" | "rebind", 1) | ("unbind" | "principal" | "session" | "bound", 0)),
            "gen_tcp" => matches!((function, arity), ("relay", 2)),
            "error_logger" => matches!((function, arity),
                ("warning_map", 0)),
            "erts_debug" => matches!((function, arity),
                ("breakpoint", 2)
                | ("copy_shared", 2)
                | ("dirty", 3)
                | ("dirty_cpu", 2)
                | ("dirty_io", 2)
                | ("disassemble", 1)
                | ("dist_ext_to_term", 2)
                | ("flat_size", 1)
                | ("get_internal_state", 1)
                | ("instructions", 0)
                | ("interpreter_size", 0)
                | ("lcnt_clear", 0)
                | ("lcnt_collect", 0)
                | ("lcnt_control", 1)
                | ("lcnt_control", 2)
                | ("map_info", 1)
                | ("same", 2)
                | ("set_internal_state", 2)
                | ("size_shared", 1)
                | ("unaligned_bitstring", 2)),
            "ets" => matches!((function, arity),
                ("delete", 1)
                | ("delete", 2)
                | ("delete_object", 2)
                | ("first", 1)
                | ("first_lookup", 1)
                | ("give_away", 3)
                | ("info", 1)
                | ("info", 2)
                | ("insert", 2)
                | ("insert_new", 2)
                | ("internal_delete_all", 2)
                | ("internal_request_all", 0)
                | ("internal_select_delete", 2)
                | ("is_compiled_ms", 1)
                | ("last", 1)
                | ("last_lookup", 1)
                | ("lookup", 2)
                | ("lookup_element", 3)
                | ("lookup_element", 4)
                | ("match", 1)
                | ("match", 2)
                | ("match", 3)
                | ("match_object", 1)
                | ("match_object", 2)
                | ("match_object", 3)
                | ("match_spec_compile", 1)
                | ("match_spec_run_r", 3)
                | ("member", 2)
                | ("new", 2)
                | ("next", 2)
                | ("next_lookup", 2)
                | ("prev", 2)
                | ("prev_lookup", 2)
                | ("rename", 2)
                | ("safe_fixtable", 2)
                | ("select", 1)
                | ("select", 2)
                | ("select", 3)
                | ("select_count", 2)
                | ("select_replace", 2)
                | ("select_reverse", 1)
                | ("select_reverse", 2)
                | ("select_reverse", 3)
                | ("setopts", 2)
                | ("slot", 2)
                | ("take", 2)
                | ("update_counter", 3)
                | ("update_counter", 4)
                | ("update_element", 3)
                | ("update_element", 4)
                | ("whereis", 1)),
            "file" => matches!((function, arity),
                ("native_name_encoding", 0)),
            "io" => matches!((function, arity),
                ("printable_range", 0)),
            "lists" => matches!((function, arity),
                ("keyfind", 3)
                | ("keymember", 3)
                | ("keysearch", 3)
                | ("member", 2)
                | ("reverse", 2)),
            "maps" => matches!((function, arity),
                ("find", 2)
                | ("from_keys", 2)
                | ("from_list", 1)
                | ("get", 2)
                | ("is_key", 2)
                | ("keys", 1)
                | ("merge", 2)
                | ("put", 3)
                | ("remove", 2)
                | ("take", 2)
                | ("update", 3)
                | ("values", 1)),
            "math" => matches!((function, arity),
                ("acos", 1)
                | ("acosh", 1)
                | ("asin", 1)
                | ("asinh", 1)
                | ("atan", 1)
                | ("atan2", 2)
                | ("atanh", 1)
                | ("ceil", 1)
                | ("cos", 1)
                | ("cosh", 1)
                | ("erf", 1)
                | ("erfc", 1)
                | ("exp", 1)
                | ("floor", 1)
                | ("fmod", 2)
                | ("log", 1)
                | ("log10", 1)
                | ("log2", 1)
                | ("pow", 2)
                | ("sin", 1)
                | ("sinh", 1)
                | ("sqrt", 1)
                | ("tan", 1)
                | ("tanh", 1)),
            "net_kernel" => matches!((function, arity),
                ("dflag_unicode_io", 1)),
            "os" => matches!((function, arity),
                ("env", 0)
                | ("getenv", 1)
                | ("getpid", 0)
                | ("perf_counter", 0)
                | ("putenv", 2)
                | ("set_signal", 2)
                | ("system_time", 0)
                | ("system_time", 1)
                | ("timestamp", 0)
                | ("unsetenv", 1)),
            "re" => matches!((function, arity),
                ("compile", 1)
                | ("compile", 2)
                | ("import", 1)
                | ("inspect", 2)
                | ("internal_run", 4)
                | ("run", 2)
                | ("run", 3)
                | ("version", 0)),
            "records" => matches!((function, arity),
                ("create", 4)
                | ("get", 2)
                | ("get_definition", 2)
                | ("get_field_names", 1)
                | ("get_module", 1)
                | ("get_name", 1)
                | ("is_exported", 1)
                | ("update", 4)),
            "string" => matches!((function, arity),
                ("list_to_float", 1)),
            "unicode" => matches!((function, arity),
                ("bin_is_7bit", 1)
                | ("characters_to_binary", 2)
                | ("characters_to_list", 2)),
            _ => false,
        }
    }
}

// The tcp_inet and udp_inet port drivers behind OTP's prim_inet, following the
// protocol in kernel/src/inet_int.hrl. Everything above it is OTP's own code.
// Socket constants and address layouts are those of Linux.
pub mod inet_drv {
    use crate::packet_parser::{self as packet, Length, Packet};
    use crate::port_program::{self, How, Program, Resolver};
    use crate::*;
    use std::collections::HashSet;
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    #[repr(C)]
    struct PollFd { fd: c_int, events: i16, revents: i16 }
    #[repr(C)]
    struct IfAddrs { next: *mut IfAddrs, name: *const c_char, flags: u32, addr: *const u8, mask: *const u8, other: *const u8, data: *const c_void }
    #[repr(C)]
    struct Servent { name: *const c_char, aliases: *const c_void, port: c_int, proto: *const c_char }

    extern "C" {
        fn socket(domain: c_int, kind: c_int, proto: c_int) -> c_int;
        fn bind(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn listen(fd: c_int, backlog: c_int) -> c_int;
        fn accept4(fd: c_int, addr: *mut u8, len: *mut u32, flags: c_int) -> c_int;
        fn connect(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn getsockname(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn getpeername(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const u8, len: u32) -> c_int;
        fn getsockopt(fd: c_int, level: c_int, name: c_int, val: *mut u8, len: *mut u32) -> c_int;
        fn recvfrom(fd: c_int, buf: *mut u8, len: usize, flags: c_int, addr: *mut u8, alen: *mut u32) -> isize;
        fn sendto(fd: c_int, buf: *const u8, len: usize, flags: c_int, addr: *const u8, alen: u32) -> isize;
        fn write(fd: c_int, buf: *const c_void, len: usize) -> isize;
        fn shutdown(fd: c_int, how: c_int) -> c_int;
        fn poll(fds: *mut PollFd, n: usize, timeout: c_int) -> c_int;
        fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
        fn splice(fd_in: c_int, off_in: *mut i64, fd_out: c_int, off_out: *mut i64, len: usize, flags: u32) -> isize;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn gethostname(buf: *mut u8, len: usize) -> c_int;
        fn getservbyname(name: *const c_char, proto: *const c_char) -> *const Servent;
        fn getservbyport(port: c_int, proto: *const c_char) -> *const Servent;
        fn setns(fd: c_int, kind: c_int) -> c_int;
        fn getifaddrs(out: *mut *mut IfAddrs) -> c_int;
        fn freeifaddrs(p: *mut IfAddrs);
    }

    const SOCK_FLAGS: c_int = 0o4000 | 0o2000000; // SOCK_NONBLOCK | SOCK_CLOEXEC

    /// A socket stays in the network namespace where it was made. A thread goes there for this and ends: without
    /// root, a thread may enter the network of a pod but not come back to the one of the machine.
    fn open_socket(netns: Option<&CStr>, domain: c_int, kind: c_int) -> Result<c_int, &'static str> {
        const CLONE_NEWNET: c_int = 0x4000_0000;
        let file = |path: &std::ffi::OsStr| std::fs::File::open(path).map_err(|e| posix(e.raw_os_error().unwrap_or(22)));
        let Some(name) = netns else { return Ok(unsafe { socket(domain, kind, 0) }) };
        let there = file(std::os::unix::ffi::OsStrExt::from_bytes(name.to_bytes()))?;
        std::thread::Builder::new().stack_size(64 << 10).spawn(move || {
            if unsafe { setns(there.as_raw_fd(), CLONE_NEWNET) } < 0 { return Err(last()); }
            let fd = unsafe { socket(domain, kind, 0) };
            if fd < 0 { Err(last()) } else { Ok(fd) }
        }).map_err(|_| "enomem")?.join().unwrap_or(Err("einval"))
    }
    const MSG_NOSIGNAL: c_int = 0x4000;
    pub const POLLIN: i16 = 1;
    pub const POLLOUT: i16 = 4;
    const EINTR: i32 = 4;
    const EAGAIN: i32 = 11;
    const EINPROGRESS: i32 = 115;
    const MAGIC: i128 = 0x03f1_a300;
    const READ_CHUNK: usize = 65536;
    const MAX_PACKET: usize = 0x400_0000;
    const SPLICE_F_MOVE: u32 = 1;
    const SPLICE_F_NONBLOCK: u32 = 2;
    const F_SETPIPE_SZ: c_int = 1031;
    const F_GETPIPE_SZ: c_int = 1032;
    const RELAY_PIPE_SIZE: c_int = 256 * 1024;
    const RELAY_ROUNDS: usize = 16;

    type Reply = Result<Vec<u8>, &'static str>;

    fn errno() -> i32 { std::io::Error::last_os_error().raw_os_error().unwrap_or(0) }
    /// Error names as in erl_posix_str.c.
    pub fn posix(e: i32) -> &'static str {
        match e {
            1 => "eperm", 2 => "enoent", 3 => "esrch", 4 => "eintr", 5 => "eio", 6 => "enxio", 7 => "e2big", 8 => "enoexec",
            9 => "ebadf", 10 => "echild", 11 => "eagain", 12 => "enomem", 13 => "eacces", 14 => "efault", 15 => "enotblk",
            16 => "ebusy", 17 => "eexist", 18 => "exdev", 19 => "enodev", 20 => "enotdir", 21 => "eisdir", 22 => "einval",
            23 => "enfile", 24 => "emfile", 25 => "enotty", 26 => "etxtbsy", 27 => "efbig", 28 => "enospc", 29 => "espipe",
            30 => "erofs", 31 => "emlink", 32 => "epipe", 33 => "edom", 34 => "erange", 35 => "edeadlk", 36 => "enametoolong",
            37 => "enolck", 38 => "enosys", 39 => "enotempty", 40 => "eloop", 71 => "eproto", 75 => "eoverflow",
            84 => "eilseq", 88 => "enotsock", 89 => "edestaddrreq", 90 => "emsgsize", 91 => "eprototype",
            92 => "enoprotoopt", 93 => "eprotonosupport", 94 => "esocktnosupport", 95 => "enotsup", 96 => "epfnosupport",
            97 => "eafnosupport", 98 => "eaddrinuse", 99 => "eaddrnotavail", 100 => "enetdown", 101 => "enetunreach",
            102 => "enetreset", 103 => "econnaborted", 104 => "econnreset", 105 => "enobufs", 106 => "eisconn",
            107 => "enotconn", 108 => "eshutdown", 109 => "etoomanyrefs", 110 => "etimedout", 111 => "econnrefused",
            112 => "ehostdown", 113 => "ehostunreach", 114 => "ealready", 115 => "einprogress", 116 => "estale",
            122 => "edquot", _ => "unknown",
        }
    }
    fn last() -> &'static str { posix(errno()) }
    fn be32(b: &[u8]) -> Option<u32> { Some(u32::from_be_bytes(b.get(..4)?.try_into().ok()?)) }
    fn deadline(ms: u32) -> Option<Instant> { (ms != u32::MAX).then(|| Instant::now() + Duration::from_millis(ms.into())) }

    #[derive(Clone, Copy, PartialEq)]
    enum Active { Passive, Always, Once, Multi(i32) }

    #[derive(Clone)]
    struct Opts {
        active: Active, binary: bool, packet: Packet, header: usize, deliver: u32, exit_on_close: bool,
        high: usize, low: usize, msgq: (u32, u32), send_timeout: u32, send_timeout_close: bool, delay_send: bool,
        packet_size: usize, buffer: usize, read_packets: u32, show_reset: bool, delimiter: u32,
        read_ahead: bool, non_block_send: bool, debug: bool,
    }

    #[derive(PartialEq)]
    enum Kind { Tcp, Udp, Program, Other }
    enum Wait { Accept, Recv(usize) }
    struct Request { pid: u64, seq: u16, wait: Wait, deadline: Option<Instant> }
    struct Connect { pid: u64, seq: u16, deadline: Option<Instant> }
    struct SendFile { pid: u64, file: File, offset: u64, left: u64, sent: u64 }
    struct Sender { pid: u64, reference: Term, deadline: Option<Instant> }

    #[derive(Default)]
    struct Stats { count: u64, max: usize, avg: f64, dev: f64, bytes: u64 }
    impl Stats {
        fn add(&mut self, n: usize) {
            self.count += 1;
            self.max = self.max.max(n);
            self.bytes += n as u64;
            let k = self.count as f64;
            self.avg += (n as f64 - self.avg) / k;
            self.dev += ((n as f64 - self.avg).abs() - self.dev) / k;
        }
    }

    /// The files of ram_file.erl (ram_file_drv.c).
    #[derive(Default)]
    struct RamFile { flags: u32, data: Vec<u8>, at: usize }
    impl RamFile {
        /// Header bytes and data, or an error name. None: no answer.
        fn command(&mut self, b: &[u8]) -> Option<Result<(Vec<u8>, Option<Vec<u8>>), &'static str>> {
            let (op, b) = b.split_first()?;
            let int = |i: usize| be32(b.get(i * 4..).unwrap_or(&[])).unwrap_or(0) as i32;
            let number = |n: usize| Ok((vec![3, (n >> 24) as u8, (n >> 16) as u8, (n >> 8) as u8, n as u8], None));
            let block = |d: &[u8]| Ok(([&[2][..], &(d.len() as u32).to_be_bytes()].concat(), Some(d.to_vec())));
            let position = |n: i32| usize::try_from(n).map_err(|_| "einval");
            let (read, write) = (self.flags & 1 != 0, self.flags & 2 != 0);
            Some(match op {
                1 => { (self.flags, self.data, self.at) = (int(0) as u32, b.get(4..).unwrap_or(&[]).to_vec(), 0); number(0) }
                2 | 17 => (|| {
                    let (at, len) = if *op == 2 { (self.at, int(0)) } else { (position(int(0))?, int(1)) };
                    if !read { return Err("ebadf"); }
                    let from = at.min(self.data.len());
                    let to = from.saturating_add(position(len)?).min(self.data.len());
                    if *op == 2 { self.at += to - from; }
                    block(&self.data[from..to])
                })(),
                3 => (|| {
                    if self.flags == 0 { return Err("ebadf"); }
                    let base = match int(1) { 0 => 0, 1 => self.at, 2 => self.data.len(), _ => return Err("einval") };
                    self.at = usize::try_from(base as i64 + int(0) as i64).map_err(|_| "einval")?;
                    number(self.at)
                })(),
                4 | 18 => (|| {
                    let (at, new) = if *op == 4 { (self.at, b) } else { (position(int(0))?, b.get(4..).unwrap_or(&[])) };
                    if !write { return Err("ebadf"); }
                    let end = at + new.len();
                    if end > self.data.len() { self.data.resize(end, 0); }
                    self.data[at..end].copy_from_slice(new);
                    if *op == 4 { self.at = end; }
                    number(new.len())
                })(),
                14 if !write => Err("eacces"),
                14 => { self.data.resize(self.at, 0); Ok((vec![0], None)) }
                9 | 19 | 38 | 39 => if self.flags == 0 { Err("ebadf") } else { Ok((vec![0], None)) },
                30 => block(&self.data),
                37 => number(self.data.len()),
                _ => return None,
            })
        }
    }

    pub struct Sock {
        /// The node it leads to, when it carries the distribution.
        node: Option<AtomId>,
        kind: Kind, program: Option<Program>, name: String, owner: u64, links: Vec<u64>, monitors: Vec<(u64, u64)>,
        fd: Option<OwnedFd>, netns: Option<CString>, family: u8, opts: Opts,
        bound: bool, listening: bool, connected: bool, read_closed: bool, close_told: bool, write_failed: bool, relaying: bool, shut: Option<c_int>,
        connect: Option<Connect>, requests: VecDeque<Request>, senders: VecDeque<Sender>, sendfile: Option<SendFile>, empty_subs: Vec<u64>,
        ram_file: Option<RamFile>, input: Vec<u8>, headers: bool, output: VecDeque<u8>, received: Stats, sent: Stats, seq: u16,
    }

    impl Sock {
        fn new(kind: Kind, name: &str, owner: u64) -> Self {
                    Self {
                node: None, kind, program: None, name: name.into(), owner, links: vec![owner], monitors: vec![], fd: None, netns: None, family: 1,
                opts: Opts {
                    active: Active::Always, binary: false, packet: Packet::Raw, header: 0, deliver: 1, exit_on_close: true,
                    high: 8192, low: 4096, msgq: (8192, 4096), send_timeout: u32::MAX, send_timeout_close: false,
                    delay_send: false, packet_size: 0, buffer: 9216, read_packets: 5, show_reset: false, delimiter: 10,
                    read_ahead: true, non_block_send: false, debug: false,
                },
                bound: false, listening: false, connected: false, read_closed: false, close_told: false, write_failed: false, relaying: false, shut: None,
                connect: None, requests: VecDeque::new(), senders: VecDeque::new(), sendfile: None, empty_subs: vec![],
                ram_file: None, input: vec![], headers: false, output: VecDeque::new(), received: Stats::default(), sent: Stats::default(), seq: 0,
            }
        }
        fn raw(&self) -> Result<c_int, &'static str> { self.fd.as_ref().map(|f| f.as_raw_fd()).ok_or("einval") }
        fn next_seq(&mut self) -> u16 { self.seq = self.seq.wrapping_add(1); self.seq }
        fn wants_input(&self) -> bool {
            !self.relaying && self.fd.is_some() && !self.read_closed && match self.kind {
                Kind::Tcp if self.listening => !self.requests.is_empty(),
                Kind::Tcp => self.connected && (self.opts.active != Active::Passive || !self.requests.is_empty()),
                Kind::Udp => self.bound && (self.opts.active != Active::Passive || !self.requests.is_empty()),
                Kind::Program | Kind::Other => false,
            }
        }
        /// Account for one active-mode message. True when {tcp|udp}_passive is due.
        fn used_active(&mut self) -> bool {
            match self.opts.active {
                Active::Once => self.opts.active = Active::Passive,
                Active::Multi(n) if n <= 1 => { self.opts.active = Active::Passive; return true; }
                Active::Multi(n) => self.opts.active = Active::Multi(n - 1),
                _ => {}
            }
            false
        }
        fn data(&self, b: &[u8]) -> Term { with_header(b, self.opts.header, self.opts.binary) }

        /// Write queued output. Err means the peer can no longer receive.
        fn flush(&mut self) -> Result<(), i32> {
            let Some(fd) = self.fd.as_ref().map(|f| f.as_raw_fd()) else { return Ok(()) };
            flush(fd, &mut self.output)?;
            if self.output.is_empty() {
                if let Some(how) = self.shut.take() { unsafe { shutdown(fd, how); } }
            }
            Ok(())
        }
    }

    fn with_header(b: &[u8], header: usize, binary: bool) -> Term {
        if !binary || header == 0 { return packet::data(b, binary); }
        let n = header.min(b.len());
        Term::text(&b[..n], packet::data(&b[n..], true))
    }

    fn flush(fd: c_int, out: &mut VecDeque<u8>) -> Result<(), i32> {
        while !out.is_empty() {
            let part = out.as_slices().0;
            let n = unsafe { write(fd, part.as_ptr().cast(), part.len()) }; // SIGPIPE is ignored by std
            if n >= 0 { out.drain(..n as usize); continue; }
            match errno() { EINTR => {} EAGAIN => break, e => return Err(e) }
        }
        Ok(())
    }

    // ---- Addresses ----------------------------------------------------------

    /// Decode a driver address into a sockaddr and return the bytes that follow.
    fn address(family: u8, b: &[u8]) -> Result<(Vec<u8>, &[u8]), &'static str> {
        let Some(&tag) = b.first() else { return Err("einval") };
        if tag == 5 {
            let n = *b.get(1).ok_or("einval")? as usize;
            let path = b.get(2..2 + n).ok_or("einval")?;
            if n > 107 { return Err("einval"); }
            let mut out = 1u16.to_ne_bytes().to_vec();
            out.extend(path);
            if n > 0 && path[0] != 0 { out.push(0); }
            return Ok((out, &b[2 + n..]));
        }
        let port = b.get(1..3).ok_or("einval")?;
        let v4 = |ip: &[u8]| { let mut v = 2u16.to_ne_bytes().to_vec(); v.extend(port); v.extend(ip); v.extend([0; 8]); v };
        let v6 = |ip: &[u8], flow: &[u8], scope: u32| {
            let mut v = 10u16.to_ne_bytes().to_vec();
            v.extend(port); v.extend(flow); v.extend(ip); v.extend(scope.to_ne_bytes());
            v
        };
        let mut one = [0u8; 16];
        one[15] = 1;
        match (tag, family) {
            (1, 1) => Ok((v4(b.get(3..7).ok_or("einval")?), &b[7..])),
            (2, 2) => {
                let ip = b.get(3..19).ok_or("einval")?;
                Ok((v6(ip, b.get(19..23).ok_or("einval")?, be32(b.get(23..).unwrap_or(&[])).ok_or("einval")?), &b[27..]))
            }
            (3, 1) => Ok((v4(&[0; 4]), &b[3..])),
            (4, 1) => Ok((v4(&[127, 0, 0, 1]), &b[3..])),
            (3, 2) => Ok((v6(&[0; 16], &[0; 4], 0), &b[3..])),
            (4, 2) => Ok((v6(&one, &[0; 4], 0), &b[3..])),
            (1 | 2, _) => Err("eafnosupport"),
            _ => Err("einval"),
        }
    }

    fn encode_address(sa: &[u8]) -> Vec<u8> {
        match (sa.len() >= 2).then(|| u16::from_ne_bytes([sa[0], sa[1]])) {
            Some(2) if sa.len() >= 8 => [&[1], &sa[2..8]].concat(),
            Some(10) if sa.len() >= 24 => [&[2], &sa[2..4], &sa[8..24]].concat(),
            Some(1) => {
                let mut path = &sa[2..];
                if path.first() != Some(&0) { path = &path[..path.iter().position(|c| *c == 0).unwrap_or(path.len())]; }
                [&[5, path.len() as u8], path].concat()
            }
            _ => vec![0],
        }
    }

    fn read_address(fd: c_int, f: unsafe extern "C" fn(c_int, *mut u8, *mut u32) -> c_int) -> Reply {
        let (mut buf, mut len) = ([0u8; 128], 128u32);
        if unsafe { f(fd, buf.as_mut_ptr(), &mut len) } < 0 { return Err(last()); }
        Ok(encode_address(&buf[..(len as usize).min(128)]))
    }

    /// {IP, Port} terms for a {udp, S, IP, Port, Data} message.
    fn address_terms(vm: &mut Vm, enc: &[u8]) -> (Term, Term) {
        let int = |n: u16| Term::Int(n.into());
        let pair = |b: &[u8]| u16::from_be_bytes([b[0], b[1]]);
        match enc[0] {
            1 => (Term::tuple(enc[3..7].iter().map(|b| int(*b as u16)).collect()), int(pair(&enc[1..]))),
            2 => (Term::tuple(enc[3..19].chunks(2).map(|c| int(pair(c))).collect()), int(pair(&enc[1..]))),
            5 => (Term::tuple(vec![Term::Atom(vm.intern("local")), packet::data(&enc[2..], true)]), int(0)),
            _ => (Term::tuple(vec![Term::Atom(vm.intern("unspec")), packet::data(&[], true)]), int(0)),
        }
    }

    // ---- Options ------------------------------------------------------------

    /// Kernel options holding one int: (level, name, errors are reported).
    fn int_option(opt: u8, family: u8) -> Option<(c_int, c_int, bool)> {
        let v6 = family == 2;
        Some(match opt {
            0 => (1, 2, false), 1 => (1, 9, false), 2 => (1, 5, false), 4 => (1, 6, false), 6 => (1, 7, false),
            7 => (1, 8, false), 8 => (1, 12, true), 9 => (0, 1, true), 10 => (6, 1, false),
            12 => if v6 { (41, 18, false) } else { (0, 33, false) },
            13 => if v6 { (41, 19, false) } else { (0, 34, false) },
            16 => (41, 26, false), 17 | 18 => (1, 15, false), 41 => (41, 67, true), 46 => (0, 2, true),
            48 => (6, 3, false), 51 => (6, 6, true), 52 => (6, 4, true), 53 => (6, 5, true), 54 => (6, 18, true),
            _ => return None,
        })
    }

    fn set_raw(fd: c_int, level: c_int, name: c_int, val: &[u8]) -> Result<(), &'static str> {
        if unsafe { setsockopt(fd, level, name, val.as_ptr(), val.len() as u32) } < 0 { Err(last()) } else { Ok(()) }
    }
    fn get_raw(fd: c_int, level: c_int, name: c_int, size: usize) -> Result<Vec<u8>, &'static str> {
        let (mut buf, mut len) = (vec![0u8; size.max(1)], size as u32);
        if unsafe { getsockopt(fd, level, name, buf.as_mut_ptr(), &mut len) } < 0 { return Err(last()); }
        buf.truncate(len as usize);
        Ok(buf)
    }
    fn get_int(fd: c_int, level: c_int, name: c_int) -> Result<i32, &'static str> {
        Ok(i32::from_ne_bytes(get_raw(fd, level, name, 4)?.try_into().map_err(|_| "einval")?))
    }

    impl Sock {
        /// Apply encoded options. True when an {active, N} count reached zero.
        fn set_options(&mut self, mut b: &[u8]) -> Result<bool, &'static str> {
            let mut passive = false;
            while let Some((&opt, rest)) = b.split_first() {
                let val = be32(rest).ok_or("einval")?;
                let mut used = 4;
                let flag = val != 0;
                let o = &mut self.opts;
                match opt {
                    20 => o.buffer = (val as usize).max(1),
                    21 => o.header = val as usize,
                    22 => match val {
                        0 => o.active = Active::Passive,
                        1 => o.active = Active::Always,
                        2 => o.active = Active::Once,
                        _ => {
                            let n = i16::from_be_bytes(rest.get(4..6).ok_or("einval")?.try_into().unwrap()) as i32;
                            used = 6;
                            let n = if let Active::Multi(m) = o.active { m + n } else { n };
                            if !(-32768..=32767).contains(&n) { return Err("einval"); }
                            o.active = if n > 0 { Active::Multi(n) } else { passive = true; Active::Passive };
                        }
                    },
                    23 => { o.packet = Packet::from_code(val).ok_or("einval")?; self.headers = false; }
                    24 => o.binary = val == 1,
                    25 => o.deliver = val,
                    26 => o.exit_on_close = flag,
                    27 => o.high = val as usize,
                    28 => o.low = val as usize,
                    30 => o.send_timeout = val,
                    31 => o.delay_send = flag,
                    32 => o.packet_size = val as usize,
                    33 => o.read_packets = val.max(1),
                    35 => o.send_timeout_close = flag,
                    36 => o.msgq.0 = val,
                    37 => o.msgq.1 = val,
                    39 => o.show_reset = flag,
                    40 => o.delimiter = val,
                    49 => o.read_ahead = flag,
                    50 => o.non_block_send = flag,
                    99 => o.debug = flag,
                    19 => {}
                    3 => {
                        let secs = be32(&rest[4..]).ok_or("einval")?;
                        used = 8;
                        let _ = set_raw(self.raw()?, 1, 13, &[(val as i32).to_ne_bytes(), (secs as i32).to_ne_bytes()].concat());
                    }
                    11 => {
                        let fd = self.raw()?;
                        if self.family == 2 { let _ = set_raw(fd, 41, 17, &val.to_ne_bytes()); } else { let _ = set_raw(fd, 0, 32, &rest[..4]); }
                    }
                    14 | 15 => {
                        let fd = self.raw()?;
                        let index = be32(&rest[4..]).ok_or("einval")?.to_ne_bytes();
                        if val == 1 {
                            let ips = rest.get(8..16).ok_or("einval")?;
                            used = 16;
                            set_raw(fd, 0, if opt == 14 { 35 } else { 36 }, &[ips, &index].concat())?;
                        } else {
                            let ip = rest.get(8..24).ok_or("einval")?;
                            used = 24;
                            set_raw(fd, 41, if opt == 14 { 20 } else { 21 }, &[ip, &index].concat())?;
                        }
                    }
                    34 => {
                        let (name, len) = (be32(&rest[4..]).ok_or("einval")?, be32(rest.get(8..).unwrap_or(&[])).ok_or("einval")? as usize);
                        let data = rest.get(12..12 + len).ok_or("einval")?;
                        used = 12 + len;
                        set_raw(self.raw()?, val as i32, name as i32, data)?;
                    }
                    38 => {
                        let name = rest.get(4..4 + val as usize).ok_or("einval")?;
                        used = 4 + val as usize;
                        self.netns = Some(CString::new(name).map_err(|_| "einval")?);
                    }
                    42 => {
                        let name = rest.get(4..4 + val as usize).ok_or("einval")?;
                        used = 4 + val as usize;
                        set_raw(self.raw()?, 1, 25, name)?;
                    }
                    _ => {
                        let (level, name, report) = int_option(opt, self.family).ok_or("einval")?;
                        if opt == 7 { self.opts.buffer = self.opts.buffer.max(val as usize); }
                        let r = set_raw(self.raw()?, level, name, &(val as i32).to_ne_bytes());
                        if report { r?; }
                    }
                }
                b = rest.get(used..).ok_or("einval")?;
            }
            Ok(passive)
        }

        fn get_options(&self, mut b: &[u8]) -> Reply {
            // Once the socket is closed, the options of the system are left out of the answer.
            let fd = self.raw().unwrap_or(-1);
            let mut out = vec![];
            while let Some((&opt, rest)) = b.split_first() {
                b = rest;
                let o = &self.opts;
                let val = match opt {
                    20 => o.buffer as u32,
                    21 => o.header as u32,
                    22 => match o.active {
                        Active::Passive => 0,
                        Active::Always => 1,
                        Active::Once => 2,
                        Active::Multi(n) => { out.extend([22, 0, 0, 0, 3]); out.extend((n as i16).to_be_bytes()); continue; }
                    },
                    23 => o.packet as u32,
                    24 => o.binary as u32,
                    25 => o.deliver,
                    26 => o.exit_on_close as u32,
                    27 => o.high as u32,
                    28 => o.low as u32,
                    30 => o.send_timeout,
                    31 => o.delay_send as u32,
                    32 => o.packet_size as u32,
                    33 => o.read_packets,
                    35 => o.send_timeout_close as u32,
                    36 => o.msgq.0,
                    37 => o.msgq.1,
                    39 => o.show_reset as u32,
                    40 => o.delimiter,
                    49 => o.read_ahead as u32,
                    50 => o.non_block_send as u32,
                    99 => o.debug as u32,
                    38 => {
                        let Some(name) = &self.netns else { continue };
                        out.push(38);
                        out.extend((name.as_bytes().len() as u32).to_be_bytes());
                        out.extend(name.as_bytes());
                        continue;
                    }
                    3 => {
                        let Ok(v) = get_raw(fd, 1, 13, 8) else { continue };
                        out.push(3);
                        for c in v.chunks(4) { out.extend(i32::from_ne_bytes(c.try_into().unwrap()).to_be_bytes()); }
                        continue;
                    }
                    34 => {
                        let head = rest.get(..9).ok_or("einval")?;
                        let (level, name, n) = (be32(head).unwrap() as i32, be32(&head[4..]).unwrap() as i32, be32(&rest[9..]).ok_or("einval")? as usize);
                        let (init, used) = if head[8] == 1 { (rest.get(13..13 + n).ok_or("einval")?, 13 + n) } else { (&[][..], 13) };
                        b = &rest[used..];
                        if n > 0xffff { return Err("einval"); }
                        let mut buf = vec![0u8; n.max(1)];
                        buf[..init.len()].copy_from_slice(init);
                        let mut len = n as u32;
                        if unsafe { getsockopt(fd, level, name, buf.as_mut_ptr(), &mut len) } < 0 { continue; }
                        out.push(34);
                        out.extend(&head[..8]);
                        out.extend(len.to_be_bytes());
                        out.extend(&buf[..buf.len().min(len as usize)]);
                        continue;
                    }
                    42 => {
                        let Ok(v) = get_raw(fd, 1, 25, 16) else { continue };
                        let v = v.strip_suffix(&[0]).unwrap_or(&v);
                        out.push(42);
                        out.extend((v.len() as u32).to_be_bytes());
                        out.extend(v);
                        continue;
                    }
                    _ => {
                        let Some((level, name, _)) = int_option(opt, self.family) else { continue };
                        match get_int(fd, level, name) { Ok(v) => v as u32, Err(_) => continue }
                    }
                };
                out.push(opt);
                out.extend(val.to_be_bytes());
            }
            Ok(out)
        }

        fn statistics(&self, b: &[u8]) -> Reply {
            let mut out = vec![];
            for &k in b {
                let v = match k {
                    1 => self.received.count, 2 => self.received.max as u64, 3 => self.received.avg as u64, 4 => self.received.dev as u64,
                    5 => self.sent.count, 6 => self.sent.max as u64, 7 => self.sent.avg as u64, 8 => self.output.len() as u64,
                    9 => { out.push(9); out.extend(self.received.bytes.to_be_bytes()); continue; }
                    10 => { out.push(10); out.extend(self.sent.bytes.to_be_bytes()); continue; }
                    _ => return Err("einval"),
                };
                out.push(k);
                out.extend((v as u32).to_be_bytes());
            }
            Ok(out)
        }

        fn status(&self) -> u32 {
            let accepting = self.listening && !self.requests.is_empty();
            [(self.fd.is_some(), 0x01), (self.bound, 0x02), (self.connected, 0x04), (self.listening, 0x08),
             (self.connect.is_some(), 0x10), (accepting, 0x20), (self.output.len() >= self.opts.high, 0x80)]
                .iter().filter(|(on, _)| *on).map(|(_, bit)| bit).sum()
        }
    }

    // ---- Interfaces and services --------------------------------------------

    struct Interface { name: Vec<u8>, opts: Vec<(u8, Vec<u8>)> }

    fn interfaces() -> Result<Vec<Interface>, &'static str> {
        // sockaddr option value: family tag followed by the IP bytes.
        let ip = |p: *const u8| -> Option<Vec<u8>> {
            if p.is_null() { return None; }
            unsafe {
                match u16::from_ne_bytes([*p, *p.add(1)]) {
                    2 => Some([&[1], std::slice::from_raw_parts(p.add(4), 4)].concat()),
                    10 => Some([&[2], std::slice::from_raw_parts(p.add(8), 16)].concat()),
                    _ => None,
                }
            }
        };
        let mut head = std::ptr::null_mut();
        if unsafe { getifaddrs(&mut head) } < 0 { return Err(last()); }
        let (mut out, mut p) = (vec![], head);
        while !p.is_null() {
            let i = unsafe { &*p };
            p = i.next;
            let bits = [(0x1, 0x1), (0x2, 0x2), (0x8, 0x4), (0x10, 0x8), (0x40, 0x10), (0x1000, 0x20)];
            let flags: u32 = bits.iter().filter(|(os, _)| i.flags & os != 0).map(|(_, otp)| otp).sum();
            let mut opts = vec![(6, flags.to_be_bytes().to_vec())];
            if let Some(a) = ip(i.addr) {
                opts.push((1, a));
                if let Some(m) = ip(i.mask) { opts.push((5, m)); }
                if let Some(o) = ip(i.other) {
                    if i.flags & 0x10 != 0 { opts.push((3, o)); } else if i.flags & 0x2 != 0 { opts.push((2, o)); }
                }
            } else if !i.addr.is_null() && unsafe { *(i.addr as *const u16) } == 17 {
                let mac = unsafe { std::slice::from_raw_parts(i.addr.add(12), (*i.addr.add(11)).min(8) as usize) };
                if !mac.is_empty() { opts.push((7, [&(mac.len() as u16).to_be_bytes()[..], mac].concat())); }
            }
            out.push(Interface { name: unsafe { CStr::from_ptr(i.name) }.to_bytes().to_vec(), opts });
        }
        unsafe { freeifaddrs(head) };
        Ok(out)
    }

    fn interface_get(b: &[u8]) -> Reply {
        let n = *b.first().ok_or("einval")? as usize;
        let (name, wanted) = b.get(1..).filter(|r| r.len() >= n).ok_or("einval")?.split_at(n);
        let all: Vec<_> = interfaces()?.into_iter().filter(|i| i.name == name).collect();
        let mut out = vec![];
        for &opt in wanted {
            if opt == 4 {
                let path = format!("/sys/class/net/{}/mtu", String::from_utf8_lossy(name));
                let Some(mtu) = fs::read_to_string(path).ok().and_then(|s| s.trim().parse::<u32>().ok()) else { continue };
                out.push(4);
                out.extend(mtu.to_be_bytes());
            } else if let Some((_, v)) = all.iter().flat_map(|i| &i.opts).find(|(k, v)| *k == opt && !(matches!(opt, 1 | 2 | 3 | 5) && v[0] != 1)) {
                out.push(opt);
                out.extend(v);
            } else if opt == 2 && all.iter().any(|i| i.opts.iter().any(|(k, v)| *k == 1 && v[0] == 1)) {
                out.extend([2, 1, 0, 0, 0, 0]);
            }
        }
        Ok(out)
    }

    fn host_name() -> Reply {
        let mut buf = vec![0u8; 256];
        if unsafe { gethostname(buf.as_mut_ptr(), 256) } < 0 { return Err(last()); }
        buf.truncate(buf.iter().position(|c| *c == 0).unwrap_or(256));
        Ok(buf)
    }
    fn counted(b: &[u8]) -> Result<(CString, &[u8]), &'static str> {
        let n = *b.first().ok_or("einval")? as usize;
        let s = b.get(1..1 + n).ok_or("einval")?;
        Ok((CString::new(s).map_err(|_| "einval")?, &b[1 + n..]))
    }
    fn service_port(b: &[u8]) -> Reply {
        let (name, rest) = counted(b)?;
        let (proto, _) = counted(rest)?;
        let s = unsafe { getservbyname(name.as_ptr(), proto.as_ptr()).as_ref() }.ok_or("einval")?;
        Ok((s.port as u16).to_ne_bytes().to_vec())
    }
    fn service_name(b: &[u8]) -> Reply {
        let port = u16::from_ne_bytes(b.get(..2).ok_or("einval")?.try_into().unwrap());
        let (proto, _) = counted(&b[2..])?;
        let s = unsafe { getservbyport(port.into(), proto.as_ptr()).as_ref() }.ok_or("einval")?;
        Ok(unsafe { CStr::from_ptr(s.name) }.to_bytes().to_vec())
    }

    // ---- Port interface -----------------------------------------------------

    pub const PORT_ITEMS: &[&str] = &[
        "name", "connected", "links", "id", "input", "output", "queue_size", "monitors", "monitored_by",
        "locking", "parallelism", "memory", "os_pid", "registered_name",
    ];

    /// Bytes in the queue of a program or a descriptor from which its writers wait, as in the official VM.
    const BUSY: usize = 1 << 13;

    struct RelayDir {
        rd: OwnedFd,
        wr: OwnedFd,
        cap: usize,
        buffered: usize,
        pre_out: VecDeque<u8>,
        pending: VecDeque<u8>,
        eof_in: bool,
        dst_blocked: bool,
        done: bool,
        error: bool,
        bytes: u64,
    }

    impl RelayDir {
        fn new() -> Result<Self, &'static str> {
            let mut fds = [-1 as c_int; 2];
            if unsafe { pipe2(fds.as_mut_ptr(), SOCK_FLAGS) } < 0 { return Err(last()); }
            let rd = unsafe { OwnedFd::from_raw_fd(fds[0]) };
            let wr = unsafe { OwnedFd::from_raw_fd(fds[1]) };
            let _ = unsafe { fcntl(wr.as_raw_fd(), F_SETPIPE_SZ, RELAY_PIPE_SIZE) };
            let cap = unsafe { fcntl(wr.as_raw_fd(), F_GETPIPE_SZ) };
            let cap = if cap > 0 { cap as usize } else { 65536 };
            Ok(Self { rd, wr, cap, buffered: 0, pre_out: VecDeque::new(), pending: VecDeque::new(), eof_in: false, dst_blocked: false, done: false, error: false, bytes: 0 })
        }
        fn wants_in(&self) -> bool {
            !self.done && !self.eof_in && !self.dst_blocked
                && self.pre_out.is_empty() && self.pending.is_empty()
                && self.buffered < self.cap
        }
        fn wants_out(&self) -> bool {
            !self.done && (!self.pre_out.is_empty() || !self.pending.is_empty() || self.buffered > 0)
        }
        fn step(&mut self, src: c_int, dst: c_int) {
            if self.done { return; }
            if !self.pre_out.is_empty() {
                if flush(dst, &mut self.pre_out).is_err() {
                    self.pre_out.clear();
                    self.done = true;
                    self.error = true;
                    return;
                }
                if !self.pre_out.is_empty() { self.dst_blocked = true; return; }
            }
            if !self.pending.is_empty() {
                let before = self.pending.len();
                let res = flush(dst, &mut self.pending);
                self.bytes += (before - self.pending.len()) as u64;
                if res.is_err() {
                    self.pending.clear();
                    self.done = true;
                    self.error = true;
                    return;
                }
                if !self.pending.is_empty() { self.dst_blocked = true; return; }
            }
            let (rd, wr) = (self.rd.as_raw_fd(), self.wr.as_raw_fd());
            let flags = SPLICE_F_MOVE | SPLICE_F_NONBLOCK;
            for _ in 0..RELAY_ROUNDS {
                let mut moved = false;
                if !self.eof_in && self.buffered < self.cap {
                    let room = self.cap - self.buffered;
                    loop {
                        let n = unsafe { splice(src, std::ptr::null_mut(), wr, std::ptr::null_mut(), room, flags) };
                        if n > 0 { self.buffered += n as usize; moved = true; break; }
                        if n == 0 { self.eof_in = true; break; }
                        match errno() {
                            EINTR => continue,
                            EAGAIN => break,
                            _ => { self.eof_in = true; self.error = true; break; }
                        }
                    }
                }
                if self.buffered > 0 {
                    loop {
                        let n = unsafe { splice(rd, std::ptr::null_mut(), dst, std::ptr::null_mut(), self.buffered, flags) };
                        if n > 0 {
                            self.buffered -= n as usize;
                            self.bytes += n as u64;
                            self.dst_blocked = false;
                            moved = true;
                            break;
                        }
                        if n == 0 { break; }
                        match errno() {
                            EINTR => continue,
                            EAGAIN => { self.dst_blocked = true; break; }
                            _ => { self.done = true; self.error = true; return; }
                        }
                    }
                }
                if !moved || self.dst_blocked { break; }
            }
            if self.eof_in && self.pre_out.is_empty() && self.pending.is_empty() && self.buffered == 0 {
                unsafe { shutdown(dst, 1); }
                self.done = true;
            }
        }
    }

    struct Relay {
        caller: u64,
        a: u64,
        b: u64,
        ab: RelayDir,
        ba: RelayDir,
    }

    impl Relay {
        fn step(&mut self, fd_a: c_int, fd_b: c_int) {
            self.ab.step(fd_a, fd_b);
            self.ba.step(fd_b, fd_a);
            if self.ab.error || self.ba.error {
                if !self.ab.done {
                    if self.ab.pre_out.is_empty() && self.ab.pending.is_empty() && self.ab.buffered == 0 {
                        unsafe { shutdown(fd_b, 1); }
                    }
                    self.ab.done = true;
                }
                if !self.ba.done {
                    if self.ba.pre_out.is_empty() && self.ba.pending.is_empty() && self.ba.buffered == 0 {
                        unsafe { shutdown(fd_a, 1); }
                    }
                    self.ba.done = true;
                }
            }
        }
        fn finished(&self) -> bool { self.ab.done && self.ba.done }
    }

    #[derive(Default)]
    pub struct Driver {
        /// Closed ports whose queued output is still being written.
        flushing: Vec<(OwnedFd, VecDeque<u8>)>,
        /// Programs of closed ports, kept until they can be reaped.
        children: Vec<port_program::Child>,
        /// Active kernel-space TCP relays (gen_tcp:relay/2).
        relays: Vec<Relay>,
        resolver: Resolver,
    }

    impl Vm {
        pub fn atom(&mut self, s: &str) -> Term { Term::Atom(self.intern(s)) }
        fn error(&mut self, reason: &str) -> Term { Term::tuple(vec![self.atom("error"), self.atom(reason)]) }
        fn port_msg(&mut self, pid: u64, tag: &str, id: u64, rest: Vec<Term>) {
            let mut v = vec![self.atom(tag), Term::Port(id)];
            v.extend(rest);
            let _ = self.send_msg(&Term::Pid(pid), Term::tuple(v));
        }
        fn inet_async(&mut self, id: u64, pid: u64, seq: u16, result: Term) {
            self.port_msg(pid, "inet_async", id, vec![Term::Int(seq.into()), result]);
        }
        fn alive(&self, pid: u64) -> bool {
            self.pid_to_idx.get(&pid).is_some_and(|&i| !matches!(self.procs[i].state, ProcState::Exited(_)))
        }

        /// erlang:open_port/2.
        pub fn open_port(&mut self, pid: u64, spec: &Term, opts: &[Term]) -> Result<Term, Exc> {
            let badarg = "badarg";
            let Term::Tuple(v) = spec else { return Err(self.make_error(badarg)) };
            let [Term::Atom(how), what, ..] = &v[..] else { return Err(self.make_error(badarg)) };
            let how = self.atoms.get(*how).to_string();
            let driver = match kylix_bif::term_to_utf8_string(what).as_deref() {
                Ok("tcp_inet") => Some(Kind::Tcp),
                Ok("udp_inet") => Some(Kind::Udp),
                Ok("ram_file_drv") => Some(Kind::Other),
                _ => None,
            };
            let sock = match (how.as_str(), driver) {
                ("spawn" | "spawn_driver", Some(kind)) if v.len() == 2 => {
                    let name = match kind { Kind::Tcp => "tcp_inet", Kind::Udp => "udp_inet", _ => "ram_file_drv" };
                    let mut s = Sock::new(kind, name, pid);
                    if s.kind == Kind::Other {
                        s.opts.binary = opts.iter().any(|o| matches!(o, Term::Atom(a) if self.atoms.get(*a) == "binary"));
                        s.ram_file = Some(RamFile::default());
                    }
                    Ok(s)
                }
                ("plan", _) if v.len() == 2 => match if matches!(opts, [Term::Atom(a)] if self.atoms.get(*a) == "replace") { Err(port_program::replace(self, what)) } else { port_program::plan(self, what, opts) } {
                    Ok(p) => {
                        let mut s = Sock::new(Kind::Program, "plan", pid);
                        s.program = Some(p);
                        Ok(s)
                    }
                    Err((_, 0)) => Err(badarg),
                    Err((step, e)) => {
                        let reason = Term::tuple(vec![self.atom("plan"), Term::Int(step.into()), self.atom(posix(e))]);
                        return Err(Exc::new(self.intern("error"), reason));
                    }
                },
                ("spawn" | "spawn_executable", _) if v.len() == 2 => port_program::prepare(self, if how == "spawn_executable" { How::File } else { How::Line }, what, opts).and_then(|p| p.start()).map(|p| {
                    let mut s = Sock::new(Kind::Program, &kylix_bif::term_to_utf8_string(what).unwrap_or_default(), pid);
                    s.program = Some(p);
                    s
                }),
                ("events", _) if v.len() == 2 => port_program::events(self, opts).map(|p| {
                    let mut s = Sock::new(Kind::Program, "events", pid);
                    s.program = Some(p);
                    s
                }),
                ("fd", _) => port_program::descriptors(self, &v[1..], opts).map(|(name, p)| {
                    let mut s = Sock::new(Kind::Program, &name, pid);
                    s.program = Some(p);
                    s
                }),
                _ => Err(badarg),
            };
            match sock {
                Ok(s) => {
                    let id = self.next_port;
                    self.next_port += 1;
                    self.sockets.insert(id, s);
                    self.mark_owner(pid);
                    Ok(Term::Port(id))
                }
                Err(e) => Err(self.make_error(e)),
            }
        }

        /// Port ! {Owner, {command, Data} | close | {connect, Pid}}
        pub fn port_message(&mut self, id: u64, msg: &Term) {
            let Term::Tuple(v) = msg else { return };
            let [Term::Pid(from), request] = &v[..] else { return };
            if !self.sockets.get(&id).is_some_and(|s| s.owner == *from) { return; }
            match request {
                Term::Atom(a) if self.atoms.get(*a) == "close" => {
                    self.unlink_port(id, *from);
                    let normal = self.atom("normal");
                    self.close_port(id, normal);
                    let closed = self.atom("closed");
                    let _ = self.send_msg(&Term::Pid(*from), Term::tuple(vec![Term::Port(id), closed]));
                }
                Term::Tuple(r) if r.len() == 2 => match (&r[0], &r[1]) {
                    (Term::Atom(a), data) if self.atoms.get(*a) == "command" => {
                        let mut bytes = vec![];
                        if kylix_bif::collect_iolist(data, &mut bytes).is_ok() { let _ = self.inet_send(*from, id, &bytes, false); }
                    }
                    (Term::Atom(a), Term::Pid(new)) if self.atoms.get(*a) == "connect" => {
                        self.connect_port(id, *new);
                        let connected = self.atom("connected");
                        let _ = self.send_msg(&Term::Pid(*from), Term::tuple(vec![Term::Port(id), connected]));
                    }
                    _ => {}
                },
                _ => {}
            }
        }

        fn program_send(&mut self, pid: u64, id: u64, b: &[u8], nosuspend: bool) -> Result<Option<()>, Exc> {
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_ref().unwrap();
            if p.resolver { self.inet.resolver.request(id, b); return Ok(Some(())); }
            let Some(data) = p.frame(b) else { return Err(self.make_error("einval")) };
            if p.stdin.is_none() { return Ok(Some(())); }
            if nosuspend && s.output.len() >= BUSY { return Ok(None); }
            s.sent.add(b.len());
            s.output.extend(data);
            self.program_ready(id, None, true);
            // The caller waits while the queue is long, or for the signal of a port that failed.
            if let Some(s) = self.sockets.get_mut(&id).filter(|s| s.output.len() >= BUSY) {
                if let Some(&idx) = self.pid_to_idx.get(&pid) {
                    s.program.as_mut().unwrap().waiting.push(pid);
                    self.procs[idx].rare.suspended += 1;
                    self.pause = true;
                }
            }
            self.pause |= !self.sockets.contains_key(&id);
            Ok(Some(()))
        }

        fn wake_writers(&mut self, pids: Vec<u64>) {
            for pid in pids {
                let Some(&idx) = self.pid_to_idx.get(&pid) else { continue };
                if self.procs[idx].rare.suspended == 0 { continue; }
                self.procs[idx].rare.suspended -= 1;
                if self.procs[idx].rare.suspended == 0 && matches!(self.procs[idx].state, ProcState::Runnable) { self.resume(idx); }
            }
        }

        /// Before the VM ends: what programs and descriptors have not taken yet.
        pub fn flush_ports(&mut self) {
            let mut left = std::mem::take(&mut self.inet.flushing);
            for s in self.sockets.values_mut() {
                if let Some(fd) = s.program.as_mut().and_then(|p| p.stdin.take()) { left.push((fd, std::mem::take(&mut s.output))); }
            }
            for (fd, mut out) in left {
                while flush(fd.as_raw_fd(), &mut out).is_ok() && !out.is_empty() {
                    unsafe { poll(&mut PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 }, 1, 1000) };
                }
            }
        }

        /// erlang:port_control/3 of a plan (1: the input ends, 2: the size of the terminal, 3: how many more
        /// messages may come) or of events (4: one more file, 5: one less).
        fn program_control(&mut self, id: u64, cmd: i128, b: &[u8]) -> Result<Term, Exc> {
            use port_program::Source;
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_mut().unwrap();
            let fd = p.stdout.as_ref().map_or(-1, |f| f.as_raw_fd());
            let number = || b.get(..4).map(|n| u32::from_be_bytes(n.try_into().unwrap()));
            let result = match (&p.source, cmd, number()) {
                (Source::Plan, 1, _) => { p.ending = true; if s.output.is_empty() { p.stdin = None; } 0 }
                (Source::Plan, 2, Some(n)) => port_program::window(fd, (n >> 16) as u16, n as u16),
                (Source::Plan, 3, Some(n)) => { p.credit = Some(p.credit.unwrap_or(0).saturating_add(n)); 0 }
                (Source::Events, 4, Some(mask)) => port_program::watch(fd, mask, &b[4..]),
                (Source::Events, 5, Some(n)) => port_program::unwatch(fd, n as c_int),
                _ => return Err(self.make_error("badarg")),
            };
            if result < 0 { return Err(self.make_error(last())); }
            Ok(packet::data(&result.to_be_bytes(), true))
        }

        /// readable: whether it is the error output that has something.
        fn program_ready(&mut self, id: u64, readable: Option<bool>, writable: bool) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            let p = s.program.as_mut().unwrap();
            if writable {
                let failed = p.stdin.as_ref().and_then(|f| flush(f.as_raw_fd(), &mut s.output).err());
                let waiting = if failed.is_some() || s.output.len() < BUSY / 2 { std::mem::take(&mut p.waiting) } else { vec![] };
                if failed.is_some() { s.output.clear(); p.stdin = None; }
                if p.ending && s.output.is_empty() { p.stdin = None; }
                let descriptor = p.descriptor;
                self.wake_writers(waiting);
                if let (Some(e), true) = (failed, descriptor) {
                    let reason = self.atom(posix(e));
                    self.close_port(id, reason);
                    return;
                }
            }
            let Some(errors) = readable else { return };
            let Some(p) = self.sockets.get_mut(&id).and_then(|s| s.program.as_mut()) else { return };
            let Some(f) = (if errors { &p.stderr } else { &p.stdout }) else { return };
            // SAFETY: it stays open, for `p` has it.
            let mut f = std::mem::ManuallyDrop::new(unsafe { <File as std::os::fd::FromRawFd>::from_raw_fd(f.as_raw_fd()) });
            let mut buf = [0u8; READ_CHUNK];
            let mut said = vec![];
            let ended = match std::io::Read::read(&mut *f, &mut buf) {
                Ok(0) => true,
                Ok(n) => {
                    let s = self.sockets.get_mut(&id).unwrap();
                    s.received.add(n);
                    if errors { said.extend(&buf[..n]); } else { s.input.extend(&buf[..n]); }
                    false
                }
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted) => false,
                Err(_) => true,
            };
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_mut().unwrap();
            if ended { if errors { p.stderr = None; } else { p.stdout = None; } }
            if !ended { p.credit = p.credit.map(|n| n.saturating_sub(1)); }
            if errors && !ended {
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![Term::Atom(self.intern("stderr")), packet::data(&said, true)])]);
                let owner = self.sockets[&id].owner;
                let _ = self.send_msg(&Term::Pid(owner), msg);
                return;
            }
            let (owner, mut input, program) = (s.owner, std::mem::take(&mut s.input), s.program.take().unwrap());
            while let Some(d) = program.unframe(self, &mut input, ended) {
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("data"), d])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            let s = self.sockets.get_mut(&id).unwrap();
            s.input = input;
            s.program = Some(program);
            if ended && self.sockets.get(&id).is_some_and(|s| s.program.as_ref().unwrap().quiet()) { self.program_ended(id); }
        }

        /// The output ended or the program exited: report the status, then eof or exit.
        fn program_ended(&mut self, id: u64) {
            let s = self.sockets.get_mut(&id).unwrap();
            let p = s.program.as_mut().unwrap();
            let (owner, eof) = (s.owner, p.eof);
            if p.exit_status {
                let Some(code) = p.child.as_mut().and_then(|c| c.ended()) else { return };
                (p.exit_status, p.child, p.stdout) = (false, None, None);
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("exit_status"), Term::Int(code.into())])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            if eof {
                let msg = Term::tuple(vec![Term::Port(id), self.atom("eof")]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            } else {
                let normal = self.atom("normal");
                self.close_port(id, normal);
            }
        }

        /// True while something without a descriptor may finish.
        pub fn awaiting_child(&self) -> bool {
            self.sockets.values().any(|s| s.program.as_ref().is_some_and(|p| p.exit_status && p.child.as_ref().is_some_and(|c| c.end.is_none())))
        }

        fn poll_programs(&mut self) {
            for (pid, answer) in self.calls.take() {
                let Some(&idx) = self.pid_to_idx.get(&pid) else { self.aside.remove(&pid); continue };
                if let Some(wait) = self.aside.get_mut(&pid) { wait.1 = Some(answer); }
                if matches!(self.procs[idx].state, ProcState::Waiting(_)) { self.resume(idx); }
            }
            for (id, answer) in self.inet.resolver.0.take() {
                let Some(owner) = self.sockets.get(&id).map(|s| s.owner) else { continue };
                let msg = Term::tuple(vec![Term::Port(id), Term::tuple(vec![self.atom("data"), packet::data(&answer, true)])]);
                let _ = self.send_msg(&Term::Pid(owner), msg);
            }
            // With no output left to read, only the exit status is outstanding.
            let ended: Vec<u64> = self.sockets.iter()
                .filter(|(_, s)| s.program.as_ref().is_some_and(|p| p.exit_status && p.quiet())).map(|(id, _)| *id).collect();
            for id in ended { self.program_ended(id); }
            self.inet.children.retain_mut(|c| c.ended().is_none());
        }

        /// Close a port, answer whoever waits on it and signal links and monitors.
        pub fn close_port(&mut self, id: u64, reason: Term) -> bool {
            let Some(mut s) = self.sockets.remove(&id) else { return false };
            if s.relaying {
                let mut ended = vec![];
                let mut i = 0;
                while i < self.inet.relays.len() {
                    if self.inet.relays[i].a == id || self.inet.relays[i].b == id {
                        ended.push(self.inet.relays.swap_remove(i));
                    } else {
                        i += 1;
                    }
                }
                for r in ended { self.finish_relay(r); }
            }
            self.port_data.remove(&id);
            let closed = self.error("closed");
            let waiting = s.requests.iter().map(|r| (r.pid, r.seq)).chain(s.connect.iter().map(|c| (c.pid, c.seq)));
            for (pid, seq) in waiting.collect::<Vec<_>>() { self.inet_async(id, pid, seq, closed.clone()); }
            for w in s.senders.drain(..) { self.port_msg(w.pid, "inet_reply", id, vec![closed.clone(), w.reference]); }
            if let Some(f) = s.sendfile.take() { self.port_msg(f.pid, "sendfile", id, vec![closed]); }
            if !s.output.is_empty() && s.fd.is_some() {
                if let Some(fd) = s.fd.take() { self.inet.flushing.push((fd, std::mem::take(&mut s.output))); }
            }
            drop(s.fd);
            if let Some(p) = s.program {
                if let (Some(fd), false) = (p.stdin, s.output.is_empty()) { self.inet.flushing.push((fd, s.output)); }
                self.inet.children.extend(p.child);
                self.wake_writers(p.waiting);
            }
            for pid in s.links { self.deliver_exit_signal(Term::Port(id), pid, reason.clone(), true); }
            let (down, port) = (self.atom("DOWN"), self.atom("port"));
            for (r, pid) in s.monitors {
                let msg = Term::tuple(vec![down.clone(), Term::Ref(r), port.clone(), Term::Port(id), reason.clone()]);
                let _ = self.send_msg(&Term::Pid(pid), msg);
            }
            if let Some(node) = s.node { self.node_down(node); }
            true
        }

        /// Use a connected socket for the distribution.
        pub fn set_dist_port(&mut self, id: u64, node: AtomId) -> bool {
            let Some(s) = self.sockets.get_mut(&id).filter(|s| s.kind == Kind::Tcp && s.connected) else { return false };
            s.node = Some(node);
            true
        }

        /// Bytes received and sent by the open sockets.
        pub fn traffic(&self) -> (u64, u64) {
            self.sockets.values().fold((0, 0), |(i, o), s| (i + s.received.bytes, o + s.sent.bytes))
        }

        pub fn send_to_port(&mut self, id: u64, packet: &[u8]) {
            if let Some(s) = self.sockets.get_mut(&id) { let _ = s.send_stream(packet); }
        }

        /// Ports receive exit signals from linked processes and die with their owner.
        pub fn release_ports(&mut self, pid: u64, reason: &Term) {
            let normal = self.intern("normal");
            let is_normal = matches!(reason, Term::Atom(a) if *a == normal);
            let mut dying = vec![];
            for (id, s) in &mut self.sockets {
                s.monitors.retain(|(_, p)| *p != pid);
                let linked = s.links.contains(&pid);
                s.links.retain(|p| *p != pid);
                if linked && (s.owner == pid || !is_normal) { dying.push(*id); }
            }
            for id in dying { self.close_port(id, reason.clone()); }
        }

        pub fn link_port(&mut self, id: u64, pid: u64) -> bool {
            let Some(s) = self.sockets.get_mut(&id) else { return false };
            if !s.links.contains(&pid) { s.links.push(pid); }
            self.mark_owner(pid);
            true
        }
        pub fn unlink_port(&mut self, id: u64, pid: u64) {
            if let Some(s) = self.sockets.get_mut(&id) { s.links.retain(|p| *p != pid); }
        }
        pub fn connect_port(&mut self, id: u64, pid: u64) -> bool {
            let Some(s) = self.sockets.get_mut(&id) else { return false };
            s.owner = pid;
            self.link_port(id, pid)
        }
        pub fn monitor_port(&mut self, id: u64, pid: u64) -> Term {
            let r = self.next_ref;
            self.next_ref += 1;
            match self.sockets.get_mut(&id) {
                Some(s) => { s.monitors.push((r, pid)); self.mark_owner(pid); }
                None => {
                    let msg = Term::tuple(vec![self.atom("DOWN"), Term::Ref(r), self.atom("port"), Term::Port(id), self.atom("noproc")]);
                    let _ = self.send_msg(&Term::Pid(pid), msg);
                }
            }
            Term::Ref(r)
        }
        pub fn linked_ports(&self, pid: u64) -> Vec<u64> {
            self.sockets.iter().filter(|(_, s)| s.links.contains(&pid)).map(|(id, _)| *id).collect()
        }

        pub fn demonitor_port(&mut self, r: u64) -> bool {
            let mut found = false;
            for s in self.sockets.values_mut() { s.monitors.retain(|(m, _)| { found |= *m == r; *m != r }); }
            found
        }

        pub fn driver_port_info(&mut self, id: u64, item: &str) -> Option<Term> {
            let s = self.sockets.get(&id)?;
            let value = match item {
                "name" => Term::string(&s.name),
                "connected" => Term::Pid(s.owner),
                "links" => Term::list(s.links.iter().map(|p| Term::Pid(*p)).collect()),
                "id" => Term::int(id as i128 * 8),
                "input" => Term::int(s.received.bytes as i128),
                "output" => Term::int(s.sent.bytes as i128),
                "queue_size" => Term::int(s.output.len() as i128),
                "monitors" | "monitored_by" => {
                    let pids = if item == "monitors" { vec![] } else { s.monitors.iter().map(|(_, p)| Term::Pid(*p)).collect() };
                    Term::list(pids)
                }
                "locking" => self.atom("false"),
                "parallelism" => self.atom("false"),
                "memory" => Term::int((std::mem::size_of::<Sock>() + s.input.capacity() + s.output.capacity()) as i128),
                "os_pid" => match s.program.as_ref().and_then(|p| p.child.as_ref()) { Some(c) => Term::Int(c.pid.into()), None => self.atom("undefined") },
                "registered_name" => return Some(Term::Nil),
                _ => return None,
            };
            Some(Term::tuple(vec![self.atom(item), value]))
        }

        pub fn inet_control(&mut self, pid: u64, id: u64, cmd: i128, b: &[u8]) -> Result<Term, Exc> {
            if self.sockets.get(&id).is_some_and(|s| s.program.is_some()) { return self.program_control(id, cmd, b); }
            if !self.sockets.get(&id).is_some_and(|s| matches!(s.kind, Kind::Tcp | Kind::Udp)) || cmd < MAGIC { return Err(self.make_error("badarg")); }
            let (tag, bytes) = match self.inet_request(pid, id, cmd - MAGIC, b) {
                Ok(data) => (1, data),
                Err(reason) => (0, reason.as_bytes().to_vec()),
            };
            Ok(Term::cons(Term::Int(tag), packet::data(&bytes, false)))
        }

        fn inet_request(&mut self, pid: u64, id: u64, cmd: i128, b: &[u8]) -> Reply {
            let s = self.sockets.get_mut(&id).unwrap();
            let tcp = s.kind == Kind::Tcp;
            match cmd {
                1 | 13 => {
                    let (&family, rest) = b.split_first().ok_or("einval")?;
                    let (&kind, rest) = rest.split_first().ok_or("einval")?;
                    if s.fd.is_some() { return Err("einval"); }
                    let domain = match family { 1 => 2, 2 => 10, 5 => 1, _ => return Err("eafnosupport") };
                    if kind != if tcp { 1 } else { 2 } { return Err("einval"); }
                    let fd = if cmd == 13 {
                        s.bound = be32(rest.get(4..).unwrap_or(&[])).ok_or("einval")? != 0;
                        be32(rest).ok_or("einval")? as c_int
                    } else {
                        open_socket(s.netns.as_deref(), domain, kind as c_int | SOCK_FLAGS)?
                    };
                    if fd < 0 { return Err(last()); }
                    if cmd == 13 {
                        let real = get_int(fd, 1, 3)?;
                        if real != kind as i32 { return Err("einval"); }
                    }
                    s.fd = Some(unsafe { OwnedFd::from_raw_fd(fd) });
                    s.family = family;
                    if cmd == 13 {
                        let nb = std::net::TcpStream::from(s.fd.as_ref().unwrap().try_clone().map_err(|_| "ebadf")?);
                        nb.set_nonblocking(true).map_err(|_| "einval")?;
                        s.listening = tcp && get_int(fd, 1, 30).unwrap_or(0) == 1;
                        s.connected = !s.listening && read_address(fd, getpeername).is_ok();
                        s.bound |= s.connected || s.listening;
                    }
                    Ok(vec![])
                }
                3 => {
                    let time = be32(b).ok_or("einval")?;
                    let fd = s.raw()?;
                    if tcp && s.listening { return Err("einval"); }
                    if tcp && s.connected { return Err("eisconn"); }
                    if s.connect.is_some() { return Err("einval"); }
                    let (addr, _) = address(s.family, &b[4..])?;
                    let r = unsafe { connect(fd, addr.as_ptr(), addr.len() as u32) };
                    let pending = r < 0 && errno() == EINPROGRESS;
                    if r < 0 && !pending { return Err(last()); }
                    let seq = s.next_seq();
                    s.bound = true;
                    if pending {
                        s.connect = Some(Connect { pid, seq, deadline: deadline(time) });
                    } else {
                        s.connected = true;
                        let ok = self.atom("ok");
                        self.inet_async(id, pid, seq, ok);
                    }
                    Ok(seq.to_be_bytes().to_vec())
                }
                4 => if s.connected { read_address(s.raw().map_err(|_| "enotconn")?, getpeername) } else { Err("enotconn") },
                5 => if s.bound { read_address(s.raw().map_err(|_| "ebadf")?, getsockname) } else { Err("einval") },
                6 => {
                    let fd = s.raw()?;
                    let (addr, _) = address(s.family, b)?;
                    if unsafe { bind(fd, addr.as_ptr(), addr.len() as u32) } < 0 { return Err(last()); }
                    s.bound = true;
                    let name = read_address(fd, getsockname)?;
                    Ok(if name[0] == 5 { vec![0, 0] } else { name[1..3].to_vec() })
                }
                7 => {
                    if s.relaying { return Err("ebusy"); }
                    let passive = s.set_options(b)?;
                    let owner = s.owner;
                    let tag = if tcp { "tcp_passive" } else { "udp_passive" };
                    if passive { self.port_msg(owner, tag, id, vec![]); }
                    self.inet_deliver(id);
                    Ok(vec![])
                }
                8 => s.get_options(b),
                11 => s.statistics(b),
                12 => host_name(),
                14 => Ok((s.raw()? as u32).to_be_bytes().to_vec()),
                15 => Ok([(s.family as u32).to_be_bytes(), if tcp { 1u32 } else { 2 }.to_be_bytes()].concat()),
                16 => Ok(s.status().to_be_bytes().to_vec()),
                17 => service_port(b),
                18 => service_name(b),
                21 => {
                    let mut out = vec![];
                    let mut seen = HashSet::new();
                    for i in interfaces()? {
                        if i.opts.iter().any(|(k, v)| *k == 1 && v[0] == 1) && seen.insert(i.name.clone()) { out.extend(i.name); out.push(0); }
                    }
                    Ok(out)
                }
                22 => interface_get(b),
                // Changing an interface is not supported.
                23 if b.len() == 1 + b[0] as usize => Ok(vec![]),
                24 => {
                    let mut out = vec![];
                    for &k in b {
                        if k != 1 { return Err("einval"); }
                        out.push(1);
                        out.extend((s.output.len() as u32).to_be_bytes());
                        if !s.output.is_empty() { s.empty_subs.push(pid); }
                    }
                    Ok(out)
                }
                25 => {
                    let mut out = vec![];
                    for i in interfaces()? {
                        out.extend(i.name);
                        out.push(0);
                        for (k, v) in i.opts { out.push(k); out.extend(v); }
                        out.push(0);
                    }
                    Ok(out)
                }
                26 if tcp => {
                    if !s.listening { return Err("einval"); }
                    let time = be32(b).ok_or("einval")?;
                    let seq = s.next_seq();
                    s.requests.push_back(Request { pid, seq, wait: Wait::Accept, deadline: deadline(time) });
                    self.inet_ready(id, true, false);
                    Ok(seq.to_be_bytes().to_vec())
                }
                27 if tcp => {
                    let backlog = u16::from_be_bytes(b.get(..2).ok_or("einval")?.try_into().unwrap());
                    if unsafe { listen(s.raw()?, backlog.into()) } < 0 { return Err(last()); }
                    s.bound = true;
                    s.listening = true;
                    Ok(vec![])
                }
                42 if tcp => {
                    if s.relaying { return Err("ebusy"); }
                    let (time, n) = (be32(b).ok_or("einval")?, be32(b.get(4..).unwrap_or(&[])).ok_or("einval")? as usize);
                    if s.read_closed && s.fd.is_some() { return Err(if s.opts.active == Active::Passive { "closed" } else { "einval" }); }
                    if !s.connected || s.fd.is_none() { return Err("enotconn"); }
                    if s.opts.active != Active::Passive || s.opts.packet != Packet::Raw && n != 0 { return Err("einval"); }
                    if n > MAX_PACKET { return Err("enomem"); }
                    self.inet_receive(pid, id, time, n)
                }
                60 if !tcp => {
                    let (time, n) = (be32(b).ok_or("einval")?, be32(b.get(4..).unwrap_or(&[])).ok_or("einval")? as usize);
                    if s.opts.active != Active::Passive || !s.bound { return Err("einval"); }
                    self.inet_receive(pid, id, time, n)
                }
                43 if tcp => {
                    if s.relaying { return Err("ebusy"); }
                    if !s.connected { return Err("enotconn"); }
                    s.input.splice(0..0, b.iter().copied());
                    self.inet_deliver(id);
                    Ok(vec![])
                }
                44 if tcp => {
                    if !s.connected || s.fd.is_none() { return Err("enotconn"); }
                    let how = *b.first().ok_or("einval")? as c_int;
                    if how != 0 && !s.output.is_empty() { s.shut = Some(how); return Ok(vec![]); }
                    if unsafe { shutdown(s.raw()?, how) } < 0 { return Err(last()); }
                    Ok(vec![])
                }
                // sendfile/4: the answer is a message, sent when the socket has taken everything.
                45 if tcp => {
                    if s.relaying { return Err("ebusy"); }
                    if !s.connected { return Err("enotconn"); }
                    if b.len() != 20 || s.sendfile.is_some() { return Err("einval"); }
                    let word = |i: usize| u64::from_be_bytes(b[i..i + 8].try_into().unwrap());
                    let fd = i32::from_ne_bytes(b[..4].try_into().unwrap());
                    if fd < 0 { return Err("ebadf"); }
                    // SAFETY: the descriptor comes from prim_file, which keeps it open during this call.
                    let file = unsafe { std::os::fd::BorrowedFd::borrow_raw(fd) }.try_clone_to_owned().map_err(|e| posix(e.raw_os_error().unwrap_or(9)))?;
                    s.sendfile = Some(SendFile { pid, file: file.into(), offset: word(4), left: if word(12) == 0 { u64::MAX } else { word(12) }, sent: 0 });
                    Ok(vec![])
                }
                _ => Err("einval"),
            }
        }

        fn inet_receive(&mut self, pid: u64, id: u64, time: u32, n: usize) -> Reply {
            let s = self.sockets.get_mut(&id).unwrap();
            let seq = s.next_seq();
            s.requests.push_back(Request { pid, seq, wait: Wait::Recv(n), deadline: deadline(time) });
            self.inet_deliver(id);
            if self.sockets.get(&id).is_some_and(Sock::wants_input) { self.inet_ready(id, true, false); }
            Ok(seq.to_be_bytes().to_vec())
        }

        /// erlang:port_command/2,3. None is a busy port with nosuspend.
        pub fn inet_send(&mut self, pid: u64, id: u64, b: &[u8], nosuspend: bool) -> Result<Option<()>, Exc> {
            match self.sockets.get(&id).map(|s| &s.kind) {
                Some(Kind::Program) => return self.program_send(pid, id, b, nosuspend),
                Some(Kind::Other) => {
                    let s = self.sockets.get_mut(&id).unwrap();
                    let (owner, answer) = (s.owner, s.ram_file.as_mut().and_then(|f| f.command(b)));
                    let data = match answer {
                        Some(Ok((header, data))) => {
                            let tail = data.map_or(Term::Nil, |d| packet::data(&d, s.opts.binary));
                            Term::text(&header, tail)
                        }
                        Some(Err(e)) => Term::cons(Term::Int(1), Term::string(e)),
                        None => return Ok(Some(())),
                    };
                    let data = Term::tuple(vec![self.atom("data"), data]);
                    let _ = self.send_msg(&Term::Pid(owner), Term::tuple(vec![Term::Port(id), data]));
                    return Ok(Some(()));
                }
                None => return Err(self.make_error("badarg")),
                _ => {}
            }
            let Some((n, rest)) = b.split_first_chunk::<2>().map(|(n, r)| (u16::from_be_bytes(*n) as usize, r)) else { return Err(self.make_error("badarg")) };
            if rest.len() < n { return Err(self.make_error("badarg")); }
            let (reference, body) = rest.split_at(n);
            let reference = kylix_bif::decode_etf(reference, &mut self.atoms).map_err(|_| self.make_error("badarg"))?.0;
            let s = self.sockets.get_mut(&id).unwrap();
            let result = if s.kind == Kind::Udp { s.send_datagram(body) } else {
                if nosuspend && s.output.len() >= s.opts.high { return Ok(None); }
                match s.send_stream(body) {
                    Ok(true) => Ok(()),
                    Ok(false) => {
                        let deadline = deadline(s.opts.send_timeout);
                        s.senders.push_back(Sender { pid, reference, deadline });
                        return Ok(Some(()));
                    }
                    Err(e) => Err(e),
                }
            };
            let status = match result { Ok(()) => self.atom("ok"), Err(e) => self.error(e) };
            self.port_msg(pid, "inet_reply", id, vec![status, reference]);
            Ok(Some(()))
        }

        /// Send the next piece of the file of sendfile/4 once the output queue is empty.
        fn send_file(&mut self, id: u64) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            if !s.output.is_empty() { return; }
            let Some(f) = &mut s.sendfile else { return };
            let mut buf = vec![0; f.left.min(READ_CHUNK as u64) as usize];
            let result = if s.write_failed { Err("closed") } else {
                match std::os::unix::fs::FileExt::read_at(&f.file, &mut buf, f.offset) {
                    Ok(0) => Ok(f.sent),
                    Ok(n) => {
                        f.offset += n as u64;
                        f.left -= n as u64;
                        f.sent += n as u64;
                        s.sent.add(n);
                        s.output.extend(&buf[..n]);
                        match s.flush() { Ok(()) => return, Err(_) => { s.write_failed = true; s.output.clear(); Err("closed") } }
                    }
                    Err(e) => Err(posix(e.raw_os_error().unwrap_or(5))),
                }
            };
            let pid = s.sendfile.take().unwrap().pid;
            let result = match result {
                Ok(n) => Term::tuple(vec![self.atom("ok"), Term::int((n & 0xffff_ffff).into()), Term::int((n >> 32).into())]),
                Err(e) => self.error(e),
            };
            self.port_msg(pid, "sendfile", id, vec![result]);
        }

        /// Act on poll results for one socket.
        fn inet_ready(&mut self, id: u64, readable: bool, writable: bool) {
            let Some(s) = self.sockets.get_mut(&id) else { return };
            let Some(fd) = s.fd.as_ref().map(|f| f.as_raw_fd()) else { return };
            if writable && s.connect.is_some() {
                let err = get_int(fd, 1, 4).unwrap_or(0);
                let c = s.connect.take().unwrap();
                s.connected = err == 0;
                let result = if err == 0 { self.atom("ok") } else { self.error(posix(err)) };
                self.inet_async(id, c.pid, c.seq, result);
                return;
            }
            if writable && !s.output.is_empty() {
                if s.flush().is_err() { s.write_failed = true; s.output.clear(); }
                let failed = s.write_failed;
                if failed || s.output.len() <= s.opts.low {
                    let (senders, subs) = (std::mem::take(&mut s.senders), if s.output.is_empty() { std::mem::take(&mut s.empty_subs) } else { vec![] });
                    let status = if failed { self.error("closed") } else { self.atom("ok") };
                    for w in senders { self.port_msg(w.pid, "inet_reply", id, vec![status.clone(), w.reference]); }
                    for p in subs { self.port_msg(p, "empty_out_q", id, vec![]); }
                }
            }
            if writable { self.send_file(id); }
            let Some(s) = self.sockets.get_mut(&id) else { return };
            if !readable || !s.wants_input() { return; }
            if s.kind == Kind::Udp { return self.receive_datagrams(id, fd); }
            if s.listening { return self.accept_waiting(id, fd); }
            let mut buf = [0u8; READ_CHUNK];
            let n = unsafe { recvfrom(fd, buf.as_mut_ptr(), buf.len(), 0, std::ptr::null_mut(), std::ptr::null_mut()) };
            if n > 0 {
                s.input.extend_from_slice(&buf[..n as usize]);
                return self.inet_deliver(id);
            }
            let err = if n < 0 { errno() } else { 0 };
            if !matches!(err, EAGAIN | EINTR) { self.stream_ended(id, err); }
        }

        fn stream_ended(&mut self, id: u64, err: i32) {
            let s = self.sockets.get_mut(&id).unwrap();
            let (owner, exit) = (s.owner, s.opts.exit_on_close);
            let reason = if err == 0 || err == 104 && !s.opts.show_reset { None } else { Some(posix(err)) };
            s.read_closed = true;
            s.input.clear();
            if s.opts.active == Active::Passive {
                if exit { s.fd = None; s.output.clear(); s.write_failed = true; }
                let requests = std::mem::take(&mut s.requests);
                let error = self.error(reason.unwrap_or("closed"));
                for r in requests { self.inet_async(id, r.pid, r.seq, error.clone()); }
                return;
            }
            s.close_told = true;
            if let Some(e) = reason { let e = self.atom(e); self.port_msg(owner, "tcp_error", id, vec![e]); }
            self.port_msg(owner, "tcp_closed", id, vec![]);
            if exit { self.driver_exit(id); }
        }

        /// The driver closing its own port tells monitors and links, but not its owner, which
        /// has the message of the driver.
        fn driver_exit(&mut self, id: u64) {
            if let Some(s) = self.sockets.get_mut(&id) { let owner = s.owner; s.links.retain(|p| *p != owner); }
            let normal = self.atom("normal");
            self.close_port(id, normal);
        }

        fn accept_waiting(&mut self, id: u64, fd: c_int) {
            while let Some(s) = self.sockets.get_mut(&id) {
                let Some(pid) = s.requests.front().map(|r| r.pid) else { return };
                if !self.alive(pid) { self.sockets.get_mut(&id).unwrap().requests.pop_front(); continue; }
                let s = self.sockets.get_mut(&id).unwrap();
                let new = unsafe { accept4(fd, std::ptr::null_mut(), std::ptr::null_mut(), SOCK_FLAGS) };
                let err = if new < 0 { errno() } else { 0 };
                if err == EAGAIN { return; }
                if matches!(err, EINTR | 103) { continue; }
                let r = s.requests.pop_front().unwrap();
                let result = if new < 0 { self.error(posix(err)) } else {
                    let mut c = Sock::new(Kind::Tcp, &s.name, r.pid);
                    c.opts = s.opts.clone();
                    c.opts.active = Active::Passive;
                    c.family = s.family;
                    c.fd = Some(unsafe { OwnedFd::from_raw_fd(new) });
                    (c.bound, c.connected) = (true, true);
                    let port = self.next_port;
                    self.next_port += 1;
                    self.sockets.insert(port, c);
                    self.mark_owner(r.pid);
                    Term::tuple(vec![self.atom("ok"), Term::Port(port)])
                };
                self.inet_async(id, r.pid, r.seq, result);
            }
        }

        fn receive_datagrams(&mut self, id: u64, fd: c_int) {
            let mut buf = vec![0u8; READ_CHUNK];
            let rounds = self.sockets[&id].opts.read_packets;
            for _ in 0..rounds {
                let Some(s) = self.sockets.get_mut(&id) else { return };
                if !s.wants_input() { return; }
                let (mut sa, mut len) = ([0u8; 128], 128u32);
                let n = unsafe { recvfrom(fd, buf.as_mut_ptr(), buf.len(), 0, sa.as_mut_ptr(), &mut len) };
                let err = if n < 0 { errno() } else { 0 };
                if err == EAGAIN { return; }
                if err == EINTR { continue; }
                let active = s.opts.active != Active::Passive;
                let owner = s.owner;
                if err != 0 {
                    if active {
                        let e = self.atom(posix(err));
                        self.port_msg(owner, "udp_error", id, vec![e]);
                    } else if let Some(r) = s.requests.pop_front() {
                        let e = self.error(posix(err));
                        self.inet_async(id, r.pid, r.seq, e);
                    }
                    continue;
                }
                let body = &buf[..n as usize];
                s.received.add(body.len());
                let from = encode_address(&sa[..(len as usize).min(128)]);
                let data = s.data(body);
                if active {
                    let passive = s.used_active();
                    let (ip, port) = address_terms(self, &from);
                    self.port_msg(owner, "udp", id, vec![ip, port, data]);
                    if passive { self.port_msg(owner, "udp_passive", id, vec![]); }
                } else {
                    let r = s.requests.pop_front().unwrap();
                    let list = Term::text(&from, data);
                    let ok = Term::tuple(vec![self.atom("ok"), list]);
                    self.inet_async(id, r.pid, r.seq, ok);
                }
            }
        }

        /// Hand buffered stream data to the owner or to waiting receivers.
        fn inet_deliver(&mut self, id: u64) {
            while let Some(s) = self.sockets.get_mut(&id) {
                if s.kind != Kind::Tcp || s.listening { return; }
                let active = s.opts.active != Active::Passive;
                if active && s.read_closed && s.connected && !s.close_told {
                    // The peer closed while the socket was passive. It is said once, and what goes out still does.
                    s.close_told = true;
                    let (owner, exit) = (s.owner, s.opts.exit_on_close);
                    self.port_msg(owner, "tcp_closed", id, vec![]);
                    if exit { self.driver_exit(id); }
                    return;
                }
                let wanted = match s.requests.front() {
                    _ if active => 0,
                    Some(Request { wait: Wait::Recv(n), .. }) => *n,
                    _ => return,
                };
                if s.input.is_empty() { return; }
                let kind = s.opts.packet;
                let found = if wanted > 0 {
                    if s.input.len() < wanted { return; }
                    Length::Whole(wanted)
                } else {
                    packet::length(kind, &s.input, s.opts.packet_size, s.opts.buffer, s.opts.delimiter as u8, s.headers)
                };
                let n = match found {
                    Length::Whole(n) => n,
                    Length::More(_) => return,
                    Length::Invalid => {
                        let owner = s.owner;
                        s.input.clear();
                        if active {
                            let e = self.atom("emsgsize");
                            self.port_msg(owner, "tcp_error", id, vec![e]);
                            self.stream_ended(id, 0);
                        } else {
                            s.read_closed = true;
                            if s.opts.exit_on_close { s.fd = None; s.write_failed = true; }
                            let requests = std::mem::take(&mut s.requests);
                            let e = self.error("emsgsize");
                            for r in requests { self.inet_async(id, r.pid, r.seq, e.clone()); }
                        }
                        return;
                    }
                };
                let bytes: Vec<u8> = s.input.drain(..n).collect();
                s.received.add(n);
                if let (Some(node), true) = (s.node, active) { self.dist_packet(node, kind.body(&bytes)); continue; }
                let plain = s.data(if wanted > 0 { &bytes } else { kind.body(&bytes) });
                let mut headers = s.headers;
                let parsed = packet::parse(self, kind, &bytes, &mut headers);
                let s = self.sockets.get_mut(&id).unwrap();
                s.headers = headers;
                if active {
                    let owner = s.owner;
                    let passive = s.used_active();
                    match parsed {
                        Some(Term::Tuple(v)) if kind == Packet::SslTls => self.port_msg(owner, "ssl_tls", id, v[2..].to_vec()),
                        Some(t) => self.port_msg(owner, "http", id, vec![t]),
                        None => self.port_msg(owner, "tcp", id, vec![plain]),
                    }
                    if passive { self.port_msg(owner, "tcp_passive", id, vec![]); }
                } else {
                    let r = s.requests.pop_front().unwrap();
                    let ok = Term::tuple(vec![self.atom("ok"), parsed.unwrap_or(plain)]);
                    self.inet_async(id, r.pid, r.seq, ok);
                }
            }
        }

        pub fn inet_deadline(&self) -> Option<Instant> {
            self.sockets.values().flat_map(|s| {
                s.requests.iter().filter_map(|r| r.deadline)
                    .chain(s.connect.iter().filter_map(|c| c.deadline))
                    .chain(s.senders.iter().filter_map(|w| w.deadline))
            }).min()
        }

        /// Whether a process has much to read already and is not waiting for a message. The program or the
        /// descriptor that sends to it then waits, instead of what it says filling the memory.
        fn behind(&self, pid: u64) -> bool {
            self.pid_to_idx.get(&pid).is_some_and(|&i| matches!(self.procs[i].state, ProcState::Runnable) && self.procs[i].mailbox.len() >= 32)
        }

        /// gen_tcp:relay/2: splice two connected TCP sockets in the kernel.
        pub fn tcp_relay(&mut self, proc_idx: usize, a: &Term, b: &Term) -> Result<Term, Exc> {
            let (Term::Port(id_a), Term::Port(id_b)) = (a, b) else { return Err(self.make_error("badarg")) };
            let (id_a, id_b) = (*id_a, *id_b);
            if id_a == id_b { return Ok(self.error("einval")); }
            for id in [id_a, id_b] {
                let Some(s) = self.sockets.get(&id) else { return Ok(self.error("closed")) };
                if s.kind != Kind::Tcp || s.listening || s.fd.is_none() || s.connect.is_some() || s.sendfile.is_some() {
                    return Ok(self.error("einval"));
                }
                if !s.connected { return Ok(self.error("enotconn")); }
                if s.relaying { return Ok(self.error("ebusy")); }
            }
            // First the pipes: if there are no more descriptors, the sockets stay as they were.
            let (mut ab, mut ba) = match (RelayDir::new(), RelayDir::new()) {
                (Ok(ab), Ok(ba)) => (ab, ba),
                (Err(e), _) | (_, Err(e)) => return Ok(self.error(e)),
            };
            let (fd_a, in_a, out_a, eof_a, req_a, snd_a) = {
                let s = self.sockets.get_mut(&id_a).unwrap();
                let _ = s.flush();
                (
                    s.fd.as_ref().unwrap().as_raw_fd(),
                    VecDeque::from(std::mem::take(&mut s.input)),
                    std::mem::take(&mut s.output),
                    s.read_closed,
                    std::mem::take(&mut s.requests),
                    std::mem::take(&mut s.senders),
                )
            };
            let (fd_b, in_b, out_b, eof_b, req_b, snd_b) = {
                let s = self.sockets.get_mut(&id_b).unwrap();
                let _ = s.flush();
                (
                    s.fd.as_ref().unwrap().as_raw_fd(),
                    VecDeque::from(std::mem::take(&mut s.input)),
                    std::mem::take(&mut s.output),
                    s.read_closed,
                    std::mem::take(&mut s.requests),
                    std::mem::take(&mut s.senders),
                )
            };
            (ab.pre_out, ab.pending, ab.eof_in) = (out_b, in_a, eof_a);
            (ba.pre_out, ba.pending, ba.eof_in) = (out_a, in_b, eof_b);
            let ebusy = self.error("ebusy");
            for r in req_a { self.inet_async(id_a, r.pid, r.seq, ebusy.clone()); }
            for r in req_b { self.inet_async(id_b, r.pid, r.seq, ebusy.clone()); }
            let ok = self.atom("ok");
            for w in snd_a { self.port_msg(w.pid, "inet_reply", id_a, vec![ok.clone(), w.reference]); }
            for w in snd_b { self.port_msg(w.pid, "inet_reply", id_b, vec![ok.clone(), w.reference]); }
            for id in [id_a, id_b] {
                let s = self.sockets.get_mut(&id).unwrap();
                s.opts.active = Active::Passive;
                s.relaying = true;
            }
            let caller = self.procs[proc_idx].pid;
            let mut relay = Relay { caller, a: id_a, b: id_b, ab, ba };
            relay.step(fd_a, fd_b);
            if relay.finished() {
                self.finish_relay(relay);
            } else {
                self.inet.relays.push(relay);
            }
            Ok(ok)
        }

        fn finish_relay(&mut self, r: Relay) {
            if let Some(sa) = self.sockets.get_mut(&r.a) {
                sa.relaying = false;
                sa.received.bytes += r.ab.bytes;
                sa.sent.bytes += r.ba.bytes;
                if r.ab.eof_in { sa.read_closed = true; }
            }
            if let Some(sb) = self.sockets.get_mut(&r.b) {
                sb.relaying = false;
                sb.received.bytes += r.ba.bytes;
                sb.sent.bytes += r.ab.bytes;
                if r.ba.eof_in { sb.read_closed = true; }
            }
            let counts = Term::tuple(vec![Term::int(r.ab.bytes as i128), Term::int(r.ba.bytes as i128)]);
            let msg = Term::tuple(vec![self.atom("tcp_relay"), Term::Port(r.a), Term::Port(r.b), counts]);
            let _ = self.send_msg(&Term::Pid(r.caller), msg);
        }

        /// Wait up to `wait` for socket events and process them and any timeouts.
        pub fn poll_sockets(&mut self, wait: Duration) {
            let (mut fds, mut ids) = (vec![], vec![]);
            for (id, s) in &self.sockets {
                if let Some(p) = &s.program {
                    // The end of a program matters after the end of its output.
                    let end = p.child.as_ref().filter(|_| p.exit_status && p.quiet()).and_then(|c| c.end.as_ref());
                    let wanted = p.credit.map_or_else(|| !self.behind(s.owner), |n| n > 0);
                    let ends = [(end, 0), (p.stdin.as_ref().filter(|_| !s.output.is_empty()), POLLOUT), (p.stdout.as_ref().filter(|_| wanted), POLLIN), (p.stderr.as_ref().filter(|_| wanted), POLLIN)];
                    for (fd, events) in ends { if let Some(fd) = fd { fds.push(PollFd { fd: fd.as_raw_fd(), events: if events == 0 { POLLIN } else { events }, revents: 0 }); ids.push(*id); } }
                }
                if s.relaying { continue; }
                let Some(fd) = &s.fd else { continue };
                let events = if s.wants_input() { POLLIN } else { 0 } | if s.connect.is_some() || !s.output.is_empty() || s.sendfile.is_some() { POLLOUT } else { 0 };
                if events != 0 { fds.push(PollFd { fd: fd.as_raw_fd(), events, revents: 0 }); ids.push(*id); }
            }
            for (fd, _) in &self.inet.flushing { fds.push(PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 }); }
            for fd in [self.calls.descriptor(), self.inet.resolver.0.descriptor()].into_iter().flatten() { fds.push(PollFd { fd, events: POLLIN, revents: 0 }); }
            let stdin = (!self.ttys.selects.is_empty()).then(|| {
                fds.push(PollFd { fd: 0, events: POLLIN, revents: 0 });
                fds.len() - 1
            });
            let mut relay_entries: Vec<(usize, Option<usize>, Option<usize>, c_int, c_int)> = Vec::new();
            for (ri, r) in self.inet.relays.iter().enumerate() {
                let (Some(fd_a), Some(fd_b)) = (
                    self.sockets.get(&r.a).and_then(|s| s.fd.as_ref()).map(|f| f.as_raw_fd()),
                    self.sockets.get(&r.b).and_then(|s| s.fd.as_ref()).map(|f| f.as_raw_fd()),
                ) else { continue };
                let ev_a = if r.ab.wants_in() { POLLIN } else { 0 } | if r.ba.wants_out() { POLLOUT } else { 0 };
                let ev_b = if r.ba.wants_in() { POLLIN } else { 0 } | if r.ab.wants_out() { POLLOUT } else { 0 };
                let ia = (ev_a != 0).then(|| { let idx = fds.len(); fds.push(PollFd { fd: fd_a, events: ev_a, revents: 0 }); idx });
                let ib = (ev_b != 0).then(|| { let idx = fds.len(); fds.push(PollFd { fd: fd_b, events: ev_b, revents: 0 }); idx });
                relay_entries.push((ri, ia, ib, fd_a, fd_b));
            }
            let mut psock_entries: Vec<(usize, Rc<RefCell<socket_nif::Sock>>)> = Vec::new();
            self.prim_sockets.retain(|w| {
                let Some(rc) = w.upgrade() else { return false };
                let mut s = rc.borrow_mut();
                let events = s.events(&self.pid_to_idx);
                let Some(fd) = &s.fd else { return false };
                if events != 0 {
                    psock_entries.push((fds.len(), rc.clone()));
                    fds.push(PollFd { fd: fd.as_raw_fd(), events, revents: 0 });
                }
                true
            });
            let ready = if fds.is_empty() { std::thread::sleep(wait); 0 } else {
                // Round up so that a sub-millisecond wait does not become a busy loop.
                let ms = wait.as_micros().div_ceil(1000).min(1000) as c_int;
                unsafe { poll(fds.as_mut_ptr(), fds.len(), ms) }
            };
            if ready > 0 {
                if stdin.is_some_and(|i| fds[i].revents != 0) {
                    for (pid, tty, reference) in std::mem::take(&mut self.ttys.selects) {
                        let msg = Term::tuple(vec![self.atom("select"), tty, reference, self.atom("ready_input")]);
                        let _ = self.send_msg(&Term::Pid(pid), msg);
                    }
                }
                for (i, rc) in psock_entries {
                    let failed = fds[i].revents & !(POLLIN | POLLOUT) != 0;
                    socket_nif::ready(self, &rc, failed || fds[i].revents & POLLIN != 0, failed || fds[i].revents & POLLOUT != 0);
                }
                for (ri, ia, ib, fd_a, fd_b) in relay_entries {
                    let rev_a = ia.map_or(0, |i| fds[i].revents);
                    let rev_b = ib.map_or(0, |i| fds[i].revents);
                    if rev_a == 0 && rev_b == 0 { continue; }
                    let r = &mut self.inet.relays[ri];
                    if rev_a & !(POLLIN) != 0 { r.ba.dst_blocked = false; }
                    if rev_b & !(POLLIN) != 0 { r.ab.dst_blocked = false; }
                    r.step(fd_a, fd_b);
                }
                if self.inet.relays.iter().any(|r| r.finished()) {
                    let mut ended = vec![];
                    let mut i = 0;
                    while i < self.inet.relays.len() {
                        if self.inet.relays[i].finished() { ended.push(self.inet.relays.swap_remove(i)); } else { i += 1; }
                    }
                    for r in ended { self.finish_relay(r); }
                }
                for (p, id) in fds.iter().zip(&ids) {
                    if p.revents == 0 { continue; }
                    // Errors and hangups surface through the next read or write.
                    let failed = p.revents & !(POLLIN | POLLOUT) != 0;
                    if self.sockets.get(id).is_some_and(|s| s.kind == Kind::Program) {
                        let errors = self.sockets[id].program.as_ref().and_then(|x| x.stderr.as_ref()).is_some_and(|f| f.as_raw_fd() == p.fd);
                        self.program_ready(*id, (p.events == POLLIN).then_some(errors), p.events == POLLOUT);
                        continue;
                    }
                    self.inet_ready(*id, failed || p.revents & POLLIN != 0, failed || p.revents & POLLOUT != 0);
                }
            }
            self.inet.flushing.retain_mut(|(fd, out)| flush(fd.as_raw_fd(), out).is_ok() && !out.is_empty());
            self.poll_programs();
            let now = Instant::now();
            if self.inet_deadline().is_some_and(|d| d <= now) { self.inet_timeouts(now); }
        }

        fn inet_timeouts(&mut self, now: Instant) {
            let due = |d: Option<Instant>| d.is_some_and(|d| d <= now);
            let (mut replies, mut senders, mut closing) = (vec![], vec![], vec![]);
            for (id, s) in &mut self.sockets {
                s.requests.retain(|r| { if due(r.deadline) { replies.push((*id, r.pid, r.seq)); } !due(r.deadline) });
                if s.connect.as_ref().is_some_and(|c| due(c.deadline)) {
                    let c = s.connect.take().unwrap();
                    replies.push((*id, c.pid, c.seq));
                    s.fd = None;
                }
                if s.senders.iter().any(|w| due(w.deadline)) {
                    senders.extend(s.senders.drain(..).map(|w| (*id, w)));
                    if s.opts.send_timeout_close { s.output.clear(); closing.push(*id); }
                }
            }
            let timeout = self.error("timeout");
            for (id, pid, seq) in replies { self.inet_async(id, pid, seq, timeout.clone()); }
            for (id, w) in senders { self.port_msg(w.pid, "inet_reply", id, vec![timeout.clone(), w.reference]); }
            for id in closing { self.driver_exit(id); }
        }
    }

    impl Sock {
        /// Ok(false) means queued above the high watermark: the caller must wait.
        fn send_stream(&mut self, body: &[u8]) -> Result<bool, &'static str> {
            if self.relaying { return Err("ebusy"); }
            if self.write_failed { return Err("closed"); }
            if !self.connected { return Err("enotconn"); }
            let n = body.len();
            match self.opts.packet {
                Packet::One => self.output.push_back(n as u8),
                Packet::Two => self.output.extend((n as u16).to_be_bytes()),
                Packet::Four => self.output.extend((n as u32).to_be_bytes()),
                _ => {}
            }
            self.output.extend(body);
            self.sent.add(n);
            if self.flush().is_err() {
                self.output.clear();
                self.write_failed = true;
                return Err("closed");
            }
            Ok(self.output.len() < self.opts.high)
        }

        fn send_datagram(&mut self, b: &[u8]) -> Result<(), &'static str> {
            let fd = self.raw()?;
            let (addr, rest) = address(self.family, b)?;
            let anc = be32(rest).ok_or("einval")? as usize;
            if anc != 0 { return Err("einval"); } // tos, tclass and ttl per datagram
            let body = &rest[4..];
            let (p, n) = if self.connected { (std::ptr::null(), 0) } else { (addr.as_ptr(), addr.len() as u32) };
            if unsafe { sendto(fd, body.as_ptr(), body.len(), MSG_NOSIGNAL, p, n) } < 0 { return Err(last()); }
            self.bound = true;
            self.sent.add(body.len());
            Ok(())
        }
    }
}

// Port of erts/emulator/beam/packet_parser.c. It serves erlang:decode_packet/3
// and the {packet, _} modes of the inet driver, which share it in ERTS too.
pub mod packet_parser {
    use crate::*;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum Packet { Raw, One, Two, Four, Asn1, SunRm, Cdr, Fcgi, Line, Tpkt, Http, Httph, SslTls, HttpBin, HttphBin }

    impl Packet {
        /// TCP_PB_* numbers from inet_int.hrl.
        pub fn from_code(n: u32) -> Option<Self> {
            use Packet::*;
            [Raw, One, Two, Four, Asn1, SunRm, Cdr, Fcgi, Line, Tpkt, Http, Httph, SslTls, HttpBin, HttphBin].get(n as usize).copied()
        }
        pub fn from_name(s: &str) -> Option<Self> {
            use Packet::*;
            Some(match s {
                "raw" => Raw, "asn1" => Asn1, "sunrm" => SunRm, "cdr" => Cdr, "fcgi" => Fcgi, "line" => Line,
                "tpkt" => Tpkt, "http" => Http, "httph" => Httph, "ssl_tls" => SslTls,
                "http_bin" => HttpBin, "httph_bin" => HttphBin, _ => return None,
            })
        }
        pub fn is_http(self) -> bool { matches!(self, Packet::Http | Packet::Httph | Packet::HttpBin | Packet::HttphBin) }
        /// The part of a packet that is delivered: length headers and FastCGI
        /// padding are not.
        pub fn body(self, b: &[u8]) -> &[u8] {
            match self {
                Packet::One => &b[1..],
                Packet::Two => &b[2..],
                Packet::Four => &b[4..],
                Packet::Fcgi => &b[..b.len() - b[6] as usize],
                _ => b,
            }
        }
    }

    pub enum Length { Whole(usize), More(Option<usize>), Invalid }

    /// Length of the first packet in `b`. `headers` is true after an HTTP start line.
    pub fn length(kind: Packet, b: &[u8], max: usize, trunc: usize, delim: u8, headers: bool) -> Length {
        use Packet::*;
        let be = |r: std::ops::Range<usize>| b[r].iter().fold(0usize, |n, x| n << 8 | *x as usize);
        let need = match kind { Raw => 1, One => 1, Two => 2, Four | SunRm | Tpkt => 4, Asn1 => 2, Cdr => 12, Fcgi => 8, SslTls => 5, _ => 0 };
        if b.len() < need { return Length::More(None); }
        let (head, body) = match kind {
            Raw => return Length::Whole(b.len()),
            One => (1, be(0..1)),
            Two => (2, be(0..2)),
            Four => (4, be(0..4)),
            SunRm => (4, be(0..4) & 0x7fff_ffff),
            Tpkt => match (b[0], be(2..4).checked_sub(4)) { (3, Some(n)) => (4, n), _ => return Length::Invalid },
            Fcgi => if b[0] == 1 { (8, be(4..6) + b[6] as usize) } else { return Length::Invalid },
            SslTls if b[0] & 0x80 != 0 && b[2] == 1 => match (be(0..2) & 0x7fff).checked_sub(3) {
                Some(n) => (5, n), None => return Length::Invalid, // SSLv2 client hello
            },
            SslTls => (5, be(3..5)),
            Cdr => {
                if &b[..4] != b"GIOP" { return Length::Invalid; }
                let raw: [u8; 4] = b[8..12].try_into().unwrap();
                let little = if b[4] == 1 && b[5] == 0 { b[6] != 0 } else { b[6] & 1 == 1 };
                (12, if little { u32::from_le_bytes(raw) } else { u32::from_be_bytes(raw) } as usize)
            }
            Asn1 => {
                let mut i = 1;
                if b[0] & 0x1f == 0x1f {
                    loop {
                        match b.get(i) { None => return Length::More(None), Some(x) => { i += 1; if x & 0x80 == 0 { break; } } }
                    }
                }
                let Some(&first) = b.get(i) else { return Length::More(None) };
                i += 1;
                if first & 0x80 == 0 { (i, first as usize) } else {
                    let n = (first & 0x7f) as usize;
                    if n > 4 { return Length::Invalid; }
                    if b.len() < i + n { return Length::More(None); }
                    (i + n, be(i..i + n))
                }
            }
            Line => {
                return match b.iter().position(|x| *x == delim) {
                    Some(p) if max != 0 && p + 1 > max => Length::Invalid,
                    Some(p) => Length::Whole(if trunc != 0 { trunc.min(p + 1) } else { p + 1 }),
                    None if max != 0 && b.len() >= max => Length::Invalid,
                    None if trunc != 0 && b.len() >= trunc => Length::Whole(trunc),
                    None => Length::More(None),
                };
            }
            Http | Httph | HttpBin | HttphBin => {
                let headers = headers || matches!(kind, Httph | HttphBin);
                let max = if max == 0 { trunc } else { max };
                if b == b"\n" || b == b"\r\n" { return Length::Whole(b.len()); }
                let mut from = 0;
                loop {
                    let Some(p) = b[from..].iter().position(|x| *x == b'\n') else {
                        return if max != 0 && b.len() >= max { Length::Invalid } else { Length::More(None) };
                    };
                    let end = from + p + 1;
                    let folds = headers && end > 2;
                    if folds && end == b.len() {
                        // The next byte decides whether the field continues.
                        return if max != 0 && end > max { Length::Invalid } else { Length::More(None) };
                    }
                    if folds && matches!(b[end], b' ' | b'\t') { from = end; continue; }
                    return if max != 0 && end > max { Length::Invalid } else { Length::Whole(end) };
                }
            }
        };
        if max != 0 && body > max { return Length::Invalid; }
        if b.len() < head + body { Length::More(Some(head + body)) } else { Length::Whole(head + body) }
    }

    const METHODS: &[&str] = &["OPTIONS", "GET", "HEAD", "POST", "PUT", "DELETE", "TRACE"];
    const HEADERS: &[&str] = &[
        "Cache-Control", "Connection", "Date", "Pragma", "Transfer-Encoding", "Upgrade", "Via", "Accept",
        "Accept-Charset", "Accept-Encoding", "Accept-Language", "Authorization", "From", "Host",
        "If-Modified-Since", "If-Match", "If-None-Match", "If-Range", "If-Unmodified-Since", "Max-Forwards",
        "Proxy-Authorization", "Range", "Referer", "User-Agent", "Age", "Location", "Proxy-Authenticate",
        "Public", "Retry-After", "Server", "Vary", "Warning", "Www-Authenticate", "Allow", "Content-Base",
        "Content-Encoding", "Content-Language", "Content-Length", "Content-Location", "Content-Md5",
        "Content-Range", "Content-Type", "Etag", "Expires", "Last-Modified", "Accept-Ranges", "Set-Cookie",
        "Set-Cookie2", "X-Forwarded-For", "Cookie", "Keep-Alive", "Proxy-Connection",
    ];

    fn is_tspecial(c: u8) -> bool { c <= 32 || c >= 127 || b"()<>@,;:\\\"/[]?={}".contains(&c) }
    fn is_space(c: &u8) -> bool { matches!(c, b' ' | b'\t') }
    fn trim_start(b: &[u8]) -> &[u8] { &b[b.iter().take_while(|c| is_space(c)).count()..] }
    fn number(b: &[u8]) -> Option<(i128, &[u8])> {
        let n = b.iter().take_while(|c| c.is_ascii_digit()).count();
        if n == 0 || n > 9 { return None; }
        Some((std::str::from_utf8(&b[..n]).ok()?.parse().ok()?, &b[n..]))
    }

    fn atom(vm: &mut Vm, s: &str) -> Term { Term::Atom(vm.intern(s)) }
    pub fn data(b: &[u8], binary: bool) -> Term {
        if binary { Term::Bin(BinVal::from_bytes(b.to_vec())) } else { Term::text(b, Term::Nil) }
    }

    fn uri(vm: &mut Vm, b: &[u8], bin: bool) -> Term {
        if b == b"*" { return atom(vm, "*"); }
        if b.first() == Some(&b'/') { return Term::tuple(vec![atom(vm, "abs_path"), data(b, bin)]); }
        for (scheme, prefix) in [("http", &b"http://"[..]), ("https", b"https://")] {
            if b.len() < prefix.len() || !b[..prefix.len()].eq_ignore_ascii_case(prefix) { continue; }
            let rest = &b[prefix.len()..];
            let slash = rest.iter().position(|c| *c == b'/').unwrap_or(rest.len());
            let (authority, path) = rest.split_at(slash);
            let path = if path.is_empty() { &b"/"[..] } else { path };
            let from = if authority.first() == Some(&b'[') { authority.iter().position(|c| *c == b']').unwrap_or(0) } else { 0 };
            let colon = authority[from..].iter().position(|c| *c == b':').map(|p| p + from);
            let port = colon.and_then(|p| number(&authority[p + 1..])).filter(|(_, r)| r.is_empty()).map(|(n, _)| Term::int(n));
            let host = &authority[..colon.unwrap_or(authority.len())];
            let port = port.unwrap_or_else(|| atom(vm, "undefined"));
            return Term::tuple(vec![atom(vm, "absoluteURI"), atom(vm, scheme), data(host, bin), port, data(path, bin)]);
        }
        match b.iter().position(|c| *c == b':') {
            Some(p) => Term::tuple(vec![atom(vm, "scheme"), data(&b[..p], bin), data(&b[p + 1..], bin)]),
            None => data(b, bin),
        }
    }

    fn start_line(vm: &mut Vm, b: &[u8], bin: bool) -> Option<Term> {
        if let Some(rest) = b.strip_prefix(b"HTTP/") {
            let (major, rest) = number(rest)?;
            let (minor, rest) = number(rest.strip_prefix(b".")?)?;
            if !rest.first().is_some_and(is_space) { return None; }
            let (status, rest) = number(trim_start(rest))?;
            if !rest.is_empty() && !is_space(&rest[0]) { return None; }
            let version = Term::tuple(vec![Term::int(major), Term::int(minor)]);
            return Some(Term::tuple(vec![atom(vm, "http_response"), version, Term::int(status), data(trim_start(rest), bin)]));
        }
        let n = b.iter().take_while(|c| !is_tspecial(**c)).count();
        let (method, rest) = b.split_at(n);
        if method.is_empty() || !rest.first().is_some_and(is_space) { return None; }
        let rest = trim_start(rest);
        let (target, rest) = rest.split_at(rest.iter().take_while(|c| !is_space(c)).count());
        if target.is_empty() { return None; }
        let rest = trim_start(rest);
        let version = if rest.is_empty() { (0, 9) } else {
            let (major, rest) = number(rest.strip_prefix(b"HTTP/")?)?;
            let (minor, _) = number(rest.strip_prefix(b".")?)?;
            (major, minor)
        };
        let method = match METHODS.iter().find(|m| m.as_bytes() == method) { Some(m) => atom(vm, m), None => data(method, bin) };
        let target = uri(vm, target, bin);
        Some(Term::tuple(vec![atom(vm, "http_request"), method, target, Term::tuple(vec![Term::int(version.0), Term::int(version.1)])]))
    }

    fn header(vm: &mut Vm, b: &[u8], bin: bool) -> Option<Term> {
        let n = b.iter().take_while(|c| !is_tspecial(**c)).count();
        let (name, value) = b.split_at(n);
        let value = trim_start(value.strip_prefix(b":")?);
        let (bit, field) = match HEADERS.iter().position(|h| h.as_bytes().eq_ignore_ascii_case(name)) {
            Some(i) => (i as i128 + 1, atom(vm, HEADERS[i])),
            None if name.len() > 50 => (0, data(name, bin)),
            None => {
                let mut upper = true;
                let camel: Vec<u8> = name.iter().map(|c| {
                    let out = if upper { c.to_ascii_uppercase() } else { c.to_ascii_lowercase() };
                    upper = *c == b'-';
                    out
                }).collect();
                (0, data(&camel, bin))
            }
        };
        Some(Term::tuple(vec![atom(vm, "http_header"), Term::int(bit), field, data(name, bin), data(value, bin)]))
    }

    /// Terms for the packet types that ERTS parses. None means a plain data packet.
    pub fn parse(vm: &mut Vm, kind: Packet, b: &[u8], headers: &mut bool) -> Option<Term> {
        if kind == Packet::SslTls {
            let (tag, major, minor, body) = if b[0] & 0x80 != 0 && b[2] == 1 { (22, b[3], b[4], None) } else { (b[0], b[1], b[2], Some(&b[5..])) };
            let body = body.map(<[u8]>::to_vec).unwrap_or_else(|| {
                // Present an SSLv2 hello as a handshake record of type client_hello_v2.
                let n = b.len() - 3;
                let mut v = vec![1, (n >> 16) as u8, (n >> 8) as u8, n as u8];
                v.extend(&b[3..]);
                v
            });
            let version = Term::tuple(vec![Term::Int(major.into()), Term::Int(minor.into())]);
            return Some(Term::tuple(vec![atom(vm, "ssl_tls"), Term::Nil, Term::Int(tag.into()), version, data(&body, true)]));
        }
        if !kind.is_http() { return None; }
        let bin = matches!(kind, Packet::HttpBin | Packet::HttphBin);
        if matches!(kind, Packet::Httph | Packet::HttphBin) { *headers = true; }
        let line = b.strip_suffix(b"\r\n").or_else(|| b.strip_suffix(b"\n")).unwrap_or(b);
        let term = if !*headers {
            let t = start_line(vm, line, bin);
            if t.is_some() { *headers = true; }
            t
        } else if line.is_empty() {
            *headers = false;
            Some(atom(vm, "http_eoh"))
        } else {
            header(vm, line, bin)
        };
        Some(term.unwrap_or_else(|| Term::tuple(vec![atom(vm, "http_error"), data(b, bin)])))
    }

    pub fn decode_packet(vm: &mut Vm, kind: &Term, bin: &Term, opts: &Term) -> Result<Term, Exc> {
        let kind = match kind {
            Term::Atom(a) => Packet::from_name(vm.atoms.get(*a)),
            Term::Int(0) => Some(Packet::Raw),
            Term::Int(1) => Some(Packet::One),
            Term::Int(2) => Some(Packet::Two),
            Term::Int(4) => Some(Packet::Four),
            _ => None,
        };
        let (Some(kind), Term::Bin(b), Some(opts)) = (kind, bin, opts.to_vec()) else { return Err(vm.make_error("badarg")) };
        if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
        let (mut max, mut trunc, mut delim) = (0, 0, b'\n');
        for o in opts {
            let Term::Tuple(v) = &o else { return Err(vm.make_error("badarg")) };
            match &v[..] {
                [Term::Atom(k), Term::Int(n)] if *n >= 0 && *n <= u32::MAX as i64 => match vm.atoms.get(*k) {
                    "packet_size" => max = *n as usize,
                    "line_length" => trunc = *n as usize,
                    "line_delimiter" if *n < 256 => delim = *n as u8,
                    _ => return Err(vm.make_error("badarg")),
                },
                _ => return Err(vm.make_error("badarg")),
            }
        }
        let bytes = b.aligned();
        match length(kind, &bytes, max, trunc, delim, false) {
            Length::Whole(n) => {
                let mut headers = false;
                let term = parse(vm, kind, &bytes[..n], &mut headers).unwrap_or_else(|| data(kind.body(&bytes[..n]), true));
                Ok(Term::tuple(vec![atom(vm, "ok"), term, Term::Bin(b.part(n * 8, b.bit_len() - n * 8))]))
            }
            Length::More(n) => {
                let n = n.map(|n| Term::int(n as i128)).unwrap_or_else(|| atom(vm, "undefined"));
                Ok(Term::tuple(vec![atom(vm, "more"), n]))
            }
            Length::Invalid => Ok(Term::tuple(vec![atom(vm, "error"), atom(vm, "invalid")])),
        }
    }
}

// External programs as ports ({spawn, _} and {spawn_executable, _}), the job
// of erl_child_setup and the forker driver in ERTS, and the inet_gethost
// resolver that inet_gethost_native talks to.
pub mod port_program {
    use crate::*;
    use std::ffi::{c_char, c_int, OsString};
    use std::os::fd::{AsFd, OwnedFd};
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
    use std::sync::{mpsc, Arc, Mutex};

    /// Programs of os_mon written in C. This executable takes their place.
    const HELPERS: [&str; 2] = ["/memsup", "/cpu_sup"];

    /// Serve the requests that os_mon sends to a helper program.
    pub fn run_helper(name: &str) {
        use std::io::{Read, Write};
        let (mut input, mut out) = (std::io::stdin().lock(), std::io::stdout().lock());
        let read = |f: &str| fs::read_to_string(f).unwrap_or_default();
        let mut request = [0];
        while input.read_exact(&mut request).is_ok() {
            let mut reply: Vec<u8> = vec![];
            if name == "memsup" {
                // Requests have a length byte. Sizes go in hexadecimal.
                if request != [1] || input.read_exact(&mut request).is_err() || request == [3] { return; }
                let info = read("/proc/meminfo");
                let item = |k: &str| info.lines().find_map(|l| l.strip_prefix(k)?.strip_prefix(':')?.split_whitespace().next()?.parse::<u64>().ok());
                let mut send = |bytes: &[u8]| { reply.push(bytes.len() as u8); reply.extend(bytes); };
                let size = |kb: u64| format!("{:x}", kb * 1024).into_bytes();
                let total = item("MemTotal").unwrap_or(0);
                match request[0] {
                    1 => { send(&size(total - item("MemAvailable").or(item("MemFree")).unwrap_or(0))); send(&size(total)); }
                    2 => {
                        let items = [(2, "MemTotal"), (3, "MemFree"), (6, "Buffers"), (7, "Cached"), (11, "SReclaimable"), (12, "MemAvailable"), (9, "SwapTotal"), (10, "SwapFree"), (1, "MemTotal")];
                        for (tag, key) in items { if let Some(kb) = item(key) { send(&[tag]); send(&size(kb)); } }
                        send(&[0]);
                    }
                    _ => {}
                }
            } else {
                let load = read("/proc/loadavg");
                let field = |i: usize| load.split_whitespace().nth(i).unwrap_or("0");
                let average = |i: usize| (field(i).parse::<f64>().unwrap_or(0.0) * 256.0) as u32;
                let numbers = match request[0] {
                    b'p' => vec![4711],
                    b'1' => vec![average(0)], b'5' => vec![average(1)], b'f' => vec![average(2)],
                    b'n' => vec![field(3).split('/').nth(1).and_then(|n| n.parse().ok()).unwrap_or(0)],
                    b'u' => {
                        let stat = read("/proc/stat");
                        let cpus: Vec<Vec<u32>> = stat.lines().skip(1).map_while(|l| l.strip_prefix("cpu"))
                            .map(|l| l.split_whitespace().map(|n| n.parse::<u64>().unwrap_or(0) as u32).collect()).collect();
                        // The number of CPUs and of values, then pairs of a tag and a value.
                        let mut v = vec![cpus.len() as u32, 9];
                        for cpu in cpus { for (tag, i) in [0, 1, 2, 3, 5, 4, 6, 7, 8].into_iter().enumerate() { v.extend([tag as u32, cpu.get(i).copied().unwrap_or(0)]); } }
                        v
                    }
                    _ => return,
                };
                reply.extend(numbers.into_iter().flat_map(u32::to_be_bytes));
            }
            if out.write_all(&reply).and_then(|_| out.flush()).is_err() { return; }
        }
    }

    pub enum Framing { Stream, Packet(usize), Line(usize) }

    pub struct Program {
        pub stdin: Option<OwnedFd>,
        pub stdout: Option<OwnedFd>,
        pub child: Option<Child>,
        pub framing: Framing,
        pub binary: bool,
        pub exit_status: bool,
        pub eof: bool,
        pub resolver: bool,
        /// Descriptors of the VM, that open_port({fd,In,Out}, ...) gave.
        pub descriptor: bool,
        /// Processes that wait for room in the queue.
        pub waiting: Vec<u64>,
        /// Of a plan with the option stderr: its error output, apart.
        pub stderr: Option<OwnedFd>,
        /// How many more messages the owner wants, if it said so.
        pub credit: Option<u32>,
        /// The input ends when the queue is empty.
        pub ending: bool,
        pub source: Source,
    }

    /// What erlang:port_control/3 may be asked of it.
    #[derive(PartialEq)]
    pub enum Source { Other, Plan, Events }

    extern "C" { fn waitpid(pid: c_int, status: *mut c_int, flags: c_int) -> c_int; fn syscall(number: i64, ...) -> i64; }

    /// A program that this process has to wait for.
    pub struct Child {
        pub pid: c_int,
        /// Has something to read when the program ends (Linux 5.3).
        pub end: Option<OwnedFd>,
    }
    impl Child {
        fn new(pid: c_int) -> Self {
            // SAFETY: pidfd_open only reads its arguments, and the descriptor is a new one.
            let end = unsafe { let fd = syscall(434, pid, 0); (fd >= 0).then(|| std::os::fd::FromRawFd::from_raw_fd(fd as c_int)) };
            Self { pid, end }
        }
        /// The exit status, once it ended. A signal is 128 and its number.
        pub fn ended(&mut self) -> Option<c_int> {
            let mut status = 0;
            match unsafe { waitpid(self.pid, &mut status, 1) } {
                0 => None,
                n if n < 0 => Some(255),
                _ if status & 127 != 0 => Some(128 + (status & 127)),
                _ => Some(status >> 8 & 255),
            }
        }
    }

    pub struct Spawn { command: Option<Command>, program: Program, read: bool, write: bool }

    /// The port of {fd,In,Out} and its name.
    pub fn descriptors(vm: &Vm, fds: &[Term], opts: &[Term]) -> Result<(String, Program), &'static str> {
        let [Term::Int(input), Term::Int(output)] = fds[..] else { return Err("badarg") };
        let Spawn { mut program, read, write, .. } = prepare(vm, How::Line, &Term::string("fd"), opts)?;
        program.descriptor = true;
        let number = |n| c_int::try_from(n).map_err(|_| "einval");
        program.stdout = if read { Some(descriptor(number(input)?, false)?) } else { None };
        program.stdin = if write { Some(descriptor(number(output)?, true)?) } else { None };
        Ok((format!("{input}/{output}"), program))
    }

    /// A copy of a descriptor that never blocks. Other programs may have the same open file, so that
    /// a pipe or a terminal is opened again instead of changing the mode of theirs.
    fn descriptor(n: c_int, write: bool) -> Result<OwnedFd, &'static str> {
        use std::os::unix::fs::OpenOptionsExt;
        let path = format!("/proc/self/fd/{n}");
        let file = fs::metadata(&path).map_err(|_| "badarg")?.is_file();
        if !file {
            if let Ok(f) = fs::OpenOptions::new().read(!write).write(write).custom_flags(0o4400).open(&path) { return Ok(f.into()); }
        }
        // Safety: the descriptor is open, as its metadata says.
        let copy = unsafe { std::os::fd::BorrowedFd::borrow_raw(n) }.try_clone_to_owned().map_err(|_| "emfile")?;
        Ok(if file { copy } else { nonblocking(copy) })
    }

    /// A new terminal and the side of the program. File is the ptmx, that of a container has its own numbers.
    fn pty(file: &OsString) -> Result<(OwnedFd, OwnedFd), &'static str> {
        use std::os::fd::{AsRawFd, FromRawFd};
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOCTTY and O_NONBLOCK
        let master: OwnedFd = fs::OpenOptions::new().read(true).write(true).custom_flags(0o4400).open(file).map_err(|_| "enoent")?.into();
        // TIOCSPTLCK and TIOCGPTPEER
        let slave = unsafe { ioctl(master.as_raw_fd(), 0x40045431, &0i32 as *const i32); ioctl(master.as_raw_fd(), 0x5441, 0o2000402) };
        if slave < 0 { return Err("enotty"); }
        Ok((master, unsafe { OwnedFd::from_raw_fd(slave) }))
    }

    /// The rows and columns of a terminal.
    pub fn window(fd: c_int, rows: u16, columns: u16) -> c_int { unsafe { ioctl(fd, 0x5414, [rows, columns, 0, 0].as_ptr()) } }

    /// erlang:open_port({events, inotify}, _): its data is what the kernel says about the files that watch/3 gave to it.
    pub fn events(vm: &Vm, opts: &[Term]) -> Result<Program, &'static str> {
        use std::os::fd::FromRawFd;
        let mut p = prepare(vm, How::Line, &Term::string("events"), opts)?.program;
        let fd = unsafe { inotify_init1(0o2004000) };
        if fd < 0 { return Err("emfile"); }
        (p.stdout, p.source) = (Some(unsafe { OwnedFd::from_raw_fd(fd) }), Source::Events);
        Ok(p)
    }
    /// The number of the watch, or a negative one.
    pub fn watch(fd: c_int, mask: u32, path: &[u8]) -> c_int { std::ffi::CString::new(path).map_or(-1, |p| unsafe { inotify_add_watch(fd, p.as_ptr(), mask) }) }
    pub fn unwatch(fd: c_int, number: c_int) -> c_int { unsafe { inotify_rm_watch(fd, number) } }
    extern "C" {
        fn ioctl(fd: c_int, request: u64, ...) -> c_int;
        fn inotify_init1(flags: c_int) -> c_int;
        fn inotify_add_watch(fd: c_int, path: *const c_char, mask: u32) -> c_int;
        fn inotify_rm_watch(fd: c_int, number: c_int) -> c_int;
    }

    fn nonblocking(fd: OwnedFd) -> OwnedFd {
        use std::os::fd::AsRawFd;
        extern "C" { fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int; }
        unsafe { let flags = fcntl(fd.as_raw_fd(), 3, 0); fcntl(fd.as_raw_fd(), 4, flags | 0o4000); }
        fd
    }

    fn text(t: &Term) -> Option<OsString> {
        let bytes = match t {
            Term::Bin(b) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
            _ => kylix_bif::term_to_utf8_string(t).ok()?.into_bytes(),
        };
        (!bytes.contains(&0)).then(|| OsString::from_vec(bytes))
    }

    /// A line for the shell, a file, or a plan (the name is the descriptor that has it).
    #[derive(PartialEq)]
    pub enum How { Line, File, Plan }

    /// Parse open_port/2 arguments. Err carries the error reason.
    pub fn prepare(vm: &Vm, how: How, name: &Term, opts: &[Term]) -> Result<Spawn, &'static str> {
        let (executable, plan) = (how == How::File, how == How::Plan);
        let name = text(name).ok_or("badarg")?;
        let resolver = executable && PathBuf::from(&name).file_name().is_some_and(|f| f == "inet_gethost");
        let helper = HELPERS.into_iter().find(|h| !executable && name.to_string_lossy().trim_matches('"').ends_with(h) && name.to_string_lossy().contains("/os_mon"));
        let mut cmd = if plan {
            let mut c = Command::new("/proc/self/exe");
            c.arg0(PLAN).arg(&name);
            c
        } else if executable {
            // Without a directory, it would be searched in the PATH.
            let mut c = Command::new(PathBuf::from(".").join(&name));
            c.arg0(&name);
            c
        } else if let Some(helper) = helper {
            let mut c = Command::new(std::env::current_exe().map_err(|_| "enoent")?);
            c.arg0(&helper[1..]);
            c
        } else {
            let mut line = OsString::from("exec ");
            line.push(&name);
            let mut c = Command::new("/bin/sh");
            c.arg0("sh").arg("-c").arg(line);
            c
        };
        cmd.env_clear();
        if !plan { cmd.envs(&vm.env); }
        let mut p = Program { stdin: None, stdout: None, child: None, framing: Framing::Stream, binary: false, exit_status: false, eof: false, resolver, descriptor: false, waiting: vec![], stderr: None, credit: None, ending: false, source: if plan { Source::Plan } else { Source::Other } };
        let (mut apart, mut terminal) = (false, None);
        let (mut read, mut write, mut merge) = (true, true, false);
        for o in opts {
            match o {
                Term::Atom(a) => match vm.atoms.get(*a) {
                    "binary" => p.binary = true,
                    "stream" => p.framing = Framing::Stream,
                    "exit_status" => p.exit_status = true,
                    "eof" => p.eof = true,
                    "in" => write = false,
                    "out" => read = false,
                    "stderr_to_stdout" => merge = true,
                    "use_stdio" | "hide" | "overlapped_io" => {}
                    "stderr" if plan => apart = true,
                    _ => return Err("badarg"),
                },
                Term::Tuple(v) if v.len() == 2 => {
                    let Term::Atom(k) = v[0] else { return Err("badarg") };
                    match (vm.atoms.get(k), &v[1]) {
                        ("packet", Term::Int(n @ (1 | 2 | 4))) => p.framing = Framing::Packet(*n as usize),
                        ("line", Term::Int(n)) if *n > 0 => p.framing = Framing::Line(*n as usize),
                        ("active", Term::Int(n)) if plan => p.credit = Some(u32::try_from(*n).map_err(|_| "badarg")?),
                        ("pty", f) if plan => terminal = Some(text(f).ok_or("badarg")?),
                        ("cd", d) if !plan => { cmd.current_dir(text(d).ok_or("badarg")?); }
                        ("args", l) if executable => for a in l.to_vec().ok_or("badarg")? { cmd.arg(text(&a).ok_or("badarg")?); },
                        ("arg0", a) if executable => { cmd.arg0(text(a).ok_or("badarg")?); }
                        ("env", l) if !plan => for e in l.to_vec().ok_or("badarg")? {
                            let Term::Tuple(e) = &e else { return Err("badarg") };
                            if e.len() != 2 { return Err("badarg"); }
                            let key = text(&e[0]).ok_or("badarg")?;
                            if matches!(e[1], Term::Atom(a) if vm.atoms.get(a) == "false") { cmd.env_remove(key); } else { cmd.env(key, text(&e[1]).ok_or("badarg")?); }
                        },
                        ("parallelism" | "busy_limits_port" | "busy_limits_msgq", _) => {}
                        _ => return Err("badarg"),
                    }
                }
                _ => return Err("badarg"),
            }
        }
        // in and out together mean both directions.
        if !read && !write { read = true; write = true; }
        if resolver { return Ok(Spawn { command: None, program: p, read, write }); }
        if executable {
            use std::os::unix::fs::PermissionsExt;
            let meta = fs::metadata(&name).map_err(|e| if e.kind() == std::io::ErrorKind::PermissionDenied { "eacces" } else { "enoent" })?;
            if !meta.is_file() || meta.permissions().mode() & 0o111 == 0 { return Err("eacces"); }
        }
        if let Some(file) = terminal {
            let (master, slave) = pty(&file)?;
            let copy = |f: &OwnedFd| f.try_clone().map_err(|_| "emfile");
            cmd.stdin(copy(&slave)?).stdout(copy(&slave)?).stderr(slave);
            (p.stdin, p.stdout) = (Some(copy(&master)?), Some(master));
            return Ok(Spawn { command: Some(cmd), program: p, read, write });
        }
        cmd.stdin(if write { Stdio::piped() } else { Stdio::inherit() });
        cmd.stdout(if read { Stdio::piped() } else { Stdio::inherit() });
        if merge && read {
            let (from, to) = std::io::pipe().map_err(|_| "emfile")?;
            cmd.stdout(to.try_clone().map_err(|_| "emfile")?).stderr(to);
            p.stdout = Some(from.into());
        } else if apart {
            let (from, to) = std::io::pipe().map_err(|_| "emfile")?;
            cmd.stderr(to);
            p.stderr = Some(nonblocking(from.into()));
        } else if merge {
            cmd.stderr(std::io::stdout().as_fd().try_clone_to_owned().map_err(|_| "emfile")?);
        }
        Ok(Spawn { command: Some(cmd), program: p, read, write })
    }

    /// Start a program from another thread: a child uses its stack, and that of the VM may be in the
    /// memory pools. There must not be a fork (as with `pre_exec`): both processes would have the same
    /// pages, and the child could not bring those that it needs.
    pub fn launch(cmd: &mut Command) -> std::io::Result<std::process::Child> { std::thread::scope(|s| s.spawn(|| cmd.spawn()).join().unwrap()) }

    impl Spawn {
        pub fn start(mut self) -> Result<Program, &'static str> {
            if let Some(mut cmd) = self.command {
                let mut child = launch(&mut cmd).map_err(|e| match e.raw_os_error() { Some(13) => "eacces", Some(11) => "eagain", Some(24) => "emfile", _ => "enoent" })?;
                self.program.stdin = child.stdin.take().map(|f| nonblocking(f.into())).or(self.program.stdin);
                self.program.stdout = child.stdout.take().map(OwnedFd::from).or(self.program.stdout).map(nonblocking);
                self.program.child = Some(Child::new(child.id() as c_int));
            }
            Ok(self.program)
        }
    }

    // ---- plans ----------------------------------------------------------------
    //
    // open_port({plan, Steps}, Options) starts this executable again, that does the steps before it has any
    // thread or pool. A step is one call to the kernel, so what a program gets to see (its namespaces, its
    // root, its limits) is decided in Erlang, and not here.
    //
    //   {syscall, Number, [Argument]}   if it fails, the plan ends and open_port/2 fails
    //   {'try', Number, [Argument]}     if it fails, the plan goes on
    //   fork                            the rest is done by a new process, whose parent is the VM
    //
    // An argument is an integer, a binary (its address; a zero follows it), {result, N} (what step N gave) or
    // {struct, [Part]}: the address of the parts one after the other, where {at, Binary} is an address.

    pub const PLAN: &str = "kylix-plan";

    /// The plan as bytes. A length goes before each list and binary.
    fn encode(vm: &Vm, steps: &Term) -> Option<Vec<u8>> {
        fn list(t: &Term, out: &mut Vec<u8>, each: impl Fn(&Term, &mut Vec<u8>) -> Option<()>) -> Option<()> {
            let l = t.to_vec()?;
            out.extend((l.len() as u64).to_ne_bytes());
            l.iter().try_for_each(|t| each(t, out))
        }
        let bytes = |t: &Term, out: &mut Vec<u8>| {
            let Term::Bin(b) = t else { return None };
            if b.bit_len() % 8 != 0 { return None; }
            out.extend((b.bit_len() as u64 / 8).to_ne_bytes());
            out.extend(b.to_bytes_aligned());
            Some(())
        };
        let number = |t: &Term| match t { Term::Int(n) => i64::try_from(*n).or_else(|_| u64::try_from(*n).map(|n| n as i64)).ok(), _ => None };
        let tag = |t: &Term| match t { Term::Tuple(v) => match &v[..] { [Term::Atom(a), rest @ ..] => Some((vm.atoms.get(*a).to_string(), rest.to_vec())), _ => None }, _ => None };
        let argument = |t: &Term, out: &mut Vec<u8>| {
            if let Some(n) = number(t) { out.push(b'i'); out.extend(n.to_ne_bytes()); return Some(()); }
            let Some((name, v)) = tag(t) else { out.push(b'b'); return bytes(t, out) };
            match (&name[..], &v[..]) {
                ("result", [n]) => { out.push(b'r'); out.extend(number(n)?.to_ne_bytes()); Some(()) }
                ("struct", [parts]) => {
                    out.push(b's');
                    list(parts, out, |p, out| match tag(p) {
                        None => { out.push(b'b'); bytes(p, out) }
                        Some((at, v)) if at == "at" && v.len() == 1 => { out.push(b'a'); bytes(&v[0], out) }
                        _ => None,
                    })
                }
                _ => None,
            }
        };
        let mut out = vec![];
        list(steps, &mut out, |t, out| {
            if matches!(t, Term::Atom(a) if vm.atoms.get(*a) == "fork") { out.push(b'f'); return Some(()); }
            let (kind, v) = tag(t)?;
            let [n, arguments] = &v[..] else { return None };
            out.push(match &kind[..] { "syscall" => b'c', "try" => b't', _ => return None });
            out.extend(number(n)?.to_ne_bytes());
            if arguments.to_vec()?.len() > 6 { return None; }
            list(arguments, out, argument)
        })?;
        Some(out)
    }

    /// The plan in a file without a name, for the new process.
    fn plan_file(vm: &Vm, steps: &Term) -> Result<fs::File, c_int> {
        use std::io::Write;
        use std::os::fd::FromRawFd;
        extern "C" { fn memfd_create(name: *const c_char, flags: u32) -> c_int; }
        let bytes = encode(vm, steps).ok_or(0)?;
        let fd = unsafe { memfd_create(c"plan".as_ptr(), 0) };
        if fd < 0 { return Err(24); }
        let mut file = unsafe { fs::File::from_raw_fd(fd) };
        file.write_all(&bytes).map_err(|_| 12)?;
        Ok(file)
    }

    /// The plan takes the place of this VM: the same process, with its terminal. It only returns if it cannot.
    pub fn replace(vm: &Vm, steps: &Term) -> (u32, c_int) {
        use std::os::fd::AsRawFd;
        use std::os::unix::process::CommandExt;
        match plan_file(vm, steps) {
            Ok(file) => (0, Command::new("/proc/self/exe").arg0(PLAN).arg(file.as_raw_fd().to_string()).exec().raw_os_error().unwrap_or(5)),
            Err(e) => (0, e),
        }
    }

    /// The program of a plan. The error is the step that failed and its number, or 0 for a wrong argument.
    pub fn plan(vm: &Vm, steps: &Term, opts: &[Term]) -> Result<Program, (u32, c_int)> {
        use std::io::Read;
        use std::os::fd::{AsRawFd, FromRawFd};
        extern "C" { fn dup(fd: c_int) -> c_int; }
        let bad = (0, 0);
        let own = |fd| if fd < 0 { Err((0, 24)) } else { Ok(unsafe { OwnedFd::from_raw_fd(fd) }) };
        // The two descriptors that the new process gets: no other program starts before they are closed.
        let file = plan_file(vm, steps).map_err(|e| (0, e))?;
        let (mut from, to) = std::io::pipe().map_err(|_| (0, 24))?;
        let told = own(unsafe { dup(to.as_raw_fd()) })?;
        drop(to);
        let name = Term::string(&format!("{},{}", file.as_raw_fd(), told.as_raw_fd()));
        let mut p = prepare(vm, How::Plan, &name, opts).and_then(|p| p.start()).map_err(|e| if e == "badarg" { bad } else { (0, 11) })?;
        drop((file, told));
        // It says something only if there was a fork or a failure. The end comes with the exec, or at the end.
        let mut said = vec![];
        let _ = from.read_to_end(&mut said);
        let mut said: Vec<[c_int; 2]> = said.chunks_exact(8).map(|m| [&m[..4], &m[4..]].map(|b| c_int::from_ne_bytes(b.try_into().unwrap()))).collect();
        // The new process may fail before the first one says that it exists.
        said.sort();
        for [step, value] in said {
            unsafe { waitpid(p.child.as_ref().unwrap().pid, &mut 0, 0) };
            if step > 0 { return Err((step as u32, value)); }
            p.child = Some(Child::new(value));
        }
        Ok(p)
    }

    /// Do the steps of the plan. The process has only this thread, as some of the calls ask for.
    pub fn run_plan() -> ! {
        use std::io::{Read, Seek};
        use std::os::fd::FromRawFd;
        extern "C" { fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int; fn _exit(code: c_int) -> !; }
        let fds: Vec<c_int> = std::env::args().nth(1).unwrap_or_default().split(',').filter_map(|n| n.parse().ok()).collect();
        // Without the second one, it took the place of the VM: there is nobody to tell.
        let (plan, told) = match fds[..] { [plan, told] => (plan, told), [plan] => (plan, -1), _ => { eprintln!("{PLAN}: only for the VM"); std::process::exit(1) } };
        let mut data = vec![];
        // Out of the way of the numbers that the plan gives to its own files.
        let high = unsafe { fcntl(told, 1030, 512) }; // F_DUPFD_CLOEXEC
        let told = if told < 0 { told } else if high >= 0 { unsafe { drop(OwnedFd::from_raw_fd(told)); } high } else { unsafe { fcntl(told, 2, 1); } told };
        let mut file = unsafe { fs::File::from_raw_fd(plan) };
        let _ = file.rewind().and_then(|_| file.read_to_end(&mut data));
        drop(file);

        struct Reader<'a>(&'a [u8]);
        impl Reader<'_> {
            fn take(&mut self, n: usize) -> &[u8] { let (a, b) = self.0.split_at(n); self.0 = b; a }
            fn int(&mut self) -> i64 { i64::from_ne_bytes(self.take(8).try_into().unwrap()) }
            fn tag(&mut self) -> u8 { self.take(1)[0] }
            /// The address of a copy that stays, with a zero after it.
            fn bytes(&mut self) -> i64 { let n = self.int() as usize; let b = [self.take(n), &[0]].concat(); b.leak().as_ptr() as i64 }
        }
        let mut r = Reader(&data);
        let mut results: Vec<i64> = vec![];
        let tell = |step: usize, value: c_int| {
            if told < 0 { eprintln!("{PLAN}: step {step}: {}", std::io::Error::from_raw_os_error(value)); return; }
            let m = [(step as c_int).to_ne_bytes(), value.to_ne_bytes()].concat();
            unsafe { syscall(WRITE, told, m.as_ptr(), m.len()); }
        };
        for step in 1..=r.int() as usize {
            let kind = r.tag();
            let (number, count) = if kind == b'f' { (0, 0) } else { (r.int(), r.int()) };
            let mut a = [0i64; 6];
            for a in &mut a[..count as usize] {
                *a = match r.tag() {
                    b'i' => r.int(),
                    b'b' => r.bytes(),
                    b'r' => { let n = r.int(); *usize::try_from(n - 1).ok().and_then(|n| results.get(n)).unwrap_or(&-1) }
                    _ => {
                        let mut all = vec![];
                        for _ in 0..r.int() {
                            if r.tag() == b'a' { all.extend(r.bytes().to_ne_bytes()); } else { let n = r.int() as usize; all.extend(r.take(n)); }
                        }
                        // Aligned, as the kernel wants for what has numbers in it.
                        let mut words = vec![0u64; all.len() / 8 + 1];
                        for (w, b) in words.iter_mut().zip(all.chunks(8)) { let mut x = [0; 8]; x[..b.len()].copy_from_slice(b); *w = u64::from_ne_bytes(x); }
                        words.leak().as_ptr() as i64
                    }
                };
            }
            // SAFETY: the addresses are of memory that is never freed. What the call does is for the plan to know.
            let result = unsafe {
                if kind == b'f' {
                    match syscall(CLONE, 0x8000 | 17, 0, 0, 0, 0) { // CLONE_PARENT | SIGCHLD
                        n if n > 0 => { tell(0, n as c_int); _exit(0) }
                        n => n,
                    }
                } else { syscall(number, a[0], a[1], a[2], a[3], a[4], a[5]) }
            };
            if result == -1 && kind != b't' {
                tell(step, std::io::Error::last_os_error().raw_os_error().unwrap_or(5));
                unsafe { _exit(127) }
            }
            results.push(result);
        }
        unsafe { _exit(0) }
    }
    #[cfg(target_arch = "x86_64")]
    const WRITE: i64 = 1;
    #[cfg(target_arch = "x86_64")]
    const CLONE: i64 = 56;
    #[cfg(not(target_arch = "x86_64"))]
    const WRITE: i64 = 64;
    #[cfg(not(target_arch = "x86_64"))]
    const CLONE: i64 = 220;

    impl Program {
        /// Nothing more to read.
        pub fn quiet(&self) -> bool { self.stdout.is_none() && self.stderr.is_none() }
        pub fn frame(&self, body: &[u8]) -> Option<Vec<u8>> {
            let Framing::Packet(n) = self.framing else { return Some(body.to_vec()) };
            if n < 4 && body.len() >= 1 << (8 * n) { return None; }
            Some([&(body.len() as u32).to_be_bytes()[4 - n..], body].concat())
        }
        /// Take the next complete message out of `input`.
        pub fn unframe(&self, vm: &mut Vm, input: &mut Vec<u8>, ended: bool) -> Option<Term> {
            if input.is_empty() { return None; }
            let data = |b: &[u8]| packet_parser::data(b, self.binary);
            match self.framing {
                Framing::Stream => Some(data(&std::mem::take(input))),
                Framing::Packet(n) => {
                    let size = input.get(..n)?.iter().fold(0usize, |a, b| a << 8 | *b as usize);
                    if input.len() < n + size { return None; }
                    let body: Vec<u8> = input.drain(..n + size).skip(n).collect();
                    Some(data(&body))
                }
                Framing::Line(max) => {
                    let newline = input.iter().take(max + 1).position(|b| *b == b'\n');
                    let (tag, n, skip) = match newline {
                        Some(p) => ("eol", p, 1),
                        None if input.len() > max || ended => ("noeol", max.min(input.len()), 0),
                        None => return None,
                    };
                    let line: Vec<u8> = input.drain(..n + skip).take(n).collect();
                    Some(Term::tuple(vec![Term::Atom(vm.intern(tag)), data(&line)]))
                }
            }
        }
    }

    // ---- inet_gethost -------------------------------------------------------

    #[repr(C)]
    struct Hostent { name: *const c_char, aliases: *const *const c_char, family: c_int, length: c_int, addrs: *const *const u8 }

    extern "C" {
        fn gethostbyname2_r(name: *const c_char, family: c_int, ret: *mut Hostent, buf: *mut u8, len: usize, out: *mut *mut Hostent, err: *mut c_int) -> c_int;
        fn gethostbyaddr_r(addr: *const u8, len: u32, family: c_int, ret: *mut Hostent, buf: *mut u8, blen: usize, out: *mut *mut Hostent, err: *mut c_int) -> c_int;
    }

    /// Answer one request: 1 = by name, 2 = by address; protocol 1 = IPv4, 2 = IPv6.
    fn resolve(op: u8, proto: u8, data: &[u8]) -> Vec<u8> {
        let family = if proto == 2 { 10 } else { 2 };
        let mut buf = vec![0u8; 8192];
        loop {
            let mut host = std::mem::MaybeUninit::<Hostent>::uninit();
            let (mut out, mut err) = (std::ptr::null_mut(), 0);
            let r = unsafe {
                if op == 1 {
                    let name = data.split(|b| *b == 0).next().unwrap_or(&[]);
                    let name = std::ffi::CString::new(name).unwrap();
                    gethostbyname2_r(name.as_ptr(), family, host.as_mut_ptr(), buf.as_mut_ptr(), buf.len(), &mut out, &mut err)
                } else {
                    gethostbyaddr_r(data.as_ptr(), data.len() as u32, family, host.as_mut_ptr(), buf.as_mut_ptr(), buf.len(), &mut out, &mut err)
                }
            };
            if r == 34 && buf.len() < 1 << 20 { buf.resize(buf.len() * 4, 0); continue; } // ERANGE
            if out.is_null() {
                let reason: &[u8] = match err { 1 => b"notfound", 2 => b"try_again", 3 => b"no_recovery", 4 => b"no_data", _ => b"netdb_internal" };
                return [&[0], reason, &[0]].concat();
            }
            // Safety: a non-null result points into `host` and `buf`, both alive here.
            return unsafe {
                let h = &*out;
                let mut addrs = vec![];
                let mut p = h.addrs;
                while !(*p).is_null() { addrs.push(std::slice::from_raw_parts(*p, h.length as usize)); p = p.add(1); }
                let mut names = vec![std::ffi::CStr::from_ptr(h.name)];
                let mut p = h.aliases;
                while !(*p).is_null() { names.push(std::ffi::CStr::from_ptr(*p)); p = p.add(1); }
                let mut v = vec![h.length as u8];
                v.extend((addrs.len() as u32).to_be_bytes());
                v.extend(addrs.concat());
                v.extend((names.len() as u32).to_be_bytes());
                for n in names { v.extend(n.to_bytes_with_nul()); }
                v
            };
        }
    }

    pub struct Resolver(pub aside::Workers<Vec<u8>>);
    impl Default for Resolver {
        /// At most as many threads as the programs of the original.
        fn default() -> Self { Self(aside::Workers::new(4)) }
    }
    impl Resolver {
        /// Lookups may block for seconds.
        pub fn request(&mut self, port: u64, b: &[u8]) {
            let (Some(id), Some(&op)) = (b.get(..4), b.get(4)) else { return };
            let (Some(&proto), true) = (b.get(5), matches!(op, 1 | 2)) else { return }; // cancel and control
            if op == 2 && b.len() - 6 != if proto == 2 { 16 } else { 4 } { return; }
            self.0.run(port, crate::memory::outside(|| {
                let (id, data) = (id.to_vec(), b[6..].to_vec());
                Box::new(move || [id, resolve(op, proto, &data)].concat())
            }));
        }
    }
}

/// The C half of crypto.erl. As in the original, the algorithms are those of the libcrypto of the
/// system, opened at run time; errors carry the place where the C code would raise them.
pub mod crypto_nif {
    use crate::kylix_bif::collect_iolist;
    use crate::*;
    use std::ffi::{c_char, c_int, c_uint, c_void, CStr};
    use std::ptr::{null, null_mut};
    use std::sync::OnceLock;

    /// Functions whose bodies are ?nif_stub in crypto.erl.
    pub const STUBS: &[(&str, usize)] = &[
        ("info_lib", 0), ("info_nif", 0), ("info_fips", 0), ("enable_fips_mode_nif", 1), ("pbkdf2_hmac_nif", 5),
        ("mac_nif", 4), ("mac_init_nif", 3), ("mac_update_nif", 2), ("mac_final_nif", 1),
        ("ng_crypto_init_nif", 4), ("ng_crypto_update_nif", 2), ("ng_crypto_final_nif", 1), ("ng_crypto_get_data_nif", 1),
        ("ng_crypto_one_time_nif", 5), ("aead_cipher_nif", 7), ("aead_cipher_init_nif", 4), ("aead_cipher_nif", 4),
        ("cipher_info_nif", 1), ("strong_rand_bytes_nif", 1), ("rand_uniform_nif", 2), ("rand_seed_nif", 1),
        ("strong_rand_range_nif", 1), ("pkey_sign_nif", 5), ("pkey_sign_heavy_nif", 5), ("pkey_verify_nif", 6),
        ("pkey_crypt_nif", 6), ("evp_generate_key_nif", 2), ("encapsulate_key_nif", 2), ("decapsulate_key_nif", 3),
        ("evp_compute_key_nif", 3), ("hash_info_nif", 1), ("hash_nif", 2), ("hash_init_nif", 1), ("hash_update_nif", 2),
        ("hash_final_nif", 1), ("hash_final_xof_nif", 2), ("srp_host_secret_nif", 5), ("srp_user_secret_nif", 7),
        ("srp_value_B_nif", 5), ("rsa_generate_key_nif", 2), ("dh_generate_key_nif", 4), ("dh_compute_key_nif", 3),
        ("ec_generate_key_nif", 2), ("ecdh_compute_key_nif", 3), ("privkey_to_pubkey_nif", 2), ("do_exor", 2),
        ("hash_equals_nif", 2), ("hash_algorithms", 0), ("pubkey_algorithms", 0), ("cipher_algorithms", 0),
        ("kem_algorithms_nif", 0), ("mac_algorithms", 0), ("curve_algorithms", 0), ("rsa_opts_algorithms", 0),
        ("mod_exp_nif", 4), ("engine_by_id_nif", 1), ("engine_init_nif", 1), ("engine_free_nif", 1),
        ("engine_load_dynamic_nif", 0), ("engine_ctrl_cmd_strings_nif", 3), ("engine_add_nif", 1), ("engine_remove_nif", 1),
        ("engine_register_nif", 2), ("engine_unregister_nif", 2), ("engine_get_first_nif", 0), ("engine_get_next_nif", 1),
        ("engine_get_id_nif", 1), ("engine_get_name_nif", 1), ("engine_get_all_methods_nif", 0), ("ensure_engine_loaded_nif", 2),
    ];

    type P = *mut c_void;
    type S = *const c_char;
    type B = *const u8;
    type Free = unsafe extern "C" fn(P);

    extern "C" {
        fn dlopen(file: S, mode: c_int) -> P;
        fn dlsym(library: P, name: S) -> P;
    }

    macro_rules! library {
        ($($name:ident($($a:ty),*) $(-> $r:ty)?;)*) => {
            /// The functions of libcrypto 3 in use.
            #[allow(non_snake_case)]
            struct Lib { handle: P, $($name: unsafe extern "C" fn($($a),*) $(-> $r)?),* }
            // Safety: only addresses of code, that never change.
            unsafe impl Send for Lib {}
            unsafe impl Sync for Lib {}
            impl Lib {
                #[allow(non_snake_case)]
                fn open() -> Option<Lib> {
                    // Safety: the types are those of the headers of OpenSSL 3.
                    unsafe {
                        let handle = dlopen(c"libcrypto.so.3".as_ptr(), 2);
                        if handle.is_null() { return None; }
                        // Before it asks for any memory.
                        let [get, change, free] = crate::memory::for_library();
                        let set = dlsym(handle, c"CRYPTO_set_mem_functions".as_ptr());
                        if !set.is_null() { std::mem::transmute::<P, unsafe extern "C" fn(*const (), *const (), *const ()) -> c_int>(set)(get, change, free); }
                        $(let $name = dlsym(handle, concat!(stringify!($name), "\0").as_ptr().cast());
                          if $name.is_null() { return None; }
                          let $name = std::mem::transmute::<P, unsafe extern "C" fn($($a),*) $(-> $r)?>($name);)*
                        let lib = Lib { handle, $($name),* };
                        for provider in [c"default", c"base", c"legacy"] { (lib.OSSL_PROVIDER_load)(null_mut(), provider.as_ptr()); }
                        Some(lib)
                    }
                }
            }
        };
    }
    library! {
        OSSL_PROVIDER_load(P, S) -> P;
        OSSL_PROVIDER_available(P, S) -> c_int;
        OpenSSL_version(c_int) -> S;
        OpenSSL_version_num() -> std::ffi::c_ulong;
        OBJ_txt2nid(S) -> c_int;
        CRYPTO_malloc(usize, S, c_int) -> P;
        RAND_bytes(*mut u8, c_int) -> c_int;
        RAND_seed(B, c_int);
        BN_new() -> P;
        BN_free(P);
        BN_bin2bn(B, c_int, P) -> P;
        BN_bn2bin(P, *mut u8) -> c_int;
        BN_num_bits(P) -> c_int;
        BN_CTX_new() -> P;
        BN_CTX_free(P);
        BN_mod_exp(P, P, P, P, P) -> c_int;
        BN_mod_mul(P, P, P, P, P) -> c_int;
        BN_mod_add(P, P, P, P, P) -> c_int;
        BN_mod_sub(P, P, P, P, P) -> c_int;
        BN_nnmod(P, P, P, P) -> c_int;
        BN_mul(P, P, P, P) -> c_int;
        BN_add(P, P, P) -> c_int;
        BN_sub(P, P, P) -> c_int;
        BN_rand_range(P, P) -> c_int;
        BN_set_flags(P, c_int);
        EVP_MD_fetch(P, S, S) -> P;
        EVP_MD_free(P);
        EVP_MD_get_type(P) -> c_int;
        EVP_MD_get_size(P) -> c_int;
        EVP_MD_get_block_size(P) -> c_int;
        EVP_MD_CTX_new() -> P;
        EVP_MD_CTX_free(P);
        EVP_MD_CTX_copy(P, P) -> c_int;
        EVP_DigestInit_ex(P, P, P) -> c_int;
        EVP_DigestUpdate(P, B, usize) -> c_int;
        EVP_DigestFinal_ex(P, *mut u8, *mut c_uint) -> c_int;
        EVP_DigestFinalXOF(P, *mut u8, usize) -> c_int;
        EVP_DigestSignInit(P, P, P, P, P) -> c_int;
        EVP_DigestSign(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_DigestVerifyInit(P, P, P, P, P) -> c_int;
        EVP_DigestVerify(P, B, usize, B, usize) -> c_int;
        PKCS5_PBKDF2_HMAC(B, c_int, B, c_int, c_int, P, c_int, *mut u8) -> c_int;
        EVP_Q_mac(P, S, S, S, *const Param, B, usize, B, usize, *mut u8, usize, *mut usize) -> P;
        EVP_MAC_fetch(P, S, S) -> P;
        EVP_MAC_free(P);
        EVP_MAC_CTX_new(P) -> P;
        EVP_MAC_CTX_free(P);
        EVP_MAC_init(P, B, usize, *const Param) -> c_int;
        EVP_MAC_update(P, B, usize) -> c_int;
        EVP_MAC_final(P, *mut u8, *mut usize, usize) -> c_int;
        EVP_CIPHER_fetch(P, S, S) -> P;
        EVP_CIPHER_free(P);
        EVP_CIPHER_get_type(P) -> c_int;
        EVP_CIPHER_get_mode(P) -> c_int;
        EVP_CIPHER_get_flags(P) -> std::ffi::c_ulong;
        EVP_CIPHER_get_key_length(P) -> c_int;
        EVP_CIPHER_get_iv_length(P) -> c_int;
        EVP_CIPHER_get_block_size(P) -> c_int;
        EVP_CIPHER_CTX_new() -> P;
        EVP_CIPHER_CTX_free(P);
        EVP_CIPHER_CTX_set_key_length(P, c_int) -> c_int;
        EVP_CIPHER_CTX_set_padding(P, c_int) -> c_int;
        EVP_CIPHER_CTX_ctrl(P, c_int, c_int, *mut u8) -> c_int;
        EVP_CIPHER_CTX_get_block_size(P) -> c_int;
        EVP_CipherInit_ex(P, P, P, B, B, c_int) -> c_int;
        EVP_CipherUpdate(P, *mut u8, *mut c_int, B, c_int) -> c_int;
        EVP_CipherFinal_ex(P, *mut u8, *mut c_int) -> c_int;
        EVP_PKEY_free(P);
        EVP_PKEY_new_raw_private_key_ex(P, S, S, B, usize) -> P;
        EVP_PKEY_new_raw_public_key_ex(P, S, S, B, usize) -> P;
        EVP_PKEY_get_raw_private_key(P, *mut u8, *mut usize) -> c_int;
        EVP_PKEY_get_raw_public_key(P, *mut u8, *mut usize) -> c_int;
        EVP_PKEY_get_bn_param(P, S, *mut P) -> c_int;
        EVP_PKEY_get_octet_string_param(P, S, *mut u8, usize, *mut usize) -> c_int;
        EVP_PKEY_get_utf8_string_param(P, S, *mut c_char, usize, *mut usize) -> c_int;
        EVP_PKEY_CTX_new_from_name(P, S, S) -> P;
        EVP_PKEY_CTX_new_from_pkey(P, P, S) -> P;
        EVP_PKEY_CTX_free(P);
        EVP_PKEY_CTX_set_params(P, *const Param) -> c_int;
        EVP_PKEY_CTX_set_signature_md(P, P) -> c_int;
        EVP_PKEY_CTX_set_rsa_padding(P, c_int) -> c_int;
        EVP_PKEY_CTX_set_rsa_mgf1_md(P, P) -> c_int;
        EVP_PKEY_CTX_set_rsa_pss_saltlen(P, c_int) -> c_int;
        EVP_PKEY_CTX_set_rsa_oaep_md(P, P) -> c_int;
        EVP_PKEY_CTX_set0_rsa_oaep_label(P, P, c_int) -> c_int;
        EVP_PKEY_fromdata_init(P) -> c_int;
        EVP_PKEY_fromdata(P, *mut P, c_int, *const Param) -> c_int;
        EVP_PKEY_keygen_init(P) -> c_int;
        EVP_PKEY_generate(P, *mut P) -> c_int;
        EVP_PKEY_derive_init(P) -> c_int;
        EVP_PKEY_derive_set_peer_ex(P, P, c_int) -> c_int;
        EVP_PKEY_derive(P, *mut u8, *mut usize) -> c_int;
        EVP_PKEY_sign_init(P) -> c_int;
        EVP_PKEY_sign(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_PKEY_verify_init(P) -> c_int;
        EVP_PKEY_verify(P, B, usize, B, usize) -> c_int;
        EVP_PKEY_encrypt_init(P) -> c_int;
        EVP_PKEY_encrypt(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_PKEY_decrypt_init(P) -> c_int;
        EVP_PKEY_decrypt(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_PKEY_verify_recover_init(P) -> c_int;
        EVP_PKEY_verify_recover(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_PKEY_encapsulate_init(P, *const Param) -> c_int;
        EVP_PKEY_encapsulate(P, *mut u8, *mut usize, *mut u8, *mut usize) -> c_int;
        EVP_PKEY_decapsulate_init(P, *const Param) -> c_int;
        EVP_PKEY_decapsulate(P, *mut u8, *mut usize, B, usize) -> c_int;
        EVP_SIGNATURE_fetch(P, S, S) -> P;
        EVP_SIGNATURE_free(P);
        EC_GROUP_new_by_curve_name(c_int) -> P;
        EC_GROUP_free(P);
        EC_POINT_new(P) -> P;
        EC_POINT_free(P);
        EC_POINT_mul(P, P, P, P, P, P) -> c_int;
        EC_POINT_point2oct(P, P, c_int, *mut u8, usize, P) -> usize;
    }

    static LIB: OnceLock<Option<Lib>> = OnceLock::new();
    fn lib() -> Option<&'static Lib> { LIB.get_or_init(Lib::open).as_ref() }
    /// erlang:load_nif/2 fails without the library, as with the original.
    pub fn available() -> bool { lib().is_some() }

    /// An object of the library, released when dropped.
    pub struct Own(P, Free);
    impl Drop for Own { fn drop(&mut self) { unsafe { (self.1)(self.0) } } }
    fn own(p: P, free: Free) -> Option<Own> { if p.is_null() { None } else { Some(Own(p, free)) } }

    /// OSSL_PARAM.
    #[repr(C)]
    struct Param { key: S, kind: c_uint, data: B, size: usize, returned: usize }
    /// Named arguments of the library: unsigned numbers (kind 2, in the order of the machine), text ended by a zero that does not count (4) and bytes (5).
    #[derive(Default)]
    struct Params(Vec<(&'static CStr, c_uint, Vec<u8>)>);
    impl Params {
        fn number(&mut self, key: &'static CStr, big_endian: &[u8]) {
            let start = big_endian.iter().take_while(|b| **b == 0).count();
            self.0.push((key, 2, big_endian[start..].iter().rev().copied().collect()));
        }
        fn uint(&mut self, key: &'static CStr, n: u64) { self.0.push((key, 2, n.to_ne_bytes().to_vec())); }
        fn text(&mut self, key: &'static CStr, s: &str) { self.0.push((key, 4, format!("{s}\0").into())); }
        fn bytes(&mut self, key: &'static CStr, v: Vec<u8>) { self.0.push((key, 5, v)); }
        fn raw(&self) -> Vec<Param> {
            let end = Param { key: null(), kind: 0, data: null(), size: 0, returned: 0 };
            self.0.iter().map(|(k, kind, v)| Param { key: k.as_ptr(), kind: *kind, data: v.as_ptr(), size: v.len() - (*kind == 4) as usize, returned: usize::MAX }).chain([end]).collect()
        }
    }

    /// Name, name in the library, output length of the extensible ones, fit for PBKDF2.
    type Digest = (&'static str, &'static CStr, usize, bool);
    const DIGESTS: &[Digest] = &[
        ("blake2s", c"BLAKE2s256", 0, false), ("blake2b", c"BLAKE2b512", 0, false), ("sm3", c"SM3", 0, false),
        ("shake256", c"SHAKE-256", 32, false), ("shake128", c"SHAKE-128", 16, false),
        ("sha3_512", c"SHA3-512", 0, false), ("sha3_384", c"SHA3-384", 0, false), ("sha3_256", c"SHA3-256", 0, false),
        ("sha3_224", c"SHA3-224", 0, false), ("sha512_256", c"SHA2-512/256", 0, true), ("sha512_224", c"SHA2-512/224", 0, true),
        ("sha512", c"SHA2-512", 0, true), ("sha384", c"SHA2-384", 0, true), ("sha256", c"SHA2-256", 0, true),
        ("sha224", c"SHA2-224", 0, true), ("sha", c"SHA1", 0, true), ("ripemd160", c"RIPEMD160", 0, false),
        ("md5", c"MD5", 0, false), ("md4", c"MD4", 0, false),
    ];

    #[derive(Clone, Copy, PartialEq)]
    pub enum Kind { Plain, Aead, Ccm }
    use Kind::{Aead, Ccm, Plain};
    /// Name, name in the library, size of the key (0: any).
    type Cipher = (&'static str, &'static CStr, usize, Kind);
    const CIPHERS: &[Cipher] = &[
        ("chacha20", c"chacha20", 32, Plain),
        ("aes_256_ofb", c"aes-256-ofb", 32, Plain), ("aes_192_ofb", c"aes-192-ofb", 24, Plain), ("aes_128_ofb", c"aes-128-ofb", 16, Plain),
        ("sm4_ctr", c"sm4-ctr", 16, Plain), ("sm4_ofb", c"sm4-ofb", 16, Plain), ("sm4_cfb", c"sm4-cfb", 16, Plain),
        ("sm4_ecb", c"sm4-ecb", 16, Plain), ("sm4_cbc", c"sm4-cbc", 16, Plain),
        ("blowfish_ecb", c"BF-ECB", 0, Plain), ("blowfish_ofb64", c"BF-OFB", 0, Plain),
        ("blowfish_cfb64", c"BF-CFB", 0, Plain), ("blowfish_cbc", c"BF-CBC", 0, Plain),
        ("des_ede3_cfb", c"des-ede3-cfb", 0, Plain), ("des_ecb", c"des-ecb", 0, Plain), ("des_cfb", c"des-cfb", 0, Plain),
        ("des_cbc", c"des-cbc", 0, Plain), ("rc4", c"RC4", 0, Plain), ("rc2_cbc", c"RC2-CBC", 0, Plain),
        ("aes_128_cbc", c"aes-128-cbc", 16, Plain), ("aes_192_cbc", c"aes-192-cbc", 24, Plain), ("aes_256_cbc", c"aes-256-cbc", 32, Plain),
        ("aes_128_cfb128", c"aes-128-cfb", 16, Plain), ("aes_192_cfb128", c"aes-192-cfb", 24, Plain), ("aes_256_cfb128", c"aes-256-cfb", 32, Plain),
        ("aes_128_cfb8", c"aes-128-cfb8", 16, Plain), ("aes_192_cfb8", c"aes-192-cfb8", 24, Plain), ("aes_256_cfb8", c"aes-256-cfb8", 32, Plain),
        ("aes_128_ecb", c"aes-128-ecb", 16, Plain), ("aes_192_ecb", c"aes-192-ecb", 24, Plain), ("aes_256_ecb", c"aes-256-ecb", 32, Plain),
        ("sm4_gcm", c"sm4-gcm", 16, Aead), ("sm4_ccm", c"sm4-ccm", 16, Ccm), ("chacha20_poly1305", c"chacha20-poly1305", 32, Aead),
        ("aes_256_gcm", c"aes-256-gcm", 32, Aead), ("aes_256_ccm", c"aes-256-ccm", 32, Ccm), ("aes_192_gcm", c"aes-192-gcm", 24, Aead),
        ("aes_192_ccm", c"aes-192-ccm", 24, Ccm), ("aes_128_gcm", c"aes-128-gcm", 16, Aead), ("aes_128_ccm", c"aes-128-ccm", 16, Ccm),
        ("aes_256_ctr", c"aes-256-ctr", 32, Plain), ("aes_192_ctr", c"aes-192-ctr", 24, Plain), ("aes_128_ctr", c"aes-128-ctr", 16, Plain),
        ("des_ede3_cbc", c"des-ede3-cbc", 0, Plain),
    ];

    /// Keys that are plain bytes. The signatures come with OpenSSL 3.5 and may take a context string.
    const KEY_TYPES: &[(&str, &CStr)] = &[
        ("slh_dsa_sha2_256f", c"SLH-DSA-SHA2-256f"), ("slh_dsa_sha2_256s", c"SLH-DSA-SHA2-256s"),
        ("slh_dsa_shake_256f", c"SLH-DSA-SHAKE-256f"), ("slh_dsa_shake_256s", c"SLH-DSA-SHAKE-256s"),
        ("slh_dsa_sha2_192f", c"SLH-DSA-SHA2-192f"), ("slh_dsa_sha2_192s", c"SLH-DSA-SHA2-192s"),
        ("slh_dsa_shake_192f", c"SLH-DSA-SHAKE-192f"), ("slh_dsa_shake_192s", c"SLH-DSA-SHAKE-192s"),
        ("slh_dsa_sha2_128f", c"SLH-DSA-SHA2-128f"), ("slh_dsa_sha2_128s", c"SLH-DSA-SHA2-128s"),
        ("slh_dsa_shake_128f", c"SLH-DSA-SHAKE-128f"), ("slh_dsa_shake_128s", c"SLH-DSA-SHAKE-128s"),
        ("mldsa87", c"ML-DSA-87"), ("mldsa65", c"ML-DSA-65"), ("mldsa44", c"ML-DSA-44"),
        ("mlkem512", c"ML-KEM-512"), ("mlkem768", c"ML-KEM-768"), ("mlkem1024", c"ML-KEM-1024"),
        ("ed25519", c"ED25519"), ("ed448", c"ED448"), ("x25519", c"X25519"), ("x448", c"X448"),
    ];
    const SIGNATURES: usize = 15;
    const KEMS: std::ops::Range<usize> = 15..18;

    const CURVES: &str = "secp160k1 secp160r1 secp160r2 secp192k1 secp224k1 secp224r1 secp256k1 secp384r1 secp521r1 secp192r1 \
        prime192v1 prime192v2 prime192v3 prime239v1 prime239v2 prime239v3 secp256r1 prime256v1 wtls7 wtls9 wtls12 \
        brainpoolP160r1 brainpoolP160t1 brainpoolP192r1 brainpoolP192t1 brainpoolP224r1 brainpoolP224t1 brainpoolP256r1 \
        brainpoolP256t1 brainpoolP320r1 brainpoolP320t1 brainpoolP384r1 brainpoolP384t1 brainpoolP512r1 brainpoolP512t1 \
        sect163k1 sect163r1 sect163r2 sect193r1 sect193r2 sect233k1 sect233r1 sect239k1 sect283k1 sect283r1 sect409k1 \
        sect409r1 sect571k1 sect571r1 c2pnb163v1 c2pnb163v2 c2pnb163v3 c2pnb176v1 c2tnb191v1 c2tnb191v2 c2tnb191v3 \
        c2pnb208w1 c2tnb239v1 c2tnb239v2 c2tnb239v3 c2pnb272w1 c2pnb304w1 c2tnb359v1 c2pnb368w1 c2tnb431r1 wtls3 wtls5 \
        wtls10 wtls11 secp112r1 secp112r2 secp128r1 secp128r2 wtls6 wtls8 sect113r1 sect113r2 sect131r1 sect131r2 wtls1 \
        wtls4 ipsec3 ipsec4";
    const PUBLIC: c_int = 0x86;
    const KEYPAIR: c_int = 0x87;

    /// What a reference made by crypto stands for.
    pub enum State {
        /// The context and the size of the result when the digest is extensible.
        Hash(Own, usize, usize),
        Mac(Own),
        Cipher(RefCell<Stream>),
        Aead(Own, &'static Cipher, Vec<u8>, usize, bool),
    }
    pub struct Stream { ctx: Own, encrypt: c_int, padding: String, size: usize, padded: i128 }

    enum Fail { Badarg, Notsup, Raise(&'static str, &'static str, i128, i128, String) }
    use Fail::{Badarg, Notsup};
    fn raise(id: &'static str, file: &'static str, line: i128, arg: i128, text: &str) -> Fail { Fail::Raise(id, file, line, arg, text.into()) }
    fn check(ok: bool, e: impl FnOnce() -> Fail) -> Result<(), Fail> { if ok { Ok(()) } else { Err(e()) } }

    fn iolist(t: &Term) -> Option<Vec<u8>> { let mut v = vec![]; collect_iolist(t, &mut v).ok()?; Some(v) }
    fn binary(t: &Term) -> Option<Vec<u8>> { match t { Term::Bin(b) if b.bit_len() % 8 == 0 => Some(b.to_bytes_aligned()), _ => None } }
    fn bin(v: Vec<u8>) -> Term { Term::Bin(BinVal::from_bytes(v)) }
    fn uint(t: &Term) -> Option<u32> { match t { Term::Int(n) => u32::try_from(*n).ok(), _ => None } }
    fn name<'a>(vm: &'a Vm, t: &Term) -> &'a str { match t { Term::Atom(a) => vm.atoms.get(*a), _ => "" } }
    fn elements(t: &Term) -> &[Term] { match t { Term::Tuple(v) => v, _ => &[] } }
    /// The elements of a proper list.
    fn items(t: &Term) -> Option<Vec<Term>> { t.to_vec() }
    fn state(t: &Term) -> Option<&State> {
        match t { Term::Handle(h) => match &h.resource { Resource::Crypto(s) => Some(s), _ => None }, _ => None }
    }
    fn map(vm: &mut Vm, pairs: Vec<(&str, Term)>) -> Term {
        Term::Map(Rc::new(pairs.into_iter().map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), v)).collect()))
    }

    pub fn call(vm: &mut Vm, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let Some(l) = lib() else { return Err(vm.make_error("notsup")) };
        // Safety: the calls below follow the manual of the library; pointers come from live vectors and from `Own`.
        let function = STUBS[index].0;
        let r = if matches!(function, "pbkdf2_hmac_nif" | "rsa_generate_key_nif" | "dh_generate_key_nif") { memory::outside(|| unsafe { run(l, vm, function, args) }) }
                else { unsafe { run(l, vm, function, args) } };
        finish(vm, r)
    }

    // Safety: an object goes from one thread to another, and is never in both.
    unsafe impl Send for Own {}

    /// A long calculation: a thread does it, and the answer is a binary, or a list or a tuple of them.
    fn aside(vm: &mut Vm, shape: fn(Vec<Term>) -> Term, work: impl FnOnce() -> Result<Vec<Vec<u8>>, Fail> + Send + 'static) -> Term {
        vm.slow = Some(Box::new(move || {
            let r = work();
            Box::new(move |vm: &mut Vm| finish(vm, r.map(|v| shape(v.into_iter().map(bin).collect()))))
        }));
        Term::Nil
    }
    use aside::{Data, MUCH};
    fn hash_on(vm: &mut Vm, l: &'static Lib, ctx: Own, extensible: usize, size: usize, mut data: Data) -> Term {
        let part = memory::outside(|| data.take(MUCH));
        vm.slow = Some(memory::outside(|| -> Slow { Box::new(move || {
            let ok = unsafe { (l.EVP_DigestUpdate)(ctx.0, part.as_ptr(), part.len()) } == 1;
            Box::new(move |vm: &mut Vm| {
                if ok && data.left > 0 { return Ok(hash_on(vm, l, ctx, extensible, size, data)); }
                let out = if ok { unsafe { l.hash_final(ctx, extensible, size) } } else { None };
                finish(vm, out.map(bin).ok_or_else(|| raise("error", "hash.c", 166, -1, "Low-level call failed")))
            })
        }) }));
        Term::Nil
    }
    fn one(mut v: Vec<Term>) -> Term { v.pop().unwrap() }

    fn finish(vm: &mut Vm, r: Result<Term, Fail>) -> Result<Term, Exc> {
        match r {
            Ok(t) => Ok(t),
            Err(Badarg) => Err(vm.make_error("badarg")),
            Err(Notsup) => Err(vm.make_error("notsup")),
            Err(Fail::Raise(id, file, line, arg, text)) => {
                // crypto:nif_call turns this map into {Id, {File, Line}, Text}.
                let info = map(vm, vec![("c_file_name", Term::string(file)), ("c_file_line_num", Term::int(line)), ("c_function_arg_num", Term::int(arg))]);
                let reason = Term::tuple(vec![Term::Atom(vm.intern(id)), info, Term::string(&text)]);
                Err(Exc::new(vm.intern("error"), reason))
            }
        }
    }

    impl Lib {
        unsafe fn bn(&self, bytes: &[u8]) -> Own { Own((self.BN_bin2bn)(bytes.as_ptr(), bytes.len() as c_int, null_mut()), self.BN_free) }
        unsafe fn bn_bytes(&self, n: P) -> Vec<u8> {
            let mut out = vec![0; ((self.BN_num_bits)(n) as usize).div_ceil(8)];
            (self.BN_bn2bin)(n, out.as_mut_ptr());
            out
        }
        unsafe fn is_zero(&self, n: &Own) -> bool { (self.BN_num_bits)(n.0) == 0 }
        unsafe fn random(&self, n: usize) -> Option<Vec<u8>> {
            let mut out = vec![0; n];
            ((self.RAND_bytes)(out.as_mut_ptr(), n as c_int) == 1).then_some(out)
        }
        /// What was found once by its name stays: it is looked for in tables of the library, with locks.
        unsafe fn named(&self, name: &'static CStr, fetch: impl FnOnce() -> P) -> Option<Own> {
            thread_local!(static FOUND: RefCell<std::collections::HashMap<*const c_char, P>> = RefCell::default());
            unsafe extern "C" fn keep(_: P) {}
            own(FOUND.with_borrow_mut(|f| *f.entry(name.as_ptr()).or_insert_with(fetch)), keep)
        }
        unsafe fn md(&self, d: &Digest) -> Option<Own> { self.named(d.1, || (self.EVP_MD_fetch)(null_mut(), d.1.as_ptr(), c"".as_ptr())) }
        /// The digest called `t` in crypto.erl. None: no such name; Some((_, None)): the library lacks it.
        unsafe fn digest(&self, vm: &Vm, t: &Term) -> Option<(&'static Digest, Option<Own>)> {
            let d = DIGESTS.iter().find(|d| d.0 == name(vm, t))?;
            Some((d, self.md(d)))
        }
        unsafe fn hash(&self, d: &Digest, md: &Own, data: &[u8]) -> Option<Vec<u8>> {
            let ctx = own((self.EVP_MD_CTX_new)(), self.EVP_MD_CTX_free)?;
            if (self.EVP_DigestInit_ex)(ctx.0, md.0, null_mut()) != 1 || (self.EVP_DigestUpdate)(ctx.0, data.as_ptr(), data.len()) != 1 { return None; }
            let size = if d.2 > 0 { d.2 } else { (self.EVP_MD_get_size)(md.0) as usize };
            self.hash_final(ctx, d.2, size)
        }
        unsafe fn hash_final(&self, ctx: Own, extensible: usize, size: usize) -> Option<Vec<u8>> {
            let mut out = vec![0; size.max(64)];
            let ok = if extensible > 0 { (self.EVP_DigestFinalXOF)(ctx.0, out.as_mut_ptr(), size) } else { (self.EVP_DigestFinal_ex)(ctx.0, out.as_mut_ptr(), null_mut()) };
            out.truncate(size);
            (ok == 1).then_some(out)
        }
        unsafe fn cipher(&self, c: &Cipher) -> Option<Own> { self.named(c.1, || (self.EVP_CIPHER_fetch)(null_mut(), c.1.as_ptr(), c"".as_ptr())) }

        unsafe fn key_ctx(&self, kind: &CStr) -> Option<Own> { own((self.EVP_PKEY_CTX_new_from_name)(null_mut(), kind.as_ptr(), null()), self.EVP_PKEY_CTX_free) }
        unsafe fn use_key(&self, key: &Own) -> Option<Own> { own((self.EVP_PKEY_CTX_new_from_pkey)(null_mut(), key.0, null()), self.EVP_PKEY_CTX_free) }
        unsafe fn key_from(&self, kind: &CStr, selection: c_int, params: &Params) -> Option<Own> {
            let ctx = self.key_ctx(kind)?;
            let mut key = null_mut();
            if (self.EVP_PKEY_fromdata_init)(ctx.0) <= 0 || (self.EVP_PKEY_fromdata)(ctx.0, &mut key, selection, params.raw().as_ptr()) <= 0 { return None; }
            own(key, self.EVP_PKEY_free)
        }
        unsafe fn generate(&self, ctx: &Own, params: &Params) -> Option<Own> {
            let mut key = null_mut();
            if (self.EVP_PKEY_keygen_init)(ctx.0) <= 0 || !params.0.is_empty() && (self.EVP_PKEY_CTX_set_params)(ctx.0, params.raw().as_ptr()) <= 0
                || (self.EVP_PKEY_generate)(ctx.0, &mut key) <= 0 { return None; }
            own(key, self.EVP_PKEY_free)
        }
        unsafe fn number(&self, key: &Own, what: &CStr) -> Option<Vec<u8>> {
            let mut n = null_mut();
            if (self.EVP_PKEY_get_bn_param)(key.0, what.as_ptr(), &mut n) != 1 { return None; }
            Some(self.bn_bytes(own(n, self.BN_free)?.0))
        }
        unsafe fn derive(&self, mine: &Own, peer: &Own, validate: c_int) -> Option<Vec<u8>> {
            let ctx = self.use_key(mine)?;
            if (self.EVP_PKEY_derive_init)(ctx.0) <= 0 || (self.EVP_PKEY_derive_set_peer_ex)(ctx.0, peer.0, validate) <= 0 { return None; }
            sized(|out, len| (self.EVP_PKEY_derive)(ctx.0, out, len))
        }
        /// A key given as bytes; see KEY_TYPES.
        unsafe fn raw_key(&self, kind: &CStr, public: bool, bytes: &[u8]) -> Option<Own> {
            let new = if public { self.EVP_PKEY_new_raw_public_key_ex } else { self.EVP_PKEY_new_raw_private_key_ex };
            own(new(null_mut(), kind.as_ptr(), null(), bytes.as_ptr(), bytes.len()), self.EVP_PKEY_free)
        }
    }

    /// Runs a function that says the size of its result when it gets no buffer.
    unsafe fn sized(mut f: impl FnMut(*mut u8, *mut usize) -> c_int) -> Option<Vec<u8>> {
        let mut len = 0;
        if f(null_mut(), &mut len) <= 0 { return None; }
        let mut out = vec![0; len.max(1)];
        if f(out.as_mut_ptr(), &mut len) <= 0 { return None; }
        out.truncate(len);
        Some(out)
    }

    /// The type of the algorithm in KEY_TYPES, when the library has it.
    unsafe fn key_type(l: &Lib, algorithm: &str) -> Option<&'static CStr> {
        let kind = KEY_TYPES[..SIGNATURES].iter().find(|k| k.0 == algorithm)?.1;
        l.key_ctx(kind).map(|_| kind)
    }

    /// {{Field, {A, B, Seed}, Point, Order, CoFactor}, Name}: by name, or in full when `named` is false.
    /// Gives also the size of the order and whether the name was used.
    fn curve(vm: &Vm, t: &Term, named: bool) -> Result<(Params, usize, bool), Fail> {
        let mut params = Params::default();
        let [definition, curve_name] = elements(t) else { return Err(raise("error", "ec.c", 79, -1, "Tuple arity 2 expected.")) };
        let [field, coefficients, point, order, cofactor] = elements(definition) else { return Err(raise("error", "ec.c", 84, 1, "Bad curve def. Expect 5-tuple.")) };
        let bad = |line, text| raise("error", "ec.c", line, 1, text);
        if named && matches!(curve_name, Term::Atom(_)) && name(vm, curve_name) != "undefined" {
            params.text(c"group", name(vm, curve_name));
            return Ok((params, binary(order).ok_or_else(|| bad(95, "Bad order"))?.len(), true));
        }
        params.bytes(c"generator", binary(point).ok_or_else(|| bad(104, "Bad Generator (Point)"))?);
        let order = binary(order).ok_or_else(|| bad(107, "Bad order"))?;
        params.number(c"order", &order);
        if name(vm, cofactor) == "none" { return Err(bad(110, "Cofactor must be != none")); }
        params.number(c"cofactor", &binary(cofactor).ok_or_else(|| bad(113, "Bad cofactor"))?);
        let [a, b, seed] = elements(coefficients) else { return Err(bad(117, "Bad Prime")) };
        params.number(c"a", &binary(a).ok_or_else(|| bad(120, "Bad a"))?);
        params.number(c"b", &binary(b).ok_or_else(|| bad(123, "Bad b"))?);
        if let Some(seed) = binary(seed) { params.bytes(c"seed", seed); }
        match elements(field) {
            [] => return Err(bad(131, "Bad Field")),
            [kind, p] if name(vm, kind) == "prime_field" => {
                params.text(c"field-type", "prime-field");
                params.number(c"p", &binary(p).ok_or_else(|| bad(138, "Bad p (Prime)"))?);
            }
            [kind, m, basis] if name(vm, kind) == "characteristic_two_field" => {
                params.text(c"field-type", "characteristic-two-field");
                let m = uint(m).filter(|m| *m <= 661).ok_or_else(|| bad(158, "Bad field-bits (M)"))?;
                if name(vm, basis) == "onbasis" { return Err(raise("notsup", "ec.c", 209, 1, "'onbasis' not supported")); }
                let powers: Option<Vec<u32>> = elements(basis).iter().skip(1).map(uint).collect();
                let powers = match (elements(basis).first().map(|a| name(vm, a)), powers) {
                    (Some("tpbasis"), Some(k)) if k.len() == 1 => k,
                    (Some("ppbasis"), Some(k)) if k.len() == 3 => k,
                    _ => return Err(bad(211, "Bad last field")),
                };
                if !powers.windows(2).all(|w| w[0] < w[1]) || powers[0] == 0 || powers[powers.len() - 1] >= m { return Err(bad(193, "bad values (field_bits, k1, k2 or k3)")); }
                let mut polynomial = vec![0u8; m as usize / 8 + 1];
                let last = polynomial.len() - 1;
                for bit in powers.into_iter().chain([0, m]) { polynomial[last - bit as usize / 8] |= 1 << (bit % 8); }
                params.number(c"p", &polynomial);
            }
            _ => return Err(bad(218, "Bad field-type")),
        }
        Ok((params, order.len(), false))
    }

    /// A key of an elliptic curve and the size of the order. The library may not know the name of the curve.
    unsafe fn ec_key(l: &Lib, vm: &Vm, t: &Term, key: &[u8], selection: c_int) -> Result<Option<(Own, usize)>, Fail> {
        for named in [true, false] {
            let (mut params, size, by_name) = curve(vm, t, named)?;
            if selection == PUBLIC { params.bytes(c"pub", key.to_vec()) } else { params.number(c"priv", key) }
            if let Some(key) = l.key_from(c"EC", selection, &params) { return Ok(Some((key, size))); }
            if !by_name { break; }
        }
        Ok(None)
    }

    /// The numbers of `key` under the given names, or None if they are not that many.
    fn numbers(names: &[&'static CStr], key: &Term) -> Option<Params> {
        let (key, mut params) = (items(key)?, Params::default());
        if key.len() != names.len() { return None; }
        for (k, v) in names.iter().zip(&key) { params.number(k, &binary(v)?); }
        Some(params)
    }

    const RSA: [&CStr; 8] = [c"e", c"n", c"d", c"rsa-factor1", c"rsa-factor2", c"rsa-exponent1", c"rsa-exponent2", c"rsa-coefficient1"];

    /// The key of a signature or of RSA encryption. `arg` is the position of the key.
    unsafe fn load_key(l: &Lib, vm: &Vm, algorithm: &str, key: &Term, public: bool, arg: i128) -> Result<Own, Fail> {
        let fail = |private_line, public_line, private: &str| {
            let text = if public { private.replace("private", "public") } else { private.into() };
            Fail::Raise("badarg", "pkey.c", if public { public_line } else { private_line }, arg, text)
        };
        if let Term::Map(_) = key { return Err(fail(526, 718, "Couldn't get engine and/or key id")); }
        let selection = if public { PUBLIC } else { KEYPAIR };
        match algorithm {
            "rsa" => {
                let params = if public { numbers(&RSA[..2], key) } else { numbers(&RSA[..3], key).or_else(|| numbers(&RSA, key)) };
                params.and_then(|p| l.key_from(c"RSA", selection, &p))
                    .ok_or_else(|| fail(538, 730, "Couldn't get RSA private key"))
            }
            "dss" => numbers(&[c"p", c"q", c"g", if public { c"pub" } else { c"priv" }], key).and_then(|p| l.key_from(c"DSA", selection, &p))
                .ok_or_else(|| fail(562, 754, "Couldn't get DSA private key")),
            "ecdsa" => {
                let found = match elements(key) { [c, k] => binary(k).and_then(|k| ec_key(l, vm, c, &k, selection).ok().flatten()), _ => None };
                found.map(|k| k.0).ok_or_else(|| fail(543, 735, "Couldn't get ECDSA private key"))
            }
            "eddsa" => {
                let found = match items(key).as_deref() {
                    Some([k, c]) => {
                        let kind = match name(vm, c) { "ed25519" => Some(c"ED25519"), "ed448" => Some(c"ED448"), _ => None };
                        binary(k).zip(kind).and_then(|(k, kind)| l.raw_key(kind, public, &k))
                    }
                    _ => None,
                };
                found.ok_or_else(|| fail(552, 744, "Couldn't get EDDSA private key"))
            }
            _ => {
                let mut what = if public { c"pub" } else { c"priv" };
                let mut bytes = key;
                if let ([tag, k], false) = (elements(key), public) {
                    match name(vm, tag) {
                        "seed" if algorithm.starts_with("mldsa") && key_type(l, algorithm).is_some() => what = c"seed",
                        "seed" => return Err(raise("badarg", "pkey.c", 584, arg, "Seed key not allowed")),
                        "expandedkey" => {}
                        _ => return Err(raise("badarg", "pkey.c", 588, arg, "Invalid key tuple format")),
                    }
                    bytes = k;
                }
                octet_key(l, algorithm, what, bytes)
            }
        }
    }

    unsafe fn octet_key(l: &Lib, algorithm: &str, what: &'static CStr, bytes: &Term) -> Result<Own, Fail> {
        let kind = KEY_TYPES.iter().find(|k| k.0 == algorithm).map(|k| k.1).filter(|k| l.key_ctx(k).is_some())
            .ok_or_else(|| raise("error", "pkey.c", 648, -1, "Can't create PKEY_CTX from name"))?;
        let mut params = Params::default();
        params.bytes(what, binary(bytes).ok_or_else(|| raise("error", "pkey.c", 653, 1, "Invalid public key"))?);
        l.key_from(kind, if what == c"pub" { PUBLIC } else { KEYPAIR }, &params).ok_or_else(|| raise("error", "pkey.c", 681, -1, "Can't create PKEY fromdata"))
    }

    /// The digest of a signature or of one of its options: None for the algorithms that hash by themselves.
    unsafe fn sign_digest(l: &Lib, vm: &Vm, algorithm: &str, t: &Term, arg: i128) -> Result<Option<(&'static Digest, Own)>, Fail> {
        if algorithm == "eddsa" || name(vm, t) == "none" && (algorithm == "rsa" || key_type(l, algorithm).is_some()) { return Ok(None); }
        let (d, md) = l.digest(vm, t).ok_or_else(|| raise("badarg", "pkey.c", 297, arg, "Bad digest type"))?;
        Ok(Some((d, md.ok_or_else(|| raise("badarg", "pkey.c", 303, arg, "Digest type not supported"))?)))
    }

    /// pkey_sign_nif/5 and pkey_verify_nif/6: (Algorithm, Type, Data | {digest, Digest}, [Signature,] Key, Options).
    unsafe fn sign_verify(l: &Lib, vm: &mut Vm, args: &[Term], verify: bool) -> Result<Term, Fail> {
        let algorithm = name(vm, &args[0]).to_string();
        let (key_arg, opt_arg) = if verify { (4, 5) } else { (3, 4) };
        let md = sign_digest(l, vm, &algorithm, &args[1], 1)?;
        let bad = |line, arg, text| raise("badarg", "pkey.c", line, arg, text);
        let data = match elements(&args[2]) {
            [] => {
                let data = iolist(&args[2]).ok_or_else(|| bad(if md.is_none() { 365 } else { 372 }, 2, "Expected a binary or a list"))?;
                match &md { Some((d, md)) => l.hash(d, md, &data).ok_or_else(|| raise("error", "pkey.c", 386, -1, "Can't create EVP_DigestFinal_ex"))?, None => data }
            }
            [tag, digest] => {
                check(name(vm, tag) == "digest", || bad(350, 2, "Expected 'digest' as head"))?;
                let digest = iolist(digest).ok_or_else(|| bad(352, 2, "Bad 2nd element in list"))?;
                check(md.as_ref().is_none_or(|(_, md)| (l.EVP_MD_get_size)(md.0) as usize == digest.len()), || bad(357, 2, "Bad binary size for the algorithm"))?;
                digest
            }
            _ => return Err(bad(348, 2, "Bad list")),
        };

        // Options
        let (rsa, kind) = (algorithm == "rsa", key_type(l, &algorithm));
        let (mut padding, mut salt, mut mgf1, mut context) = (1, -2, None, None);
        let list = &args[opt_arg as usize];
        check(matches!(list, Term::Nil | Term::Cons(_)), || bad(419, opt_arg, "Expected a list"))?;
        check(matches!(list, Term::Nil) || rsa || kind.is_some(), || bad(438, opt_arg, "Only RSA, ML-DSA and SLH-DSA support Options"))?;
        for option in items(list).unwrap_or_default() {
            let [key, value] = elements(&option) else { return Err(bad(448, opt_arg, "Expects only two-tuples in the list")) };
            match name(vm, key) {
                "rsa_mgf1_md" if rsa => {
                    check(matches!(value, Term::Atom(_)), || bad(452, opt_arg, "Atom expected as argument to option rsa_mgf1_md"))?;
                    mgf1 = sign_digest(l, vm, &algorithm, value, opt_arg)?.map(|m| m.1);
                }
                "rsa_padding" if rsa => padding = match name(vm, value) {
                    "rsa_pkcs1_padding" => 1,
                    "rsa_pkcs1_pss_padding" => { if mgf1.is_none() { mgf1 = md.as_ref().and_then(|m| l.md(m.0)); } 6 }
                    "rsa_x931_padding" => 5,
                    "rsa_no_padding" => 3,
                    _ => return Err(bad(482, opt_arg, "Bad value in option rsa_padding")),
                },
                "rsa_pss_saltlen" if rsa => match value {
                    Term::Int(n) if (-2..=i32::MAX as i64).contains(n) => salt = *n as c_int,
                    _ => return Err(bad(488, opt_arg, "Bad value in option rsa_pss_saltlen")),
                },
                "context_string" if kind.is_some() => {
                    context = Some(binary(value).filter(|b| b.len() <= 255).ok_or_else(|| bad(493, opt_arg, "Bad value in option context_string"))?);
                }
                _ => return Err(bad(498, opt_arg, "Bad option")),
            }
        }
        let signature = if verify { binary(&args[3]).ok_or_else(|| bad(1091, 3, "Expected a binary"))? } else { vec![] };
        let key = load_key(l, vm, &algorithm, &args[key_arg as usize], verify, key_arg)?;

        let error = |line, text| raise("error", "pkey.c", line, -1, text);
        let answer = |vm: &mut Vm, ok: c_int| Term::Atom(vm.intern(if ok == 1 { "true" } else { "false" }));
        if algorithm == "eddsa" {
            let ctx = Own((l.EVP_MD_CTX_new)(), l.EVP_MD_CTX_free);
            if verify {
                check((l.EVP_DigestVerifyInit)(ctx.0, null_mut(), null_mut(), null_mut(), key.0) == 1, || error(1105, "Can't EVP_DigestVerifyInit"))?;
                return Ok(answer(vm, (l.EVP_DigestVerify)(ctx.0, signature.as_ptr(), signature.len(), data.as_ptr(), data.len())));
            }
            check((l.EVP_DigestSignInit)(ctx.0, null_mut(), null_mut(), null_mut(), key.0) == 1, || error(848, "Can't EVP_DigestSignInit"))?;
            return sized(|out, len| (l.EVP_DigestSign)(ctx.0, out, len, data.as_ptr(), data.len())).map(bin).ok_or_else(|| error(850, "Can't EVP_DigestSign"));
        }
        let ctx = l.use_key(&key).ok_or_else(|| error(if verify { 1117 } else { 869 }, "Can't allocate new EVP_PKEY_CTX"))?;
        if let Some(kind) = kind {
            // These sign the message itself: functions of OpenSSL 3.4, as the algorithms.
            let symbol = if verify { c"EVP_PKEY_verify_message_init" } else { c"EVP_PKEY_sign_message_init" };
            let init = dlsym(l.handle, symbol.as_ptr());
            let algorithm = own((l.EVP_SIGNATURE_fetch)(null_mut(), kind.as_ptr(), null()), l.EVP_SIGNATURE_free);
            let mut params = Params::default();
            if let Some(c) = context { params.bytes(c"context-string", c); }
            let ok = !init.is_null() && algorithm.is_some_and(|a| {
                let init = std::mem::transmute::<P, unsafe extern "C" fn(P, P, *const Param) -> c_int>(init);
                init(ctx.0, a.0, params.raw().as_ptr()) == 1
            });
            check(ok, || if verify { error(1127, "Can't EVP_PKEY_verify_message_init") } else { error(879, "Can't EVP_PKEY_sign_message_init") })?;
        } else {
            let init = if verify { (l.EVP_PKEY_verify_init)(ctx.0) } else { (l.EVP_PKEY_sign_init)(ctx.0) };
            check(init == 1, || if verify { error(1136, "Can't EVP_PKEY_verify_init") } else { error(888, "Can't EVP_PKEY_sign_init") })?;
        }
        if let Some((_, md)) = &md {
            check((l.EVP_PKEY_CTX_set_signature_md)(ctx.0, md.0) == 1, || error(if verify { 1141 } else { 894 }, "Can't EVP_PKEY_CTX_set_signature_md"))?;
        }
        if rsa {
            check((l.EVP_PKEY_CTX_set_rsa_padding)(ctx.0, padding) == 1, || error(if verify { 1146 } else { 899 }, "Can't EVP_PKEY_CTX_set_rsa_padding"))?;
            if padding == 6 {
                if let Some(md) = &mgf1 {
                    check((l.EVP_PKEY_CTX_set_rsa_mgf1_md)(ctx.0, md.0) == 1, || error(if verify { 1152 } else { 905 }, "Can't EVP_PKEY_CTX_set_rsa_mgf1_md"))?;
                }
                if salt > -2 {
                    check((l.EVP_PKEY_CTX_set_rsa_pss_saltlen)(ctx.0, salt) == 1, || bad(if verify { 1159 } else { 912 }, opt_arg, "Bad rsa_pss_saltlen"))?;
                }
            }
        }
        if verify { return Ok(answer(vm, (l.EVP_PKEY_verify)(ctx.0, signature.as_ptr(), signature.len(), data.as_ptr(), data.len()))); }
        // The size comes first and fails on its own line.
        let mut len = 0;
        check((l.EVP_PKEY_sign)(ctx.0, null_mut(), &mut len, data.as_ptr(), data.len()) == 1, || error(919, "Can't EVP_PKEY_sign"))?;
        let mut out = vec![0; len];
        check((l.EVP_PKEY_sign)(ctx.0, out.as_mut_ptr(), &mut len, data.as_ptr(), data.len()) == 1, || error(929, "Can't EVP_PKEY_sign"))?;
        out.truncate(len);
        Ok(bin(out))
    }

    /// pkey_crypt_nif(Algorithm, Data, Key, Options, IsPrivate, IsEncrypt)
    unsafe fn pkey_crypt(l: &Lib, vm: &Vm, args: &[Term]) -> Result<Term, Fail> {
        let bad = |line, arg, text| raise("badarg", "pkey.c", line, arg, text);
        let error = |line, text| raise("error", "pkey.c", line, -1, text);
        let algorithm = name(vm, &args[0]);
        check(matches!(algorithm, "rsa" | "dss" | "ecdsa" | "eddsa"), || bad(263, 0, "Bad algorithm"))?;
        let data = binary(&args[1]).ok_or_else(|| bad(1400, 1, "Binary expected"))?;
        let (private, encrypt) = (name(vm, &args[4]) == "true", name(vm, &args[5]) == "true");
        let key = load_key(l, vm, algorithm, &args[2], !private, 2)?;
        let (mut padding, mut mgf1, mut oaep, mut signature, mut label) = (1, None, None, None, vec![]);
        let options = &args[3];
        check(matches!(options, Term::Nil | Term::Cons(_)), || bad(1243, 3, "Expected a list"))?;
        check(matches!(options, Term::Nil) || algorithm == "rsa", || bad(440, 3, "Only RSA supports Options"))?;
        for option in items(options).unwrap_or_default() {
            let [key, value] = elements(&option) else { return Err(bad(1272, 3, "Expect only two-tuples in the list")) };
            let md = |line, text| {
                check(matches!(value, Term::Atom(_)), || bad(line, 3, text))?;
                Ok::<_, Fail>(sign_digest(l, vm, algorithm, value, 3)?.map(|m| m.1))
            };
            match name(vm, key) {
                "rsa_padding" | "rsa_pad" => padding = match name(vm, value) {
                    "rsa_pkcs1_padding" => 1,
                    "rsa_pkcs1_oaep_padding" => 4,
                    "rsa_x931_padding" => 5,
                    "rsa_no_padding" => 3,
                    _ => return Err(bad(1297, 3, "Bad padding type in option rsa_padding")),
                },
                "signature_md" => signature = md(1301, "Atom expected as argument to option signature_md")?,
                "rsa_mgf1_md" => mgf1 = md(1312, "Atom expected as argument to option rsa_mgf1_md")?,
                "rsa_oaep_md" if !matches!(value, Term::Atom(_)) => return Err(raise("notsup", "pkey.c", 1334, 3, "Atom expected as argument to option rsa_oaep_md")),
                "rsa_oaep_md" => oaep = md(0, "")?,
                "rsa_oaep_label" => label = binary(value).ok_or_else(|| bad(1326, 3, "Binary expected for option rsa_oaep_label"))?,
                _ => return Err(bad(1345, 3, "Unknown option")),
            }
        }
        let ctx = l.use_key(&key).ok_or_else(|| error(1423, "Can't allocate new EVP_PKEY_CTX"))?;
        let (init, work): (_, unsafe extern "C" fn(P, *mut u8, *mut usize, B, usize) -> c_int) = match (private, encrypt) {
            (true, true) => ((l.EVP_PKEY_sign_init)(ctx.0), l.EVP_PKEY_sign),
            (true, false) => ((l.EVP_PKEY_decrypt_init)(ctx.0), l.EVP_PKEY_decrypt),
            (false, true) => ((l.EVP_PKEY_encrypt_init)(ctx.0), l.EVP_PKEY_encrypt),
            (false, false) => ((l.EVP_PKEY_verify_recover_init)(ctx.0), l.EVP_PKEY_verify_recover),
        };
        check(init == 1, || raise("notsup", "pkey.c", 1439, -1, "Can't initiate encrypt/decrypt"))?;
        if algorithm == "rsa" {
            if let Some(md) = &signature { check((l.EVP_PKEY_CTX_set_signature_md)(ctx.0, md.0) == 1, || error(1445, "Can't EVP_PKEY_CTX_set_signature_md"))?; }
            check((l.EVP_PKEY_CTX_set_rsa_padding)(ctx.0, padding) == 1, || error(1468, "Couldn't set rsa padding"))?;
            if padding == 4 {
                if let Some(md) = &oaep { check((l.EVP_PKEY_CTX_set_rsa_oaep_md)(ctx.0, md.0) == 1, || error(1474, "Couldn't EVP_PKEY_CTX_set_rsa_oaep_md"))?; }
                if let Some(md) = &mgf1 { check((l.EVP_PKEY_CTX_set_rsa_mgf1_md)(ctx.0, md.0) == 1, || error(1479, "Couldn't EVP_PKEY_CTX_set_rsa_mgf1_md"))?; }
                if !label.is_empty() {
                    // The context keeps the label and frees it.
                    let copy = (l.CRYPTO_malloc)(label.len(), c"".as_ptr(), 0);
                    check(!copy.is_null(), || error(1493, "Couldn't set RSA oaep label"))?;
                    std::ptr::copy_nonoverlapping(label.as_ptr(), copy.cast(), label.len());
                    check((l.EVP_PKEY_CTX_set0_rsa_oaep_label)(ctx.0, copy, label.len() as c_int) == 1, || error(1493, "Couldn't set RSA oaep label"))?;
                }
            }
        }
        let mut len = 0;
        check(work(ctx.0, null_mut(), &mut len, data.as_ptr(), data.len()) == 1, || error(1513, "Couldn't get size of result"))?;
        let mut out = vec![0; len.max(1)];
        check(work(ctx.0, out.as_mut_ptr(), &mut len, data.as_ptr(), data.len()) == 1, || error(1532, "Couldn't get the result"))?;
        out.truncate(len);
        Ok(bin(out))
    }

    /// true | false | undefined | [{encrypt, Flag}, {padding, Kind}]
    fn stream_options(vm: &Vm, t: &Term, arg: i128) -> Result<(c_int, String), Fail> {
        let bad = |line, text: &str| raise("badarg", "api_ng.c", line, arg, text);
        let flag = |t: &Term| match name(vm, t) { "true" => Some(1), "false" => Some(0), "undefined" => Some(-1), _ => None };
        if let Some(f) = flag(t) { return Ok((f, "undefined".into())); }
        let (mut encrypt, mut padding) = (None, None);
        for option in items(t).ok_or_else(|| bad(122, "Options are not a boolean or a proper list"))? {
            let [key, value] = elements(&option) else { return Err(bad(141, "Options must be a property list!")) };
            match name(vm, key) {
                "encrypt" => {
                    check(encrypt.is_none(), || bad(146, "'encrypt' option is present more than once!"))?;
                    encrypt = Some(flag(value).ok_or_else(|| bad(154, "The 'encrypt' option must be a boolean!"))?);
                }
                "padding" => {
                    check(padding.is_none(), || bad(159, "The 'padding' option is present more than once!"))?;
                    let kind = name(vm, value);
                    check(matches!(kind, "undefined" | "none" | "zero" | "random" | "pkcs_padding"), || bad(170, "Bad 'padding' option value"))?;
                    padding = Some(kind.to_string());
                }
                other => {
                    let text: String = format!("Bad tag in option: {}", if other.is_empty() { crate::kylix_bif::format_term(key, &vm.atoms) } else { other.into() }).chars().take(63).collect();
                    return Err(bad(176, &text));
                }
            }
        }
        Ok((encrypt.unwrap_or(1), padding.unwrap_or("undefined".into())))
    }

    /// Finds the cipher for this size of key, or says what is wrong.
    fn find_cipher(vm: &Vm, t: &Term, key: usize) -> Result<&'static Cipher, bool> {
        let same = || CIPHERS.iter().filter(|c| c.0 == name(vm, t));
        same().find(|c| c.2 == 0 || c.2 == key).ok_or(same().next().is_some())
    }

    unsafe fn stream_new(l: &Lib, vm: &Vm, cipher: &Term, key: &Term, iv: &Term, options: &Term, opt_arg: i128) -> Result<Stream, Fail> {
        let bad = |line, arg, text| raise("badarg", "api_ng.c", line, arg, text);
        let error = |line, arg, text| raise("error", "api_ng.c", line, arg, text);
        let (encrypt, padding) = stream_options(vm, options, opt_arg)?;
        let key = iolist(key).ok_or_else(|| bad(230, 1, "Bad key"))?;
        check(matches!(cipher, Term::Atom(_)), || bad(237, 0, "Cipher id is not an atom"))?;
        let c = find_cipher(vm, cipher, key.len()).map_err(|known| if known { bad(246, 1, "Bad key size") } else { bad(244, 0, "Unknown cipher") })?;
        check(c.3 == Plain, || bad(252, 0, "Missing arguments for this cipher"))?;
        let cipher = l.cipher(c).ok_or_else(|| raise("notsup", "api_ng.c", 286, 0, "Cipher not supported in this libcrypto version"))?;
        check(name(vm, iv) != "undefined", || raise("notsup", "api_ng.c", 295, -1, "Dynamic IV is not supported since OTP 27.0"))?;
        let size = (l.EVP_CIPHER_get_iv_length)(cipher.0) as usize;
        let iv = if size > 0 { iolist(iv).ok_or_else(|| bad(303, 2, "Bad iv type"))? } else { vec![] };
        check(iv.len() == size, || bad(309, 2, "Bad iv size"))?;
        let ctx = own((l.EVP_CIPHER_CTX_new)(), l.EVP_CIPHER_CTX_free).ok_or_else(|| error(350, -1, "Can't allocate context"))?;
        check((l.EVP_CipherInit_ex)(ctx.0, cipher.0, null_mut(), null(), null(), encrypt) == 1, || error(356, -1, "Can't initialize context, step 1"))?;
        check((l.EVP_CIPHER_CTX_set_key_length)(ctx.0, key.len() as c_int) == 1, || error(362, 1, "Can't initialize context, key_length"))?;
        if c.0 == "rc2_cbc" { check((l.EVP_CIPHER_CTX_ctrl)(ctx.0, 3, key.len() as c_int * 8, null_mut()) == 1, || bad(373, 1, "ctrl rc2_cbc key"))?; }
        let vector = if size > 0 { iv.as_ptr() } else { null() };
        check((l.EVP_CipherInit_ex)(ctx.0, null_mut(), null_mut(), key.as_ptr(), vector, -1) == 1,
              || if size > 0 { error(389, -1, "Can't initialize key or iv") } else { bad(382, 1, "Can't initialize key") })?;
        if padding != "pkcs_padding" { (l.EVP_CIPHER_CTX_set_padding)(ctx.0, 0); }
        Ok(Stream { ctx, encrypt, padding, size: 0, padded: -1 })
    }

    unsafe fn stream_update(l: &Lib, s: &mut Stream, data: &[u8]) -> Result<Vec<u8>, Fail> {
        s.size += data.len();
        let mut out = vec![0; data.len() + (l.EVP_CIPHER_CTX_get_block_size)(s.ctx.0) as usize];
        let mut len = 0;
        check((l.EVP_CipherUpdate)(s.ctx.0, out.as_mut_ptr(), &mut len, data.as_ptr(), data.len() as c_int) == 1, || raise("error", "api_ng.c", 475, -1, "Can't update"))?;
        out.truncate(len as usize);
        Ok(out)
    }

    unsafe fn stream_final(l: &Lib, s: &mut Stream) -> Result<Vec<u8>, Fail> {
        let block = (l.EVP_CIPHER_CTX_get_block_size)(s.ctx.0) as usize;
        let missing = (block - s.size % block) % block;
        let error = |line, text| raise("error", "api_ng.c", line, -1, text);
        let mut out = vec![0; 2 * block];
        let (mut offset, mut len) = (0, 0);
        if s.encrypt != 0 {
            s.padded = if s.padding == "pkcs_padding" && missing == 0 { block } else { missing } as i128;
            if missing > 0 && matches!(&s.padding[..], "zero" | "random") {
                let fill = if s.padding == "zero" { vec![0; missing] } else { l.random(missing).unwrap_or(vec![0; missing]) };
                check((l.EVP_CipherUpdate)(s.ctx.0, out.as_mut_ptr(), &mut offset, fill.as_ptr(), missing as c_int) == 1, || error(576, "Can't pad"))?;
            }
        }
        if s.padding != "undefined" {
            let ok = (l.EVP_CipherFinal_ex)(s.ctx.0, out.as_mut_ptr().add(offset as usize), &mut len) == 1;
            check(ok, || match &s.padding[..] {
                _ if s.encrypt == 0 => error(636, "Can't finalize"),
                "none" => error(608, "Padding 'none' but unfilled last block"),
                "pkcs_padding" => error(610, "Can't finalize"),
                _ => error(612, "Padding failed"),
            })?;
        }
        out.truncate((offset + len) as usize);
        Ok(out)
    }

    /// aead_cipher_nif/7, where the tag is apart, and aead_cipher_nif/4, where it ends the encrypted text.
    #[allow(clippy::too_many_arguments)]
    unsafe fn aead(l: &Lib, vm: &mut Vm, ctx: &Own, c: &Cipher, key: &[u8], iv: &[u8], data: &[u8], aad: &[u8], mut tag: Vec<u8>, encrypt: bool, apart: bool) -> Result<Term, Fail> {
        let bad = |line, arg, text| raise("badarg", "aead.c", line, arg, text);
        let error = |line, text| raise("error", "aead.c", line, -1, text);
        let mut len = 0;
        let tag_len = tag.len() as c_int;
        check((l.EVP_CIPHER_CTX_ctrl)(ctx.0, 0x9, iv.len() as c_int, null_mut()) == 1, || bad(281, 2, "Bad IV length"))?;
        if c.3 == Ccm {
            check((l.EVP_CIPHER_CTX_ctrl)(ctx.0, 0x11, tag_len, if encrypt { null_mut() } else { tag.as_mut_ptr() }) == 1, || bad(286, 5, "Can't set tag"))?;
            check((l.EVP_CipherInit_ex)(ctx.0, null_mut(), null_mut(), key.as_ptr(), iv.as_ptr(), -1) == 1, || error(288, "Can't set key or iv"))?;
            check((l.EVP_CipherUpdate)(ctx.0, null_mut(), &mut len, null(), data.len() as c_int) == 1, || error(290, "Can't set text size"))?;
        } else {
            check((l.EVP_CipherInit_ex)(ctx.0, null_mut(), null_mut(), key.as_ptr(), iv.as_ptr(), -1) == 1, || error(296, "Can't set key and iv"))?;
        }
        check((l.EVP_CipherUpdate)(ctx.0, null_mut(), &mut len, aad.as_ptr(), aad.len() as c_int) == 1, || bad(301, 4, "Can't set AAD"))?;
        // Room for the tag, and for what a block cipher may write at the end.
        let mut out = vec![0; data.len() + tag.len() + 32];
        let done = (l.EVP_CipherUpdate)(ctx.0, out.as_mut_ptr(), &mut len, data.as_ptr(), data.len() as c_int) == 1;
        if !encrypt {
            let mut rest = 0;
            let good = done && (c.3 == Ccm || (l.EVP_CIPHER_CTX_ctrl)(ctx.0, 0x11, tag_len, tag.as_mut_ptr()) == 1
                && (l.EVP_CipherFinal_ex)(ctx.0, out.as_mut_ptr().add(len as usize), &mut rest) == 1);
            out.truncate(data.len());
            return Ok(if good { bin(out) } else { Term::Atom(vm.intern("error")) });
        }
        check(done, || bad(315, 3, "Can't set in-text"))?;
        check((l.EVP_CipherFinal_ex)(ctx.0, out.as_mut_ptr().add(len as usize), &mut len) == 1, || error(if apart { 326 } else { 338 }, "Encrypt error"))?;
        check((l.EVP_CIPHER_CTX_ctrl)(ctx.0, 0x10, tag_len, tag.as_mut_ptr()) == 1, || error(if apart { 332 } else { 342 }, "Can't get Tag"))?;
        out.truncate(data.len());
        if apart { return Ok(Term::tuple(vec![bin(out), bin(tag)])); }
        out.extend(tag);
        Ok(bin(out))
    }

    unsafe fn aead_ctx(l: &Lib, c: &'static Cipher, key: &[u8], encrypt: c_int) -> Option<Own> {
        let cipher = l.cipher(c)?;
        let ctx = own((l.EVP_CIPHER_CTX_new)(), l.EVP_CIPHER_CTX_free)?;
        let ok = (l.EVP_CipherInit_ex)(ctx.0, cipher.0, null_mut(), null(), null(), encrypt) == 1 && (l.EVP_CIPHER_CTX_set_key_length)(ctx.0, key.len() as c_int) == 1;
        ok.then_some(ctx)
    }

    /// What mac_nif/4 and mac_init_nif/3 share: the name of the algorithm in the library and that of its digest or cipher.
    unsafe fn mac_kind(l: &Lib, vm: &Vm, args: &[Term], key: &[u8], init: bool) -> Result<(&'static CStr, Option<&'static CStr>), Fail> {
        let bad = |lines: (i128, i128), arg, text| raise("badarg", "mac.c", if init { lines.1 } else { lines.0 }, arg, text);
        match name(vm, &args[0]) {
            "hmac" => match l.digest(vm, &args[1]) {
                Some((d, _)) => Ok((c"HMAC", Some(d.1))),
                None => Err(bad((281, 633), 1, "Bad digest algorithm for HMAC")),
            },
            "cmac" => {
                let c = find_cipher(vm, &args[1], key.len()).map_err(|known| if known { bad((334, 676), 2, "Bad key size") } else { bad((331, 673), 1, "Unknown cipher") })?;
                check(l.cipher(c).is_some(), || raise("notsup", "mac.c", if init { 688 } else { 346 }, 1, "Unsupported cipher algorithm"))?;
                Ok((c"CMAC", Some(c.1)))
            }
            "poly1305" => { check(key.len() == 32, || bad((253, 605), 2, "Bad key length"))?; Ok((c"POLY1305", None)) }
            _ => Err(bad((251, 603), 0, "Unknown mac algorithm")),
        }
    }

    unsafe fn run(l: &'static Lib, vm: &mut Vm, function: &str, args: &[Term]) -> Result<Term, Fail> {
        let atom = |vm: &mut Vm, s: &str| Term::Atom(vm.intern(s));
        let atoms = |vm: &mut Vm, names: Vec<&str>| Term::list(names.into_iter().map(|n| Term::Atom(vm.intern(n))).collect());
        let undefined = |vm: &Vm, t: &Term| name(vm, t) == "undefined";
        let version = || CStr::from_ptr((l.OpenSSL_version)(0)).to_string_lossy().into_owned();
        Ok(match function {
            // What there is
            "hash_algorithms" => atoms(vm, DIGESTS.iter().filter(|d| l.md(d).is_some()).map(|d| d.0).collect()),
            "cipher_algorithms" => atoms(vm, CIPHERS.iter().filter(|c| l.cipher(c).is_some()).map(|c| c.0).collect()),
            "mac_algorithms" => atoms(vm, vec!["cmac", "hmac", "poly1305"]),
            "kem_algorithms_nif" => atoms(vm, KEY_TYPES[KEMS].iter().filter(|k| l.key_ctx(k.1).is_some()).map(|k| k.0).collect()),
            "pubkey_algorithms" => {
                let types = KEY_TYPES[..SIGNATURES].iter().filter(|k| l.key_ctx(k.1).is_some()).map(|k| k.0);
                atoms(vm, types.chain(["rsa", "dss", "dh", "ec_gf2m", "ecdsa", "ecdh", "eddsa", "eddh", "srp"]).collect())
            }
            "curve_algorithms" => {
                let known = |c: &&str| {
                    let full = match *c {
                        "secp192r1" => "prime192v1".into(),
                        "secp256r1" => "prime256v1".into(),
                        "ipsec3" => "Oakley-EC2N-3".into(),
                        "ipsec4" => "Oakley-EC2N-4".into(),
                        c if c.starts_with("wtls") => format!("wap-wsg-idm-ecid-{c}"),
                        c => c.to_string(),
                    };
                    own((l.EC_GROUP_new_by_curve_name)((l.OBJ_txt2nid)(format!("{full}\0").as_ptr().cast())), l.EC_GROUP_free).is_some()
                };
                atoms(vm, CURVES.split_whitespace().filter(known).chain(["ed25519", "ed448", "x25519", "x448"]).collect())
            }
            "rsa_opts_algorithms" => atoms(vm, vec!["rsa_pkcs1_pss_padding", "rsa_pss_saltlen", "rsa_mgf1_md", "rsa_pkcs1_oaep_padding", "rsa_oaep_label",
                                                    "rsa_oaep_md", "signature_md", "rsa_pkcs1_padding", "rsa_x931_padding", "rsa_no_padding"]),
            "engine_get_all_methods_nif" => Term::Nil,
            "info_fips" => atom(vm, "not_supported"),
            "enable_fips_mode_nif" => match name(vm, &args[0]) { "true" => atom(vm, "false"), "false" => atom(vm, "true"), _ => return Err(Badarg) },
            "info_lib" => Term::list(vec![Term::tuple(vec![bin(b"OpenSSL".to_vec()), Term::int((l.OpenSSL_version_num)() as i128), bin(version().into())])]),
            "info_nif" => {
                let fips = (l.OSSL_PROVIDER_available)(null_mut(), c"fips".as_ptr()) == 1;
                let pairs = vec![
                    ("compile_type", atom(vm, "normal")), ("link_type", atom(vm, "dynamic")), ("fips_provider_available", atom(vm, if fips { "true" } else { "false" })),
                    ("cryptolib_version_compiled", Term::string(&version())), ("cryptolib_version_linked", Term::string(&version())),
                ];
                map(vm, pairs)
            }
            "hash_info_nif" => {
                let md = l.digest(vm, &args[0]).ok_or(Badarg)?.1.ok_or(Notsup)?.0;
                let n = |n| Term::int(n as i128);
                map(vm, vec![("size", n((l.EVP_MD_get_size)(md))), ("block_size", n((l.EVP_MD_get_block_size)(md))), ("type", n((l.EVP_MD_get_type)(md)))])
            }
            "cipher_info_nif" => {
                let c = CIPHERS.iter().find(|c| c.0 == name(vm, &args[0])).ok_or(Badarg)?;
                let cipher = l.cipher(c).ok_or(Notsup)?.0;
                let mode = match (l.EVP_CIPHER_get_mode)(cipher) & 0xF0007 {
                    0 => "stream_cipher", 1 => "ecb_mode", 2 => "cbc_mode", 3 => "cfb_mode", 4 => "ofb_mode", 5 => "ctr_mode", 6 => "gcm_mode", 7 => "ccm_mode", _ => "undefined",
                };
                let n = |n| Term::int(n as i128);
                let kind = match (l.EVP_CIPHER_get_type)(cipher) { 0 => atom(vm, "undefined"), t => n(t) };
                let aead = (l.EVP_CIPHER_get_flags)(cipher) & 0x200000 != 0;
                let pairs = vec![
                    ("type", kind), ("mode", atom(vm, mode)), ("prop_aead", atom(vm, if aead { "true" } else { "false" })), ("key_length", n((l.EVP_CIPHER_get_key_length)(cipher))),
                    ("iv_length", n((l.EVP_CIPHER_get_iv_length)(cipher))), ("block_size", n((l.EVP_CIPHER_get_block_size)(cipher))),
                ];
                map(vm, pairs)
            }

            // Digests
            "hash_nif" => {
                let (d, md) = l.digest(vm, &args[0]).ok_or_else(|| raise("badarg", "hash.c", 119, 0, "Bad digest type"))?;
                let md = md.ok_or_else(|| raise("notsup", "hash.c", 123, 0, "Digest type not supported in this cryptolib"))?;
                let data = match &args[1] {
                    Term::Bin(b) => Data::new(vec![b.clone()]),
                    list => iolist(list).and_then(|v| Data::new(vec![BinVal::from_bytes(v)])),
                };
                let mut data = data.ok_or_else(|| raise("badarg", "hash.c", 126, 1, "Not iolist"))?;
                let failed = || raise("error", "hash.c", 166, -1, "Low-level call failed");
                if data.left < MUCH { bin(l.hash(d, &md, &data.take(MUCH)).ok_or_else(failed)?) } else {
                    let ctx = own((l.EVP_MD_CTX_new)(), l.EVP_MD_CTX_free).filter(|ctx| (l.EVP_DigestInit_ex)(ctx.0, md.0, null_mut()) == 1).ok_or_else(failed)?;
                    let size = if d.2 > 0 { d.2 } else { (l.EVP_MD_get_size)(md.0) as usize };
                    hash_on(vm, l, ctx, d.2, size, data)
                }
            }
            "hash_init_nif" => {
                let (d, md) = l.digest(vm, &args[0]).ok_or_else(|| raise("badarg", "hash.c", 183, 0, "Bad digest type"))?;
                let md = md.ok_or_else(|| raise("notsup", "hash.c", 188, 0, "Unsupported digest type"))?;
                let ctx = Own((l.EVP_MD_CTX_new)(), l.EVP_MD_CTX_free);
                check((l.EVP_DigestInit_ex)(ctx.0, md.0, null_mut()) == 1, || raise("error", "hash.c", 195, -1, "Low-level call EVP_DigestInit failed"))?;
                let size = if d.2 > 0 { d.2 } else { (l.EVP_MD_get_size)(md.0) as usize };
                vm.make_handle(Resource::Crypto(State::Hash(ctx, d.2, size)))
            }
            // The old states stay valid.
            "hash_update_nif" | "hash_final_nif" | "hash_final_xof_nif" => {
                let bits = if function == "hash_final_xof_nif" { Some(uint(&args[1]).ok_or_else(|| raise("badarg", "hash.c", 604, 1, "Bad len"))?) } else { None };
                let line = match function { "hash_update_nif" => 227, "hash_final_nif" => 261, _ => 579 };
                let Some(State::Hash(old, extensible, size)) = state(&args[0]) else { return Err(raise("badarg", "hash.c", line, 0, "Bad state")) };
                let ctx = Own((l.EVP_MD_CTX_new)(), l.EVP_MD_CTX_free);
                check((l.EVP_MD_CTX_copy)(ctx.0, old.0) == 1, || raise("error", "hash.c", 237, -1, "Low-level call EVP_MD_CTX_copy failed"))?;
                if function != "hash_update_nif" {
                    let out = match bits { Some(n) => l.hash_final(ctx, 1, n as usize / 8), None => l.hash_final(ctx, *extensible, *size) };
                    return out.map(bin).ok_or_else(|| raise("error", "hash.c", 591, -1, "Low-level call EVP_DigestFinalXOF failed"));
                }
                let data = iolist(&args[1]).ok_or_else(|| raise("badarg", "hash.c", 230, 1, "Not iolist"))?;
                check((l.EVP_DigestUpdate)(ctx.0, data.as_ptr(), data.len()) == 1, || raise("error", "hash.c", 239, -1, "Low-level call EVP_DigestUpdate failed"))?;
                vm.make_handle(Resource::Crypto(State::Hash(ctx, *extensible, *size)))
            }
            "pbkdf2_hmac_nif" => {
                let bad = |line, arg, text| raise("badarg", "pbkdf2_hmac.c", line, arg, text);
                let number = |t: &Term, lines: (i128, i128), arg| match t {
                    Term::Int(n) if (1..=i32::MAX as i64).contains(n) => Ok(*n as c_int),
                    Term::Int(0) => Err(bad(lines.1, arg, "Must be > 0")),
                    Term::Int(n) if *n > 0 => Err(bad(if arg == 3 { 56 } else { 61 }, arg, "Must be <= INT_MAX")),
                    _ => Err(bad(lines.0, arg, "Not integer")),
                };
                let rounds = number(&args[3], (85, 87), 3)?;
                let len = number(&args[4], (90, 92), 4)?;
                let (d, md) = l.digest(vm, &args[0]).ok_or_else(|| bad(36, 0, "Bad digest type"))?;
                let md = md.ok_or_else(|| bad(38, 0, "md.p is not NULL"))?;
                check(d.3, || bad(40, 0, "Not eligible digest type"))?;
                let pass = binary(&args[1]).ok_or_else(|| bad(43, 1, "Not binary"))?;
                let salt = binary(&args[2]).ok_or_else(|| bad(48, 2, "Not binary"))?;
                aside(vm, one, move || {
                    let (mut out, md) = (vec![0; len as usize], md);
                    let ok = unsafe { (l.PKCS5_PBKDF2_HMAC)(pass.as_ptr(), pass.len() as c_int, salt.as_ptr(), salt.len() as c_int, rounds, md.0, len, out.as_mut_ptr()) };
                    check(ok == 1, || raise("error", "pbkdf2_hmac.c", 71, -1, "Low-level call failed"))?;
                    Ok(vec![out])
                })
            }

            // Message authentication
            "mac_nif" => {
                let text = iolist(&args[3]).ok_or_else(|| raise("badarg", "mac.c", 193, 3, "Bad text"))?;
                let key = iolist(&args[2]).ok_or_else(|| raise("badarg", "mac.c", 238, 2, "Bad key"))?;
                let (kind, sub) = mac_kind(l, vm, args, &key, false)?;
                let (mut out, mut len) = (vec![0; 128], 0);
                let done = (l.EVP_Q_mac)(null_mut(), kind.as_ptr(), null(), sub.map_or(null(), |s| s.as_ptr()), null(), key.as_ptr(), key.len(),
                                         text.as_ptr(), text.len(), out.as_mut_ptr(), out.len(), &mut len);
                check(!done.is_null(), || raise("error", "mac.c", 405, -1, "Couldn't get mac"))?;
                out.truncate(len);
                bin(out)
            }
            "mac_init_nif" => {
                let key = iolist(&args[2]).ok_or_else(|| raise("badarg", "mac.c", 596, 2, "Bad key"))?;
                let (kind, sub) = mac_kind(l, vm, args, &key, true)?;
                let mut params = Params::default();
                if let Some(s) = sub { params.text(if kind == c"CMAC" { c"cipher" } else { c"digest" }, s.to_str().unwrap()); }
                let mac = own((l.EVP_MAC_fetch)(null_mut(), kind.as_ptr(), null()), l.EVP_MAC_free).ok_or_else(|| raise("notsup", "mac.c", 732, 0, "Unsupported mac algorithm"))?;
                let ctx = own((l.EVP_MAC_CTX_new)(mac.0), l.EVP_MAC_CTX_free).ok_or_else(|| raise("error", "mac.c", 747, -1, "Can't create EVP_MAC_CTX"))?;
                check((l.EVP_MAC_init)(ctx.0, key.as_ptr(), key.len(), params.raw().as_ptr()) == 1, || raise("error", "mac.c", 750, -1, "Can't initialize EVP_MAC_CTX"))?;
                vm.make_handle(Resource::Crypto(State::Mac(ctx)))
            }
            "mac_update_nif" => {
                let text = iolist(&args[1]).ok_or_else(|| raise("badarg", "mac.c", 807, 1, "Bad text"))?;
                let Some(State::Mac(ctx)) = state(&args[0]) else { return Err(raise("badarg", "mac.c", 830, 0, "Bad ref")) };
                check((l.EVP_MAC_update)(ctx.0, text.as_ptr(), text.len()) == 1, || raise("error", "mac.c", 840, -1, "mac update"))?;
                args[0].clone()
            }
            "mac_final_nif" => {
                let Some(State::Mac(ctx)) = state(&args[0]) else { return Err(raise("badarg", "mac.c", 860, 0, "Bad ref")) };
                bin(sized(|out, len| (l.EVP_MAC_final)(ctx.0, out, len, if out.is_null() { 0 } else { *len })).ok_or_else(|| raise("error", "mac.c", 879, -1, "Signing"))?)
            }

            // Ciphers
            "ng_crypto_init_nif" => match (&args[0], state(&args[0])) {
                (Term::Atom(_), _) => {
                    let stream = stream_new(l, vm, &args[0], &args[1], &args[2], &args[3], 3)?;
                    vm.make_handle(Resource::Crypto(State::Cipher(RefCell::new(stream))))
                }
                (_, Some(State::Cipher(s))) => {
                    let mut s = s.borrow_mut();
                    s.encrypt = match name(vm, &args[3]) { "true" => 1, "false" => 0, _ => return Err(raise("badarg", "api_ng.c", 695, 3, "Expected true or false")) };
                    check((l.EVP_CipherInit_ex)(s.ctx.0, null_mut(), null_mut(), null(), null(), s.encrypt) == 1, || raise("error", "api_ng.c", 701, -1, "Can't initialize encflag"))?;
                    args[0].clone()
                }
                _ => return Err(raise("badarg", "api_ng.c", 707, 0, "Expected cipher name atom")),
            },
            "ng_crypto_update_nif" => {
                let data = iolist(&args[1]).ok_or_else(|| raise("badarg", "api_ng.c", 745, 1, "expected binary"))?;
                let Some(State::Cipher(s)) = state(&args[0]) else { return Err(raise("badarg", "api_ng.c", 729, 0, "Bad State")) };
                bin(stream_update(l, &mut s.borrow_mut(), &data)?)
            }
            "ng_crypto_final_nif" => {
                let Some(State::Cipher(s)) = state(&args[0]) else { return Err(raise("badarg", "api_ng.c", 771, 0, "Bad State")) };
                bin(stream_final(l, &mut s.borrow_mut())?)
            }
            "ng_crypto_get_data_nif" => {
                let Some(State::Cipher(s)) = state(&args[0]) else { return Err(raise("badarg", "api_ng.c", 882, 0, "Bad State")) };
                let s = s.borrow();
                let pairs = vec![
                    ("size", Term::int(s.size as i128)), ("padding_size", Term::int(s.padded)), ("padding_type", atom(vm, &s.padding)),
                    ("encrypt", atom(vm, if s.encrypt != 0 { "true" } else { "false" })),
                ];
                map(vm, pairs)
            }
            "ng_crypto_one_time_nif" => {
                let data = iolist(&args[3]).ok_or_else(|| raise("badarg", "api_ng.c", 851, 3, "expected binary as data"))?;
                let mut stream = stream_new(l, vm, &args[0], &args[1], &args[2], &args[4], 4)?;
                let mut out = stream_update(l, &mut stream, &data)?;
                out.extend(stream_final(l, &mut stream)?);
                bin(out)
            }
            "aead_cipher_nif" if args.len() == 7 => {
                let bad = |line, arg, text| raise("badarg", "aead.c", line, arg, text);
                let encrypt = match name(vm, &args[6]) { "true" => true, "false" => false, _ => return Err(bad(180, 6, "Bad enc flag")) };
                check(matches!(args[0], Term::Atom(_)), || bad(187, 0, "non-atom cipher type"))?;
                let key = iolist(&args[1]).ok_or_else(|| bad(189, 1, "non-binary key"))?;
                let iv = iolist(&args[2]).ok_or_else(|| bad(191, 2, "non-binary iv"))?;
                let data = iolist(&args[3]).ok_or_else(|| bad(193, 3, "non-binary text"))?;
                let aad = iolist(&args[4]).ok_or_else(|| bad(197, 4, "non-binary AAD"))?;
                let tag = if encrypt {
                    let len = uint(&args[5]).ok_or_else(|| bad(201, 5, "Bad Tag length"))?;
                    check(len <= i32::MAX as u32, || bad(215, 5, "binary too long"))?;
                    // No tag is longer: the library refuses the length.
                    vec![0; len as usize]
                } else { iolist(&args[5]).ok_or_else(|| bad(205, 5, "non-binary Tag"))? };
                let c = find_cipher(vm, &args[0], key.len()).map_err(|_| bad(218, 0, "Unknown cipher or invalid key size"))?;
                check(c.3 != Plain, || bad(222, 0, "Not aead cipher"))?;
                let ctx = aead_ctx(l, c, &key, encrypt as c_int).ok_or_else(|| raise("notsup", "aead.c", 232, 0, "The cipher is not supported in this libcrypto version"))?;
                aead(l, vm, &ctx, c, &key, &iv, &data, &aad, tag, encrypt, true)?
            }
            "aead_cipher_init_nif" => {
                let bad = |line, arg, text| raise("badarg", "aead.c", line, arg, text);
                let encrypt = match name(vm, &args[3]) { "true" => true, "false" => false, _ => return Err(bad(95, 3, "Bad enc flag")) };
                check(matches!(args[0], Term::Atom(_)), || bad(102, 0, "non-atom cipher type"))?;
                let key = binary(&args[1]).ok_or_else(|| bad(105, 1, "non-binary key"))?;
                let tag = uint(&args[2]).ok_or_else(|| bad(109, 2, "Bad Tag length"))?;
                check(tag <= i32::MAX as u32, || bad(113, 1, "key or tag too long"))?;
                let c = find_cipher(vm, &args[0], key.len()).map_err(|_| bad(116, 0, "Unknown cipher or invalid key size"))?;
                check(c.3 != Plain, || bad(120, 0, "Not aead cipher"))?;
                let ctx = aead_ctx(l, c, &key, encrypt as c_int).ok_or_else(|| raise("notsup", "aead.c", 131, 0, "The cipher is not supported in this libcrypto version"))?;
                vm.make_handle(Resource::Crypto(State::Aead(ctx, c, key, tag as usize, encrypt)))
            }
            "aead_cipher_nif" => {
                let bad = |line, arg, text| raise("badarg", "aead.c", line, arg, text);
                let Some(State::Aead(ctx, c, key, tag_len, encrypt)) = state(&args[0]) else { return Err(bad(244, 0, "Bad State")) };
                let iv = iolist(&args[1]).ok_or_else(|| bad(249, 1, "non-binary iv"))?;
                let mut data = iolist(&args[2]).ok_or_else(|| bad(251, 2, "non-binary text"))?;
                let aad = iolist(&args[3]).ok_or_else(|| bad(256, 3, "non-binary AAD"))?;
                let tag = if *encrypt { vec![0; *tag_len] } else {
                    let end = data.len().checked_sub(*tag_len).ok_or_else(|| raise("error", "aead.c", 270, -1, "Bad in data"))?;
                    data.split_off(end)
                };
                aead(l, vm, ctx, c, key, &iv, &data, &aad, tag, *encrypt, false)?
            }

            // Public keys
            "pkey_sign_nif" | "pkey_sign_heavy_nif" => sign_verify(l, vm, args, false)?,
            "pkey_verify_nif" => sign_verify(l, vm, args, true)?,
            "pkey_crypt_nif" => pkey_crypt(l, vm, args)?,
            "privkey_to_pubkey_nif" => {
                let algorithm = name(vm, &args[0]).to_string();
                check(matches!(&algorithm[..], "rsa" | "dss" | "ecdsa" | "eddsa"), || raise("badarg", "pkey.c", 263, 0, "Bad algorithm"))?;
                let key = load_key(l, vm, &algorithm, &args[1], false, 1)?;
                let parts: &[&CStr] = match &algorithm[..] {
                    "rsa" => &RSA[..2],
                    "dss" => &[c"p", c"q", c"g", c"pub"],
                    "ecdsa" => return Err(raise("notsup", "pkey.c", 1698, 0, "ECDSA not implemented")),
                    _ => return Err(raise("badarg", "pkey.c", 1700, 0, "Bad algorithm")),
                };
                let numbers: Option<Vec<Term>> = parts.iter().map(|p| l.number(&key, p).map(bin)).collect();
                Term::list(numbers.ok_or_else(|| if algorithm == "rsa" { raise("badarg", "pkey.c", 1656, 1, "Couldn't get RSA public key from private key") }
                                                 else { raise("badarg", "pkey.c", 1661, 1, "Couldn't get DSA public key from private key") })?)
            }
            "rsa_generate_key_nif" => {
                let bits = uint(&args[0]).ok_or_else(|| raise("badarg", "rsa.c", 462, 0, "Can't get unsigned int"))?;
                check(bits >= 256, || raise("badarg", "rsa.c", 466, 0, "Can't be < 256"))?;
                let mut params = Params::default();
                params.uint(c"bits", bits as u64);
                params.number(c"e", &binary(&args[1]).ok_or_else(|| raise("badarg", "rsa.c", 480, 1, "Can't get public exponent"))?);
                aside(vm, Term::list, move || unsafe {
                    let key = l.key_ctx(c"RSA").and_then(|ctx| l.generate(&ctx, &params)).ok_or_else(|| raise("error", "rsa.c", 491, -1, "Can't generate RSA key-pair"))?;
                    let numbers: Option<Vec<_>> = RSA.iter().map(|p| l.number(&key, p)).collect();
                    numbers.ok_or_else(|| raise("error", "rsa.c", 521, -1, "Can't get RSA keys"))
                })
            }
            "dh_generate_key_nif" => {
                let bad = |line, arg, text| raise("badarg", "dh.c", line, arg, text);
                let error = |line, text| raise("error", "dh.c", line, -1, text);
                let mut params = prime_and_generator(&args[1], 1, [72, 77, 83])?;
                if !undefined(vm, &args[0]) { params.number(c"priv", &binary(&args[0]).ok_or_else(|| bad(63, 0, "PrivKeyIn"))?); }
                let bits = match params.0[0].2.last() { Some(top) => params.0[0].2.len() as i64 * 8 - top.leading_zeros() as i64, None => 0 };
                match &args[3] {
                    Term::Int(0) => {}
                    Term::Int(n) if *n > 0 => params.uint(c"priv_len", (*n).min(bits - 1) as u64),
                    _ => return Err(bad(95, 3, "Bad value of length element")),
                }
                aside(vm, Term::tuple, move || unsafe {
                    let key = l.key_from(c"DH", KEYPAIR, &params).ok_or_else(|| error(115, "Can't do fromdata"))?;
                    let key = l.use_key(&key).and_then(|ctx| l.generate(&ctx, &params)).ok_or_else(|| error(134, "Can't generate DH key pair"))?;
                    let public = l.number(&key, c"pub").ok_or_else(|| error(141, "Can't get public key"))?;
                    Ok(vec![public, l.number(&key, c"priv").ok_or_else(|| error(153, "Can't get private key"))?])
                })
            }
            "dh_compute_key_nif" => {
                let bad = |line, arg, text| raise("badarg", "dh.c", line, arg, text);
                let error = |line, text| raise("error", "dh.c", line, -1, text);
                let public = binary(&args[0]).ok_or_else(|| bad(198, 0, "Bad peer public key; binary expected"))?;
                let mut params = prime_and_generator(&args[2], 2, [205, 208, 212])?;
                params.number(c"pub", &public);
                let peer = l.key_from(c"DH", KEYPAIR, &params).ok_or_else(|| error(222, "Can't do fromdata"))?;
                params.0.pop();
                params.number(c"priv", &binary(&args[1]).ok_or_else(|| bad(226, 0, "Bad peer public key; binary expected"))?);
                let mine = l.key_from(c"DH", KEYPAIR, &params).ok_or_else(|| error(234, "Can't do fromdata"))?;
                bin(l.derive(&mine, &peer, 1).ok_or_else(|| error(247, "Can't get result size"))?)
            }
            "ec_generate_key_nif" => {
                let error = |line, text| raise("error", "ec.c", line, -1, text);
                if undefined(vm, &args[1]) {
                    for named in [true, false] {
                        let (params, size, by_name) = curve(vm, &args[0], named).map_err(|_| raise("badarg", "ec.c", 391, 0, "Couldn't get Curve definition"))?;
                        let ctx = l.key_ctx(c"EC").ok_or_else(|| error(383, "Can't EVP_PKEY_CTX_new_from_name"))?;
                        if let Some(key) = l.generate(&ctx, &params) {
                            let public = sized(|out, len| (l.EVP_PKEY_get_octet_string_param)(key.0, c"encoded-pub-key".as_ptr(), out, *len, len));
                            let private = l.number(&key, c"priv").ok_or_else(|| raise("badarg", "ec.c", 425, 1, "Couldn't get priv key bytes"))?;
                            return Ok(Term::tuple(vec![bin(public.ok_or_else(|| error(422, "Can't get pub octet string"))?), padded(private, size)?]));
                        }
                        if !by_name { break; }
                    }
                    return Err(error(407, "Couldn't generate EC key"));
                }
                let private = binary(&args[1]).ok_or_else(|| raise("badarg", "ec.c", 293, 0, "Bad private key"))?;
                let (key, size) = ec_key(l, vm, &args[0], &private, KEYPAIR)?.ok_or_else(|| error(314, "Can't do fromdata"))?;
                let mut group = [0u8; 80];
                let named = (l.EVP_PKEY_get_utf8_string_param)(key.0, c"group".as_ptr(), group.as_mut_ptr().cast(), group.len(), null_mut()) == 1;
                check(named, || error(467, "Couldn't get EC group name size"))?;
                let group = own((l.EC_GROUP_new_by_curve_name)((l.OBJ_txt2nid)(group.as_ptr().cast())), l.EC_GROUP_free).ok_or_else(|| error(482, "Couldn't get EC_GROUP"))?;
                let point = own((l.EC_POINT_new)(group.0), l.EC_POINT_free).ok_or_else(|| error(486, "Couldn't create POINT"))?;
                let n = l.bn(&private);
                check((l.EC_POINT_mul)(group.0, point.0, n.0, null_mut(), null_mut(), null_mut()) == 1, || error(492, "Couldn't multiply POINT"))?;
                let public = sized(|out, len| { *len = (l.EC_POINT_point2oct)(group.0, point.0, 4, out, *len, null_mut()); (*len > 0) as c_int });
                Term::tuple(vec![bin(public.ok_or_else(|| error(504, "Couldn't get pub key bytes"))?), padded(l.bn_bytes(n.0), size)?])
            }
            "ecdh_compute_key_nif" => {
                let error = |line, text| raise("error", "ecdh.c", line, -1, text);
                let bad = |line| raise("badarg", "ecdh.c", line, 0, "Bad peer public key; binary expected");
                let public = binary(&args[0]).ok_or_else(|| bad(57))?;
                let (peer, _) = ec_key(l, vm, &args[1], &public, PUBLIC)?.ok_or_else(|| error(80, "Can't do fromdata"))?;
                let private = binary(&args[2]).ok_or_else(|| bad(92))?;
                let (mine, _) = ec_key(l, vm, &args[1], &private, KEYPAIR)?.ok_or_else(|| error(100, "Can't do fromdata"))?;
                bin(l.derive(&mine, &peer, 0).ok_or_else(|| error(114, "Can't derive secret or set peer"))?)
            }
            "evp_generate_key_nif" => {
                let error = |line, arg, text| raise("error", "evp.c", line, arg, text);
                let algorithm = name(vm, &args[0]).to_string();
                let kind = KEY_TYPES.iter().find(|k| k.0 == algorithm).map(|k| k.1).filter(|k| l.key_ctx(k).is_some())
                    .ok_or_else(|| raise("badarg", "evp.c", 264, 0, "Bad key type"))?;
                let key = if undefined(vm, &args[1]) {
                    l.key_ctx(kind).and_then(|ctx| l.generate(&ctx, &Params::default())).ok_or_else(|| error(273, -1, "Can't EVP_PKEY_keygen"))?
                } else if let (true, [tag, seed]) = (algorithm.starts_with("mldsa"), elements(&args[1])) {
                    check(name(vm, tag) == "seed", || raise("badarg", "evp.c", 283, 1, "Expected {seed, Seed}"))?;
                    check(matches!(seed, Term::Bin(_)), || raise("badarg", "evp.c", 287, 1, "Seed must be a binary"))?;
                    octet_key(l, &algorithm, c"seed", seed)?
                } else {
                    let private = binary(&args[1]).ok_or_else(|| error(297, 1, "Can't get max size"))?;
                    l.raw_key(kind, false, &private).ok_or_else(|| error(299, 1, "Can't EVP_PKEY_new_raw_private_key"))?
                };
                let public = sized(|out, len| (l.EVP_PKEY_get_raw_public_key)(key.0, out, len)).ok_or_else(|| error(307, -1, "Can't EVP_PKEY_get_raw_public_key"))?;
                let private = sized(|out, len| (l.EVP_PKEY_get_raw_private_key)(key.0, out, len)).ok_or_else(|| error(314, -1, "Can't EVP_PKEY_get_raw_private_key"))?;
                Term::tuple(vec![bin(public), bin(private)])
            }
            "evp_compute_key_nif" => {
                let bad = |line, arg, text| raise("badarg", "evp.c", line, arg, text);
                let kind = match name(vm, &args[0]) { "x25519" => c"X25519", "x448" => c"X448", _ => return Err(bad(153, 0, "Bad curve")) };
                let mine = binary(&args[2]).ok_or_else(|| bad(157, 2, "Binary expected"))?;
                let mine = l.raw_key(kind, false, &mine).ok_or_else(|| bad(160, 2, "Not a valid raw private key"))?;
                let peer = binary(&args[1]).ok_or_else(|| bad(170, 1, "Binary expected"))?;
                let peer = l.raw_key(kind, true, &peer).ok_or_else(|| bad(173, 1, "Not a raw public peer key"))?;
                bin(l.derive(&mine, &peer, 1).ok_or_else(|| raise("error", "evp.c", 189, -1, "Can't EVP_PKEY_derive"))?)
            }
            "encapsulate_key_nif" | "decapsulate_key_nif" => {
                let error = |line, text| raise("error", "evp.c", line, -1, text);
                check(KEY_TYPES[KEMS].iter().any(|k| l.key_ctx(k.1).is_some()), || Notsup)?;
                if function == "encapsulate_key_nif" {
                    let ctx = l.use_key(&octet_key(l, name(vm, &args[0]), c"pub", &args[1])?).ok_or_else(|| error(47, "Can't create PKEY_CTX from key"))?;
                    check((l.EVP_PKEY_encapsulate_init)(ctx.0, null()) == 1, || error(52, "Can't encapsulate_init"))?;
                    let (mut size, mut secret_size) = (0, 0);
                    check((l.EVP_PKEY_encapsulate)(ctx.0, null_mut(), &mut size, null_mut(), &mut secret_size) == 1, || error(55, "Can't get encapsulate sizes"))?;
                    let (mut out, mut secret) = (vec![0; size], vec![0; secret_size]);
                    check((l.EVP_PKEY_encapsulate)(ctx.0, out.as_mut_ptr(), &mut size, secret.as_mut_ptr(), &mut secret_size) == 1, || error(60, "Can't encapsulate"))?;
                    return Ok(Term::tuple(vec![bin(secret), bin(out)]));
                }
                let data = binary(&args[2]).ok_or_else(|| raise("error", "evp.c", 92, 2, "Invalid encapsulated secret"))?;
                let ctx = l.use_key(&octet_key(l, name(vm, &args[0]), c"priv", &args[1])?).ok_or_else(|| error(101, "Can't create PKEY_CTX from key"))?;
                check((l.EVP_PKEY_decapsulate_init)(ctx.0, null()) == 1, || error(106, "Can't decapsulate_init"))?;
                bin(sized(|out, len| (l.EVP_PKEY_decapsulate)(ctx.0, out, len, data.as_ptr(), data.len())).ok_or_else(|| error(109, "Can't get encapsulate sizes"))?)
            }

            // Numbers
            "mod_exp_nif" => {
                let [base, exponent, modulo] = [0, 1, 2].map(|i| binary(&args[i]).map(|b| l.bn(&b)));
                let (base, exponent, modulo) = (base.ok_or(Badarg)?, exponent.ok_or(Badarg)?, modulo.ok_or(Badarg)?);
                let header = uint(&args[3]).filter(|h| matches!(h, 0 | 4)).ok_or(Badarg)?;
                let (result, ctx) = (Own((l.BN_new)(), l.BN_free), Own((l.BN_CTX_new)(), l.BN_CTX_free));
                check((l.BN_mod_exp)(result.0, base.0, exponent.0, modulo.0, ctx.0) == 1, || Badarg)?;
                let mut out = l.bn_bytes(result.0);
                if header == 4 {
                    if out.first().is_some_and(|b| *b >= 128) { out.insert(0, 0); }
                    out.splice(0..0, (out.len() as u32).to_be_bytes());
                }
                bin(out)
            }
            "srp_value_B_nif" | "srp_user_secret_nif" | "srp_host_secret_nif" => {
                let numbers: Option<Vec<Own>> = args.iter().map(|a| binary(a).map(|b| l.bn(&b))).collect();
                let numbers = numbers.ok_or(Badarg)?;
                let n: Vec<P> = numbers.iter().map(|n| n.0).collect();
                let (result, base, ctx) = (Own((l.BN_new)(), l.BN_free), Own((l.BN_new)(), l.BN_free), Own((l.BN_CTX_new)(), l.BN_CTX_free));
                // The exponents are secret: BN_FLG_CONSTTIME.
                let power = |r: P, b: P, e: P, m: P| { (l.BN_set_flags)(e, 4); (l.BN_mod_exp)(r, b, e, m, ctx.0) == 1 };
                let not_zero = |x: P, m: P| (l.BN_nnmod)(result.0, x, m, ctx.0) == 1 && !l.is_zero(&result);
                let ok = match (function, &n[..]) {
                    // B = k*v + g^b % N
                    ("srp_value_B_nif", &[k, v, g, b, m]) => (l.BN_mod_mul)(k, k, v, m, ctx.0) == 1 && power(base.0, g, b, m)
                        && (l.BN_mod_add)(base.0, base.0, k, m, ctx.0) == 1 && not_zero(base.0, m),
                    // (B - (k * g^x)) ^ (a + (u * x)) % N
                    ("srp_user_secret_nif", &[a, u, b, k, g, x, m]) => not_zero(b, m) && power(result.0, g, x, m)
                        && (l.BN_mod_mul)(result.0, k, result.0, m, ctx.0) == 1 && (l.BN_mod_sub)(base.0, b, result.0, m, ctx.0) == 1
                        && (l.BN_mul)(result.0, u, x, ctx.0) == 1 && (l.BN_add)(k, a, result.0) == 1 && power(result.0, base.0, k, m),
                    // (A * v^u) ^ b % N
                    (_, &[v, b, u, a, m]) => not_zero(a, m) && power(base.0, v, u, m) && (l.BN_mod_mul)(base.0, a, base.0, m, ctx.0) == 1 && power(result.0, base.0, b, m),
                    _ => false,
                };
                if ok { bin(l.bn_bytes(result.0)) } else { atom(vm, "error") }
            }

            // Random numbers
            "strong_rand_bytes_nif" => match uint(&args[0]) {
                Some(n) if n <= i32::MAX as u32 => match l.random(n as usize) { Some(v) => bin(v), None => atom(vm, "false") },
                _ => return Err(Badarg),
            },
            "strong_rand_range_nif" => {
                let (range, out) = (l.bn(&binary(&args[0]).ok_or(Badarg)?), Own((l.BN_new)(), l.BN_free));
                if (l.BN_rand_range)(out.0, range.0) == 1 { bin(l.bn_bytes(out.0)) } else { atom(vm, "false") }
            }
            "rand_uniform_nif" => {
                // Both are mpints: the size in 4 bytes and the number.
                let mpint = |t: &Term| binary(t).filter(|b| b.len() >= 4 && b[..4] == (b.len() as u32 - 4).to_be_bytes()).map(|b| l.bn(&b[4..]));
                let (from, to, out) = (mpint(&args[0]).ok_or(Badarg)?, mpint(&args[1]).ok_or(Badarg)?, Own((l.BN_new)(), l.BN_free));
                let ok = (l.BN_sub)(to.0, to.0, from.0) == 1 && (l.BN_rand_range)(out.0, to.0) == 1 && (l.BN_add)(out.0, out.0, from.0) == 1;
                check(ok, || Badarg)?;
                let out = l.bn_bytes(out.0);
                bin([&(out.len() as u32).to_be_bytes()[..], &out].concat())
            }
            "rand_seed_nif" => { let seed = binary(&args[0]).ok_or(Badarg)?; (l.RAND_seed)(seed.as_ptr(), seed.len() as c_int); atom(vm, "ok") }

            "do_exor" => {
                let (a, b) = (iolist(&args[0]).ok_or(Badarg)?, iolist(&args[1]).ok_or(Badarg)?);
                check(a.len() == b.len(), || Badarg)?;
                bin(a.iter().zip(&b).map(|(x, y)| x ^ y).collect())
            }
            "hash_equals_nif" => {
                let (a, b) = (binary(&args[0]).ok_or(Badarg)?, binary(&args[1]).ok_or(Badarg)?);
                check(a.len() == b.len(), || Badarg)?;
                let same = a.iter().zip(&b).fold(0, |d, (x, y)| d | (x ^ y)) == 0;
                atom(vm, if same { "true" } else { "false" })
            }
            _ => return Err(Notsup), // engines
        })
    }

    /// [P, G] of Diffie-Hellman; `lines` are those of the errors.
    fn prime_and_generator(t: &Term, arg: i128, lines: [i128; 3]) -> Result<Params, Fail> {
        let (mut list, mut params) = (t.cells(), Params::default());
        for (key, line, text) in [(c"p", lines[0], "Bad value of 'p'"), (c"g", lines[1], "Bad value of 'g'")] {
            let number = list.next().and_then(|x| binary(&x));
            params.number(key, &number.ok_or_else(|| raise("badarg", "dh.c", line, arg, text))?);
        }
        check(list.at_end(), || raise("badarg", "dh.c", lines[2], arg, "Not a two-element list"))?;
        Ok(params)
    }

    /// A number filled with zeros up to the size of the order of the curve.
    fn padded(number: Vec<u8>, size: usize) -> Result<Term, Fail> {
        let size = if size == 0 { number.len() } else { size };
        let zeros = size.checked_sub(number.len()).ok_or(Badarg)?;
        Ok(bin([vec![0; zeros], number].concat()))
    }
}

// The NIFs of OTP's prim_tty module (prim_tty_nif.c): the descriptors behind
// `user` and `standard_error`. Terminfo is not available, so the shell falls
// back to cooked mode by itself, as it does with TERM=dumb. A program with
// -noshell may ask for raw mode, for what is typed to come at once and without
// echo: io:get_password/0 needs it.
pub mod tty_nif {
    use crate::kylix_bif::collect_iolist;
    use crate::*;
    use std::ffi::{c_char, c_int, c_ulong, CStr};
    use std::io::{Read, Write};
    use std::mem::ManuallyDrop;
    use std::os::fd::FromRawFd;

    /// Functions whose bodies are erlang:nif_error/1 in prim_tty.erl.
    pub const STUBS: &[(&str, usize)] = &[
        ("isatty", 1), ("tty_create", 1), ("tty_init", 2), ("setlocale", 1), ("tty_select", 2), ("tty_window_size", 1),
        ("tty_encoding", 1), ("tty_is_open", 2), ("write_nif", 2), ("read_nif", 3), ("isprint", 1), ("wcwidth", 1),
        ("wcswidth", 1), ("sizeof_wchar", 0), ("setupterm_nif", 0), ("tigetnum_nif", 1), ("tigetflag_nif", 1),
        ("tigetstr_nif", 1), ("tinfo_nif", 0), ("tputs_nif", 2),
    ];

    extern "C" {
        fn isatty(fd: c_int) -> c_int;
        fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn setlocale(category: c_int, locale: *const c_char) -> *const c_char;
        fn nl_langinfo(item: c_int) -> *const c_char;
        fn wcwidth(c: i32) -> c_int;
        fn iswprint(c: u32) -> c_int;
    }
    const TIOCGWINSZ: c_ulong = 0x5413;
    const LC_CTYPE: c_int = 0;
    const CODESET: c_int = 14;
    const F_GETFD: c_int = 1;

    /// termios of the system: the fourth word has the local modes.
    type Modes = [u32; 15];
    const LOCAL: usize = 3;
    const ICANON_ECHO: u32 = 0o2 | 0o10;
    /// How the terminal was before raw mode.
    static BEFORE: std::sync::OnceLock<Modes> = std::sync::OnceLock::new();

    fn set_modes(modes: &Modes) -> bool {
        extern "C" { fn tcsetattr(fd: c_int, when: c_int, modes: *const Modes) -> c_int; }
        unsafe { tcsetattr(0, 0, modes) == 0 }
    }

    /// The terminal must not stay without echo after the program.
    extern "C" fn restore() { if let Some(before) = BEFORE.get() { set_modes(before); } }
    extern "C" fn interrupted(signum: c_int) {
        extern "C" { fn _exit(status: c_int) -> !; }
        restore();
        unsafe { _exit(128 + signum) }
    }

    fn set_raw(raw: bool) -> bool {
        extern "C" {
            fn tcgetattr(fd: c_int, modes: *mut Modes) -> c_int;
            fn atexit(f: extern "C" fn()) -> c_int;
            fn signal(signum: c_int, handler: usize) -> usize;
        }
        // In cooked mode the terminal is as it came.
        if !raw { restore(); return true; }
        if unsafe { isatty(0) } != 1 { return false; }
        let mut modes: Modes = [0; 15];
        if unsafe { tcgetattr(0, &mut modes) } != 0 { return false; }
        if BEFORE.set(modes).is_ok() {
            // Ctrl+C, unless the program ignores it (+Bi).
            unsafe { atexit(restore); if signal(2, 1) != 1 { signal(2, interrupted as extern "C" fn(c_int) as usize); } }
        }
        modes[LOCAL] &= !ICANON_ECHO;
        set_modes(&modes)
    }

    #[derive(Default)]
    pub struct Ttys {
        /// The program has -noshell.
        pub noshell: bool,
        /// Terminal reference -> output descriptor. Input is always descriptor 0.
        open: HashMap<u64, i32>,
        /// Armed tty_select/2 calls: process, terminal and reader reference.
        pub selects: Vec<(u64, Term, Term)>,
    }

    fn descriptor(vm: &Vm, t: &Term) -> Option<i32> {
        match t {
            Term::Atom(a) => match vm.atoms.get(*a) { "stdin" => Some(0), "stdout" => Some(1), "stderr" => Some(2), _ => None },
            Term::Ref(r) => vm.ttys.open.get(r).copied(),
            _ => None,
        }
    }

    /// Borrow a standard descriptor without closing it on drop.
    fn borrowed(fd: i32) -> ManuallyDrop<std::fs::File> { ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(fd) }) }

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let badarg = |vm: &mut Vm| Err(vm.make_error("badarg"));
        let error = |vm: &mut Vm, reason: &str| Term::tuple(vec![Term::Atom(vm.intern("error")), Term::Atom(vm.intern(reason))]);
        let bool = |vm: &mut Vm, b: bool| Term::Atom(vm.intern(if b { "true" } else { "false" }));
        let name = STUBS[index].0;
        // Everything that takes a terminal needs a valid one.
        let tty = match name {
            "tty_init" | "setlocale" | "tty_select" | "tty_window_size" | "tty_encoding" | "tty_is_open" | "write_nif" | "read_nif" => {
                match &args[0] { Term::Ref(r) if vm.ttys.open.contains_key(r) => vm.ttys.open[r], _ => return badarg(vm) }
            }
            _ => 0,
        };
        Ok(match name {
            "isatty" => {
                let Some(fd) = descriptor(vm, &args[0]) else { return badarg(vm) };
                if unsafe { fcntl(fd, F_GETFD) } < 0 { return Ok(Term::Atom(vm.intern("ebadf"))); }
                bool(vm, unsafe { isatty(fd) } == 1)
            }
            "tty_create" => {
                let fd = match descriptor(vm, &args[0]) { Some(fd @ 1..=2) if matches!(args[0], Term::Atom(_)) => fd, _ => return badarg(vm) };
                let id = vm.next_ref;
                vm.next_ref += 1;
                vm.ttys.open.insert(id, fd);
                Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Ref(id)])
            }
            "tty_init" => {
                let Term::Map(opts) = &args[1] else { return badarg(vm) };
                let (input, raw) = (vm.intern("input"), vm.intern("raw"));
                match opts.get(&OrdTerm(Term::Atom(input))) {
                    Some(Term::Atom(a)) => if set_raw(*a == raw) { Term::Atom(vm.intern("ok")) } else { error(vm, "enotsup") },
                    _ => return badarg(vm),
                }
            }
            "setlocale" => {
                let utf8 = unsafe {
                    !setlocale(LC_CTYPE, c"".as_ptr()).is_null() && CStr::from_ptr(nl_langinfo(CODESET)).to_bytes() == b"UTF-8"
                };
                bool(vm, utf8)
            }
            "tty_select" => {
                vm.ttys.selects.push((pid, args[0].clone(), args[1].clone()));
                Term::Atom(vm.intern("ok"))
            }
            "tty_encoding" => Term::Atom(vm.intern("utf8")),
            "tty_is_open" => {
                let fd = match descriptor(vm, &args[1]) { Some(0) => 0, Some(1) => tty, _ => return badarg(vm) };
                bool(vm, unsafe { fcntl(fd, F_GETFD) } >= 0)
            }
            "tty_window_size" => {
                let mut size = [0u16; 4];
                if unsafe { ioctl(tty, TIOCGWINSZ, size.as_mut_ptr()) } < 0 { return Ok(error(vm, "enotsup")); }
                let dims = Term::tuple(vec![Term::Int(size[1].into()), Term::Int(size[0].into())]);
                Term::tuple(vec![Term::Atom(vm.intern("ok")), dims])
            }
            "write_nif" => {
                let mut out = vec![];
                if collect_iolist(&args[1], &mut out).is_err() { return badarg(vm); }
                match borrowed(tty).write_all(&out) {
                    Ok(()) => Term::Atom(vm.intern("ok")),
                    Err(e) => error(vm, inet_drv::posix(e.raw_os_error().unwrap_or(5))),
                }
            }
            "read_nif" => {
                let Term::Int(n @ 1..=0x100_0000) = args[2] else { return badarg(vm) };
                let mut buf = vec![0; n as usize];
                match borrowed(0).read(&mut buf) {
                    Ok(0) => return Ok(error(vm, "closed")),
                    Ok(n) => buf.truncate(n),
                    Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted) => buf.clear(),
                    Err(e) => return Ok(error(vm, inet_drv::posix(e.raw_os_error().unwrap_or(5)))),
                }
                vm.ttys.selects.push((pid, args[0].clone(), args[1].clone()));
                Term::tuple(vec![Term::Atom(vm.intern("ok")), packet_parser::data(&buf, true)])
            }
            "isprint" | "wcwidth" => {
                let Term::Int(c @ 0..=0x10ffff) = args[0] else { return badarg(vm) };
                if name == "isprint" { bool(vm, unsafe { iswprint(c as u32) } != 0) } else { Term::Int(unsafe { wcwidth(c as i32) }.into()) }
            }
            "wcswidth" => {
                let text = match &args[0] { t @ Term::Bin(_) => t.clone(), _ => return badarg(vm) };
                let mut bytes = vec![];
                if collect_iolist(&text, &mut bytes).is_err() { return badarg(vm); }
                let Ok(text) = String::from_utf8(bytes) else { return badarg(vm) };
                let widths: Vec<i32> = text.chars().map(|c| unsafe { wcwidth(c as i32) }).collect();
                if widths.iter().any(|w| *w < 0) { return Ok(error(vm, "not_printable")); }
                Term::tuple(vec![Term::Atom(vm.intern("ok")), Term::Int(widths.iter().sum::<i32>().into())])
            }
            "sizeof_wchar" => Term::Int(4),
            "setupterm_nif" => if vm.ttys.noshell { Term::Atom(vm.intern("ok")) } else { error(vm, "enotsup") },
            // What curses answers for a capability the terminal does not have.
            "tigetflag_nif" | "tigetnum_nif" => {
                if collect_iolist(&args[0], &mut vec![]).is_err() { return badarg(vm); }
                if name == "tigetflag_nif" { bool(vm, false) } else { Term::Int(-1) }
            }
            "tinfo_nif" => {
                let keys: Vec<Term> = ["bool", "num", "str"].iter().map(|k| Term::Atom(vm.intern(k))).collect();
                Term::Map(Rc::new(keys.into_iter().map(|k| (OrdTerm(k), Term::Nil)).collect()))
            }
            _ => return badarg(vm),
        })
    }
}

// Regular expressions with the syntax and semantics of PCRE2, the C library
// behind OTP's re module. A pattern becomes a small program run by a
// backtracking matcher that keeps its choices on an explicit stack.
pub mod regex {
    use crate::fiber;
    use std::collections::HashMap;
    use std::rc::Rc;
    use std::sync::OnceLock;

    #[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
    pub enum Newline { Lf, Cr, CrLf, AnyCrLf, Any, Nul }

    #[derive(Clone, PartialEq, Eq, Hash, Debug)]
    pub struct Options {
        pub utf: bool, pub ucp: bool, pub anchored: bool, pub caseless: bool, pub dollar_endonly: bool, pub dotall: bool,
        pub extended: bool, pub firstline: bool, pub multiline: bool, pub no_auto_capture: bool, pub dupnames: bool,
        pub ungreedy: bool, pub never_utf: bool, pub bsr_anycrlf: bool, pub newline: Newline,
    }
    impl Default for Options {
        fn default() -> Self {
            Options {
                utf: false, ucp: false, anchored: false, caseless: false, dollar_endonly: false, dotall: false, extended: false,
                firstline: false, multiline: false, no_auto_capture: false, dupnames: false, ungreedy: false, never_utf: false,
                bsr_anycrlf: false, newline: Newline::Lf,
            }
        }
    }

    #[derive(Clone, Copy, Default)]
    pub struct RunOptions {
        pub anchored: bool, pub notbol: bool, pub noteol: bool, pub notempty: bool, pub notempty_atstart: bool,
        pub match_limit: Option<u64>, pub newline: Option<Newline>,
    }

    pub type CompileError = (String, usize);
    type Captures = Vec<Option<(usize, usize)>>;

    // ---- Characters -----------------------------------------------------------

    /// General category of every code point (Unicode 15.0.0, from Python's unicodedata):
    /// a letter from 'A' for the category, then the length of its run in base 36 unless 1.
    const CATEGORIES: &[u8] = b"CcCfCnCoCsLlLmLoLtLuMcMeMnNdNlNoPcPdPePfPiPoPsScSkSmSo--ZpZsZl";
    const CATEGORY_RUNS: &str = "\
Aw^V3XV3WSVZVRV2NaV2Z3V2JqWVSYQYFqWZSZAx^VX4[VY[HUZB[Y[ZP2YFV2YPHTP3VJnZJ7FoZF8JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF2JFJFJFJFJFJFJF\
JF2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ2FJFJF3J2FJFJ2FJ3F2J4FJ2FJ3F3J2FJ2FJFJFJ2FJF2JFJ2FJ3FJFJ2F2HJF3H4JIFJIFJIFJFJFJFJFJFJFJFJF2JFJFJFJFJ\
FJFJFJFJF2JIFJFJ3FJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF7J2FJ2F2JFJ4FJFJFJFJF1xHFrGiY4GcYeG5Y7GYGYhM34JFJFGYJFC2GF3VJC4Y2JVJ3CJCJ2\
FJhCJ9FzJF2J3F3JFJFJFJFJFJFJFJFJFJFJFJF5JFZJFJ2F2J1fF1cJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF[M5L2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ2\
FJFJFJFJFJFJF2JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFCJ12C2GV6F15VRC2[2XCM19RMVM2VM2VMC8HrC4H\
4V2CbB6Z3V2XV2[2MbVBV3HwGHaMlNaV4H2MH2rVHM7B[M6G2M2[M4H2NaH3[2HVeCBHMHuMrC2H2hMbHCeNaHxM9G2[V3GC2MX2HmM4GM9GM3GM5C2VfCHpM3C2VCHbC5HoYH6CB2C6M8H15GMoBM\
wKH1iMKMHK3M8K4MK2HM7HaM2V2NaVGHfMK2CH8C2H2C2HmCH7CHC3H4C2MHK3M4C2K2C2K2MHC8KC4H2CH3M2C2NaH2X2P6[XHVMC2M2KCH6C4H2C2HmCH7CH2CH2CH2C2MCK3M2C4M2C2M3C3MC7\
H4CHC7NaM2H3MVCaM2KCH9CH3CHmCH7CH2CH5C2MHK3M5CM2KCK2MC2HCfH2M2C2NaVXC7HM6CMK2CH8C2H2C2HmCH7CH2CH5C2MHKMKM4C2K2C2K2MC7M2KC4H2CH3M2C2Na[HP6CaMHCH6C3H3CH\
4C3H2CHCH2C3H2C3H3C3HcC4K2MK2C3K3CK3MC2HC6KCeNaP3[6X[C5MK3MH8CH3CHnCHgC2MHM3K4CM3CM4C7M2CH3C2HC2H2M2C2NaC7VP7[HMK2VH8CH3CHnCHaCH5C2MHKMK5CMK2CK2M2C7K2\
C6H2CH2M2C2NaCH2KCcM2K2H9CH3CH15M2HK3M4CK3CK3MH[C4H3KP7H3M2C2NaP9[H6CMK2CHiC3HoCH9CHC2H7C3MC4K3M3CMCK8C6NaC2K2VCcH1cMH2M7C4XH6GM8VNaV2C11H2CHCH5CHoCHC\
HaMH2M9HC2H5CGCM7CNaC2H4CwH[3Vf[V[3M2[6NaPa[M[M[MWSWSK2H8CH10C4MeKM5VM2H5MbCM10C[8M[6C[2V5[4V2C11H17K2M4KM6KM2K2M2HNaV6H6K2M2H4M3HK3H2K7H3M4HdMK2M2K6M\
HKNaK3M[2J12CJC5JC2F17VGF3H95CH4C2H7CHCH4C2H15CH4C2HxCH4C2H7CHCH4C2HfCH1lCH4C2H1vC2M3V9PkC3Hg[aC6J2eC2F6C2RHh8[VHh^HqWSC3H23V3O3H8C7HiM3KC9HjM2KV2C9Hi\
M2CcHdCH3CM2CcH1gM2KM7K8MK2MbV3GV3XHMC2NaC6PaC6V6RV4M3BMNaC6HzGH1hC7H5M2HyMHC5H1yCaHvCM3K4M2K3C4K2MK6M3C4[C3V2NaHuC2H5CbH18C4HqC6NaPC3[yHnM2K2MC2V2H1h\
KMKM7CMKMK2M8K6MaC2MNaC6NaC6V7GV6C2MeLMgC1dM4KH1bMKM5KMK5MK2H8C3NaV7[aM9[9V2CM2KHuKM4K2M2KM3H2NaH18MKM2K3MKM3K2C8V4H10K8M8K2M2C3V5NaC3H3NaHuG6V2F9C7J1\
7C2J3V8C8M3VMdKM7H4MH6MH2KM2HC5F18G1rFdGFyG11M1sJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF\
JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF9JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF9J8\
F6C2J6C2F8J8F8J8F6C2J6C2F8CJCJCJCJF8J8FeC2F8I8F8I8F8I8F5CF2J4IYFY3F3CF2J4IY3F4C2F2J4CY3F8J5Y3C2F3CF2J4IY2C^bB5R6V2UTWU2TWUV8_]B5^V9UTV4Q2V3ZWSVbZVQVa^\
B5CBaPGC2P6Z3WSGPaZ3WSCGdC3XxCfMdL4ML3McCf[2J[4J[2FJ3F2J3F[J[2ZJ5[6J[J[J[J4[FJ4FH4F[2F2J2Z5JF4[Z[2F[PgOzJFO4P[2C4Z5[5Z2[4Z[2Z[2Z[7Z[vZ2[2Z[Z[vZ7g[8WSW\
S[kZ2[7WS[29Z[uZp[14Z6[1xCp[bClP1o[26Pm[53Z[9Z[1iZ8[33Z[6wWSWSWSWSWSWSWSPu[18Z5WSZvWSWSWSWSWSZg[74Z3nWSWSWSWSWSWSWSWSWSWSWSZ1rWSWSZwWSZ76[1cZl[2Z6[13C\
2[wC[2xJ1cF1cJFJ3F2JFJFJFJ4FJF2JF6G2J3FJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJF2[6JFJFM3JFC5\
V4PV2F12CFC5FC2H1kC7GVCeMHnC9H7CH7CH7CH7CH7CH7CH7CH7CMwV2UTUTV3UTVUTV9RV2RVUTV2UTWSWSWSWSV5GVaR2V4RVWVd[2V3WSWSWSWSRCy[qC[2hCc[5yCq[cC4^V3[GHOWSWSWSWS\
WS[2WSWSWSWSRWS2[O9M4K2RG5[2O3GHV[2CH2eC2M2Y2G2HRH2iVG3HC5H17CH2mC[2P4[aHw[10CcHg[vCPa[uP8[Pf[wPa[13Pf[8wH534[1sHg7pGHvrC3[1jC9H14G6V2H7gGV3HgNaH2CkJF\
JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFHML3VMaVGJFJFJFJFJFJFJFJFJFJFJFJFJFJFG2M2H1yOaM2V6C8YnG9Y2JFJFJFJFJFJFJF3JFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJFJ\
FJFJFJFJFJFJFJFJFJFJFJFJFJFJFGF8JFJFJ2FJFJFJFJFGY2JFJFHJFJF3JFJFJFJFJFJFJFJFJFJFJ5FJ5FJFJFJFJFJFJFJFJ4FJFC5JFCFCFJFJFCoG3JFHG2FH7MH3MH4MHnK2M2K[4MC3P6\
[2X[C6H1gV4C8K2H1eKgM2C8V2NaC6MiH6V3HVH2MNaHsM8V2HnMbK2CbVHtC3M3KH1bMK2M4K2M2K3VdCGNaC4V2H5MGH9NaH5CH15M6K2M2K2M2C9H3MH8MKC2NaC2V4HgGH6[3HKMKH1eMHM3H2\
M2H5M2HMHCoH2GV2HbKM2K2V2HG2KMCaH6C2H6C2H6C9H7CH7CF17YG4F9GY2C4F28HzK2MK2MK2VKMC2NaC6H8mcCcHnC4H1dC4E1kwD4xsHa6C2H2yC12F7CcF5C5HMHaZHdCH5CHCH2CH2CH30Y\
hCgHa3SW[gH1sC2H1iC7[CwHcX[3MgV7WSVC6MgVR2Q2WSWSWSWSWSWSWSWSV2WSV4Q3V3CV4RWSWSWSV3ZRZ3CVXV2C4H5CH3rC2BCV3XV3WSVZVRV2NaV2Z3V2JqWVSYQYFqWZSZWSVWSV2HaGH1\
9G2HvC3H6C2H6C2H6C2H3C3X2ZY[X2C[Z4[2CaB3[2C2HcCHqCHjCH2CHfC2HeCyH3fC5V3C4P19C3[9O1hP4[hP2[3C[dC3[C1b[19MC3mHtC3H1dCfMPrC4HwP4C9HkOH8OC5H12M5C5HuCVH10C\
4H8VO5C16J14F14H26C2NaC6J10C4F10C4H14C8H1gCbVJbCJfCJ7CJ2CFbCFfCF7CF2C1vH8nC9HmCaH8CoG6CG16CG9C1xH6C2HCH18CH2C3HC2HnCVP8Hn[2P7HvC8P9C1cHjCH2C5P5HmP6C3V\
HqC5VC1sH1kC4P2H2PgC2P1aHM3CM2C5M4H4CH3CHtC2M3C4MP9C7V9C7HtP2VHtP3CwH8[HsM2C4P5V7C9H1iC3V7HmC2P8HjC5P8HiC7V4CcP7C28H21C1jJ1fCdF1fC7P6H10M4C8NaC86PvCH1\
6CM2RC2H2C23M3HtPaHC8HmMbP4V5CmHiM4V4C12HlP7CkHnC9KMKH1hMfV7C4PkNaMH2M2HC9M3KH19K3M4K2M2V2BV4MCaBC2HpC7NaC6M3H10M5KM8CNaV4HK2HC8HzMV2HC9M2KH1cK3M9K2H4\
V4M4VKMNaHVHV3CPkCbHiCHpK3M3K2MKM2V6MH2MC1qH7CHCH4CHfCHaVC6H1bMK3M8C5NaC6M2K2CH8C2H2C2HmCH7CH2CH5CM2HK2MK4C2K2C2K3C2HC6KC5H5K2C2M7C3M5C3vH1hK3M8K2M3KM\
H4V5NaV2CVMH3CuH1cK3M6KMK4M2KM2H2VHC8NaC4mH1bK3M4C2K4M2KM2VnH4M2CyH1cK3M8K2MKM2V3HCbNaC6VdCjH17MKMK2M6KMHVC6NaC1iHrC2M3K2M4KM5C4NaP2V3[H7C55H18K3M9KM2\
VC2sJwFwNaP9CcH8C2HC2H8CH2CHoK6CK2C2M2KMHKHKMV3C9NaC1yH8C2H13K3M4C2M2K4MHVHKCrHMaH14M6KHM4V8MC8HM6K2M3H1aMdKM2V3HV5CdH21C7VaC6uH9CH11KM7CM6KMHV5CaNaPj\
C3V2HuC2MmCKM7KM2KM2C21H7CH2CH12M6C3MCM2CM7HMC8NaC6H6CH2CHwK5CM2CK2MKMHC7NaC8mHjM2K2V2C7M2HKHdCHyK2M5C3K2MKMVdNaC2eHCfPl[8X4[hCdVHpmC2uO33CV5CbH5gC218\
H2pV2CdHtsBgMH6MfC33eHg7C6ntHftC7HvCNaC4V2H27CNaC6HuC2M5VCaH1cM7V5[4G4V[CaNaCP7CHlC5HjCj4JwFwPnV4C2tH23C4MHK1jC7M4GdC1sG2VGMCbK2CeH4qgC8HyeC16H9C6w7G4\
CG7CG2CH83CfHCtH3C2HCeH4C8Hb0C1s4H2zC5HdC3H9C7HaC2[M2VB4C3mkM1aC2MnC9[38C1o[6uCa[13C2[1oK2M3[3K6B8M8[2M7[uM4[1pCl[1uM3[C3ePkCcPkCc[2fC9PpC3rJqFqJqF7CF\
iJqFqJCJ2C2JC2J2C2J4CJ8F4CFCF7CFbJqFqJ2CJ4C2J8CJ7CFqJ2CJ4CJ5CJC3J7CFqJqFqJqFqJqFqJqFqJqFqJqFsC2JpZFpZF6JpZFpZF6JpZFpZF6JpZFpZF6JpZFpZF6JFC2N1e[e8M1j[4\
M1e[8M[eM[2V5CfM5CMfCuoFaHFkC6F6C5xM7CMhC2M7CM2CM5C5G1qCxMC34H19C3M7G7C2NaC4H[C8wHuMChH18M4NaC5XCcwHrGM4NaCkmH7CH4CH2CHfCH5hC2P9M7C15JyFyM7GC4NaC4V2Cl\
tP1n[P3XP4C24P19[PfC5eH4CHrCH2CHC2HCHaCH4CHCHC6HC4HCHCHCH3CH2CHC2HCHCHCHCHCH2CHC2H4CH7CH4CH4CHCHaCHhC5H3CH5CHhC1gZ2C7i[18C4[2sCc[fC2[fC[fC[11CaPd[4hC1\
k[tCd[18C4[9C7[2Ce[6C4a[6zY5[k8C4[hC3[dC3[3bC4[2nC6[cC4[Cf[cC4[1kC8[aC6[14C8[uC2[2C26[9gCc[eC2[dC3[9C7[1aC[7C8[eC4[9C7[9C7[43C[1jC11NaCsmHwyoCwH37eC6H\
66C2H4g2CeH5rlC2e7Hf2C15uH3t7C5H38gCf975BCuB2oC3kM6oC1e6oD1ekeC2D1ekeC2";

    fn category(c: u32) -> [u8; 2] {
        static RUNS: OnceLock<Vec<(u32, u8)>> = OnceLock::new();
        let runs = RUNS.get_or_init(|| {
            let (mut runs, mut at, mut len) = (vec![], 0, 0);
            for b in CATEGORY_RUNS.bytes() {
                if let Some(d) = (b as char).to_digit(36).filter(|_| !b.is_ascii_uppercase()) { len = len * 36 + d; continue; }
                if !runs.is_empty() { at += len.max(1); }
                runs.push((at, b - b'A'));
                len = 0;
            }
            runs
        });
        let k = 2 * runs[runs.partition_point(|r| r.0 <= c) - 1].1 as usize;
        [CATEGORIES[k], CATEGORIES[k + 1]]
    }

    /// The other cases of a character, itself included.
    fn cases(c: u32, unicode: bool) -> [u32; 3] {
        if c < 128 {
            let b = c as u8;
            if b.is_ascii_alphabetic() {
                let other = (b ^ 0x20) as u32;
                // Kelvin sign and long s
                let third = if !unicode { other } else if b | 0x20 == b'k' { 0x212a } else if b | 0x20 == b's' { 0x17f } else { other };
                return [c, other, third];
            }
            return [c; 3];
        }
        let Some(ch) = char::from_u32(c).filter(|_| unicode) else { return [c; 3] };
        if c == 0xdf { return [c, 0x1e9e, c]; }
        let one = |mut i: Box<dyn Iterator<Item = char>>| { let first = i.next(); if i.next().is_some() { None } else { first } };
        let upper = one(Box::new(ch.to_uppercase())).unwrap_or(ch);
        let lower = one(Box::new(upper.to_lowercase())).unwrap_or(ch);
        let own = one(Box::new(ch.to_lowercase())).unwrap_or(ch);
        [upper as u32, lower as u32, own as u32]
    }

    fn same_letter(a: u32, b: u32, unicode: bool) -> bool {
        a == b || cases(a, unicode).contains(&b) || cases(b, unicode).contains(&a)
    }

    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Class {
        Digit, Word, Space, Horizontal, Vertical,
        Alpha, Lower, Upper, Alnum, Ascii, Blank, Cntrl, Graph, Print, Punct, Xdigit,
        /// General category: one letter or two.
        Category(u8, u8), Cased, AnyChar, Xan, Xps, Xwd, Xuc,
    }

    fn in_class(class: Class, c: u32, ucp: bool) -> bool {
        use Class::*;
        let wide = ucp && c > 127;
        let ascii = |f: fn(&u8) -> bool| c < 128 && f(&(c as u8));
        let first = || category(c)[0];
        match class {
            Digit => ascii(u8::is_ascii_digit) || wide && &category(c) == b"Nd",
            Word => ascii(|b| b.is_ascii_alphanumeric() || *b == b'_') || wide && (matches!(first(), b'L' | b'N') || matches!(&category(c), b"Mn" | b"Pc")),
            Space => matches!(c, 9..=13 | 32) || wide && (c == 0x85 || first() == b'Z'),
            Horizontal => matches!(c, 9 | 32 | 0xa0 | 0x1680 | 0x180e | 0x2000..=0x200a | 0x202f | 0x205f | 0x3000),
            Vertical => matches!(c, 10..=13 | 0x85 | 0x2028 | 0x2029),
            Alpha => ascii(u8::is_ascii_alphabetic) || wide && first() == b'L',
            Lower => ascii(u8::is_ascii_lowercase) || wide && &category(c) == b"Ll",
            Upper => ascii(u8::is_ascii_uppercase) || wide && &category(c) == b"Lu",
            Alnum => ascii(u8::is_ascii_alphanumeric) || wide && matches!(first(), b'L' | b'N'),
            Ascii => c < 128,
            Blank => if ucp { in_class(Horizontal, c, ucp) } else { matches!(c, 9 | 32) },
            Cntrl => ascii(u8::is_ascii_control) || wide && &category(c) == b"Cc",
            Graph => ascii(u8::is_ascii_graphic) || wide && !matches!(&category(c), b"Zs" | b"Zl" | b"Zp" | b"Cc" | b"Cs" | b"Cn"),
            Print => matches!(c, 32..=126) || wide && !matches!(&category(c), b"Zl" | b"Zp" | b"Cc" | b"Cs" | b"Cn"),
            Punct => ascii(u8::is_ascii_punctuation) || wide && first() == b'P',
            Xdigit => ascii(u8::is_ascii_hexdigit),
            Category(a, b) => { let k = category(c); k[0] == a && (b == 0 || k[1] == b) }
            Cased => matches!(&category(c), b"Lu" | b"Ll" | b"Lt"),
            AnyChar => true,
            Xan => matches!(first(), b'L' | b'N'),
            Xps => matches!(c, 9..=13 | 0x85) || first() == b'Z',
            Xwd => c == 95 || matches!(first(), b'L' | b'N') || matches!(&category(c), b"Mn" | b"Pc"),
            Xuc => matches!(c, 0x24 | 0x40 | 0x60 | 0xa0..=0xd7ff | 0xe000..),
        }
    }

    #[derive(Debug)]
    struct Set { bits: [u64; 4], ranges: Vec<(u32, u32)>, classes: Vec<(Class, bool)>, negated: bool, caseless: bool, ucp: bool, unicode: bool }

    impl Set {
        fn new(ranges: Vec<(u32, u32)>, classes: Vec<(Class, bool)>, negated: bool, caseless: bool, o: &Options) -> Self {
            let mut s = Set { bits: [0; 4], ranges, classes, negated, caseless, ucp: o.ucp, unicode: o.utf || o.ucp };
            for c in 0..256u32 { if s.slow(c) { s.bits[c as usize / 64] |= 1 << (c % 64); } }
            s
        }
        fn slow(&self, c: u32) -> bool {
            let has = |c: u32| self.ranges.iter().any(|r| (r.0..=r.1).contains(&c)) || self.classes.iter().any(|(k, neg)| in_class(*k, c, self.ucp) != *neg);
            (has(c) || self.caseless && cases(c, self.unicode).into_iter().any(has)) != self.negated
        }
        fn has(&self, c: u32) -> bool {
            if c < 256 { self.bits[c as usize / 64] >> (c % 64) & 1 == 1 } else { self.slow(c) }
        }
    }

    // ---- Syntax tree ----------------------------------------------------------

    /// Something that consumes exactly one character.
    #[derive(Clone, Debug)]
    enum One { Char(u32), Letter(u32), Dot, All, Byte, Set(Rc<Set>) }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum Greed { Greedy, Lazy, Possessive }

    #[derive(Clone, Debug)]
    enum Node {
        One(One),
        Seq(Vec<Node>),
        Alt(Vec<Node>),
        Group(usize, Box<Node>),
        Repeat(Box<Node>, u32, u32, Greed),
        Assert(Assertion),
        Keep,
        Look { behind: bool, negated: bool, body: Box<Node>, at: usize },
        Atomic(Box<Node>),
        Cond(Condition, Box<Node>, Box<Node>, Option<CompileError>),
        Call(GroupRef, usize),
        Backref(GroupRef, bool, usize),
        AnyNewline,
        Grapheme,
        Fail, Accept, Commit, Prune, Skip, Then,
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum Assertion { LineStart, LineEnd, Caret, SubjectStart, SubjectEnd, SubjectEndNl, SearchStart, Word, NotWord, StrictEnd }

    #[derive(Clone, Debug)]
    enum GroupRef { Number(usize), Name(String) }

    #[derive(Clone, Debug)]
    enum Condition { Group(GroupRef, usize), Recursion(Option<GroupRef>, usize), Define, Look(Box<Node>), Never }

    const INFINITE: u32 = u32::MAX;

    #[derive(Clone, Copy)]
    struct Flags { i: bool, m: bool, s: bool, x: bool, xx: bool, n: bool, j: bool, u: bool }

    struct Parser<'a> {
        p: Vec<u32>,
        /// Byte offset of each character, for error positions.
        at: Vec<usize>,
        i: usize,
        o: &'a mut Options,
        f: Flags,
        groups: usize,
        names: Vec<(String, usize)>,
        depth: usize,
    }

    const MISSING_DIGITS: &str = "digits missing after \\x or in \\x{} or \\o{} or \\N{U+}";

    type Parsed<T> = Result<T, CompileError>;

    impl Parser<'_> {
        fn error<T>(&self, text: &str) -> Parsed<T> { self.error_at(text, self.i) }
        fn error_at<T>(&self, text: &str, i: usize) -> Parsed<T> { Err((text.into(), self.at[i.min(self.p.len())])) }
        fn peek(&self) -> Option<char> { self.p.get(self.i).map(|c| char::from_u32(*c).unwrap_or('\u{fffd}')) }
        fn is(&self, text: &str) -> bool { self.p[self.i..].iter().copied().take(text.len()).eq(text.bytes().map(u32::from)) }
        fn eat(&mut self, text: &str) -> bool { let yes = self.is(text); if yes { self.i += text.len(); } yes }
        fn unicode(&self) -> bool { self.o.utf || self.o.ucp }

        fn start_options(&mut self) -> Parsed<()> {
            while self.is("(*") {
                let start = self.i;
                let rest: String = self.p[self.i + 2..].iter().take_while(|c| **c != b')' as u32).filter_map(|c| char::from_u32(*c)).collect();
                match rest.as_str() {
                    "UTF" => { if self.o.never_utf { return self.error_at("using UTF is disabled by the application", start + 6); } self.o.utf = true; }
                    "UCP" => self.o.ucp = true,
                    "CR" => self.o.newline = Newline::Cr, "LF" => self.o.newline = Newline::Lf, "CRLF" => self.o.newline = Newline::CrLf,
                    "ANYCRLF" => self.o.newline = Newline::AnyCrLf, "ANY" => self.o.newline = Newline::Any, "NUL" => self.o.newline = Newline::Nul,
                    "BSR_ANYCRLF" => self.o.bsr_anycrlf = true, "BSR_UNICODE" => self.o.bsr_anycrlf = false,
                    "NO_START_OPT" | "NO_AUTO_POSSESS" | "NO_JIT" | "NO_DOTSTAR_ANCHOR" => {}
                    s if s.starts_with("LIMIT_") && s.split_once('=').is_some_and(|(_, n)| n.parse::<u32>().is_ok()) => {}
                    _ => return Ok(()),
                }
                self.i += rest.len() + 3;
            }
            Ok(())
        }

        fn alternatives(&mut self) -> Parsed<Node> {
            self.depth += 1;
            if self.depth > 250 { return self.error("parentheses are too deeply nested"); }
            let saved = self.f;
            let mut alts = vec![];
            loop {
                alts.push(self.sequence()?);
                if !self.eat("|") { break; }
            }
            self.f = saved;
            self.depth -= 1;
            Ok(if alts.len() == 1 { alts.pop().unwrap() } else { Node::Alt(alts) })
        }

        fn skip_extended(&mut self) -> Parsed<()> {
            loop {
                if self.is("(?#") {
                    match self.p[self.i..].iter().position(|c| *c == b')' as u32) {
                        Some(n) => self.i += n + 1,
                        None => { self.i = self.p.len(); return self.error("missing ) after (?# comment"); }
                    }
                } else if self.f.x && self.peek().is_some_and(|c| in_class(Class::Space, c as u32, false)) {
                    self.i += 1;
                } else if self.f.x && self.is("#") {
                    while let Some(c) = self.peek() { self.i += 1; if c == '\n' { break; } }
                } else { return Ok(()); }
            }
        }

        fn sequence(&mut self) -> Parsed<Node> {
            let mut items: Vec<Node> = vec![];
            loop {
                self.skip_extended()?;
                let Some(c) = self.peek() else { break };
                if c == '|' || c == ')' { break; }
                if self.eat("\\E") { continue; }
                if self.eat("\\Q") {
                    let mut quoted = vec![];
                    while self.i < self.p.len() && !self.eat("\\E") { quoted.push(self.literal(self.p[self.i])); self.i += 1; }
                    if let Some(last) = quoted.pop() { items.extend(quoted); let last = self.quantified(last)?; items.push(last); }
                    continue;
                }
                if self.quantifier()?.is_some() {
                    return self.error("quantifier does not follow a repeatable item");
                }
                let node = self.atom()?;
                // Option settings are not items.
                let Some(node) = node else { continue };
                self.skip_extended()?;
                if matches!(node, Node::Assert(_) | Node::Keep | Node::Fail | Node::Accept | Node::Commit | Node::Prune | Node::Skip | Node::Then) {
                    if self.quantifier()?.is_some() { return self.error("quantifier does not follow a repeatable item"); }
                    items.push(node);
                } else { let node = self.quantified(node)?; items.push(node); }
            }
            Ok(if items.len() == 1 { items.pop().unwrap() } else { Node::Seq(items) })
        }

        fn quantified(&mut self, node: Node) -> Parsed<Node> {
            self.skip_extended()?;
            let Some((min, max)) = self.quantifier()? else { return Ok(node) };
            let greed = if self.eat("+") { Greed::Possessive } else if self.eat("?") != self.f.u { Greed::Lazy } else { Greed::Greedy };
            Ok(Node::Repeat(Box::new(node), min, max, greed))
        }

        /// Parse ?, *, + or {n,m}. A malformed {} is literal text.
        fn quantifier(&mut self) -> Parsed<Option<(u32, u32)>> {
            let simple = match self.peek() { Some('?') => (0, 1), Some('*') => (0, INFINITE), Some('+') => (1, INFINITE), Some('{') => {
                let mut j = self.i + 1;
                let digit = |j: usize| self.p.get(j).filter(|c| (48..58).contains(*c));
                let spaces = |j: &mut usize| while matches!(self.p.get(*j), Some(32 | 9)) { *j += 1; };
                let number = |j: &mut usize| -> Parsed<Option<u32>> {
                    let from = *j;
                    let mut n = 0u32;
                    while let Some(c) = digit(*j) {
                        n = n * 10 + c - 48;
                        *j += 1;
                        if n > 65535 { return self.error_at("number too big in {} quantifier", *j); }
                    }
                    Ok((*j > from).then_some(n))
                };
                // Check the shape first: errors only apply to a well-formed quantifier.
                let mut k = j;
                spaces(&mut k); let a = k; while digit(k).is_some() { k += 1; } let has_min = k > a; spaces(&mut k);
                let mut has_max = false;
                if self.p.get(k) == Some(&44) { k += 1; spaces(&mut k); let b = k; while digit(k).is_some() { k += 1; } has_max = k > b; spaces(&mut k); }
                if self.p.get(k) != Some(&125) || !has_min && !has_max { return Ok(None); }
                spaces(&mut j);
                let min = number(&mut j)?;
                spaces(&mut j);
                let (min, max) = if self.p[j] == 44 {
                    j += 1; spaces(&mut j);
                    let max = number(&mut j)?;
                    spaces(&mut j);
                    (min.unwrap_or(0), max.unwrap_or(INFINITE))
                } else { (min.unwrap(), min.unwrap()) };
                if min > max { return self.error_at("numbers out of order in {} quantifier", j); }
                self.i = j + 1;
                return Ok(Some((min, max)));
            } _ => return Ok(None) };
            self.i += 1;
            Ok(Some(simple))
        }

        fn literal(&self, c: u32) -> Node {
            let letter = self.f.i && cases(c, self.unicode()).iter().any(|o| *o != c);
            Node::One(if letter { One::Letter(c) } else { One::Char(c) })
        }

        fn set(&self, class: Class, negated: bool) -> Node { Node::One(One::Set(Rc::new(Set::new(vec![], vec![(class, negated)], false, false, self.o)))) }

        fn atom(&mut self) -> Parsed<Option<Node>> {
            let c = self.p[self.i];
            self.i += 1;
            Ok(Some(match char::from_u32(c).unwrap_or('\u{fffd}') {
                '.' => Node::One(if self.f.s { One::All } else { One::Dot }),
                '^' => Node::Assert(if self.f.m { Assertion::LineStart } else { Assertion::Caret }),
                '$' => Node::Assert(if self.f.m { Assertion::LineEnd } else if self.o.dollar_endonly { Assertion::StrictEnd } else { Assertion::SubjectEndNl }),
                '[' => return self.class().map(Some),
                '(' => return self.group(),
                '\\' => return self.escape().map(Some),
                _ => self.literal(c),
            }))
        }

        fn hex(&mut self, max: usize) -> u32 {
            let mut n = 0;
            for _ in 0..max {
                let Some(d) = self.peek().and_then(|c| c.to_digit(16)) else { break };
                n = n * 16 + d;
                self.i += 1;
            }
            n
        }

        /// Digits in the given base up to the closing brace.
        fn braced_code(&mut self, base: u32) -> Parsed<u32> {
            let (mut n, mut any) = (0u32, false);
            while matches!(self.peek(), Some(' ' | '\t')) { self.i += 1; }
            while let Some(d) = self.peek().and_then(|c| c.to_digit(base)) {
                n = n.saturating_mul(base).saturating_add(d);
                self.i += 1;
                any = true;
                self.check_code(n)?;
            }
            while matches!(self.peek(), Some(' ' | '\t')) { self.i += 1; }
            if !any && self.peek().is_none_or(|c| c == '}') { return self.error(MISSING_DIGITS); }
            if !self.eat("}") {
                self.i = (self.i + 1).min(self.p.len());
                return self.error(if base == 16 { "non-hex character in \\x{} (closing brace missing?)" } else { "non-octal character in \\o{} (closing brace missing?)" });
            }
            if self.o.utf && (0xd800..0xe000).contains(&n) { self.i -= 1; return self.error("disallowed Unicode code point (>= 0xd800 && <= 0xdfff)"); }
            Ok(n)
        }
        fn check_code(&self, n: u32) -> Parsed<()> {
            if n > if self.o.utf { 0x10ffff } else { 255 } { return self.error("character code point value in \\x{} or \\o{} is too large"); }
            Ok(())
        }

        /// Escapes that stand for one character, in or out of a class.
        fn char_escape(&mut self, c: char, in_class: bool) -> Parsed<Option<u32>> {
            Ok(Some(match c {
                'a' => 7, 'e' => 27, 'f' => 12, 'n' => 10, 'r' => 13, 't' => 9,
                'x' => if self.eat("{") { self.braced_code(16)? } else {
                    if !self.peek().is_some_and(|c| c.is_ascii_hexdigit()) { return self.error(MISSING_DIGITS); }
                    self.hex(2)
                },
                'o' => { if !self.eat("{") { return self.error("missing opening brace after \\o"); } self.braced_code(8)? }
                'c' => {
                    let Some(c) = self.peek() else { return self.error("\\c at end of pattern") };
                    self.i += 1;
                    if !(' '..='~').contains(&c) { return self.error("\\c must be followed by a printable ASCII character"); }
                    (c.to_ascii_uppercase() as u32) ^ 64
                }
                '0'..='7' if c == '0' || in_class => {
                    let mut n = c as u32 - 48;
                    for _ in 0..2 { let Some(d) = self.peek().and_then(|c| c.to_digit(8)) else { break }; n = n * 8 + d; self.i += 1; }
                    if n > 255 && !self.o.utf { return self.error("octal value is greater than \\377 in 8-bit non-UTF-8 mode"); }
                    n
                }
                c if !c.is_ascii_alphanumeric() => self.p[self.i - 1],
                _ => return Ok(None),
            }))
        }

        fn class_escape(&mut self, c: char) -> Parsed<Option<(Class, bool)>> {
            let class = match c.to_ascii_lowercase() {
                'd' => Class::Digit, 'w' => Class::Word, 's' => Class::Space, 'h' => Class::Horizontal, 'v' => Class::Vertical,
                'p' => {
                    let mut negated = c == 'P';
                    let bad = "malformed \\P or \\p sequence";
                    let name: String = if self.eat("{") {
                        if self.eat("^") { negated = !negated; }
                        let Some(n) = self.p[self.i..].iter().position(|c| *c == b'}' as u32) else { self.i = self.p.len(); return self.error(bad) };
                        let name = self.p[self.i..self.i + n].iter().filter_map(|c| char::from_u32(*c)).filter(|c| !matches!(c, ' ' | '_' | '-')).collect();
                        self.i += n + 1;
                        name
                    } else {
                        let Some(c) = self.peek() else { return self.error(bad) };
                        self.i += 1;
                        c.to_string()
                    };
                    let class = match name.to_ascii_lowercase().as_str() {
                        "any" => Class::AnyChar, "l&" | "lc" => Class::Cased, "xan" => Class::Xan, "xsp" | "xps" => Class::Xps, "xwd" => Class::Xwd, "xuc" => Class::Xuc,
                        k @ ("c" | "l" | "m" | "n" | "p" | "s" | "z" | "cc" | "cf" | "cn" | "co" | "cs" | "ll" | "lm" | "lo" | "lt" | "lu" | "mc" | "me" | "mn"
                            | "nd" | "nl" | "no" | "pc" | "pd" | "pe" | "pf" | "pi" | "po" | "ps" | "sc" | "sk" | "sm" | "so" | "zl" | "zp" | "zs") => {
                            let k = k.as_bytes();
                            // Caseless matching does not tell the cases apart.
                            if self.f.i && matches!(k, b"lu" | b"ll" | b"lt") { Class::Cased } else { Class::Category(k[0].to_ascii_uppercase(), k.get(1).copied().unwrap_or(0)) }
                        }
                        _ => return self.error("unknown property after \\P or \\p"),
                    };
                    return Ok(Some((class, negated)));
                }
                _ => return Ok(None),
            };
            Ok(Some((class, c.is_ascii_uppercase())))
        }

        fn escape(&mut self) -> Parsed<Node> {
            let Some(c) = self.peek() else { return self.error("\\ at end of pattern") };
            self.i += 1;
            if let Some((class, negated)) = self.class_escape(c)? { return Ok(self.set(class, negated)); }
            if let Some(code) = self.char_escape(c, false)? { return Ok(self.literal(code)); }
            Ok(match c {
                'b' => Node::Assert(Assertion::Word), 'B' => Node::Assert(Assertion::NotWord),
                'A' => Node::Assert(Assertion::SubjectStart), 'z' => Node::Assert(Assertion::StrictEnd),
                'Z' => Node::Assert(Assertion::SubjectEnd), 'G' => Node::Assert(Assertion::SearchStart),
                'K' => Node::Keep, 'R' => Node::AnyNewline, 'X' => Node::Grapheme, 'C' => Node::One(One::Byte),
                'N' => {
                    if self.is("{U+") {
                        self.i += 3;
                        if !self.o.utf { while self.peek().is_some_and(|c| c.is_ascii_hexdigit()) { self.i += 1; } if self.is("}") { self.i += 1; }
                            return self.error("\\N{U+dddd} is supported only in Unicode (UTF) mode"); }
                        let code = self.braced_code(16)?;
                        return Ok(self.literal(code));
                    }
                    if self.is("{") && { let at = self.i; let q = self.quantifier()?.is_none(); self.i = at; q } { self.i += 1; return self.unsupported(); }
                    Node::One(One::Dot)
                }
                'F' | 'L' | 'l' | 'U' | 'u' => return self.unsupported(),
                '1'..='9' => {
                    // A back reference if below 10 or if that many groups exist; else octal.
                    let from = self.i - 1;
                    let mut n = c as usize - 48;
                    while let Some(d) = self.peek().and_then(|c| c.to_digit(10)) { n = (n * 10 + d as usize).min(1 << 20); self.i += 1; }
                    if n < 10 || c >= '8' || n <= self.groups { return Ok(Node::Backref(GroupRef::Number(n), self.f.i, self.at[self.i])); }
                    self.i = from;
                    let mut code = 0;
                    for _ in 0..3 { let Some(d) = self.peek().and_then(|c| c.to_digit(8)) else { break }; code = code * 8 + d; self.i += 1; }
                    if code > 255 && !self.o.utf { return self.error("octal value is greater than \\377 in 8-bit non-UTF-8 mode"); }
                    self.literal(code)
                }
                'g' => {
                    let missing = "\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number";
                    match self.peek() {
                        Some(open @ ('<' | '\'')) => {
                            self.i += 1;
                            let close = if open == '<' { '>' } else { '\'' };
                            let start = self.i;
                            let target = if self.peek().is_some_and(|c| c.is_ascii_digit() || c == '+' || c == '-') { self.group_number()? } else { GroupRef::Name(self.name(close)?) };
                            if matches!(target, GroupRef::Number(_)) && !self.eat(&close.to_string()) { return self.error("syntax error in subpattern number (missing terminator?)"); }
                            Node::Call(target, self.at[start])
                        }
                        Some('{') => {
                            self.i += 1;
                            let numeric = self.peek().is_some_and(|c| c.is_ascii_digit() || c == '-' || c == '+');
                            let open = self.i - 1;
                            let target = if numeric { let n = self.group_number().map_err(|(t, at)| if t.starts_with("reference") { (t, self.at[open]) } else { (t, at) })?; if !self.eat("}") { return self.error(missing); } n } else { GroupRef::Name(self.name('}')?) };
                            if matches!(target, GroupRef::Number(0)) { return self.error("reference to non-existent subpattern"); }
                            Node::Backref(target, self.f.i, self.at[self.i])
                        }
                        Some(c) if c.is_ascii_digit() || c == '-' || c == '+' => { let n = self.group_number()?; Node::Backref(n, self.f.i, self.at[self.i]) }
                        _ => return self.error(missing),
                    }
                }
                'k' => {
                    let close = match self.peek() { Some('<') => '>', Some('{') => '}', Some('\'') => '\'', _ => return self.error("\\k is not followed by a braced, angle-bracketed, or quoted name") };
                    self.i += 1;
                    let at = self.at[self.i];
                    let name = self.name(close)?;
                    Node::Backref(GroupRef::Name(name), self.f.i, at)
                }
                _ => return self.error("unrecognized character follows \\"),
            })
        }

        fn unsupported<T>(&self) -> Parsed<T> { self.error("PCRE2 does not support \\F, \\L, \\l, \\N{name}, \\U, or \\u") }

        /// An absolute or relative group number.
        fn group_number(&mut self) -> Parsed<GroupRef> {
            let sign = self.peek().filter(|c| matches!(c, '+' | '-'));
            if sign.is_some() { self.i += 1; }
            let (mut n, mut any) = (0usize, false);
            while let Some(d) = self.peek().and_then(|c| c.to_digit(10)) {
                n = n * 10 + d as usize; self.i += 1; any = true;
                if n > 65535 { return self.error("subpattern number is too big"); }
            }
            if !any { return self.error("digit expected after (?+ or (?-"); }
            if sign.is_some() && n == 0 { return self.error("a relative value of zero is not allowed"); }
            Ok(GroupRef::Number(match sign {
                Some('-') => { if n > self.groups { return self.error("reference to non-existent subpattern"); } self.groups + 1 - n }
                Some(_) => self.groups + n,
                None => n,
            }))
        }

        fn name(&mut self, close: char) -> Parsed<String> {
            let mut name = String::new();
            if self.peek().is_some_and(|c| c.is_ascii_digit()) { self.i += 1; return self.error("subpattern name must start with a non-digit"); }
            while let Some(c) = self.peek().filter(|c| in_class(Class::Word, *c as u32, self.o.utf)) {
                name.push(c);
                self.i += 1;
                if name.chars().count() > 128 { return self.error("subpattern name is too long (maximum 128 code units)"); }
            }
            if name.is_empty() { return self.error("subpattern name expected"); }
            if close == ')' && self.peek().is_none() { return self.error("missing closing parenthesis"); }
            if self.peek() != Some(close) { return self.error("syntax error in subpattern name (missing terminator?)"); }
            self.i += 1;
            Ok(name)
        }

        fn close(&mut self) -> Parsed<()> { if self.eat(")") { Ok(()) } else { self.error("missing closing parenthesis") } }

        fn capture(&mut self, name: Option<String>) -> Parsed<Node> {
            self.groups += 1;
            let n = self.groups;
            if let Some(name) = name {
                let clash = self.names.iter().any(|(old, i)| *old == name && *i != n);
                if clash && !self.f.j { return self.error_at("two named subpatterns have the same name (PCRE2_DUPNAMES not set)", self.i); }
                if self.names.iter().any(|(old, i)| *i == n && *old != name) { return self.error_at("different names for subpatterns of the same number are not allowed", self.i); }
                if !self.names.contains(&(name.clone(), n)) { self.names.push((name, n)); }
            }
            let body = self.alternatives()?;
            self.close()?;
            Ok(Node::Group(n, Box::new(body)))
        }

        fn look(&mut self, behind: bool, negated: bool) -> Parsed<Node> {
            let start = self.at[self.p[..self.i].iter().rposition(|c| *c == b'(' as u32).unwrap_or(0)];
            let body = self.alternatives()?;
            self.close()?;
            Ok(Node::Look { behind, negated, body: Box::new(body), at: start })
        }

        fn verb(&mut self) -> Parsed<Node> {
            let start = self.i;
            while self.peek().is_some_and(|c| c != ')') { self.i += 1; }
            let name: String = self.p[start..self.i].iter().filter_map(|c| char::from_u32(*c)).collect();
            let word_end = start + name.chars().take_while(|c| c.is_ascii_uppercase() || *c == '_').count();
            // Marks have no visible effect in Erlang.
            let (verb, mark) = name.split_once(':').map_or((name.as_str(), None), |(v, m)| (v, Some(m)));
            let node = match verb {
                "" | "MARK" if mark.is_some_and(|m| !m.is_empty()) => Node::Look { behind: false, negated: false, body: Box::new(Node::Seq(vec![])), at: 0 },
                "ACCEPT" => Node::Accept, "F" | "FAIL" => Node::Fail, "COMMIT" => Node::Commit, "PRUNE" => Node::Prune, "SKIP" => Node::Skip, "THEN" => Node::Then,
                "MARK" | "" if self.i < self.p.len() && mark.is_none_or(str::is_empty) && (verb == "MARK" || mark.is_some()) => return self.error_at("(*MARK) must have an argument", start + verb.len()),
                _ => return self.error_at("(*VERB) not recognized or malformed", word_end),
            };
            self.close()?;
            Ok(node)
        }

        fn group(&mut self) -> Parsed<Option<Node>> {
            if self.eat("*") {
                if self.i == self.p.len() { return self.error("quantifier does not follow a repeatable item"); }
                if self.peek().is_some_and(|c| c.is_ascii_lowercase()) {
                    // The long spellings of (?= and the like.
                    let name: String = self.p[self.i..].iter().map_while(|c| char::from_u32(*c).filter(|c| in_class(Class::Word, *c as u32, false))).collect();
                    self.i += name.len();
                    if self.i == self.p.len() { return self.error("missing closing parenthesis"); }
                    let look = match name.as_str() {
                        "atomic" => None,
                        "pla" | "positive_lookahead" => Some((false, false)), "nla" | "negative_lookahead" => Some((false, true)),
                        "plb" | "positive_lookbehind" => Some((true, false)), "nlb" | "negative_lookbehind" => Some((true, true)),
                        _ => return self.error("(*alpha_assertion) not recognized"),
                    };
                    if !self.eat(":") { return self.error("(*alpha_assertion) not recognized"); }
                    return if let Some((behind, negated)) = look { self.look(behind, negated).map(Some) } else {
                        let body = self.alternatives()?;
                        self.close()?;
                        Ok(Some(Node::Atomic(Box::new(body))))
                    };
                }
                return self.verb().map(Some);
            }
            if !self.eat("?") {
                if self.f.n { let body = self.alternatives()?; self.close()?; return Ok(Some(non_capturing(body))); }
                return self.capture(None).map(Some);
            }
            let Some(c) = self.peek() else { return self.error("missing closing parenthesis") };
            self.i += 1;
            Ok(Some(match c {
                ':' => { let body = self.alternatives()?; self.close()?; non_capturing(body) }
                '>' => { let body = self.alternatives()?; self.close()?; Node::Atomic(Box::new(body)) }
                '|' => {
                    // Every alternative numbers its groups from the same point.
                    let (first, saved) = (self.groups, self.f);
                    let (mut most, mut alts) = (first, vec![]);
                    loop {
                        self.groups = first;
                        alts.push(self.sequence()?);
                        most = most.max(self.groups);
                        if !self.eat("|") { break; }
                    }
                    self.groups = most;
                    self.f = saved;
                    self.close()?;
                    Node::Alt(alts)
                }
                '=' => self.look(false, false)?,
                '!' => self.look(false, true)?,
                '<' if self.eat("=") => self.look(true, false)?,
                '<' if self.eat("!") => self.look(true, true)?,
                '<' | '\'' => { let name = self.name(if c == '<' { '>' } else { '\'' })?; self.capture(Some(name))? }
                'P' => match self.peek() {
                    Some('<') => { self.i += 1; let name = self.name('>')?; self.capture(Some(name))? }
                    Some('=') => { self.i += 1; let at = self.at[self.i]; let name = self.name(')')?; Node::Backref(GroupRef::Name(name), self.f.i, at) }
                    Some('>') => { self.i += 1; let at = self.at[self.i]; let name = self.name(')')?; Node::Call(GroupRef::Name(name), at) }
                    None => return self.error("missing closing parenthesis"),
                    _ => { self.i += 1; return self.error("unrecognized character after (?P"); }
                },
                '&' => { let at = self.at[self.i]; let name = self.name(')')?; Node::Call(GroupRef::Name(name), at) }
                'R' => { if !self.eat(")") { return self.error("(?R (recursive pattern call) must be followed by a closing parenthesis"); } Node::Call(GroupRef::Number(0), 0) }
                'C' => {
                    while self.peek().is_some_and(|c| c.is_ascii_digit()) { self.i += 1; }
                    if !self.eat(")") { return self.error("closing parenthesis for (?C expected"); }
                    return Ok(None);
                }
                '(' => self.conditional()?,
                c if c.is_ascii_digit() || matches!(c, '+' | '-') && self.peek().is_some_and(|d| d.is_ascii_digit()) => {
                    self.i -= 1;
                    let n = self.group_number()?;
                    let at = self.at[self.i];
                    self.close()?;
                    Node::Call(n, at)
                }
                _ => { self.i -= 1; return self.settings(); }
            }))
        }

        /// (?ims) for the rest of the group, or (?ims:...).
        fn settings(&mut self) -> Parsed<Option<Node>> {
            let saved = self.f;
            let mut on = true;
            if self.eat("^") { self.f = Flags { i: false, m: false, s: false, x: false, xx: false, n: false, ..self.f }; }
            loop {
                let Some(c) = self.peek() else { return self.error("missing closing parenthesis") };
                self.i += 1;
                match c {
                    '-' if on => on = false,
                    '-' => return self.error("invalid hyphen in option setting"),
                    '+' if self.peek().is_none() => return self.error("missing closing parenthesis"),
                    'i' => self.f.i = on, 'm' => self.f.m = on, 's' => self.f.s = on, 'n' => self.f.n = on, 'a' => { if self.peek().is_some_and(|c| matches!(c, 'D' | 'S' | 'W' | 'P' | 'T')) { self.i += 1; } } 'J' => self.f.j = on, 'U' => self.f.u = on,
                    'x' => { self.f.x = on; self.f.xx = self.eat("x") && on; }
                    ')' => return Ok(None),
                    ':' => { let body = self.alternatives()?; self.close()?; self.f = saved; return Ok(Some(non_capturing(body))); }
                    _ => return self.error("unrecognized character after (? or (?-"),
                }
            }
        }

        fn conditional(&mut self) -> Parsed<Node> {
            let start = self.i;
            if self.i == self.p.len() { return self.error("missing closing parenthesis"); }
            let open = self.at[start - 3];
            let condition = if self.is("?=") || self.is("?!") || self.is("?<=") || self.is("?<!") {
                Condition::Look(Box::new(self.group()?.unwrap()))
            } else {
                let named = self.p[self.i..].iter().position(|c| in_class(Class::Word, *c, true)).unwrap_or(0);
                let named = if self.is("R&") { 2 } else { named };
                let at = if self.peek().is_some_and(|c| c.is_ascii_digit() || matches!(c, '+' | '-')) { self.at[self.i - 1] } else { self.at[self.i + named] };
                let condition = if self.eat("DEFINE)") { self.i -= 1; Condition::Define }
                else if self.eat("R&") { let name = self.name(')')?; self.i -= 1; Condition::Recursion(Some(GroupRef::Name(name)), at) }
                else if self.is("R") && self.p.get(self.i + 1).is_some_and(|c| *c == 41 || (48..58).contains(c)) {
                    self.i += 1;
                    if self.is(")") { Condition::Recursion(None, at) } else { Condition::Recursion(Some(self.group_number()?), at) }
                }
                else if self.peek().is_some_and(|c| c.is_ascii_digit() || matches!(c, '+' | '-')) {
                    let n = self.group_number()?;
                    if matches!(n, GroupRef::Number(0)) { return self.error("reference to non-existent subpattern"); }
                    Condition::Group(n, at)
                }
                else if let Some(open @ ('<' | '\'')) = self.peek() { self.i += 1; let name = self.name(if open == '<' { '>' } else { '\'' })?; Condition::Group(GroupRef::Name(name), at) }
                else if self.is("VERSION") { while self.peek().is_some_and(|c| c != ')') { self.i += 1; } Condition::Never }
                else { let name = self.name(')')?; self.i -= 1; Condition::Group(GroupRef::Name(name), at) };
                if !self.eat(")") { return self.error("missing closing parenthesis for condition"); }
                condition
            };
            let saved = self.f;
            let yes = self.sequence()?;
            let no = if self.eat("|") { self.sequence()? } else { Node::Seq(vec![]) };
            self.f = saved;
            // Reported after unknown references.
            let mut bad = None;
            if define_has_branch(&condition, &no) { bad = Some(("DEFINE subpattern contains more than one branch", self.at[start])); }
            while self.eat("|") { self.sequence()?; bad = Some(("conditional subpattern contains more than two branches", open)); }
            self.f = saved;
            let bad = bad.map(|(text, at)| (text.to_string(), at));
            self.close()?;
            Ok(Node::Cond(condition, Box::new(yes), Box::new(no), bad))
        }

        fn class(&mut self) -> Parsed<Node> {
            if self.is("[:<:]]") || self.is("[:>:]]") {
                let start = self.is("[:<:]]");
                self.i += 6;
                let word = |negated| Box::new(self.set(Class::Word, negated));
                let look = |behind, negated, body| Node::Look { behind, negated, body, at: 0 };
                return Ok(Node::Seq(vec![look(true, start, word(false)), look(false, !start, word(false))]));
            }
            let negated = self.eat("^");
            let (mut ranges, mut classes, mut first) = (vec![], vec![], true);
            let mut quoting = false;
            loop {
                let Some(c) = self.peek() else { return self.error("missing terminating ] for character class") };
                if quoting { if self.eat("\\E") { quoting = false; continue; } }
                else if self.eat("\\Q") { quoting = true; continue; }
                else if self.eat("\\E") { continue; }
                if c == ']' && !first && !quoting { self.i += 1; break; }
                first = false;
                if !quoting && self.f.xx && matches!(c, ' ' | '\t') { self.i += 1; continue; }
                if !quoting && (self.is("[:") || self.is("[.") || self.is("[=")) {
                    if let Some(class) = self.posix()? { classes.push(class); self.no_range()?; continue; }
                }
                let low = if quoting { self.i += 1; c as u32 } else {
                    match self.class_item()? { Ok(c) => c, Err(class) => { classes.push(class); self.no_range()?; continue; } }
                };
                // a-z, unless the hyphen comes last
                if !quoting && self.is("-") && self.p.get(self.i + 1).is_some_and(|c| *c != b']' as u32) {
                    self.i += 1;
                    if self.is("[:") { if self.posix()?.is_some() { return self.error("invalid range in character class"); } }
                    let high = match self.class_item()? { Ok(c) => c, Err(_) => return self.error("invalid range in character class") };
                    if high < low { return self.error("range out of order in character class"); }
                    ranges.push((low, high));
                } else { ranges.push((low, low)); }
            }
            Ok(Node::One(One::Set(Rc::new(Set::new(ranges, classes, negated, self.f.i, self.o)))))
        }

        /// A hyphen after \d or [:alpha:] must not look like a range.
        fn no_range(&mut self) -> Parsed<()> {
            if self.is("-") && self.p.get(self.i + 1).is_some_and(|c| *c != b']' as u32) { self.i += 1; return self.error("invalid range in character class"); }
            Ok(())
        }

        fn class_item(&mut self) -> Parsed<Result<u32, (Class, bool)>> {
            let c = self.p[self.i];
            self.i += 1;
            if c != b'\\' as u32 { return Ok(Ok(c)); }
            let Some(c) = self.peek() else { return self.error("\\ at end of pattern") };
            self.i += 1;
            if let Some(class) = self.class_escape(c)? { return Ok(Err(class)); }
            if c == 'b' { return Ok(Ok(8)); }
            if let Some(code) = self.char_escape(c, true)? { return Ok(Ok(code)); }
            match c {
                'N' => self.error("\\N is not supported in a class"),
                'R' | 'X' | 'B' => self.error("escape sequence is invalid in character class"),
                'F' | 'L' | 'l' | 'U' | 'u' => self.unsupported(),
                _ => self.error("unrecognized character follows \\"),
            }
        }

        fn posix(&mut self) -> Parsed<Option<(Class, bool)>> {
            let kind = self.p[self.i + 1];
            let from = self.i + 2;
            let mut j = from;
            while self.p.get(j).is_some_and(|c| *c != kind && !matches!(*c, 93 | 92 | 91)) { j += 1; }
            if self.p.get(j) != Some(&kind) || self.p.get(j + 1) != Some(&93) { return Ok(None); }
            if kind != b':' as u32 { return self.error_at("POSIX collating elements are not supported", j + 2); }
            let mut name: String = self.p[from..j].iter().filter_map(|c| char::from_u32(*c)).collect();
            let negated = name.starts_with('^');
            if negated { name.remove(0); }
            let class = match name.as_str() {
                "alpha" => Class::Alpha, "lower" => Class::Lower, "upper" => Class::Upper, "alnum" => Class::Alnum, "ascii" => Class::Ascii,
                "blank" => Class::Blank, "cntrl" => Class::Cntrl, "digit" => Class::Digit, "graph" => Class::Graph, "print" => Class::Print,
                "punct" => Class::Punct, "space" => Class::Space, "word" => Class::Word, "xdigit" => Class::Xdigit,
                _ => return self.error_at("unknown POSIX class name", j + 2),
            };
            self.i = j + 2;
            Ok(Some((class, negated)))
        }
    }

    fn define_has_branch(c: &Condition, no: &Node) -> bool { matches!(c, Condition::Define) && !matches!(no, Node::Seq(v) if v.is_empty()) }

    /// Keeps a quantifier from reaching into the group.
    fn non_capturing(body: Node) -> Node { if matches!(body, Node::Alt(_)) { body } else { Node::Alt(vec![body]) } }

    /// The most characters a node can match, None if unlimited or unknown.
    fn max_length(n: &Node, groups: &HashMap<usize, &Node>, depth: usize) -> Option<usize> {
        Some(match n {
            Node::One(_) => 1,
            Node::Seq(v) => v.iter().map(|n| max_length(n, groups, depth)).sum::<Option<usize>>()?,
            Node::Alt(v) => v.iter().map(|n| max_length(n, groups, depth)).collect::<Option<Vec<_>>>()?.into_iter().max().unwrap_or(0),
            Node::Group(_, b) | Node::Atomic(b) => max_length(b, groups, depth)?,
            Node::Repeat(b, _, max, _) => { let n = max_length(b, groups, depth)?; if n == 0 { 0 } else if *max == INFINITE { return None } else { n * *max as usize } }
            Node::Cond(_, a, b, _) => max_length(a, groups, depth)?.max(max_length(b, groups, depth)?),
            Node::AnyNewline => 2,
            Node::Call(GroupRef::Number(g), _) | Node::Backref(GroupRef::Number(g), ..) if depth < 20 => max_length(groups.get(g)?, groups, depth + 1)?,
            Node::Call(..) | Node::Backref(..) | Node::Grapheme => return None,
            _ => 0,
        })
    }

    // ---- Program --------------------------------------------------------------

    #[derive(Debug)]
    enum Op {
        One(One),
        /// Repetition of a single character.
        Run(One, u32, u32, Greed),
        Jump(usize),
        /// Try the first address, then the second.
        Split(usize, usize),
        Save(usize),
        /// End of a group that can be called as a subroutine.
        Return(usize),
        LoopStart(usize),
        /// Slot, min, max, lazy, exit address. The body follows a LoopEnter.
        Loop(usize, u32, u32, bool, usize),
        LoopEnter(usize),
        Assert(Assertion),
        Keep,
        /// Lookaround: behind, negated, longest match, address after it.
        Look(bool, bool, usize, usize),
        Atomic(usize),
        SubEnd,
        IfGroup(Vec<usize>, usize),
        IfRecursion(Option<Vec<usize>>, usize),
        /// Address of the lookaround and of the other branch.
        IfLook(usize),
        Call(usize),
        Backref(Vec<usize>, bool),
        AnyNewline,
        Grapheme,
        Fail, Accept, Commit, Prune, Skip,
        /// Start of the last alternative; go to the next alternative after a failure.
        Branch, Then(usize),
        Match,
    }

    pub struct Regex {
        code: Vec<Op>,
        entries: Vec<usize>,
        loops: usize,
        pub groups: usize,
        /// Whether the unicode option was given, rather than (*UTF).
        pub unicode: bool,
        /// Sorted by name.
        pub names: Vec<(String, usize)>,
        pub options: Options,
        /// Bytes a match can start with, when known.
        first: Option<[bool; 256]>,
    }

    struct Emitter<'a> {
        code: Vec<Op>, entries: Vec<usize>, loops: usize, names: &'a [(String, usize)], groups: usize,
        bodies: HashMap<usize, &'a Node>,
        /// The enclosing alternative, for (*THEN).
        branch: usize,
        /// Enclosing groups, which (*ACCEPT) closes.
        open: Vec<usize>,
    }

    impl Emitter<'_> {
        fn resolve(&self, r: &GroupRef, at: usize) -> Parsed<Vec<usize>> {
            let found: Vec<usize> = match r {
                GroupRef::Number(n) => if *n <= self.groups { vec![*n] } else { vec![] },
                GroupRef::Name(name) => self.names.iter().filter(|(n, _)| n == name).map(|(_, i)| *i).collect(),
            };
            if found.is_empty() { Err(("reference to non-existent subpattern".into(), at)) } else { Ok(found) }
        }

        fn emit(&mut self, node: &Node) -> Parsed<()> {
            match node {
                Node::One(o) => self.code.push(Op::One(o.clone())),
                Node::Seq(v) => for n in v { self.emit(n)?; },
                Node::Alt(v) => {
                    let (mut ends, outer) = (vec![], self.branch);
                    for (i, n) in v.iter().enumerate() {
                        // A single alternative is only a group.
                        if v.len() > 1 { self.branch = self.code.len(); self.code.push(Op::Branch); }
                        self.emit(n)?;
                        if i + 1 == v.len() { break; }
                        ends.push(self.code.len());
                        self.code.push(Op::Fail);
                        self.code[self.branch] = Op::Split(self.branch + 1, self.code.len());
                    }
                    self.branch = outer;
                    let end = self.code.len();
                    for e in ends { self.code[e] = Op::Jump(end); }
                }
                Node::Group(n, body) => {
                    self.entries[*n] = self.code.len();
                    self.code.push(Op::Save(2 * n));
                    self.open.push(*n);
                    self.emit(body)?;
                    self.open.pop();
                    self.code.push(Op::Save(2 * n + 1));
                    self.code.push(Op::Return(*n));
                }
                Node::Repeat(_, _, 0, _) => {
                    // Never runs, but its groups can still be called.
                    let Node::Repeat(body, ..) = node else { unreachable!() };
                    let jump = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code[jump] = Op::Jump(self.code.len());
                }
                Node::Repeat(body, min, max, greed) => {
                    if let Node::One(o) = &**body { self.code.push(Op::Run(o.clone(), *min, *max, *greed)); return Ok(()); }
                    if (*min, *max) == (1, 1) { return self.emit(body); }
                    let atomic = self.code.len();
                    if *greed == Greed::Possessive { self.code.push(Op::Fail); }
                    let slot = self.loops;
                    self.loops += 1;
                    self.code.push(Op::LoopStart(slot));
                    let test = self.code.len();
                    self.code.push(Op::Fail);
                    self.code.push(Op::LoopEnter(slot));
                    self.emit(body)?;
                    self.code.push(Op::Jump(test));
                    self.code[test] = Op::Loop(slot, *min, *max, *greed == Greed::Lazy, self.code.len());
                    if *greed == Greed::Possessive { self.code.push(Op::SubEnd); self.code[atomic] = Op::Atomic(self.code.len()); }
                }
                Node::Assert(a) => self.code.push(Op::Assert(*a)),
                Node::Keep => self.code.push(Op::Keep),
                Node::Look { behind, negated, body, at: start } => {
                    let at = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code.push(Op::SubEnd);
                    let longest = if *behind {
                        match max_length(body, &self.bodies, 0) {
                            None => return Err(("length of lookbehind assertion is not limited".into(), *start)),
                            Some(n) if n > 255 => return Err(("branch too long in variable-length lookbehind assertion".into(), *start)),
                            Some(n) => n,
                        }
                    } else { 0 };
                    self.code[at] = Op::Look(*behind, *negated, longest, self.code.len());
                }
                Node::Atomic(body) => {
                    let at = self.code.len();
                    self.code.push(Op::Fail);
                    self.emit(body)?;
                    self.code.push(Op::SubEnd);
                    self.code[at] = Op::Atomic(self.code.len());
                }
                Node::Cond(condition, yes, no, bad) => {
                    let test = self.code.len();
                    self.code.push(Op::Fail);
                    if let Condition::Look(look) = condition { self.emit(look)?; }
                    self.emit(yes)?;
                    let jump = self.code.len();
                    self.code.push(Op::Fail);
                    let other = self.code.len();
                    self.code[test] = match condition {
                        Condition::Group(r, at) => Op::IfGroup(self.resolve(r, *at)?, other),
                        Condition::Recursion(None, _) => Op::IfRecursion(None, other),
                        Condition::Recursion(Some(r), at) => Op::IfRecursion(Some(self.resolve(r, *at)?), other),
                        Condition::Look(_) => Op::IfLook(other),
                        Condition::Define | Condition::Never => Op::Jump(other),
                    };
                    if let Some(e) = bad { return Err(e.clone()); }
                    self.emit(no)?;
                    self.code[jump] = Op::Jump(self.code.len());
                }
                Node::Call(r, at) => { let g = self.resolve(r, *at)?[0]; self.code.push(Op::Call(g)); }
                Node::Backref(r, caseless, at) => { let g = self.resolve(r, *at)?; self.code.push(Op::Backref(g, *caseless)); }
                Node::AnyNewline => self.code.push(Op::AnyNewline),
                Node::Grapheme => self.code.push(Op::Grapheme),
                Node::Fail => self.code.push(Op::Fail),
                Node::Accept => {
                    self.code.extend(self.open.iter().rev().map(|n| Op::Save(2 * n + 1)));
                    self.code.push(Op::Accept);
                }
                Node::Commit => self.code.push(Op::Commit),
                Node::Prune => self.code.push(Op::Prune),
                Node::Skip => self.code.push(Op::Skip),
                Node::Then => self.code.push(if self.branch == usize::MAX { Op::Prune } else { Op::Then(self.branch) }),
            }
            Ok(())
        }
    }

    fn collect_groups<'a>(n: &'a Node, found: &mut HashMap<usize, &'a Node>) {
        match n {
            Node::Group(g, body) => { found.insert(*g, body); collect_groups(body, found); }
            Node::Seq(v) | Node::Alt(v) => v.iter().for_each(|n| collect_groups(n, found)),
            Node::Repeat(b, ..) | Node::Atomic(b) | Node::Look { body: b, .. } => collect_groups(b, found),
            Node::Cond(_, a, b, _) => { collect_groups(a, found); collect_groups(b, found); }
            _ => {}
        }
    }

    /// Add the bytes a node can start with. Returns whether it may match nothing,
    /// or None when the set cannot be told.
    fn first_bytes(n: &Node, o: &Options, set: &mut [bool; 256]) -> Option<bool> {
        match n {
            Node::One(one) => {
                for b in 0..256u32 {
                    // In UTF-8 a non-ASCII character starts with some byte above 127.
                    if o.utf && b > 127 { set[b as usize] |= !matches!(one, One::Char(c) if *c < 128); continue; }
                    set[b as usize] |= match one {
                        One::Char(c) => *c == b, One::Letter(c) => same_letter(*c, b, o.utf || o.ucp), One::Set(s) => s.has(b), _ => true,
                    };
                }
                Some(false)
            }
            Node::Seq(v) => { for n in v { if !first_bytes(n, o, set)? { return Some(false); } } Some(true) }
            Node::Alt(v) => { let mut empty = false; for n in v { empty |= first_bytes(n, o, set)?; } Some(empty) }
            Node::Group(_, b) | Node::Atomic(b) => first_bytes(b, o, set),
            Node::Repeat(b, min, _, _) => Some(first_bytes(b, o, set)? || *min == 0),
            Node::Assert(_) => Some(true),
            _ => None,
        }
    }

    fn decode(bytes: &[u8]) -> (u32, usize) {
        let b = bytes[0] as u32;
        let tail = |i: usize| bytes.get(i).map_or(0, |b| *b as u32 & 63);
        match b {
            0..=0xbf => (b, 1),
            0xc0..=0xdf => ((b & 31) << 6 | tail(1), 2),
            0xe0..=0xef => ((b & 15) << 12 | tail(1) << 6 | tail(2), 3),
            _ => ((b & 7) << 18 | tail(1) << 12 | tail(2) << 6 | tail(3), 4),
        }
    }

    fn check_utf8(bytes: &[u8]) -> Parsed<()> {
        let Err(e) = std::str::from_utf8(bytes) else { return Ok(()) };
        let at = e.valid_up_to();
        let rest = &bytes[at..];
        let len = match rest[0] { 0x80..=0xbf => 0, 0xc0..=0xdf => 2, 0xe0..=0xef => 3, 0xf0..=0xf7 => 4, 0xf8..=0xfb => 5, 0xfc | 0xfd => 6, _ => 7 };
        let good = rest.iter().skip(1).take_while(|b| **b & 0xc0 == 0x80).count() + 1;
        let text = match len {
            0 => "isolated byte with 0x80 bit set".to_string(),
            7 => "illegal byte (0xfe or 0xff)".into(),
            _ if good < len && good == rest.len() => format!("{} byte{} missing at end", len - good, if len - good == 1 { "" } else { "s" }),
            _ if good < len => format!("byte {} top bits not 0x80", good + 1),
            5 | 6 => format!("{len}-byte character is not allowed (RFC 3629)"),
            _ => match decode(rest).0 {
                0xd800..=0xdfff => "code points 0xd800-0xdfff are not defined".into(),
                0x110000.. => "code points greater than 0x10ffff are not defined".into(),
                _ => format!("overlong {len}-byte sequence"),
            },
        };
        Err((format!("UTF-8 error: {text}"), at))
    }

    impl Regex {
        /// `pattern` is UTF-8 when `options.utf`, otherwise any bytes.
        pub fn new(pattern: &[u8], mut options: Options) -> Result<Regex, CompileError> {
            let unicode = options.utf;
            let (mut p, mut at, mut i) = (vec![], vec![], 0);
            // (*UTF) may come after other options at the start.
            let start = pattern.split_inclusive(|&c| c == b')').take_while(|o| o.starts_with(b"(*"));
            let utf = options.utf || !options.never_utf && start.into_iter().any(|o| o == b"(*UTF)");
            if utf { check_utf8(pattern)?; }
            while i < pattern.len() {
                let (c, n) = if utf { decode(&pattern[i..]) } else { (pattern[i] as u32, 1) };
                p.push(c); at.push(i); i += n;
            }
            at.push(pattern.len());
            let o = &options;
            let f = Flags { i: o.caseless, m: o.multiline, s: o.dotall, x: o.extended, xx: false, n: o.no_auto_capture, j: o.dupnames, u: o.ungreedy };
            let mut parser = Parser { p, at, i: 0, o: &mut options, f, groups: 0, names: vec![], depth: 0 };
            parser.start_options()?;
            let node = parser.alternatives()?;
            if parser.eat(")") { return parser.error("unmatched closing parenthesis"); }
            let (groups, mut names) = (parser.groups, std::mem::take(&mut parser.names));
            names.sort();
            let mut bodies = HashMap::new();
            collect_groups(&node, &mut bodies);
            let mut e = Emitter { code: vec![], entries: vec![0; groups + 1], loops: 0, names: &names, groups, bodies, branch: usize::MAX, open: vec![] };
            e.emit(&node)?;
            e.code.push(Op::Match);
            let (code, entries, loops) = (e.code, e.entries, e.loops);
            let mut set = [false; 256];
            let first = (first_bytes(&node, &options, &mut set) == Some(false)).then_some(set);
            Ok(Regex { unicode, code, entries, loops, groups, names, options, first })
        }

        /// Search from a byte offset. Err means that the match limit was reached.
        pub fn run(&self, subject: &[u8], offset: usize, run: RunOptions) -> Result<Option<Captures>, ()> {
            let mut m = Matcher {
                re: self, s: subject, run, newline: run.newline.unwrap_or(self.options.newline), offset, start: offset,
                caps: vec![usize::MAX; 2 * self.groups + 2], loops: vec![(0, usize::MAX); self.loops], stack: vec![], frame: None,
                steps: 0, limit: run.match_limit.unwrap_or(10_000_000), control: Control::None,
            };
            let anchored = run.anchored || self.options.anchored;
            let mut start = offset;
            loop {
                if !anchored {
                    if let Some(first) = &self.first {
                        loop {
                            let part = &subject[start..subject.len().min(start + (64 << 10))];
                            let next = part.iter().position(|b| first[*b as usize]);
                            fiber::work(next.unwrap_or(part.len()));
                            match next { Some(n) => { start += n; break; } None if part.is_empty() => return Ok(None), None => start += part.len() }
                        }
                        if self.options.utf { while start < subject.len() && subject[start] & 0xc0 == 0x80 { start += 1; } }
                    }
                }
                if self.options.firstline && (offset..start).any(|i| m.newline_at(i).is_some()) { return Ok(None); }
                fiber::work(20);
                m.start = start;
                m.caps.fill(usize::MAX);
                m.loops.fill((0, usize::MAX));
                m.caps[0] = start;
                m.control = Control::None;
                // Endless recursion is an error of its own, not the match limit.
                let end = match m.exec(0, start) { Err(()) if m.limit == 0 && run.match_limit != Some(0) => return Ok(None), r => r? };
                if let Some(end) = end {
                    m.caps[1] = end;
                    let pair = |c: &[usize]| (c[0] != usize::MAX && c[1] != usize::MAX).then_some((c[0], c[1]));
                    return Ok(Some(m.caps[..2 * self.groups + 2].chunks(2).map(pair).collect()));
                }
                m.stack.clear();
                m.frame = None;
                match m.control { Control::Commit => return Ok(None), Control::Skip(to) if to > start => { start = to; if anchored { return Ok(None); } continue; } _ => {} }
                if anchored || start >= subject.len() { return Ok(None); }
                start += if self.options.utf { decode(&subject[start..]).1 } else { 1 };
                // A match cannot start in the middle of CRLF.
                if subject[start - 1] == b'\r' && subject.get(start) == Some(&b'\n') && matches!(m.newline, Newline::CrLf | Newline::Any | Newline::AnyCrLf)
                    && !matches!(self.code[0], Op::One(One::Char(10 | 13))) && m.newline_at(start - 1) == Some(2) { start += 1; }
            }
        }
    }

    // ---- Matcher --------------------------------------------------------------

    /// A subroutine call: where to continue and what to restore.
    struct Frame { group: usize, back: usize, pos: usize, caps: Vec<usize>, loops: Vec<(u32, usize)>, prev: Option<Rc<Frame>> }

    enum Choice {
        Try(usize, usize, Option<Rc<Frame>>),
        /// Give back one character at a time: address after, lowest and current position.
        Shrink(usize, usize, usize, Option<Rc<Frame>>),
        /// Take one more character: address of the Run, position, how many are left.
        Grow(usize, usize, u32, Option<Rc<Frame>>),
        Cap(usize, usize),
        Loop(usize, (u32, usize)),
        AllCaps(Vec<usize>, Vec<(u32, usize)>),
        Stop(Control),
        Branch(usize), Then(usize),
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Control { None, Commit, Prune, Skip(usize) }

    struct Matcher<'a> {
        re: &'a Regex, s: &'a [u8], run: RunOptions, newline: Newline,
        /// Where the search and this attempt started.
        offset: usize, start: usize,
        caps: Vec<usize>, loops: Vec<(u32, usize)>, stack: Vec<Choice>, frame: Option<Rc<Frame>>,
        steps: u64, limit: u64, control: Control,
    }

    impl Matcher<'_> {
        fn next(&self, pos: usize) -> Option<(u32, usize)> {
            let b = *self.s.get(pos)?;
            if b < 128 || !self.re.options.utf { return Some((b as u32, pos + 1)); }
            let (c, n) = decode(&self.s[pos..]);
            Some((c, pos + n))
        }
        fn back(&self, mut pos: usize) -> usize {
            pos -= 1;
            if self.re.options.utf { while pos > 0 && self.s[pos] & 0xc0 == 0x80 { pos -= 1; } }
            pos
        }

        /// Length of the newline at a position.
        fn newline_at(&self, pos: usize) -> Option<usize> {
            let crlf = self.s[pos.min(self.s.len())..].starts_with(b"\r\n");
            let (c, end) = self.next(pos)?;
            let one = Some(end - pos);
            match self.newline {
                Newline::Lf => if c == 10 { one } else { None },
                Newline::Cr => if c == 13 { one } else { None },
                Newline::Nul => if c == 0 { one } else { None },
                Newline::CrLf => crlf.then_some(2),
                Newline::AnyCrLf => if crlf { Some(2) } else if matches!(c, 10 | 13) { one } else { None },
                Newline::Any => if crlf { Some(2) } else if in_class(Class::Vertical, c, false) { one } else { None },
            }
        }
        fn after_newline(&self, pos: usize) -> bool {
            if pos == 0 { return false; }
            let prev = self.back(pos);
            if self.newline == Newline::CrLf { return pos >= 2 && &self.s[pos - 2..pos] == b"\r\n"; }
            // Between CR and LF is not after a newline.
            self.newline_at(prev).is_some_and(|n| prev + n == pos)
        }

        fn one(&self, one: &One, pos: usize) -> Option<usize> {
            if let One::Byte = one { return (pos < self.s.len()).then_some(pos + 1); }
            let (c, end) = self.next(pos)?;
            let yes = match one {
                One::Char(x) => *x == c,
                One::Letter(x) => same_letter(*x, c, self.re.options.utf || self.re.options.ucp),
                One::Set(s) => s.has(c),
                One::Dot => self.newline_at(pos).is_none(),
                One::All | One::Byte => true,
            };
            yes.then_some(end)
        }

        fn word(&self, pos: usize) -> bool { self.next(pos).is_some_and(|(c, _)| in_class(Class::Word, c, self.re.options.ucp)) }

        fn holds(&self, a: Assertion, pos: usize) -> bool {
            let end = self.s.len();
            let before_last = || self.newline_at(pos).is_some_and(|n| pos + n == end);
            match a {
                Assertion::SubjectStart => pos == 0,
                Assertion::Caret => pos == 0 && !self.run.notbol,
                Assertion::LineStart => if pos == 0 { !self.run.notbol } else { pos < end && self.after_newline(pos) },
                Assertion::LineEnd => if pos == end { !self.run.noteol } else { self.newline_at(pos).is_some() && !(self.s[pos] == b'\n' && pos > 0 && self.s[pos - 1] == b'\r' && self.newline_at(pos - 1) == Some(2)) },
                Assertion::SubjectEndNl => !self.run.noteol && (pos == end || before_last()),
                Assertion::SubjectEnd => pos == end || before_last(),
                Assertion::StrictEnd => pos == end,
                Assertion::SearchStart => pos == self.offset,
                Assertion::Word | Assertion::NotWord => {
                    let around = (pos > 0 && self.word(self.back(pos))) != self.word(pos);
                    around == (a == Assertion::Word)
                }
            }
        }
        fn set_cap(&mut self, slot: usize, value: usize) { self.stack.push(Choice::Cap(slot, self.caps[slot])); self.caps[slot] = value; }
        fn set_loop(&mut self, slot: usize, value: (u32, usize)) { self.stack.push(Choice::Loop(slot, self.loops[slot])); self.loops[slot] = value; }

        /// Undo everything done since `base`.
        fn unwind(&mut self, base: usize) { while self.stack.len() > base { let c = self.stack.pop().unwrap(); self.undo(c); } }
        fn undo(&mut self, c: Choice) {
            match c {
                Choice::Cap(i, v) => self.caps[i] = v,
                Choice::Loop(i, v) => self.loops[i] = v,
                Choice::AllCaps(c, l) => { self.caps = c; self.loops = l; }
                _ => {}
            }
        }

        /// Go back to the latest choice above `base`.
        fn retry(&mut self, base: usize) -> Option<(usize, usize)> {
            while self.stack.len() > base {
                fiber::work(8);
                match self.stack.pop().unwrap() {
                    Choice::Try(pc, pos, frame) => { self.frame = frame; return Some((pc, pos)); }
                    Choice::Shrink(pc, low, pos, frame) => {
                        let pos = self.back(pos);
                        self.frame = frame.clone();
                        if pos > low { self.stack.push(Choice::Shrink(pc, low, pos, frame)); }
                        return Some((pc, pos));
                    }
                    Choice::Grow(pc, pos, left, frame) => {
                        let Op::Run(one, ..) = &self.re.code[pc] else { unreachable!() };
                        let Some(pos) = self.one(one, pos) else { continue };
                        self.frame = frame.clone();
                        if left > 1 { self.stack.push(Choice::Grow(pc, pos, if left == INFINITE { left } else { left - 1 }, frame)); }
                        return Some((pc + 1, pos));
                    }
                    Choice::Then(branch) => {
                        let next = if let Op::Split(_, next) = self.re.code[branch] { next } else { usize::MAX };
                        while self.stack.len() > base {
                            match self.stack.last() {
                                Some(Choice::Try(pc, ..)) if *pc == next => break,
                                Some(Choice::Branch(b)) if *b == branch => break,
                                _ => { let c = self.stack.pop().unwrap(); self.undo(c); }
                            }
                        }
                    }
                    Choice::Stop(c) => { self.control = c; self.unwind(base); return None; }
                    other => self.undo(other),
                }
            }
            None
        }

        /// Run a nested program. On success only its captures stay on the stack.
        fn nested(&mut self, pc: usize, pos: usize) -> Result<Option<usize>, ()> {
            let base = self.stack.len();
            let frame = self.frame.clone();
            let result = self.exec(pc, pos)?;
            self.frame = frame;
            if result.is_some() {
                let kept: Vec<Choice> = self.stack.drain(base..).filter(|c| matches!(c, Choice::Cap(..) | Choice::Loop(..) | Choice::AllCaps(..))).collect();
                self.stack.extend(kept);
            }
            Ok(result)
        }

        fn look(&mut self, pc: usize, pos: usize) -> Result<bool, ()> {
            let Op::Look(behind, negated, longest, _) = self.re.code[pc] else { unreachable!() };
            let base = self.stack.len();
            let mut found = false;
            if behind {
                let mut from = pos;
                for n in 0..=longest {
                    if n > 0 { if from == 0 { break; } from = self.back(from); }
                    // The body must end exactly here.
                    let mark = self.stack.len();
                    let frame = self.frame.clone();
                    let mut end = self.exec(pc + 1, from)?;
                    while end.is_some_and(|e| e != pos) {
                        end = match self.retry(mark) { Some((pc, p)) => self.exec_from(pc, p, mark)?, None => None };
                    }
                    self.frame = frame;
                    if end.is_some() { found = true; break; }
                    self.unwind(mark);
                    if self.control != Control::None { break; }
                }
                if found {
                    let kept: Vec<Choice> = self.stack.drain(base..).filter(|c| matches!(c, Choice::Cap(..) | Choice::Loop(..) | Choice::AllCaps(..))).collect();
                    self.stack.extend(kept);
                }
            } else { found = self.nested(pc + 1, pos)?.is_some(); }
            if self.control != Control::None && negated { self.control = Control::None; }
            if negated && found { self.unwind(base); }
            Ok(found != negated)
        }

        fn exec(&mut self, pc: usize, pos: usize) -> Result<Option<usize>, ()> { let base = self.stack.len(); self.exec_from(pc, pos, base) }

        fn exec_from(&mut self, mut pc: usize, mut pos: usize, base: usize) -> Result<Option<usize>, ()> {
            let re = self.re;
            'run: loop {
                let ok = 'step: {
                    match &re.code[pc] {
                        Op::One(one) => match self.one(one, pos) { Some(p) => pos = p, None => break 'step false },
                        Op::Run(one, min, max, greed) => {
                            let mut n = 0;
                            while n < *min { match self.one(one, pos) { Some(p) => pos = p, None => break 'step false } n += 1; }
                            if n < *max {
                                if *greed == Greed::Lazy {
                                    self.stack.push(Choice::Grow(pc, pos, if *max == INFINITE { INFINITE } else { max - n }, self.frame.clone()));
                                } else {
                                    let low = pos;
                                    while n < *max { if n & 1023 == 1023 { fiber::work(2048); } let Some(p) = self.one(one, pos) else { break }; pos = p; n = n.saturating_add(1); }
                                    if pos > low && *greed == Greed::Greedy { self.stack.push(Choice::Shrink(pc + 1, low, pos, self.frame.clone())); }
                                }
                            }
                        }
                        Op::Jump(to) => { pc = *to; continue 'run; }
                        Op::Split(a, b) => { self.stack.push(Choice::Try(*b, pos, self.frame.clone())); pc = *a; continue 'run; }
                        Op::Save(slot) => {
                            // The start is only visible once the group ends.
                            if slot % 2 == 0 { self.set_loop_start(*slot, pos); } else { self.close_group(*slot, pos); }
                        }
                        Op::Return(group) => {
                            if self.frame.as_ref().is_some_and(|f| f.group == *group) { pc = self.leave(); continue 'run; }
                        }
                        Op::LoopStart(slot) => self.set_loop(*slot, (0, usize::MAX)),
                        Op::Loop(slot, min, max, lazy, exit) => {
                            let (n, last) = self.loops[*slot];
                            if n >= *min && (n >= *max || last == pos && n > 0) { pc = *exit; continue 'run; }
                            if n >= *min {
                                let other = if *lazy { pc + 1 } else { *exit };
                                self.stack.push(Choice::Try(other, pos, self.frame.clone()));
                                if *lazy { pc = *exit; continue 'run; }
                            }
                        }
                        Op::LoopEnter(slot) => { let n = self.loops[*slot].0; self.set_loop(*slot, (n.saturating_add(1), pos)); }
                        Op::Assert(a) => if !self.holds(*a, pos) { break 'step false },
                        Op::Keep => self.set_cap(0, pos),
                        Op::Look(.., after) => { if !self.look(pc, pos)? { break 'step false } pc = *after; continue 'run; }
                        Op::Atomic(after) => match self.nested(pc + 1, pos)? { Some(p) => { pos = p; pc = *after; continue 'run; } None => break 'step false },
                        Op::SubEnd => return Ok(Some(pos)),
                        Op::IfGroup(groups, other) => if !groups.iter().any(|g| self.caps[2 * g + 1] != usize::MAX) { pc = *other; continue 'run; },
                        Op::IfRecursion(groups, other) => {
                            let inside = match (&self.frame, groups) { (Some(f), Some(g)) => g.contains(&f.group), (Some(_), None) => true, _ => false };
                            if !inside { pc = *other; continue 'run; }
                        }
                        Op::IfLook(other) => {
                            let Op::Look(.., after) = re.code[pc + 1] else { unreachable!() };
                            pc = if self.look(pc + 1, pos)? { after } else { *other };
                            continue 'run;
                        }
                        Op::Call(group) => {
                            // The same call at the same place would never end.
                            let (mut f, mut depth) = (&self.frame, 0);
                            while let Some(frame) = f { depth += 1; if frame.group == *group && frame.pos == pos || depth > 5000 { self.limit = 0; return Err(()); } f = &frame.prev; }
                            self.frame = Some(Rc::new(Frame { group: *group, back: pc + 1, pos, caps: self.caps.clone(), loops: self.loops.clone(), prev: self.frame.take() }));
                            pc = re.entries[*group];
                            continue 'run;
                        }
                        Op::Backref(groups, caseless) => {
                            let Some(g) = groups.iter().find(|g| self.caps[2 * **g + 1] != usize::MAX) else { break 'step false };
                            let (from, to) = (self.caps[2 * g], self.caps[2 * g + 1]);
                            let mut at = from;
                            while at < to {
                                let (Some((a, n)), Some((b, p))) = (self.next(at), self.next(pos)) else { break 'step false };
                                if a != b && !(*caseless && same_letter(a, b, re.options.utf || re.options.ucp)) { break 'step false }
                                (at, pos) = (n, p);
                            }
                        }
                        Op::AnyNewline => {
                            // Atomic: CRLF is never split.
                            if self.s[pos..].starts_with(b"\r\n") { pos += 2; } else {
                                match self.next(pos) {
                                    Some((c, p)) if if re.options.bsr_anycrlf { matches!(c, 10 | 13) } else { in_class(Class::Vertical, c, false) } => pos = p,
                                    _ => break 'step false,
                                }
                            }
                        }
                        Op::Grapheme => match self.grapheme(pos) { Some(p) => pos = p, None => break 'step false },
                        Op::Fail => break 'step false,
                        Op::Branch => self.stack.push(Choice::Branch(pc)),
                        Op::Then(branch) => self.stack.push(Choice::Then(*branch)),
                        Op::Commit => self.stack.push(Choice::Stop(Control::Commit)),
                        Op::Prune => self.stack.push(Choice::Stop(Control::Prune)),
                        Op::Skip => self.stack.push(Choice::Stop(Control::Skip(pos))),
                        Op::Accept | Op::Match => {
                            if self.frame.is_some() && matches!(re.code[pc], Op::Match | Op::Accept) { pc = self.leave(); continue 'run; }
                            let empty = pos == self.caps[0];
                            if matches!(re.code[pc], Op::Match) && empty && (self.run.notempty || self.run.notempty_atstart && pos == self.offset) { break 'step false }
                            return Ok(Some(pos));
                        }
                    }
                    true
                };
                if ok { pc += 1; continue 'run; }
                // A verb inside an assertion or atomic group ends the attempt.
                if self.control != Control::None { self.unwind(base); return Ok(None); }
                self.steps += 1;
                if self.steps > self.limit { return Err(()); }
                match self.retry(base) { Some(next) => (pc, pos) = next, None => return Ok(None) }
            }
        }

        // While a group is open its new start waits in the slot after the captures.
        fn set_loop_start(&mut self, slot: usize, pos: usize) {
            let waiting = 2 * self.re.groups + 2 + slot / 2;
            if self.caps.len() <= waiting { self.caps.resize(3 * self.re.groups + 3, usize::MAX); }
            self.set_cap(waiting, pos);
        }
        fn close_group(&mut self, slot: usize, pos: usize) {
            let start = self.caps[2 * self.re.groups + 2 + slot / 2];
            self.set_cap(slot - 1, start);
            self.set_cap(slot, pos);
        }

        /// Return from a subroutine: captures go back to what they were.
        fn leave(&mut self) -> usize {
            let frame = self.frame.take().unwrap();
            let caps = std::mem::replace(&mut self.caps, frame.caps.clone());
            let loops = std::mem::replace(&mut self.loops, frame.loops.clone());
            self.stack.push(Choice::AllCaps(caps, loops));
            self.frame = frame.prev.clone();
            frame.back
        }

        /// A character and everything that extends it, for \X.
        fn grapheme(&self, pos: usize) -> Option<usize> {
            let (first, mut end) = self.next(pos)?;
            if first == 13 && self.s.get(end) == Some(&10) { return Some(end + 1); }
            let control = |c: u32| matches!(&category(c), b"Cc" | b"Zl" | b"Zp") || c == 0xad;
            if control(first) { return Some(end); }
            let regional = |c: u32| (0x1f1e6..=0x1f1ff).contains(&c);
            let hangul = |c: u32| match c { 0x1100..=0x115f | 0xa960..=0xa97c => 1, 0x1160..=0x11a7 | 0xd7b0..=0xd7c6 => 2, 0x11a8..=0x11ff | 0xd7cb..=0xd7fb => 3,
                0xac00..=0xd7a3 => if (c - 0xac00) % 28 == 0 { 4 } else { 5 }, _ => 0 };
            let (mut last, mut flags) = (first, regional(first) as u32);
            while let Some((c, e)) = self.next(end) {
                let extends = matches!(&category(c), b"Mn" | b"Me" | b"Mc") || c == 0x200d || c == 0x200c || (0x1f3fb..=0x1f3ff).contains(&c);
                let joined = last == 0x200d && (0x2190..=0x2bff).contains(&c) || last == 0x200d && (0x1f000..=0x1faff).contains(&c);
                let syllable = matches!((hangul(last), hangul(c)), (1, 1 | 2 | 4 | 5) | (2 | 4, 2 | 3) | (3 | 5, 3));
                let pair = flags == 1 && regional(c);
                if !(extends || joined || syllable || pair) { break; }
                if pair { flags = 2; }
                (last, end) = (c, e);
            }
            Some(end)
        }
    }
}

// ============================================================================
// Distribution: the signals between nodes (dist.c, external.c)
// ============================================================================

/// The handshake, the ticks and the choice of connections are the Erlang code of kernel. The
/// VM carries the signals between connected nodes, one packet of {packet,4} for each: 112, the
/// control tuple and, in some, a second term. It asks for no atom cache nor fragments, so
/// nothing in a packet depends on the previous ones.
pub mod dist {
    use super::{decode_etf_with, encode_etf, is_true, SpawnOptions};
    use crate::*;

    /// Set in the number of a pid or port of another node.
    const EXTERNAL: u64 = 1 << 63;
    /// Set too when the number is an index in `Nodes::wide`.
    const WIDE: u64 = 1 << 62;

    /// The names of the nodes, by which the pids of others are known.
    pub struct Nodes {
        pub this: AtomId,
        pub creation: u32,
        list: Vec<(AtomId, u32)>,
        /// Identifiers that do not fit: node, number and serial.
        wide: Vec<(usize, u64, u32)>,
    }

    pub fn is_external(id: u64) -> bool { id & EXTERNAL != 0 }

    thread_local! {
        /// The table of this thread, to compare terms without it at hand.
        static NODES: std::cell::Cell<*const Nodes> = const { std::cell::Cell::new(std::ptr::null()) };
    }

    // SAFETY: only for terms of other nodes, which come from the table: it sets this for each one,
    // and the VM does not move after it starts to run.
    fn nodes() -> &'static Nodes { unsafe { &*NODES.get() } }

    fn cmp_nodes(a: (AtomId, u32), b: (AtomId, u32)) -> Ordering { cmp_atoms(a.0, b.0).then(a.1.cmp(&b.1)) }

    /// The order of pids and ports is the same in every node, which `global` counts on: by serial
    /// and number, and only then by node.
    pub fn cmp_ids(a: u64, b: u64) -> Ordering {
        if a == b || !is_external(a | b) { return a.cmp(&b); }
        let ((n1, c1, i1, s1), (n2, c2, i2, s2)) = (nodes().parts(a), nodes().parts(b));
        (s1, i1).cmp(&(s2, i2)).then_with(|| cmp_nodes((n1, c1), (n2, c2)))
    }

    /// References go by node first, then from their last word to the first.
    pub fn cmp_refs(a: &Term, b: &Term) -> Ordering {
        let remote = |t: &Term| matches!(t, Term::Handle(h) if matches!(h.resource, Resource::Remote(..)));
        if !remote(a) && !remote(b) { return a.ref_id().cmp(&b.ref_id()); }
        let parts = |t: &Term| match t {
            Term::Handle(h) if remote(t) => {
                let Resource::Remote(node, words) = &h.resource else { unreachable!() };
                (nodes().list[*node], words.iter().rev().copied().skip_while(|w| *w == 0).collect::<Vec<u32>>())
            }
            _ => {
                let id = t.ref_id().unwrap_or(0);
                ((nodes().this, nodes().creation), [(id >> 32) as u32, id as u32].into_iter().skip_while(|w| *w == 0).collect())
            }
        };
        let ((n1, w1), (n2, w2)) = (parts(a), parts(b));
        cmp_nodes(n1, n2).then_with(|| w1.len().cmp(&w2.len())).then_with(|| w1.cmp(&w2))
    }

    impl Nodes {
        pub fn new(this: AtomId) -> Self { Nodes { this, creation: 0, list: vec![], wide: vec![] } }

        fn index(&mut self, node: AtomId, creation: u32) -> usize {
            NODES.set(self);
            self.list.iter().position(|n| *n == (node, creation)).unwrap_or_else(|| {
                self.list.push((node, creation));
                self.list.len() - 1
            })
        }

        fn is_this(&self, node: AtomId, creation: u32) -> bool {
            creation == 0 && node == atom::NONODE || node == self.this && (creation == self.creation || creation == 0)
        }

        fn pack(&mut self, node: AtomId, creation: u32, number: u64, serial: u32) -> u64 {
            let index = self.index(node, creation);
            if index < 1 << 14 && number < 1 << 32 && serial < 1 << 16 {
                return EXTERNAL | (index as u64) << 48 | (serial as u64) << 32 | number;
            }
            let entry = (index, number, serial);
            let at = self.wide.iter().position(|w| *w == entry).unwrap_or_else(|| { self.wide.push(entry); self.wide.len() - 1 });
            EXTERNAL | WIDE | at as u64
        }

        fn unpack(&self, id: u64) -> (usize, u64, u32) {
            if id & WIDE != 0 { return self.wide[(id & !(EXTERNAL | WIDE)) as usize]; }
            ((id >> 48 & 0x3fff) as usize, id & 0xffff_ffff, (id >> 32) as u32 & 0xffff)
        }

        pub fn pid(&mut self, node: AtomId, creation: u32, id: u32, serial: u32) -> u64 {
            if self.is_this(node, creation) { id as u64 | (serial as u64) << 32 } else { self.pack(node, creation, id.into(), serial) }
        }

        pub fn port(&mut self, node: AtomId, creation: u32, id: u64) -> u64 {
            if self.is_this(node, creation) { id } else { self.pack(node, creation, id, 0) }
        }

        pub fn reference(&mut self, node: AtomId, creation: u32, words: Vec<u32>) -> Term {
            if self.is_this(node, creation) { return Term::Ref(words[0] as u64 | (*words.get(1).unwrap_or(&0) as u64) << 32); }
            let node = self.index(node, creation);
            // References compare by their number: one from what identifies them.
            let id = words.iter().fold(node as u64 ^ 0xcbf2_9ce4_8422_2325, |h, w| {
                let h = (h ^ *w as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
                h ^ h >> 29
            });
            Term::Handle(Rc::new(Handle { id: id | EXTERNAL, resource: Resource::Remote(node, words) }))
        }

        /// Node, creation, number and serial of a pid or port.
        pub fn parts(&self, id: u64) -> (AtomId, u32, u64, u32) {
            if !is_external(id) { return (self.this, self.creation, id & 0xffff_ffff, (id >> 32) as u32); }
            let (node, number, serial) = self.unpack(id);
            (self.list[node].0, self.list[node].1, number, serial)
        }

        pub fn node_at(&self, index: usize) -> (AtomId, u32) { self.list[index] }

        pub fn node(&self, t: &Term) -> Option<AtomId> {
            Some(match t {
                Term::Pid(id) | Term::Port(id) if is_external(*id) => self.parts(*id).0,
                Term::Handle(h) => match h.resource { Resource::Remote(n, _) => self.list[n].0, _ => self.this },
                Term::Pid(_) | Term::Port(_) | Term::Ref(_) => self.this,
                _ => return None,
            })
        }

        /// The first number of the text of a pid, port or reference: 0 for those of this node.
        pub fn text(&self, id: u64) -> String {
            if !is_external(id) { return format!("0.{id}"); }
            let (node, number, _) = self.unpack(id);
            format!("{}.{number}", node + 1)
        }

        pub fn pid_text(&self, id: u64) -> String { format!("<{}.{}>", self.text(id), if is_external(id) { self.unpack(id).2 } else { 0 }) }

        pub fn pid_from_text(&mut self, node: usize, number: u64, serial: u32) -> Option<u64> {
            if node == 0 { return (serial == 0).then_some(number); }
            let (node, creation) = *self.list.get(node - 1)?;
            Some(self.pack(node, creation, number, serial))
        }
    }

    // What peers can do, from erl_distribution_protocol.
    const PUBLISHED: u64 = 1;
    const DIST_MONITOR: u64 = 8;
    const DIST_MONITOR_NAME: u64 = 0x20;
    const SEND_SENDER: u64 = 0x80000;
    const EXIT_PAYLOAD: u64 = 0x400000;
    const UNLINK_ID: u64 = 0x2000000;
    const SPAWN: u64 = 1 << 32;
    const ALIAS: u64 = 1 << 35;
    /// Of those of OTP 29, without the atom cache (0x2000), fragments (0x800000) and priority signals.
    pub const FLAGS: i64 = 468283523004 & !(0x2000 | 0x800000 | 1 << 37);

    // Control messages.
    const LINK: i64 = 1;
    const SEND: i64 = 2;
    const EXIT: i64 = 3;
    const UNLINK: i64 = 4;
    const REG_SEND: i64 = 6;
    const GROUP_LEADER: i64 = 7;
    const EXIT2: i64 = 8;
    const MONITOR: i64 = 19;
    const DEMONITOR: i64 = 20;
    const MONITOR_EXIT: i64 = 21;
    const SEND_FROM: i64 = 22;
    const EXIT_WITH: i64 = 24;
    const EXIT2_WITH: i64 = 26;
    const MONITOR_EXIT_WITH: i64 = 28;
    const SPAWN_REQUEST: i64 = 29;
    const SPAWN_REPLY: i64 = 31;
    const ALIAS_SEND: i64 = 33;
    const UNLINK_WITH_ID: i64 = 35;
    const UNLINK_ACK: i64 = 36;

    struct Conn {
        /// The reference that net_kernel knows it by.
        id: u64,
        /// The socket. Before it, signals wait in `queue`.
        port: Option<u64>,
        flags: u64,
        queue: Vec<(Vec<Term>, Option<Term>)>,
    }

    /// A subscription of net_kernel:monitor_nodes/2.
    struct Subscriber { pid: u64, options: Option<Term> }

    struct Spawning { node: AtomId, pid: u64, link: bool, monitor: Option<Term>, options: SpawnOptions }

    #[derive(Default)]
    pub struct Dist {
        conns: BTreeMap<AtomId, Conn>,
        subscribers: Vec<Subscriber>,
        /// monitor_node/2: process and node.
        watchers: Vec<(u64, AtomId)>,
        spawning: BTreeMap<u64, Spawning>,
    }

    fn tuple(kind: i64, rest: &[Term]) -> Vec<Term> { std::iter::once(Term::Int(kind)).chain(rest.iter().cloned()).collect() }

    /// The older form of a signal, for a peer without `flags`. None: it does not understand it.
    fn adapt(flags: u64, mut control: Vec<Term>, mut payload: Option<Term>) -> Option<(Vec<Term>, Option<Term>)> {
        let Term::Int(kind) = control[0] else { return None };
        let has = |f| flags & f != 0;
        let older = match kind {
            SEND_FROM if !has(SEND_SENDER) => { control[1] = Term::Atom(atom::EMPTY); SEND }
            EXIT_WITH | EXIT2_WITH | MONITOR_EXIT_WITH if !has(EXIT_PAYLOAD) => {
                control.extend(payload.take());
                match kind { EXIT_WITH => EXIT, EXIT2_WITH => EXIT2, _ => MONITOR_EXIT }
            }
            UNLINK_WITH_ID if !has(UNLINK_ID) => { control.remove(1); UNLINK }
            ALIAS_SEND if !has(ALIAS) => return None,
            SPAWN_REQUEST if !has(SPAWN) => return None,
            _ => kind,
        };
        control[0] = Term::Int(older);
        Some((control, payload))
    }

    impl Vm {
        pub fn is_alive(&self) -> bool { self.atoms.nodes.this != atom::NONODE }

        /// The connection to a node; when there is none, net_kernel starts to make it.
        fn connection(&mut self, node: AtomId) -> Option<&mut Conn> {
            if !self.is_alive() || node == self.atoms.nodes.this { return None; }
            if !self.dist.conns.contains_key(&node) {
                let kernel = *self.registered.get(&self.atoms.lookup("net_kernel")?)?;
                let id = self.new_connection(node);
                let message = Term::tuple(vec![Term::Atom(self.intern("auto_connect")), Term::Atom(node), Term::Ref(id)]);
                let _ = self.send_msg(&Term::Pid(kernel), message);
            }
            self.dist.conns.get_mut(&node)
        }

        pub fn new_connection(&mut self, node: AtomId) -> u64 {
            if let Some(c) = self.dist.conns.get(&node) { return c.id; }
            let id = self.next_ref;
            self.next_ref += 1;
            self.dist.conns.insert(node, Conn { id, port: None, flags: 0, queue: vec![] });
            id
        }

        pub fn abort_connection(&mut self, node: AtomId, id: u64) -> bool {
            let pending = self.dist.conns.get(&node).is_some_and(|c| c.id == id && c.port.is_none());
            if pending { self.node_down(node); }
            pending
        }

        pub fn is_connected(&self, node: AtomId) -> bool { self.dist.conns.get(&node).is_some_and(|c| c.port.is_some()) }

        /// The socket of net_kernel's connection becomes the channel to the node.
        pub fn connect_node(&mut self, node: AtomId, port: u64, flags: u64) -> Option<u64> {
            if self.is_connected(node) || !self.set_dist_port(port, node) { return None; }
            let id = self.new_connection(node);
            let conn = self.dist.conns.get_mut(&node).unwrap();
            (conn.port, conn.flags) = (Some(port), flags);
            for (control, payload) in std::mem::take(&mut conn.queue) { self.signal(node, control, payload); }
            if let Some(&kernel) = self.atoms.lookup("net_kernel").and_then(|n| self.registered.get(&n)) {
                let message = Term::tuple(vec![Term::Atom(self.intern("dist_ctrlr")), Term::Port(port), Term::Atom(node), self.me()]);
                let _ = self.send_msg(&Term::Pid(kernel), message);
            }
            self.tell_subscribers("nodeup", node, flags, id);
            Some(id)
        }

        /// Send a signal to a node. False: there will be no connection.
        fn signal(&mut self, node: AtomId, control: Vec<Term>, payload: Option<Term>) -> bool {
            let Some(conn) = self.connection(node) else { return false };
            let Some(port) = conn.port else { conn.queue.push((control, payload)); return true };
            // A node of Java ends the connection if it gets one of these. The monitor stays on this
            // side, to know when the connection ends.
            let monitor = matches!(control[0], Term::Int(MONITOR | DEMONITOR));
            if monitor && conn.flags & (DIST_MONITOR | DIST_MONITOR_NAME) == 0 { return true; }
            let Some((control, payload)) = adapt(conn.flags, control, payload) else { return false };
            let mut packet = vec![112];
            packet.extend(encode_etf(&Term::tuple(control), self));
            if let Some(p) = payload { packet.extend(encode_etf(&p, self)); }
            self.send_to_port(port, &packet);
            true
        }

        /// Without net_kernel this is no longer a node: it may be one again, with another name.
        pub fn leave_network(&mut self) {
            for node in self.dist.conns.keys().copied().collect::<Vec<_>>() { self.node_down(node); }
            (self.atoms.nodes.this, self.atoms.nodes.creation) = (atom::NONODE, 0);
        }

        /// The connection ended, or could not be made.
        pub fn node_down(&mut self, node: AtomId) {
            let Some(conn) = self.dist.conns.remove(&node) else { return };
            let reason = Term::Atom(self.intern("noconnection"));
            let there = |vm: &Vm, pid: u64| is_external(pid) && vm.atoms.nodes.parts(pid).0 == node;
            // Often nobody has a pid of a node that never answered.
            let known = self.atoms.nodes.list.iter().any(|n| n.0 == node);
            for i in 0..if known { self.procs.len() } else { 0 } {
                if matches!(self.procs[i].state, ProcState::Exited(_)) { continue; }
                let lost: Vec<u64> = self.procs[i].links.iter().copied().filter(|p| there(self, *p)).collect();
                if !self.procs[i].rare.monitored_by.is_empty() {
                    let watched = std::mem::take(&mut self.procs[i].rare.monitored_by);
                    self.procs[i].rare.monitored_by = watched.into_iter().filter(|(_, m)| !there(self, m.watcher)).collect();
                }
                let pid = self.procs[i].pid;
                for other in lost {
                    self.procs[i].links.remove(&other);
                    self.deliver_exit_signal(Term::Pid(other), pid, reason.clone(), true);
                }
            }
            let lost: Vec<u64> = self.remote_monitors.iter().filter(|(_, (n, _))| *n == node).map(|(r, _)| *r).collect();
            for reference in lost {
                let (_, monitor) = self.remote_monitors.remove(&reference).unwrap();
                self.send_down(monitor, reason.clone());
            }
            let lost: Vec<u64> = self.dist.spawning.iter().filter(|(_, s)| s.node == node).map(|(r, _)| *r).collect();
            for reference in lost {
                let s = self.dist.spawning.remove(&reference).unwrap();
                s.options.reply(self, s.pid, reference, Err("noconnection"));
            }
            let (gone, kept) = std::mem::take(&mut self.dist.watchers).into_iter().partition(|w| w.1 == node);
            self.dist.watchers = kept;
            let gone: Vec<(u64, AtomId)> = gone;
            let nodedown = Term::Atom(self.intern("nodedown"));
            for (pid, _) in gone { let _ = self.send_msg(&Term::Pid(pid), Term::tuple(vec![nodedown.clone(), Term::Atom(node)])); }
            if conn.port.is_some() { self.tell_subscribers("nodedown", node, conn.flags, conn.id); }
        }

        fn tell_subscribers(&mut self, event: &str, node: AtomId, flags: u64, id: u64) {
            let visible = flags & PUBLISHED != 0;
            let kind = if visible { "visible" } else { "hidden" };
            let base = vec![Term::Atom(self.intern(event)), Term::Atom(node)];
            for i in 0..self.dist.subscribers.len() {
                let Subscriber { pid, options } = &self.dist.subscribers[i];
                let (pid, options) = (*pid, options.clone());
                let mut message = base.clone();
                if let Some(Term::Map(m)) = options {
                    let option = |vm: &mut Vm, k: &str| m.get(&OrdTerm(Term::Atom(vm.intern(k)))).cloned();
                    let wanted = match option(self, "node_type") { Some(Term::Atom(a)) => self.atoms.get(a), _ => "visible" };
                    if wanted != "all" && wanted != kind { continue; }
                    let mut info = vec![];
                    if option(self, "node_type").is_some() { info.push(("node_type", Term::Atom(self.intern(kind)))); }
                    if option(self, "connection_id").is_some() { info.push(("connection_id", Term::Int(id as i64))); }
                    if event == "nodedown" && option(self, "nodedown_reason").is_some() {
                        info.push(("nodedown_reason", Term::Atom(self.intern("connection_closed"))));
                    }
                    let info: Vec<(Term, Term)> = info.into_iter().map(|(k, v)| (Term::Atom(self.intern(k)), v)).collect();
                    message.push(if option(self, "list").is_some() { Term::list(info.into_iter().map(|(k, v)| Term::tuple(vec![k, v])).collect()) }
                        else { Term::Map(Rc::new(info.into_iter().map(|(k, v)| (OrdTerm(k), v)).collect())) });
                } else if !visible { continue; }
                let _ = self.send_msg(&Term::Pid(pid), Term::tuple(message));
            }
        }

        /// process_flag({monitor_nodes, Options}, On). Gives how many subscriptions were there.
        pub fn monitor_nodes(&mut self, pid: u64, options: Option<Term>, on: bool) -> usize {
            let same = |s: &Subscriber| s.pid == pid && match (&s.options, &options) {
                (Some(a), Some(b)) => term_eq_exact(a, b),
                (a, b) => a.is_none() && b.is_none(),
            };
            let list = &mut self.dist.subscribers;
            let before = list.iter().filter(|s| same(s)).count();
            if on { list.push(Subscriber { pid, options }); } else { list.retain(|s| !same(s)); }
            before
        }

        pub fn monitor_node(&mut self, pid: u64, node: AtomId, on: bool) {
            if !on {
                if let Some(i) = self.dist.watchers.iter().position(|w| *w == (pid, node)) { self.dist.watchers.remove(i); }
                return;
            }
            if node == self.atoms.nodes.this { return; }
            self.dist.watchers.push((pid, node));
            if self.connection(node).is_none() {
                self.dist.watchers.pop();
                let down = Term::tuple(vec![Term::Atom(self.intern("nodedown")), Term::Atom(node)]);
                let _ = self.send_msg(&Term::Pid(pid), down);
            }
        }

        /// The nodes of some of the types visible, hidden, connected, this and known, with their connections.
        pub fn nodes(&mut self, kinds: &[&str]) -> Vec<(AtomId, u64, &'static str)> {
            let has = |k| kinds.contains(&k);
            let mut out = vec![];
            for (node, c) in &self.dist.conns {
                let kind = if c.port.is_none() { "known" } else if c.flags & PUBLISHED != 0 { "visible" } else { "hidden" };
                if has("known") || has(kind) || has("connected") && kind != "known" { out.push((*node, c.id, kind)); }
            }
            if has("this") || has("known") { out.push((self.atoms.nodes.this, 0, "this")); }
            out
        }

        pub fn dist_owner_exited(&mut self, pid: u64) {
            self.dist.subscribers.retain(|s| s.pid != pid);
            self.dist.watchers.retain(|w| w.0 != pid);
        }

        fn me(&self) -> Term { Term::Pid(self.current.map_or(0, |i| self.procs[i].pid)) }

        /// Send a message to a pid, an alias or a registered name of another node.
        pub fn send_remote(&mut self, node: AtomId, to: Term, message: Term) {
            let me = self.me();
            let control = match to {
                Term::Atom(_) => tuple(REG_SEND, &[me, Term::Atom(atom::EMPTY), to]),
                Term::Pid(_) => tuple(SEND_FROM, &[me, to]),
                _ => tuple(ALIAS_SEND, &[me, to]),
            };
            self.signal(node, control, Some(message));
        }

        fn node_of(&self, pid: u64) -> AtomId { self.atoms.nodes.parts(pid).0 }

        /// Why there is no signal to a node. A pid of an earlier start of this one is of a process that
        /// ended: with noconnection, who keeps pids in the disk would wait for it to come back.
        fn unreachable(&mut self, node: AtomId) -> Term {
            let why = if node == self.atoms.nodes.this { "noproc" } else { "noconnection" };
            Term::Atom(self.intern(why))
        }

        pub fn link_remote(&mut self, pid: u64, to: u64) {
            if let Some(&i) = self.pid_to_idx.get(&pid) { self.procs[i].links.insert(to); }
            let node = self.node_of(to);
            if !self.signal(node, tuple(LINK, &[Term::Pid(pid), Term::Pid(to)]), None) {
                if let Some(&i) = self.pid_to_idx.get(&pid) { self.procs[i].links.remove(&to); }
                let reason = self.unreachable(node);
                self.deliver_exit_signal(Term::Pid(to), pid, reason, true);
            }
        }

        pub fn unlink_remote(&mut self, pid: u64, to: u64) {
            if !self.pid_to_idx.get(&pid).is_some_and(|&i| self.procs[i].links.remove(&to)) { return; }
            let id = self.next_ref;
            self.next_ref += 1;
            self.signal(self.node_of(to), tuple(UNLINK_WITH_ID, &[Term::Int(id as i64), Term::Pid(pid), Term::Pid(to)]), None);
        }

        /// The exit signal of exit/2, or the one of a linked process that ended.
        pub fn exit_remote(&mut self, from: u64, to: u64, reason: Term, linked: bool) {
            let kind = if linked { EXIT_WITH } else { EXIT2_WITH };
            self.signal(self.node_of(to), tuple(kind, &[Term::Pid(from), Term::Pid(to)]), Some(reason));
        }

        pub fn group_leader_remote(&mut self, leader: u64, pid: u64) {
            self.signal(self.node_of(pid), tuple(GROUP_LEADER, &[Term::Pid(leader), Term::Pid(pid)]), None);
        }

        /// Monitor a process of another node: a pid or {Name, Node}.
        pub fn monitor_remote(&mut self, watcher: u64, node: AtomId, object: Term, tag: Option<Term>, alias: Option<AliasMode>) -> u64 {
            let reference = self.next_ref;
            self.next_ref += 1;
            self.mark(watcher, reference);
            if let Some(mode) = alias { self.add_alias(reference, watcher, mode); }
            let tag = tag.unwrap_or_else(|| Term::Atom(self.intern("DOWN")));
            let target = Self::target(&object);
            let monitor = Monitor { reference, watcher, tag, object };
            if self.signal(node, tuple(MONITOR, &[Term::Pid(watcher), target, Term::Ref(reference)]), None) {
                // No process has pid 0: the monitor is in `remote_monitors`.
                if let Some(&w) = self.pid_to_idx.get(&watcher) { self.procs[w].rare.monitors.insert(reference, 0); }
                self.remote_monitors.insert(reference, (node, monitor));
            } else {
                let reason = self.unreachable(node);
                self.send_down(monitor, reason);
            }
            reference
        }

        fn target(object: &Term) -> Term { match object { Term::Tuple(v) => v[0].clone(), t => t.clone() } }

        pub fn demonitor_remote(&mut self, reference: u64) {
            let Some((node, m)) = self.remote_monitors.remove(&reference) else { return };
            if self.dist.conns.contains_key(&node) {
                self.signal(node, tuple(DEMONITOR, &[Term::Pid(m.watcher), Self::target(&m.object), Term::Ref(reference)]), None);
            }
        }

        /// Tell a process of another node that the one it monitors ended. The tag of such a monitor is its reference.
        pub fn down_remote(&mut self, m: Monitor, reason: Term) {
            self.signal(self.node_of(m.watcher), tuple(MONITOR_EXIT_WITH, &[Self::target(&m.object), Term::Pid(m.watcher), m.tag]), Some(reason));
        }

        /// spawn_request/5 to another node. The reply comes as a message.
        pub(super) fn spawn_remote(&mut self, node: AtomId, pid: u64, reference: u64, what: &[Term], list: &Term, mut options: SpawnOptions) {
            let word = |vm: &mut Vm, w: &str| Term::Atom(vm.intern(w));
            let mut sent = vec![];
            if options.link { sent.push(word(self, "link")); }
            let monitor = options.monitor.take();
            if monitor.is_some() { sent.push(word(self, "monitor")); }
            for o in list.to_vec().unwrap_or_default() {
                if let Term::Tuple(t) = &o {
                    if matches!(t[0], Term::Atom(k) if !matches!(self.atoms.get(k), "monitor" | "reply" | "reply_tag")) { sent.push(o); }
                }
            }
            let arity = what[2].to_vec().map_or(0, |a| a.len());
            let mfa = Term::tuple(vec![what[0].clone(), what[1].clone(), Term::int(arity as i128)]);
            let leader = self.pid_to_idx.get(&pid).map_or(pid, |&i| self.procs[i].group_leader);
            let control = tuple(SPAWN_REQUEST, &[Term::Ref(reference), Term::Pid(pid), Term::Pid(leader), mfa, Term::list(sent)]);
            if !self.signal(node, control, Some(what[2].clone())) { return options.reply(self, pid, reference, Err("noconnection")); }
            let link = options.link;
            let monitor = monitor.map(|(alias, tag)| {
                if let Some(mode) = alias { self.add_alias(reference, pid, mode); }
                tag.unwrap_or_else(|| word(self, "DOWN"))
            });
            self.dist.spawning.insert(reference, Spawning { node, pid, link, monitor, options });
        }

        /// A packet from a node: a signal, or nothing in the ticks.
        pub fn dist_packet(&mut self, node: AtomId, packet: &[u8]) {
            if packet.is_empty() { return; }
            let decoded = (packet[0] == 112).then(|| {
                let (control, used) = decode_etf_with(&packet[1..], self)?;
                let rest = &packet[1 + used..];
                Some((control, if rest.is_empty() { None } else { Some(decode_etf_with(rest, self)?.0) }))
            });
            let Some(Some((Term::Tuple(control), payload))) = decoded else {
                eprintln!("Invalid distribution packet from {}", self.atoms.get(node));
                return self.driver_exit_of(node);
            };
            let running = self.current.take();
            self.receive_signal(node, &control, payload);
            self.current = running;
        }

        fn receive_signal(&mut self, node: AtomId, c: &[Term], payload: Option<Term>) {
            let last = payload.clone().or_else(|| c.last().cloned()).unwrap_or(Term::Nil);
            let alive = |vm: &Vm, pid: u64| vm.pid_to_idx.get(&pid).copied().filter(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)));
            match c {
                // The ones with a trace token (SEND_TT and so on) have it after the usual fields.
                [Term::Int(SEND | 12 | SEND_FROM | 23), _, Term::Pid(to), ..] if !is_external(*to) => { let _ = self.send_msg(&c[2], last); }
                [Term::Int(ALIAS_SEND | 34), _, to @ Term::Ref(_), ..] => { let _ = self.send_msg(to, last); }
                [Term::Int(REG_SEND | 16), _, _, Term::Atom(name), ..] => {
                    if let Some(&pid) = self.registered.get(name) { let _ = self.send_msg(&Term::Pid(pid), last); }
                }
                [Term::Int(LINK), Term::Pid(from), Term::Pid(to)] => match alive(self, *to) {
                    Some(i) => { self.procs[i].links.insert(*from); }
                    None => { let noproc = Term::Atom(self.intern("noproc")); self.exit_remote(*to, *from, noproc, true); }
                },
                [Term::Int(UNLINK), Term::Pid(from), Term::Pid(to)] | [Term::Int(UNLINK_WITH_ID), _, Term::Pid(from), Term::Pid(to)] => {
                    if let Some(i) = alive(self, *to) { self.procs[i].links.remove(from); }
                    if c.len() == 4 { self.signal(node, tuple(UNLINK_ACK, &[c[1].clone(), c[3].clone(), c[2].clone()]), None); }
                }
                [Term::Int(EXIT | 13 | EXIT_WITH | 25), Term::Pid(from), Term::Pid(to), ..] => {
                    let Some(i) = alive(self, *to) else { return };
                    if self.procs[i].links.remove(from) { self.deliver_exit_signal(c[1].clone(), *to, last, true); }
                }
                [Term::Int(EXIT2 | 18 | EXIT2_WITH | 27), _, Term::Pid(to), ..] => self.deliver_exit_signal(c[1].clone(), *to, last, false),
                [Term::Int(GROUP_LEADER), Term::Pid(leader), Term::Pid(to)] => if let Some(i) = alive(self, *to) { self.procs[i].group_leader = *leader; },
                [Term::Int(MONITOR), Term::Pid(watcher), target, reference] => {
                    let pid = match target { Term::Pid(p) => Some(*p), Term::Atom(name) => self.registered.get(name).copied(), _ => None };
                    let monitor = Monitor { reference: reference.ref_id().unwrap_or(0), watcher: *watcher, tag: reference.clone(), object: target.clone() };
                    match pid.and_then(|p| alive(self, p)) {
                        Some(i) => { self.procs[i].rare.monitored_by.insert(monitor.reference, Box::new(monitor)); }
                        None => { let noproc = Term::Atom(self.intern("noproc")); self.down_remote(monitor, noproc); }
                    }
                }
                [Term::Int(DEMONITOR), _, _, reference] => {
                    // The name may be of another process by now.
                    let Some(id) = reference.ref_id() else { return };
                    let target = match c[2] { Term::Pid(p) => alive(self, p), _ => self.procs.iter().position(|p| p.rare.monitored_by.contains_key(&id)) };
                    if let Some(i) = target { self.procs[i].rare.monitored_by.remove(&id); }
                }
                [Term::Int(MONITOR_EXIT | MONITOR_EXIT_WITH), _, _, Term::Ref(reference), ..] => {
                    if let Some((_, monitor)) = self.remote_monitors.remove(reference) { self.send_down(monitor, last); }
                }
                [Term::Int(SPAWN_REQUEST | 30), reference, Term::Pid(from), Term::Pid(leader), Term::Tuple(mfa), options, ..] => {
                    let args = payload.as_ref().and_then(Term::to_vec);
                    let options = SpawnOptions::parse(self, options, false);
                    let (mut flags, error) = (0, |vm: &mut Vm, e: &str| Term::Atom(vm.intern(e)));
                    let result = match (&mfa[..], args, options) {
                        ([Term::Atom(m), Term::Atom(f), _], Some(args), Some(options)) => match self.spawn_mfa(*m, *f, &args) {
                            Ok(pid) => {
                                let i = self.pid_to_idx[&pid];
                                self.procs[i].group_leader = *leader;
                                if options.link { flags |= 1; self.procs[i].links.insert(*from); }
                                if options.monitor.is_some() {
                                    flags |= 2;
                                    let id = reference.ref_id().unwrap_or(0);
                                    let monitor = Monitor { reference: id, watcher: *from, tag: reference.clone(), object: Term::Pid(pid) };
                                    self.procs[i].rare.monitored_by.insert(id, Box::new(monitor));
                                }
                                Term::Pid(pid)
                            }
                            Err(_) => error(self, "badarg"),
                        },
                        (_, _, None) => error(self, "badopt"),
                        _ => error(self, "badarg"),
                    };
                    self.signal(node, tuple(SPAWN_REPLY, &[reference.clone(), Term::Pid(*from), Term::Int(flags), result]), None);
                }
                [Term::Int(SPAWN_REPLY | 32), Term::Ref(reference), _, Term::Int(flags), result, ..] => {
                    let Some(s) = self.dist.spawning.remove(reference) else { return };
                    let Term::Pid(pid) = result else {
                        self.end_monitor_alias(*reference);
                        let error = if let Term::Atom(a) = result { self.atoms.get(*a) } else { "badarg" };
                        return s.options.reply(self, s.pid, *reference, Err(error));
                    };
                    let Some(i) = alive(self, s.pid) else { return };
                    if s.link && flags & 1 != 0 { self.procs[i].links.insert(*pid); }
                    if let (Some(tag), true) = (s.monitor, flags & 2 != 0) {
                        self.procs[i].rare.monitors.insert(*reference, 0);
                        self.remote_monitors.insert(*reference, (node, Monitor { reference: *reference, watcher: s.pid, tag, object: result.clone() }));
                    }
                    s.options.reply(self, s.pid, *reference, Ok(*pid));
                }
                _ => {}
            }
        }

        fn driver_exit_of(&mut self, node: AtomId) {
            if let Some(port) = self.dist.conns.get(&node).and_then(|c| c.port) { let reason = Term::Atom(self.intern("normal")); self.close_port(port, reason); }
        }
    }

    /// Those BIFs of erlang and erts_internal.
    pub(super) fn bif(vm: &mut Vm, proc_idx: usize, f: &str, args: &[Term]) -> Option<Result<Term, Exc>> {
        let me = vm.procs[proc_idx].pid;
        let word = |vm: &mut Vm, w: &str| Term::Atom(vm.intern(w));
        Some(Ok(match (f, args) {
            ("is_alive", []) => { let alive = vm.is_alive(); super::b_atom(vm, alive) }
            ("node", []) => Term::Atom(vm.atoms.nodes.this),
            ("node", [t]) => match vm.atoms.nodes.node(t) { Some(n) => Term::Atom(n), None => return Some(Err(vm.make_error("badarg"))) },
            ("setnode", [Term::Atom(node), creation]) => {
                let creation = match creation { Term::Int(n) => u32::try_from(*n).ok(), _ => None };
                match creation {
                    Some(c) if !vm.is_alive() && vm.atoms.get(*node).contains('@') => (vm.atoms.nodes.this, vm.atoms.nodes.creation) = (*node, c),
                    _ => return Some(Err(vm.make_error("badarg"))),
                }
                Term::Atom(atom::TRUE)
            }
            ("get_creation", []) => if vm.is_alive() { Term::int(vm.atoms.nodes.creation as i128) } else { word(vm, "undefined") },
            ("get_dflags", []) => {
                let tag = word(vm, "erts_dflags");
                Term::tuple(vec![tag, Term::Int(FLAGS), Term::Int(17230663572), Term::Int(FLAGS), Term::Int(8396866), Term::Int(8192)])
            }
            ("new_connection", [Term::Atom(node)]) => {
                if !vm.is_alive() || *node == vm.atoms.nodes.this { return Some(Err(vm.make_error("badarg"))); }
                Term::Ref(vm.new_connection(*node))
            }
            ("abort_pending_connection", [Term::Atom(node), id]) => { let done = vm.abort_connection(*node, id.ref_id().unwrap_or(0)); super::b_atom(vm, done) }
            ("create_dist_channel", [Term::Atom(node), Term::Port(port), Term::Tuple(o)]) => {
                let connected = match &o[..] { [Term::Int(flags), Term::Int(_)] => vm.connect_node(*node, *port, *flags as u64), _ => None };
                match connected { Some(id) => { let ok = word(vm, "ok"); Term::tuple(vec![ok, Term::Ref(id)]) } None => word(vm, "badarg") }
            }
            // Only sockets carry a connection.
            ("create_dist_channel", _) => word(vm, "badarg"),
            ("monitor_node", [Term::Atom(node), on, ..]) => match is_true(&vm.atoms, on) {
                Some(_) if !vm.is_alive() && *node != atom::NONODE => return Some(Err(vm.make_error("notalive"))),
                Some(on) => { vm.monitor_node(me, *node, on); Term::Atom(atom::TRUE) }
                None => return Some(Err(vm.make_error("badarg"))),
            },
            ("nodes", [] | [_] | [_, _]) => {
                let kinds = match args.first() { None => vec![Term::Atom(vm.intern("visible"))], Some(l @ (Term::Nil | Term::Cons(_))) => l.to_vec()?, Some(k) => vec![k.clone()] };
                let kinds: Option<Vec<&str>> = kinds.iter().map(|k| match k { Term::Atom(a) => Some(vm.atoms.get(*a)), _ => None }).collect();
                let Some(kinds) = kinds.filter(|k| k.iter().all(|k| matches!(*k, "visible" | "hidden" | "connected" | "this" | "known"))) else {
                    return Some(Err(vm.make_error("badarg")));
                };
                let nodes = vm.nodes(&kinds);
                let Some(info) = args.get(1) else { return Some(Ok(Term::list(nodes.into_iter().map(|n| Term::Atom(n.0)).collect()))) };
                let Term::Map(info) = info else { return Some(Err(vm.make_error("badarg"))) };
                let keys = ["connection_id", "node_type"].map(|k| OrdTerm(Term::Atom(vm.intern(k))));
                if info.keys().any(|k| !keys.contains(k)) || info.values().any(|v| !matches!(v, Term::Atom(atom::TRUE))) { return Some(Err(vm.make_error("badarg"))); }
                let nodes = nodes.into_iter().map(|(n, id, kind)| {
                    let id = if id == 0 { word(vm, "undefined") } else { Term::Int(id as i64) };
                    let values = [id, word(vm, kind)];
                    let map: TermMap = keys.iter().cloned().zip(values).filter(|(k, _)| info.contains_key(k)).collect();
                    Term::tuple(vec![Term::Atom(n), Term::Map(Rc::new(map))])
                });
                Term::list(nodes.collect())
            }
            _ => return None,
        }))
    }
}

/// The C half of zstd.erl. Opens libzstd.so.1 at run time, following the same model as crypto_nif.
pub mod zstd_nif {
    use crate::kylix_bif::{b_atom, collect_iolist};
    use crate::*;
    use std::cell::RefCell;
    use std::ffi::{c_char, c_int, c_uint, c_void, CStr};
    use std::rc::Rc;
    use std::sync::OnceLock;

    /// Functions declared in -nifs([...]) in OTP's zstd.erl.
    pub const STUBS: &[(&str, usize)] = &[
        ("init_compress_nif", 0), ("load_compress_dictionary_nif", 2),
        ("ref_compress_dictionary_nif", 2),
        ("set_compress_parameter_nif", 3), ("get_compress_parameter_nif", 2),
        ("set_pledged_src_size_nif", 2), ("compress_stream_nif", 3),
        ("compress_reset_nif", 1), ("compress_close_nif", 1),

        ("init_decompress_nif", 0), ("load_decompress_dictionary_nif", 2),
        ("ref_decompress_dictionary_nif", 2),
        ("set_decompress_parameter_nif", 3), ("get_decompress_parameter_nif", 2),
        ("decompress_stream_nif", 3), ("decompress_reset_nif", 1),
        ("decompress_close_nif", 1),

        ("create_cdict_nif", 2), ("create_ddict_nif", 1),
        ("getDictId_fromCDict_nif", 1), ("getDictId_fromDDict_nif", 1),
        ("getDictId_fromDict_nif", 1), ("getDictId_fromFrame_nif", 1),

        ("get_frame_header_nif", 1),
    ];

    type P = *mut c_void;
    type CP = *const c_void;
    type S = *const c_char;
    type Free = unsafe extern "C" fn(P) -> usize;

    #[repr(C)]
    struct InBuffer {
        src: CP,
        size: usize,
        pos: usize,
    }

    #[repr(C)]
    struct OutBuffer {
        dst: P,
        size: usize,
        pos: usize,
    }

    #[repr(C)]
    #[derive(Default)]
    struct FrameHeader {
        frame_content_size: u64,
        window_size: u64,
        block_size_max: c_uint,
        frame_type: c_uint,
        header_size: c_uint,
        dict_id: c_uint,
        checksum_flag: c_uint,
        _reserved1: c_uint,
        _reserved2: c_uint,
    }

    extern "C" {
        fn dlopen(file: S, mode: c_int) -> P;
        fn dlsym(library: P, name: S) -> P;
    }

    macro_rules! zstd_library {
        ($($name:ident($($a:ty),*) -> $r:ty;)*) => {
            #[allow(non_snake_case)]
            struct Lib { _handle: P, $($name: unsafe extern "C" fn($($a),*) -> $r),* }
            // Safety: only function pointers from a loaded shared library.
            unsafe impl Send for Lib {}
            unsafe impl Sync for Lib {}
            impl Lib {
                #[allow(non_snake_case)]
                fn open() -> Option<Lib> {
                    unsafe {
                        let handle = dlopen(c"libzstd.so.1".as_ptr(), 2);
                        if handle.is_null() { return None; }
                        $(
                            let $name = dlsym(handle, concat!(stringify!($name), "\0").as_ptr().cast());
                            if $name.is_null() { return None; }
                            let $name = std::mem::transmute::<P, unsafe extern "C" fn($($a),*) -> $r>($name);
                        )*
                        Some(Lib { _handle: handle, $($name),* })
                    }
                }
            }
        };
    }

    zstd_library! {
        ZSTD_isError(usize) -> c_uint;
        ZSTD_getErrorName(usize) -> S;
        ZSTD_CStreamOutSize() -> usize;
        ZSTD_DStreamOutSize() -> usize;
        ZSTD_createCCtx() -> P;
        ZSTD_freeCCtx(P) -> usize;
        ZSTD_CCtx_reset(P, c_int) -> usize;
        ZSTD_CCtx_setParameter(P, c_int, c_int) -> usize;
        ZSTD_CCtx_getParameter(P, c_int, *mut c_int) -> usize;
        ZSTD_CCtx_setPledgedSrcSize(P, u64) -> usize;
        ZSTD_CCtx_loadDictionary(P, CP, usize) -> usize;
        ZSTD_CCtx_refCDict(P, CP) -> usize;
        ZSTD_compressStream2(P, *mut OutBuffer, *mut InBuffer, c_int) -> usize;
        ZSTD_createDCtx() -> P;
        ZSTD_freeDCtx(P) -> usize;
        ZSTD_DCtx_reset(P, c_int) -> usize;
        ZSTD_DCtx_setParameter(P, c_int, c_int) -> usize;
        ZSTD_DCtx_getParameter(P, c_int, *mut c_int) -> usize;
        ZSTD_DCtx_loadDictionary(P, CP, usize) -> usize;
        ZSTD_DCtx_refDDict(P, CP) -> usize;
        ZSTD_decompressStream(P, *mut OutBuffer, *mut InBuffer) -> usize;
        ZSTD_createCDict(CP, usize, c_int) -> P;
        ZSTD_freeCDict(P) -> usize;
        ZSTD_createDDict(CP, usize) -> P;
        ZSTD_freeDDict(P) -> usize;
        ZSTD_getDictID_fromCDict(CP) -> c_uint;
        ZSTD_getDictID_fromDDict(CP) -> c_uint;
        ZSTD_getDictID_fromDict(CP, usize) -> c_uint;
        ZSTD_getDictID_fromFrame(CP, usize) -> c_uint;
        ZSTD_getFrameHeader(*mut FrameHeader, CP, usize) -> usize;
    }

    static LIB: OnceLock<Option<Lib>> = OnceLock::new();
    fn lib() -> Option<&'static Lib> { LIB.get_or_init(Lib::open).as_ref() }
    /// erlang:load_nif/2 fails without libzstd.so.1.
    pub fn available() -> bool { lib().is_some() }

    /// A libzstd object, freed when its last handle is dropped.
    pub struct Own(P, Free);
    impl Drop for Own {
        fn drop(&mut self) {
            unsafe { (self.1)(self.0); }
        }
    }

    pub struct Ctx {
        owner: u64,
        raw: Option<Own>,
        /// Keeps a referenced CDict/DDict alive while attached to this context.
        dict: Option<Rc<Own>>,
    }

    /// Resource payloads stored in Term::Handle(Resource::Zstd(...)).
    pub enum State {
        Compress(RefCell<Ctx>),
        Decompress(RefCell<Ctx>),
        CDict(Rc<Own>),
        DDict(Rc<Own>),
    }

    #[derive(Clone, Copy)]
    enum ParamKind { Int, Bool, Ldm, Strategy }

    const STRATEGIES: &[&str] = &[
        "default", "fast", "dfast", "greedy", "lazy", "lazy2", "btlazy2", "btopt", "btultra", "btultra2",
    ];

    fn cparam(name: &str) -> Option<(c_int, ParamKind)> {
        Some(match name {
            "compressionLevel" => (100, ParamKind::Int),
            "windowLog" => (101, ParamKind::Int),
            "hashLog" => (102, ParamKind::Int),
            "chainLog" => (103, ParamKind::Int),
            "searchLog" => (104, ParamKind::Int),
            "minMatch" => (105, ParamKind::Int),
            "targetLength" => (106, ParamKind::Int),
            "strategy" => (107, ParamKind::Strategy),
            "targetCBlockSize" => (130, ParamKind::Int),
            "enableLongDistanceMatching" => (160, ParamKind::Ldm),
            "ldmHashLog" => (161, ParamKind::Int),
            "ldmMinMatch" => (162, ParamKind::Int),
            "ldmBucketSizeLog" => (163, ParamKind::Int),
            "ldmHashRateLog" => (164, ParamKind::Int),
            "contentSizeFlag" => (200, ParamKind::Bool),
            "checksumFlag" => (201, ParamKind::Bool),
            "dictIDFlag" => (202, ParamKind::Bool),
            _ => return None,
        })
    }

    fn state(t: &Term) -> Option<&State> {
        match t {
            Term::Handle(h) => match &h.resource { Resource::Zstd(s) => Some(s), _ => None },
            _ => None,
        }
    }

    fn zstd_err(l: &Lib, vm: &mut Vm, code: usize) -> Exc {
        let msg = unsafe { CStr::from_ptr((l.ZSTD_getErrorName)(code)).to_bytes().to_vec() };
        vm.make_error_tuple("zstd_error", Term::Bin(BinVal::from_bytes(msg)))
    }

    fn check_zstd(l: &Lib, vm: &mut Vm, code: usize) -> Result<usize, Exc> {
        if unsafe { (l.ZSTD_isError)(code) } != 0 {
            Err(zstd_err(l, vm, code))
        } else {
            Ok(code)
        }
    }

    fn badarg_detail(vm: &mut Vm, tag: &str, val: &Term) -> Exc {
        let detail = Term::tuple(vec![Term::Atom(vm.intern(tag)), val.clone()]);
        vm.make_error_tuple("badarg", detail)
    }

    fn iolist(t: &Term) -> Option<Vec<u8>> {
        if matches!(t, Term::Int(_)) { return None; }
        let mut v = Vec::new();
        collect_iolist(t, &mut v).ok()?;
        Some(v)
    }

    fn with_aligned_bytes<R>(b: &BinVal, f: impl FnOnce(&[u8]) -> R) -> R {
        if b.bit_offset() % 8 == 0 {
            let start = b.bit_offset() / 8;
            let len = b.bit_len() / 8;
            f(&b.bytes()[start..start + len])
        } else {
            let owned = b.to_bytes_aligned();
            f(&owned)
        }
    }

    const ZSTD_RESET_SESSION_ONLY: c_int = 1;
    const ZSTD_CONTENTSIZE_UNKNOWN: u64 = u64::MAX;

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let Some(l) = lib() else { return Err(vm.make_error("notsup")) };
        let ok = Term::Atom(vm.intern("ok"));

        match STUBS[index].0 {
            "init_compress_nif" => {
                let raw = unsafe { (l.ZSTD_createCCtx)() };
                if raw.is_null() { return Err(vm.make_error("enomem")); }
                let ctx = Ctx { owner: pid, raw: Some(Own(raw, l.ZSTD_freeCCtx)), dict: None };
                Ok(vm.make_handle(Resource::Zstd(State::Compress(RefCell::new(ctx)))))
            }
            "init_decompress_nif" => {
                let raw = unsafe { (l.ZSTD_createDCtx)() };
                if raw.is_null() { return Err(vm.make_error("enomem")); }
                let ctx = Ctx { owner: pid, raw: Some(Own(raw, l.ZSTD_freeDCtx)), dict: None };
                Ok(vm.make_handle(Resource::Zstd(State::Decompress(RefCell::new(ctx)))))
            }
            "compress_close_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                if ctx.raw.take().is_none() { return Err(vm.make_error("badarg")); }
                ctx.dict = None;
                Ok(ok)
            }
            "decompress_close_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                if ctx.raw.take().is_none() { return Err(vm.make_error("badarg")); }
                ctx.dict = None;
                Ok(ok)
            }
            "compress_reset_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_reset)(raw.0, ZSTD_RESET_SESSION_ONLY) })?;
                Ok(ok)
            }
            "decompress_reset_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                check_zstd(l, vm, unsafe { (l.ZSTD_DCtx_reset)(raw.0, ZSTD_RESET_SESSION_ONLY) })?;
                Ok(ok)
            }
            "set_pledged_src_size_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let Some(size) = args[1].as_i128().and_then(|v| u64::try_from(v).ok()) else {
                    return Err(vm.make_error("badarg"));
                };
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_setPledgedSrcSize)(raw.0, size) })?;
                Ok(ok)
            }
            "load_compress_dictionary_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let Some(buf) = iolist(&args[1]) else { return Err(vm.make_error("badarg")) };
                let ptr = if buf.is_empty() { std::ptr::null() } else { buf.as_ptr().cast() };
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_loadDictionary)(raw.0, ptr, buf.len()) })?;
                ctx.dict = None;
                Ok(ok)
            }
            "load_decompress_dictionary_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let Some(buf) = iolist(&args[1]) else { return Err(vm.make_error("badarg")) };
                let ptr = if buf.is_empty() { std::ptr::null() } else { buf.as_ptr().cast() };
                check_zstd(l, vm, unsafe { (l.ZSTD_DCtx_loadDictionary)(raw.0, ptr, buf.len()) })?;
                ctx.dict = None;
                Ok(ok)
            }
            "ref_compress_dictionary_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let Some(State::CDict(dict)) = state(&args[1]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_refCDict)(raw.0, dict.0) })?;
                ctx.dict = Some(dict.clone());
                Ok(ok)
            }
            "ref_decompress_dictionary_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let Some(State::DDict(dict)) = state(&args[1]) else { return Err(vm.make_error("badarg")) };
                let mut ctx = cell.borrow_mut();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                check_zstd(l, vm, unsafe { (l.ZSTD_DCtx_refDDict)(raw.0, dict.0) })?;
                ctx.dict = Some(dict.clone());
                Ok(ok)
            }
            "set_compress_parameter_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let key = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => "" };
                let Some((param, kind)) = cparam(key) else {
                    return Err(badarg_detail(vm, "invalid_key", &args[1]));
                };
                let val: c_int = match kind {
                    ParamKind::Int => match &args[2] {
                        Term::Int(n) => i32::try_from(*n).map_err(|_| badarg_detail(vm, "invalid_value", &args[2]))?,
                        _ => return Err(badarg_detail(vm, "invalid_value", &args[2])),
                    },
                    ParamKind::Bool | ParamKind::Ldm => match &args[2] {
                        Term::Atom(a) if vm.atoms.get(*a) == "true" => 1,
                        Term::Atom(a) if vm.atoms.get(*a) == "false" => 0,
                        _ => return Err(badarg_detail(vm, "invalid_value", &args[2])),
                    },
                    ParamKind::Strategy => match &args[2] {
                        Term::Atom(a) => STRATEGIES.iter().position(|s| *s == vm.atoms.get(*a))
                            .map(|i| i as c_int)
                            .ok_or_else(|| badarg_detail(vm, "invalid_value", &args[2]))?,
                        _ => return Err(badarg_detail(vm, "invalid_value", &args[2])),
                    },
                };
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_setParameter)(raw.0, param, val) })?;
                Ok(ok)
            }
            "get_compress_parameter_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let key = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => "" };
                let Some((param, kind)) = cparam(key) else {
                    return Err(badarg_detail(vm, "invalid_key", &args[1]));
                };
                let mut val: c_int = 0;
                check_zstd(l, vm, unsafe { (l.ZSTD_CCtx_getParameter)(raw.0, param, &mut val) })?;
                Ok(match kind {
                    ParamKind::Int => Term::Int(val as i64),
                    ParamKind::Bool => b_atom(vm, val != 0),
                    ParamKind::Ldm => b_atom(vm, val == 1),
                    ParamKind::Strategy => {
                        let s = STRATEGIES.get(val as usize).copied().unwrap_or("default");
                        Term::Atom(vm.intern(s))
                    }
                })
            }
            "set_decompress_parameter_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let key = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => "" };
                if key != "windowLogMax" {
                    return Err(badarg_detail(vm, "invalid_key", &args[1]));
                }
                let val = match &args[2] {
                    Term::Int(n) => i32::try_from(*n).map_err(|_| vm.make_error("badarg"))?,
                    _ => return Err(vm.make_error("badarg")),
                };
                check_zstd(l, vm, unsafe { (l.ZSTD_DCtx_setParameter)(raw.0, 100, val) })?;
                Ok(ok)
            }
            "get_decompress_parameter_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let key = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => "" };
                if key != "windowLogMax" {
                    return Err(badarg_detail(vm, "invalid_key", &args[1]));
                }
                let mut val: c_int = 0;
                check_zstd(l, vm, unsafe { (l.ZSTD_DCtx_getParameter)(raw.0, 100, &mut val) })?;
                Ok(Term::Int(val as i64))
            }
            "compress_stream_nif" => {
                let Some(State::Compress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let Term::Bin(b) = &args[1] else { return Err(vm.make_error("badarg")) };
                if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
                let end_op = match &args[2] {
                    Term::Int(n) if (0..=2).contains(n) => *n as c_int,
                    _ => return Err(vm.make_error("badarg")),
                };
                let out_cap = unsafe { (l.ZSTD_CStreamOutSize)() }.max(65536);
                let mut out_buf = vec![0u8; out_cap];
                let (ret, in_pos, in_size, out_pos) = with_aligned_bytes(b, |input| {
                    let mut in_b = InBuffer { src: input.as_ptr().cast(), size: input.len(), pos: 0 };
                    let mut out_b = OutBuffer { dst: out_buf.as_mut_ptr().cast(), size: out_buf.len(), pos: 0 };
                    let r = unsafe { (l.ZSTD_compressStream2)(raw.0, &mut out_b, &mut in_b, end_op) };
                    (r, in_b.pos, in_b.size, out_b.pos)
                });
                let ret = check_zstd(l, vm, ret)?;
                out_buf.truncate(out_pos);
                let out_term = Term::Bin(BinVal::from_bytes(out_buf));
                if in_pos < in_size {
                    let rem = Term::Bin(b.part(in_pos * 8, (in_size - in_pos) * 8));
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("continue")), rem, out_term]))
                } else {
                    let tag = match end_op {
                        0 => "continue",
                        1 | 2 => if ret > 0 { "flush" } else { "done" },
                        _ => unreachable!(),
                    };
                    Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), out_term]))
                }
            }
            "decompress_stream_nif" => {
                let Some(State::Decompress(cell)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let ctx = cell.borrow();
                if ctx.owner != pid { return Err(vm.make_error("not_on_controlling_process")); }
                let Some(raw) = &ctx.raw else { return Err(vm.make_error("badarg")) };
                let Term::Bin(b) = &args[1] else { return Err(vm.make_error("badarg")) };
                if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
                let end_op = match &args[2] {
                    Term::Int(n) if (0..=2).contains(n) => *n as c_int,
                    _ => return Err(vm.make_error("badarg")),
                };
                let out_cap = unsafe { (l.ZSTD_DStreamOutSize)() }.max(65536);
                let mut out_buf = vec![0u8; out_cap];
                let (ret, in_pos, in_size, out_pos) = with_aligned_bytes(b, |input| {
                    let mut in_b = InBuffer { src: input.as_ptr().cast(), size: input.len(), pos: 0 };
                    let mut out_b = OutBuffer { dst: out_buf.as_mut_ptr().cast(), size: out_buf.len(), pos: 0 };
                    let mut last_ret;
                    loop {
                        let prev_in = in_b.pos;
                        let prev_out = out_b.pos;
                        last_ret = unsafe { (l.ZSTD_decompressStream)(raw.0, &mut out_b, &mut in_b) };
                        if unsafe { (l.ZSTD_isError)(last_ret) } != 0 { break; }
                        if in_b.pos >= in_b.size || out_b.pos >= out_b.size { break; }
                        if in_b.pos == prev_in && out_b.pos == prev_out { break; }
                    }
                    (last_ret, in_b.pos, in_b.size, out_b.pos)
                });
                let ret = check_zstd(l, vm, ret)?;
                out_buf.truncate(out_pos);
                let out_term = Term::Bin(BinVal::from_bytes(out_buf));
                if in_pos < in_size {
                    let rem = Term::Bin(b.part(in_pos * 8, (in_size - in_pos) * 8));
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("continue")), rem, out_term]))
                } else if end_op == 2 {
                    let tag = if out_pos == out_cap && ret > 0 { "flush" } else { "done" };
                    Ok(Term::tuple(vec![Term::Atom(vm.intern(tag)), out_term]))
                } else if out_pos == out_cap && ret > 0 {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("continue")), Term::Bin(BinVal::copy(&[])), out_term]))
                } else {
                    Ok(Term::tuple(vec![Term::Atom(vm.intern("continue")), out_term]))
                }
            }
            "create_cdict_nif" => {
                let Term::Bin(b) = &args[0] else { return Err(vm.make_error("badarg")) };
                if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
                let level = match &args[1] {
                    Term::Int(n) => i32::try_from(*n).map_err(|_| vm.make_error("badarg"))?,
                    _ => return Err(vm.make_error("badarg")),
                };
                let raw = with_aligned_bytes(b, |buf| unsafe { (l.ZSTD_createCDict)(buf.as_ptr().cast(), buf.len(), level) });
                if raw.is_null() { return Err(vm.make_error("enomem")); }
                Ok(vm.make_handle(Resource::Zstd(State::CDict(Rc::new(Own(raw, l.ZSTD_freeCDict))))))
            }
            "create_ddict_nif" => {
                let Term::Bin(b) = &args[0] else { return Err(vm.make_error("badarg")) };
                if b.bit_len() % 8 != 0 { return Err(vm.make_error("badarg")); }
                let raw = with_aligned_bytes(b, |buf| unsafe { (l.ZSTD_createDDict)(buf.as_ptr().cast(), buf.len()) });
                if raw.is_null() { return Err(vm.make_error("enomem")); }
                Ok(vm.make_handle(Resource::Zstd(State::DDict(Rc::new(Own(raw, l.ZSTD_freeDDict))))))
            }
            "getDictId_fromCDict_nif" => {
                let Some(State::CDict(dict)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let id = unsafe { (l.ZSTD_getDictID_fromCDict)(dict.0) };
                Ok(Term::Int(id as i64))
            }
            "getDictId_fromDDict_nif" => {
                let Some(State::DDict(dict)) = state(&args[0]) else { return Err(vm.make_error("badarg")) };
                let id = unsafe { (l.ZSTD_getDictID_fromDDict)(dict.0) };
                Ok(Term::Int(id as i64))
            }
            "getDictId_fromDict_nif" => {
                let Some(buf) = iolist(&args[0]) else { return Err(vm.make_error("badarg")) };
                let id = unsafe { (l.ZSTD_getDictID_fromDict)(buf.as_ptr().cast(), buf.len()) };
                Ok(Term::Int(id as i64))
            }
            "getDictId_fromFrame_nif" => {
                let Some(buf) = iolist(&args[0]) else { return Err(vm.make_error("badarg")) };
                let id = unsafe { (l.ZSTD_getDictID_fromFrame)(buf.as_ptr().cast(), buf.len()) };
                Ok(Term::Int(id as i64))
            }
            "get_frame_header_nif" => {
                let Some(buf) = iolist(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut hdr = FrameHeader::default();
                let ret = check_zstd(l, vm, unsafe { (l.ZSTD_getFrameHeader)(&mut hdr, buf.as_ptr().cast(), buf.len()) })?;
                if ret > 0 {
                    return Err(vm.make_error_tuple("zstd_error", Term::Bin(BinVal::copy(b"Src size is incorrect"))));
                }
                let content_size = if hdr.frame_content_size == ZSTD_CONTENTSIZE_UNKNOWN {
                    Term::Atom(vm.intern("undefined"))
                } else {
                    Term::int(hdr.frame_content_size as i128)
                };
                let frame_type = if hdr.frame_type == 1 { "ZSTD_skippableFrame" } else { "ZSTD_frame" };
                let entries = [
                    ("frameContentSize", content_size),
                    ("windowSize", Term::int(hdr.window_size as i128)),
                    ("blockSizeMax", Term::Int(hdr.block_size_max as i64)),
                    ("frameType", Term::Atom(vm.intern(frame_type))),
                    ("headerSize", Term::Int(hdr.header_size as i64)),
                    ("dictID", Term::Int(hdr.dict_id as i64)),
                    ("checksumFlag", b_atom(vm, hdr.checksum_flag != 0)),
                ];
                let map: TermMap = entries.into_iter()
                    .map(|(k, v)| (OrdTerm(Term::Atom(vm.intern(k))), v))
                    .collect();
                Ok(Term::tuple(vec![ok, Term::Map(Rc::new(map))]))
            }
            _ => Err(vm.make_error("undef")),
        }
    }
}

/// Threads for what would stop the whole VM: a slow disk, a file that waits for its other side, a long calculation.
pub mod aside {
    use std::collections::VecDeque;
    use std::fs::File;
    use std::io::{Read, Write};
    use std::os::fd::{AsRawFd, FromRawFd};
    use std::sync::{Arc, Condvar, Mutex};
    use std::time::Duration;

    use crate::memory::outside;
    use crate::BinVal;

    /// Made with `outside`, with all that it uses. What is of the VM may pass through a job, but the thread neither looks at it nor drops it.
    type Job<T> = Box<dyn FnOnce() -> T + Send>;
    struct State<T> { jobs: VecDeque<(u64, Job<T>)>, done: Vec<(u64, T)>, threads: usize, idle: usize }
    /// `waiting` is how many answers were not taken yet.
    pub struct Workers<T> { most: usize, pub waiting: usize, state: Arc<(Mutex<State<T>>, Condvar)>, wake: Option<File> }

    impl<T: Send + 'static> Workers<T> {
        pub fn new(most: usize) -> Self {
            let state = outside(|| Arc::new((Mutex::new(State { jobs: VecDeque::new(), done: vec![], threads: 0, idle: 0 }), Condvar::new())));
            Self { most, waiting: 0, state, wake: None }
        }

        pub fn run(&mut self, id: u64, job: Job<T>) { outside(|| self.start(id, job)) }

        fn start(&mut self, id: u64, job: Job<T>) {
            extern "C" { fn eventfd(start: u32, flags: i32) -> i32; fn mallopt(what: i32, value: i32) -> i32; }
            let wake = self.wake.get_or_insert_with(|| {
                // The parts go back to the system at once (M_MMAP_THRESHOLD, which would grow by itself), and few arenas are
                // left (M_ARENA_MAX): what they keep is taken from the pages of the VM.
                unsafe { mallopt(-3, 128 << 10); mallopt(-8, 2); }
                let fd = unsafe { eventfd(0, 0o2004000) }; // EFD_CLOEXEC | EFD_NONBLOCK
                assert!(fd >= 0, "eventfd: {}", std::io::Error::last_os_error());
                unsafe { File::from_raw_fd(fd) }
            });
            self.waiting += 1;
            let mut state = self.state.0.lock().unwrap();
            state.jobs.push_back((id, job));
            if state.jobs.len() <= state.idle || state.threads == self.most { self.state.1.notify_one(); return; }
            state.threads += 1;
            drop(state);
            let (shared, wake) = (self.state.clone(), wake.try_clone().expect("no more descriptors"));
            let thread = std::thread::Builder::new().stack_size(256 << 10).spawn(move || work(&shared, wake));
            // With no thread, one that exists does it, or this one.
            if thread.is_err() {
                let mut state = self.state.0.lock().unwrap();
                state.threads -= 1;
                if state.threads == 0 { while let Some((id, job)) = state.jobs.pop_front() { let r = job(); state.done.push((id, r)); } }
            }
        }

        /// What poll waits for.
        pub fn descriptor(&self) -> Option<i32> { self.wake.as_ref().filter(|_| self.waiting > 0).map(|f| f.as_raw_fd()) }

        pub fn take(&mut self) -> Vec<(u64, T)> {
            if self.waiting == 0 { return vec![]; }
            if let Some(mut w) = self.wake.as_ref() { let _ = w.read(&mut [0; 8]); }
            let done = std::mem::take(&mut self.state.0.lock().unwrap().done);
            self.waiting -= done.len();
            done
        }
    }

    /// What a thread takes at a time, in memory that is not of the target.
    pub const MUCH: usize = 1 << 20;

    /// Binaries that go to a thread in parts, with copies of one part at a time.
    pub struct Data { parts: std::vec::IntoIter<BinVal>, now: Option<BinVal>, at: usize, pub left: usize }
    // SAFETY: a thread only moves it: see `Job`.
    unsafe impl Send for Data {}
    impl Data {
        /// None if one of them is not of whole bytes.
        pub fn new(parts: Vec<BinVal>) -> Option<Self> {
            if parts.iter().any(|b| b.bit_len() % 8 != 0) { return None; }
            let left = parts.iter().map(|b| b.bit_len() / 8).sum();
            Some(Self { parts: parts.into_iter(), now: None, at: 0, left })
        }
        pub fn take(&mut self, most: usize) -> Vec<u8> {
            let size = self.left.min(most);
            let mut out = Vec::with_capacity(size);
            while out.len() < size {
                let Some(b) = self.now.take().or_else(|| { self.at = 0; self.parts.next() }) else { break };
                let len = b.bit_len() / 8;
                let n = (len - self.at).min(size - out.len());
                out.extend_from_slice(&b.part(self.at * 8, n * 8).aligned());
                self.at += n;
                if self.at < len { self.now = Some(b); }
            }
            self.left -= out.len();
            out
        }
    }

    fn work<T>(shared: &(Mutex<State<T>>, Condvar), mut wake: File) {
        crate::signals::block();
        let mut state = shared.0.lock().unwrap();
        loop {
            if let Some((id, job)) = state.jobs.pop_front() {
                drop(state);
                let result = job();
                state = shared.0.lock().unwrap();
                state.done.push((id, result));
                let _ = wake.write(&1u64.to_ne_bytes());
                continue;
            }
            state.idle += 1;
            let (s, late) = shared.1.wait_timeout(state, Duration::from_secs(1)).unwrap();
            state = s;
            state.idle -= 1;
            if late.timed_out() && state.jobs.is_empty() { state.threads -= 1; return; }
        }
    }
}

/// Native implementation of prim_socket NIFs (OTP 29.2.1 socket module).
pub mod socket_nif {
    use crate::kylix_bif::{b_atom, inet_drv};
    use crate::*;
    use std::cell::RefCell;
    use std::collections::VecDeque;
    use std::ffi::{c_int, c_void};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::rc::Rc;

    pub const STUBS: &[(&str, usize)] = &[
        ("nif_info", 0), ("nif_info", 1),
        ("nif_supports", 0), ("nif_supports", 1),
        ("nif_command", 1),
        ("nif_open", 2), ("nif_open", 4),
        ("nif_bind", 2), ("nif_bind", 3),
        ("nif_connect", 1), ("nif_connect", 3),
        ("nif_listen", 2), ("nif_accept", 2),
        ("nif_peeloff", 2),
        ("nif_send", 4), ("nif_sendto", 5), ("nif_sendmsg", 5), ("nif_sendmmsg", 4), ("nif_sendv", 3),
        ("nif_sendfile", 5), ("nif_sendfile", 4), ("nif_sendfile", 1),
        ("nif_recv", 4), ("nif_recvfrom", 4), ("nif_recvmsg", 5), ("nif_recvmmsg", 6),
        ("nif_close", 1), ("nif_shutdown", 2),
        ("nif_setopt", 5), ("nif_getopt", 3), ("nif_getopt", 5),
        ("nif_sockname", 1), ("nif_socknames", 2), ("nif_peername", 1), ("nif_peernames", 2),
        ("nif_ioctl", 2), ("nif_ioctl", 3), ("nif_ioctl", 4),
        ("nif_cancel", 3), ("nif_finalize_close", 1),
    ];

    const AF_UNSPEC: c_int = 0;
    const AF_UNIX: c_int = 1;
    const AF_INET: c_int = 2;
    const AF_INET6: c_int = 10;

    const SOCK_STREAM: c_int = 1;
    const SOCK_DGRAM: c_int = 2;
    const SOCK_RAW: c_int = 3;
    const SOCK_RDM: c_int = 4;
    const SOCK_SEQPACKET: c_int = 5;
    const SOCK_FLAGS: c_int = 0o4000 | 0o2000000; // SOCK_NONBLOCK | SOCK_CLOEXEC

    const SOL_SOCKET: c_int = 1;
    const IPPROTO_IP: c_int = 0;
    const IPPROTO_TCP: c_int = 6;
    const IPPROTO_IPV6: c_int = 41;

    const SO_ERROR: c_int = 4;
    const SO_TYPE: c_int = 3;
    const SO_PROTOCOL: c_int = 38;
    const SO_DOMAIN: c_int = 39;
    const SCM_RIGHTS: c_int = 1;
    const SCM_CREDENTIALS: c_int = 2;
    const SO_TIMESTAMP: c_int = 29;
    const IP_TOS: c_int = 1;
    const IP_TTL: c_int = 2;
    const IP_PKTINFO: c_int = 8;
    const IP_RECVERR: c_int = 11;
    const IPV6_PKTINFO: c_int = 50;
    const IPV6_HOPLIMIT: c_int = 52;
    const IPV6_TCLASS: c_int = 67;

    #[derive(Copy, Clone)]
    enum OptKind { Bool, Int, Linger, Bin, Type, Domain, Proto, Err }

    // (level, opt_num, name, kind) — single source of truth for supports/setopt/getopt.
    const OPTIONS: &[(c_int, c_int, &str, OptKind)] = &[
        // SOL_SOCKET
        (SOL_SOCKET, 1, "debug", OptKind::Bool),
        (SOL_SOCKET, 2, "reuseaddr", OptKind::Bool),
        (SOL_SOCKET, 3, "type", OptKind::Type),
        (SOL_SOCKET, 4, "error", OptKind::Err),
        (SOL_SOCKET, 5, "dontroute", OptKind::Bool),
        (SOL_SOCKET, 6, "broadcast", OptKind::Bool),
        (SOL_SOCKET, 7, "sndbuf", OptKind::Int),
        (SOL_SOCKET, 8, "rcvbuf", OptKind::Int),
        (SOL_SOCKET, 9, "keepalive", OptKind::Bool),
        (SOL_SOCKET, 10, "oobinline", OptKind::Bool),
        (SOL_SOCKET, 12, "priority", OptKind::Int),
        (SOL_SOCKET, 13, "linger", OptKind::Linger),
        (SOL_SOCKET, 15, "reuseport", OptKind::Bool),
        (SOL_SOCKET, 16, "passcred", OptKind::Bool),
        (SOL_SOCKET, 18, "rcvlowat", OptKind::Int),
        (SOL_SOCKET, 19, "sndlowat", OptKind::Int),
        (SOL_SOCKET, 25, "bindtodevice", OptKind::Bin),
        (SOL_SOCKET, 29, "timestamp", OptKind::Bool),
        (SOL_SOCKET, 30, "acceptconn", OptKind::Bool),
        (SOL_SOCKET, 36, "mark", OptKind::Int),
        (SOL_SOCKET, 38, "protocol", OptKind::Proto),
        (SOL_SOCKET, 39, "domain", OptKind::Domain),
        // IPPROTO_IP
        (IPPROTO_IP, 1, "tos", OptKind::Int),
        (IPPROTO_IP, 2, "ttl", OptKind::Int),
        (IPPROTO_IP, 3, "hdrincl", OptKind::Bool),
        (IPPROTO_IP, 6, "recvopts", OptKind::Bool),
        (IPPROTO_IP, 7, "retopts", OptKind::Bool),
        (IPPROTO_IP, 8, "pktinfo", OptKind::Bool),
        (IPPROTO_IP, 11, "recverr", OptKind::Bool),
        (IPPROTO_IP, 12, "recvttl", OptKind::Bool),
        (IPPROTO_IP, 13, "recvtos", OptKind::Bool),
        (IPPROTO_IP, 14, "mtu", OptKind::Int),
        (IPPROTO_IP, 15, "freebind", OptKind::Bool),
        (IPPROTO_IP, 19, "transparent", OptKind::Bool),
        (IPPROTO_IP, 21, "minttl", OptKind::Int),
        (IPPROTO_IP, 33, "multicast_ttl", OptKind::Int),
        (IPPROTO_IP, 34, "multicast_loop", OptKind::Bool),
        // IPPROTO_IPV6
        (IPPROTO_IPV6, 16, "unicast_hops", OptKind::Int),
        (IPPROTO_IPV6, 18, "multicast_hops", OptKind::Int),
        (IPPROTO_IPV6, 19, "multicast_loop", OptKind::Bool),
        (IPPROTO_IPV6, 24, "mtu", OptKind::Int),
        (IPPROTO_IPV6, 25, "recverr", OptKind::Bool),
        (IPPROTO_IPV6, 26, "v6only", OptKind::Bool),
        (IPPROTO_IPV6, 49, "recvpktinfo", OptKind::Bool),
        (IPPROTO_IPV6, 51, "recvhoplimit", OptKind::Bool),
        (IPPROTO_IPV6, 66, "recvtclass", OptKind::Bool),
        (IPPROTO_IPV6, 67, "tclass", OptKind::Int),
        // IPPROTO_TCP
        (IPPROTO_TCP, 1, "nodelay", OptKind::Bool),
        (IPPROTO_TCP, 2, "maxseg", OptKind::Int),
        (IPPROTO_TCP, 3, "cork", OptKind::Bool),
        (IPPROTO_TCP, 4, "keepidle", OptKind::Int),
        (IPPROTO_TCP, 5, "keepintvl", OptKind::Int),
        (IPPROTO_TCP, 6, "keepcnt", OptKind::Int),
        (IPPROTO_TCP, 18, "user_timeout", OptKind::Int),
    ];

    const MSG_NOSIGNAL: c_int = 0x4000;
    const EINTR: i32 = 4;
    const EAGAIN: i32 = 11;
    const EINPROGRESS: i32 = 115;

    #[repr(C)]
    struct IoVec { iov_base: *const c_void, iov_len: usize }

    #[repr(C)]
    struct MsgHdr {
        msg_name: *mut c_void, msg_namelen: u32, _pad0: u32,
        msg_iov: *mut IoVec, msg_iovlen: usize,
        msg_control: *mut c_void, msg_controllen: usize,
        msg_flags: c_int, _pad1: c_int,
    }

    #[repr(C)]
    struct CmsgHdr { cmsg_len: usize, cmsg_level: c_int, cmsg_type: c_int }

    #[repr(C)]
    struct Linger { l_onoff: c_int, l_linger: c_int }

    extern "C" {
        fn socket(domain: c_int, kind: c_int, protocol: c_int) -> c_int;
        fn bind(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn listen(fd: c_int, backlog: c_int) -> c_int;
        fn accept4(fd: c_int, addr: *mut u8, len: *mut u32, flags: c_int) -> c_int;
        fn connect(fd: c_int, addr: *const u8, len: u32) -> c_int;
        fn send(fd: c_int, buf: *const u8, len: usize, flags: c_int) -> isize;
        fn sendto(fd: c_int, buf: *const u8, len: usize, flags: c_int, addr: *const u8, alen: u32) -> isize;
        fn sendmsg(fd: c_int, msg: *const MsgHdr, flags: c_int) -> isize;
        fn writev(fd: c_int, iov: *const IoVec, iovcnt: c_int) -> isize;
        fn recvfrom(fd: c_int, buf: *mut u8, len: usize, flags: c_int, addr: *mut u8, alen: *mut u32) -> isize;
        fn recvmsg(fd: c_int, msg: *mut MsgHdr, flags: c_int) -> isize;
        fn shutdown(fd: c_int, how: c_int) -> c_int;
        fn getsockname(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn getpeername(fd: c_int, addr: *mut u8, len: *mut u32) -> c_int;
        fn setsockopt(fd: c_int, level: c_int, opt: c_int, val: *const u8, len: u32) -> c_int;
        fn getsockopt(fd: c_int, level: c_int, opt: c_int, val: *mut u8, len: *mut u32) -> c_int;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    }

    /// A process that waits, in the queue of its direction. Only the first one is polled, and it stays there until
    /// it tries again: the others never take the middle of what it reads or writes.
    pub struct Waiter { pid: u64, sock: Term, reference: Term, armed: bool }

    const READ: usize = 0;
    const WRITE: usize = 1;

    /// A descriptor. The one that came with dup => false is of who opened it: it is not closed here.
    pub struct Fd { number: c_int, lent: bool }
    impl Fd { pub fn as_raw_fd(&self) -> c_int { self.number } }
    impl Drop for Fd {
        fn drop(&mut self) { if !self.lent { drop(unsafe { OwnedFd::from_raw_fd(self.number) }); } }
    }

    pub struct Sock {
        pub owner: u64,
        pub fd: Option<Fd>,
        pub domain: c_int,
        pub kind: c_int,
        pub protocol: c_int,
        pub closed: bool,
        pub rcvbuf: usize,
        pub rcvctrlbuf: usize,
        pub sndctrlbuf: usize,
        pub debug: bool,
        pub iow: bool,
        pub use_registry: bool,
        pub select_read: bool,
        pub meta: Term,
        waiting: [VecDeque<Waiter>; 2],
    }

    impl Sock {
        fn wait(&mut self, dir: usize, pid: u64, sock: &Term, reference: &Term) {
            let new = Waiter { pid, sock: sock.clone(), reference: reference.clone(), armed: true };
            match self.waiting[dir].iter_mut().find(|w| w.pid == pid) {
                Some(w) => *w = new,
                None => self.waiting[dir].push_back(new),
            }
        }
        fn forget(&mut self, dir: usize, pid: u64) { self.waiting[dir].retain(|w| w.pid != pid); }
        fn drop_dead(&mut self, alive: &IdMap<u64, usize>) {
            for q in &mut self.waiting {
                while q.front().is_some_and(|w| !alive.contains_key(&w.pid)) { q.pop_front(); }
            }
        }
        /// The events to poll for.
        pub fn events(&mut self, alive: &IdMap<u64, usize>) -> i16 {
            self.drop_dead(alive);
            let on = |q: &VecDeque<Waiter>, e| if q.front().is_some_and(|w| w.armed) { e } else { 0 };
            on(&self.waiting[READ], inet_drv::POLLIN) | on(&self.waiting[WRITE], inet_drv::POLLOUT)
        }
    }

    fn errno() -> i32 { std::io::Error::last_os_error().raw_os_error().unwrap_or(0) }
    fn err_posix(vm: &mut Vm, e: i32) -> Term { err_atom(vm, inet_drv::posix(e)) }
    fn err_atom(vm: &mut Vm, a: &str) -> Term { Term::tuple(vec![vm.atom("error"), vm.atom(a)]) }
    fn invalid(vm: &mut Vm, a: &str) -> Term { Term::tuple(vec![vm.atom("invalid"), vm.atom(a)]) }
    fn put(m: &mut TermMap, key: Term, value: Term) { m.insert(OrdTerm(key), value); }

    fn sock_rc(t: &Term) -> Option<Rc<RefCell<Sock>>> {
        match t {
            Term::Handle(h) => match &h.resource {
                Resource::PrimSocket(rc) => Some(rc.clone()),
                _ => None,
            },
            _ => None,
        }
    }

    fn notify(vm: &mut Vm, pid: u64, sock: Term, what: &str, info: Term) {
        let sock = Term::tuple(vec![vm.atom("$socket"), sock]);
        let msg = Term::tuple(vec![vm.atom("$socket"), sock, vm.atom(what), info]);
        let _ = vm.send_msg(&Term::Pid(pid), msg);
    }

    /// The poll found something for the first of each direction.
    pub fn ready(vm: &mut Vm, rc: &Rc<RefCell<Sock>>, input: bool, output: bool) {
        for (dir, on) in [(READ, input), (WRITE, output)] {
            let first = rc.borrow_mut().waiting[dir].front_mut().filter(|w| on && w.armed).map(|w| {
                w.armed = false;
                // Without the socket, that would keep itself.
                (w.pid, std::mem::replace(&mut w.sock, Term::Nil), w.reference.clone())
            });
            if let Some((pid, sock, reference)) = first { notify(vm, pid, sock, "select", reference); }
        }
    }

    fn abort(vm: &mut Vm, waiting: [VecDeque<Waiter>; 2], sock: Option<&Term>) {
        for w in waiting.into_iter().flatten() {
            if sock.is_none() && !w.armed { continue; }
            let info = Term::tuple(vec![w.reference, vm.atom("closed")]);
            notify(vm, w.pid, sock.cloned().unwrap_or(w.sock), "abort", info);
        }
    }

    /// Closes the sockets of a process that ended.
    pub fn owner_exited(vm: &mut Vm, dead: u64) {
        let mut aborts = Vec::new();
        vm.prim_sockets.retain(|w| {
            let Some(rc) = w.upgrade() else { return false };
            let mut s = rc.borrow_mut();
            if s.owner == dead {
                s.closed = true;
                s.fd = None;
                aborts.push(std::mem::take(&mut s.waiting));
            }
            s.fd.is_some()
        });
        for waiting in aborts { abort(vm, waiting, None); }
    }

    /// Calls `io` when it is the turn of this process. Err has the answer when there is nothing: an error, select or
    /// timeout. With less than `want`, the process keeps its turn.
    fn attempt(vm: &mut Vm, pid: u64, dir: usize, args: &[Term], want: usize, mut io: impl FnMut(c_int) -> isize) -> Result<usize, Term> {
        let Some(rc) = sock_rc(&args[0]) else { return Err(err_atom(vm, "closed")) };
        let reference = &args[args.len() - 1];
        let zero = matches!(reference, Term::Atom(a) if vm.atoms.get(*a) == "zero");
        let mut s = rc.borrow_mut();
        s.drop_dead(&vm.pid_to_idx);
        let Some(fd) = s.fd.as_ref().map(|f| f.as_raw_fd()) else { return Err(err_atom(vm, "closed")) };
        let got = if s.waiting[dir].front().is_some_and(|w| w.pid != pid) { Err(EAGAIN) } else {
            loop {
                match io(fd) {
                    n if n >= 0 => break Ok(n as usize),
                    _ => match errno() { EINTR => {} e => break Err(e) },
                }
            }
        };
        let more = match got { Ok(n) => n > 0 && n < want, Err(e) => e == EAGAIN };
        if more && !zero { s.wait(dir, pid, &args[0], reference); } else { s.forget(dir, pid); }
        got.map_err(|e| match e {
            EAGAIN if zero => vm.atom("timeout"),
            EAGAIN => vm.atom("select"),
            e => err_posix(vm, e),
        })
    }

    fn sent(vm: &mut Vm, result: Result<usize, Term>, want: usize) -> Term {
        match result {
            Ok(n) if n < want => Term::tuple(vec![vm.atom("select"), Term::Int(n as i64)]),
            Ok(_) => vm.atom("ok"),
            Err(answer) => answer,
        }
    }

    fn whole(vm: &mut Vm, t: &Term) -> Result<Vec<u8>, Exc> {
        match t {
            Term::Bin(b) if b.bit_len() % 8 == 0 => Ok(b.to_bytes_aligned()),
            _ => Err(vm.make_error("badarg")),
        }
    }

    fn number(vm: &mut Vm, t: &Term) -> Result<usize, Exc> {
        match t { Term::Int(n) if *n >= 0 => Ok(*n as usize), _ => Err(vm.make_error("badarg")) }
    }

    fn decode_domain(vm: &Vm, t: &Term) -> Option<c_int> {
        match t {
            Term::Atom(a) => Some(match vm.atoms.get(*a) {
                "inet" => AF_INET,
                "inet6" => AF_INET6,
                "local" => AF_UNIX,
                _ => return None,
            }),
            Term::Int(n) => c_int::try_from(*n).ok(),
            _ => None,
        }
    }

    fn encode_domain(vm: &mut Vm, d: c_int) -> Term {
        match d {
            AF_INET => vm.atom("inet"),
            AF_INET6 => vm.atom("inet6"),
            AF_UNIX => vm.atom("local"),
            n => Term::Int(n as i64),
        }
    }

    fn decode_type(vm: &Vm, t: &Term) -> Option<c_int> {
        match t {
            Term::Atom(a) => Some(match vm.atoms.get(*a) {
                "stream" => SOCK_STREAM,
                "dgram" => SOCK_DGRAM,
                "raw" => SOCK_RAW,
                "rdm" => SOCK_RDM,
                "seqpacket" => SOCK_SEQPACKET,
                _ => return None,
            }),
            Term::Int(n) => c_int::try_from(*n).ok(),
            _ => None,
        }
    }

    fn encode_type(vm: &mut Vm, k: c_int) -> Term {
        match k {
            SOCK_STREAM => vm.atom("stream"),
            SOCK_DGRAM => vm.atom("dgram"),
            SOCK_RAW => vm.atom("raw"),
            SOCK_RDM => vm.atom("rdm"),
            SOCK_SEQPACKET => vm.atom("seqpacket"),
            n => Term::Int(n as i64),
        }
    }

    fn map_get<'a>(vm: &Vm, m: &'a TermMap, key: &str) -> Option<&'a Term> {
        m.iter().find(|(k, _)| matches!(&k.0, Term::Atom(a) if vm.atoms.get(*a) == key)).map(|(_, v)| v)
    }

    fn encode_sockaddr(vm: &Vm, t: &Term) -> Option<Vec<u8>> {
        let Term::Map(m) = t else { return None };
        match map_get(vm, m, "family")? {
            Term::Int(fam) if (0..=65535).contains(fam) => {
                let data = match map_get(vm, m, "addr") {
                    Some(Term::Bin(b)) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
                    None => Vec::new(),
                    _ => return None,
                };
                let mut sa = Vec::with_capacity(2 + data.len());
                sa.extend_from_slice(&(*fam as u16).to_ne_bytes());
                sa.extend_from_slice(&data);
                return Some(sa);
            }
            Term::Atom(a) if vm.atoms.get(*a) == "unspec" => {
                let data = match map_get(vm, m, "addr") {
                    Some(Term::Bin(b)) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
                    None => Vec::new(),
                    _ => return None,
                };
                let mut sa = Vec::with_capacity(2 + data.len());
                sa.extend_from_slice(&(AF_UNSPEC as u16).to_ne_bytes());
                sa.extend_from_slice(&data);
                return Some(sa);
            }
            Term::Atom(_) => {}
            _ => return None,
        }
        let fam = match map_get(vm, m, "family")? {
            Term::Atom(a) => vm.atoms.get(*a),
            _ => return None,
        };
        match fam {
            "inet" => {
                let port = match map_get(vm, m, "port") {
                    Some(Term::Int(p)) if (0..=65535).contains(p) => *p as u16,
                    None => 0,
                    _ => return None,
                };
                let ip: [u8; 4] = match map_get(vm, m, "addr") {
                    None => [0, 0, 0, 0],
                    Some(Term::Atom(a)) => match vm.atoms.get(*a) {
                        "any" => [0, 0, 0, 0],
                        "loopback" => [127, 0, 0, 1],
                        "broadcast" => [255, 255, 255, 255],
                        _ => return None,
                    },
                    Some(Term::Tuple(v)) if v.len() == 4 => {
                        let mut b = [0u8; 4];
                        for (i, el) in v.iter().enumerate() {
                            let Term::Int(n) = el else { return None };
                            if !(0..=255).contains(n) { return None; }
                            b[i] = *n as u8;
                        }
                        b
                    }
                    _ => return None,
                };
                let mut sa = vec![0u8; 16];
                sa[0..2].copy_from_slice(&(AF_INET as u16).to_ne_bytes());
                sa[2..4].copy_from_slice(&port.to_be_bytes());
                sa[4..8].copy_from_slice(&ip);
                Some(sa)
            }
            "inet6" => {
                let port = match map_get(vm, m, "port") {
                    Some(Term::Int(p)) if (0..=65535).contains(p) => *p as u16,
                    None => 0,
                    _ => return None,
                };
                let flowinfo = match map_get(vm, m, "flowinfo") {
                    Some(Term::Int(n)) if *n >= 0 && *n <= u32::MAX as i64 => *n as u32,
                    None => 0,
                    _ => return None,
                };
                let scope_id = match map_get(vm, m, "scope_id") {
                    Some(Term::Int(n)) if *n >= 0 && *n <= u32::MAX as i64 => *n as u32,
                    None => 0,
                    _ => return None,
                };
                let ip: [u8; 16] = match map_get(vm, m, "addr") {
                    None => [0u8; 16],
                    Some(Term::Atom(a)) => match vm.atoms.get(*a) {
                        "any" => [0u8; 16],
                        "loopback" => [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
                        _ => return None,
                    },
                    Some(Term::Tuple(v)) if v.len() == 8 => {
                        let mut b = [0u8; 16];
                        for (i, el) in v.iter().enumerate() {
                            let Term::Int(n) = el else { return None };
                            if !(0..=65535).contains(n) { return None; }
                            b[i * 2..i * 2 + 2].copy_from_slice(&(*n as u16).to_be_bytes());
                        }
                        b
                    }
                    _ => return None,
                };
                let mut sa = vec![0u8; 28];
                sa[0..2].copy_from_slice(&(AF_INET6 as u16).to_ne_bytes());
                sa[2..4].copy_from_slice(&port.to_be_bytes());
                sa[4..8].copy_from_slice(&flowinfo.to_be_bytes());
                sa[8..24].copy_from_slice(&ip);
                sa[24..28].copy_from_slice(&scope_id.to_ne_bytes());
                Some(sa)
            }
            "local" => {
                let path = match map_get(vm, m, "path")? {
                    Term::Bin(b) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
                    _ => return None,
                };
                if path.len() > 108 { return None; }
                let is_abstract = path.first() == Some(&0);
                let len = if path.is_empty() { 2 } else if is_abstract { 2 + path.len() } else { 2 + path.len() + 1 };
                let mut sa = vec![0u8; len.min(110)];
                sa[0..2].copy_from_slice(&(AF_UNIX as u16).to_ne_bytes());
                sa[2..2 + path.len()].copy_from_slice(&path);
                Some(sa)
            }
            _ => None,
        }
    }

    fn decode_sockaddr(vm: &mut Vm, buf: &[u8], len: usize) -> Term {
        if len < 2 {
            let mut m = TermMap::new();
            put(&mut m, vm.atom("family"), vm.atom("unspec"));
            put(&mut m, vm.atom("addr"), Term::Bin(BinVal::copy(&[])));
            return Term::Map(Rc::new(m));
        }
        let fam = u16::from_ne_bytes([buf[0], buf[1]]) as c_int;
        let mut m = TermMap::new();
        match fam {
            AF_INET if len >= 8 => {
                let port = u16::from_be_bytes([buf[2], buf[3]]) as i64;
                let addr = Term::tuple(vec![
                    Term::Int(buf[4] as i64), Term::Int(buf[5] as i64),
                    Term::Int(buf[6] as i64), Term::Int(buf[7] as i64),
                ]);
                put(&mut m, vm.atom("family"), vm.atom("inet"));
                put(&mut m, vm.atom("port"), Term::Int(port));
                put(&mut m, vm.atom("addr"), addr);
            }
            AF_INET6 if len >= 28 => {
                let port = u16::from_be_bytes([buf[2], buf[3]]) as i64;
                let flowinfo = u32::from_be_bytes([buf[4], buf[5], buf[6], buf[7]]) as i64;
                let mut parts = Vec::with_capacity(8);
                for i in 0..8 {
                    parts.push(Term::Int(u16::from_be_bytes([buf[8 + i * 2], buf[9 + i * 2]]) as i64));
                }
                let scope_id = u32::from_ne_bytes([buf[24], buf[25], buf[26], buf[27]]) as i64;
                put(&mut m, vm.atom("family"), vm.atom("inet6"));
                put(&mut m, vm.atom("port"), Term::Int(port));
                put(&mut m, vm.atom("flowinfo"), Term::Int(flowinfo));
                put(&mut m, vm.atom("addr"), Term::tuple(parts));
                put(&mut m, vm.atom("scope_id"), Term::Int(scope_id));
            }
            AF_UNIX => {
                let raw = &buf[2..len.min(buf.len())];
                let path = if raw.is_empty() {
                    &[][..]
                } else if raw[0] == 0 {
                    raw
                } else {
                    let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
                    &raw[..end]
                };
                put(&mut m, vm.atom("family"), vm.atom("local"));
                put(&mut m, vm.atom("path"), Term::Bin(BinVal::copy(path)));
            }
            other => {
                put(&mut m, vm.atom("family"), Term::Int(other as i64));
                put(&mut m, vm.atom("addr"), Term::Bin(BinVal::copy(&buf[2..len.min(buf.len())])));
            }
        }
        Term::Map(Rc::new(m))
    }

    fn make_sock_handle(vm: &mut Vm, pid: u64, fd: Fd, domain: c_int, kind: c_int, protocol: c_int) -> Term {
        let rc = Rc::new(RefCell::new(Sock {
            owner: pid, fd: Some(fd), domain, kind, protocol, closed: false,
            rcvbuf: 8192, rcvctrlbuf: 8192, sndctrlbuf: 8192,
            debug: false, iow: false, use_registry: true, select_read: false,
            meta: vm.atom("undefined"), waiting: Default::default(),
        }));
        vm.mark_owner(pid);
        vm.prim_sockets.push(Rc::downgrade(&rc));
        vm.make_handle(Resource::PrimSocket(rc))
    }

    fn parse_bool(vm: &Vm, t: &Term) -> Option<c_int> {
        match t {
            Term::Atom(a) if vm.atoms.get(*a) == "true" => Some(1),
            Term::Atom(a) if vm.atoms.get(*a) == "false" => Some(0),
            _ => None,
        }
    }

    fn opt_level(vm: &Vm, t: &Term) -> Option<c_int> {
        match t {
            Term::Atom(a) if vm.atoms.get(*a) == "socket" => Some(SOL_SOCKET),
            Term::Int(n) => Some(*n as c_int),
            _ => None,
        }
    }

    fn cmsg_align(n: usize) -> usize { (n + 7) & !7 }

    fn encode_cmsgs(vm: &Vm, t: &Term) -> Option<Vec<u8>> {
        let items = t.to_vec()?;
        let hdr_sz = std::mem::size_of::<CmsgHdr>();
        let mut out = Vec::new();
        for item in &items {
            let Term::Map(m) = item else { return None };
            let level = opt_level(vm, map_get(vm, m, "level")?)?;
            let ctype: c_int = match map_get(vm, m, "type")? {
                Term::Int(n) => *n as c_int,
                Term::Atom(a) => match (level, vm.atoms.get(*a)) {
                    (SOL_SOCKET, "rights") => SCM_RIGHTS,
                    (SOL_SOCKET, "credentials") => SCM_CREDENTIALS,
                    (SOL_SOCKET, "timestamp") => SO_TIMESTAMP,
                    (IPPROTO_IP, "tos") => IP_TOS,
                    (IPPROTO_IP, "ttl") => IP_TTL,
                    (IPPROTO_IP, "pktinfo") => IP_PKTINFO,
                    (IPPROTO_IP, "recverr") => IP_RECVERR,
                    (IPPROTO_IPV6, "pktinfo") => IPV6_PKTINFO,
                    (IPPROTO_IPV6, "hoplimit") => IPV6_HOPLIMIT,
                    (IPPROTO_IPV6, "tclass") => IPV6_TCLASS,
                    _ => return None,
                },
                _ => return None,
            };
            let payload: Vec<u8> = if let Some(val) = map_get(vm, m, "value") {
                match (level, ctype) {
                    (IPPROTO_IP, IP_TTL | IP_TOS) | (IPPROTO_IPV6, IPV6_HOPLIMIT | IPV6_TCLASS) => {
                        let Term::Int(n) = val else { return None };
                        (*n as c_int).to_ne_bytes().to_vec()
                    }
                    _ => return None,
                }
            } else if let Some(Term::Bin(b)) = map_get(vm, m, "data") {
                if b.bit_len() % 8 != 0 { return None; }
                b.to_bytes_aligned()
            } else {
                return None;
            };
            let start = out.len();
            out.resize(start + hdr_sz + cmsg_align(payload.len()), 0);
            let hdr = CmsgHdr { cmsg_len: hdr_sz + payload.len(), cmsg_level: level, cmsg_type: ctype };
            unsafe { std::ptr::copy_nonoverlapping((&hdr as *const CmsgHdr).cast::<u8>(), out.as_mut_ptr().add(start), hdr_sz); }
            out[start + hdr_sz..start + hdr_sz + payload.len()].copy_from_slice(&payload);
        }
        Some(out)
    }

    fn decode_cmsgs(vm: &mut Vm, buf: &[u8]) -> Term {
        let hdr_sz = std::mem::size_of::<CmsgHdr>();
        let mut res = Vec::new();
        let mut off = 0usize;
        while off + hdr_sz <= buf.len() {
            let hdr: CmsgHdr = unsafe { std::ptr::read_unaligned(buf.as_ptr().add(off).cast::<CmsgHdr>()) };
            if hdr.cmsg_len < hdr_sz || off + hdr.cmsg_len > buf.len() { break; }
            let d = &buf[off + hdr_sz..off + hdr.cmsg_len];
            let mut m = TermMap::new();
            let lvl = if hdr.cmsg_level == SOL_SOCKET { vm.atom("socket") } else { Term::Int(hdr.cmsg_level as i64) };
            put(&mut m, vm.atom("level"), lvl);
            put(&mut m, vm.atom("data"), Term::Bin(BinVal::copy(d)));
            let (ty, val) = match (hdr.cmsg_level, hdr.cmsg_type) {
                (IPPROTO_IP, IP_PKTINFO) if d.len() >= 12 => {
                    let ip4 = |s: &[u8]| Term::tuple(s.iter().map(|&b| Term::Int(b as i64)).collect());
                    let mut pm = TermMap::new();
                    put(&mut pm, vm.atom("ifindex"), Term::Int(i32::from_ne_bytes([d[0], d[1], d[2], d[3]]) as i64));
                    put(&mut pm, vm.atom("spec_dst"), ip4(&d[4..8]));
                    put(&mut pm, vm.atom("addr"), ip4(&d[8..12]));
                    (vm.atom("pktinfo"), Some(Term::Map(Rc::new(pm))))
                }
                (IPPROTO_IP, IP_TTL) if d.len() >= 4 =>
                    (vm.atom("ttl"), Some(Term::Int(i32::from_ne_bytes([d[0], d[1], d[2], d[3]]) as i64))),
                (IPPROTO_IP, IP_TOS) if !d.is_empty() =>
                    (vm.atom("tos"), Some(Term::Int(d[0] as i64))),
                (IPPROTO_IPV6, IPV6_PKTINFO) if d.len() >= 20 => {
                    let ip6 = Term::tuple((0..8).map(|i| Term::Int(u16::from_be_bytes([d[i * 2], d[i * 2 + 1]]) as i64)).collect());
                    let mut pm = TermMap::new();
                    put(&mut pm, vm.atom("addr"), ip6);
                    put(&mut pm, vm.atom("ifindex"), Term::Int(u32::from_ne_bytes([d[16], d[17], d[18], d[19]]) as i64));
                    (vm.atom("pktinfo"), Some(Term::Map(Rc::new(pm))))
                }
                (IPPROTO_IPV6, IPV6_HOPLIMIT) if d.len() >= 4 =>
                    (vm.atom("hoplimit"), Some(Term::Int(i32::from_ne_bytes([d[0], d[1], d[2], d[3]]) as i64))),
                (IPPROTO_IPV6, IPV6_TCLASS) if d.len() >= 4 =>
                    (vm.atom("tclass"), Some(Term::Int(i32::from_ne_bytes([d[0], d[1], d[2], d[3]]) as i64))),
                (SOL_SOCKET, SCM_RIGHTS) => (vm.atom("rights"), None),
                (SOL_SOCKET, SCM_CREDENTIALS) if d.len() >= 12 => {
                    let mut cm = TermMap::new();
                    put(&mut cm, vm.atom("pid"), Term::Int(i32::from_ne_bytes([d[0], d[1], d[2], d[3]]) as i64));
                    put(&mut cm, vm.atom("uid"), Term::Int(u32::from_ne_bytes([d[4], d[5], d[6], d[7]]) as i64));
                    put(&mut cm, vm.atom("gid"), Term::Int(u32::from_ne_bytes([d[8], d[9], d[10], d[11]]) as i64));
                    (vm.atom("credentials"), Some(Term::Map(Rc::new(cm))))
                }
                (SOL_SOCKET, SO_TIMESTAMP) if d.len() >= 16 => {
                    let mut tm = TermMap::new();
                    put(&mut tm, vm.atom("sec"), Term::Int(i64::from_ne_bytes(d[0..8].try_into().unwrap())));
                    put(&mut tm, vm.atom("usec"), Term::Int(i64::from_ne_bytes(d[8..16].try_into().unwrap())));
                    (vm.atom("timestamp"), Some(Term::Map(Rc::new(tm))))
                }
                (_, t) => (Term::Int(t as i64), None),
            };
            put(&mut m, vm.atom("type"), ty);
            if let Some(v) = val { put(&mut m, vm.atom("value"), v); }
            res.push(Term::Map(Rc::new(m)));
            off += cmsg_align(hdr.cmsg_len);
        }
        Term::list(res)
    }

    fn decode_msg_flags(vm: &mut Vm, flags: c_int) -> Term {
        const BITS: &[(c_int, &str)] = &[
            (1, "oob"), (2, "peek"), (4, "dontroute"), (8, "ctrunc"), (32, "trunc"), (128, "eor"), (8192, "errqueue"),
        ];
        Term::list(BITS.iter().filter(|(b, _)| flags & b != 0).map(|(_, n)| vm.atom(n)).collect())
    }

    fn supports_list(vm: &mut Vm, key: Option<&str>) -> Term {
        match key {
            None => {
                let pairs = [("ipv6", true), ("local", true), ("netns", false), ("sctp", false), ("sendfile", false)];
                Term::list(pairs.into_iter().map(|(k, v)| Term::tuple(vec![vm.atom(k), b_atom(vm, v)])).collect())
            }
            Some("protocols") => {
                let protos: &[(&[&str], i64)] = &[
                    (&["ip"], 0), (&["icmp"], 1), (&["igmp"], 2), (&["tcp"], 6),
                    (&["udp"], 17), (&["ipv6"], 41), (&["icmpv6"], 58), (&["sctp"], 132), (&["mptcp"], 262),
                ];
                Term::list(protos.iter().map(|(names, num)| {
                    let ns = Term::list(names.iter().map(|n| vm.atom(n)).collect());
                    Term::tuple(vec![ns, Term::Int(*num)])
                }).collect())
            }
            Some("msg_flags") => {
                let flags: &[(&str, i64)] = &[
                    ("oob", 1), ("peek", 2), ("dontroute", 4), ("ctrunc", 8), ("trunc", 32),
                    ("eor", 128), ("confirm", 2048), ("errqueue", 8192), ("nosignal", 16384),
                    ("more", 32768), ("cmsg_cloexec", 1073741824),
                ];
                Term::list(flags.iter().map(|(k, v)| Term::tuple(vec![vm.atom(k), Term::Int(*v)])).collect())
            }
            Some("options") => {
                let levels = [(SOL_SOCKET, "socket"), (IPPROTO_IP, "ip"), (IPPROTO_IPV6, "ipv6"), (IPPROTO_TCP, "tcp")];
                Term::list(levels.into_iter().map(|(lnum, lname)| {
                    let os = Term::list(OPTIONS.iter().filter(|o| o.0 == lnum).map(|o| {
                        Term::tuple(vec![vm.atom(o.2), Term::Int(o.1 as i64)])
                    }).collect());
                    Term::tuple(vec![vm.atom(lname), Term::Int(lnum as i64), os])
                }).collect())
            }
            Some("ioctl_requests") | Some("ioctl_flags") => Term::Nil,
            _ => Term::Nil,
        }
    }

    pub fn call(vm: &mut Vm, pid: u64, index: usize, args: &[Term]) -> Result<Term, Exc> {
        let ok = vm.atom("ok");
        match STUBS[index] {
            ("nif_supports", 0) => Ok(supports_list(vm, None)),
            ("nif_supports", 1) => {
                let key = match &args[0] { Term::Atom(a) => vm.atoms.get(*a), _ => "" };
                Ok(supports_list(vm, Some(key)))
            }
            ("nif_command", 1) => Ok(ok),
            ("nif_info", 0) => {
                let mut n = 0i64;
                for w in &vm.prim_sockets { if let Some(rc) = w.upgrade() { if rc.borrow().fd.is_some() { n += 1; } } }
                let mut c = TermMap::new();
                put(&mut c, vm.atom("num_cnt_bits"), Term::Int(64));
                put(&mut c, vm.atom("num_sockets"), Term::Int(n));
                let mut b = TermMap::new();
                put(&mut b, vm.atom("name"), vm.atom("unix_essio"));
                let mut m = TermMap::new();
                put(&mut m, vm.atom("counters"), Term::Map(Rc::new(c)));
                put(&mut m, vm.atom("debug"), b_atom(vm, false));
                put(&mut m, vm.atom("socket_debug"), b_atom(vm, false));
                put(&mut m, vm.atom("use_registry"), b_atom(vm, true));
                put(&mut m, vm.atom("iow"), b_atom(vm, false));
                put(&mut m, vm.atom("eei"), b_atom(vm, true));
                put(&mut m, vm.atom("iov_max"), Term::Int(1024));
                put(&mut m, vm.atom("io_backend"), Term::Map(Rc::new(b)));
                Ok(Term::Map(Rc::new(m)))
            }
            ("nif_info", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let (owner, domain, kind, protocol, rwait, wwait) = {
                    let s = rc.borrow();
                    (s.owner, s.domain, s.kind, s.protocol, s.waiting[READ].len(), s.waiting[WRITE].len())
                };
                let mut c = TermMap::new();
                for k in ["read_byte", "read_pkg", "read_pkg_max", "read_tries", "read_fails", "read_waits",
                          "write_byte", "write_pkg", "write_pkg_max", "write_tries", "write_fails", "write_waits",
                          "acc_success", "acc_fails", "acc_tries", "acc_waits"] {
                    put(&mut c, vm.atom(k), Term::Int(0));
                }
                let mut m = TermMap::new();
                put(&mut m, vm.atom("owner"), Term::Pid(owner));
                put(&mut m, vm.atom("domain"), encode_domain(vm, domain));
                put(&mut m, vm.atom("type"), encode_type(vm, kind));
                put(&mut m, vm.atom("protocol"), Term::Int(protocol as i64));
                put(&mut m, vm.atom("ctype"), vm.atom("normal"));
                put(&mut m, vm.atom("num_readers"), Term::Int(rwait as i64));
                put(&mut m, vm.atom("num_writers"), Term::Int(wwait as i64));
                put(&mut m, vm.atom("num_acceptors"), Term::Int(0));
                put(&mut m, vm.atom("rstates"), Term::Nil);
                put(&mut m, vm.atom("wstates"), Term::Nil);
                put(&mut m, vm.atom("counters"), Term::Map(Rc::new(c)));
                Ok(Term::Map(Rc::new(m)))
            }
            ("nif_open", 2) => {
                let mut fd = number(vm, &args[0])? as c_int;
                let Term::Map(opts) = &args[1] else { return Err(vm.make_error("badarg")) };
                let dup = map_get(vm, opts, "dup").is_none_or(|t| !matches!(t, Term::Atom(a) if vm.atoms.get(*a) == "false"));
                let (mut domain, mut kind, mut protocol) = (0 as c_int, 0 as c_int, 0 as c_int);
                for (opt, dst) in [(SO_DOMAIN, &mut domain), (SO_TYPE, &mut kind), (SO_PROTOCOL, &mut protocol)] {
                    let mut len = 4u32;
                    if unsafe { getsockopt(fd, SOL_SOCKET, opt, (dst as *mut c_int).cast(), &mut len) } < 0 {
                        return Ok(err_posix(vm, errno()));
                    }
                }
                // The number stays with who opened it, unless the caller gives it away with dup => false.
                if dup {
                    fd = unsafe { fcntl(fd, 1030 /* F_DUPFD_CLOEXEC */, 0) };
                    if fd < 0 { return Ok(err_posix(vm, errno())); }
                }
                let fl = unsafe { fcntl(fd, 3 /* F_GETFL */) };
                if fl >= 0 { unsafe { fcntl(fd, 4 /* F_SETFL */, fl | 0o4000 /* O_NONBLOCK */); } }
                let handle = make_sock_handle(vm, pid, Fd { number: fd, lent: !dup }, domain, kind, protocol);
                Ok(Term::tuple(vec![ok, handle]))
            }
            ("nif_open", 4) => {
                let Some(domain) = decode_domain(vm, &args[0]) else {
                    return Ok(invalid(vm, "domain"));
                };
                let Some(kind) = decode_type(vm, &args[1]) else {
                    return Ok(invalid(vm, "type"));
                };
                let Term::Int(proto) = args[2] else { return Err(vm.make_error("badarg")) };
                let protocol = proto as c_int;
                let fd = unsafe { socket(domain, kind | SOCK_FLAGS, protocol) };
                if fd < 0 { return Ok(err_posix(vm, errno())); }
                let handle = make_sock_handle(vm, pid, Fd { number: fd, lent: false }, domain, kind, protocol);
                Ok(Term::tuple(vec![ok, handle]))
            }
            ("nif_bind", 2) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let Some(sa) = encode_sockaddr(vm, &args[1]) else {
                    return Ok(invalid(vm, "sockaddr"));
                };
                let s = rc.borrow();
                let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                if unsafe { bind(fd.as_raw_fd(), sa.as_ptr(), sa.len() as u32) } < 0 {
                    Ok(err_posix(vm, errno()))
                } else {
                    Ok(ok)
                }
            }
            ("nif_listen", 2) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let Term::Int(backlog) = args[1] else { return Err(vm.make_error("badarg")) };
                let s = rc.borrow();
                let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                if unsafe { listen(fd.as_raw_fd(), backlog as c_int) } < 0 {
                    Ok(err_posix(vm, errno()))
                } else {
                    Ok(ok)
                }
            }
            ("nif_accept", 2) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let null = std::ptr::null_mut();
                match attempt(vm, pid, READ, args, 0, |fd| unsafe { accept4(fd, null, null.cast(), SOCK_FLAGS) as isize }) {
                    Ok(fd) => {
                        let (domain, kind, protocol) = { let s = rc.borrow(); (s.domain, s.kind, s.protocol) };
                        let handle = make_sock_handle(vm, pid, Fd { number: fd as c_int, lent: false }, domain, kind, protocol);
                        Ok(Term::tuple(vec![ok, handle]))
                    }
                    Err(answer) => Ok(answer),
                }
            }
            ("nif_connect", 3) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let Some(sa) = encode_sockaddr(vm, &args[2]) else { return Ok(invalid(vm, "sockaddr")) };
                let mut s = rc.borrow_mut();
                let Some(fd) = s.fd.as_ref().map(|f| f.as_raw_fd()) else { return Ok(err_atom(vm, "closed")) };
                // gen_tcp_socket finishes a connection with this same call, and not with nif_connect/1.
                s.forget(WRITE, pid);
                if unsafe { connect(fd, sa.as_ptr(), sa.len() as u32) } == 0 { return Ok(ok); }
                // Interrupted, it goes on by itself. EAGAIN is an error here: the queue of a local socket is full.
                match errno() {
                    EINPROGRESS | EINTR => {
                        s.wait(WRITE, pid, &args[0], &args[1]);
                        Ok(vm.atom("select"))
                    }
                    e => Ok(err_posix(vm, e)),
                }
            }
            ("nif_connect", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut s = rc.borrow_mut();
                s.forget(WRITE, pid);
                let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                let mut err: c_int = 0;
                let mut len = 4u32;
                if unsafe { getsockopt(fd.as_raw_fd(), SOL_SOCKET, SO_ERROR, (&mut err as *mut c_int).cast(), &mut len) } < 0 { err = errno(); }
                Ok(if err != 0 { err_posix(vm, err) } else { ok })
            }
            ("nif_send", 4) => {
                let (data, flags) = (whole(vm, &args[1])?, number(vm, &args[2])? as c_int | MSG_NOSIGNAL);
                let n = attempt(vm, pid, WRITE, args, data.len(), |fd| unsafe { send(fd, data.as_ptr(), data.len(), flags) });
                Ok(sent(vm, n, data.len()))
            }
            ("nif_sendto", 5) => {
                let (data, flags) = (whole(vm, &args[1])?, number(vm, &args[3])? as c_int | MSG_NOSIGNAL);
                let Some(sa) = encode_sockaddr(vm, &args[2]) else { return Ok(invalid(vm, "sockaddr")) };
                let n = attempt(vm, pid, WRITE, args, data.len(),
                    |fd| unsafe { sendto(fd, data.as_ptr(), data.len(), flags, sa.as_ptr(), sa.len() as u32) });
                Ok(sent(vm, n, data.len()))
            }
            ("nif_sendmsg", 5) => {
                // nif_sendmsg(SockRef, EMsg, EFlags, SendRef, IOV)
                let Term::Map(mm) = &args[1] else { return Err(vm.make_error("badarg")) };
                let flags = number(vm, &args[2])? as c_int | MSG_NOSIGNAL;
                let Some(items) = args[4].to_vec() else { return Err(vm.make_error("badarg")) };
                let Ok(bufs) = items.iter().map(|b| whole(vm, b)).collect::<Result<Vec<_>, _>>() else {
                    return Ok(invalid(vm, "iov"));
                };
                let mut addr = match map_get(vm, mm, "addr") {
                    Some(a) => match encode_sockaddr(vm, a) { Some(v) => Some(v), None => return Ok(invalid(vm, "addr")) },
                    None => None,
                };
                let mut ctrl = match map_get(vm, mm, "ctrl") {
                    Some(c) => match encode_cmsgs(vm, c) { Some(v) => Some(v), None => return Ok(invalid(vm, "ctrl")) },
                    None => None,
                };
                let total = bufs.iter().map(Vec::len).sum();
                let mut iovs: Vec<IoVec> = bufs.iter().map(|v| IoVec { iov_base: v.as_ptr().cast(), iov_len: v.len() }).collect();
                let hdr = MsgHdr {
                    msg_name: addr.as_mut().map_or(std::ptr::null_mut(), |v| v.as_mut_ptr().cast()),
                    msg_namelen: addr.as_ref().map_or(0, |v| v.len() as u32), _pad0: 0,
                    msg_iov: iovs.as_mut_ptr(), msg_iovlen: iovs.len().min(1024),
                    msg_control: ctrl.as_mut().map_or(std::ptr::null_mut(), |v| v.as_mut_ptr().cast()),
                    msg_controllen: ctrl.as_ref().map_or(0, |v| v.len()),
                    msg_flags: 0, _pad1: 0,
                };
                let n = attempt(vm, pid, WRITE, &args[..4], total, |fd| unsafe { sendmsg(fd, &hdr, flags) });
                Ok(sent(vm, n, total))
            }
            ("nif_sendv", 3) => {
                let Some(items) = args[1].to_vec() else { return Err(vm.make_error("badarg")) };
                let bufs = items.iter().map(|b| whole(vm, b)).collect::<Result<Vec<_>, _>>()?;
                let total = bufs.iter().map(Vec::len).sum();
                let iovs: Vec<IoVec> = bufs.iter().map(|v| IoVec { iov_base: v.as_ptr().cast(), iov_len: v.len() }).collect();
                let n = attempt(vm, pid, WRITE, args, total, |fd| unsafe { writev(fd, iovs.as_ptr(), iovs.len().min(1024) as c_int) });
                Ok(sent(vm, n, total))
            }
            ("nif_recv", 4) | ("nif_recvfrom", 4) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let (len, flags) = (number(vm, &args[1])?, number(vm, &args[2])? as c_int);
                let from = STUBS[index].0 == "nif_recvfrom";
                let (stream, rcvbuf) = { let s = rc.borrow(); (s.kind == SOCK_STREAM, s.rcvbuf) };
                let mut buf = vec![0u8; if len > 0 { len } else if stream && !from { rcvbuf } else { 65536 }];
                let (mut sa, mut sa_len) = ([0u8; 128], 128u32);
                let want = if stream && !from { len } else { 0 };
                let n = match attempt(vm, pid, READ, args, want, |fd| {
                    sa_len = 128;
                    unsafe { recvfrom(fd, buf.as_mut_ptr(), buf.len(), flags, sa.as_mut_ptr(), &mut sa_len) }
                }) {
                    Ok(0) if stream => return Ok(err_atom(vm, "closed")),
                    Ok(n) => n,
                    Err(answer) => return Ok(answer),
                };
                let data = Term::Bin(BinVal::copy(&buf[..n]));
                if from {
                    let source = decode_sockaddr(vm, &sa, sa_len as usize);
                    return Ok(Term::tuple(vec![ok, Term::tuple(vec![source, data])]));
                }
                let zero = matches!(&args[3], Term::Atom(_));
                let tag = if n >= want { ok } else { vm.atom(if zero { "timeout" } else { "select" }) };
                Ok(Term::tuple(vec![tag, data]))
            }
            ("nif_recvmsg", 5) => {
                // nif_recvmsg(SockRef, BufSz, CtrlSz, EFlags, RecvRef)
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let (req_buf, req_ctrl, flags) = (number(vm, &args[1])?, number(vm, &args[2])?, number(vm, &args[3])? as c_int);
                let (stream, rcvbuf, rcvctrlbuf) = { let s = rc.borrow(); (s.kind == SOCK_STREAM, s.rcvbuf, s.rcvctrlbuf) };
                let mut data = vec![0u8; if req_buf > 0 { req_buf } else if stream { rcvbuf } else { 65536 }];
                let ctrl_cap = if req_ctrl > 0 { req_ctrl } else { rcvctrlbuf };
                let mut ctrl = vec![0u8; ctrl_cap];
                let mut sa = [0u8; 128];
                let mut iov = IoVec { iov_base: data.as_ptr().cast(), iov_len: data.len() };
                let mut hdr = MsgHdr {
                    msg_name: sa.as_mut_ptr().cast(), msg_namelen: 128, _pad0: 0,
                    msg_iov: &mut iov, msg_iovlen: 1,
                    msg_control: if ctrl_cap > 0 { ctrl.as_mut_ptr().cast() } else { std::ptr::null_mut() },
                    msg_controllen: ctrl_cap, msg_flags: 0, _pad1: 0,
                };
                let n = match attempt(vm, pid, READ, args, 0, |fd| {
                    hdr.msg_namelen = 128;
                    hdr.msg_controllen = ctrl_cap;
                    hdr.msg_flags = 0;
                    unsafe { recvmsg(fd, &mut hdr, flags) }
                }) {
                    Ok(0) if stream => return Ok(err_atom(vm, "closed")),
                    Ok(n) => n,
                    Err(answer) => return Ok(answer),
                };
                let mut m = TermMap::new();
                put(&mut m, vm.atom("flags"), decode_msg_flags(vm, hdr.msg_flags));
                put(&mut m, vm.atom("iov"), Term::list(vec![Term::Bin(BinVal::copy(&data[..n]))]));
                if hdr.msg_namelen > 0 { put(&mut m, vm.atom("addr"), decode_sockaddr(vm, &sa, hdr.msg_namelen as usize)); }
                let clen = hdr.msg_controllen.min(ctrl.len());
                put(&mut m, vm.atom("ctrl"), if clen > 0 { decode_cmsgs(vm, &ctrl[..clen]) } else { Term::Nil });
                Ok(Term::tuple(vec![ok, Term::Map(Rc::new(m))]))
            }
            ("nif_close", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let waiting = {
                    let mut s = rc.borrow_mut();
                    if s.closed { return Ok(err_atom(vm, "closed")); }
                    s.closed = true;
                    std::mem::take(&mut s.waiting)
                };
                abort(vm, waiting, Some(&args[0]));
                Ok(ok)
            }
            ("nif_finalize_close", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut s = rc.borrow_mut();
                s.closed = true;
                s.fd = None;
                Ok(ok)
            }
            ("nif_shutdown", 2) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let how = match &args[1] {
                    Term::Atom(a) => match vm.atoms.get(*a) {
                        "read" => 0,
                        "write" => 1,
                        "read_write" => 2,
                        _ => return Err(vm.make_error("badarg")),
                    },
                    _ => return Err(vm.make_error("badarg")),
                };
                let s = rc.borrow();
                let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                if unsafe { shutdown(fd.as_raw_fd(), how) } < 0 {
                    Ok(err_posix(vm, errno()))
                } else {
                    Ok(ok)
                }
            }
            ("nif_sockname", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut sa = [0u8; 128];
                let mut sa_len = sa.len() as u32;
                {
                    let s = rc.borrow();
                    let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                    if unsafe { getsockname(fd.as_raw_fd(), sa.as_mut_ptr(), &mut sa_len) } < 0 {
                        return Ok(err_posix(vm, errno()));
                    }
                }
                let addr = decode_sockaddr(vm, &sa, sa_len as usize);
                Ok(Term::tuple(vec![ok, addr]))
            }
            ("nif_peername", 1) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut sa = [0u8; 128];
                let mut sa_len = sa.len() as u32;
                {
                    let s = rc.borrow();
                    let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                    if unsafe { getpeername(fd.as_raw_fd(), sa.as_mut_ptr(), &mut sa_len) } < 0 {
                        return Ok(err_posix(vm, errno()));
                    }
                }
                let addr = decode_sockaddr(vm, &sa, sa_len as usize);
                Ok(Term::tuple(vec![ok, addr]))
            }
            ("nif_cancel", 3) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let op = match &args[1] { Term::Atom(a) => vm.atoms.get(*a), _ => return Err(vm.make_error("badarg")) };
                let mut s = rc.borrow_mut();
                if s.closed { return Ok(err_atom(vm, "closed")); }
                let dir = match op {
                    "accept" | "recv" | "recvfrom" | "recvmsg" => READ,
                    "connect" | "send" | "sendto" | "sendv" | "sendmsg" => WRITE,
                    _ => return Ok(vm.atom("not_found")),
                };
                let q = &mut s.waiting[dir];
                Ok(match q.iter().position(|w| w.pid == pid && term_eq_exact(&w.reference, &args[2])) {
                    Some(i) => if q.remove(i).unwrap().armed { ok } else { vm.atom("select_sent") },
                    None => vm.atom("not_found"),
                })
            }
            ("nif_setopt", 5) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let mut s = rc.borrow_mut();
                let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                let raw_fd = fd.as_raw_fd();
                let Term::Int(opt) = args[2] else { return Err(vm.make_error("badarg")) };
                if matches!(args[4], Term::Int(n) if n != 0) {
                    let Some(lvl) = opt_level(vm, &args[1]) else { return Ok(err_atom(vm, "enoprotoopt")) };
                    let bytes: Vec<u8> = match &args[3] {
                        Term::Bin(b) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
                        Term::Int(n) => (*n as c_int).to_ne_bytes().to_vec(),
                        t => match parse_bool(vm, t) { Some(v) => v.to_ne_bytes().to_vec(), None => return Ok(invalid(vm, "value")) },
                    };
                    return Ok(if unsafe { setsockopt(raw_fd, lvl, opt as c_int, bytes.as_ptr(), bytes.len() as u32) } < 0 {
                        err_posix(vm, errno())
                    } else { ok });
                }
                if matches!(&args[1], Term::Atom(a) if vm.atoms.get(*a) == "otp") {
                    return match opt {
                        1001 => match parse_bool(vm, &args[3]) { Some(v) => { s.debug = v != 0; Ok(ok) } None => Ok(invalid(vm, "value")) },
                        1002 => match parse_bool(vm, &args[3]) { Some(v) => { s.iow = v != 0; Ok(ok) } None => Ok(invalid(vm, "value")) },
                        1003 => {
                            if s.owner != pid { let why = invalid(vm, "not_owner"); return Ok(Term::tuple(vec![vm.atom("error"), why])); }
                            let Term::Pid(new_owner) = args[3] else { return Ok(invalid(vm, "value")) };
                            s.owner = new_owner;
                            drop(s);
                            vm.mark_owner(new_owner);
                            if !vm.pid_to_idx.contains_key(&new_owner) { owner_exited(vm, new_owner); }
                            Ok(ok)
                        }
                        1004 => match &args[3] {
                            Term::Int(sz) if *sz > 0 => { s.rcvbuf = *sz as usize; Ok(ok) }
                            Term::Atom(a) if vm.atoms.get(*a) == "default" => { s.rcvbuf = 8192; Ok(ok) }
                            Term::Tuple(v) if v.len() == 2 => match v[1] {
                                Term::Int(sz) if sz > 0 => { s.rcvbuf = sz as usize; Ok(ok) }
                                _ => Ok(invalid(vm, "value")),
                            },
                            _ => Ok(invalid(vm, "value")),
                        },
                        1005 => match &args[3] {
                            Term::Int(sz) if *sz >= 0 => { s.rcvctrlbuf = *sz as usize; Ok(ok) }
                            Term::Atom(a) if vm.atoms.get(*a) == "default" => { s.rcvctrlbuf = 8192; Ok(ok) }
                            _ => Ok(invalid(vm, "value")),
                        },
                        1006 => match &args[3] {
                            Term::Int(sz) if *sz >= 0 => { s.sndctrlbuf = *sz as usize; Ok(ok) }
                            Term::Atom(a) if vm.atoms.get(*a) == "default" => { s.sndctrlbuf = 8192; Ok(ok) }
                            _ => Ok(invalid(vm, "value")),
                        },
                        1009 => { s.meta = args[3].clone(); Ok(ok) }
                        1010 => match parse_bool(vm, &args[3]) { Some(v) => { s.use_registry = v != 0; Ok(ok) } None => Ok(invalid(vm, "value")) },
                        1011 => match parse_bool(vm, &args[3]) { Some(v) => { s.select_read = v != 0; Ok(ok) } None => Ok(invalid(vm, "value")) },
                        _ => Ok(ok),
                    };
                }
                let Some(lvl) = opt_level(vm, &args[1]) else { return Ok(err_atom(vm, "enoprotoopt")) };
                let Some(&(_, _, _, kind)) = OPTIONS.iter().find(|o| o.0 == lvl && o.1 == opt as c_int) else {
                    return Ok(err_atom(vm, "enoprotoopt"));
                };
                let bytes: Vec<u8> = match kind {
                    OptKind::Bool => match parse_bool(vm, &args[3]) { Some(v) => v.to_ne_bytes().to_vec(), None => return Ok(invalid(vm, "value")) },
                    OptKind::Int => match args[3] { Term::Int(n) => (n as c_int).to_ne_bytes().to_vec(), _ => return Ok(invalid(vm, "value")) },
                    OptKind::Linger => {
                        let Term::Map(lm) = &args[3] else { return Ok(invalid(vm, "value")) };
                        let Some(onoff) = map_get(vm, lm, "onoff").and_then(|v| parse_bool(vm, v)) else { return Ok(invalid(vm, "value")) };
                        let linger = match map_get(vm, lm, "linger") { Some(Term::Int(n)) if *n >= 0 => *n as c_int, None => 0, _ => return Ok(invalid(vm, "value")) };
                        let mut v = Vec::with_capacity(8);
                        v.extend_from_slice(&onoff.to_ne_bytes());
                        v.extend_from_slice(&linger.to_ne_bytes());
                        v
                    }
                    OptKind::Bin => match &args[3] {
                        Term::Bin(b) if b.bit_len() % 8 == 0 => b.to_bytes_aligned(),
                        Term::Cons(_) | Term::Nil => match args[3].to_string_lossy() { Some(s) => s.into_bytes(), None => return Ok(invalid(vm, "value")) },
                        _ => return Ok(invalid(vm, "value")),
                    },
                    _ => return Ok(err_atom(vm, "enoprotoopt")),
                };
                Ok(if unsafe { setsockopt(raw_fd, lvl, opt as c_int, bytes.as_ptr(), bytes.len() as u32) } < 0 {
                    err_posix(vm, errno())
                } else { ok })
            }
            ("nif_getopt", 3) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let (raw_fd, owner, domain, kind, proto, debug, iow, reg, selr, rcvbuf, rctrl, sctrl, meta) = {
                    let s = rc.borrow();
                    let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) };
                    (fd.as_raw_fd(), s.owner, s.domain, s.kind, s.protocol, s.debug, s.iow, s.use_registry, s.select_read, s.rcvbuf, s.rcvctrlbuf, s.sndctrlbuf, s.meta.clone())
                };
                let Term::Int(opt) = args[2] else { return Err(vm.make_error("badarg")) };
                if matches!(&args[1], Term::Atom(a) if vm.atoms.get(*a) == "otp") {
                    let v = match opt {
                        1001 => b_atom(vm, debug), 1002 => b_atom(vm, iow), 1003 => Term::Pid(owner),
                        1004 => Term::Int(rcvbuf as i64), 1005 => Term::Int(rctrl as i64), 1006 => Term::Int(sctrl as i64),
                        1008 => Term::Int(raw_fd as i64), 1009 => meta, 1010 => b_atom(vm, reg),
                        1011 => b_atom(vm, selr), 1999 => encode_domain(vm, domain),
                        _ => return Ok(err_atom(vm, "enoprotoopt")),
                    };
                    return Ok(Term::tuple(vec![ok, v]));
                }
                let Some(lvl) = opt_level(vm, &args[1]) else { return Ok(err_atom(vm, "enoprotoopt")) };
                let Some(&(_, _, _, okind)) = OPTIONS.iter().find(|o| o.0 == lvl && o.1 == opt as c_int) else {
                    return Ok(err_atom(vm, "enoprotoopt"));
                };
                let val = match okind {
                    OptKind::Type => encode_type(vm, kind),
                    OptKind::Domain => encode_domain(vm, domain),
                    OptKind::Proto => Term::Int(proto as i64),
                    OptKind::Linger => {
                        let (mut l, mut len) = (Linger { l_onoff: 0, l_linger: 0 }, 8u32);
                        if unsafe { getsockopt(raw_fd, lvl, opt as c_int, (&mut l as *mut Linger).cast(), &mut len) } < 0 {
                            return Ok(err_posix(vm, errno()));
                        }
                        let mut lm = TermMap::new();
                        put(&mut lm, vm.atom("onoff"), b_atom(vm, l.l_onoff != 0));
                        put(&mut lm, vm.atom("linger"), Term::Int(l.l_linger as i64));
                        Term::Map(Rc::new(lm))
                    }
                    OptKind::Bool | OptKind::Int | OptKind::Err => {
                        let (mut v, mut len) = (0 as c_int, 4u32);
                        if unsafe { getsockopt(raw_fd, lvl, opt as c_int, (&mut v as *mut c_int).cast(), &mut len) } < 0 {
                            return Ok(err_posix(vm, errno()));
                        }
                        match okind {
                            OptKind::Bool => b_atom(vm, v != 0),
                            OptKind::Int => Term::Int(v as i64),
                            _ => if v == 0 { vm.atom("ok") } else { vm.atom(inet_drv::posix(v)) },
                        }
                    }
                    OptKind::Bin => return Ok(err_atom(vm, "enoprotoopt")),
                };
                Ok(Term::tuple(vec![ok, val]))
            }
            ("nif_getopt", 5) => {
                let Some(rc) = sock_rc(&args[0]) else { return Err(vm.make_error("badarg")) };
                let raw_fd = { let s = rc.borrow(); let Some(fd) = &s.fd else { return Ok(err_atom(vm, "closed")) }; fd.as_raw_fd() };
                let Some(lvl) = opt_level(vm, &args[1]) else { return Ok(err_atom(vm, "enoprotoopt")) };
                let Term::Int(opt) = args[2] else { return Err(vm.make_error("badarg")) };
                match &args[4] {
                    Term::Atom(a) if matches!(vm.atoms.get(*a), "integer" | "boolean") => {
                        let is_bool = vm.atoms.get(*a) == "boolean";
                        let (mut v, mut len) = (0 as c_int, 4u32);
                        if unsafe { getsockopt(raw_fd, lvl, opt as c_int, (&mut v as *mut c_int).cast(), &mut len) } < 0 {
                            Ok(err_posix(vm, errno()))
                        } else {
                            Ok(Term::tuple(vec![ok, if is_bool { b_atom(vm, v != 0) } else { Term::Int(v as i64) }]))
                        }
                    }
                    Term::Int(sz) if *sz >= 0 && *sz <= 65536 => {
                        let mut buf = vec![0u8; *sz as usize];
                        let mut len = buf.len() as u32;
                        if unsafe { getsockopt(raw_fd, lvl, opt as c_int, buf.as_mut_ptr(), &mut len) } < 0 {
                            Ok(err_posix(vm, errno()))
                        } else {
                            buf.truncate(len as usize);
                            Ok(Term::tuple(vec![ok, Term::Bin(BinVal::from_bytes(buf))]))
                        }
                    }
                    _ => Ok(invalid(vm, "value")),
                }
            }
            _ => Err(vm.make_error("notsup")),
        }
    }
}
